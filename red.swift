import Foundation
import UniformTypeIdentifiers

/// The same native String request as ShareImporter, with the system plain-text provider.
/// The fixture is meant to run against the Apple SDK, preferably on the iOS Simulator.
@main
enum AppleSelectedTextProviderTest {
  static func main() async {
    let fixture = "Banc060TexteSelectionne"
    let provider = NSItemProvider(item: fixture as NSString, typeIdentifier: UTType.plainText.identifier)
    guard provider.canLoadObject(ofClass: String.self) else {
      print("RED: native plain-text provider cannot supply String")
      exit(1)
    }

    let outcome: Result<String, Error> = await withCheckedContinuation { continuation in
      _ = provider.loadObject(ofClass: String.self) { value, error in
        if let error {
          continuation.resume(returning: .failure(error))
        } else if let value {
          continuation.resume(returning: .success(value))
        } else {
          continuation.resume(returning: .failure(CocoaError(.fileReadUnknown)))
        }
      }
    }

    switch outcome {
    case .success(let value) where value == fixture:
      print("GREEN: native selected text already loads as String")
    case .success:
      print("RED: native selected text did not round-trip")
      exit(1)
    case .failure(let error):
      let native = error as NSError
      print("RED: native selected text failed, domain=\(native.domain), code=\(native.code)")
      exit(1)
    }
  }
}
