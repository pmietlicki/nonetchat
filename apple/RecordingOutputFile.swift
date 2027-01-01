import Foundation
import func CoreFoundation.CFGetTypeID
import func CoreFoundation.CFBooleanGetTypeID
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct RecordingFileClosed: Equatable, Sendable {
  let released: Bool
  /// Byte-stream finalization only. A codec inspector must still establish
  /// media/container validity before this file can enter playable history.
  let valid: Bool
  let bytes: Int
  let byteLimit: Bool
  init(released: Bool, valid: Bool, bytes: Int, byteLimit: Bool = false) {
    self.released = released; self.valid = valid; self.bytes = bytes; self.byteLimit = byteLimit
  }
}

enum RecordingFileContent: Sendable {
  case audio, audioVideo
  var filename: String { self == .audio ? "audio.m4a" : "video.mp4" }
}

enum RecordingFileAccess: Sendable { case output, input }

enum RecordingAacProfile: Sendable {
  case monitor, voiceMemo

  var sampleRate: Int { self == .voiceMemo ? 44_100 : 16_000 }
  var bitRate: Int { self == .voiceMemo ? 64_000 : 20_000 }
}

/// The local memo marker and the already borrowed account lock must agree.
struct RecordingMemoFileLoan: Sendable {
  let binding: String
  let descriptor: Int32

  init?(binding: String, descriptor: Int32) {
    guard binding.utf8.count == 64,
          binding.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
          descriptor >= 0 else { return nil }
    self.binding = binding
    self.descriptor = descriptor
  }
}

/// The segmented writer's IO state, independent of its SDK callback adapter.
/// Initialization and complete media segments form one immutable prefix. A
/// quota stop may keep that prefix; IO/order failures may never validate it.
final class RecordingSegmentOutput: @unchecked Sendable {
  private let lock = NSLock()
  private let file: RecordingOutputFile
  private let stop: @Sendable () -> Void
  private var sealed = false, failed = false, limited = false
  private var initializations = 0, media = 0
  init(file: RecordingOutputFile, stop: @escaping @Sendable () -> Void) {
    self.file = file; self.stop = stop
  }
  func append(_ data: Data, initialization: Bool) {
    var mustStop = false
    lock.lock(); defer { lock.unlock(); if mustStop { stop() } }
    guard !sealed, !failed, !limited else { return }
    guard initialization ? initializations == 0 && media == 0 : initializations == 1 && media < Int.max else {
      failed = true; mustStop = true; return
    }
    guard file.append(data) else {
      limited = file.byteLimit
      failed = !limited
      mustStop = true; return
    }
    if initialization { initializations += 1 } else { media += 1 }
  }
  func reject() {
    lock.lock()
    let notify = !sealed && !failed
    if !sealed { failed = true }
    lock.unlock()
    if notify { stop() }
  }
  func seal() -> (valid: Bool, initializations: Int, media: Int) {
    lock.lock(); defer { lock.unlock() }
    sealed = true
    return (!failed && initializations == 1 && media > 0, initializations, media)
  }
}

/// Independent of Flutter/WebRTC. Every mutable field and syscall is protected
/// by lock; injected calls must preserve the same synchronous POSIX semantics.
/// No SDK sees this descriptor. An uncertain close is never retried: the
/// descriptor number may already have been reused by another thread.
final class RecordingOutputFile: @unchecked Sendable {
  // MonitorRecording.maxAccountBytes / FileTransferLayout.maxNativeBytes.
  static let maxAccountBytes = 2_000_000_000
  static func budget(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          !["f", "d"].contains(String(cString: number.objCType)),
          let bytes = Int(number.stringValue), bytes > 0, bytes <= maxAccountBytes else { return nil }
    return bytes
  }
  struct Calls: Sendable {
    var write: @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { fd, data, count in
      #if canImport(Darwin)
      return Darwin.write(fd, data, count)
      #else
      return Glibc.write(fd, data, count)
      #endif
    }
    var sync: @Sendable (Int32) -> Int32 = { fsync($0) }
    var close: @Sendable (Int32) -> Int32 = {
      #if canImport(Darwin)
      return Darwin.close($0)
      #else
      return Glibc.close($0)
      #endif
    }
  }

