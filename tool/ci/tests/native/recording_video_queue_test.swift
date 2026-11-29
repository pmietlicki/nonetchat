import Foundation

@main struct RecordingVideoQueueTest {
  static func push(_ queue: RecordingVideoQueue, time: Int64 = 0, rotation: Int = 0,
                   yStride: Int = 4) -> Bool {
    let y: [UInt8] = [1, 2, 3, 255, 4, 5, 6, 255, 7, 8, 9, 255]
    let u: [UInt8] = [10, 11, 255, 12, 13, 255]
    let v: [UInt8] = [14, 15, 255, 16, 17, 255]
    return y.withUnsafeBytes { yp in
      u.withUnsafeBytes { up in
        v.withUnsafeBytes { vp in
          queue.push(width: 3, height: 3, rotation: rotation, localNs: time,
            y: .init(base: yp.baseAddress!, stride: yStride),
            u: .init(base: up.baseAddress!, stride: 3),
            v: .init(base: vp.baseAddress!, stride: 3))
        }
      }
    }
  }

  static func main() {
    var checks = 0
    func check(_ value: Bool, line: UInt = #line) {
      checks += 1
      if !value { fatalError("Video input check failed at \(line)") }
    }
    do {
      let queue = RecordingVideoQueue()
      check(push(queue, time: 123, rotation: 90))
      check(queue.state.blocks == 1 && queue.state.bytes == 17)
      let frame = queue.take()
      check(frame?.data == Data(1...17) && frame?.rotation == 90 && frame?.localNs == 123)
      check(frame?.layout.chromaWidth == 2 && frame?.layout.chromaHeight == 2)
      check(queue.take() == nil && queue.state.bytes == 0)
      print("RECORDING_VIDEO_QUEUE_CASE_OK:owned-planar-copy")
    }
    do {
      let queue = RecordingVideoQueue()
      check(RecordingI420Layout(width: Int.max, height: Int.max) == nil)
      check(!push(queue, yStride: 2))
      check(queue.state.failed && !queue.state.accepting && queue.take() == nil)
      check(!push(queue))
      print("RECORDING_VIDEO_QUEUE_CASE_OK:invalid-plane-refused")
    }
    do {
      let queue = RecordingVideoQueue()
      check(push(queue, time: 100))
      check(!push(queue, time: 99))
      check(queue.state.failed && queue.take()?.localNs == 100)
      let timed = RecordingVideoQueue()
      check(push(timed))
      check(!push(timed, time: 1_000_000_000))
      check(timed.state.failed && timed.state.blocks == 1)
      print("RECORDING_VIDEO_QUEUE_CASE_OK:continuous-window")
    }
    do {
      let queue = RecordingVideoQueue()
      check((0..<RecordingPcmQueue.maxBlocks).allSatisfy { push(queue, time: Int64($0)) })
      check(!push(queue, time: Int64(RecordingPcmQueue.maxBlocks)) &&
            queue.state.blocks == RecordingPcmQueue.maxBlocks)
      let stopped = RecordingVideoQueue()
      check(push(stopped, rotation: 270))
      stopped.seal()
      check(!push(stopped) && !stopped.state.failed)
      check(stopped.take()?.rotation == 270 && stopped.take() == nil)
      print("RECORDING_VIDEO_QUEUE_CASE_OK:bounded-tail-after-seal")
    }
    print("RECORDING_VIDEO_QUEUE_OK:\(checks)")
  }
}
