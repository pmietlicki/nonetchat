import AVFoundation
import UniformTypeIdentifiers

enum RecordingAacFailure: String, Sendable {
  case preparation, retired, noInput, inputFormat, settings, writerStart, append, writerFinish, pcm, segments, file
}

struct RecordingAacResult: Sendable {
  let file: RecordingFileClosed
  let inputRate: Int, inputChannels: Int
  let inputFrames: Int64
  let failure: RecordingAacFailure?
  let sdkErrorCode: Int?
  let initializationSegments: Int, mediaSegments: Int
}

/// Encoder/file work runs on one private queue. The RTP renderer only copies to
/// pcm. Its owner seals pcm before removing the original renderer. This class
/// never acquires a microphone, a peer, a permission, or a file path from an SDK.
final class RecordingAacWorker: @unchecked Sendable {
  private let file: RecordingOutputFile
  private let segmentTrace: (@Sendable (Bool, Data) -> Void)?
  let pcm: RecordingPcmQueue
  private let worker = DispatchQueue(label: "fr.pmietlicki.nonetchat.recording-aac")
  private let lock = NSLock()
  private var started = false
  private var result: RecordingAacResult?
  // The following fields belong exclusively to worker.
  private var lifetime: RecordingAacWorker?
  private var writer: AVAssetWriter?
  private var input: AVAssetWriterInput?
  private var samples: RecordingPcmSamples?
  private var segments: RecordingAssetSegments?
  private var pending: RecordingPcmBlock?
  private var rate = 0, channels = 0
  private var frames: Int64 = 0
  private var finishing = false
  private var failure: RecordingAacFailure?
  private var completed: (@Sendable (RecordingAacResult) -> Void)?

  init(file: RecordingOutputFile, pcm: RecordingPcmQueue,
       segmentTrace: (@Sendable (Bool, Data) -> Void)? = nil) {
    self.file = file; self.pcm = pcm; self.segmentTrace = segmentTrace
  }

  /// Preparation is confirmed before the caller may attach its selected track.
  /// A rejected/retired caller must stop; no callback authorizes another source.
  @discardableResult func start(prepared: @escaping @Sendable (Bool) -> Void,
                                closed: @escaping @Sendable (RecordingAacResult) -> Void) -> Bool {
    lock.lock()
    guard !started else { lock.unlock(); return false }
    started = true; lock.unlock()
    worker.async {
      self.lifetime = self; self.completed = closed
      guard self.pcm.state.accepting, self.file.content == .audio, self.file.prepare() else {
        self.failure = .preparation
        self.pcm.seal(); prepared(false); self.complete(valid: false); return
      }
      guard self.pcm.state.accepting else {
        self.failure = .retired
        prepared(false); self.complete(valid: false); return
      }
      prepared(true)
      guard let first = self.pcm.waitTake() else {
        self.failure = .noInput; self.complete(valid: false); return
      }
      self.pending = first
      self.configure(first)
    }
    return true
  }

  /// Synchronous admission fence; does not wait for a slow codec or disk.
  func stop() {
    pcm.seal()
    worker.async { [self] in
      guard closedResult == nil, !finishing, let writer else { return }
      if writer.status == .failed || writer.status == .cancelled { fail(.writerFinish) }
      else if writer.status == .writing && pending == nil && pcm.state.blocks == 0 {
        // End-of-input must not depend on another readiness notification when
        // all copied samples have already drained. Keep pending samples owned.
        finish()
      }
    }
  }

  var closedResult: RecordingAacResult? {
    lock.lock(); defer { lock.unlock() }; return result
  }

