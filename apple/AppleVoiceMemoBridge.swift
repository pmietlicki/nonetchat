import Foundation
import CoreFoundation
#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif

/// Shares the native disclosure owner with the other local media purposes.
@MainActor final class AppleVoiceMemoBridge {
  private struct Binding: Equatable {
    let token: String, account: String, file: String
    init?(_ args: [String: Any]) {
      guard let token = args["token"] as? String, LocalMediaOwnership.validToken(token),
            let account = args["account"] as? String, account.utf8.count == 64,
            account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            let file = args["fileId"] as? String, LocalMediaOwnership.validToken(file) else { return nil }
      self.token = token; self.account = account; self.file = file
    }
    var fields: [String: Any] { ["token": token, "account": account, "fileId": file] }
  }

  @MainActor private final class Take {
    let binding: Binding
    let recording: String, paused: String
    let audioSession = AppleVoiceMemoAudioSession()
    var retiring = false
    var program: RecordingVoiceMemoProgram?
    var meter: Task<Void, Never>?
    var close: Task<RecordingFileClosed, Never>?

    init(_ binding: Binding, recording: String, paused: String) {
      self.binding = binding; self.recording = recording; self.paused = paused
    }
  }

  private let host: LocalMediaHost
  private let channel: FlutterMethodChannel
  private var take: Take?
  private var last: (Binding, RecordingFileClosed)?
  private var canceledBeforePresent: Binding?
  private var closing = false, detached = false
  private var calls = 0
  var onDrained: (@MainActor () -> Void)?
  var isDrained: Bool { take == nil && calls == 0 }

  // The field build enables the device trial. Apple release exposure follows
  // validation on the supported hardware.
  private static var enabled: Bool {
    #if NONETCHAT_APPLE_VOICE_MEMO
    return true
    #else
    return false
    #endif
  }

  init(messenger: FlutterBinaryMessenger, host: LocalMediaHost) {
    self.host = host
    channel = FlutterMethodChannel(name: "fr.pmietlicki.nonetchat/voice_memos",
      binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      Task { @MainActor in
        guard let self, !self.detached else { return }
        self.calls += 1
        let result = await self.handle(call)
        reply(result)
        self.calls -= 1
        self.drained()
      }
    }
  }

  private func handle(_ call: FlutterMethodCall) async -> Any? {
    if call.method == "capabilities" { return Self.enabled && !closing ? 1 : 0 }
    guard ["present", "start", "pause", "resume", "stop"].contains(call.method) else {
      return FlutterMethodNotImplemented
    }
    guard let args = call.arguments as? [String: Any], let binding = Binding(args) else { return nil }
    if call.method == "stop" {
      let proof: RecordingFileClosed
      if let original = take, original.binding == binding { proof = await finish(original) }
      else if let last, last.0 == binding { proof = last.1 }
      else {
        proof = RecordingFileClosed(released: true, valid: false, bytes: 0)
        // The channel makes no ordering promise against a submitted Present.
        if take == nil { canceledBeforePresent = binding }
      }
      return binding.fields.merging(["released": proof.released, "valid": proof.valid, "bytes": proof.bytes]) {
        _, value in value
      }
    }
    guard Self.enabled, !closing else { return false }
    if call.method == "present" { return await present(binding, args: args) }
    guard let original = take, original.binding == binding, current(original),
          let key = host.binding(token: binding.token, account: binding.account) else { return false }
    switch call.method {
    case "start": return await start(original, key: key, args: args)
    case "pause":
      guard let program = original.program, await program.pause(), current(original) else { return false }
      return await show(original, key: key, body: original.paused)
    case "resume":
      guard let program = original.program, host.permitsRecording(key, nonce: binding.token,
          role: .voiceMemo, acquiring: true), await program.resume(), current(original) else { return false }
      return await show(original, key: key, body: original.recording)
    default: return false
    }
  }

  private func present(_ binding: Binding, args: [String: Any]) async -> Bool {
    traceVoiceMemoBench(.presentationReceived)
    guard take == nil, !host.hasOwner, last?.0 != binding, canceledBeforePresent != binding,
          let title = args["title"] as? String, let preparing = args["preparing"] as? String,
          let recording = args["recording"] as? String, let paused = args["paused"] as? String,
          let finish = args["finish"] as? String, let finishing = args["finishing"] as? String,
          LocalMediaHost.validLabel(recording), LocalMediaHost.validLabel(paused) else { return false }
    let original = Take(binding, recording: recording, paused: paused)
    take = original
    let presented = await host.present(token: binding.token, account: binding.account,
      role: .voiceMemo, normalMode: true, title: title, body: preparing, stop: finish,
      stopping: finishing, rightToLeft: args["rightToLeft"] as? Bool ?? false)
    return presented && current(original)
  }

