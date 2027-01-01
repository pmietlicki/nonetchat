import AVFoundation
#if os(macOS)
import CoreAudio
#endif

/// The tap copies microphone PCM into the same bounded queue used by the
/// received-audio path. The route's converter runs on a private worker.
final class VoiceMemoPcmConversion: @unchecked Sendable {
  static let framesPerBlock: AVAudioFrameCount = 1024
  private let incoming = RecordingPcmQueue()
  private let output: RecordingPcmQueue
  private let finished = DispatchGroup()
  private let rate: Int
  private struct Conversion {
    let converter: AVAudioConverter
    let source: AVAudioPCMBuffer
    let target: AVAudioPCMBuffer
  }
  private let conversion: Conversion?
  // These fields are read and written only by the converter's worker.
  private var pending: RecordingPcmBlock?
  private var usedFrames = 0
  private var suppliedFrames: Int64 = 0
  private var reachedEnd = false
  private let meter = NSLock()
  private var lastPeak = 0

  init?(rate: Int, output: RecordingPcmQueue) {
    self.rate = rate; self.output = output
    let targetRate = RecordingAacProfile.voiceMemo.sampleRate
    if rate == targetRate {
      conversion = nil
    } else {
      guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
              sampleRate: Double(rate), channels: 1, interleaved: true),
            let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
              sampleRate: Double(targetRate), channels: 1, interleaved: true),
            let source = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: Self.framesPerBlock),
            let target = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: Self.framesPerBlock),
            let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { return nil }
      converter.primeMethod = .none
      conversion = Conversion(converter: converter, source: source, target: target)
    }
    finished.enter()
    DispatchQueue(label: "fr.pmietlicki.nonetchat.voice-memo-input").async { [self] in
      defer { finished.leave() }
      if let conversion { convert(conversion) }
      else { copyWithoutConversion() }
      if incoming.state.failure != .accepted { output.rejectInvalidInput() }
      incoming.seal()
    }
  }

  var peak: Int {
    meter.lock(); defer { meter.unlock() }
    return lastPeak
  }

  func copy(_ buffer: AVAudioPCMBuffer) {
    let count = Int(buffer.frameLength)
    guard count > 0 else { return }
    let stride = buffer.stride
    guard buffer.format.sampleRate == Double(rate), count <= rate,
          count <= buffer.frameCapacity, stride > 0,
          buffer.format.channelCount > 0, let channels = buffer.floatChannelData else {
      incoming.rejectInvalidInput(); return
    }
    let left = channels[0], right = buffer.format.channelCount > 1 ? channels[1] : left
    var peak = 0
    withUnsafeTemporaryAllocation(of: Int16.self, capacity: Int(Self.framesPerBlock)) { scratch in
      var cursor = 0
      while cursor < count {
        let frames = min(count - cursor, scratch.count)
        for i in 0..<frames {
          let index = (cursor + i) * stride
          let sample = left[index] * 0.5 + right[index] * 0.5
          guard sample.isFinite else { incoming.rejectInvalidInput(); return }
          let clipped = Int16(max(-32768, min(32767, sample * 32768)))
          scratch[i] = clipped
          peak = max(peak, abs(Int(clipped)))
        }
        guard incoming.push(scratch.baseAddress, bits: 16, rate: rate, channels: 1,
                            frames: frames) == .accepted else { return }
        cursor += frames
      }
    }
    meter.lock(); lastPeak = peak; meter.unlock()
  }

  func seal() { incoming.seal() }

  func drain() async {
    await withCheckedContinuation { completed in
      finished.notify(queue: .global()) { completed.resume() }
    }
  }

  private func copyWithoutConversion() {
    while output.state.accepting, let block = incoming.waitTake() {
      let written = block.data.withUnsafeBytes { bytes in
        output.push(bytes.baseAddress, bits: 16, rate: rate, channels: 1, frames: block.frames)
      }
      if written != .accepted { return }
    }
  }

  private func convert(_ buffers: Conversion) {
    // A route may be paused before its first callback. It must not fail the
    // file already shared with a previous route.
    guard let first = incoming.waitTake() else { return }
    pending = first
    let target = buffers.target
    let targetRate = RecordingAacProfile.voiceMemo.sampleRate
    var admittedFrames: Int64 = 0
    while output.state.accepting {
      target.frameLength = 0
      let previous = suppliedFrames
      var error: NSError?
      let status = buffers.converter.convert(to: target, error: &error) { [self] requested, state in
        provide(requested, state: state)
      }
      if error != nil || status == .error {
        output.rejectInvalidInput(); return
      }
      let ended = status == .endOfStream || reachedEnd && target.frameLength == 0
      var frames = Int(target.frameLength)
      var finalCount: Int64?
      if reachedEnd || ended {
        // AVAudioConverter may emit its filter tail after the last input.
        // Use the route's total input count so block boundaries never round.
        let (scaled, overflow) = suppliedFrames.multipliedReportingOverflow(by: Int64(targetRate))
        guard !overflow else { output.rejectInvalidInput(); return }
        let (whole, remainder) = scaled.quotientAndRemainder(dividingBy: Int64(rate))
        let expected = whole + (remainder == 0 ? 0 : 1)
        guard admittedFrames <= expected else { output.rejectInvalidInput(); return }
        frames = Int(min(Int64(frames), expected - admittedFrames))
        finalCount = expected
      }
      if frames > 0 {
        guard output.push(target.int16ChannelData?.pointee, bits: 16,
                          rate: targetRate, channels: 1, frames: frames) == .accepted else { return }
        admittedFrames += Int64(frames)
      }
      if ended {
        if finalCount != admittedFrames { output.rejectInvalidInput() }
        return
      }
      if target.frameLength == 0 && suppliedFrames == previous {
        // The supplier blocks until PCM or deliberate end-of-stream. A
        // converter that returns neither is unable to advance this route.
        output.rejectInvalidInput(); return
      }
    }
  }

  private func provide(_ requested: AVAudioPacketCount,
      state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
    if let block = pending, usedFrames == block.frames { pending = nil }
    if pending == nil, !reachedEnd { pending = incoming.waitTake(); usedFrames = 0 }
    guard let block = pending, let source = conversion?.source else {
      reachedEnd = true; state.pointee = .endOfStream; return nil
    }
    let frames = min(Int(requested), Int(source.frameCapacity), block.frames - usedFrames)
    source.frameLength = AVAudioFrameCount(frames)
    guard frames > 0, let pcm = source.int16ChannelData?.pointee else {
      incoming.rejectInvalidInput(); reachedEnd = true; state.pointee = .endOfStream; return nil
    }
    block.data.withUnsafeBytes { bytes in
      if let base = bytes.baseAddress {
        memcpy(pcm, base.advanced(by: usedFrames * MemoryLayout<Int16>.size), frames * MemoryLayout<Int16>.size)
      }
    }
    usedFrames += frames
    suppliedFrames += Int64(frames)
    state.pointee = .haveData
    return source
  }

}

