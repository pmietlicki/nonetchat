import Foundation

/// ISO BMFF data references must be self-contained before a native codec sees
/// any bytes. Inspect fixed headers only; never allocate an atom-sized buffer.
enum RecordingContainer {
  static func hasOnlyLocalReferences(_ file: RecordingOutputFile, byteLimit: Int? = nil) -> Bool {
    let length = byteLimit ?? file.byteCount
    guard length > 0, length <= file.byteCount else { return false }
    var references = 0, movies = 0, media = 0
    let children = ["": "moov", "moov": "trak", "trak": "mdia",
                    "mdia": "minf", "minf": "dinf", "dinf": "dref"]
    let expectedVideoChildren = ["moov": 2, "trak": 1, "mdia": 1, "minf": 1, "dinf": 1]
    func bytes(_ offset: Int, _ count: Int) -> Data? {
      var data = Data(count: count)
      let read = data.withUnsafeMutableBytes { value -> Int? in
        guard let base = value.baseAddress else { return nil }
        return file.read(at: Int64(offset), into: base, count: count)
      }
      return read == count ? data : nil
    }
    func integer(_ data: Data) -> UInt64 {
      data.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    func walk(_ begin: Int, _ end: Int, _ parent: String) -> Bool {
      var offset = begin, count = 0
      while offset < end {
        guard end - offset >= 8, let header = bytes(offset, 8) else { return false }
        var length = integer(header.prefix(4)), width = 8
        let type = String(decoding: header.suffix(4), as: UTF8.self)
        if length == 1 {
          guard end - offset >= 16, let extended = bytes(offset + 8, 8) else { return false }
          length = integer(extended); width = 16
        } else if length == 0 { length = UInt64(end - offset) }
        guard length >= width, length <= end - offset else { return false }
        let next = offset + Int(length), payload = offset + width
        if parent.isEmpty && type == "moov" { movies += 1 }
        if parent.isEmpty && type == "mdat" { media += 1 }
        if children[parent] == type {
          count += 1
          if type == "dref" {
            guard next - payload == 20, let full = bytes(payload, 8),
                  integer(full.prefix(4)) == 0, integer(full.suffix(4)) == 1,
                  let entry = bytes(payload + 8, 12),
                  integer(entry.prefix(4)) == 12,
                  String(decoding: entry[4..<8], as: UTF8.self) == "url ",
                  integer(entry.suffix(4)) == 1 else { return false }
            references += 1
          } else if !walk(payload, next, type) { return false }
        }
        offset = next
      }
      guard offset == end else { return false }
      if file.content == .audioVideo, let expected = expectedVideoChildren[parent] {
        return count == expected
      }
      return true
    }
    return walk(0, length, "") &&
      movies == 1 && media > 0 && references > 0
  }
}

/// A virtual CMAF prefix of one closed local memento. It never writes to the
/// original. Only the three bounded duration words may differ in the view.
struct RecordingCmafMemoPrefix: Sendable {
  struct DurationWord: Sendable {
    let offset: Int
    let bytes: Data
  }

  let byteCount: Int
  let audioPackets: Int
  let durationWords: [DurationWord]

  func applyDurationWords(to bytes: UnsafeMutableRawBufferPointer, at offset: Int) {
    for word in durationWords {
      let begin = max(offset, word.offset), end = min(offset + bytes.count, word.offset + word.bytes.count)
      guard begin < end else { continue }
      for position in begin..<end { bytes[position - offset] = word.bytes[position - word.offset] }
    }
  }

  static func scan(file: RecordingOutputFile) -> Self? {
    guard file.audioProfile == .voiceMemo else { return nil }
    return CmafMemoScanner(size: file.byteCount, read: { offset, count in
      var data = Data(count: count)
      let read = data.withUnsafeMutableBytes { raw -> Int? in
        guard let base = raw.baseAddress else { return nil }
        return file.read(at: Int64(offset), into: base, count: count)
      }
      return read == count ? data : nil
    }).scan()
  }
}

/// Reads the CMAF structures of the segmented mono-AAC writer. Lengths are
/// bounded by the owned source, and no allocation is sized by an atom or run.
private struct CmafMemoScanner {
  private struct Box {
    let start: Int, width: Int, size: Int, type: String
    var payload: Int { start + width }
    var end: Int { start + size }
  }