  private func configure(_ first: RecordingPcmBlock) {
    guard first.rate > 0, first.rate <= Int(Int32.max), first.channels == 1 || first.channels == 2 else {
      failure = .inputFormat; pcm.rejectInvalidInput(); complete(valid: false); return
    }
    rate = first.rate; channels = first.channels
    guard let samples = RecordingPcmSamples(first) else {
      failure = .inputFormat; complete(valid: false); return
    }
    self.samples = samples
    let writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue)!)
    let sink = RecordingAssetSegments(file: file, writer: writer, trace: segmentTrace,
      stop: { [weak self] in self?.stop() })
    self.writer = writer; segments = sink
    // WebKit MediaRecorderPrivateWriterAVFObjC::allTracksAdded uses CMAF for
    // one track; AppleHLS is reserved there for multiplexed audio + video.
    writer.outputFileTypeProfile = .mpeg4CMAFCompliant
    writer.initialSegmentStartTime = .zero
    // Apple WWDC20/10011, Configure AVAssetWriter 6:28; encoding requires a
    // positive interval. The indefinite/manual mode is passthrough-only.
    writer.preferredOutputSegmentInterval = CMTime(seconds: 6, preferredTimescale: 1)
    writer.delegate = sink // Immutable until writer destruction.
    let settings = RecordingPcmSamples.aacSettings(for: file.audioProfile)
    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings,
      sourceFormatHint: samples.description)
    input.expectsMediaDataInRealTime = true
    self.input = input
    guard writer.canApply(outputSettings: settings, forMediaType: .audio), writer.canAdd(input) else {
      fail(.settings); return
    }
    writer.add(input)
    guard writer.startWriting() else { fail(.writerStart); return }
    writer.startSession(atSourceTime: .zero)
    // Our owned PCM queue is a pull source. Readiness notifications preserve a
    // pending block during backpressure; no polling or sample dropping.
    input.requestMediaDataWhenReady(on: worker) { [weak self] in self?.pump() }
  }

  private func pump() {
    guard !finishing, let writer, let input else { return }
    guard writer.status == .writing else { fail(.writerFinish); return }
    while input.isReadyForMoreMediaData {
      let block = pending ?? pcm.waitTake()
      pending = nil
      guard let block else { finish(); return }
      guard append(block, to: input) else { fail(.append); return }
    }
  }

  private func append(_ block: RecordingPcmBlock, to input: AVAssetWriterInput) -> Bool {
    guard block.frames > 0, frames <= Int64.max - Int64(block.frames), let samples,
          let sample = samples.make(block, at: CMTime(value: frames, timescale: CMTimeScale(rate))),
          input.append(sample) else { return false }
    frames += Int64(block.frames)
    return true
  }

  private func finish() {
    guard !finishing, let writer, let input, writer.status == .writing else { fail(.writerFinish); return }
    finishing = true
    // Close the exact admitted PCM timeline before finishing the input. Apple
    // otherwise infers an end time during finishWriting, after encoder drain.
    writer.endSession(atSourceTime: CMTime(value: frames, timescale: CMTimeScale(rate)))
    input.markAsFinished()
    // Like WebKit MediaRecorderPrivateWriterAVFObjC::close, leave the readiness
    // callback before finalizing the writer on its serial work queue.
    worker.async { [self] in
      guard let writer = self.writer, writer.status == .writing else {
        self.failure = .writerFinish; self.complete(valid: false); return
      }
      writer.finishWriting { [self] in
        worker.async {
          if self.writer?.status != .completed { self.failure = .writerFinish }
          else if self.pcm.state.failure != .accepted { self.failure = .pcm }
          self.complete(valid: self.failure == nil)
        }
      }
    }
  }

  private func fail(_ reason: RecordingAacFailure) {
    guard !finishing else { return }
    finishing = true; failure = reason; pcm.seal(); pending = nil
    if let writer, writer.status == .writing || writer.status == .unknown { writer.cancelWriting() }
    complete(valid: false)
  }

  private func complete(valid: Bool) {
    lock.lock(); let done = result != nil; lock.unlock()
    guard !done else { return }
    pcm.seal(); pending = nil
    let stream = segments?.seal() ?? (valid: false, initializations: 0, media: 0)
    if failure == nil && !stream.valid { failure = .segments }
    let closed = file.finish(finalized: valid && stream.valid && frames > 0)
    if failure == nil && !closed.valid { failure = .file }
    let proof = RecordingAacResult(file: closed, inputRate: rate, inputChannels: channels,
      inputFrames: frames, failure: failure, sdkErrorCode: (writer?.error as NSError?)?.code,
      initializationSegments: stream.initializations, mediaSegments: stream.media)
    // Never set AVAssetWriter.delegate after startWriting; status completed
    // rejects that setter with an Objective-C exception in the real SDK.
    input = nil; writer = nil; segments = nil; samples = nil
    lock.lock(); result = proof; lock.unlock()
    let callback = completed; completed = nil
    callback?(proof)
    if proof.file.released { lifetime = nil }
    // An uncertain FD close remains owned, including across caller retirement.
  }
}

