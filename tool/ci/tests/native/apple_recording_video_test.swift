import Foundation

@main struct AppleRecordingVideoTest {
  private struct Fixture: Sendable {
    private let account = String(repeating: "a", count: 64)
    private let id = String(repeating: "b", count: 24)
    let root: URL, path: URL
    let inputs = RecordingVideoInputs()
    let worker: RecordingVideoWorker

    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      let directory = root.appendingPathComponent("NoNetChatRecordings/\(account)/\(id)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let marker = "{\"version\":1,\"account\":\"\(account)\",\"id\":\"\(id)\",\"binding\":\"\(String(repeating: "c", count: 64))\"}"
      try Data(marker.utf8).write(to: directory.appendingPathComponent(".owner"))
      path = directory.appendingPathComponent("video.mp4")
      let output = RecordingOutputFile(support: root, path: path.path, accountHash: account,
        id: id, content: .audioVideo, maximumBytes: RecordingOutputFile.maxAccountBytes, backup: { _ in true })
      worker = RecordingVideoWorker(file: output, inputs: inputs)
    }

    func capture(video: Bool) async -> RecordingFileClosed {
      await withCheckedContinuation { done in
        precondition(worker.start(prepared: { accepted in
          guard accepted else { return }
          DispatchQueue.global().async {
            produce(video: video)
            worker.stop()
          }
        }, closed: { done.resume(returning: $0) }))
      }
    }

    private func produce(video: Bool) {
      let rate = 16_000, blockFrames = 160
      let width = 640, height = 480
      let chroma = [UInt8](repeating: 128, count: width * height / 4)
      var frameIndex = 0
      // Eight seconds pass the approved six-second writer interval. A second
      // rotation exercises the same canvas in the original closed file.
      for block in 0..<(video ? 800 : 1) {
        let elapsed = Int64(block) * 10_000_000
        let pcm = (0..<blockFrames).map { frame in
          Int16(sin(Double(block * blockFrames + frame) * 2 * Double.pi * 440 / Double(rate)) * 4096)
        }
        let accepted = pcm.withUnsafeBytes {
          inputs.audio.push($0.baseAddress, bits: 16, rate: rate, channels: 1, frames: blockFrames, localNs: elapsed)
        }
        guard accepted == .accepted else { return }
        let time = Int64(frameIndex) * 1_000_000_000 / 30
        if video && time <= elapsed {
          let luma = [UInt8](repeating: 16 + UInt8(frameIndex % 200), count: width * height)
          let wrote = luma.withUnsafeBytes { y in
            chroma.withUnsafeBytes { uv in
              inputs.video.push(width: width, height: height, rotation: block < 400 ? 0 : 90, localNs: time,
                y: .init(base: y.baseAddress!, stride: width),
                u: .init(base: uv.baseAddress!, stride: width / 2),
                v: .init(base: uv.baseAddress!, stride: width / 2))
            }
          }
          guard wrote else { return }
          frameIndex += 1
        }
        if video { Thread.sleep(forTimeInterval: 0.01) }
      }
    }

    func read() async -> AppleVideoInspectionResult {
      await AppleVideoInspection.read(RecordingOutputFile(support: root, path: path.path,
        accountHash: account, id: id, content: .audioVideo, access: .input, backup: { _ in true }))
    }
  }

  static func main() async throws {
    let fixture = try Fixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let written = await fixture.capture(video: true)
    precondition(written.released && written.valid && written.bytes > 0 && !written.byteLimit)
    let result = await fixture.read()
    guard let media = result.metadata else { fatalError("Closed audiovisual output failed independent inspection") }
    precondition(result.file.released && result.file.valid && result.file.bytes == written.bytes)
    precondition(media.videoFrames == 240 && media.firstFrameUs < media.secondFrameUs)
    precondition(media.audio.firstSampleUs < media.audio.secondSampleUs &&
      media.audio.endSampleUs > media.audio.secondSampleUs && media.endFrameUs > media.secondFrameUs)
    print("APPLE_RECORDING_VIDEO_CASE_OK:multiplexed-h264-aac-owner")
    print("APPLE_RECORDING_VIDEO_TIMELINE:\(media.audio.firstSampleUs),\(media.firstFrameUs),\(media.audio.endSampleUs),\(media.endFrameUs),\(media.audio.durationUs),\(written.bytes)")

    let missing = try Fixture()
    defer { try? FileManager.default.removeItem(at: missing.root) }
    let partial = await missing.capture(video: false)
    precondition(partial.released && !partial.valid && partial.bytes == 0)
    print("APPLE_RECORDING_VIDEO_CASE_OK:missing-received-video-refused")
    print("APPLE_RECORDING_VIDEO_OK:2")
  }
}
