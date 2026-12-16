import Foundation

@main struct RecordingInputFileTest {
  static func box(_ name: String, _ payload: Data) -> Data {
    let size = UInt32(payload.count + 8)
    return Data([UInt8(size >> 24), UInt8((size >> 16) & 255), UInt8((size >> 8) & 255), UInt8(size & 255)]) + Data(name.utf8) + payload
  }
  static func track(references: [Data] = [box("url ", Data([0, 0, 0, 1]))]) -> Data {
    var data = references.reduce(into: Data()) { result, reference in
      result += box("dref", Data([0, 0, 0, 0, 0, 0, 0, 1]) + reference)
    }
    for type in ["dinf", "minf", "mdia", "trak"] { data = box(type, data) }
    return data
  }
  static func movie(tracks: [Data] = [track()]) -> Data {
    let data = tracks.reduce(into: Data()) { $0 += $1 }
    return box("ftyp", Data("isom".utf8)) + box("moov", data) + box("mdat", Data([1, 2, 3]))
  }
  static func words(_ values: UInt32...) -> Data {
    values.reduce(into: Data()) { data, value in
      var word = value.bigEndian
      data.append(withUnsafeBytes(of: &word) { Data($0) })
    }
  }

  static func memoInitialization() -> Data {
    let file = box("ftyp", Data("cmfa".utf8) + words(0))
    let movieHeader = box("mvhd", words(0, 0, 0, 1_000, 0))
    let trackHeader = box("tkhd", words(0, 0, 0, 1, 0, 0))
    let mediaHeader = box("mdhd", words(0, 0, 0, 44_100, 0))
    let handler = box("hdlr", words(0, 0) + Data("soun".utf8))
    let references = box("dref", words(0, 1) + box("url ", words(1)))
    let info = box("minf", box("dinf", references))
    let track = box("trak", trackHeader + box("mdia", mediaHeader + handler + info))
    let extend = box("mvex", box("trex", words(0, 1, 1, 1024, 0, 0)))
    return file + box("moov", movieHeader + track + extend)
  }

  static func memoFragment(sequence: UInt32, from: UInt32, sampleSize: UInt32 = 2,
                           offsetError: UInt32 = 0) -> Data {
    let header = box("mfhd", words(0, sequence))
    let track = box("tfhd", words(0x020010, 1, sampleSize))
    let decodeTime = box("tfdt", words(0, from))
    let offset = UInt32(24 + 8 + track.count + decodeTime.count + 20 + 8)
    let run = box("trun", words(1, 4, offset + offsetError))
    let media = box("mdat", Data(repeating: 0x55, count: Int(sampleSize) * 4))
    return box("moof", header + box("traf", track + decodeTime + run)) + media
  }

  final class Fixture {
    let root: URL, path: URL
    let content: RecordingFileContent
    let account = String(repeating: "a", count: 64), id = String(repeating: "b", count: 24)
    init(_ data: Data = movie(), content: RecordingFileContent = .audio) throws {
      self.content = content
      root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      let leaf = root.appendingPathComponent("NoNetChatRecordings/\(account)/\(id)", isDirectory: true)
      path = leaf.appendingPathComponent(content.filename)
      try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
      try Data("{\"version\":1,\"account\":\"\(account)\",\"id\":\"\(id)\",\"binding\":\"\(String(repeating: "c", count: 64))\"}".utf8)
        .write(to: leaf.appendingPathComponent(".owner"))
      try data.write(to: path)
    }
    func input(calls: RecordingOutputFile.Calls = .init()) -> RecordingOutputFile {
      RecordingOutputFile(support: root, path: path.path, accountHash: account,
        id: id, content: content, access: .input, backup: { _ in true }, calls: calls)
    }
    var lockPath: String { root.appendingPathComponent(".NoNetChatRecordings_\(account).lock").path }
    let memoBinding = String(repeating: "d", count: 64)

    func openMemoLock() throws -> Int32 {
      try Data("{\"version\":3,\"account\":\"\(account)\",\"id\":\"\(id)\",\"purpose\":\"voiceMemo\",\"binding\":\"\(memoBinding)\"}".utf8)
        .write(to: path.deletingLastPathComponent().appendingPathComponent(".owner"))
      let descriptor = open(lockPath, O_CREAT | O_RDWR, mode_t(0o600))
      precondition(descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) == 0)
      return descriptor
    }

