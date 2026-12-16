import Foundation

enum VoiceMemoBenchStage: String {
  case presentationReceived, startReceived, fileLoanAccepted, disclosureAccepted
  case writerRefused, writerPrepared, writerPreparationFailed
  case inputAdmissionRefused, audioSessionRefused, inputFormatRefused
  case audioEngineAccepted, audioEngineRefused, programStarted
}

func traceVoiceMemoBench(_ stage: VoiceMemoBenchStage) {
  #if NONETCHAT_APPLE_VOICE_MEMO_DIAGNOSTICS
  NSLog("NONETCHAT_VOICE_MEMO_BENCH:native.%@", stage.rawValue)
  #endif
}

@MainActor protocol RecordingVoiceMemoInput: AnyObject {
  func attach() -> Bool
  /// Detaches the original native input and drains its already admitted PCM.
  func detach() async -> Bool
  var peak: Int { get }
}

/// One file writer and one input at a time. A manual Resume can supply another
/// input only after the previous input has drained into this same writer.
@MainActor final class RecordingVoiceMemoProgram {
  enum Stage { case idle, preparing, recording, pausing, paused, stopping, closed }
  typealias Binding = @MainActor () -> Bool
  typealias Interruption = @MainActor @Sendable () -> Void
  typealias InputFactory = @MainActor (@escaping Interruption) -> (any RecordingVoiceMemoInput)?

  private final class InputTurn {
    var input: (any RecordingVoiceMemoInput)?
    var draining: Task<Bool, Never>?
  }

  private let writer: any RecordingCaptureWriter
  private let discardUnstarted: @MainActor () -> RecordingFileClosed
  private let permitted: Binding
  private let makeInput: InputFactory
  private var turn: InputTurn?
  private var writerStarted = false
  private var preparedReply: CheckedContinuation<Bool, Never>?
  private var closedReply: CheckedContinuation<RecordingFileClosed, Never>?
  private var closure: RecordingFileClosed?
  private var closing: Task<RecordingFileClosed, Never>?
  private(set) var stage = Stage.idle
  var onInterruption: (@MainActor () -> Void)?
  var onUnexpectedEnd: (@MainActor (RecordingFileClosed) -> Void)?

  init(writer: any RecordingCaptureWriter, discardUnstarted: @escaping @MainActor () -> RecordingFileClosed,
       permitted: @escaping Binding, input: @escaping InputFactory) {
    self.writer = writer; self.discardUnstarted = discardUnstarted
    self.permitted = permitted; makeInput = input
  }

  var peak: Int { stage == .recording ? turn?.input?.peak ?? 0 : 0 }

  func start() async -> Bool {
    guard stage == .idle, permitted(), stage == .idle else { return false }
    stage = .preparing
    return await withCheckedContinuation { reply in
      preparedReply = reply
      writerStarted = writer.start(prepared: { [weak self] ready in
        self?.prepared(ready)
      }, closed: { [weak self] proof in
        self?.ended(proof)
      })
      if !writerStarted {
        traceVoiceMemoBench(.writerRefused)
        replyStarted(false)
      }
    }
  }

  private func prepared(_ ready: Bool) {
    guard stage == .preparing, preparedReply != nil else { return }
    traceVoiceMemoBench(ready ? .writerPrepared : .writerPreparationFailed)
    replyStarted(ready && openInput(from: .preparing))
  }

  private func replyStarted(_ ready: Bool) {
    let reply = preparedReply
    preparedReply = nil
    reply?.resume(returning: ready)
  }

  private func openInput(from original: Stage) -> Bool {
    guard stage == original, turn == nil, closure == nil, permitted(), stage == original else { return false }
    let next = InputTurn()
    turn = next
    next.input = makeInput { [weak self, weak next] in
      guard let self, let next, self.turn === next, self.stage == .recording else { return }
      self.beginPause()
      self.onInterruption?()
      Task { @MainActor in
        _ = await self.completePause(next)
      }
    }
    guard let input = next.input else { turn = nil; return false }
    guard stage == original, turn === next, permitted(), stage == original else {
      if stage == original { beginPause() }
      return false
    }
    stage = .recording
    if input.attach(), stage == .recording, turn === next, permitted(), stage == .recording {
      return true
    }
    // Even a partially attached input must drain through its original owner.
    if stage == .recording { beginPause() }
    return false
  }

  private func beginPause() { stage = .pausing }

  private func drain(_ original: InputTurn) async -> Bool {
    if let draining = original.draining { return await draining.value }
    let task = Task { @MainActor [self] in
      let released = await original.input?.detach() ?? true
      if turn === original {
        if released {
          turn = nil
          if stage == .pausing { stage = .paused }
        } else {
          original.draining = nil
        }
      }
      return released
    }
    original.draining = task
    return await task.value
  }

  private func completePause(_ original: InputTurn) async -> Bool {
    await drain(original) && stage == .paused
  }

  func pause() async -> Bool {
    if stage == .paused { return true }
    guard (stage == .recording || stage == .pausing), let original = turn else { return false }
    beginPause()
    return await completePause(original)
  }

  func resume() async -> Bool {
    if stage == .pausing, let original = turn {
      // The gesture happened before this native route was ready to be replaced.
      _ = await completePause(original)
      return false
    }
    if openInput(from: .paused) { return true }
    if stage == .pausing, let original = turn { _ = await completePause(original) }
    return false
  }

  private func ended(_ proof: RecordingFileClosed) {
    guard closure == nil else { return }
    closure = proof
    if let reply = closedReply {
      closedReply = nil; reply.resume(returning: proof)
    }
    if stage != .stopping && stage != .closed {
      let original = onUnexpectedEnd
      Task { @MainActor [self] in original?(await stop()) }
    }
  }

  func stop() async -> RecordingFileClosed {
    if let closing { return await closing.value }
    if stage == .closed, let closure { return closure }
    stage = .stopping
    replyStarted(false)
    let task = Task { @MainActor [self] () -> RecordingFileClosed in
      if let turn, !(await drain(turn)) {
        return RecordingFileClosed(released: false, valid: false, bytes: 0)
      }
      let proof: RecordingFileClosed
      if let closure { proof = closure }
      else if writerStarted {
        proof = await withCheckedContinuation {
          closedReply = $0
          writer.seal()
        }
      } else {
        proof = discardUnstarted()
        closure = proof
      }
      if proof.released { stage = .closed }
      return proof
    }
    closing = task
    let proof = await task.value
    closing = nil
    return proof
  }
}
