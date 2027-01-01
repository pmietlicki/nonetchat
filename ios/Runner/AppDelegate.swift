import AVFoundation
import Flutter
import UIKit
import UserNotifications
import MapKit
import ContactsUI

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var notificationActions: NotificationActions?
  private var localMedia: AppleLocalMediaPlugin?
  private var sosTorch: SosTorch?
  private var sosWhistle: SosWhistle?
  private let whistleShortcut = WhistleShortcut()
  private var shortcutChannel: FlutterMethodChannel?
  private var talkieOutput: AppleTalkiePcmOutput?
  private var mapsChannel: FlutterMethodChannel?
  private var storageChannel: FlutterMethodChannel?
  private let sharedContent = AppleShareApp()
  private var attachmentExport: AttachmentExport?
  private var contactCardEditor: UINavigationController?
  private var contactCardResult: FlutterResult?
  private var closingContactCard = false
  private var translationDownloads: TranslationDownloads?
  private var lockWindowChannel: FlutterMethodChannel?
  private var protectLockWindow = UserDefaults.standard.bool(forKey: "flutter.application_lock_enabled")
  private var lockWindowCover: UIView?
  private var lockWindowTicket: String?
  private weak var lockWindowOwner: UIWindow?
  private var lockWindowIdentity = UUID().uuidString

  private func requestWhistle(_ item: UIApplicationShortcutItem) -> Bool {
    guard let original = window, shortcutChannel != nil,
          whistleShortcut.receive(item.type, in: original) else { return false }
    shortcutChannel?.invokeMethod("available", arguments: nil)
    return true
  }

  override func application(
    _ application: UIApplication,
    performActionFor shortcutItem: UIApplicationShortcutItem,
    completionHandler: @escaping (Bool) -> Void
  ) {
    if requestWhistle(shortcutItem) {
      completionHandler(true)
    } else {
      super.application(application, performActionFor: shortcutItem, completionHandler: completionHandler)
    }
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    super.applicationDidBecomeActive(application)
    if whistleShortcut.pending {
      shortcutChannel?.invokeMethod("available", arguments: nil)
    }
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    whistleShortcut.clear()
    super.applicationDidEnterBackground(application)
  }

  override func applicationWillResignActive(_ application: UIApplication) {
    // A system authentication sheet may temporarily take focus while the
    // request is still pending. A claimed launch never survives focus loss.
    if !protectLockWindow || !whistleShortcut.pending { whistleShortcut.clear() }
    sosTorch?.retire()
    sosWhistle?.retire()
    talkieOutput?.stop()
    coverLockWindow()
    super.applicationWillResignActive(application)
  }

  private func coverLockWindow() {
    guard protectLockWindow, let original = window else { return }
    closeContactCardEditor(animated: false)
    lockWindowCover?.removeFromSuperview()
    let cover = UIView(frame: original.bounds)
    cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    cover.backgroundColor = .systemBackground
    cover.accessibilityViewIsModal = true
    original.addSubview(cover)
    lockWindowCover = cover
    lockWindowTicket = UUID().uuidString
  }

  private func removeLockWindowCover() {
    lockWindowCover?.removeFromSuperview()
    lockWindowCover = nil
    lockWindowTicket = nil
  }

  private func registerLockWindow(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "com.nonetchat/application_lock_window",
      binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(false); return }
      switch call.method {
      case "identity":
        guard let original = self.window else { result(nil); return }
        if original !== self.lockWindowOwner {
          self.lockWindowOwner = original
          self.lockWindowIdentity = UUID().uuidString
        }
        result(self.lockWindowIdentity)
      case "setProtected":
        guard let args = call.arguments as? [String: Any],
              args["window"] as? String == self.lockWindowIdentity,
              let value = args["enabled"] as? Bool,
              let window = self.window, window === self.lockWindowOwner else {
          result(false); return
        }
        self.protectLockWindow = value
        if !value { self.removeLockWindowCover() }
        else if UIApplication.shared.applicationState != .active { self.coverLockWindow() }
        result(true)
      case "paintTicket":
        guard self.lockWindowCover?.superview === self.window else { result(nil); return }
        result(self.lockWindowTicket)
      case "painted":
        guard UIApplication.shared.applicationState == .active,
              let ticket = call.arguments as? String, ticket == self.lockWindowTicket,
              self.lockWindowCover?.superview === self.window else { result(false); return }
        self.removeLockWindowCover()
        result(true)
      default: result(FlutterMethodNotImplemented)
      }
    }
    lockWindowChannel = channel
  }

  override func userNotificationCenter(_ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.notification.request.content.userInfo["nonetLocalMedia"] as? String == "v1" {
      localMedia?.presentation.receive(response)
      completionHandler()
    } else if NotificationActions.owns(response), let actions = notificationActions {
      actions.receive(response, completion: completionHandler)
    } else {
      super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
    }
  }
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let receivedAudio = AppleWebRTCRegistration.register(in: self) {
      GeneratedPluginRegistrant.register(with: $0)
    }
    if let registrar = registrar(forPlugin: "NoNetChatNotificationActions") {
      UNUserNotificationCenter.current().delegate = self
      notificationActions = NotificationActions(messenger: registrar.messenger())
      if let actions = notificationActions {
        localMedia = AppleLocalMediaPlugin(messenger: registrar.messenger(), actions: actions,
          receivedAudio: receivedAudio, textures: registrar.textures())
      }
    }
    if let registrar = registrar(forPlugin: "NoNetChatLockWindow") {
      registerLockWindow(registrar.messenger())
    }
    if let registrar = registrar(forPlugin: "NoNetChatSosTorch") {
      sosTorch = SosTorch(messenger: registrar.messenger()) { [weak self] in self?.window }
    }
    if let registrar = registrar(forPlugin: "NoNetChatSosWhistle") {
      let shortcut = FlutterMethodChannel(
        name: "com.nonetchat/whistle_shortcut", binaryMessenger: registrar.messenger())
      shortcut.setMethodCallHandler { [weak self] call, result in
        guard call.method == "claim" else { result(FlutterMethodNotImplemented); return }
        guard let self = self, let original = self.window, original.isKeyWindow,
              self.lockWindowCover == nil, UIApplication.shared.applicationState == .active
        else { result(nil); return }
        result(self.whistleShortcut.claim(in: original))
      }
      shortcutChannel = shortcut
      sosWhistle = SosWhistle(messenger: registrar.messenger(), shortcut: whistleShortcut) {
        [weak self] in self?.window
      }
    }
    if let registrar = registrar(forPlugin: "NoNetChatTalkiePCM") {
      talkieOutput = AppleTalkiePcmOutput(messenger: registrar.messenger()) { [weak self] in
        guard UIApplication.shared.applicationState == .active,
              let window = self?.window, window.isKeyWindow else { return nil }
        return window
      }
    }
    if let registrar = registrar(forPlugin: "NoNetChatTranslationDownloads") {
      translationDownloads = TranslationDownloads(messenger: registrar.messenger())
    }
    if let registrar = registrar(forPlugin: "NoNetChatStorage") {
      let channel = FlutterMethodChannel(name: "com.nonetchat/native_utils", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { [weak self] call, result in
        if self?.sharedContent.handle(call, result: result) == true { return }
        if DeferredPrekeyFiles.handles(call.method) {
          DeferredPrekeyFiles.handle(call, result)
          return
        }
        if call.method == "shareText" {
          result(self?.shareInvitation(call.arguments) ?? false)
          return
        }
        if call.method == "hasAppStoreReceipt" {
          result(AppStoreLocalReceipt.exists(at: Bundle.main.appStoreReceiptURL))
          return
        }
        if call.method == "presentContactCard" {
          if self?.presentContactCard(call.arguments, result: result) != true {
            result(false)
          }
          return
        }
        if call.method == "exportAttachment" {
          guard let self, self.attachmentExport == nil,
                UIApplication.shared.applicationState == .active,
                let args = call.arguments as? [String: Any],
                let path = args["path"] as? String,
                let name = args["name"] as? String,
                let root = self.window?.rootViewController else {
            result(FlutterError(code: "UNAVAILABLE", message: "Export unavailable", details: nil))
            return
          }
          do {
            let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let folders: [(FileManager.SearchPathDirectory, String)] = [
              (.documentDirectory, "NoNetChatFiles"), (.cachesDirectory, "NoNetChatAudio")
            ]
            let allowed = try folders.map { entry in
              try FileManager.default.url(for: entry.0, in: .userDomainMask,
                  appropriateFor: nil, create: false)
                .appendingPathComponent(entry.1, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
            }
            let parent = source.deletingLastPathComponent().standardizedFileURL
            let values = try source.resourceValues(forKeys: [.isRegularFileKey])
            guard allowed.contains(parent), values.isRegularFile == true else {
              throw CocoaError(.fileReadNoPermission)
            }
            let task = try AttachmentExport(source: source, name: name) { [weak self] outcome in
              self?.attachmentExport = nil
              switch outcome {
              case .success(let saved):
                result(saved)
              case .failure:
                result(FlutterError(code: "IO_ERROR", message: "Export cleanup unavailable", details: nil))
              }
            }
            self.attachmentExport = task
            var presenter = root
            while let presented = presenter.presentedViewController { presenter = presented }
            presenter.present(task.picker, animated: true)
          } catch {
            result(FlutterError(code: "IO_ERROR", message: "Export unavailable", details: nil))
          }
          return
        }
        if call.method == "privateTemporaryDirectory" {
          let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
          let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
          guard let self, self.attachmentExport == nil,
                temporary.path.hasPrefix(home.path + "/") else {
            result(FlutterError(code: "IO_ERROR", message: "Temporary storage unavailable", details: nil))
            return
          }
          result(temporary.path)
          return
        }
        guard call.method == "storageFreeBytes" else {
          result(FlutterMethodNotImplemented)
          return
        }
        do {
          let url = URL(fileURLWithPath: NSHomeDirectory())
          let capacity = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
          guard let free = capacity.volumeAvailableCapacityForImportantUsage,
                let total = capacity.volumeTotalCapacity else {
            result(FlutterError(code: "IO_ERROR", message: "Storage unavailable", details: nil))
            return
          }
          result(max(Int64(0), free - Int64(total) / 100))
        } catch {
          result(FlutterError(code: "IO_ERROR", message: "Storage unavailable", details: nil))
        }
      }
      storageChannel = channel
    }
    if let registrar = registrar(forPlugin: "NoNetChatAppleFastLane") {
      AppleFastLanePlugin.register(with: registrar)
    }
    if let registrar = registrar(forPlugin: "NoNetChatHotspot") {
      AppleHotspotPlugin.register(with: registrar)
    }
    if let registrar = registrar(forPlugin: "NoNetChatMaps") {
      let channel = FlutterMethodChannel(name: "nonetchat/maps", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        guard call.method == "openPoint" else {
          result(FlutterMethodNotImplemented)
          return
        }
        guard UIApplication.shared.applicationState == .active,
              let args = call.arguments as? [String: Any],
              let latitude = args["latitudeE7"] as? Int,
              let longitude = args["longitudeE7"] as? Int,
              (-900000000...900000000).contains(latitude),
              (-1800000000...1800000000).contains(longitude) else {
          result(false)
          return
        }
        // Open the native Maps app, never a browser or a remote map endpoint.
        let point = CLLocationCoordinate2D(latitude: Double(latitude) / 1e7, longitude: Double(longitude) / 1e7)
        let item = MKMapItem(placemark: MKPlacemark(coordinate: point))
        result(item.openInMaps(launchOptions: nil))
      }
      mapsChannel = channel
    }
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    // UIKit would otherwise deliver this cold action again via performActionFor.
    if let item = launchOptions?[.shortcutItem] as? UIApplicationShortcutItem,
       requestWhistle(item) { return false }
    return launched
  }
  private func shareInvitation(_ arguments: Any?) -> Bool {
    guard UIApplication.shared.applicationState == .active, lockWindowCover == nil,
          let original = window, original.isKeyWindow,
          let presenter = original.rootViewController, presenter.presentedViewController == nil,
          let view = presenter.viewIfLoaded, view.window === original,
          let args = arguments as? [String: Any],
          let text = args["text"] as? String, !text.isEmpty,
          let bounds = args["anchor"] as? [String: Double],
          let x = bounds["x"], let y = bounds["y"],
          let width = bounds["width"], let height = bounds["height"],
          [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 else { return false }
    let anchor = CGRect(x: x, y: y, width: width, height: height).intersection(view.bounds)
    guard !anchor.isEmpty else { return false }
    let share = UIActivityViewController(activityItems: [text], applicationActivities: nil)
    if presenter.traitCollection.userInterfaceIdiom == .pad {
      share.modalPresentationStyle = .popover
      guard let popover = share.popoverPresentationController else { return false }
      popover.sourceView = view
      popover.sourceRect = anchor
    }
    presenter.present(share, animated: true)
    return true
  }
}

extension AppDelegate: CNContactViewControllerDelegate {
  private func presentContactCard(_ arguments: Any?, result: @escaping FlutterResult) -> Bool {
    guard let args = arguments as? [String: Any], contactCardEditor == nil,
          UIApplication.shared.applicationState == .active, lockWindowCover == nil,
          let original = window, original.isKeyWindow,
          let presenter = original.rootViewController,
          presenter.viewIfLoaded?.window === original,
          presenter.presentedViewController == nil else { return false }
    func text(_ key: String, _ limit: Int) -> String? {
      guard let value = args[key] as? String, value.utf8.count <= limit else { return nil }
      return value
    }
    func values(_ key: String, _ limit: Int) -> [String]? {
      guard let items = args[key] as? [String], items.count <= 5,
            items.allSatisfy({ !$0.isEmpty && $0.utf8.count <= limit }) else { return nil }
      return items
    }
    guard let display = text("displayName", 192), let given = text("givenName", 192),
          let family = text("familyName", 192), let fallback = text("fallbackName", 192),
          let phones = values("phones", 40), let emails = values("emails", 254),
          let organization = text("organization", 192), let note = text("note", 512) else { return false }
    let contact = CNMutableContact()
    if given.isEmpty && family.isEmpty {
      contact.givenName = display.isEmpty ? fallback : display
    } else {
      contact.givenName = given
      contact.familyName = family
      contact.nickname = display
    }
    contact.organizationName = organization
    contact.note = note
    contact.phoneNumbers = phones.map {
      CNLabeledValue(label: nil, value: CNPhoneNumber(stringValue: $0))
    }
    contact.emailAddresses = emails.map {
      CNLabeledValue(label: nil, value: $0 as NSString)
    }
    let editor = CNContactViewController(forNewContact: contact)
    editor.delegate = self
    let navigation = UINavigationController(rootViewController: editor)
    navigation.modalPresentationStyle = .formSheet
    navigation.isModalInPresentation = true
    contactCardEditor = navigation
    contactCardResult = result
    presenter.present(navigation, animated: true)
    return true
  }

  private func closeContactCardEditor(animated: Bool) {
    guard let editor = contactCardEditor, !closingContactCard else { return }
    closingContactCard = true
    editor.dismiss(animated: animated) { [weak self, weak editor] in
      guard let self, self.contactCardEditor === editor else { return }
      let completed = self.contactCardResult
      self.contactCardEditor = nil
      self.contactCardResult = nil
      self.closingContactCard = false
      completed?(true)
    }
  }

  func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
    if contactCardEditor?.viewControllers.first === viewController {
      closeContactCardEditor(animated: true)
    }
  }
}