  private struct Movie {
    let trackID: UInt32
    let movieScale: UInt32, mediaScale: UInt32
    let movieDuration: Int, trackDuration: Int, mediaDuration: Int
    let sampleDuration: UInt32, sampleSize: UInt32
  }

  private struct Fragment {
    let sequence: UInt32
    let start: UInt64, duration: UInt64
    let offset: Int, payload: Int, packets: Int
  }

  let size: Int
  let read: (Int, Int) -> Data?

  func scan() -> RecordingCmafMemoPrefix? {
    guard let file = box(at: 0, within: size), file.type == "ftyp", file.size - file.width >= 8,
          let header = box(at: file.end, within: size), header.type == "moov", header.end <= size,
          let movie = movie(in: header) else { return nil }
    var position = header.end, lastEnd = header.end, packets = 0
    var priorSequence: UInt32?
    var decodeEnd: UInt64 = 0

    while position < size {
      if incompleteHeader(at: position, types: ["styp", "moof"]) { break }
      guard var root = box(at: position, within: size) else { return nil }
      if root.type == "styp" {
        guard root.size - root.width >= 8 else { return nil }
        if root.end >= size || incompleteHeader(at: root.end, types: ["moof"]) { break }
        guard let next = box(at: root.end, within: size) else { return nil }
        root = next
      }
      guard root.type == "moof" else { return nil }
      if root.end > size { break }
      guard let fragment = fragment(in: root, movie: movie), fragment.start == decodeEnd else { return nil }
      if let priorSequence {
        guard priorSequence < UInt32.max, fragment.sequence == priorSequence + 1 else { return nil }
      }
      if root.end == size || partialMediaHeader(at: root.end, bytes: fragment.payload) { break }
      guard let media = box(at: root.end, within: size), media.type == "mdat",
            media.size - media.width == fragment.payload,
            fragment.offset == media.payload - root.start else { return nil }
      if media.end > size { break }
      let next = decodeEnd.addingReportingOverflow(fragment.duration)
      guard !next.overflow else { return nil }
      decodeEnd = next.partialValue
      packets += fragment.packets
      priorSequence = fragment.sequence
      lastEnd = media.end
      position = media.end
    }

    guard packets > 0, let mediaTicks = UInt32(exactly: decodeEnd) else { return nil }
    let numerator = UInt64(mediaTicks) * UInt64(movie.movieScale)
    let scale = UInt64(movie.mediaScale)
    guard let movieTicks = UInt32(exactly: numerator / scale + (numerator % scale == 0 ? 0 : 1)) else { return nil }
    func patch(_ offset: Int, _ value: UInt32) -> RecordingCmafMemoPrefix.DurationWord {
      var word = value.bigEndian
      return .init(offset: offset, bytes: withUnsafeBytes(of: &word) { Data($0) })
    }
    return RecordingCmafMemoPrefix(byteCount: lastEnd, audioPackets: packets, durationWords: [
      patch(movie.movieDuration, movieTicks), patch(movie.trackDuration, movieTicks), patch(movie.mediaDuration, mediaTicks),
    ])
  }

  private func movie(in root: Box) -> Movie? {
    guard let global = only("mvhd", in: root),
          let track = only("trak", in: root), let trackHeader = only("tkhd", in: track),
          let media = only("mdia", in: track), let mediaHeader = only("mdhd", in: media),
          let handler = only("hdlr", in: media), handler.end - handler.payload >= 12,
          read(handler.payload + 8, 4) == Data("soun".utf8),
          let fragments = only("mvex", in: root), let defaults = only("trex", in: fragments),
          defaults.end - defaults.payload == 24, uint32(at: defaults.payload) == 0,
          let globalFields = durationFields(global, track: false),
          let trackFields = durationFields(trackHeader, track: true),
          let mediaFields = durationFields(mediaHeader, track: false),
          uint32(at: defaults.payload + 4) == trackFields.value, trackFields.value > 0,
          uint32(at: defaults.payload + 8) == 1, globalFields.value > 0,
          mediaFields.value == UInt32(RecordingAacProfile.voiceMemo.sampleRate),
          let sampleDuration = uint32(at: defaults.payload + 12),
          let sampleSize = uint32(at: defaults.payload + 16) else { return nil }
    return Movie(trackID: trackFields.value, movieScale: globalFields.value,
      mediaScale: mediaFields.value, movieDuration: globalFields.offset, trackDuration: trackFields.offset,
      mediaDuration: mediaFields.offset, sampleDuration: sampleDuration, sampleSize: sampleSize)
  }