  private func start(_ original: Take, key: LocalMediaOwnership.Key, args: [String: Any]) async -> Bool {
    traceVoiceMemoBench(.startReceived)
    let binding = original.binding
    guard original.program == nil, args["fileAccount"] as? String == binding.account,
          let path = args["path"] as? String, let root = try? RecordingBackupPolicy.applicationSupportDirectory(),
          let hash = args["fileBinding"] as? String,
          let bytes = RecordingOutputFile.budget(args["fileBudget"]),
          let descriptor = args["fileLock"] as? NSNumber,
          CFGetTypeID(descriptor) != CFBooleanGetTypeID(), let fd = Int32(descriptor.stringValue),
          let loan = RecordingMemoFileLoan(binding: hash, descriptor: fd) else { return false }
    traceVoiceMemoBench(.fileLoanAccepted)

    let file = RecordingOutputFile(support: root, path: path, accountHash: binding.account,
      id: binding.file, maximumBytes: bytes, memoLoan: loan, backup: { leaf in
        for value in [leaf, leaf.deletingLastPathComponent(), leaf.deletingLastPathComponent().deletingLastPathComponent()] {
          var directory = value
          directory.removeAllCachedResourceValues()
          guard (try? directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true else {
            return false
          }
        }
        return true
      })
    let pcm = RecordingPcmQueue()
    let program = RecordingVoiceMemoProgram(
      writer: AppleRecordingCaptureWriter(memo: file, pcm: pcm),
      discardUnstarted: { file.finish(finalized: false) },
      permitted: { [weak self, weak original] in
        guard let self, let original, self.current(original), pcm.state.accepting else { return false }
        return self.host.permitsRecording(key, nonce: binding.token, role: .voiceMemo, acquiring: true)
      },
      input: { [audioSession = original.audioSession] interrupted in
        AppleVoiceMemoMicrophone(output: pcm, audioSession: audioSession, interrupted: interrupted)
      })
    original.program = program
    guard await host.capture(key), current(original),
          await host.active(key), current(original),
          await show(original, key: key, body: original.recording), current(original) else { return false }
    traceVoiceMemoBench(.disclosureAccepted)
    program.onInterruption = { [weak self, weak original] in
      guard let self, let original, self.current(original) else { return }
      self.send(original, method: "state", fields: ["event": "interrupted"])
      Task { @MainActor in
        guard let stage = original.program?.stage, stage == .pausing || stage == .paused else { return }
        _ = await self.show(original, key: key, body: original.paused)
      }
    }
    program.onUnexpectedEnd = { [weak self, weak original] proof in
      guard let self, let original, self.current(original) else { return }
      self.send(original, method: "state", fields: ["event": proof.byteLimit ? "limit" : "failed"])
      Task { @MainActor in _ = await self.finish(original) }
    }
    guard await program.start(), current(original) else { return false }
    traceVoiceMemoBench(.programStarted)
    original.meter = Task { @MainActor [weak self, weak original] in
      while !Task.isCancelled {
        do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
        guard let self, let original, self.current(original), let program = original.program else { return }
        if program.stage == .recording { self.send(original, method: "level", fields: ["peak": program.peak]) }
      }
    }
    return true
  }

  private func current(_ original: Take) -> Bool {
    take === original && !original.retiring && !closing && !detached
  }

  private func show(_ original: Take, key: LocalMediaOwnership.Key, body: String) async -> Bool {
    guard current(original),
          await host.showRecording(key, nonce: original.binding.token, body: body), current(original) else { return false }
    return true
  }

  private func send(_ original: Take, method: String, fields: [String: Any]) {
    guard take === original, !detached else { return }
    channel.invokeMethod(method, arguments: original.binding.fields.merging(fields) { _, value in value })
  }

  func nativeStop(_ key: LocalMediaOwnership.Key) -> Bool {
    guard let original = take, key.token == original.binding.token, key.account == original.binding.account,
          host.snapshot?.key === key, host.snapshot?.role == .voiceMemo else { return false }
    if !original.retiring { send(original, method: "state", fields: ["event": "stopped"]) }
    Task { @MainActor [self] in _ = await finish(original) }
    return true
  }

  private func finish(_ original: Take) async -> RecordingFileClosed {
    if let close = original.close { return await close.value }
    guard take === original else {
      if let last, last.0 == original.binding { return last.1 }
      return RecordingFileClosed(released: true, valid: false, bytes: 0)
    }
    original.retiring = true
    original.meter?.cancel(); original.meter = nil
    let task = Task { @MainActor [self] () -> RecordingFileClosed in
      let proof = await original.program?.stop() ?? RecordingFileClosed(released: true, valid: false, bytes: 0)
      guard proof.released, original.audioSession.release() else {
        return RecordingFileClosed(released: false, valid: false, bytes: proof.bytes)
      }
      if let key = host.binding(token: original.binding.token, account: original.binding.account) {
        if host.snapshot?.recording == original.binding.token,
           !(await host.hideRecording(key, nonce: original.binding.token)) {
          return RecordingFileClosed(released: false, valid: false, bytes: proof.bytes)
        }
        guard await host.release(key) else {
          return RecordingFileClosed(released: false, valid: false, bytes: proof.bytes)
        }
      }
      last = (original.binding, proof)
      take = nil
      return proof
    }
    original.close = task
    let proof = await task.value
    original.close = nil
    drained()
    return proof
  }

  func requestClose() -> Bool {
    closing = true
    if let original = take { Task { @MainActor [self] in _ = await finish(original) } }
    return isDrained
  }

  func cancelClose() -> Bool {
    guard isDrained, !detached else { return false }
    closing = false
    return true
  }

  func detach() -> Bool {
    guard isDrained else { return false }
    closing = true; detached = true
    channel.setMethodCallHandler(nil); onDrained = nil
    return true
  }

  private func drained() { if closing && isDrained { onDrained?() } }
}
