#if os(iOS)
import Flutter
#else
import FlutterMacOS
#endif
import Foundation
import UserNotifications
import CryptoKit
import Security
import Darwin

/// One durable inbox on the existing engine. The OS may suspend/terminate that
/// engine: accepted gestures remain pending until its next ordinary startup.
final class NotificationActions: NSObject, UNUserNotificationCenterDelegate {
  private let channel: FlutterMethodChannel
  private let io = DispatchQueue(label: "com.nonetchat.notification-actions")
  private let center = UNUserNotificationCenter.current()
  private let pendingAdds = DispatchGroup()
  private var upstream: UNUserNotificationCenterDelegate?
  private let preferences = UserDefaults.standard
  private let ownerKey = "nonet.notification.owner"
  private let maximum = 1000 // Existing private outbox bound.
  private let lifetime = 86_400_000.0 // Existing private outbox lifetime, ms.
  private var epoch = 0
  private var previewFeedbackEpoch = 0
  private var previewMutationEpoch = 0
  private var cleaningPrivatePreviews = false
  private var generation = UUID().uuidString
  // Only accessed on io. OS reads can complete out of order: retain categories
  // already admitted by this engine instead of replacing them with a stale read.
  private var knownCategories: [String: UNNotificationCategory] = [:]
  @MainActor var localMediaResponse: ((UNNotificationResponse) -> Void)?
  private lazy var alarms = ArrivalNotifications(center: center, io: io,
    clock: continuousMs, boot: boot, owner: { self.owner }, invalidate: { self.epoch += 1 }, post: post)

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "fr.pmietlicki.nonetchat/notification_actions", binaryMessenger: messenger)
    super.init()
    if let saved = preferences.string(forKey: "nonet.notification.generation"), UUID(uuidString: saved) != nil {
      generation = saved
    } else { preferences.set(generation, forKey: "nonet.notification.generation") }
    upstream = center.delegate
    center.delegate = self
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(nil); return }
      self.io.async {
        do {
          if call.method == "resetLocalData" {
            guard Self.localResetPending() else { throw Failure.invalid }
            self.eraseAfterPendingAdds(result)
            return
          }
          guard !Self.localResetPending() else { throw Failure.invalid }
          let args = call.arguments as? [String: Any] ?? [:]
          let value: Any?
          switch call.method {
          case "configure":
            guard let owner = args["owner"] as? String, !owner.isEmpty, owner.count <= 128 else { throw Failure.invalid }
            self.preferences.set(owner, forKey: self.ownerKey)
            value = nil
          case "arrivalRemaining": value = try self.alarms.remaining(args).map { Int64(ceil($0)) }
          case "arrivalCancel":
            guard let key = args["key"] as? String else { throw Failure.invalid }
            try self.alarms.cancel(key); value = nil
          case "journeyReconcile": try self.alarms.reconcile(args); value = nil
          case "arrivalSchedule":
            try self.alarms.schedule(args) { outcome in
              DispatchQueue.main.async {
                switch outcome {
                case .success(let armed): result(armed)
                case .failure: result(FlutterError(code: "UNAVAILABLE", message: "Arrival reminder unavailable", details: nil))
                }
              }
            }
            return
          case "takeOpen":
            let url = try self.directory().appendingPathComponent("open.json")
            if FileManager.default.fileExists(atPath: url.path) {
              let item = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: String]
              try FileManager.default.removeItem(at: url)
              value = item?["owner"] == self.owner ? item?["payload"] : nil
            } else { value = nil }
          case "post":
            try self.post(args) { outcome in
              DispatchQueue.main.async {
                switch outcome {
                case .success(let shown): result(shown)
                case .failure: result(FlutterError(code: "UNAVAILABLE", message: "Notification unavailable", details: nil))
                }
              }
            }
            return
          case "retireEnrichedPreviews":
            try self.retireEnrichedPreviews(args) { confirmed in
              DispatchQueue.main.async { result(confirmed) }
            }
            return
          case "dismissReadPreviews":
            try self.dismissReadPreviews(args) {
              DispatchQueue.main.async { result(nil) }
            }
            return
          case "pending": value = try self.pending(args)
          case "purge":
            try self.purge(args) {
              DispatchQueue.main.async { result(nil) }
            }
            return
          case "complete", "deferred":
            guard let token = args["token"] as? String, var row = try self.read(token),
                  row["state"] as? Int == 1 else { DispatchQueue.main.async { result(nil) }; return }
            let complete = call.method == "complete"
            if complete {
              // Keep only the original scope for a later purge of this card.
              row["state"] = 2; row.removeValue(forKey: "input"); row.removeValue(forKey: "kind")
              try self.write(token, row)
              guard let stored = try self.read(token), stored["state"] as? Int == 2,
                    stored["input"] == nil, stored["kind"] == nil else { throw Failure.invalid }
            }
            self.feedback(token, args["feedback"] as? String ?? "", state: complete ? 2 : 1)
            value = nil
          default: DispatchQueue.main.async { result(FlutterMethodNotImplemented) }; return
          }
          DispatchQueue.main.async { result(value) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "UNAVAILABLE", message: "Notification action unavailable", details: nil)) }
        }
      }
    }
  }

  private enum Failure: Error { case invalid, full }

  private static func localResetPending() -> Bool {
    guard var support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
      return true
    }
    #if os(macOS)
    // path_provider_foundation appends the bundle ID on macOS.
    guard let bundle = Bundle.main.bundleIdentifier else { return true }
    support.appendPathComponent(bundle, isDirectory: true)
    #endif
    let marker = support.appendingPathComponent(".NoNetChatResetPending")
    var metadata = stat()
    if lstat(marker.path, &metadata) == 0 { return true }
    return errno != ENOENT
  }

  private func addRequest(_ request: UNNotificationRequest, completion: ((Error?) -> Void)? = nil) {
    pendingAdds.enter()
    center.add(request) { error in
      defer { self.pendingAdds.leave() }
      completion?(error)
    }
  }

  private func eraseAfterPendingAdds(_ result: @escaping FlutterResult) {
    epoch += 1
    pendingAdds.notify(queue: io) {
      func finish(_ success: Bool) {
        DispatchQueue.main.async {
          result(success ? nil : FlutterError(code: "UNAVAILABLE", message: "Local reset unavailable", details: nil))
        }
      }
      do {
        let manager = FileManager.default
        let support = try manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
          appropriateFor: nil, create: true)
        for name in ["NoNetArrivalAlarms", "NoNetNotificationActions"] {
          let directory = support.appendingPathComponent(name)
          let exists = try manager.contentsOfDirectory(atPath: support.path).contains(name)
          if exists { try manager.removeItem(at: directory) }
          guard try !manager.contentsOfDirectory(atPath: support.path).contains(name) else {
            throw Failure.invalid
          }
        }
        self.preferences.removeObject(forKey: self.ownerKey)
        self.preferences.removeObject(forKey: "nonet.notification.generation")
        self.generation = UUID().uuidString
        self.center.removeAllPendingNotificationRequests()
        self.center.removeAllDeliveredNotifications()
        self.center.getPendingNotificationRequests { pending in
          self.center.getDeliveredNotifications { delivered in
            finish(pending.isEmpty && delivered.isEmpty)
          }
        }
      } catch { finish(false) }
    }
  }
  private func rememberCategories(_ existing: Set<UNNotificationCategory>,
    adding: Set<UNNotificationCategory>) {
    for value in existing where knownCategories[value.identifier] == nil {
      knownCategories[value.identifier] = value
    }
    for value in adding { knownCategories[value.identifier] = value }
    center.setNotificationCategories(Set(knownCategories.values))
  }
  func registerMediaCategory(_ category: UNNotificationCategory, completion: @escaping () -> Void) {
    center.getNotificationCategories { existing in
      self.io.async {
        self.rememberCategories(existing, adding: [category])
        DispatchQueue.main.async(execute: completion)
      }
    }
  }
  private var owner: String {
    Self.localResetPending() ? "" : preferences.string(forKey: ownerKey) ?? ""
  }
  private func continuousMs() -> Double {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1_000_000
  }
  private func boot() -> String {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0, size < 256 else { return "" }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "" }
    return String(cString: bytes)
  }
  private func tokenValid(_ token: String) -> Bool {
    token.range(of: "^[A-Za-z0-9_-]{24}$", options: .regularExpression) != nil
  }
  private func directory() throws -> URL {
    let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true)
    var url = root.appendingPathComponent("NoNetNotificationActions", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
    try url.setResourceValues(excluded)
    return url
  }
  private func files() throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory(), includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" && tokenValid($0.deletingPathExtension().lastPathComponent) }
  }
  private func read(_ token: String) throws -> [String: Any]? {
    guard tokenValid(token) else { return nil }
    let url = try directory().appendingPathComponent(token + ".json")
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
  }
  private func write(_ token: String, _ row: [String: Any]) throws {
    guard tokenValid(token) else { throw Failure.invalid }
    let data = try JSONSerialization.data(withJSONObject: row)
    guard data.count <= 16384 + 12000 + 8192 else { throw Failure.invalid }
    #if os(iOS)
    let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    #else
    let options: Data.WritingOptions = [.atomic]
    #endif
    let url = try directory().appendingPathComponent(token + ".json")
    try data.write(to: url, options: options)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
  private func categories(_ labels: [String: String], _ extensions: [String: Int]) throws -> (String, Set<UNNotificationCategory>) {
    for key in ["reply", "read", "coming", "where", "confirm", "extend"] {
      guard let text = labels[key], !text.isEmpty, text.count <= 500 else { throw Failure.invalid }
    }
    let encoded = try JSONSerialization.data(withJSONObject: ["labels": labels, "extensions": extensions], options: .sortedKeys)
    let suffix = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    let base = "nonet." + suffix
    // Authentication is required for actions exposing or sending private data.
    let reply = UNTextInputNotificationAction(identifier: "reply", title: labels["reply"]!, options: [.authenticationRequired],
      textInputButtonTitle: labels["reply"]!, textInputPlaceholder: labels["reply"]!)
    func action(_ key: String) -> UNNotificationAction {
      UNNotificationAction(identifier: key, title: labels[key]!, options: [.authenticationRequired])
    }
    let ordinary = UNNotificationCategory(identifier: base + ".chat", actions: [reply, action("read")], intentIdentifiers: [], options: [])
    let sos = UNNotificationCategory(identifier: base + ".sos", actions: [action("coming"), action("where"), reply], intentIdentifiers: [], options: [])
    let extend = extensions.sorted { $0.value < $1.value }.map {
      UNNotificationAction(identifier: "extend:\($0.value)", title: "\(labels["extend"]!) · \($0.key)", options: [.authenticationRequired])
    }
    let journey = UNNotificationCategory(identifier: base + ".journey", actions: [action("confirm")] + extend, intentIdentifiers: [], options: [])
    return (base, [ordinary, sos, journey])
  }
  private func post(_ args: [String: Any], completion: @escaping (Result<Bool, Error>) -> Void) throws {
    guard args["owner"] as? String == owner else { completion(.failure(Failure.invalid)); return }
    // Apple cannot exclude an individual notification from watch mirroring.
    #if os(iOS)
    if args["localOnly"] as? Bool == true { completion(.success(true)); return }
    #endif
    guard let logicalTag = args["tag"] as? String, logicalTag.hasPrefix("nonet:"),
          let title = args["title"] as? String, let body = args["body"] as? String,
          title.count <= 500, body.utf8.count <= 16000 else { throw Failure.invalid }
    // A global erasure retires ordinary request IDs as well as capabilities:
    // an asynchronous OS removal cannot erase a new notification of that chat.
    // Scheduled alarms retain their own revisioned/cancelable identifiers.
    let tag = args["scheduleSeconds"] == nil ? logicalTag + ":" + generation : logicalTag
    let content = UNMutableNotificationContent(); content.title = title; content.body = body
    content.threadIdentifier = logicalTag
    content.sound = .default // Never critical; OS Focus and sound settings win.
    // Native requests keep their full collision-resistant tag. They are routed
    // by this delegate; the macOS plugin only accepts numeric request IDs.
    content.userInfo = ["nonetOwner": owner, "nonetGeneration": generation, "payload": args["payload"] as? String ?? ""]
    for key in ["previewScope", "previewTarget", "previewReference", "previewAuthor"] {
      if let value = args[key] as? String { content.userInfo[key] = value }
    }
    if let generic = args["previewPrivacy"] as? String {
      content.userInfo["nonetGenericPreview"] = generic == "generic"
      content.userInfo["nonetPreviewSos"] = args["previewIsSos"] as? Bool == true
    }
    var added = Set<UNNotificationCategory>()
    if let context = args["context"] as? [String: Any], let labels = args["labels"] as? [String: String] {
      guard context["owner"] as? String == owner, let scope = context["scope"] as? String,
            ["contact", "group", "journey"].contains(scope) else { throw Failure.invalid }
      if let now = args["now"] as? Double { _ = try pending(["now": now]) }
      let allFiles = try files()
      if allFiles.count >= maximum {
        // An accepted reply is never evicted to offer another button.
        guard let unused = try allFiles.first(where: { try read($0.deletingPathExtension().lastPathComponent)?["state"] as? Int != 1 }) else { throw Failure.full }
        try FileManager.default.removeItem(at: unused)
      }
      var random = [UInt8](repeating: 0, count: 18)
      guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else { throw Failure.invalid }
      let token = Data(random).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      try write(token, ["token": token, "state": 0, "context": context, "tag": tag])
      content.userInfo["nonetToken"] = token
      let categories = try self.categories(labels, context["extensions"] as? [String: Int] ?? [:])
      added = categories.1
      content.categoryIdentifier = categories.0 + (scope == "journey" ? ".journey" : (context["sos"] as? Bool == true ? ".sos" : ".chat"))
    }
    let postEpoch = epoch
    center.getNotificationCategories { existing in
      self.io.async {
        guard postEpoch == self.epoch, args["owner"] as? String == self.owner,
              !Self.localResetPending() else { completion(.failure(Failure.invalid)); return }
        self.rememberCategories(existing, adding: added)
        let delay = (args["scheduleSeconds"] as? NSNumber)?.doubleValue ?? 0
        let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false) : nil
        self.addRequest(UNNotificationRequest(identifier: tag, content: content, trigger: trigger)) { error in
          if let error = error { completion(.failure(error)) } else { completion(.success(true)) }
        }
      }
    }
  }
  private enum Preview { case privateMessage, sos }

  private func preview(_ request: UNNotificationRequest, account: String,
                       publicSos: Set<String>) -> Preview? {
    let content = request.content, info = content.userInfo
    guard info["nonetGenericPreview"] as? Bool != true, request.trigger == nil else { return nil }
    let tag = content.threadIdentifier
    let action = (info["payload"] as? String).flatMap { payload -> [String: Any]? in
      guard payload.utf8.count <= 4096 else { return nil }
      return (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
    }
    if let nativeOwner = info["nonetOwner"] as? String {
      guard nativeOwner == account, let original = info["nonetGeneration"] as? String,
            request.identifier == tag + ":" + original else { return nil }
      if tag.hasPrefix("nonet:area:") {
        let post = String(tag.dropFirst("nonet:area:".count))
        let sos = info["nonetPreviewSos"] as? Bool ?? publicSos.contains(post)
        return sos ? .sos : nil
      }
      if tag.hasPrefix("nonet:chat:") || tag.hasPrefix("nonet:group:") ||
         tag.hasPrefix("nonet:sos:contact:") || tag.hasPrefix("nonet:sos:group:") {
        let sos = info["nonetPreviewSos"] as? Bool == true || tag.hasPrefix("nonet:sos:") ||
          content.categoryIdentifier.hasSuffix(".sos")
        return sos ? .sos : .privateMessage
      }
      return ["nonet:file", "nonet:nearby", "nonet:bitchat:private"].contains(tag) ? .privateMessage : nil
    }
    // Numeric requests come from the pinned Flutter notifications adapter.
    // ID 4 can also be an arrival reminder. Its purpose must come from its
    // original payload. File previews use the otherwise reserved ID 2.
    guard let id = Int(request.identifier), info["presentAlert"] is Bool,
          (info["NotificationId"] as? Int ?? info["id"] as? Int) == id,
          action?["nonetGenericPreview"] as? Bool != true else { return nil }
    if id == 2 && action == nil { return .privateMessage }
    guard action?["owner"] as? String == account else { return nil }
    switch action?["action"] as? String {
    case "OPEN_AREA_ACTIVITY":
      let sos = action?["nonetPreviewSos"] as? Bool ??
        (action?["postId"] as? String).map(publicSos.contains) == true
      return id == 3 && sos ? .sos : nil
    case "OPEN_CHAT_ACTIVITY" where id == 1,
         "OPEN_GROUP_ACTIVITY" where (1000...(1000 + 0x3fffffff)).contains(id):
      return action?["nonetPreviewSos"] as? Bool == true ? .sos : .privateMessage
    case "OPEN_DEVICE_ACTIVITY" where id == 0,
         "OPEN_BITCHAT_ACTIVITY" where id == 4: return .privateMessage
    default: return nil
    }
  }

  private func retireEnrichedPreviews(_ args: [String: Any],
                                      completion: @escaping (Bool) -> Void) throws {
    guard !cleaningPrivatePreviews, let account = args["owner"] as? String,
          !account.isEmpty, account == owner,
          let title = args["sosTitle"] as? String, (1...500).contains(title.count),
          let body = args["sosBody"] as? String, (1...500).contains(body.count),
          let ids = args["publicSos"] as? [String], ids.count <= 128,
          ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else { throw Failure.invalid }
    let publicSos = Set(ids), mutation = previewMutationEpoch, original = epoch
    previewFeedbackEpoch += 1
    cleaningPrivatePreviews = true
    let current = {
      self.owner == account && self.epoch == original &&
        self.previewMutationEpoch == mutation && !Self.localResetPending()
    }
    let finish = { (success: Bool) in
      self.cleaningPrivatePreviews = false
      completion(success)
    }
    pendingAdds.notify(queue: io) {
      guard current() else { finish(false); return }
      self.center.getDeliveredNotifications { delivered in
        self.io.async {
          guard current() else { finish(false); return }
          var remove: [String] = [], sosIds = Set<String>()
          for item in delivered {
            let request = item.request
            switch self.preview(request, account: account, publicSos: publicSos) {
            case .privateMessage: remove.append(request.identifier)
            case .sos:
              let replacement = UNMutableNotificationContent()
              replacement.title = title
              replacement.body = body
              replacement.threadIdentifier = request.content.threadIdentifier
              replacement.userInfo = [
                "nonetOwner": account,
                "nonetGeneration": request.content.userInfo["nonetGeneration"] as? String ?? self.generation,
                "nonetGenericPreview": true,
                "nonetPreviewSos": true,
                "payload": request.content.userInfo["payload"] as? String ?? ""
              ]
              for key in ["previewScope", "previewTarget", "previewReference", "previewAuthor"] {
                replacement.userInfo[key] = request.content.userInfo[key] as? String
              }
              sosIds.insert(request.identifier)
              self.addRequest(UNNotificationRequest(identifier: request.identifier,
                content: replacement, trigger: nil))
            case nil: break
            }
          }
          self.center.removeDeliveredNotifications(withIdentifiers: remove)
          let expected = sosIds
          self.pendingAdds.notify(queue: self.io) {
            guard current() else { finish(false); return }
            self.center.getDeliveredNotifications { remaining in
              self.io.async {
                let generic = Set(remaining.compactMap { item in
                  item.request.content.userInfo["nonetGenericPreview"] as? Bool == true
                    ? item.request.identifier : nil
                })
                finish(current() && expected.isSubset(of: generic) && remaining.allSatisfy {
                  self.preview($0.request, account: account, publicSos: publicSos) == nil
                })
              }
            }
          }
        }
      }
    }
  }

  private func pending(_ args: [String: Any]) throws -> [[String: Any]] {
    let now = (args["now"] as? NSNumber)?.doubleValue
    return try files().compactMap { file in
      guard var row = try read(file.deletingPathExtension().lastPathComponent),
        let context = row["context"] as? [String: Any], context["owner"] as? String == owner,
        let issued = (context["issuedAt"] as? NSNumber)?.doubleValue else { return nil }
      if let now = now, now - issued >= lifetime {
        try FileManager.default.removeItem(at: file); return nil
      }
      guard row["state"] as? Int == 1 else { return nil }
      if row["gestureAt"] == nil, let now = now {
        let elapsed = continuousMs() - ((row["acceptedContinuous"] as? NSNumber)?.doubleValue ?? -1)
        let sameBoot = !boot().isEmpty && row["acceptedBoot"] as? String == boot()
        row["gestureAt"] = sameBoot && elapsed >= 0 ? max(issued, now - elapsed) : issued
        try write(row["token"] as! String, row)
      }
      return row
    }
  }
  private func dismissReadPreviews(_ args: [String: Any], completion: @escaping () -> Void) throws {
    guard let account = args["owner"] as? String, !account.isEmpty, account == owner,
          let scope = args["scope"] as? String, ["contact", "group"].contains(scope),
          let target = args["target"] as? String, !target.isEmpty,
          let references = args["references"] as? [String], (1...256).contains(references.count)
    else { throw Failure.invalid }
    let read = Set(references)
    removePreviews(account: account, matching: { request in
      let info = request.content.userInfo
      guard request.identifier.hasPrefix("nonet:"),
            info["nonetOwner"] as? String == account,
            info["previewScope"] as? String == scope, info["previewTarget"] as? String == target,
            let reference = info["previewReference"] as? String else { return false }
      return read.contains(reference)
    }, completion: completion)
  }

  private func removePreviews(account: String, matching: @escaping (UNNotificationRequest) -> Bool,
                              completion: @escaping () -> Void) {
    let barrier = generation
    let current = { self.owner == account && self.generation == barrier }
    pendingAdds.notify(queue: io) {
      guard current() else { completion(); return }
      self.center.getPendingNotificationRequests { pending in
        self.io.async {
          guard current() else { completion(); return }
          self.center.removePendingNotificationRequests(
            withIdentifiers: pending.filter(matching).map { $0.identifier })
          self.center.getDeliveredNotifications { delivered in
            self.io.async {
              defer { completion() }
              guard current() else { return }
              self.center.removeDeliveredNotifications(
                withIdentifiers: delivered.map { $0.request }.filter(matching).map { $0.identifier })
            }
          }
        }
      }
    }
  }

  private func purge(_ args: [String: Any], completion: @escaping () -> Void) throws {
    previewMutationEpoch += 1
    if let scope = args["scope"] as? String, ["endedContact", "endedGroup"].contains(scope) {
      guard let target = args["target"] as? String, !target.isEmpty, target.utf8.count <= 256,
            let reference = args["reference"] as? String, !reference.isEmpty, reference.utf8.count <= 256 else { throw Failure.invalid }
      let kind = scope == "endedContact" ? "contact" : "group", account = owner
      var tokens = Set<String>()
      for file in try files() {
        let token = file.deletingPathExtension().lastPathComponent
        guard let row = try read(token), let ctx = row["context"] as? [String: Any],
              ctx["owner"] as? String == account, ctx["scope"] as? String == kind,
              ctx["target"] as? String == target, ctx["reference"] as? String == reference else { continue }
        tokens.insert(token)
        try FileManager.default.removeItem(at: file)
      }
      // A shared chat tag may now display a newer message. Match its opaque
      // token instead, without invalidating unrelated private replies' epoch.
      let retired = tokens
      let peer = SHA256.hash(data: Data(target.utf8)).map { String(format: "%02x", $0) }.joined()
      let sosThread = "nonet:sos:\(kind):\(peer):\(reference)"
      removePreviews(account: account, matching: { request in
        request.content.userInfo["nonetOwner"] as? String == account &&
          ((request.content.userInfo["nonetToken"] as? String).map(retired.contains) == true ||
           request.content.threadIdentifier == sosThread)
      }, completion: completion)
      return
    }
    if args["scope"] as? String == "public" {
      guard let reference = args["reference"] as? String,
            !reference.isEmpty, reference.utf8.count <= 128 else { throw Failure.invalid }
      // A public resolution never revokes a private reply's epoch/capability.
      // Remove both OS phases, including an add that has not been delivered yet.
      let tag = "nonet:area:\(reference):\(generation)", account = owner
      center.removeDeliveredNotifications(withIdentifiers: [tag])
      center.removePendingNotificationRequests(withIdentifiers: [tag])
      removePreviews(account: account, matching: { request in
        let info = request.content.userInfo
        guard info["nonetOwner"] as? String == account,
              let payload = info["payload"] as? String,
              let data = payload.data(using: .utf8),
              let decoded = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return false }
        return decoded["action"] as? String == "OPEN_AREA_ACTIVITY" &&
          decoded["postId"] as? String == reference
      }, completion: completion)
      return
    }
    let account = owner
    guard !account.isEmpty else { completion(); return }
    let scope = args["scope"] as? String, target = args["target"] as? String
    let reference = args["reference"] as? String
    let blocked = scope == "blockedContact"
    guard !blocked || (target?.isEmpty == false && reference == nil) else { throw Failure.invalid }
    let inboxScope = blocked ? "contact" : scope
    let all = scope == nil && target == nil && reference == nil
    epoch += 1
    if all {
      generation = UUID().uuidString
      preferences.set(generation, forKey: "nonet.notification.generation")
      try alarms.purge(owner: account)
      let open = try directory().appendingPathComponent("open.json")
      if FileManager.default.fileExists(atPath: open.path) { try FileManager.default.removeItem(at: open) }
    }
    let barrier = generation
    var tokens = Set<String>()
    for file in try files() {
      let token = file.deletingPathExtension().lastPathComponent
      guard let row = try read(token), let ctx = row["context"] as? [String: Any],
            ctx["owner"] as? String == account,
            inboxScope == nil || ctx["scope"] as? String == inboxScope,
            target == nil || ctx["target"] as? String == target,
            reference == nil || ctx["reference"] as? String == reference else { continue }
      tokens.insert(token)
      try FileManager.default.removeItem(at: file)
    }
    // A previous inbox row can share an identifier with a newer card in the
    // same chat. Match the displayed capability or its original message.
    let retired = tokens
    removePreviews(account: account, matching: { request in
      let info = request.content.userInfo
      guard info["nonetOwner"] as? String == account else { return false }
      if all && info["nonetGeneration"] as? String != barrier { return true }
      if (info["nonetToken"] as? String).map(retired.contains) == true { return true }
      guard !all, let previewScope = info["previewScope"] as? String else { return false }
      if blocked && info["previewAuthor"] as? String == target { return true }
      return (inboxScope == nil || previewScope == inboxScope) &&
        (target == nil || info["previewTarget"] as? String == target) &&
        (reference == nil || info["previewReference"] as? String == reference)
    }, completion: completion)
  }
  private func feedback(_ token: String, _ text: String, state: Int) {
    guard !text.isEmpty, text.count <= 500 else { return }
    let generation = epoch, previewEpoch = previewFeedbackEpoch
    center.getDeliveredNotifications { notifications in
      self.io.async {
        guard generation == self.epoch, let row = try? self.read(token), row["state"] as? Int == state,
          let ctx = row["context"] as? [String: Any], ctx["owner"] as? String == self.owner,
          ctx["scope"] as? String == "journey" ||
            (previewEpoch == self.previewFeedbackEpoch && !self.cleaningPrivatePreviews &&
             !self.preferences.bool(forKey: "flutter.application_lock_enabled")),
          let item = notifications.first(where: { $0.request.content.userInfo["nonetToken"] as? String == token }),
          let content = item.request.content.mutableCopy() as? UNMutableNotificationContent else { return }
        content.body = text; content.sound = nil; content.categoryIdentifier = ""
        guard !Self.localResetPending() else { return }
        self.addRequest(UNNotificationRequest(identifier: item.request.identifier, content: content, trigger: nil))
      }
    }
  }
  static func owns(_ response: UNNotificationResponse) -> Bool {
    response.notification.request.content.userInfo["nonetOwner"] is String
  }
  func receive(_ response: UNNotificationResponse, completion: @escaping () -> Void) {
    io.async {
      defer { DispatchQueue.main.async(execute: completion) }
      guard !Self.localResetPending() else { return }
      let info = response.notification.request.content.userInfo
      if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
        guard info["nonetOwner"] as? String == self.owner,
          let payload = info["payload"] as? String, !payload.isEmpty, payload.utf8.count <= 4096 else { return }
        do {
          let data = try JSONSerialization.data(withJSONObject: ["owner": self.owner, "payload": payload])
          let url = try self.directory().appendingPathComponent("open.json")
          #if os(iOS)
          try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
          #else
          try data.write(to: url, options: [.atomic])
          #endif
          try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { return }
        DispatchQueue.main.async { self.channel.invokeMethod("pending", arguments: nil) }
        return
      }
      guard let token = info["nonetToken"] as? String,
        var row = try? self.read(token), row["state"] as? Int == 0,
        let ctx = row["context"] as? [String: Any], ctx["owner"] as? String == self.owner else { return }
      guard ctx["scope"] as? String == "journey" ||
        (!self.cleaningPrivatePreviews &&
         !self.preferences.bool(forKey: "flutter.application_lock_enabled")) else { return }
      var kind = response.actionIdentifier
      var input = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if kind.hasPrefix("extend:"), let seconds = Int(kind.dropFirst(7)),
          let choices = ctx["extensions"] as? [String: Int], let label = choices.first(where: { $0.value == seconds })?.key {
        kind = "extend"; input = label
      }
      let permitted = ctx["scope"] as? String == "journey"
        ? ["confirm", "extend"] : (ctx["sos"] as? Bool == true ? ["reply", "read", "coming", "where"] : ["reply", "read"])
      guard permitted.contains(kind), input.utf8.count <= 12000, kind != "reply" || !input.isEmpty else { return }
      row["state"] = 1; row["kind"] = kind; row["input"] = input
      row["acceptedContinuous"] = self.continuousMs(); row["acceptedBoot"] = self.boot()
      do { try self.write(token, row) } catch { return }
      DispatchQueue.main.async { self.channel.invokeMethod("pending", arguments: nil) }
    }
  }
  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.notification.request.content.userInfo["nonetLocalMedia"] as? String == "v1" {
      DispatchQueue.main.async {
        self.localMediaResponse?(response)
        completionHandler()
      }
    } else if Self.owns(response) { receive(response, completion: completionHandler) }
    else if let upstream = upstream, upstream.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
      upstream.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
    } else { completionHandler() }
  }
  func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if notification.request.content.userInfo["nonetLocalMedia"] as? String == "v1" {
      // Presence in Notification Center is confirmed separately; no sound,
      // sensitive identity or ordinary chat reply capability is attached.
      completionHandler([.banner, .list])
    } else if notification.request.content.userInfo["nonetOwner"] is String {
      completionHandler([.banner, .list, .sound])
    } else if let upstream = upstream, upstream.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
      upstream.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
    } else { completionHandler([]) }
  }
}