  private func durationFields(_ box: Box, track: Bool) -> (value: UInt32, offset: Int)? {
    guard let version = read(box.payload, 1)?.first, version <= 1 else { return nil }
    let valueOffset = box.payload + (version == 0 ? 12 : 20)
    let duration = valueOffset + (track ? 8 : 4)
    guard box.end - duration >= (version == 0 ? 4 : 8),
          let value = uint32(at: valueOffset) else { return nil }
    if version == 1 {
      // The existing journal recipe replaces three 32-bit words. Its offsets
      // can address the low word of v1 durations only when the high word is zero.
      guard uint32(at: duration) == 0 else { return nil }
    }
    return (value, version == 0 ? duration : duration + 4)
  }

  private func fragment(in root: Box, movie: Movie) -> Fragment? {
    guard let header = only("mfhd", in: root), header.end - header.payload == 8,
          uint32(at: header.payload) == 0, let sequence = uint32(at: header.payload + 4),
          let track = only("traf", in: root),
          let trackHeader = only("tfhd", in: track),
          let decodeTime = only("tfdt", in: track),
          let defaults = fragmentDefaults(trackHeader, movie: movie),
          let start = decodeStart(decodeTime),
          let samples = runTotals(in: track, defaults: defaults) else { return nil }
    return Fragment(sequence: sequence, start: start, duration: samples.duration,
      offset: samples.offset, payload: samples.size, packets: samples.count)
  }

  private func fragmentDefaults(_ box: Box, movie: Movie) -> (duration: UInt32, size: UInt32)? {
    guard box.end - box.payload >= 8, let flags = uint32(at: box.payload),
          flags & ~UInt32(0x02003a) == 0, uint32(at: box.payload + 4) == movie.trackID else { return nil }
    let expected = 8 + (flags & 0x3a).nonzeroBitCount * 4
    guard box.end - box.payload == expected else { return nil }
    var at = box.payload + 8
    if flags & 2 != 0 {
      guard uint32(at: at) == 1 else { return nil }
      at += 4
    }
    var duration = movie.sampleDuration, size = movie.sampleSize
    if flags & 8 != 0 {
      guard let value = uint32(at: at) else { return nil }
      duration = value; at += 4
    }
    if flags & 16 != 0 {
      guard let value = uint32(at: at) else { return nil }
      size = value
    }
    return (duration, size)
  }

  private func decodeStart(_ box: Box) -> UInt64? {
    switch (uint32(at: box.payload), box.end - box.payload) {
    case (0?, 8): return uint32(at: box.payload + 4).map(UInt64.init)
    case (0x01000000?, 12): return number(at: box.payload + 4, length: 8)
    default: return nil
    }
  }

  private func runTotals(in track: Box, defaults: (duration: UInt32, size: UInt32))
    -> (duration: UInt64, size: Int, offset: Int, count: Int)? {
    var position = track.payload
    var firstOffset: Int?
    var duration: UInt64 = 0
    var size = 0, count = 0
    while position < track.end {
      guard let child = box(at: position, within: track.end), child.end <= track.end else { return nil }
      position = child.end
      guard child.type == "trun" else { continue }
      guard let run = runTotals(child, defaultDuration: defaults.duration, defaultSize: defaults.size),
            run.size <= RecordingOutputFile.maxAccountBytes - size else { return nil }
      // AVAssetWriter divides one track into several consecutive runs.
      // Every run must start exactly where the preceding run's bytes end.
      let offset = firstOffset ?? run.offset
      guard run.offset == offset + size else { return nil }
      let nextDuration = duration.addingReportingOverflow(run.duration)
      guard !nextDuration.overflow else { return nil }
      firstOffset = offset
      duration = nextDuration.partialValue
      size += run.size
      count += run.count
    }
    guard let firstOffset else { return nil }
    return (duration, size, firstOffset, count)
  }

