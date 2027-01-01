import Darwin
import Foundation

enum AppleShareError: Error {
  case unavailable, invalid, limit, textLimit, space, retired
}

/// One App Group slot. Both processes replace it with an atomic directory
/// exchange. An open directory descriptor belongs to its original generation.
final class AppleShareInbox {
  static let maxBytes: Int64 = 2_000_000_000 // FileTransferLayout.maxNativeBytes.
  static let maxTextUnits = 12_000 // AndroidShareInbox; Dart rechecks on send.

  private static let fm = FileManager.default
  private static let protection: [FileAttributeKey: Any] = [
    .protectionKey: FileProtectionType.complete,
  ]
  private static let pending = "pending"
  private static let manifestName = "share.json"
  private let group: URL

  static func shared() -> AppleShareInbox? {
    fm.containerURL(forSecurityApplicationGroupIdentifier: "group.com.nonetchat.app.share")
      .map(AppleShareInbox.init(group:))
  }

  init(group: URL) {
    self.group = group
  }

  private var root: URL { group.appendingPathComponent("IncomingShares", isDirectory: true) }
  private var reset: URL { group.appendingPathComponent("ResettingShares", isDirectory: true) }

  /// Only the owning app process calls this before it issues its first loan.
  func removeAbandonedCopies(appStartedAt: Date) throws {
    guard Self.fm.fileExists(atPath: root.path) else { return }
    let original = try DirectoryGeneration(url: root, reset: reset)
    for item in try Self.fm.contentsOfDirectory(atPath: root.path) {
      if Self.isOwnedName(item, prefix: "loan-") || Self.isOwnedName(item, prefix: "discard-") {
        try original.remove(item)
      } else if Self.isOwnedName(item, prefix: "partial-"),
                Self.isAbandonedPartial(original.location(item), appStartedAt: appStartedAt) {
        try original.remove(item)
      }
    }
  }

  private static func isAbandonedPartial(_ folder: URL, appStartedAt: Date) -> Bool {
    // A copy may be writing a file without changing the directory's date.
    // An unreadable or changing entry stays owned by the extension.
    guard isUnchanged(folder, type: .typeDirectory, through: appStartedAt),
          let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
          files.allSatisfy({ isUnchanged($0, type: .typeRegular, through: appStartedAt) }) else {
      return false
    }
    return isUnchanged(folder, type: .typeDirectory, through: appStartedAt)
  }

  private static func isUnchanged(_ url: URL, type: FileAttributeType, through date: Date) -> Bool {
    guard let attributes = try? fm.attributesOfItem(atPath: url.path),
          attributes[.type] as? FileAttributeType == type,
          let modified = attributes[.modificationDate] as? Date else { return false }
    return modified <= date
  }

  func stage() throws -> Staging {
    let original = try directory()
    return try Staging(original: original)
  }

