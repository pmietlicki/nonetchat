import Foundation

@main
struct AppStoreLocalReceiptTest {
    static func main() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }

        let receipt = folder.appendingPathComponent("receipt")
        precondition(!AppStoreLocalReceipt.exists(at: receipt, simulator: false))
        print("APP_STORE_LOCAL_RECEIPT_CASE_OK:missing-file")
        precondition(!AppStoreLocalReceipt.exists(at: nil, simulator: false))
        print("APP_STORE_LOCAL_RECEIPT_CASE_OK:direct-distribution")

        try Data([1]).write(to: receipt)
        precondition(AppStoreLocalReceipt.exists(at: receipt, simulator: false))
        print("APP_STORE_LOCAL_RECEIPT_CASE_OK:receipt")
        precondition(!AppStoreLocalReceipt.exists(at: receipt, simulator: true))
        print("APP_STORE_LOCAL_RECEIPT_CASE_OK:simulator")

        let sandbox = folder.appendingPathComponent("sandboxReceipt")
        try Data([1]).write(to: sandbox)
        precondition(!AppStoreLocalReceipt.exists(at: sandbox, simulator: false))
        print("APP_STORE_LOCAL_RECEIPT_CASE_OK:sandbox")

        try manager.removeItem(at: receipt)
        try manager.createDirectory(at: receipt, withIntermediateDirectories: false)
        precondition(!AppStoreLocalReceipt.exists(at: receipt, simulator: false))
        print("APP_STORE_LOCAL_RECEIPT_CASE_OK:directory")
        print("APP_STORE_LOCAL_RECEIPT_OK:6")
    }
}
