@preconcurrency import AVFoundation
import CoreVideo
import UniformTypeIdentifiers

struct AppleVideoInspectionResult: Sendable {
  let file: RecordingFileClosed
  let metadata: AppleVideoMetadata?
}

struct AppleVideoMetadata: Sendable {
  let audio: AppleAacMetadata
  let videoFrames: Int, firstFrameUs: Int64, secondFrameUs: Int64, endFrameUs: Int64

  var fields: [String: Any] {
    audio.fields.merging(["videoCodec": "video/avc", "videoFrames": videoFrames,
      "firstFrameUs": firstFrameUs, "secondFrameUs": secondFrameUs, "endFrameUs": endFrameUs]) { _, value in value }
  }
}

/// The asset can request the original byte source only. The native decoder
/// receives no file path, descriptor, URL with a network scheme, or write access.
final class AppleRecordingAssetLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
  private static let url = URL(string: "nonetchat-recording://file/video.mp4")!
  private let queue = DispatchQueue(label: "fr.pmietlicki.nonetchat.recording-asset-read")
  private let file: RecordingOutputFile
  let asset: AVURLAsset

  init(file: RecordingOutputFile) {
    self.file = file
    asset = AVURLAsset(url: Self.url)
    super.init()
    asset.resourceLoader.setDelegate(self, queue: queue)
  }

  func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
    guard resourceLoader === asset.resourceLoader, request.request.url == Self.url,
          file.readingCurrent, !request.isCancelled else { return false }
    let length = Int64(file.byteCount)
    if let info = request.contentInformationRequest {
      info.contentType = UTType.mpeg4Movie.identifier
      info.contentLength = length
      info.isByteRangeAccessSupported = true
    }
    guard let bytes = request.dataRequest else { request.finishLoading(); return true }
    let start = bytes.requestedOffset, offset = bytes.currentOffset
    guard start >= 0, offset >= start, offset <= length, bytes.requestedLength >= 0,
          Int64(bytes.requestedLength) <= Int64.max - start else {
      request.finishLoading(with: CocoaError(.fileReadCorruptFile)); return true
    }
    let end = bytes.requestsAllDataToEndOfResource ? length : min(length, start + Int64(bytes.requestedLength))
    guard offset <= end else {
      request.finishLoading(with: CocoaError(.fileReadCorruptFile)); return true
    }
    var position = offset
    while position < end && !request.isCancelled {
      let count = Int(min(end - position, 64 * 1024))
      var block = Data(count: count)
      let read = block.withUnsafeMutableBytes { value -> Int? in
        guard let base = value.baseAddress else { return nil }
        return file.read(at: position, into: base, count: count)
      }
      guard read == count else {
        request.finishLoading(with: CocoaError(.fileReadCorruptFile)); return true
      }
      bytes.respond(with: block)
      position += Int64(count)
    }
    if !request.isCancelled { request.finishLoading() }
    return true
  }

  func close() {
    file.retireReads()
    asset.cancelLoading()
    asset.resourceLoader.setDelegate(nil, queue: nil)
    queue.sync {} // Drain the original callback before releasing the pinned file.
  }
}

enum AppleVideoInspection {
  static func read(_ file: RecordingOutputFile) async -> AppleVideoInspectionResult {
    guard file.prepare(), file.content == .audioVideo, RecordingContainer.hasOnlyLocalReferences(file) else {
      return AppleVideoInspectionResult(file: file.finish(finalized: false), metadata: nil)
    }
    let loader = AppleRecordingAssetLoader(file: file)
    let observed = try? await inspect(loader.asset, file: file)
    let valid = file.readingCurrent && observed != nil
    loader.close()
    let proof = file.finish(finalized: valid)
    return AppleVideoInspectionResult(file: proof, metadata: proof.valid ? observed : nil)
  }

  private struct Progress {
    var count = 0
    var first: Int64?, second: Int64?, last: Int64?
    mutating func add(_ start: Int64, last end: Int64, count incoming: Int = 1) -> Bool {
      guard incoming > 0, count <= Int.max - incoming, end >= start,
            last.map({ start > $0 }) ?? true else { return false }
      if count == 0 {
        first = start
        if incoming > 1 { second = start + 1_000_000 / 16_000 }
      } else if second == nil { second = start }
      last = end; count += incoming
      return true
    }
  }

