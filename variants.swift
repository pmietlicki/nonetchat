import Foundation
import UniformTypeIdentifiers

@main
enum Variants {
  static func load(_ p: NSItemProvider) async -> String {
    guard p.canLoadObject(ofClass: String.self) else { return "cannot" }
    return await withCheckedContinuation { c in
      _ = p.loadObject(ofClass: String.self) { v, e in
        if let e = e as NSError? { c.resume(returning: "error \(e.domain) \(e.code)") }
        else { c.resume(returning: v == nil ? "nil" : "ok \(v!.count)") }
      }
    }
  }
  static func raw(_ p: NSItemProvider) async -> String {
    guard let type = p.registeredTypeIdentifiers.first else { return "no type" }
    return await withCheckedContinuation { c in
      _ = p.loadDataRepresentation(forTypeIdentifier: type) { d, e in
        guard let d else { c.resume(returning: "data error \((e as NSError?)?.code ?? 0)"); return }
        let archived = d.prefix(6) == Data("bplist".utf8)
        let s = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSString.self, from: d)
        c.resume(returning: "data \(d.count) bplist=\(archived) unarchived=\(s?.length ?? -1)")
      }
    }
  }
  static func main() async {
    let t = "Banc060TexteSelectionne"
    let cases: [(String, NSItemProvider)] = [
      ("item plain-text", NSItemProvider(item: t as NSString, typeIdentifier: UTType.plainText.identifier)),
      ("item utf8", NSItemProvider(item: t as NSString, typeIdentifier: UTType.utf8PlainText.identifier)),
      ("item text", NSItemProvider(item: t as NSString, typeIdentifier: UTType.text.identifier)),
      ("object", NSItemProvider(object: t as NSString)),
      ("item data plain-text", NSItemProvider(item: Data(t.utf8) as NSData, typeIdentifier: UTType.plainText.identifier)),
    ]
    for (name, p) in cases {
      print("\(name): types=\(p.registeredTypeIdentifiers) load=\(await load(p)) raw=\(await raw(p))")
    }
  }
}