/// The OS copies a file URL to the user-selected Files provider. A temporary
/// hard link supplies the display name without another file-sized RAM/disk copy.
private final class AttachmentExport: NSObject, UIDocumentPickerDelegate {
  let picker: UIDocumentPickerViewController
  private let directory: URL
  private var completion: ((Result<Bool, Error>) -> Void)?
  init(source: URL, name: String, completion: @escaping (Result<Bool, Error>) -> Void) throws {
    let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    guard root.path.hasPrefix(home.path + "/") else {
      throw CocoaError(.fileWriteNoPermission)
    }
    try Self.removeAbandoned(in: root)
    let temporary = root.appendingPathComponent("nonet-export-" + UUID().uuidString, isDirectory: true)
    directory = temporary
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    let cleanName = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
    let target = temporary.appendingPathComponent(cleanName.isEmpty ? "NoNetChat-file" : cleanName)
    do { try FileManager.default.linkItem(at: source, to: target) }
    catch { try? FileManager.default.removeItem(at: temporary); throw error }
    if #available(iOS 14.0, *) {
      picker = UIDocumentPickerViewController(forExporting: [target], asCopy: true)
    } else {
      picker = UIDocumentPickerViewController(url: target, in: .exportToService)
    }
    self.completion = completion
    super.init()
    picker.delegate = self
  }
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(!urls.isEmpty) }
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(false) }
  private static func removeAbandoned(in root: URL) throws {
    let manager = FileManager.default
    for entry in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
      let name = entry.lastPathComponent
      let prefix = "nonet-export-"
      guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else { continue }
      let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw CocoaError(.fileWriteNoPermission)
      }
      try removeConfirmed(entry, manager: manager)
    }
  }

  private static func removeConfirmed(_ directory: URL, manager: FileManager) throws {
    try manager.removeItem(at: directory)
    let parent = directory.deletingLastPathComponent()
    guard !((try manager.contentsOfDirectory(atPath: parent.path)).contains(directory.lastPathComponent)) else {
      throw CocoaError(.fileWriteUnknown)
    }
  }

  private func finish(_ success: Bool) {
    guard let callback = completion else { return }
    completion = nil
    do {
      try Self.removeConfirmed(directory, manager: FileManager.default)
      callback(.success(success))
    } catch {
      callback(.failure(error))
    }
  }
}