  func claim() throws -> Loan? {
    guard Self.fm.fileExists(atPath: root.path) else { return nil }
    let original = try DirectoryGeneration(url: root, reset: reset)
    try original.ensurePending()
    let id = "loan-" + UUID().uuidString
    try original.make(id)
    do {
      try original.exchangeWithPending(id)
      let location = original.location(id)
      let manifestURL = location.appendingPathComponent(Self.manifestName)
      guard Self.fm.fileExists(atPath: manifestURL.path) else {
        try original.remove(id)
        return nil
      }
      let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
      guard (manifest.text?.utf16.count ?? 0) <= Self.maxTextUnits,
            manifest.text != nil || !manifest.names.isEmpty else { throw AppleShareError.invalid }
      let files = try manifest.names.enumerated().map { index, name in
        let file = location.appendingPathComponent(Self.fileName(index))
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
          throw AppleShareError.invalid
        }
        return ["path": file.path, "name": name]
      }
      try original.requireCurrent()
      return Loan(id: id, files: files, text: manifest.text, original: original)
    } catch {
      try? original.remove(id)
      throw error
    }
  }

  /// Fence new extensions before moving the old generation out of the slot.
  /// If removal fails, keep the fence for the app's existing reset retry.
  func erase() throws {
    try Self.ensureDirectory(reset)
    if Self.fm.fileExists(atPath: root.path) {
      let retired = group.appendingPathComponent("erased-share-" + UUID().uuidString)
      guard Darwin.rename(root.path, retired.path) == 0 else { throw Self.ioError() }
    }
    for item in try Self.fm.contentsOfDirectory(atPath: group.path)
      where Self.isOwnedName(item, prefix: "erased-share-") {
      try Self.fm.removeItem(at: group.appendingPathComponent(item))
    }
    try Self.fm.removeItem(at: reset)
  }

  private func directory() throws -> DirectoryGeneration {
    guard !Self.fm.fileExists(atPath: reset.path) else { throw AppleShareError.retired }
    try Self.ensureDirectory(root)
    var protectedRoot = root
    var settings = URLResourceValues()
    settings.isExcludedFromBackup = true
    try protectedRoot.setResourceValues(settings)
    let original = try DirectoryGeneration(url: root, reset: reset)
    try original.ensurePending()
    return original
  }

  private static func ensureDirectory(_ url: URL) throws {
    do {
      try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: protection)
    } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
          error.code == CocoaError.fileWriteFileExists.rawValue {
      let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true else { throw error }
    }
  }

  private static func isOwnedName(_ name: String, prefix: String) -> Bool {
    name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
  }

  private static func fileName(_ index: Int) -> String { "item-\(index)" }

  private static func ioError() -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: nil)
  }

  private struct Manifest: Codable {
    var text: String?
    var names: [String] = []
  }

  /// Retain the exact file during the provider callback. Its temporary name
  /// can disappear when the callback returns, but this descriptor remains.
  final class Source {
    fileprivate let handle: FileHandle
    fileprivate let size: Int64
    fileprivate let name: String

    init(_ url: URL) throws {
      guard url.isFileURL else { throw AppleShareError.invalid }
      let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw AppleShareInbox.ioError() }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            info.st_size >= 0 else {
        close(fd)
        throw AppleShareError.invalid
      }
      handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      size = Int64(info.st_size)
      name = url.lastPathComponent
    }
  }

  final class Staging {
    private let original: DirectoryGeneration
    private let name = "partial-" + UUID().uuidString
    private var manifest = Manifest()
    private var remaining = AppleShareInbox.maxBytes
    private var finished = false

    fileprivate init(original: DirectoryGeneration) throws {
      self.original = original
      try original.make(name)
    }

    deinit { discard() }

    func appendText(_ text: String) throws {
      let previous = manifest.text.map { $0 + "\n" } ?? ""
      guard text.utf16.count <= AppleShareInbox.maxTextUnits - previous.utf16.count else {
        throw AppleShareError.textLimit
      }
      if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        manifest.text = previous + text
      }
    }

    func copy(from source: Source, name suppliedName: String?, current: () -> Bool) throws {
      guard !finished, current() else { throw AppleShareError.retired }
      guard source.size <= remaining else { throw AppleShareError.limit }

      let folder = original.location(name)
      let capacity = try folder.resourceValues(forKeys: [
        .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
      ])
      guard let free = capacity.volumeAvailableCapacityForImportantUsage,
            let total = capacity.volumeTotalCapacity,
            source.size <= max(0, free - Int64(total) / 100) else { throw AppleShareError.space }
      try original.requireCurrent()
      let file = folder.appendingPathComponent(AppleShareInbox.fileName(manifest.names.count))
      guard AppleShareInbox.fm.createFile(atPath: file.path, contents: nil,
          attributes: AppleShareInbox.protection) else { throw AppleShareError.unavailable }
      let output = try FileHandle(forWritingTo: file)
      defer { try? output.close() }
      while true {
        let count = try autoreleasepool { () throws -> Int in
          guard let block = try source.handle.read(upToCount: 64 * 1024), !block.isEmpty else { return 0 }
          guard current() else { throw AppleShareError.retired }
          try original.requireCurrent()
          guard Int64(block.count) <= remaining else { throw AppleShareError.limit }
          try output.write(contentsOf: block)
          return block.count
        }
        if count == 0 { break }
        remaining -= Int64(count)
      }
      try output.synchronize()
      let displayName = suppliedName.map { ($0 as NSString).lastPathComponent } ?? ""
      manifest.names.append(displayName.isEmpty ? source.name : displayName)
    }

    func publish() throws {
      guard !finished, manifest.text != nil || !manifest.names.isEmpty else { throw AppleShareError.invalid }
      try original.requireCurrent()
      let file = original.location(name).appendingPathComponent(AppleShareInbox.manifestName)
      try JSONEncoder().encode(manifest).write(to: file, options: [.atomic, .completeFileProtection])
      try original.exchangeWithPending(name)
      finished = true
      original.discardReplacedCopy(name)
      try original.requireCurrent()
    }

    func discard() {
      guard !finished else { return }
      finished = true
      try? original.remove(name)
    }
  }

  final class Loan {
    let id: String
    let files: [[String: String]]
    let text: String?
    private let original: DirectoryGeneration

    fileprivate init(id: String, files: [[String: String]], text: String?, original: DirectoryGeneration) {
      self.id = id
      self.files = files
      self.text = text
      self.original = original
    }

    func release() throws { try original.remove(id) }
  }

  fileprivate final class DirectoryGeneration {
    private let url, reset: URL
    private let descriptor: Int32
    private let device: dev_t
    private let inode: ino_t

    init(url: URL, reset: URL) throws {
      let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw AppleShareInbox.ioError() }
      var info = stat()
      guard fstat(fd, &info) == 0 else {
        let error = AppleShareInbox.ioError()
        close(fd)
        throw error
      }
      self.url = url
      self.reset = reset
      descriptor = fd
      device = info.st_dev
      inode = info.st_ino
    }

    deinit { close(descriptor) }

    private var currentDirectory: Bool {
      var info = stat()
      return lstat(url.path, &info) == 0 && info.st_dev == device && info.st_ino == inode
    }

    func requireCurrent() throws {
      guard currentDirectory, !AppleShareInbox.fm.fileExists(atPath: reset.path) else {
        throw AppleShareError.retired
      }
    }

    func location(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: true) }

    func ensurePending() throws {
      try requireCurrent()
      if mkdirat(descriptor, AppleShareInbox.pending, 0o700) != 0 && errno != EEXIST {
        throw AppleShareInbox.ioError()
      }
    }

    func make(_ name: String) throws {
      try requireCurrent()
      guard mkdirat(descriptor, name, 0o700) == 0 else { throw AppleShareInbox.ioError() }
      do {
        try requireCurrent()
        try AppleShareInbox.fm.setAttributes(AppleShareInbox.protection, ofItemAtPath: location(name).path)
      } catch {
        try? remove(name)
        throw error
      }
    }

    func exchangeWithPending(_ name: String) throws {
      try requireCurrent()
      guard renameatx_np(descriptor, name, descriptor, AppleShareInbox.pending, UInt32(RENAME_SWAP)) == 0 else {
        throw AppleShareInbox.ioError()
      }
    }

    func discardReplacedCopy(_ name: String) {
      // Publication already happened. A cleanup retry only owns the old copy.
      let retired = "discard-" + UUID().uuidString
      if renameat(descriptor, name, descriptor, retired) == 0 {
        try? remove(retired)
      } else {
        try? remove(name)
      }
    }

    func remove(_ name: String) throws {
      // The reset owns the obsolete directory, including any unlinked loan.
      guard currentDirectory else { return }
      do {
        try AppleShareInbox.fm.removeItem(at: location(name))
      } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
          error.code == CocoaError.fileNoSuchFile.rawValue {
        return
      }
    }
  }
}
