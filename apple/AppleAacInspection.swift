import Foundation
import AudioToolbox
import CryptoKit

struct AppleAacMetadata: Sendable {
  let bytes: Int, durationUs: Int64, sampleRate: Int, channels: Int
  let firstSampleUs: Int64, secondSampleUs: Int64, endSampleUs: Int64
  var fields: [String: Any] {
    ["codec": "audio/mp4a-latm", "bytes": bytes, "durationUs": durationUs,
     "sampleRate": sampleRate, "channels": channels, "firstSampleUs": firstSampleUs,
     "secondSampleUs": secondSampleUs, "endSampleUs": endSampleUs]
  }
}

struct AppleAacRecoveredMemo: Sendable {
  let sourceBytes: Int
  let sha256: String
  let durationWords: [RecordingCmafMemoPrefix.DurationWord]
}

struct AppleAacInspectionResult: Sendable {
  let file: RecordingFileClosed
  let metadata: AppleAacMetadata?
  var recovered: AppleAacRecoveredMemo? = nil
}

private final class AppleAacInputView {
  let file: RecordingOutputFile
  let plan: RecordingCmafMemoPrefix?
  var byteCount: Int { plan?.byteCount ?? file.byteCount }

  init(file: RecordingOutputFile, plan: RecordingCmafMemoPrefix?) {
    self.file = file; self.plan = plan
  }

  func read(at position: Int64, into buffer: UnsafeMutableRawPointer, count requested: Int) -> Int? {
    guard position >= 0, position <= byteCount, requested >= 0,
          let read = file.read(at: position, into: buffer, count: min(requested, byteCount - Int(position))) else {
      return nil
    }
    plan?.applyDurationWords(to: UnsafeMutableRawBufferPointer(start: buffer, count: read), at: Int(position))
    return read
  }

  func sha256() -> String? {
    recordingSHA256(bytes: byteCount, read: read)
  }
}