  private static func micros(_ time: CMTime) -> Int64? {
    guard time.isNumeric, time.epoch == 0 else { return nil }
    let scaled = CMTimeConvertScale(time, timescale: 1_000_000, method: .roundTowardZero)
    return scaled.isNumeric ? scaled.value : nil
  }

  private static func inspect(_ asset: AVURLAsset, file: RecordingOutputFile) async throws -> AppleVideoMetadata? {
    let tracks = try await asset.load(.tracks)
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    let videoTracks = try await asset.loadTracks(withMediaType: .video)
    guard tracks.count == 2, audioTracks.count == 1, videoTracks.count == 1,
          let audio = audioTracks.first, let video = videoTracks.first else { return nil }
    let audioFormats = try await audio.load(.formatDescriptions)
    let videoFormats = try await video.load(.formatDescriptions)
    let duration = try await asset.load(.duration)
    guard audioFormats.count == 1, let audioFormat = audioFormats.first,
          CMFormatDescriptionGetMediaSubType(audioFormat) == kAudioFormatMPEG4AAC,
          let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormat)?.pointee,
          pcm.mSampleRate == 16_000, pcm.mChannelsPerFrame == 1,
          videoFormats.count == 1, let videoFormat = videoFormats.first,
          CMFormatDescriptionGetMediaSubType(videoFormat) == kCMVideoCodecType_H264,
          let durationUs = micros(duration), durationUs > 0, file.readingCurrent else { return nil }
    let dimensions = CMVideoFormatDescriptionGetDimensions(videoFormat)
    let width = Int(dimensions.width), height = Int(dimensions.height)
    guard RecordingI420Layout(width: width, height: height) != nil else { return nil }
    let reader = try AVAssetReader(asset: asset)
    let sound = AVAssetReaderTrackOutput(track: audio, outputSettings: [
      AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
      AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
      AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false,
    ])
    let images = AVAssetReaderTrackOutput(track: video, outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    ])
    sound.alwaysCopiesSampleData = false; images.alwaysCopiesSampleData = false
    guard reader.canAdd(sound), reader.canAdd(images) else { return nil }
    reader.add(sound); reader.add(images)
    guard reader.startReading() else { return nil }
    defer { if reader.status == .reading { reader.cancelReading() } }
    var audioProgress = Progress(), videoProgress = Progress()
    var audioDone = false, videoDone = false
    while (!audioDone || !videoDone) && file.readingCurrent {
      let valid = autoreleasepool {
        if !audioDone {
          if let sample = sound.copyNextSampleBuffer() {
            let frames = CMSampleBufferGetNumSamples(sample)
            guard frames > 0, frames <= (Int.max / 1_000_000),
                  let start = micros(CMSampleBufferGetPresentationTimeStamp(sample)),
                  CMSampleBufferGetDataBuffer(sample) != nil else { return false }
            let advance = Int64((frames - 1) * 1_000_000 / 16_000)
            guard start <= Int64.max - advance,
                  audioProgress.add(start, last: start + advance, count: frames) else { return false }
          } else { audioDone = true }
        }
        if !videoDone {
          if let sample = images.copyNextSampleBuffer() {
            guard let frame = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetWidth(frame) == width, CVPixelBufferGetHeight(frame) == height,
                  let start = micros(CMSampleBufferGetPresentationTimeStamp(sample)),
                  start >= 0, videoProgress.add(start, last: start) else { return false }
          } else { videoDone = true }
        }
        return true
      }
      if !valid { return nil }
    }
    guard reader.status == .completed, file.readingCurrent,
          let audioFirst = audioProgress.first, let audioSecond = audioProgress.second,
          let audioLast = audioProgress.last, audioLast >= audioSecond, audioLast < durationUs,
          let videoFirst = videoProgress.first, let videoSecond = videoProgress.second,
          let videoLast = videoProgress.last, videoLast >= videoSecond, videoLast < durationUs else { return nil }
    let audioProof = AppleAacMetadata(bytes: file.byteCount, durationUs: durationUs, sampleRate: 16_000,
      channels: 1, firstSampleUs: audioFirst, secondSampleUs: audioSecond, endSampleUs: audioLast)
    return AppleVideoMetadata(audio: audioProof, videoFrames: videoProgress.count,
      firstFrameUs: videoFirst, secondFrameUs: videoSecond, endFrameUs: videoLast)
  }
}
