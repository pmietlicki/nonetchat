@preconcurrency import AVFoundation
import CoreFoundation
import CoreVideo
import CryptoKit
import Darwin
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

/// The raster thread borrows copied pixels only. It cannot obtain the AVPlayer,
/// file, or loader. Synchronous retirement also fences an in-flight raster read.
private final class AppleRecordingTexture: NSObject, FlutterTexture, @unchecked Sendable {
  private let lock = NSLock()
  private var picture: CVPixelBuffer?
  private var retired = false

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock(); defer { lock.unlock() }
    return retired ? nil : picture.map { Unmanaged.passRetained($0) }
  }

  func publish(_ value: CVPixelBuffer) -> Bool {
    lock.lock(); defer { lock.unlock() }
    guard !retired else { return false }
    picture = value
    return true
  }

  func retire() {
    lock.lock(); defer { lock.unlock() }
    retired = true; picture = nil
  }
}

@MainActor final class AppleRecordingVideoPreview {
  private struct Purpose: Equatable, Sendable {
    let token: String, file: String
    init?(_ args: [String: Any]) {
      guard AppleRecordingVideoPreview.integer(args["version"]) == 2, args["kind"] as? String == "audioVideo",
            let token = args["playerToken"] as? String, LocalMediaOwnership.validToken(token),
            let file = args["fileId"] as? String, LocalMediaOwnership.validToken(file) else { return nil }
      self.token = token; self.file = file
    }
    var fields: [String: Any] { ["version": 2, "kind": "audioVideo", "playerToken": token, "fileId": file] }
  }
  private struct Media: Sendable {
    let loader: AppleRecordingAssetLoader
    let width: Int, height: Int
    let duration: Int64
  }
  @MainActor private final class Slot {
    let purpose: Purpose
    let file: RecordingOutputFile
    let bytes: Int, hash: String
    var opened: Media?, player: AVPlayer?, item: AVPlayerItem?, output: AVPlayerItemVideoOutput?
    var texture: AppleRecordingTexture?, textureID: Int64?
    var observer: Any?
    var opening = true, retired = false, seeking = false, playing = false, imageReady = false
    var proof: RecordingFileClosed?
    var openReply: FlutterResult?, seekReply: FlutterResult?, stop: FlutterResult?
    var released: Bool { proof?.released == true }
    init(_ purpose: Purpose, _ file: RecordingOutputFile, bytes: Int, hash: String) {
      self.purpose = purpose; self.file = file; self.bytes = bytes; self.hash = hash
    }
  }

  private let registry: FlutterTextureRegistry
  private let support: @MainActor () throws -> URL
  private let foreground: @MainActor () -> Bool
  private var slot: Slot?, lastReleased: Purpose?
  private var closing = false
  var onDrained: (@MainActor () -> Void)?

  init(registry: FlutterTextureRegistry, foreground: @escaping @MainActor () -> Bool,
       support: @escaping @MainActor () throws -> URL) {
    self.registry = registry; self.foreground = foreground; self.support = support
  }

  var isDrained: Bool { slot?.released ?? true }
  var available: Bool { !closing && AppleRecordingBridge.videoEnabled }

  @discardableResult func requestClose() -> Bool {
    closing = true
    if let slot { retire(slot) }
    return isDrained
  }

  func cancelClose() {
    if isDrained { closing = false }
  }

