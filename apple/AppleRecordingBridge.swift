import Foundation
import CoreFoundation
import CryptoKit
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

/// The local channel belongs to the same engine as its native disclosure and
/// observed WebRTC publication. It never uses the SDK's shared singleton.
@MainActor final class AppleRecordingBridge {
  // Enabled for the controlled Apple short and for a release after its
  // approval. Ordinary builds keep the existing audio capability.
  static var videoEnabled: Bool {
    #if NONETCHAT_APPLE_VIDEO_RECORDING
    return true
    #else
    return false
    #endif
  }

  private struct Binding: Equatable, Sendable {
    let id: Int, token: String, file: String
    let session: String, account: String, recording: String
    let kind: LocalMediaHost.RecordingKind
    var fields: [String: Any] {
      var fields: [String: Any] = ["version": kind == .audio ? 3 : 4,
       "recorderId": id, "nonetToken": token, "fileId": file,
       "localMediaToken": session, "localMediaAccount": account,
       "localRecordingToken": recording]
      if kind == .audioVideo { fields["recordingKind"] = kind.rawValue }
      return fields
    }
    init?(_ args: [String: Any]) {
      guard let version = Self.integer(args["version"]),
            let id = Self.integer(args["recorderId"]), id >= 0, id < Int(Int32.max),
            let token = args["nonetToken"] as? String, LocalMediaOwnership.validToken(token),
            let file = args["fileId"] as? String, LocalMediaOwnership.validToken(file),
            let session = args["localMediaToken"] as? String, LocalMediaOwnership.validToken(session),
            let recording = args["localRecordingToken"] as? String, LocalMediaOwnership.validToken(recording),
            let account = args["localMediaAccount"] as? String, !account.isEmpty,
            account.utf16.count <= 256, !account.utf16.contains(0) else { return nil }
      switch version {
      case 3 where args["recordingKind"] == nil: kind = .audio
      case 4 where args["recordingKind"] as? String == "audioVideo": kind = .audioVideo
      default: return nil
      }
      self.id = id; self.token = token; self.file = file
      self.session = session; self.account = account; self.recording = recording
    }
    private static func integer(_ value: Any?) -> Int? {
      guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
            let result = Int(n.stringValue) else { return nil }
      return result
    }
  }
  @MainActor private final class Slot {
    let binding: Binding
    var owner: RecordingCaptureOwner?
    var directory: ReceivedRecordingSources?
    var start: FlutterResult?, stop: FlutterResult?
    init(_ binding: Binding) { self.binding = binding }
    var released: Bool { owner?.released ?? true }
  }
  private struct InspectionBinding: Equatable, Sendable {
    let token: String, file: String
    let kind: LocalMediaHost.RecordingKind
    let voiceMemo: Bool, memoPrefix: Bool
    var fields: [String: Any] {
      var fields: [String: Any] = ["version": kind == .audio ? 1 : 2,
        "requestToken": token, "fileId": file]
      if kind == .audioVideo { fields["recordingKind"] = kind.rawValue }
      if voiceMemo { fields["filePurpose"] = "voiceMemo" }
      if memoPrefix { fields["recoverMemoPrefix"] = true }
      return fields
    }
    init?(_ args: [String: Any]) {
      guard let version = args["version"] as? NSNumber,
            CFGetTypeID(version) != CFBooleanGetTypeID(),
            let token = args["requestToken"] as? String, LocalMediaOwnership.validToken(token),
            let file = args["fileId"] as? String, LocalMediaOwnership.validToken(file) else { return nil }
      if version.stringValue == "1", args["recordingKind"] == nil { kind = .audio }
      else if version.stringValue == "2", args["recordingKind"] as? String == "audioVideo" { kind = .audioVideo }
      else { return nil }
      if let purpose = args["filePurpose"] {
        guard kind == .audio, purpose as? String == "voiceMemo" else { return nil }
        voiceMemo = true
      } else { voiceMemo = false }
      if let recovery = args["recoverMemoPrefix"] {
        guard voiceMemo, let flag = recovery as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              flag.boolValue else { return nil }
        memoPrefix = true
      } else { memoPrefix = false }
      self.token = token; self.file = file
    }
  }
  private enum InspectionResult: Sendable {
    case audio(AppleAacInspectionResult, sha256: String?)
    case video(AppleVideoInspectionResult)