/// Synchronous worker-only inspection. Apple receives callback bytes from the
/// pinned read-only file, never a URL/path or writable descriptor. Stop fences
/// those reads; SDK and POSIX close must all succeed before metadata is exposed.
enum AppleAacInspection {
  static func read(_ file: RecordingOutputFile, memo: (bytes: Int, sha256: String)? = nil,
                   recovering: Bool = false) -> AppleAacInspectionResult {
    guard (file.audioProfile == .voiceMemo) == (memo != nil), file.prepare(),
          memo.map({ file.matchesSHA256($0.sha256, bytes: $0.bytes) }) ?? true else {
      return AppleAacInspectionResult(file: file.finish(finalized: false), metadata: nil)
    }
    let plan = recovering && memo != nil ? RecordingCmafMemoPrefix.scan(file: file) : nil
    guard !recovering || plan != nil,
          RecordingContainer.hasOnlyLocalReferences(file, byteLimit: plan?.byteCount) else {
      return AppleAacInspectionResult(file: file.finish(finalized: false), metadata: nil)
    }
    let rate = file.audioProfile.sampleRate
    let view = AppleAacInputView(file: file, plan: plan)
    let context = Unmanaged.passRetained(view).toOpaque()
    var audio: AudioFileID?, decoded: ExtAudioFileRef?
    var metadata: AppleAacMetadata?
    let opened = AudioFileOpenWithCallbacks(context, { context, position, requested, buffer, actual in
      actual.pointee = 0
      let view = Unmanaged<AppleAacInputView>.fromOpaque(context).takeUnretainedValue()
      guard let count = view.read(at: position, into: buffer, count: Int(requested)) else {
        return kAudioFileUnspecifiedError
      }
      actual.pointee = UInt32(count)
      return noErr
    }, nil, { context in
      Int64(Unmanaged<AppleAacInputView>.fromOpaque(context).takeUnretainedValue().byteCount)
    }, nil, 0, &audio)

    if opened == noErr, let audio,
       ExtAudioFileWrapAudioFileID(audio, false, &decoded) == noErr, let decoded {
      var input = AudioStreamBasicDescription()
      var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
      if ExtAudioFileGetProperty(decoded, kExtAudioFileProperty_FileDataFormat, &size, &input) == noErr,
         input.mFormatID == kAudioFormatMPEG4AAC, input.mSampleRate == Double(rate),
         input.mChannelsPerFrame == 1, input.mFramesPerPacket == 1024,
         plan.map({ Self.containsPackets(audio, count: $0.audioPackets) }) ?? true {
        var format = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
          mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
          mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
          mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        if ExtAudioFileSetProperty(decoded, kExtAudioFileProperty_ClientDataFormat, size, &format) == noErr {
          // One AAC-LC access unit (ISO 14496-3) bounds the temporary PCM. Its
          // size is the accepted codec's actual mFramesPerPacket, not file size.
          let capacity = input.mFramesPerPacket
          var buffer = [Int16](repeating: 0, count: Int(capacity))
          var frames: Int64 = 0, valid = true
          var firstFrame: Int64 = 0, finalFrame: Int64 = 0
          valid = ExtAudioFileTell(decoded, &firstFrame) == noErr && firstFrame >= 0
          buffer.withUnsafeMutableBytes { bytes in
            while valid {
              var requested = capacity
              var list = AudioBufferList(mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 1,
                  mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
              let status = ExtAudioFileRead(decoded, &requested, &list)
              guard status == noErr, requested <= capacity,
                    frames <= Int64.max / 1_000_000 - Int64(requested) else {
                valid = false; break
              }
              if requested == 0 { break }
              frames += Int64(requested)
              guard ExtAudioFileTell(decoded, &finalFrame) == noErr,
                    firstFrame <= Int64.max - frames, finalFrame == firstFrame + frames else {
                valid = false; break
              }
            }
          }
          var storedFrames: Int64 = 0
          var lengthSize = UInt32(MemoryLayout<Int64>.size)
          let observedLength = ExtAudioFileGetProperty(decoded, kExtAudioFileProperty_FileLengthFrames,
            &lengthSize, &storedFrames)
          // Compare the exact file length reported by the native decoder to
          // actual reads, never an estimated bitrate duration or wall clock.
          if valid && frames > 1 && observedLength == noErr && storedFrames == frames &&
             finalFrame <= Int64.max / 1_000_000 {
            metadata = AppleAacMetadata(bytes: view.byteCount,
              durationUs: storedFrames * 1_000_000 / Int64(rate), sampleRate: rate, channels: 1,
              firstSampleUs: firstFrame * 1_000_000 / Int64(rate),
              secondSampleUs: (firstFrame + 1) * 1_000_000 / Int64(rate),
              endSampleUs: (finalFrame - 1) * 1_000_000 / Int64(rate))
          }
        }
      }
    }
    // ExtAudioFileWrapAudioFileID does not own the underlying AudioFileID.
    // An unsuccessful native close must not free its callback context or FD.
    let decoderClosed = decoded == nil || ExtAudioFileDispose(decoded!) == noErr
    let audioClosed = decoderClosed && (audio == nil || AudioFileClose(audio!) == noErr)
    guard decoderClosed && audioClosed else {
      return AppleAacInspectionResult(file: RecordingFileClosed(released: false, valid: false,
        bytes: file.byteCount), metadata: nil)
    }
    Unmanaged<AppleAacInputView>.fromOpaque(context).release()
    var recovered: AppleAacRecoveredMemo?
    if let plan, let memo, metadata != nil, let digest = view.sha256(),
       file.matchesSHA256(memo.sha256, bytes: memo.bytes) {
      recovered = AppleAacRecoveredMemo(sourceBytes: memo.bytes, sha256: digest, durationWords: plan.durationWords)
    }
    let closed = file.finish(finalized: metadata != nil && (!recovering || recovered != nil))
    return AppleAacInspectionResult(file: closed, metadata: closed.valid ? metadata : nil,
      recovered: closed.valid ? recovered : nil)
  }

  private static func containsPackets(_ audio: AudioFileID, count: Int) -> Bool {
    var packets: UInt64 = 0
    var size = UInt32(MemoryLayout<UInt64>.size)
    return AudioFileGetProperty(audio, kAudioFilePropertyAudioDataPacketCount, &size, &packets) == noErr &&
      size == MemoryLayout<UInt64>.size && UInt64(count) == packets
  }
}

extension RecordingOutputFile {
  func matchesSHA256(_ expected: String, bytes: Int) -> Bool {
    guard bytes > 0, byteCount == bytes else { return false }
    return recordingSHA256(bytes: bytes, read: read) == expected && readingCurrent
  }
}

private func recordingSHA256(bytes: Int, read: (Int64, UnsafeMutableRawPointer, Int) -> Int?) -> String? {
  var digest = SHA256(), offset = 0
  while offset < bytes {
    let capacity = min(bytes - offset, 64 * 1024)
    var block = Data(count: capacity)
    let size = block.withUnsafeMutableBytes { raw -> Int? in
      guard let base = raw.baseAddress else { return nil }
      return read(Int64(offset), base, capacity)
    }
    guard size == capacity else { return nil }
    digest.update(data: block); offset += capacity
  }
  return digest.finalize().map { String(format: "%02x", $0) }.joined()
}
