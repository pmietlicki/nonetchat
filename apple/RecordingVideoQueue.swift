import Foundation

struct RecordingI420Layout: Sendable {
  let width: Int, height: Int, chromaWidth: Int, chromaHeight: Int
  let yBytes: Int, chromaBytes: Int
  var byteCount: Int { yBytes + 2 * chromaBytes }

  init?(width: Int, height: Int) {
    let limit = RecordingPcmQueue.maxBytes
    guard width > 0, width <= limit, height > 0, height <= limit / width else { return nil }
    let y = width * height, cw = (width + 1) / 2, ch = (height + 1) / 2
    guard ch <= (limit - y) / 2 / cw else { return nil }
    self.width = width; self.height = height
    chromaWidth = cw; chromaHeight = ch; yBytes = y; chromaBytes = cw * ch
  }
}

struct RecordingVideoBlock: Sendable {
  let layout: RecordingI420Layout
  let rotation: Int
  let localNs: Int64
  let data: Data
}

/// Copy-only callback handoff, with the same limits as native/local_video_queue.h.
/// A full or invalid queue ends this recording and preserves its accepted tail.
final class RecordingVideoQueue: @unchecked Sendable {
  struct Plane {
    let base: UnsafeRawPointer
    let stride: Int

    fileprivate func fits(width: Int, height: Int) -> Bool {
      let limit = RecordingPcmQueue.maxBytes
      return stride >= width && stride <= limit && height - 1 <= (limit - width) / stride
    }

    fileprivate func copy(width: Int, height: Int, to output: UnsafeMutableRawPointer) {
      for row in 0..<height {
        memcpy(output.advanced(by: row * width), base.advanced(by: row * stride), width)
      }
    }
  }

  struct State: Equatable, Sendable {
    let accepting: Bool
    let failed: Bool
    let blocks: Int
    let bytes: Int
  }

  private let lock = NSLock()
  private let maxBlocks = RecordingPcmQueue.maxBlocks
  private var ring = [RecordingVideoBlock?](repeating: nil, count: RecordingPcmQueue.maxBlocks)
  private var head = 0, blocks = 0, bytes = 0
  private var lastNs: Int64?
  private var accepting = true, failed = false
  private let changed: @Sendable () -> Void

  init(changed: @escaping @Sendable () -> Void = {}) { self.changed = changed }

  @discardableResult func push(width: Int, height: Int, rotation: Int, localNs: Int64,
                               y: Plane, u: Plane, v: Plane) -> Bool {
    lock.lock()
    guard accepting else { lock.unlock(); return false }
    defer { lock.unlock(); changed() }
    guard let layout = RecordingI420Layout(width: width, height: height),
          rotation == 0 || rotation == 90 || rotation == 180 || rotation == 270,
          localNs >= 0, localNs >= (lastNs ?? 0),
          y.fits(width: width, height: height),
          u.fits(width: layout.chromaWidth, height: layout.chromaHeight),
          v.fits(width: layout.chromaWidth, height: layout.chromaHeight),
          blocks < maxBlocks, layout.byteCount <= RecordingPcmQueue.maxBytes - bytes,
          ring[head].map({ localNs - $0.localNs < 1_000_000_000 }) ?? true,
          let buffer = malloc(layout.byteCount) else {
      failed = true; accepting = false
      return false
    }
    y.copy(width: width, height: height, to: buffer)
    u.copy(width: layout.chromaWidth, height: layout.chromaHeight, to: buffer.advanced(by: layout.yBytes))
    v.copy(width: layout.chromaWidth, height: layout.chromaHeight,
           to: buffer.advanced(by: layout.yBytes + layout.chromaBytes))
    let data = Data(bytesNoCopy: buffer, count: layout.byteCount, deallocator: .free)
    ring[(head + blocks) % maxBlocks] = RecordingVideoBlock(layout: layout,
      rotation: rotation, localNs: localNs, data: data)
    blocks += 1; bytes += data.count; lastNs = localNs
    return true
  }

  func take() -> RecordingVideoBlock? {
    lock.lock(); defer { lock.unlock() }
    guard let block = ring[head] else { return nil }
    ring[head] = nil
    head = (head + 1) % maxBlocks
    blocks -= 1; bytes -= block.data.count
    return block
  }

  func seal(failed: Bool = false) {
    lock.lock()
    let notify = accepting
    if accepting { accepting = false; self.failed = failed }
    lock.unlock()
    if notify { changed() }
  }

  var state: State {
    lock.lock(); defer { lock.unlock() }
    return State(accepting: accepting, failed: failed, blocks: blocks, bytes: bytes)
  }
}
