import AVFoundation
import CoreVideo
import UniformTypeIdentifiers
#if os(macOS)
import VideoToolbox
#endif

/// One wakeup for any pending work, even if several SDK callbacks arrive
/// before the writer runs. These queues also belong to the original renderers.
final class RecordingVideoInputs: @unchecked Sendable {
  let worker: DispatchQueue
  private let wakeup: Wakeup
  let audio: RecordingPcmQueue
  let video: RecordingVideoQueue

  private final class Wakeup: @unchecked Sendable {
    let source: any DispatchSourceUserDataAdd
    init(_ queue: DispatchQueue) { source = DispatchSource.makeUserDataAddSource(queue: queue) }
  }

  init() {
    let worker = DispatchQueue(label: "fr.pmietlicki.nonetchat.recording-video")
    let wakeup = Wakeup(worker)
    self.worker = worker; self.wakeup = wakeup
    audio = RecordingPcmQueue(changed: { wakeup.source.add(data: 1) })
    video = RecordingVideoQueue(changed: { wakeup.source.add(data: 1) })
  }

  func begin(_ ready: @escaping @Sendable () -> Void) {
    wakeup.source.setEventHandler(handler: ready)
    wakeup.source.activate()
  }

  func seal() { audio.seal(); video.seal() }
  func close() { wakeup.source.cancel() }
}

/// Both encoders, their shared local timeline and each file operation are
/// confined to one serial worker. The SDK renderers never access any of them.
final class RecordingVideoWorker: @unchecked Sendable {
  private let file: RecordingOutputFile
  private let inputs: RecordingVideoInputs
  private let lock = NSLock()
  private var started = false
  // All fields below belong to inputs.worker.
  private var lifetime: RecordingVideoWorker?
  private var completed: (@Sendable (RecordingFileClosed) -> Void)?
  private var writer: AVAssetWriter?
  private var audio: AVAssetWriterInput?, video: AVAssetWriterInput?
  private var samples: RecordingPcmSamples?, pictures: RecordingVideoPictures?
  private var segments: RecordingAssetSegments?
  private var pendingAudio: RecordingPcmBlock?, pendingVideo: RecordingVideoBlock?
  private var retryQueued = false, finishing = false
  private var audioFinished = false, videoFinished = false
  private var origin: Int64 = 0
  private var audioStart = CMTime.zero, audioEnd = CMTime.zero
  private var audioFrames: Int64 = 0
  private var videoTime: CMTime?, videoDuration: CMTime?

  init(file: RecordingOutputFile, inputs: RecordingVideoInputs) {
    self.file = file; self.inputs = inputs
  }

  func start(prepared: @escaping @Sendable (Bool) -> Void,
             closed: @escaping @Sendable (RecordingFileClosed) -> Void) -> Bool {
    lock.lock()
    guard !started else { lock.unlock(); return false }
    started = true; lock.unlock()
    inputs.worker.async { [self] in
      lifetime = self; completed = closed
      inputs.begin { [weak self] in self?.pump() }
      guard inputs.audio.state.accepting, inputs.video.state.accepting,
            file.content == .audioVideo, file.prepare(),
            inputs.audio.state.accepting, inputs.video.state.accepting else {
        prepared(false); fail(); return
      }
      prepared(true)
    }
    return true
  }

  func stop() { inputs.seal() }

  private func pump() {
    guard !finishing, completed != nil else { return }
    guard inputs.audio.state.failure == .accepted, !inputs.video.state.failed else { fail(); return }
    pendingAudio = pendingAudio ?? inputs.audio.take()
    pendingVideo = pendingVideo ?? inputs.video.take()
    if writer == nil {
      guard let pendingAudio, let pendingVideo else {
        if !inputs.audio.state.accepting || !inputs.video.state.accepting { fail() }
        return
      }
      guard configure(audio: pendingAudio, video: pendingVideo) else { fail(); return }
    }
    guard let writer, writer.status == .writing, let audio, let video else { fail(); return }
    while pendingAudio != nil || pendingVideo != nil {
      finishInputs(audio: audio, video: video)
      if let block = pendingAudio, audio.isReadyForMoreMediaData {
        guard appendAudio(block, input: audio) else { fail(); return }
        pendingAudio = inputs.audio.take()
      } else if let block = pendingVideo, video.isReadyForMoreMediaData {
        guard appendVideo(block) else { fail(); return }
        pendingVideo = inputs.video.take()
      } else {
        // When the encoder applies backpressure after input has ended, a
        // readiness change can be the only remaining source of progress.
        retryWhenPending()
        return
      }
    }
    finishInputs(audio: audio, video: video)
    if audioFinished && videoFinished { finish(writer: writer) }
  }

