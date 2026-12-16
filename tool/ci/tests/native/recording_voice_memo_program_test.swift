import Foundation

@MainActor private final class Writer: RecordingCaptureWriter {
  var prepared: (@MainActor @Sendable (Bool) -> Void)?
  var closed: (@MainActor @Sendable (RecordingFileClosed) -> Void)?
  var stops = 0

  func start(prepared: @escaping @MainActor @Sendable (Bool) -> Void,
             closed: @escaping @MainActor @Sendable (RecordingFileClosed) -> Void) -> Bool {
    self.prepared = prepared; self.closed = closed
    return true
  }

  func seal() { stops += 1 }
}

@MainActor private final class Input: RecordingVoiceMemoInput {
  let interrupted: RecordingVoiceMemoProgram.Interruption
  var attaches = 0, detaches = 0
  var release: CheckedContinuation<Bool, Never>?

  init(_ interrupted: @escaping RecordingVoiceMemoProgram.Interruption) { self.interrupted = interrupted }
  var peak: Int { 42 }
  func attach() -> Bool { attaches += 1; return true }
  func detach() async -> Bool {
    detaches += 1
    return await withCheckedContinuation { release = $0 }
  }
  func complete(_ success: Bool) {
    let reply = release
    release = nil
    reply?.resume(returning: success)
  }
}

@main struct RecordingVoiceMemoProgramTest {
  @MainActor private final class Fixture {
    let writer = Writer()
    var inputs: [Input] = []
    var current = true
    var discarded = false
    var interruptions = 0
    var unexpected: RecordingFileClosed?
    lazy var program: RecordingVoiceMemoProgram = {
      let result = RecordingVoiceMemoProgram(writer: writer,
        discardUnstarted: { [unowned self] in
          discarded = true
          return RecordingFileClosed(released: true, valid: false, bytes: 0)
        }, permitted: { [unowned self] in current }, input: { [unowned self] interrupted in
          let source = Input(interrupted)
          inputs.append(source)
          return source
        })
      result.onInterruption = { [unowned self] in interruptions += 1 }
      result.onUnexpectedEnd = { [unowned self] in unexpected = $0 }
      return result
    }()

    func ready() async -> Bool {
      let starting = Task { @MainActor in await self.program.start() }
      await until { writer.prepared != nil }
      precondition(inputs.isEmpty)
      writer.prepared?(true)
      return await starting.value
    }
  }

  @MainActor private static func until(_ ready: @MainActor () -> Bool) async {
    for _ in 0..<4_000 {
      if ready() { return }
      await Task.yield()
    }
    preconditionFailure("Original memo action did not reach its checkpoint")
  }

  @MainActor static func main() async {
    var count = 0
    func check(_ actual: Bool, line: UInt = #line) {
      count += 1
      if !actual { fatalError("Voice memo ownership check failed at \(line)") }
    }
    let finished = RecordingFileClosed(released: true, valid: true, bytes: 31)
    do {
      let f = Fixture()
      check(await f.ready())
      let first = f.inputs[0]
      check(first.attaches == 1 && f.program.peak == 42)
      first.interrupted()
      await until { first.release != nil }
      check(f.interruptions == 1 && f.program.stage == .pausing && f.program.peak == 0)
      check(f.writer.stops == 0)
      first.complete(true)
      await until { f.program.stage == .paused }
      check(await f.program.resume())
      check(f.inputs.count == 2 && f.inputs[1].attaches == 1)
      first.interrupted()
      check(f.interruptions == 1 && f.program.stage == .recording)
      let second = f.inputs[1]
      let finishing = Task { @MainActor in await f.program.stop() }
      await until { second.release != nil }
      check(f.writer.stops == 0 && f.program.stage == .stopping)
      second.complete(true)
      await until { f.writer.stops == 1 }
      f.writer.closed?(finished)
      check(await finishing.value == finished)
      check(f.program.stage == .closed && f.writer.stops == 1)
      print("VOICE_MEMO_PROGRAM_CASE_OK:original-input-drains-before-explicit-resume")
    }
    do {
      let f = Fixture()
      check(await f.ready())
      let original = f.inputs[0]
      let pausing = Task { @MainActor in await f.program.pause() }
      await until { original.release != nil }
      let finishing = Task { @MainActor in await f.program.stop() }
      await until { f.program.stage == .stopping }
      check(original.detaches == 1 && f.writer.stops == 0)
      original.complete(true)
      await until { f.writer.stops == 1 }
      f.writer.closed?(finished)
      check(await pausing.value == false)
      check(await finishing.value == finished)
      check(original.detaches == 1)
      print("VOICE_MEMO_PROGRAM_CASE_OK:finish-joins-the-original-pause")
    }
    do {
      let f = Fixture()
      check(await f.ready())
      let original = f.inputs[0]
      let stopping = Task { @MainActor in await f.program.stop() }
      await until { original.release != nil }
      original.complete(false)
      check(await stopping.value.released == false)
      check(f.inputs.count == 1 && f.writer.stops == 0)
      check(await f.program.resume() == false)
      let retry = Task { @MainActor in await f.program.stop() }
      await until { original.release != nil }
      check(original.detaches == 2)
      original.complete(true)
      await until { f.writer.stops == 1 }
      f.writer.closed?(finished)
      check(await retry.value == finished)
      print("VOICE_MEMO_PROGRAM_CASE_OK:failed-detach-keeps-the-original-microphone")
    }
    do {
      let f = Fixture()
      let starting = Task { @MainActor in await f.program.start() }
      await until { f.writer.prepared != nil }
      f.current = false
      let ending = Task { @MainActor in await f.program.stop() }
      await until { f.writer.stops == 1 }
      f.writer.prepared?(true)
      let noRecording = RecordingFileClosed(released: true, valid: false, bytes: 0)
      f.writer.closed?(noRecording)
      check(await starting.value == false)
      check(await ending.value == noRecording && f.inputs.isEmpty)
      print("VOICE_MEMO_PROGRAM_CASE_OK:retirement-before-preparation-admits-no-input")
    }
    do {
      let f = Fixture()
      check(await f.ready())
      f.writer.closed?(finished)
      let original = f.inputs[0]
      await until { original.release != nil }
      check(f.unexpected == nil)
      original.complete(true)
      await until { f.unexpected != nil }
      check(f.unexpected == finished && f.writer.stops == 0)
      print("VOICE_MEMO_PROGRAM_CASE_OK:unexpected-writer-end-drains-input-before-reporting")
    }
    do {
      let f = Fixture()
      let result = await f.program.stop()
      check(result.released && !result.valid && f.discarded && f.inputs.isEmpty)
      check(await f.program.start() == false)
      print("VOICE_MEMO_PROGRAM_CASE_OK:unstarted-file-is-released")
    }
    print("VOICE_MEMO_PROGRAM_OK:\(count)")
  }
}