/// Direct rear light only. No capture session, permission prompt or background restart.
private final class SosTorch: NSObject {
  private let channel: FlutterMethodChannel
  private let window: () -> UIWindow?
  private weak var host: UIWindow?
  private var token: String?
  private var device: AVCaptureDevice?
  private var lit = false
  private var retired = false

  init(messenger: FlutterBinaryMessenger, window: @escaping () -> UIWindow?) {
    channel = FlutterMethodChannel(name: "com.nonetchat/sos_torch", binaryMessenger: messenger)
    self.window = window
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      result(self?.receive(call) ?? false)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(keyLost(_:)),
      name: UIWindow.didResignKeyNotification, object: nil)
  }

  @objc private func keyLost(_ notification: Notification) {
    if let original = notification.object as? UIWindow, original === host { retire() }
  }

  func retire() {
    guard let original = token else { return }
    let notify = !retired
    _ = close()
    if notify { channel.invokeMethod("lost", arguments: original) }
  }

  private var visible: Bool {
    guard let original = host else { return false }
    return !retired && original === window() && original.isKeyWindow &&
      UIApplication.shared.applicationState == .active
  }

  private func receive(_ call: FlutterMethodCall) -> Bool {
    guard let args = call.arguments as? [String: Any],
          let id = args["owner"] as? String, id.utf8.count == 24,
          id.range(of: "^[a-zA-Z0-9_-]{24}$", options: .regularExpression) != nil
    else { return false }
    if call.method == "close" { return token != id || close() }
    guard let enabled = args["enabled"] as? Bool else { return false }
    if call.method == "open" {
      guard token == nil, enabled, let original = window(), original.isKeyWindow,
            UIApplication.shared.applicationState == .active,
            let rear = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
            rear.hasTorch, rear.isTorchAvailable, rear.torchMode == .off,
            !rear.isTorchActive else { return false }
      host = original
      device = rear
      token = id
      retired = false
    } else if call.method != "set" || token != id || retired || lit == enabled {
      return false
    }
    if !write(enabled) {
      _ = close()
      return false
    }
    return true
  }

  private func write(_ enabled: Bool) -> Bool {
    guard let rear = device else { return false }
    do {
      try rear.lockForConfiguration()
      defer { rear.unlockForConfiguration() }
      guard visible, rear.isTorchAvailable, rear.isTorchModeSupported(enabled ? .on : .off),
            rear.torchMode == (lit ? .on : .off) else { return false }
      rear.torchMode = enabled ? .on : .off
      lit = enabled
      return rear.torchMode == (enabled ? .on : .off)
    } catch {
      return false
    }
  }

  private func close() -> Bool {
    retired = true
    if lit, let rear = device {
      do {
        try rear.lockForConfiguration()
        defer { rear.unlockForConfiguration() }
        if rear.torchMode == .on {
          rear.torchMode = .off
          if rear.torchMode != .off { return false }
        }
      } catch {
        return false
      }
    }
    lit = false
    device = nil
    host = nil
    token = nil
    return true
  }
}