  private func runTotals(_ box: Box, defaultDuration: UInt32, defaultSize: UInt32)
    -> (duration: UInt64, size: Int, offset: Int, count: Int)? {
    guard box.end - box.payload >= 12, let flags = uint32(at: box.payload),
          flags & ~UInt32(0x01000f05) == 0, flags & 1 != 0,
          !(flags & 4 != 0 && flags & 0x400 != 0),
          let packets = uint32(at: box.payload + 4), packets > 0,
          let offset = uint32(at: box.payload + 8), offset <= Int32.max else { return nil }
    let stride = (flags & 0xf00).nonzeroBitCount * 4
    let count = Int(packets)
    var at = box.payload + (flags & 4 == 0 ? 12 : 16)
    guard box.end - at == count * stride else { return nil }
    let hasDuration = flags & 0x100 != 0, hasSize = flags & 0x200 != 0
    guard hasDuration || defaultDuration > 0, hasSize || defaultSize > 0 else { return nil }
    var duration = UInt64(hasDuration ? 0 : defaultDuration) * UInt64(packets)
    var size = UInt64(hasSize ? 0 : defaultSize) * UInt64(packets)
    guard size <= UInt64(RecordingOutputFile.maxAccountBytes) else { return nil }
    if hasDuration || hasSize || flags & 0x800 != 0 {
      for _ in 0..<count {
        if hasDuration {
          guard let value = uint32(at: at), value > 0 else { return nil }
          duration += UInt64(value); at += 4
        }
        if hasSize {
          guard let value = uint32(at: at), value > 0 else { return nil }
          size += UInt64(value); at += 4
        }
        if flags & 0x400 != 0 { at += 4 }
        if flags & 0x800 != 0 {
          guard uint32(at: at) == 0 else { return nil } // No rearranged timestamps in local AAC.
          at += 4
        }
      }
    }
    guard size <= UInt64(RecordingOutputFile.maxAccountBytes) else { return nil }
    return (duration, Int(size), Int(offset), count)
  }

  private func only(_ type: String, in parent: Box) -> Box? {
    var at = parent.payload
    var result: Box?
    while at < parent.end {
      guard let child = box(at: at, within: parent.end), child.end <= parent.end else { return nil }
      if child.type == type {
        guard result == nil else { return nil }
        result = child
      }
      at = child.end
    }
    return result
  }

  private func box(at: Int, within end: Int) -> Box? {
    guard end - at >= 8, let length = uint32(at: at),
          let type = read(at + 4, 4), type.count == 4 else { return nil }
    let width = length == 1 ? 16 : 8
    guard end - at >= width, let size = length == 1 ? number(at: at + 8, length: 8) : UInt64(length),
          size >= width, size <= UInt64(Int.max - at) else { return nil }
    return Box(start: at, width: width, size: Int(size), type: String(decoding: type, as: UTF8.self))
  }

  private func partialMediaHeader(at offset: Int, bytes: Int) -> Bool {
    let count = size - offset
    guard count > 0, count < 16, let observed = read(offset, count) else { return false }
    var shortSize = UInt32(bytes + 8).bigEndian
    var extendedSize = UInt64(bytes + 16).bigEndian
    var marker = UInt32(1).bigEndian
    let type = Data("mdat".utf8)
    let short = withUnsafeBytes(of: &shortSize) { Data($0) } + type
    let long = withUnsafeBytes(of: &marker) { Data($0) } + type +
      withUnsafeBytes(of: &extendedSize) { Data($0) }
    return count < short.count && short.prefix(count) == observed || long.prefix(count) == observed
  }

  private func incompleteHeader(at offset: Int, types: [String]) -> Bool {
    let count = size - offset
    guard count > 0, count < 16 else { return false }
    if count >= 4 {
      guard let length = uint32(at: offset), length == 1 || length >= 8,
            length == 1 || count < 8 else { return false }
    }
    let typeBytes = min(max(count - 4, 0), 4)
    if typeBytes == 0 { return true }
    guard let type = read(offset + 4, typeBytes) else { return false }
    return types.contains { Data($0.utf8.prefix(typeBytes)) == type }
  }

  private func number(at: Int, length: Int) -> UInt64? {
    guard at >= 0, length <= size - at, let bytes = read(at, length), bytes.count == length else { return nil }
    return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
  }

  private func uint32(at: Int) -> UInt32? { number(at: at, length: 4).flatMap(UInt32.init(exactly:)) }
}
