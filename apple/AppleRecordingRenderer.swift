import AVFoundation
import Darwin
import WebRTC

/// Both renderers use this original, suspend-inclusive recording epoch.
struct AppleRecordingClock: Sendable {
  private let epoch: UInt64, numerator: UInt64, denominator: UInt64

  init?() {
    var timebase = mach_timebase_info_data_t()
    guard mach_timebase_info(&timebase) == KERN_SUCCESS,
          timebase.numer != 0, timebase.denom != 0 else { return nil }
    epoch = mach_continuous_time()
    numerator = UInt64(timebase.numer); denominator = UInt64(timebase.denom)
  }

  func nanoseconds() -> Int64? {
    let now = mach_continuous_time()
    guard now >= epoch else { return nil }
    let elapsed = (now - epoch).multipliedFullWidth(by: numerator)
    guard elapsed.high < denominator else { return nil }
    return Int64(exactly: denominator.dividingFullWidth(elapsed).quotient)
  }
}

/// A copy-only RTCAudioRenderer. Never encodes, touches a file or dispatches to
/// the UI from WebRTC's audio callback. Its owner seals the queue BEFORE removing
/// this renderer from the ORIGINAL RTCAudioTrack wrapper, then drains the worker.
final class AppleRecordingRenderer: NSObject, RTCAudioRenderer, @unchecked Sendable {
  let queue: RecordingPcmQueue
  private let clock: AppleRecordingClock?
  init(queue: RecordingPcmQueue, clock: AppleRecordingClock? = nil) {
    self.queue = queue; self.clock = clock; super.init()
  }

  func render(pcmBuffer: AVAudioPCMBuffer) {
    let localNs = clock?.nanoseconds()
    if clock != nil, localNs == nil { queue.rejectInvalidInput(); return }
    let format = pcmBuffer.format
    let sampleRate = format.sampleRate
    let channels = Int(format.channelCount), frames = Int(pcmBuffer.frameLength)
    // Actual SDK RTCAudioRendererAdapter::OnData creates interleaved PCM16.
    // Validate at this native boundary, before integer conversion or memory read.
    guard format.commonFormat == .pcmFormatInt16, format.isInterleaved,
          sampleRate.isFinite, sampleRate >= 1, sampleRate <= Double(Int32.max),
          sampleRate.rounded(.towardZero) == sampleRate,
          channels == 1 || channels == 2, frames > 0,
          frames <= RecordingPcmQueue.maxBytes / (channels * MemoryLayout<Int16>.size) else {
      queue.rejectInvalidInput(); return
    }
    let list = pcmBuffer.audioBufferList.pointee
    let buffer = list.mBuffers
    let needed = frames * channels * MemoryLayout<Int16>.size
    guard list.mNumberBuffers == 1, buffer.mNumberChannels == channels,
          Int(buffer.mDataByteSize) >= needed, let data = buffer.mData else {
      queue.rejectInvalidInput(); return
    }
    _ = queue.push(data, bits: 16, rate: Int(sampleRate), channels: channels,
                   frames: frames, localNs: localNs)
  }
}

/// The pinned VP8 decoder passes I420 through RTCNativeI420Buffer. The callback
/// copies its borrowed planes only. Rotation and packing belong to the writer.
final class AppleRecordingVideoRenderer: NSObject, RTCVideoRenderer, @unchecked Sendable {
  let queue: RecordingVideoQueue
  private let clock: AppleRecordingClock

  init(queue: RecordingVideoQueue, clock: AppleRecordingClock) {
    self.queue = queue; self.clock = clock; super.init()
  }

  func setSize(_ size: CGSize) {}

  func renderFrame(_ frame: RTCVideoFrame?) {
    guard let frame else { return }
    guard let localNs = clock.nanoseconds(), let buffer = frame.buffer as? any RTCI420Buffer,
          let layout = RecordingI420Layout(width: Int(buffer.width), height: Int(buffer.height)),
          buffer.width == frame.width, buffer.height == frame.height,
          Int(buffer.chromaWidth) == layout.chromaWidth,
          Int(buffer.chromaHeight) == layout.chromaHeight else {
      queue.seal(failed: true); return
    }
    queue.push(width: layout.width, height: layout.height,
      rotation: Int(frame.rotation.rawValue), localNs: localNs,
      y: .init(base: buffer.dataY, stride: Int(buffer.strideY)),
      u: .init(base: buffer.dataU, stride: Int(buffer.strideU)),
      v: .init(base: buffer.dataV, stride: Int(buffer.strideV)))
  }
}
