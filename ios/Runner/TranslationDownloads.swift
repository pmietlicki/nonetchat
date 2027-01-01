import Flutter
import Foundation
import UIKit

final class TranslationDownloads {
  private let channel: FlutterMethodChannel
  private var active: TranslationDownloadOwner?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "com.nonetchat/translation_download", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterError(code: "CLOSED", message: nil, details: nil))
        return
      }
      let arguments = call.arguments as? [String: Any]
      let ticket = arguments?["ticket"] as? Int
      switch call.method {
      case "start":
        guard self.active == nil, UIApplication.shared.applicationState == .active,
              let ticket, ticket > 0,
              let name = arguments?["name"] as? String,
              let count = arguments?["bytes"] as? Int, (1...64 * 1024 * 1024).contains(count),
              Self.isPackName(name),
              let url = URL(string: "https://nonetchat.com/languages/\(name)") else {
          result(FlutterError(code: "UNAVAILABLE", message: nil, details: nil))
          return
        }
        do {
          let owner = try TranslationDownloadOwner(
            ticket: ticket, size: count,
            allowMetered: arguments?["allowMetered"] as? Bool == true, result: result)
          self.active = owner
          owner.released = { [weak self, weak owner] in
            if self?.active === owner { self?.active = nil }
          }
          owner.open(url)
        } catch {
          result(FlutterError(code: "UNAVAILABLE", message: nil, details: nil))
        }
      case "close":
        if let owner = self.active, owner.ticket == ticket {
          owner.close(result)
        } else {
          result(nil)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func isPackName(_ name: String) -> Bool {
    return name.range(of: #"^[0-9a-f]{64}\.nctlang$"#,
                      options: .regularExpression) == (name.startIndex..<name.endIndex)
  }
}

private final class TranslationDownloadOwner: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  let ticket: Int
  private let file: URL
  private let size: Int
  private let allowMetered: Bool
  private let result: FlutterResult
  var released: (() -> Void)?

  // Main queue owns the task and published file loan. Delegate callbacks use
  // one serial queue to own the writer, byte counts and response validation.
  private var task: URLSessionDataTask?
  private var closing: [FlutterResult] = []
  private var finished = false
  private var writer: FileHandle?
  private var received = 0
  private var responseAllowed = false
  private var failure: String?

  init(ticket: Int, size: Int, allowMetered: Bool, result: @escaping FlutterResult) throws {
    self.ticket = ticket
    self.size = size
    self.allowMetered = allowMetered
    self.result = result
    let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                            appropriateFor: nil, create: true)
    let directory = cache.appendingPathComponent("translation-models", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let staged = directory.appendingPathComponent(".download-\(UUID().uuidString).part")
    file = staged
    super.init()
    guard FileManager.default.createFile(atPath: staged.path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown)
    }
    do {
      writer = try FileHandle(forWritingTo: staged)
    } catch {
      try? FileManager.default.removeItem(at: staged)
      throw error
    }
  }

  func open(_ url: URL) {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.allowsCellularAccess = allowMetered
    configuration.allowsExpensiveNetworkAccess = allowMetered
    configuration.allowsConstrainedNetworkAccess = allowMetered
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.urlCache = nil
    configuration.timeoutIntervalForRequest = 30
    configuration.httpAdditionalHeaders = [
      "User-Agent": "NoNetChat", "Accept-Language": "*", "Accept-Encoding": "identity",
    ]
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    let original = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    let download = original.dataTask(with: url)
    task = download
    download.resume()
  }

  func close(_ completion: @escaping FlutterResult) {
    closing.append(completion)
    if finished {
      releaseFile()
    } else {
      task?.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
                  willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(nil)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                  didReceive response: URLResponse,
                  completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
    let length = response.expectedContentLength
    if let http = response as? HTTPURLResponse {
      let encoding = http.value(forHTTPHeaderField: "Content-Encoding")
      responseAllowed = http.statusCode == 200 && (length < 0 || length == Int64(size)) &&
          (encoding == nil || encoding?.lowercased() == "identity")
    }
    completionHandler(responseAllowed ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard responseAllowed, let writer, data.count <= size - received else {
      responseAllowed = false
      dataTask.cancel()
      return
    }
    do {
      try writer.write(contentsOf: data)
      received += data.count
    } catch {
      responseAllowed = false
      dataTask.cancel()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if !allowMetered, let urlError = error as? URLError,
        urlError.networkUnavailableReason != nil {
      failure = "WIFI"
    } else if error != nil || !responseAllowed || received != size {
      failure = "UNAVAILABLE"
    }
    do {
      try writer?.close()
      writer = nil
    } catch {
      failure = "UNAVAILABLE"
    }
    session.finishTasksAndInvalidate()
  }

  func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
    let outcome = error == nil ? failure : "UNAVAILABLE"
    DispatchQueue.main.async {
      self.task = nil
      self.finished = true
      if !self.closing.isEmpty {
        self.result(FlutterError(code: "CLOSED", message: nil, details: nil))
        self.releaseFile()
      } else if let outcome {
        self.result(FlutterError(code: outcome, message: nil, details: nil))
        self.releaseFile()
      } else {
        self.result(self.file.path)
      }
    }
  }

  private func releaseFile() {
    let code: String?
    do {
      try writer?.close()
      writer = nil
      if FileManager.default.fileExists(atPath: file.path) {
        try FileManager.default.removeItem(at: file)
      }
      code = nil
      released?()
    } catch {
      code = "CLEANUP"
    }
    let waiters = closing
    closing.removeAll()
    for waiter in waiters {
      waiter(code.map { FlutterError(code: $0, message: nil, details: nil) })
    }
  }
}
