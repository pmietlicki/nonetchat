import AVFoundation
import WebRTC

/// A renderer is attached only to the exact retained wrapper borrowed before
/// preparing output. Fresh wrappers are used for validation, never for removal.
@MainActor final class AppleRecordingCaptureSource: RecordingCaptureSource {
  let selected: ReceivedRecordingSource
  let queue: RecordingPcmQueue
  let videoInputs: RecordingVideoInputs?
  private let selectedVideo: ReceivedRecordingSource?
  private let track: RTCAudioTrack
  private let videoTrack: RTCVideoTrack?
  private let renderer: AppleRecordingRenderer
  private let videoRenderer: AppleRecordingVideoRenderer?
  private var attached = false, videoAttached = false, retired = false

  init?(selected: ReceivedRecordingSource, selectedVideo: ReceivedRecordingSource? = nil) {
    guard selected.isCurrent, let audio = selected.track as? AppleReceivedAudioTrack else { return nil }
    self.selected = selected; track = audio.audio
    self.selectedVideo = selectedVideo
    if let selectedVideo {
      guard selected.sharesPeer(with: selectedVideo),
            let video = selectedVideo.track as? AppleReceivedVideoTrack,
            let clock = AppleRecordingClock() else { return nil }
      let inputs = RecordingVideoInputs()
      videoInputs = inputs
      queue = inputs.audio
      videoTrack = video.video
      renderer = AppleRecordingRenderer(queue: inputs.audio, clock: clock)
      videoRenderer = AppleRecordingVideoRenderer(queue: inputs.video, clock: clock)
    } else {
      let pcm = RecordingPcmQueue()
      queue = pcm
      renderer = AppleRecordingRenderer(queue: pcm)
      videoInputs = nil; videoTrack = nil; videoRenderer = nil
    }
  }

  var isCurrent: Bool {
    guard !retired else { return false }
    return selectedVideo.map { selected.sharesPeer(with: $0) } ?? selected.isCurrent
  }

  func attach() -> Bool {
    guard !attached, isCurrent else { return false }
    attached = true
    track.add(renderer)
    if let videoTrack, let videoRenderer {
      guard isCurrent else { return false }
      videoAttached = true
      videoTrack.add(videoRenderer)
    }
    return true
  }

  func detach() -> Bool {
    retired = true
    queue.seal()
    videoInputs?.video.seal()
    if videoAttached, let videoTrack, let videoRenderer {
      videoTrack.remove(videoRenderer)
      videoAttached = false
    }
    if attached {
      // RTCAudioTrack::_adapters is wrapper-local in SDK 73cb8180. Even a
      // removed/replaced source must drain its original renderer here.
      track.remove(renderer)
      attached = false
    }
    selected.retire(); selectedVideo?.retire()
    return true
  }
}

@MainActor final class AppleRecordingCaptureWriter: RecordingCaptureWriter {
  private enum Worker {
    case audio(RecordingAacWorker)
    case video(RecordingVideoWorker)
  }
  private let worker: Worker
  init(source: AppleRecordingCaptureSource, file: RecordingOutputFile) {
    if let inputs = source.videoInputs {
      worker = .video(RecordingVideoWorker(file: file, inputs: inputs))
    } else {
      worker = .audio(RecordingAacWorker(file: file, pcm: source.queue))
    }
  }

  init(memo file: RecordingOutputFile, pcm: RecordingPcmQueue) {
    worker = .audio(RecordingAacWorker(file: file, pcm: pcm))
  }

  func start(prepared: @escaping @MainActor @Sendable (Bool) -> Void,
             closed: @escaping @MainActor @Sendable (RecordingFileClosed) -> Void) -> Bool {
    let ready: @Sendable (Bool) -> Void = { ready in
      Task { @MainActor in prepared(ready) }
    }
    let done: @Sendable (RecordingFileClosed) -> Void = { result in
      Task { @MainActor in closed(result) }
    }
    switch worker {
    case .audio(let worker): return worker.start(prepared: ready, closed: { done($0.file) })
    case .video(let worker): return worker.start(prepared: ready, closed: done)
    }
  }

  func seal() {
    switch worker {
    case .audio(let worker): worker.stop()
    case .video(let worker): worker.stop()
    }
  }
}
