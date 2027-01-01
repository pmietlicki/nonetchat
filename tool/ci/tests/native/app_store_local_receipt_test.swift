import Foundation

@main
struct AppStoreLocalReceiptTest {
    static func check(_ accepted: Bool, _ name: String) {
        if !accepted {
            FileHandle.standardError.write(Data("APP_STORE_LOCAL_RECEIPT_CASE_FAIL:\(name)\n".utf8))
            preconditionFailure("App Store receipt case failed: \(name)")
        }
        FileHandle.standardOutput.write(Data("APP_STORE_LOCAL_RECEIPT_CASE_OK:\(name)\n".utf8))
    }

    static func main() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }

        let missingReceipt = folder.appendingPathComponent("receipt")
        check(!AppStoreLocalReceipt.exists(at: missingReceipt, simulator: false), "missing-file")
        check(!AppStoreLocalReceipt.exists(at: nil, simulator: false), "direct-distribution")

        let store = folder.appendingPathComponent("store")
        try manager.createDirectory(at: store, withIntermediateDirectories: false)
        let receipt = store.appendingPathComponent("receipt")
        try Data([1]).write(to: receipt)
        check(AppStoreLocalReceipt.exists(at: receipt, simulator: false), "receipt")
        check(!AppStoreLocalReceipt.exists(at: receipt, simulator: true), "simulator")

        let sandbox = folder.appendingPathComponent("sandboxReceipt")
        try Data([1]).write(to: sandbox)
        check(!AppStoreLocalReceipt.exists(at: sandbox, simulator: false), "sandbox")

        let directory = folder.appendingPathComponent("directory").appendingPathComponent("receipt")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        check(!AppStoreLocalReceipt.exists(at: directory, simulator: false), "directory")
        FileHandle.standardOutput.write(Data("APP_STORE_LOCAL_RECEIPT_OK:6\n".utf8))
    }
}