    var file: RecordingFileClosed {
      switch self {
      case .audio(let result, _): return result.file
      case .video(let result): return result.file
      }
    }

    var fields: [String: Any]? {
      switch self {
      case .audio(let result, let sha256):
        guard var fields = result.metadata?.fields else { return nil }
        if let sha256 { fields["sha256"] = sha256 }
        if let recovery = result.recovered {
          let offsets = recovery.durationWords.map { Int64($0.offset) }
          let words = Data(recovery.durationWords.flatMap { $0.bytes })
          fields["sourceBytes"] = recovery.sourceBytes
          fields["recoveredSha256"] = recovery.sha256
          fields["durationOffsets"] = FlutterStandardTypedData(int64: offsets.withUnsafeBytes { Data($0) })
          fields["durationBytes"] = FlutterStandardTypedData(bytes: words)
        }
        return fields
      case .video(let result): return result.metadata?.fields
      }
    }
  }
  @MainActor private final class Inspection {
    let binding: InspectionBinding
    let file: RecordingOutputFile?
    var result: InspectionResult?
    var retired = false
    var reply: FlutterResult?, stop: FlutterResult?
    init(_ binding: InspectionBinding, file: RecordingOutputFile? = nil) {
      self.binding = binding; self.file = file
    }
    var released: Bool { file == nil || result?.file.released == true }
  }
  private let channel: FlutterMethodChannel
  private let host: LocalMediaHost
  private let audio: AppleRegisteredAudioSource?
  private let preview: AppleRecordingVideoPreview?
  private let support: @MainActor () throws -> URL
  private var slot: Slot?
  private var inspection: Inspection?
  private let reading = DispatchQueue(label: "fr.pmietlicki.nonetchat.recording-inspection")
  private var calls = 0, closing = false, detached = false
  var onDrained: (@MainActor () -> Void)?

  init(messenger: FlutterBinaryMessenger, host: LocalMediaHost,
       audio: AppleRegisteredAudioSource?,
       textures: FlutterTextureRegistry? = nil,
       support: @escaping @MainActor () throws -> URL = {
         try RecordingBackupPolicy.applicationSupportDirectory()
       }) {
    self.host = host; self.audio = audio; self.support = support
    preview = textures.map { registry in
      AppleRecordingVideoPreview(registry: registry, foreground: { [weak host] in
        host?.foreground == true
      }, support: support)
    }
    channel = FlutterMethodChannel(name: "fr.pmietlicki.nonetchat/monitor_recordings",
      binaryMessenger: messenger)
    preview?.onDrained = { [weak self] in self?.drained() }
    channel.setMethodCallHandler { [weak self] call, result in
      Task { @MainActor in
        guard let self, !self.detached else { return }
        self.calls += 1
        self.handle(call) { [self] value in
          result(value)
          self.calls -= 1
          self.drained()
        }
      }
    }
  }