  private struct Pin {
    let fd: Int32
    let url: URL
    let identity: stat
    let directory: Bool
  }
  private let lock = NSLock()
  private let support: URL
  private let path: String, account: String, id: String
  let content: RecordingFileContent
  let audioProfile: RecordingAacProfile
  private let memoBinding: String?
  private var memoDescriptor: Int32?
  private let access: RecordingFileAccess
  private let maximumBytes: Int?
  private let backup: @Sendable (URL) -> Bool
  private let calls: Calls
  private var pins: [Pin] = []
  private var marker: Data?
  private var markerFD: Int32?
  private var outputFD: Int32?
  private var attempted = false, sealed = false, failed = false, uncertain = false
  private var created = false, count = 0
  private var result: RecordingFileClosed?
  private var readingRetired = false
  private var limitReached = false

  init(support: URL, path: String, accountHash: String, id: String,
       content: RecordingFileContent = .audio,
       access: RecordingFileAccess = .output,
       maximumBytes: Int? = nil, memoLoan: RecordingMemoFileLoan? = nil,
       backup: @escaping @Sendable (URL) -> Bool, calls: Calls = Calls()) {
    // The caller owns the canonical app-support root. Keep its POSIX spelling
    // for the exact path check and the original descriptor checks.
    self.support = support
    self.path = path; account = accountHash; self.id = id
    self.content = content
    self.access = access
    self.maximumBytes = maximumBytes
    audioProfile = memoLoan == nil ? .monitor : .voiceMemo
    memoBinding = memoLoan?.binding
    // Duplicate the original descriptor before a caller can yield to its worker.
    memoDescriptor = memoLoan.map { fcntl($0.descriptor, F_DUPFD_CLOEXEC, 0) }
    self.backup = backup; self.calls = calls
  }

