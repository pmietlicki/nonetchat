import Foundation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit

final class ShareViewController: UIViewController {
  private let status = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let action = UIButton(type: .system)
  private var importer: ShareImporter?
  private var cancelled = false
  private var ready = false

  deinit { _ = importer?.cancel() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    status.font = .preferredFont(forTextStyle: .body)
    status.adjustsFontForContentSizeCategory = true
    status.numberOfLines = 0
    status.textColor = .label
    status.isHidden = true
    action.titleLabel?.font = .preferredFont(forTextStyle: .headline)
    action.titleLabel?.adjustsFontForContentSizeCategory = true
    action.titleLabel?.numberOfLines = 0
    action.setTitle(localized("cancel"), for: .normal)
    action.addTarget(self, action: #selector(performAction), for: .touchUpInside)
    action.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    spinner.hidesWhenStopped = true
    spinner.isAccessibilityElement = true
    spinner.accessibilityLabel = localized("inProgress")
    spinner.startAnimating()

    let stack = UIStackView(arrangedSubviews: [spinner, status, action])
    stack.axis = .vertical
    stack.spacing = 16
    let scroll = UIScrollView()
    view.addSubview(scroll)
    scroll.addSubview(stack)
    scroll.translatesAutoresizingMaskIntoConstraints = false
    stack.translatesAutoresizingMaskIntoConstraints = false
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: safe.topAnchor),
      scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -24),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
    ])

    let input = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
    let owner = ShareImporter { [weak self] outcome in self?.didImport(outcome) }
    importer = owner
    owner.start(input)
  }

  @objc private func performAction() {
    if let importer {
      if importer.cancel() {
        cancelled = true
        action.isEnabled = false
      }
      return
    }
    if ready { extensionContext?.completeRequest(returningItems: nil) }
    else { extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) }
  }

  private func didImport(_ result: Result<Void, Error>) {
    importer = nil
    if cancelled {
      extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
      return
    }
    spinner.stopAnimating()
    status.isHidden = false
    switch result {
    case .success:
      ready = true
      status.text = localized("openNoNetChat")
      action.setTitle(localized("ok"), for: .normal)
    case .failure(let error):
      switch error as? AppleShareError {
      case .limit:
        let limit = ByteCountFormatter.string(fromByteCount: AppleShareInbox.maxBytes, countStyle: .file)
        status.text = localized("fileLimit").replacingOccurrences(of: "{limit}", with: limit)
      case .textLimit: status.text = localized("textLimit")
      case .space: status.text = localized("space")
      default: status.text = localized("unavailable")
      }
      action.setTitle(localized("close"), for: .normal)
    }
    UIAccessibility.post(notification: .layoutChanged, argument: status)
  }

  private func localized(_ key: String) -> String {
    NSLocalizedString(key, tableName: "ShareExtension", comment: "")
  }
}

private final class ShareImporter {
  private struct Input {
    let provider: NSItemProvider
    let appendedAttributedText: String?
  }
  private enum Activity { case copying, publishing, cancelled, finished }
  private let stateLock = NSLock()
  private var activity = Activity.copying

  private let queue = DispatchQueue(label: "com.nonetchat.import-share", qos: .utility)
  private let completion: (Result<Void, Error>) -> Void
  private var inputs: [Input] = []
  private var staging: AppleShareInbox.Staging?
  private var progress: Progress?

  init(completion: @escaping (Result<Void, Error>) -> Void) { self.completion = completion }

  func start(_ items: [NSExtensionItem]) {
    queue.async {
      do {
        guard self.isCopying, let inbox = AppleShareInbox.shared() else { throw AppleShareError.unavailable }
        let staging = try inbox.stage()
        self.staging = staging
        for item in items {
          let providers = item.attachments ?? []
          let attributedText = providers.contains(where: ShareRepresentation.suppliesText)
            ? nil : item.attributedContentText?.string
          if let text = attributedText {
            try staging.appendText(text)
          }
          self.inputs.append(contentsOf: providers.map {
            Input(provider: $0, appendedAttributedText: attributedText)
          })
        }
        try self.read(0)
      } catch { self.finish(.failure(error)) }
    }
  }

  func cancel() -> Bool {
    guard change(from: .copying, to: .cancelled) else { return false }
    queue.async {
      self.progress?.cancel()
      self.finish(.failure(AppleShareError.retired))
    }
    return true
  }