  func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    if call.method == "nonetApplePreviewCapabilities" { reply(available ? 2 : 0); return }
    guard let args = call.arguments as? [String: Any], let purpose = Purpose(args) else {
      reply(FlutterError(code: "UNAVAILABLE", message: "Invalid recording playback", details: nil)); return
    }
    if call.method == "nonetApplePreviewOpen" { open(purpose, args: args, reply: reply); return }
    if call.method == "nonetApplePreviewStop" {
      guard let slot, slot.purpose == purpose else {
        if slot == nil { lastReleased = purpose }
        reply(purpose.fields.merging(["released": true]) { _, new in new }); return
      }
      guard slot.stop == nil else { fail(purpose, released: slot.released, reply: reply); return }
      slot.stop = reply; retire(slot); return
    }
    guard let slot, slot.purpose == purpose, current(slot), let player = slot.player else {
      fail(purpose, released: self.slot?.purpose != purpose || self.slot?.released == true, reply: reply); return
    }
    if !foreground() { player.pause(); slot.playing = false }
    switch call.method {
    case "nonetApplePreviewState": state(slot, reply: reply)
    case "nonetApplePreviewPlay":
      guard foreground(), !slot.seeking else { fail(purpose, released: false, reply: reply); return }
      player.play(); slot.playing = true
      state(slot, reply: reply)
    case "nonetApplePreviewPause":
      player.pause(); slot.playing = false
      state(slot, reply: reply)
    case "nonetApplePreviewSeek":
      guard foreground(), !slot.seeking, let media = slot.opened,
            let position = Self.integer(args["positionUs"]),
            position >= 0, position <= media.duration else {
        fail(purpose, released: false, reply: reply); return
      }
      slot.seeking = true
      slot.seekReply = reply
      let time = CMTime(value: Int64(position), timescale: 1_000_000)
      player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, slot] finished in
        Task { @MainActor in
          guard let self, let reply = slot.seekReply else { return }
          slot.seekReply = nil
          slot.seeking = false
          if slot.retired { self.retire(slot) }
          if finished, self.current(slot) {
            if slot.imageReady { self.updatePicture(slot, allowPaused: true) }
            self.state(slot, reply: reply)
          } else { self.fail(purpose, released: slot.released, reply: reply) }
        }
      }
    default: reply(FlutterMethodNotImplemented)
    }
  }

  private func open(_ purpose: Purpose, args: [String: Any], reply: @escaping FlutterResult) {
    guard available, foreground(), lastReleased != purpose, isDrained,
          let path = args["path"] as? String, let root = try? support(),
          let account = args["fileAccount"] as? String, Self.hash(account),
          let binding = args["fileBinding"] as? String, Self.hash(binding),
          let hash = args["sha256"] as? String, Self.hash(hash),
          let bytes = Self.integer(args["bytes"]), bytes > 0,
          let budget = RecordingOutputFile.budget(args["fileBudget"]), bytes <= budget,
          let duration = Self.integer(args["durationMs"]), duration > 0,
          let descriptor = Self.integer(args["fileLock"]),
          let fd = Int32(exactly: descriptor), fd >= 0,
          Self.sameStorageLock(fd, in: root, account: account) else {
      fail(purpose, released: self.slot?.purpose != purpose || self.slot?.released == true, reply: reply); return
    }
    let file = RecordingOutputFile(support: root, path: path, accountHash: account, id: purpose.file,
      content: .audioVideo, access: .input, backup: { _ in true })
    let selected = Slot(purpose, file, bytes: bytes, hash: hash)
    selected.openReply = reply
    slot = selected
    Task.detached { [weak self] in
      let media = await Self.prepare(file, bytes: bytes, hash: hash, binding: binding, duration: duration)
      await self?.opened(selected, media: media)
    }
  }

  private nonisolated static func prepare(_ file: RecordingOutputFile, bytes: Int, hash: String,
    binding: String, duration: Int) async -> Media? {
    guard file.prepare(), file.byteCount == bytes, file.matchesBinding(binding),
          RecordingContainer.hasOnlyLocalReferences(file) else { return nil }
    var digest = SHA256(), offset = 0
    while offset < bytes {
      let capacity = min(bytes - offset, 64 * 1024)
      var block = Data(count: capacity)
      let size = block.withUnsafeMutableBytes { raw -> Int? in
        guard let base = raw.baseAddress else { return nil }
        return file.read(at: Int64(offset), into: base, count: capacity)
      }
      guard size == capacity else { return nil }
      digest.update(data: block); offset += capacity
    }
    guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == hash,
          file.readingCurrent else { return nil }
    let loader = AppleRecordingAssetLoader(file: file)
    do {
      let tracks = try await loader.asset.loadTracks(withMediaType: .video)
      let time = try await loader.asset.load(.duration)
      let playable = try await loader.asset.load(.isPlayable)
      if playable, tracks.count == 1, let track = tracks.first, let micros = Self.micros(time),
         micros > 0, (micros - 1) / 1000 + 1 == duration {
        let formats = try await track.load(.formatDescriptions)
        if formats.count == 1, let format = formats.first,
           CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264,
           file.readingCurrent {
          let dimensions = CMVideoFormatDescriptionGetDimensions(format)
          let width = Int(dimensions.width), height = Int(dimensions.height)
          if RecordingI420Layout(width: width, height: height) != nil {
            return Media(loader: loader, width: width, height: height, duration: micros)
          }
        }
      }
    } catch {}
    loader.close()
    return nil
  }

  private func opened(_ selected: Slot, media: Media?) {
    selected.opening = false; selected.opened = media
    guard let reply = selected.openReply else { retire(selected); return }
    selected.openReply = nil
    guard let media, current(selected), foreground() else {
      retire(selected)
      fail(selected.purpose, released: selected.released, reply: reply); return
    }
    let item = AVPlayerItem(asset: media.loader.asset)
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ])
    item.add(output)
    let player = AVPlayer(playerItem: item)
    let texture = AppleRecordingTexture()
    selected.player = player; selected.item = item; selected.output = output
    selected.texture = texture
    let id = registry.register(texture)
    #if os(iOS)
    let registered = id >= 0 // The pinned iOS engine starts at texture zero.
    #else
    let registered = id > 0
    #endif
    guard registered else {
      retire(selected)
      fail(selected.purpose, released: selected.released, reply: reply); return
    }
    selected.textureID = id
    // Same nominal cadence as the native live monitor camera.
    selected.observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
      queue: .main) { [weak self, weak selected] _ in
      MainActor.assumeIsolated {
        guard let selected else { return }
        self?.updatePicture(selected)
      }
    }
    state(selected, reply: reply)
  }

  private func updatePicture(_ selected: Slot, allowPaused: Bool = false) {
    guard current(selected), foreground(), selected.playing || allowPaused, let player = selected.player,
          let output = selected.output, let texture = selected.texture,
          let id = selected.textureID else { return }
    let time = player.currentTime()
    guard output.hasNewPixelBuffer(forItemTime: time),
          let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil),
          texture.publish(buffer) else { return }
    selected.imageReady = true
    registry.textureFrameAvailable(id)
  }

  private func state(_ selected: Slot, reply: FlutterResult) {
    guard current(selected), let media = selected.opened, let id = selected.textureID,
          let player = selected.player, player.status != .failed, selected.item?.status != .failed else {
      fail(selected.purpose, released: selected.released, reply: reply); return
    }
    let position = min(media.duration, max(0, Self.micros(player.currentTime()) ?? 0))
    let completed = position == media.duration
    if completed { selected.playing = false }
    reply(selected.purpose.fields.merging(["released": false, "ready": true, "failed": false,
      "playing": selected.playing, "completed": completed, "bytes": selected.bytes, "sha256": selected.hash,
      "durationUs": media.duration, "positionUs": position, "textureId": id,
      "width": media.width, "height": media.height, "imageReady": selected.imageReady]) { _, new in new })
  }

  private func retire(_ selected: Slot) {
    selected.retired = true
    selected.file.retireReads()
    selected.player?.pause(); selected.playing = false
    selected.item?.cancelPendingSeeks()
    selected.texture?.retire()
    if let id = selected.textureID {
      selected.textureID = nil
      registry.unregisterTexture(id)
    }
    if let observer = selected.observer {
      selected.observer = nil
      selected.player?.removeTimeObserver(observer)
    }
    guard !selected.opening, !selected.seeking else { return }
    if selected.proof == nil {
      if let output = selected.output { selected.item?.remove(output) }
      selected.player?.replaceCurrentItem(with: nil)
      selected.output = nil; selected.item = nil; selected.player = nil; selected.texture = nil
      selected.opened?.loader.close(); selected.opened = nil
      selected.proof = selected.file.finish(finalized: false)
    }
    if let reply = selected.stop {
      selected.stop = nil
      if selected.released {
        reply(selected.purpose.fields.merging(["released": true]) { _, new in new })
      } else { fail(selected.purpose, released: false, reply: reply) }
    }
    if selected.released { lastReleased = selected.purpose }
    if closing && isDrained { onDrained?() }
  }

  private func current(_ selected: Slot) -> Bool {
    !closing && slot === selected && !selected.retired && selected.file.readingCurrent
  }

  private func fail(_ purpose: Purpose, released: Bool, reply: FlutterResult) {
    reply(FlutterError(code: "UNAVAILABLE", message: "Recording playback unavailable",
      details: purpose.fields.merging(["released": released]) { _, new in new }))
  }

  private nonisolated static func integer(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
          !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
    return Int(number.stringValue)
  }

  private nonisolated static func micros(_ value: CMTime) -> Int64? {
    guard value.isNumeric, value.epoch == 0 else { return nil }
    let scaled = CMTimeConvertScale(value, timescale: 1_000_000, method: .roundTowardZero)
    return scaled.isNumeric ? scaled.value : nil
  }

  private static func hash(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private static func sameStorageLock(_ fd: Int32, in root: URL, account: String) -> Bool {
    let path = root.appendingPathComponent(".NoNetChatRecordings_\(account).lock").path
    var expected = stat(), actual = stat()
    return lstat(path, &expected) == 0 && fstat(fd, &actual) == 0 &&
      (expected.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) &&
      expected.st_dev == actual.st_dev && expected.st_ino == actual.st_ino
  }
}