  var isDrained: Bool {
    calls == 0 && (slot?.released ?? true) && (inspection?.released ?? true) && (preview?.isDrained ?? true)
  }
  func owns(_ key: LocalMediaHost.Key, nonce: String) -> Bool {
    guard let slot, !slot.released else { return false }
    return slot.binding.session == key.token && slot.binding.account == key.account &&
      slot.binding.recording == nonce
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    if call.method == "recordingCapabilities" {
      // API-v3 requires the original reserved-byte budget before output; it includes
      // owned output, callback-only file
      // inspection and the existing scoped Darwin preview. A probe does not
      // acquire a receiver, disclosure, file, permission or microphone.
      reply(!closing && !detached && audio?.isRegistered == true ? 3 : 0); return
    }
    if call.method == "recordingVideoCapabilities" {
      reply(!closing && !detached && preview?.available == true && audio?.isRegistered == true ? 4 : 0)
      return
    }
    if call.method.hasPrefix("nonetApplePreview") {
      guard let preview else { reply(FlutterMethodNotImplemented); return }
      preview.handle(call, reply: reply); return
    }
    if call.method == "nonetAppleInspectCapabilities" { reply(closing || detached ? 0 : 1); return }
    if ["nonetAppleInspectAudio", "nonetAppleInspectMedia", "nonetAppleInspectMemoPrefix",
        "nonetAppleInspectStop"].contains(call.method) {
      guard let args = call.arguments as? [String: Any], let binding = InspectionBinding(args) else {
        reply(FlutterError(code: "UNAVAILABLE", message: "Invalid recording inspection", details: nil)); return
      }
      let operation = binding.memoPrefix ? "nonetAppleInspectMemoPrefix" :
        binding.kind == .audio ? "nonetAppleInspectAudio" : "nonetAppleInspectMedia"
      if call.method == "nonetAppleInspectStop" { stopInspection(binding, reply: reply) }
      else if call.method == operation { inspect(args, binding: binding, reply: reply) }
      else { inspectionFailure(reply, binding, released: inspection?.binding != binding || inspection?.released == true) }
      return
    }
    guard ["recordingStart", "recordingState", "recordingStop"].contains(call.method) else {
      reply(FlutterMethodNotImplemented); return
    }
    guard let args = call.arguments as? [String: Any], let binding = Binding(args) else {
      reply(FlutterError(code: "UNAVAILABLE", message: "Invalid local recording purpose", details: nil)); return
    }
    switch call.method {
    case "recordingStart": start(args, binding: binding, reply: reply)
    case "recordingStop": stop(binding, reply: reply)
    default:
      guard let slot, slot.binding == binding, let owner = slot.owner else {
        failure(reply, binding, released: true); return
      }
      let active = owner.refresh()
      reply(proof(slot, extra: ["active": active, "failed": owner.failed || (!active && !owner.finalized)]))
    }
  }