/// The actual copied interleaved PCM format accepted by either writer.
struct RecordingPcmSamples {
  static var aacSettings: [String: Any] { aacSettings(for: .monitor) }

  static func aacSettings(for profile: RecordingAacProfile) -> [String: Any] {
    [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: profile.sampleRate,
     AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: profile.bitRate]
  }
  private let rate: Int, channels: Int
  private let format: AVAudioFormat
  let description: CMAudioFormatDescription

  init?(_ first: RecordingPcmBlock) {
    var description: CMAudioFormatDescription?
    guard first.rate > 0, first.rate <= Int(Int32.max), first.channels == 1 || first.channels == 2,
          let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(first.rate),
            channels: AVAudioChannelCount(first.channels), interleaved: true),
          CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description) == noErr, let description else { return nil }
    rate = first.rate; channels = first.channels
    self.format = format; self.description = description
  }

  func make(_ block: RecordingPcmBlock, at presentationTime: CMTime) -> CMSampleBuffer? {
    guard block.rate == rate, block.channels == channels, block.frames > 0,
          block.frames <= Int(UInt32.max),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(block.frames)) else { return nil }
    buffer.frameLength = AVAudioFrameCount(block.frames)
    let audio = buffer.mutableAudioBufferList.pointee.mBuffers
    guard Int(audio.mDataByteSize) == block.data.count, let destination = audio.mData else { return nil }
    block.data.withUnsafeBytes { bytes in
      if let source = bytes.baseAddress { memcpy(destination, source, bytes.count) }
    }
    var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
      presentationTimeStamp: presentationTime, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
      makeDataReadyCallback: nil, refcon: nil, formatDescription: description, sampleCount: block.frames,
      sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
      sampleSizeArray: nil, sampleBufferOut: &sample) == noErr, let sample,
      CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
        bufferList: buffer.audioBufferList) == noErr,
      CMSampleBufferSetDataReady(sample) == noErr else { return nil }
    return sample
  }
}

final class RecordingAssetSegments: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private let output: RecordingSegmentOutput
  private weak var source: AVAssetWriter?
  private let trace: (@Sendable (Bool, Data) -> Void)?
  private var sealed = false
  init(file: RecordingOutputFile, writer: AVAssetWriter,
       trace: (@Sendable (Bool, Data) -> Void)?, stop: @escaping @Sendable () -> Void) {
    output = RecordingSegmentOutput(file: file, stop: stop)
    source = writer; self.trace = trace; super.init()
  }
  // As in WebKit's WebAVAssetWriterDelegate, no unused report generation.
  func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data,
                   segmentType: AVAssetSegmentType) {
    lock.lock(); defer { lock.unlock() }
    guard !sealed else { return } // No SDK callback may touch the retired FD.
    guard writer === source else { output.reject(); return }
    trace?(segmentType == .initialization, data)
    switch segmentType {
    case .initialization:
      output.append(data, initialization: true)
    case .separable:
      output.append(data, initialization: false)
    @unknown default: output.reject()
    }
  }
  func seal() -> (valid: Bool, initializations: Int, media: Int) {
    lock.lock(); defer { lock.unlock() }
    sealed = true
    return output.seal()
  }
}