@MainActor final class AppleVoiceMemoAudioSession {
  #if os(iOS)
  private let session = AVAudioSession.sharedInstance()
  private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
  private var active = false

  func activate() -> Bool {
    if previous == nil { previous = (session.category, session.mode, session.categoryOptions) }
    do {
      if !active { try session.setCategory(.record, mode: .default, options: []) }
      try session.setActive(true)
      active = true
      return true
    } catch { return false }
  }

  func interrupted() { active = false }

  func release() -> Bool {
    guard let saved = previous else { return true }
    do {
      if active {
        try session.setActive(false, options: .notifyOthersOnDeactivation)
        active = false
      }
      try session.setCategory(saved.0, mode: saved.1, options: saved.2)
      previous = nil
      return true
    } catch { return false }
  }
  #else
  func activate() -> Bool { true }
  func release() -> Bool { true }
  #endif
}

/// Each successful Resume owns a fresh engine and a fresh converter. A late
/// route event keeps its original input identity through the program callback.
@MainActor final class AppleVoiceMemoMicrophone: RecordingVoiceMemoInput {
  private let engine = AVAudioEngine()
  private let output: RecordingPcmQueue
  private let audioSession: AppleVoiceMemoAudioSession
  private let interrupted: RecordingVoiceMemoProgram.Interruption
  private var originalTap: AVAudioInputNode?
  private var conversion: VoiceMemoPcmConversion?
  private var observers: [any NSObjectProtocol] = []
  #if os(macOS)
  private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
  private static let systemObject = AudioObjectID(kAudioObjectSystemObject)
  private static var defaultInputAddress: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
  }

  private static func defaultInput() -> AudioDeviceID? {
    var address = defaultInputAddress
    var device = AudioDeviceID(kAudioObjectUnknown)
    var bytes = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(systemObject, &address, 0, nil, &bytes, &device) == noErr,
          bytes == MemoryLayout<AudioDeviceID>.size, device != kAudioObjectUnknown else { return nil }
    return device
  }
  #endif

  init(output: RecordingPcmQueue, audioSession: AppleVoiceMemoAudioSession,
       interrupted: @escaping RecordingVoiceMemoProgram.Interruption) {
    self.output = output; self.audioSession = audioSession; self.interrupted = interrupted
  }

  var peak: Int { conversion?.peak ?? 0 }

  func attach() -> Bool {
    guard originalTap == nil, conversion == nil, output.state.accepting,
          AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
          audioSession.activate() else { return false }
    #if os(macOS)
    guard let device = Self.defaultInput(), observeDefaultInput(device) else { return false }
    #endif
    let input = engine.inputNode
    let hardware = input.inputFormat(forBus: 0), format = input.outputFormat(forBus: 0)
    guard hardware.sampleRate > 0, hardware.channelCount > 0,
          format.sampleRate.isFinite, format.sampleRate > 0, format.sampleRate <= Double(Int32.max),
          format.sampleRate.rounded(.towardZero) == format.sampleRate,
          format.commonFormat == .pcmFormatFloat32, format.channelCount > 0,
          let converter = VoiceMemoPcmConversion(rate: Int(format.sampleRate), output: output) else { return false }
    conversion = converter
    input.installTap(onBus: 0, bufferSize: VoiceMemoPcmConversion.framesPerBlock, format: nil) { buffer, _ in
      converter.copy(buffer)
    }
    originalTap = input
    observeRouteChanges()
    engine.prepare()
    do {
      try engine.start()
      #if os(macOS)
      guard Self.defaultInput() == device else { return false }
      #endif
      return engine.isRunning
    }
    catch { return false }
  }

  private func observeRouteChanges() {
    let center = NotificationCenter.default
    let callback = interrupted
    observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
      queue: nil) { _ in
        Task { @MainActor in callback() }
      })
    #if os(iOS)
    let session = AVAudioSession.sharedInstance()
    let inputs = session.currentRoute.inputs.map(\.uid)
    observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
      queue: nil) { [weak self] _ in
        Task { @MainActor in
          guard let self, self.originalTap != nil,
                AVAudioSession.sharedInstance().currentRoute.inputs.map(\.uid) != inputs else { return }
          callback()
        }
      })
    observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
      queue: nil) { [weak self] note in
        guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: value) == .began else { return }
        Task { @MainActor in
          guard let self, self.originalTap != nil else { return }
          self.audioSession.interrupted()
          callback()
        }
      })
    #endif
  }

  #if os(macOS)
  private func observeDefaultInput(_ original: AudioDeviceID) -> Bool {
    var address = Self.defaultInputAddress
    let callback = interrupted
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      Task { @MainActor in
        guard let self, self.originalTap != nil, Self.defaultInput() != original else { return }
        callback()
      }
    }
    guard AudioObjectAddPropertyListenerBlock(Self.systemObject, &address, .main, listener) == noErr else {
      return false
    }
    defaultDeviceListener = listener
    return Self.defaultInput() == original
  }
  #endif

  func detach() async -> Bool {
    let original = conversion
    original?.seal()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    observers.removeAll()
    if let input = originalTap {
      originalTap = nil
      input.removeTap(onBus: 0)
      engine.stop()
    }
    await original?.drain()
    conversion = nil
    #if os(macOS)
    if let listener = defaultDeviceListener {
      var address = Self.defaultInputAddress
      guard AudioObjectRemovePropertyListenerBlock(Self.systemObject, &address, .main, listener) == noErr else {
        return false
      }
      defaultDeviceListener = nil
    }
    #endif
    return true
  }
}
