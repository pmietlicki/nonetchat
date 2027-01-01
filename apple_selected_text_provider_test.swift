import Foundation
import UniformTypeIdentifiers

private enum Failure: Error {
  case assertion(String)
}

@main
enum AppleSelectedTextProviderTest {
  private static let fixture = "Banc060TexteSelectionne"

  static func main() async throws {
    for type in [UTType.plainText, .utf8PlainText] {
      let provider = NSItemProvider(item: fixture as NSString, typeIdentifier: type.identifier)
      try require(ShareRepresentation.select(provider) == .text(type.identifier), type.identifier)
      let text = await loadText(provider)
      try require(text == fixture, "archived \(type.identifier)")
    }

    let opaque = NSItemProvider(item: fixture as NSString, typeIdentifier: UTType.text.identifier)
    try require(ShareRepresentation.select(opaque) == .archivedTextOrFile(UTType.text.identifier), "public.text routing")
    let opaqueText = await loadText(opaque)
    try require(opaqueText == fixture, "archived public.text")

    let object = NSItemProvider(object: fixture as NSString)
    let plain = NSItemProvider(item: Data(fixture.utf8) as NSData, typeIdentifier: UTType.plainText.identifier)
    for provider in [object, plain] {
      let text = await loadText(provider)
      try require(text == fixture, "plain String path")
    }

    let empty = try archive("")
    var receivedEmpty: String?
    ShareTextArchive.receive(empty, nil, current: { true }) { receivedEmpty = $0 }
    try require(receivedEmpty == "", "empty NSString")

    let other = try NSKeyedArchiver.archivedData(withRootObject: NSNumber(value: 42), requiringSecureCoding: true)
    for bytes in [Data([1, 2, 3]), other] {
      var callbacks = 0
      try requireNoText(bytes, calls: &callbacks)
      try require(callbacks == 1, "failed archive completes once")
    }

    var cancelledCallbacks = 0
    ShareTextArchive.receive(empty, nil, current: { false }) { _ in cancelledCallbacks += 1 }
    try require(cancelledCallbacks == 0, "late archive after cancellation")
    var checks = 0
    ShareTextArchive.receive(empty, nil, current: { checks += 1; return checks == 1 }) {
      _ in cancelledCallbacks += 1
    }
    try require(checks == 2 && cancelledCallbacks == 0, "cancellation during archive decoding")

    let oversized = try archive(String(repeating: "a", count: AppleShareInbox.maxTextUnits + 1))
    var oversizedText: String?
    ShareTextArchive.receive(oversized, nil, current: { true }) { oversizedText = $0 }
    guard let oversizedText else { throw Failure.assertion("oversized fixture must decode first") }
    let group = FileManager.default.temporaryDirectory.appendingPathComponent("share-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: group, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: group) }
    let inbox = AppleShareInbox(group: group)
    let staging = try inbox.stage()
    try staging.appendText("")
    do {
      try staging.appendText(oversizedText)
      throw Failure.assertion("original text limit must apply after decoding")
    } catch AppleShareError.textLimit {
      try require(try inbox.claim() == nil, "no publication after oversized text")
    }
    print("NATIVE_SELECTED_TEXT_PROVIDER_OK")
  }

  private static func loadText(_ provider: NSItemProvider) async -> String? {
    let identifier: String?
    switch ShareRepresentation.select(provider) {
    case .text(let selected):
      let value: String? = await withCheckedContinuation { continuation in
        _ = provider.loadObject(ofClass: String.self) { value, error in
          continuation.resume(returning: error == nil ? value : nil)
        }
      }
      if let value { return value }
      identifier = selected
    case .archivedTextOrFile(let selected):
      identifier = selected
    default:
      return nil
    }
    guard let identifier else { return nil }
    return await withCheckedContinuation { continuation in
      _ = ShareTextArchive.load(provider, identifier, current: { true }) {
        continuation.resume(returning: $0)
      }
    }
  }

  private static func archive(_ text: String) throws -> Data {
    try NSKeyedArchiver.archivedData(withRootObject: text as NSString, requiringSecureCoding: true)
  }

  private static func requireNoText(_ bytes: Data, calls: inout Int) throws {
    var result: String?
    ShareTextArchive.receive(bytes, nil, current: { true }) { text in
      calls += 1
      result = text
    }
    try require(result == nil, "invalid or non-NSString archive")
  }

  private static func require(_ condition: @autoclosure () throws -> Bool, _ reason: String) throws {
    FileHandle.standardError.write(Data(("check: " + reason + "\n").utf8)); guard try condition() else { throw Failure.assertion(reason) }
  }
}