/// No restoration, URL handling or persistent launch flag. Both admission
/// and playback must belong to the exact window that received the action.
final class WhistleShortcut {
  private weak var owner: UIWindow?
  private var grant: String?
  private(set) var pending = false

  func receive(_ type: String, in window: UIWindow) -> Bool {
    guard type == "fr.pmietlicki.nonetchat.whistle" else { return false }
    owner = window
    pending = true
    grant = nil
    return true
  }

  func claim(in window: UIWindow) -> String? {
    guard pending else { return nil }
    guard owner === window else { clear(); return nil }
    pending = false
    grant = UUID().uuidString
    return grant
  }

  func lostKey(_ window: UIWindow) {
    if window === owner && !pending { clear() }
  }

  func admit(_ value: Any?, in window: UIWindow) -> Bool {
    // A late result from a previous claim must not cancel a later gesture.
    guard let value = value else { clear(); return true } // On-screen Start.
    guard let id = value as? String, grant == id else { return false }
    defer { clear() }
    return window === owner
  }

  func clear() {
    pending = false
    owner = nil
    grant = nil
  }
}

/// One foreground whistle. Use the same saved audio profile and deactivation
/// order as AppleVoiceMemoAudioSession, without opening any audio input.
private final class SosWhistle: NSObject, AVAudioPlayerDelegate {
  private let shortcut: WhistleShortcut
  private let channel: FlutterMethodChannel
  private let window: () -> UIWindow?
  private weak var host: UIWindow?
  private let session = AVAudioSession.sharedInstance()
  private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
  private var token: String?
  private var player: AVAudioPlayer?
  private var active = false
  private var retired = false
  private var volume: NSKeyValueObservation?
  private var interruption: NSObjectProtocol?

