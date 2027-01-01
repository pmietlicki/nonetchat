import Foundation

enum AppStoreLocalReceipt {
    #if targetEnvironment(simulator)
    static let isSimulator = true
    #else
    static let isSimulator = false
    #endif

    static func exists(at receipt: URL?, simulator: Bool = AppStoreLocalReceipt.isSimulator) -> Bool {
        guard !simulator, let receipt, receipt.isFileURL,
              receipt.lastPathComponent == "receipt",
              !receipt.pathComponents.contains("CoreSimulator"),
              let values = try? receipt.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else {
            return false
        }
        return size > 0
    }
}
