import Flutter
import UIKit

/// The app lends a claimed copy once, through the same channel as Android.
final class AppleShareApp {
  private let queue = DispatchQueue(label: "com.nonetchat.shared-content", qos: .utility)
  private let startedAt = Date()
  private var prepared = false
  private var loan: AppleShareInbox.Loan?
  private var releasing = false

  @MainActor func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) -> Bool {
    switch call.method {
    case "claimSharedContent":
      guard UIApplication.shared.applicationState == .active,
            UIApplication.shared.isProtectedDataAvailable,
            !NotificationActions.localResetPending() else { result(nil); return true }
      run(result) { try self.claim() }
    case "releaseSharedContent":
      guard let id = call.arguments as? String else { result(false); return true }
      run(result) {
        guard self.loan?.id == id else { return false }
        self.releasing = true
        try self.releaseLoan()
        return true
      }
    case "eraseSharedContent":
      guard NotificationActions.localResetPending() else {
        result(FlutterError(code: "UNAVAILABLE", message: "Shared content reset unavailable", details: nil))
        return true
      }
      run(result) {
        try AppleShareInbox.shared()?.erase()
        self.loan = nil
        self.releasing = false
        self.prepared = false
        return nil
      }
    default:
      return false
    }
    return true
  }

  private func claim() throws -> [String: Any]? {
    if releasing { try releaseLoan() }
    guard loan == nil, !NotificationActions.localResetPending(),
          let inbox = AppleShareInbox.shared() else { return nil }
    if !prepared {
      try inbox.removeAbandonedCopies(appStartedAt: startedAt)
      prepared = true
    }
    guard let original = try inbox.claim() else { return nil }
    loan = original
    var value: [String: Any] = ["id": original.id, "files": original.files]
    if let text = original.text { value["text"] = text }
    return value
  }

  private func releaseLoan() throws {
    try loan?.release()
    loan = nil
    releasing = false
  }

  private func run(_ result: @escaping FlutterResult, _ work: @escaping () throws -> Any?) {
    queue.async {
      let value: Any?
      do { value = try work() }
      catch { value = FlutterError(code: "IO_ERROR", message: "Shared content unavailable", details: nil) }
      DispatchQueue.main.async { result(value) }
    }
  }
}