  private func start(_ args: [String: Any], binding: Binding, reply: @escaping FlutterResult) {
    guard !closing, !detached, (inspection?.released ?? true), let audio, audio.isRegistered,
          binding.kind == .audio || preview?.available == true,
          let key = host.binding(token: binding.session, account: binding.account),
          host.permitsRecording(key, nonce: binding.recording, kind: binding.kind, acquiring: true),
          let peer = args["peerConnectionId"] as? String,
          let receiver = args["receiverId"] as? String,
          let track = args["trackId"] as? String,
          let path = args["path"] as? String else {
      failure(reply, binding, released: slot?.binding != binding || slot?.released == true); return
    }
    if let previous = slot {
      guard previous.binding != binding, previous.released else {
        failure(reply, binding, released: previous.binding != binding || previous.released); return
      }
    }
    guard let budget = RecordingOutputFile.budget(args["fileBudget"]) else {
      failure(reply, binding, released: true); return
    }
    let selected = Slot(binding)
    slot = selected // Retirement is indexed before any asynchronous preparation.
    selected.start = reply
    let allowed: @MainActor () -> Bool = { [weak self, weak selected, weak key] in
      guard let self, let selected, let key,
            !self.closing, !self.detached, self.slot === selected else { return false }
      return self.host.permitsRecording(key, nonce: binding.recording, kind: binding.kind,
        acquiring: selected.owner?.stage != .active)
    }
    let directory = audio.directory(current: allowed, includeVideo: binding.kind == .audioVideo)
    selected.directory = directory
    let owner = RecordingCaptureOwner(permitted: allowed, borrow: {
      guard let source = directory.borrow(peerID: peer, receiverID: receiver, trackID: track) else { return nil }
      if binding.kind == .audio { return AppleRecordingCaptureSource(selected: source) }
      guard let receiver = args["videoReceiverId"] as? String, let track = args["videoTrackId"] as? String,
            let video = directory.borrow(peerID: peer, receiverID: receiver, trackID: track) else { return nil }
      return AppleRecordingCaptureSource(selected: source, selectedVideo: video)
    }, writer: { [support] source in
      guard let source = source as? AppleRecordingCaptureSource, source.isCurrent,
            let root = try? support() else { return nil }
      let account = SHA256.hash(data: Data(binding.account.utf8)).map { String(format: "%02x", $0) }.joined()
      let file = RecordingOutputFile(support: root, path: path, accountHash: account, id: binding.file,
        content: binding.kind == .audio ? .audio : .audioVideo, maximumBytes: budget,
        backup: { leaf in
          // Native storage already protected all three levels before reserving
          // its marker. Re-read uncached flags immediately before file creation.
          for value in [leaf, leaf.deletingLastPathComponent(), leaf.deletingLastPathComponent().deletingLastPathComponent()] {
            var directory = value
            directory.removeAllCachedResourceValues()
            guard (try? directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true else { return false }
          }
          return true
        })
      return AppleRecordingCaptureWriter(source: source, file: file)
    }, changed: { [weak self, weak selected] in
      guard let self, let selected else { return }
      self.changed(selected)
    })
    selected.owner = owner
    _ = owner.start()
    changed(selected)
  }

  private func stop(_ binding: Binding, reply: @escaping FlutterResult) {
    guard let selected = slot, selected.binding == binding else {
      if slot?.released ?? true { slot = Slot(binding) }
      reply(binding.fields.merging(["released": true, "finalized": false]) { _, new in new }); return
    }
    guard selected.stop == nil else {
      failure(reply, binding, released: selected.released); return
    }
    selected.stop = reply
    selected.owner?.stop()
    changed(selected)
  }

  private func proof(_ selected: Slot, extra: [String: Any] = [:]) -> [String: Any] {
    selected.binding.fields.merging(["released": selected.released,
      "finalized": selected.owner?.finalized ?? false, "bytes": selected.owner?.bytes ?? 0,
      "completion": selected.owner?.byteLimit == true ? "byteLimit" : NSNull()]) { _, new in new }
      .merging(extra) { _, new in new }
  }

  private func failure(_ reply: FlutterResult, _ binding: Binding, released: Bool) {
    reply(FlutterError(code: "UNAVAILABLE", message: "Local recording unavailable",
      details: binding.fields.merging(["released": released, "finalized": false]) { _, new in new }))
  }

  private func changed(_ selected: Slot) {
    guard slot === selected else { return }
    if let reply = selected.start, selected.owner?.stage == .active {
      selected.start = nil; reply(proof(selected, extra: ["started": true]))
    } else if let reply = selected.start,
              selected.owner?.stage == .stopping || selected.released {
      selected.start = nil; failure(reply, selected.binding, released: selected.released)
    }
    if selected.released {
      selected.directory?.retire(); selected.directory = nil
      if let reply = selected.stop { selected.stop = nil; reply(proof(selected)) }
    }
    drained()
  }

  private func drained() { if closing && isDrained { onDrained?() } }
  func requestClose() -> Bool {
    closing = true
    preview?.requestClose()
    slot?.owner?.stop()
    inspection?.retired = true
    inspection?.file?.retireReads()
    return isDrained
  }
  func cancelClose() -> Bool {
    guard !detached, isDrained else { return false }
    preview?.cancelClose()
    closing = false; return true
  }
  func detach() -> Bool {
    guard isDrained else { return false }
    detached = true; closing = true
    preview?.onDrained = nil
    channel.setMethodCallHandler(nil); onDrained = nil
    return true
  }

  private func inspectionProof(_ job: Inspection) -> [String: Any] {
    job.binding.fields.merging(["released": job.released]) { _, new in new }
  }

  private func inspectionFailure(_ reply: FlutterResult, _ binding: InspectionBinding, released: Bool) {
    reply(FlutterError(code: "UNAVAILABLE", message: "Local recording inspection unavailable",
      details: binding.fields.merging(["released": released]) { _, new in new }))
  }

  private func inspect(_ args: [String: Any], binding: InspectionBinding, reply: @escaping FlutterResult) {
    guard !closing, !detached, (slot?.released ?? true),
          let path = args["path"] as? String, let root = try? support() else {
      inspectionFailure(reply, binding, released: true); return
    }
    if let previous = inspection {
      guard previous.binding != binding, previous.released else {
        inspectionFailure(reply, binding, released: previous.binding != binding || previous.released); return
      }
    }
    let prefix = root.appendingPathComponent("NoNetChatRecordings", isDirectory: true).path + "/"
    guard path.hasPrefix(prefix) else { inspectionFailure(reply, binding, released: true); return }
    let parts = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
    let content: RecordingFileContent = binding.kind == .audio ? .audio : .audioVideo
    guard parts.count == 3, parts[1] == binding.file, parts[2] == content.filename else {
      inspectionFailure(reply, binding, released: true); return
    }
    let budget: Int?
    let loan: RecordingMemoFileLoan?
    let memo: (bytes: Int, sha256: String)?
    if binding.voiceMemo {
      guard args["fileAccount"] as? String == String(parts[0]),
            let hash = args["fileBinding"] as? String, let sha256 = args["sha256"] as? String,
            let originalBudget = RecordingOutputFile.budget(args["fileBudget"]),
            let bytes = RecordingOutputFile.budget(args["bytes"]), bytes <= originalBudget,
            let descriptor = args["fileLock"] as? NSNumber,
            CFGetTypeID(descriptor) != CFBooleanGetTypeID(),
            let fd = Int32(descriptor.stringValue),
            let original = RecordingMemoFileLoan(binding: hash, descriptor: fd) else {
        inspectionFailure(reply, binding, released: true); return
      }
      budget = originalBudget; loan = original; memo = (bytes, sha256)
    } else {
      budget = nil; loan = nil; memo = nil
    }
    // Read-only verification does not grant a new writing/backup capability.
    let file = RecordingOutputFile(support: root, path: path, accountHash: String(parts[0]),
      id: binding.file, content: content, access: .input, maximumBytes: budget,
      memoLoan: loan, backup: { _ in true })
    let job = Inspection(binding, file: file)
    inspection = job; job.reply = reply
    if content == .audio {
      reading.async {
        let proof = AppleAacInspection.read(file, memo: memo, recovering: binding.memoPrefix)
        Task { @MainActor [weak self] in self?.inspected(job, result: .audio(proof, sha256: memo?.sha256)) }
      }
    } else {
      Task.detached { [weak self] in
        let proof = await AppleVideoInspection.read(file)
        await self?.inspected(job, result: .video(proof))
      }
    }
  }

  private func stopInspection(_ binding: InspectionBinding, reply: @escaping FlutterResult) {
    guard let job = inspection, job.binding == binding else {
      if inspection?.released ?? true { inspection = Inspection(binding) }
      reply(binding.fields.merging(["released": true]) { _, new in new }); return
    }
    guard job.stop == nil else { inspectionFailure(reply, binding, released: job.released); return }
    job.retired = true; job.stop = reply; job.file?.retireReads()
    finishInspection(job)
  }

  private func inspected(_ job: Inspection, result: InspectionResult) {
    guard inspection === job, job.result == nil else { return }
    job.result = result
    finishInspection(job)
  }

  private func finishInspection(_ job: Inspection) {
    if let result = job.result, let reply = job.reply {
      job.reply = nil
      if !job.retired, result.file.valid, let fields = result.fields {
        reply(inspectionProof(job).merging(fields) { _, new in new })
      } else { inspectionFailure(reply, job.binding, released: job.released) }
    }
    if job.result != nil || job.file == nil, let reply = job.stop {
      job.stop = nil
      if job.released { reply(inspectionProof(job)) }
      else { inspectionFailure(reply, job.binding, released: false) }
    }
    drained()
  }
}