  private func finishInputs(audio: AVAssetWriterInput, video: AVAssetWriterInput) {
    // Each ended track must stop holding the other track's interleaving.
    // Once sealed, the state and empty queue refer to the same final tail.
    let audioState = inputs.audio.state, videoState = inputs.video.state
    if !audioFinished, pendingAudio == nil, !audioState.accepting, audioState.blocks == 0 {
      audio.markAsFinished()
      audioFinished = true
    }
    if !videoFinished, pendingVideo == nil, !videoState.accepting, videoState.blocks == 0 {
      video.markAsFinished()
      videoFinished = true
    }
  }

  private func retryWhenPending() {
    guard !retryQueued else { return }
    retryQueued = true
    // Match the 10 ms received PCM cadence without spinning while an input
    // is blocked. The pending blocks stay in the original worker.
    inputs.worker.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
      guard let self else { return }
      self.retryQueued = false
      self.pump()
    }
  }

  private func configure(audio firstAudio: RecordingPcmBlock, video firstVideo: RecordingVideoBlock) -> Bool {
    guard let audioNs = firstAudio.localNs, let samples = RecordingPcmSamples(firstAudio),
          let pictures = RecordingVideoPictures(first: firstVideo) else { return false }
    origin = min(audioNs, firstVideo.localNs)
    // AVAssetWriter AppleHLS leaves room for AAC encoder priming. Shift both
    // tracks together as in Apple's WWDC20 fragmented MP4 sample.
    audioStart = mediaTime(audioNs)
    let writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue)!)
    let segments = RecordingAssetSegments(file: file, writer: writer, trace: nil,
      stop: { [weak self] in self?.stop() })
    self.writer = writer; self.segments = segments
    writer.outputFileTypeProfile = .mpeg4AppleHLS
    writer.initialSegmentStartTime = Self.primingOffset
    writer.preferredOutputSegmentInterval = CMTime(seconds: 6, preferredTimescale: 1)
    writer.delegate = segments
    let audioSettings = RecordingPcmSamples.aacSettings
    var videoSettings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: pictures.width, AVVideoHeightKey: pictures.height]
    videoSettings[AVVideoCompressionPropertiesKey] = [AVVideoAllowFrameReorderingKey: false]
    #if os(macOS)
    videoSettings[AVVideoEncoderSpecificationKey] = [
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
    ]
    #endif
    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings,
      sourceFormatHint: samples.description)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    audio.expectsMediaDataInRealTime = true
    video.expectsMediaDataInRealTime = true
    guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio),
          writer.canApply(outputSettings: videoSettings, forMediaType: .video),
          writer.canAdd(audio) else { return false }
    writer.add(audio)
    guard writer.canAdd(video) else { return false }
    writer.add(video)
    pictures.bind(video)
    guard writer.startWriting() else { return false }
    writer.startSession(atSourceTime: .zero)
    self.audio = audio; self.video = video; self.samples = samples; self.pictures = pictures
    return true
  }

  private static let primingOffset = CMTime(value: 2, timescale: 1)

  private func mediaTime(_ ns: Int64) -> CMTime {
    CMTimeAdd(Self.primingOffset, CMTime(value: ns - origin, timescale: 1_000_000_000))
  }

  private func appendAudio(_ block: RecordingPcmBlock, input: AVAssetWriterInput) -> Bool {
    guard block.frames > 0, block.rate > 0, block.rate <= Int(Int32.max),
          audioFrames <= Int64.max - Int64(block.frames), let samples else { return false }
    let scale = CMTimeScale(block.rate)
    let timestamp = CMTimeAdd(audioStart, CMTime(value: audioFrames, timescale: scale))
    guard let sample = samples.make(block, at: timestamp), input.append(sample) else { return false }
    audioFrames += Int64(block.frames)
    audioEnd = CMTimeAdd(audioStart, CMTime(value: audioFrames, timescale: scale))
    return true
  }

  private func appendVideo(_ block: RecordingVideoBlock) -> Bool {
    let timestamp = mediaTime(block.localNs)
    if let videoTime {
      guard CMTimeCompare(timestamp, videoTime) > 0 else { return false }
      videoDuration = CMTimeSubtract(timestamp, videoTime)
    }
    guard pictures?.append(block, at: timestamp) == true else { return false }
    videoTime = timestamp
    return true
  }

  private func finish(writer: AVAssetWriter) {
    guard audioFrames > 0, let videoTime, let videoDuration else { fail(); return }
    finishing = true
    let videoEnd = CMTimeAdd(videoTime, videoDuration)
    writer.endSession(atSourceTime: CMTimeMaximum(audioEnd, videoEnd))
    writer.finishWriting { [self] in
      inputs.worker.async {
        self.complete(valid: self.writer?.status == .completed &&
          self.inputs.audio.state.failure == .accepted && !self.inputs.video.state.failed)
      }
    }
  }

  private func fail() {
    finishing = true
    inputs.seal()
    if let writer, writer.status == .writing || writer.status == .unknown { writer.cancelWriting() }
    complete(valid: false)
  }

  private func complete(valid: Bool) {
    inputs.close()
    let stream = segments?.seal()
    let proof = file.finish(finalized: valid && stream?.valid == true)
    let callback = completed
    completed = nil
    pendingAudio = nil; pendingVideo = nil
    pictures = nil; samples = nil; audio = nil; video = nil; writer = nil; segments = nil
    callback?(proof)
    if proof.released { lifetime = nil }
  }
}