    func memo(_ descriptor: Int32, binding: String? = nil, budget: Int = 4096,
              access: RecordingFileAccess = .input) -> RecordingOutputFile {
      let loan = RecordingMemoFileLoan(binding: binding ?? memoBinding, descriptor: descriptor)!
      return RecordingOutputFile(support: root, path: path.path, accountHash: account,
        id: id, access: access, maximumBytes: budget, memoLoan: loan, backup: { _ in true })
    }

    deinit { try? FileManager.default.removeItem(at: root) }
  }

  static func main() throws {
    var checks = 0
    func check(_ value: Bool, line: UInt = #line) {
      checks += 1; if !value { fatalError("Input file check failed at \(line)") }
    }
    do {
      let f = try Fixture(), input = f.input()
      let original = try Data(contentsOf: f.path)
      check(input.prepare()); check(!input.append(Data([9])))
      var result = Data(count: original.count)
      let count = result.withUnsafeMutableBytes { input.read(at: 0, into: $0.baseAddress!, count: $0.count) }
      check(count == original.count && result == original)
      check(RecordingContainer.hasOnlyLocalReferences(input))
      check(input.finish(finalized: true).valid)
      check(try Data(contentsOf: f.path) == original)
      print("RECORDING_INPUT_CASE_OK:owned-read-without-write")
    }
    do {
      let reference = box("url ", Data([0, 0, 0, 0]) + Data("https://invalid.example/media".utf8))
      let f = try Fixture(movie(tracks: [track(references: [reference])])), input = f.input()
      check(input.prepare()); check(!RecordingContainer.hasOnlyLocalReferences(input))
      check(input.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:external-reference-rejected")
    }
    do {
      let f = try Fixture(box("mdat", Data([1, 2]))), input = f.input()
      check(input.prepare()); check(!RecordingContainer.hasOnlyLocalReferences(input))
      check(input.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:missing-reference-rejected")
    }
    do {
      let f = try Fixture(Data([0, 0, 0, 1]) + Data("moov".utf8) + Data(repeating: 255, count: 8))
      let input = f.input()
      check(input.prepare()); check(!RecordingContainer.hasOnlyLocalReferences(input))
      check(input.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:oversized-atom-rejected")
    }
    do {
      let f = try Fixture()
      var calls = RecordingOutputFile.Calls(); calls.sync = { _ in preconditionFailure("Read issued fsync") }
      let input = f.input(calls: calls)
      check(input.prepare()); check(input.finish(finalized: true).valid)
      print("RECORDING_INPUT_CASE_OK:read-only-close")
    }
    do {
      let f = try Fixture(), input = f.input()
      input.retireReads()
      check(!input.prepare()); check(input.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:retire-before-open")
    }
    do {
      let f = try Fixture(), input = f.input()
      check(input.prepare()); input.retireReads()
      var byte: UInt8 = 0
      check(input.read(at: 0, into: &byte, count: 1) == nil)
      check(input.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:retire-before-close")
    }
    do {
      let f = try Fixture(), input = f.input()
      check(input.prepare())
      try FileManager.default.moveItem(at: f.path, to: f.path.appendingPathExtension("original"))
      try movie().write(to: f.path)
      var byte: UInt8 = 0
      check(input.read(at: 0, into: &byte, count: 1) == nil)
      check(!input.finish(finalized: true).valid)
      print("RECORDING_INPUT_CASE_OK:replaced-file-rejected")
    }
    do {
      let f = try Fixture(), input = f.input()
      check(input.prepare())
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: f.path.path)
      var byte: UInt8 = 0
      check(input.read(at: 0, into: &byte, count: 1) == nil)
      check(!input.finish(finalized: true).valid)
      print("RECORDING_INPUT_CASE_OK:changed-file-rejected")
    }
    do {
      let f = try Fixture(), input = f.input()
      check(input.prepare())
      var byte: UInt8 = 0
      check(input.read(at: -1, into: &byte, count: 1) == nil)
      check(input.read(at: Int64(input.byteCount), into: &byte, count: 1) == 0)
      check(input.finish(finalized: true).valid)
      check(input.read(at: 0, into: &byte, count: 1) == nil)
      print("RECORDING_INPUT_CASE_OK:ranges-and-late-read")
    }
    do {
      let f = try Fixture(movie(tracks: [track(), track()]), content: .audioVideo)
      let input = f.input()
      check(input.prepare())
      check(input.matchesBinding(String(repeating: "c", count: 64)))
      check(!input.matchesBinding(String(repeating: "d", count: 64)))
      check(RecordingContainer.hasOnlyLocalReferences(input))
      check(input.finish(finalized: true).valid)
      print("RECORDING_INPUT_CASE_OK:two-local-tracks")
    }
    do {
      let local = box("url ", Data([0, 0, 0, 1]))
      let external = box("url ", Data([0, 0, 0, 0]) + Data("https://invalid.example/video".utf8))
      for tracks in [[track()], [track(), track(), track()],
                     [track(references: [local, local]), track(references: [])],
                     [track(), track(references: [external])]] {
        let f = try Fixture(movie(tracks: tracks), content: .audioVideo)
        let input = f.input()
        check(input.prepare())
        check(!RecordingContainer.hasOnlyLocalReferences(input))
        check(input.finish(finalized: false).released)
      }
      print("RECORDING_INPUT_CASE_OK:each-video-track-requires-one-local-reference")
    }
    do {
      let complete = movie(tracks: [track(), track()])
      let f = try Fixture(Data(complete.dropLast()), content: .audioVideo)
      let input = f.input()
      check(input.prepare())
      check(!RecordingContainer.hasOnlyLocalReferences(input))
      check(input.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:truncated-video-refused")
    }
    do {
      let f = try Fixture(), original = try Data(contentsOf: f.path)
      let descriptor = try f.openMemoLock()
      try FileManager.default.removeItem(at: f.path)
      let writer = f.memo(descriptor, access: .output)
      check(writer.audioProfile.sampleRate == 44_100 && writer.audioProfile.bitRate == 64_000)
      check(writer.prepare()); check(writer.append(original))
      check(writer.finish(finalized: true).valid)
      let reader = f.memo(descriptor)
      // The original owner can be closed by the harness immediately after
      // constructing the reader. A borrowed integer must not work here.
      check(close(descriptor) == 0); check(reader.prepare())
      let contender = open(f.lockPath, O_RDWR)
      check(contender >= 0)
      check(flock(contender, LOCK_EX | LOCK_NB) != 0)
      check(reader.matchesBinding(f.memoBinding)); check(RecordingContainer.hasOnlyLocalReferences(reader))
      check(reader.finish(finalized: true).valid)
      check(flock(contender, LOCK_EX | LOCK_NB) == 0); check(close(contender) == 0)
      print("RECORDING_INPUT_CASE_OK:memo-profile-keeps-the-original-storage-lock")
    }
    do {
      let f = try Fixture(), descriptor = try f.openMemoLock()
      defer { _ = close(descriptor) }
      let ordinary = f.input()
      check(ordinary.audioProfile.sampleRate == 16_000 && ordinary.audioProfile.bitRate == 20_000)
      let foreign = f.memo(descriptor, binding: String(repeating: "e", count: 64))
      let overBudget = f.memo(descriptor, budget: 1)
      for rejected in [ordinary, foreign, overBudget] {
        check(!rejected.prepare()); check(rejected.finish(finalized: false).released)
      }
      print("RECORDING_INPUT_CASE_OK:memo-rejects-other-purpose-binding-and-budget")
    }
    do {
      let f = try Fixture(), descriptor = try f.openMemoLock()
      defer { _ = close(descriptor) }
      let reader = f.memo(descriptor)
      check(reader.prepare())
      let oldLock = f.root.appendingPathComponent("previous.lock")
      try FileManager.default.moveItem(atPath: f.lockPath, toPath: oldLock.path)
      let replacement = open(f.lockPath, O_CREAT | O_RDWR, mode_t(0o600))
      check(replacement >= 0)
      defer { _ = close(replacement) }
      var sample: UInt8 = 0
      check(reader.read(at: 0, into: &sample, count: 1) == nil)
      check(!reader.finish(finalized: true).valid)
      let stale = f.memo(descriptor)
      check(!stale.prepare()); check(stale.finish(finalized: false).released)
      print("RECORDING_INPUT_CASE_OK:memo-rejects-replacement-account-lock")
    }
    do {
      let prefix = memoInitialization() + memoFragment(sequence: 1, from: 0)
      let next = memoFragment(sequence: 2, from: 4 * 1024, sampleSize: 1_000)
      let cut = prefix + next.prefix(next.count - 3_900)
      let f = try Fixture(cut), descriptor = try f.openMemoLock()
      defer { _ = close(descriptor) }
      let input = f.memo(descriptor, budget: cut.count)
      check(input.prepare())
      let plan = RecordingCmafMemoPrefix.scan(file: input)
      check(plan?.byteCount == prefix.count && plan?.audioPackets == 4)
      check(RecordingContainer.hasOnlyLocalReferences(input, byteLimit: plan?.byteCount))
      let original = try Data(contentsOf: f.path)
      var virtual = Data(original.prefix(prefix.count))
      virtual.withUnsafeMutableBytes { plan?.applyDurationWords(to: $0, at: 0) }
      check(plan?.durationWords.map { Array($0.bytes) } == [[0, 0, 0, 93], [0, 0, 0, 93], [0, 0, 16, 0]])
      check(virtual != prefix && (try? Data(contentsOf: f.path)) == original)
      check(input.finish(finalized: true).released)
      print("RECORDING_INPUT_CASE_OK:cmaf-memo-truncated-large-final-packet")
    }
    do {
      let header = memoInitialization()
      let first = memoFragment(sequence: 1, from: 0)
      let second = memoFragment(sequence: 2, from: 4 * 1024)
      let badOffset = memoFragment(sequence: 2, from: 4 * 1024, offsetError: 1)
      let badTime = memoFragment(sequence: 2, from: 2 * 1024)
      let cutHeader = Data(header.dropLast())
      let cutFirst = header + Data(first.dropLast())
      let completeFirst = header + first
      let foreignTail = completeFirst + Data(second.prefix(4)) + Data("junk".utf8)
      // The next mdat header is cut, but already declares the wrong length.
      let malformedMediaPrefix = completeFirst + Data(second.dropLast(16)) + words(9) + Data("m".utf8)
      for invalid in [cutHeader, cutFirst, completeFirst + badOffset, completeFirst + badTime,
                      foreignTail, malformedMediaPrefix] {
        let f = try Fixture(invalid), descriptor = try f.openMemoLock()
        defer { _ = close(descriptor) }
        let input = f.memo(descriptor)
        check(input.prepare()); check(RecordingCmafMemoPrefix.scan(file: input) == nil)
        check(input.finish(finalized: false).released)
      }
      print("RECORDING_INPUT_CASE_OK:cmaf-memo-rejects-malformed-complete-fragments")
    }
    if CommandLine.arguments.count == 2 {
      let captured = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
      let cut = Data(captured.dropLast())
      let f = try Fixture(cut), descriptor = try f.openMemoLock()
      defer { _ = close(descriptor) }
      let input = f.memo(descriptor, budget: cut.count)
      check(input.prepare())
      let plan = RecordingCmafMemoPrefix.scan(file: input)
      check(plan?.byteCount == 28_594 && plan?.audioPackets == 259)
      check(plan?.durationWords.map(\.bytes) == Array(repeating: words(265_216), count: 3))
      check(RecordingContainer.hasOnlyLocalReferences(input, byteLimit: plan?.byteCount))
      check(input.finish(finalized: true).valid)
      check(try Data(contentsOf: f.path) == cut)

      // The second trun starts at byte 974, its data_offset at byte 990.
      // Move that offset across the previous run or past the mdat.
      // The original sample lengths and mdat length still match.
      for offset: UInt32 in [5114, 5116, 28_000] {
        var discontinuous = cut
        discontinuous.replaceSubrange(990..<994, with: words(offset))
        let bad = try Fixture(discontinuous), lock = try bad.openMemoLock()
        defer { _ = close(lock) }
        let rejected = bad.memo(lock, budget: discontinuous.count)
        check(rejected.prepare())
        check(RecordingCmafMemoPrefix.scan(file: rejected) == nil)
        check(rejected.finish(finalized: false).released)
      }
      print("RECORDING_INPUT_CASE_OK:avfoundation-memo-multiple-runs")
    }
    print("RECORDING_INPUT_OK:\(checks)")
  }
}