  private var isCopying: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return activity == .copying
  }

  private func change(from current: Activity, to next: Activity) -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    guard activity == current else { return false }
    activity = next
    return true
  }

  private func read(_ index: Int) throws {
    guard isCopying, let staging else { return }
    guard inputs.indices.contains(index) else {
      guard change(from: .copying, to: .publishing) else { return }
      try staging.publish()
      finish(.success(()))
      return
    }
    let input = inputs[index]
    let provider = input.provider
    switch ShareRepresentation.select(provider) {
    case .file(let identifier):
      readFile(index, provider, identifier)
    case .text(let identifier):
      progress = provider.loadObject(ofClass: String.self) { [weak self] value, error in
        guard let self else { return }
        if let value, error == nil {
          self.loaded(index) { try $0.appendText(value) }
        } else {
          let failure = error ?? AppleShareError.invalid
          self.queue.async {
            guard self.isCopying else { return }
            guard let identifier else { self.finish(.failure(failure)); return }
            self.readArchivedText(index, input, identifier) { $0.finish(.failure(failure)) }
          }
        }
      }
    case .archivedTextOrFile(let identifier):
      readArchivedText(index, input, identifier) { $0.readFile(index, provider, identifier) }
    case .webURL:
      progress = provider.loadObject(ofClass: URL.self) { [weak self] value, error in
        self?.loaded(index) { target in
          guard let value, error == nil, !value.isFileURL else {
            throw error ?? AppleShareError.invalid
          }
          try target.appendText(value.absoluteString)
        }
      }
    case nil:
      throw AppleShareError.invalid
    }
  }

  private func readFile(_ index: Int, _ provider: NSItemProvider, _ identifier: String) {
    let name = provider.suggestedName
    progress = provider.loadFileRepresentation(forTypeIdentifier: identifier) { [weak self] url, error in
      guard let self, self.isCopying else { return }
      let source = Result {
        guard let url, error == nil else { throw error ?? AppleShareError.invalid }
        return try AppleShareInbox.Source(url)
      }
      self.loaded(index) { target in
        try target.copy(from: source.get(), name: name, current: { self.isCopying })
      }
    }
  }

  private func readArchivedText(
    _ index: Int, _ input: Input, _ identifier: String, onMissing: @escaping (ShareImporter) -> Void
  ) {
    progress = ShareTextArchive.load(input.provider, identifier, current: { [weak self] in
      self?.isCopying == true
    }) { [weak self] text in
      guard let self else { return }
      if let text {
        self.loaded(index) { target in
          if text != input.appendedAttributedText { try target.appendText(text) }
        }
      } else {
        self.queue.async {
          guard self.isCopying else { return }
          onMissing(self)
        }
      }
    }
  }

  private func loaded(_ index: Int, copy: @escaping (AppleShareInbox.Staging) throws -> Void) {
    queue.async {
      guard self.isCopying, let staging = self.staging else { return }
      do {
        try copy(staging)
        try self.read(index + 1)
      } catch { self.finish(.failure(error)) }
    }
  }

  private func finish(_ result: Result<Void, Error>) {
    stateLock.lock()
    let first = activity != .finished
    activity = .finished
    stateLock.unlock()
    guard first else { return }
    staging?.discard()
    staging = nil
    progress = nil
    inputs.removeAll()
    DispatchQueue.main.async { self.completion(result) }
  }
}
#endif

enum ShareRepresentation: Equatable {
  case file(String)
  case text(String?)
  case archivedTextOrFile(String)
  case webURL

  static func suppliesText(_ provider: NSItemProvider) -> Bool {
    switch select(provider) {
    case .text, .webURL: return true
    case .file, .archivedTextOrFile, nil: return false
    }
  }

  static func select(_ provider: NSItemProvider) -> Self? {
    let fileURL = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    if !fileURL, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
      return provider.canLoadObject(ofClass: URL.self) ? .webURL : nil
    }
    let type = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.first { type in
      type.conforms(to: .data) && !type.conforms(to: .url)
    }
    if !fileURL, type?.conforms(to: .text) != false {
      if provider.canLoadObject(ofClass: String.self) {
        let archiveType = type.flatMap { selected in
          [.text, .plainText, .utf8PlainText].contains(selected) ? selected.identifier : nil
        }
        return .text(archiveType)
      }
      if type == .text { return .archivedTextOrFile(UTType.text.identifier) }
    }
    // A file URL describes an input. It is not the file's data representation.
    return type.map { .file($0.identifier) }
  }
}

enum ShareTextArchive {
  static func load(
    _ provider: NSItemProvider, _ identifier: String,
    current: @escaping () -> Bool, completion: @escaping (String?) -> Void
  ) -> Progress {
    provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, error in
      receive(data, error, current: current, completion: completion)
    }
  }

  static func receive(
    _ data: Data?, _ error: Error?, current: () -> Bool, completion: (String?) -> Void
  ) {
    guard current() else { return }
    let text = error == nil ? data.flatMap { bytes -> String? in
      let value = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSString.self, from: bytes)
      return value.map { $0 as String }
    } : nil
    if current() { completion(text) }
  }
}
