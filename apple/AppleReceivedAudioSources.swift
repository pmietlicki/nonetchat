import Foundation
import WebRTC

/// The caller supplies the peer map belonging to its actual Flutter plugin.
/// In particular, never obtain it from FlutterWebRTCPlugin.sharedSingleton.
@MainActor enum AppleReceivedRecordingSources {
  static func directory(current: @escaping () -> Bool,
                        includeVideo: Bool = false,
                        peer: @escaping (String) -> RTCPeerConnection?) -> ReceivedRecordingSources {
    ReceivedRecordingSources(current: current, peer: { id in
      peer(id).map { AppleReceivedRecordingPeer($0, includeVideo: includeVideo) }
    })
  }
}

@MainActor private final class AppleReceivedRecordingPeer: ReceivedRecordingPeer {
  let peer: RTCPeerConnection
  let includeVideo: Bool
  init(_ peer: RTCPeerConnection, includeVideo: Bool) {
    self.peer = peer; self.includeVideo = includeVideo
  }
  var live: Bool {
    peer.signalingState != .closed && peer.connectionState != .closed && peer.connectionState != .failed
  }
  var receivers: [any ReceivedRecordingReceiver] {
    peer.receivers.map { AppleReceivedRecordingReceiver($0, includeVideo: includeVideo) }
  }
  func samePeer(as other: any ReceivedRecordingPeer) -> Bool {
    (other as? AppleReceivedRecordingPeer)?.peer === peer
  }
}

@MainActor private final class AppleReceivedRecordingReceiver: ReceivedRecordingReceiver {
  let receiver: RTCRtpReceiver
  let includeVideo: Bool
  init(_ receiver: RTCRtpReceiver, includeVideo: Bool) {
    self.receiver = receiver; self.includeVideo = includeVideo
  }
  var id: String { receiver.receiverId }
  var track: (any ReceivedRecordingTrack)? {
    let track = receiver.track
    if let audio = track as? RTCAudioTrack { return AppleReceivedAudioTrack(audio) }
    if includeVideo, let video = track as? RTCVideoTrack { return AppleReceivedVideoTrack(video) }
    return nil
  }
  func sameReceiver(as other: any ReceivedRecordingReceiver) -> Bool {
    guard let other = other as? AppleReceivedRecordingReceiver else { return false }
    // RTCRtpReceiver::isEqual compares nativeRtpReceiver, including when the
    // public getter created a fresh Objective-C wrapper.
    return receiver.isEqual(other.receiver)
  }
}

@MainActor final class AppleReceivedAudioTrack: ReceivedRecordingTrack {
  /// Keep this exact wrapper for addRenderer/removeRenderer. Its _adapters
  /// collection is wrapper-local in the pinned SDK, not process-global.
  let audio: RTCAudioTrack
  init(_ audio: RTCAudioTrack) { self.audio = audio }
  var id: String { audio.trackId }
  var live: Bool { audio.readyState == .live }
  var enabled: Bool { audio.isEnabled }
  func sameSource(as other: any ReceivedRecordingTrack) -> Bool {
    guard let other = other as? AppleReceivedAudioTrack else { return false }
    return audio.isEqual(other.audio) // Native track equality, not wrapper ===.
  }
}

@MainActor final class AppleReceivedVideoTrack: ReceivedRecordingTrack {
  /// The SDK's video renderer adapters also belong to the retained wrapper.
  let video: RTCVideoTrack
  init(_ video: RTCVideoTrack) { self.video = video }
  var id: String { video.trackId }
  var live: Bool { video.readyState == .live }
  var enabled: Bool { video.isEnabled }
  func sameSource(as other: any ReceivedRecordingTrack) -> Bool {
    guard let other = other as? AppleReceivedVideoTrack else { return false }
    return video.isEqual(other.video)
  }
}