/// The first image fixes an even-sized canvas. Later received rotation and
/// dimensions are adjusted inside that canvas without upscaling their pixels.
private final class RecordingVideoPictures {
  let width: Int, height: Int
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?

  init?(first: RecordingVideoBlock) {
    let swap = first.rotation == 90 || first.rotation == 270
    width = (swap ? first.layout.height : first.layout.width) / 2 * 2
    height = (swap ? first.layout.width : first.layout.height) / 2 * 2
    guard width > 0, height > 0 else { return nil }
  }

  func bind(_ input: AVAssetWriterInput) {
    adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      kCVPixelBufferWidthKey as String: width,
      kCVPixelBufferHeightKey as String: height,
    ])
  }

  func append(_ block: RecordingVideoBlock, at time: CMTime) -> Bool {
    guard let adaptor, let pool = adaptor.pixelBufferPool else { return false }
    var result: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &result) == kCVReturnSuccess,
          let result, write(block, to: result) else { return false }
    return adaptor.append(result, withPresentationTime: time)
  }

  private func write(_ block: RecordingVideoBlock, to buffer: CVPixelBuffer) -> Bool {
    guard CVPixelBufferGetPlaneCount(buffer) == 2,
          CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
          CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    guard yStride >= width, uvStride >= width,
          let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
          let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return false }
    let sourceWidth = block.layout.width / 2 * 2, sourceHeight = block.layout.height / 2 * 2
    guard sourceWidth > 0, sourceHeight > 0 else { return false }
    let swapped = block.rotation == 90 || block.rotation == 270
    let orientedWidth = swapped ? sourceHeight : sourceWidth
    let orientedHeight = swapped ? sourceWidth : sourceHeight
    let ratio = min(1, Double(width) / Double(orientedWidth), Double(height) / Double(orientedHeight))
    let fittedWidth = Int(Double(orientedWidth) * ratio) / 2 * 2
    let fittedHeight = Int(Double(orientedHeight) * ratio) / 2 * 2
    guard fittedWidth > 0, fittedHeight > 0 else { return false }
    // Chroma locations are cosited with an even luma origin.
    let left = (width - fittedWidth) / 4 * 2, top = (height - fittedHeight) / 4 * 2
    return block.data.withUnsafeBytes { raw in
      guard let source = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
      let u = source.advanced(by: block.layout.yBytes)
      let v = u.advanced(by: block.layout.chromaBytes)
      if fittedWidth != width || fittedHeight != height {
        for row in 0..<height { memset(y.advanced(by: row * yStride), 16, width) }
        for row in 0..<(height / 2) { memset(uv.advanced(by: row * uvStride), 128, width) }
      }
      for row in 0..<fittedHeight {
        let target = y.advanced(by: (top + row) * yStride + left)
        if block.rotation == 0, fittedWidth == sourceWidth, fittedHeight == sourceHeight {
          memcpy(target, source.advanced(by: row * block.layout.width), fittedWidth)
        } else {
          let sy = row * orientedHeight / fittedHeight
          for column in 0..<fittedWidth {
            let sx = column * orientedWidth / fittedWidth
            let offset = Self.offset(x: sx, y: sy, width: sourceWidth, height: sourceHeight,
              stride: block.layout.width, rotation: block.rotation)
            target[column] = source[offset]
          }
        }
      }
      for row in 0..<(fittedHeight / 2) {
        let target = uv.advanced(by: (top / 2 + row) * uvStride + left)
        let sy = row * orientedHeight / fittedHeight
        for column in 0..<(fittedWidth / 2) {
          let sx = column * orientedWidth / fittedWidth
          let offset = Self.offset(x: sx, y: sy, width: sourceWidth / 2, height: sourceHeight / 2,
            stride: block.layout.chromaWidth, rotation: block.rotation)
          target[2 * column] = u[offset]; target[2 * column + 1] = v[offset]
        }
      }
      return true
    }
  }

  private static func offset(x: Int, y: Int, width: Int, height: Int, stride: Int,
                             rotation: Int) -> Int {
    switch rotation {
    case 90: return (height - 1 - x) * stride + y
    case 180: return (height - 1 - y) * stride + width - 1 - x
    case 270: return x * stride + width - 1 - y
    default: return y * stride + x
    }
  }
}