  /// Exactly one acquisition attempt. Even failed partial acquisition remains
  /// owned by this instance until finish() has closed every acquired handle.
  func prepare() -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !attempted, !sealed, !(access == .input && readingRetired) else { return false }
    attempted = true
    guard access == .input || (maximumBytes.map { $0 > 0 && $0 <= Self.maxAccountBytes } ?? false) else {
      failed = true; return false
    }
    guard support.isFileURL, Self.valid(account, count: 64, alphabet: "0123456789abcdef"),
          Self.valid(id, count: 24, alphabet: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"),
          !path.contains("\0") else { failed = true; return false }
    if memoBinding != nil {
      guard content == .audio, let descriptor = memoDescriptor, descriptor >= 0 else {
        failed = true; return false
      }
      memoDescriptor = nil // The pin owns either the handle or the failed close.
      guard pin(descriptor, at: support.appendingPathComponent(".NoNetChatRecordings_\(account).lock"),
                directory: false), unchanged(), flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        failed = true; return false
      }
    }
    let directory = support.appendingPathComponent("NoNetChatRecordings", isDirectory: true)
      .appendingPathComponent(account, isDirectory: true).appendingPathComponent(id, isDirectory: true)
    guard path == directory.appendingPathComponent(content.filename).path else { failed = true; return false }
    guard pin(open(support.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
              at: support, directory: true) else { failed = true; return false }
    var current = support
    for component in ["NoNetChatRecordings", account, id] {
      current.appendPathComponent(component, isDirectory: true)
      guard let parent = pins.last?.fd,
            pin(openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC),
                at: current, directory: true) else { failed = true; return false }
    }
    guard let parent = pins.last?.fd, unchanged() else { failed = true; return false }
    // The metadata verifier may invoke application code in a fake/native
    // adapter. Allow retirement during it, then revalidate the original pins.
    lock.unlock()
    let protected = backup(directory)
    lock.lock()
    guard !sealed, protected, unchanged(),
          pin(openat(parent, ".owner", O_RDONLY | O_NOFOLLOW | O_CLOEXEC),
              at: directory.appendingPathComponent(".owner"), directory: false) else {
      failed = true; return false
    }
    markerFD = pins.last?.fd
    guard let bytes = readMarker(), matchesMarker(bytes) else {
      failed = true; return false
    }
    marker = bytes
    let flags = access == .output ? O_WRONLY | O_CREAT | O_EXCL : O_RDONLY
    guard unchanged(),
          pin(openat(parent, content.filename, flags | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)),
              at: directory.appendingPathComponent(content.filename), directory: false) else {
      failed = true; return false
    }
    outputFD = pins.last?.fd
    created = true
    if access == .input {
      guard let size = pins.last?.identity.st_size, size > 0, size <= Int.max,
            memoBinding == nil || maximumBytes.map({ size <= $0 }) == true else {
        failed = true; return false
      }
      count = Int(size)
    }
    guard let fd = outputFD, (access == .input || fchmod(fd, mode_t(0o600)) == 0),
          unchanged(), readMarker() == marker else { failed = true; return false }
    return true
  }

  /// Called only by the encoder worker/delegate, never the RTP callback. The
  /// lock covers validation and every partial write, so finish cannot overtake.
  func append(_ data: Data) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard access == .output, !sealed, !failed, created, let fd = outputFD else { return false }
    guard !data.isEmpty, data.count <= Int.max - count,
          unchanged(), readMarker() == marker else { failed = true; return false }
    guard !limitReached else { return false }
    // One complete encoder segment or nothing. No guessed footer allowance,
    // partial segment, or later smaller segment may extend this prefix.
    guard let maximumBytes, data.count <= maximumBytes - count else {
      limitReached = true; return false
    }
    let written = data.withUnsafeBytes { bytes -> Bool in
      guard let base = bytes.baseAddress else { return false }
      var offset = 0
      while offset < bytes.count {
        let size = calls.write(fd, base.advanced(by: offset), bytes.count - offset)
        if size < 0, errno == EINTR { continue } // No bytes were transferred.
        guard size > 0, size <= bytes.count - offset else { return false }
        offset += size
        count += size
      }
      return true
    }
    let intact = written && unchanged() && readMarker() == marker
    if !intact { failed = true }
    return intact
  }

  /// Read-only callback IO. The SDK receives an owned byte source, never a URL
  /// or descriptor. A cancellation fences reads but leaves close to its owner.
  func read(at offset: Int64, into buffer: UnsafeMutableRawPointer, count requested: Int) -> Int? {
    lock.lock(); defer { lock.unlock() }
    guard access == .input, !readingRetired, !sealed, !failed, created,
          let fd = outputFD, offset >= 0, offset <= count, requested >= 0,
          unchanged(), readMarker() == marker else { return nil }
    let available = min(requested, count - Int(offset))
    var total = 0
    while total < available {
      let size = pread(fd, buffer.advanced(by: total), available - total, off_t(offset) + off_t(total))
      if size < 0, errno == EINTR { continue }
      guard size > 0, size <= available - total else { failed = true; return nil }
      total += size
    }
    guard unchanged(), readMarker() == marker else { failed = true; return nil }
    return total
  }

  var byteCount: Int {
    lock.lock(); defer { lock.unlock() }; return count
  }

  var byteLimit: Bool {
    lock.lock(); defer { lock.unlock() }; return limitReached
  }

  var readingCurrent: Bool {
    lock.lock(); defer { lock.unlock() }
    return access == .input && created && !readingRetired && !sealed && !failed
  }

  func matchesBinding(_ binding: String) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard access == .input, created, !readingRetired, !sealed, !failed,
          Self.valid(binding, count: 64, alphabet: "0123456789abcdef"), let marker else { return false }
    return marker.suffix(66) == Data((binding + "\"}").utf8)
  }

  func retireReads() {
    lock.lock(); defer { lock.unlock() }; readingRetired = true
  }

  func finish(finalized: Bool) -> RecordingFileClosed {
    lock.lock(); defer { lock.unlock() }
    if let result { return result }
    sealed = true
    // Content failure is separate from resource release. A short/failed file
    // can be deleted after positive closure, but cannot become playable.
    if !finalized || !created || count == 0 || !unchanged() || readMarker() != marker { failed = true }
    if access == .output, let fd = outputFD, calls.sync(fd) != 0 { failed = true }
    outputFD = nil; markerFD = nil
    for pinned in pins.reversed() {
      if calls.close(pinned.fd) != 0 { uncertain = true }
    }
    // No later code, including deinit, may touch one of these integer handles.
    pins.removeAll()
    if let descriptor = memoDescriptor, descriptor >= 0, calls.close(descriptor) != 0 { uncertain = true }
    memoDescriptor = nil
    let done = RecordingFileClosed(released: !uncertain, valid: !uncertain && !failed,
      bytes: count, byteLimit: limitReached)
    result = done
    return done
  }

  private func pin(_ fd: Int32, at url: URL, directory: Bool) -> Bool {
    guard fd >= 0 else { return false }
    var identity = stat()
    guard fstat(fd, &identity) == 0 else {
      if calls.close(fd) != 0 { uncertain = true }
      return false
    }
    pins.append(Pin(fd: fd, url: url, identity: identity, directory: directory))
    let kind = identity.st_mode & mode_t(S_IFMT)
    return kind == mode_t(directory ? S_IFDIR : S_IFREG) && (directory || identity.st_nlink == 1)
  }

  private func unchanged() -> Bool {
    for p in pins {
      var handle = stat(), name = stat()
      guard fstat(p.fd, &handle) == 0, lstat(p.url.path, &name) == 0,
            handle.st_dev == p.identity.st_dev, handle.st_ino == p.identity.st_ino,
            name.st_dev == handle.st_dev, name.st_ino == handle.st_ino,
            (name.st_mode & mode_t(S_IFMT)) == mode_t(p.directory ? S_IFDIR : S_IFREG),
            p.directory || (name.st_nlink == 1 && handle.st_nlink == 1) else { return false }
      if p.fd == outputFD, handle.st_size != count { return false }
      if access == .input, p.fd == outputFD {
        #if canImport(Darwin)
        guard handle.st_mtimespec.tv_sec == p.identity.st_mtimespec.tv_sec,
              handle.st_mtimespec.tv_nsec == p.identity.st_mtimespec.tv_nsec else { return false }
        #else
        guard handle.st_mtim.tv_sec == p.identity.st_mtim.tv_sec,
              handle.st_mtim.tv_nsec == p.identity.st_mtim.tv_nsec else { return false }
        #endif
      }
    }
    return true
  }

  private func readMarker() -> Data? {
    guard let fd = markerFD else { return nil }
    // Exact same bounded representation as Windows CheckMarker; do not parse
    // arbitrary JSON or add a guessed length allowance to this local marker.
    let length = markerPrefix.utf8.count + 64 + 2
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_size == length else { return nil }
    var data = Data(count: length)
    let complete = data.withUnsafeMutableBytes { bytes -> Bool in
      guard let base = bytes.baseAddress else { return false }
      var offset = 0
      while offset < bytes.count {
        let size = pread(fd, base.advanced(by: offset), bytes.count - offset, off_t(offset))
        if size < 0, errno == EINTR { continue }
        guard size > 0, size <= bytes.count - offset else { return false }
        offset += size
      }
      return true
    }
    return complete ? data : nil
  }

  private var markerPrefix: String {
    if memoBinding != nil {
      return "{\"version\":3,\"account\":\"\(account)\",\"id\":\"\(id)\",\"purpose\":\"voiceMemo\",\"binding\":\""
    }
    return "{\"version\":1,\"account\":\"\(account)\",\"id\":\"\(id)\",\"binding\":\""
  }

  private func matchesMarker(_ data: Data) -> Bool {
    let prefix = Data(markerPrefix.utf8)
    guard data.count == prefix.count + 64 + 2, data.prefix(prefix.count) == prefix,
          data.suffix(2) == Data("\"}".utf8) else { return false }
    let binding = data.dropFirst(prefix.count).prefix(64)
    if let memoBinding { return binding.elementsEqual(memoBinding.utf8) }
    return binding.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func valid(_ value: String, count: Int, alphabet: String) -> Bool {
    value.utf8.count == count && value.utf8.allSatisfy { alphabet.utf8.contains($0) }
  }

  deinit {
    // Last resort only; never returns a release proof and never retries one
    // of the uncertain descriptors already consumed by explicit finish.
    for p in pins.reversed() { _ = calls.close(p.fd) }
    if let descriptor = memoDescriptor, descriptor >= 0 { _ = calls.close(descriptor) }
  }
}
