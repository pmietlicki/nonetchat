import AVFoundation
#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif

/// One native renderer for the explicit foreground talkie or archive reader.
final class AppleTalkiePcmOutput {
  private final class Output {
    let token: String
    let window: AnyObject
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let format: AVAudioFormat
    var observer: NSObjectProtocol?
    var queued = 0
    var finishing = false
    var finish: FlutterResult?

    init(token: String, window: AnyObject, format: AVAudioFormat) {
      self.token = token
      self.window = window
      self.format = format
    }
  }

  private static let rate = 16_000
  private static let blockSamples = rate / 50
  // The playing frame and one ready frame keep the render callback supplied.
  private static let maximumQueued = 2 * blockSamples
  private static var platformOwner: AppleTalkiePcmOutput?

  private let channel: FlutterMethodChannel
  private let window: () -> AnyObject?
  private var output: Output?

  init(messenger: FlutterBinaryMessenger, window: @escaping () -> AnyObject?) {
    self.window = window
    channel = FlutterMethodChannel(name: "com.nonetchat/talkie_pcm", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else { reply(false); return }
      self.receive(call, reply)
    }
  }

  private func current(_ owner: Output) -> Bool {
    output === owner && window() === owner.window
  }

  private func receive(_ call: FlutterMethodCall, _ reply: @escaping FlutterResult) {
    guard let arguments = call.arguments as? [String: Any],
          let token = arguments["owner"] as? String,
          token.utf8.count == 24,
          token.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
              (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
      reply(FlutterError(code: "BAD_OWNER", message: nil, details: nil))
      return
    }
    let owner = output.flatMap { $0.token == token ? $0 : nil }
    switch call.method {
    case "open":
      reply(open(token))
    case "write":
      guard let owner, current(owner), !owner.finishing,
            let pcm = arguments["pcm"] as? FlutterStandardTypedData else {
        reply(0)
        return
      }
      reply(write(pcm.data, owner))
    case "finish":
      guard let owner, current(owner), !owner.finishing else {
        reply(false)
        return
      }
      owner.finishing = true
      if owner.queued == 0 { reply(true) }
      else { owner.finish = reply }
    case "close":
      if let owner { close(owner) }
      reply(true)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  private func open(_ token: String) -> Bool {
    guard Self.platformOwner == nil, let original = window(),
          let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.rate), channels: 1, interleaved: false) else {
      return false
    }
    let owner = Output(token: token, window: original, format: format)
    Self.platformOwner = self
    output = owner
    let engine = owner.engine
    engine.attach(owner.player)
    engine.connect(owner.player, to: engine.mainMixerNode, format: format)
    do {
      engine.prepare()
      try engine.start()
      guard current(owner), engine.isRunning else {
        close(owner)
        return false
      }
      owner.observer = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
      ) { [weak self, weak owner] _ in
        if let owner { self?.close(owner) }
      }
      owner.player.play()
      return true
    } catch {
      close(owner)
      return false
    }
  }

  private func write(_ pcm: Data, _ owner: Output) -> Int {
    let count = pcm.count / 2
    guard count > 0, pcm.count % 2 == 0, count <= Self.blockSamples,
          count <= Self.maximumQueued - owner.queued, owner.engine.isRunning,
          let buffer = AVAudioPCMBuffer(pcmFormat: owner.format, frameCapacity: UInt32(count)),
          let channel = buffer.floatChannelData?[0] else { return 0 }
    buffer.frameLength = UInt32(count)
    pcm.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
      for i in 0..<count {
        let bytes = UInt16(raw[i * 2]) | UInt16(raw[i * 2 + 1]) << 8
        channel[i] = Float(Int16(bitPattern: bytes)) / 32_768
      }
    }
    guard current(owner) else { close(owner); return 0 }
    owner.queued += count
    owner.player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) {
      [weak self, weak owner] _ in
      DispatchQueue.main.async {
        guard let self, let owner, self.output === owner else { return }
        guard self.current(owner) else { self.close(owner); return }
        owner.queued -= count
        if owner.queued == 0, let reply = owner.finish {
          owner.finish = nil
          reply(true)
        }
      }
    }
    return count
  }

  func stop() {
    if let owner = output { close(owner) }
  }

  private func close(_ owner: Output) {
    guard output === owner else { return }
    if let observer = owner.observer { NotificationCenter.default.removeObserver(observer) }
    owner.observer = nil
    owner.player.stop()
    owner.engine.stop()
    owner.engine.detach(owner.player)
    output = nil
    if Self.platformOwner === self { Self.platformOwner = nil }
    let finish = owner.finish
    owner.finish = nil
    finish?(false)
  }
}