  init(messenger: FlutterBinaryMessenger, shortcut: WhistleShortcut, window: @escaping () -> UIWindow?) {
    self.shortcut = shortcut
    channel = FlutterMethodChannel(name: "com.nonetchat/sos_whistle", binaryMessenger: messenger)
    self.window = window
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      result(self?.receive(call))
    }
    NotificationCenter.default.addObserver(self, selector: #selector(keyLost(_:)),
      name: UIWindow.didResignKeyNotification, object: nil)
  }

  @objc private func keyLost(_ notification: Notification) {
    guard let original = notification.object as? UIWindow else { return }
    shortcut.lostKey(original)
    if original === host { retire() }
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    if player === self.player { retire() }
  }

  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    if player === self.player { retire() }
  }

  func retire() {
    guard let original = token else { return }
    let notify = !retired
    _ = close()
    if notify { channel.invokeMethod("lost", arguments: original) }
  }

  private var level: String { session.outputVolume < 1 ? "raise" : "maximum" }

  private var visible: Bool {
    guard let original = host else { return false }
    return !retired && original === window() && original.isKeyWindow &&
      UIApplication.shared.applicationState == .active
  }

  private func receive(_ call: FlutterMethodCall) -> Any? {
    guard let args = call.arguments as? [String: Any],
          let id = args["owner"] as? String, id.utf8.count == 24,
          id.range(of: "^[a-zA-Z0-9_-]{24}$", options: .regularExpression) != nil
    else { return nil }
    if call.method == "close" { return token != id || close() }
    guard call.method == "open", token == nil, let original = window(), original.isKeyWindow,
          UIApplication.shared.applicationState == .active,
          shortcut.admit(args["shortcut"], in: original),
          let wave = args["wave"] as? FlutterStandardTypedData, wave.data.count == 64044,
          let output = try? AVAudioPlayer(data: wave.data) else { return nil }
    token = id
    host = original
    retired = false
    player = output
    output.delegate = self
    output.numberOfLoops = -1
    output.volume = 1
    previous = (session.category, session.mode, session.categoryOptions)
    do {
      try session.setCategory(.playback, mode: .default, options: [])
      try session.setActive(true)
      active = true
    } catch {
      _ = close()
      return nil
    }
    interruption = NotificationCenter.default.addObserver(
      forName: AVAudioSession.interruptionNotification, object: session, queue: .main
    ) { [weak self] note in
      guard let self = self, self.token == id, !self.retired,
            let kind = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            kind == AVAudioSession.InterruptionType.began.rawValue else { return }
      self.active = false
      self.retire()
    }
    volume = session.observe(\.outputVolume, options: [.new]) { [weak self] _, _ in
      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.token == id, self.visible else { return }
        self.channel.invokeMethod(self.level, arguments: id)
      }
    }
    guard visible, output.play(), visible else {
      _ = close()
      return nil
    }
    return level
  }

  private func close() -> Bool {
    retired = true
    volume?.invalidate()
    volume = nil
    if let observer = interruption { NotificationCenter.default.removeObserver(observer) }
    interruption = nil
    player?.delegate = nil
    player?.stop()
    player = nil
    if let saved = previous {
      do {
        if active {
          try session.setActive(false, options: .notifyOthersOnDeactivation)
          active = false
        }
        try session.setCategory(saved.0, mode: saved.1, options: saved.2)
      } catch {
        // The same Stop retries restoration before any new player is admitted.
        return false
      }
    }
    previous = nil
    host = nil
    token = nil
    return true
  }
}
