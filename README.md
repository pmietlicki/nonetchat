# NoNetChat Apple native compilation fixture

This source-only repository contains the allowlisted native components and a
disposable Xcode/Flutter compilation harness. It has independent Git history.
It contains no NoNetChat Dart code, user data, signing material or app assets.

CI executes the shared native ownership checks, then compiles the actual Swift
sources against iOS 26+ and macOS SDKs, including
the gated WiFiAware code. It generates a trivial Flutter demo, NOT NoNetChat.
There is no app publication and no Windows build. No secrets are required.
These builds do not validate radios, provisioning, the full NoNetChat app or UX.
The disposable demo resolves flutter_webrtc 1.6.2+hotfix.4 and
local_auth_darwin 2.0.5. It also builds desktop_drop 0.8.4 and app_links 7.2.2.
Native source-identity
checks also link the exact WebRTC 150.7871.01 macOS framework (archive and image
hashes pinned here) and check its runtime bundle. They use receive-only peers
without SDP, a microphone, a renderer, a file or network traffic; this does not
prove received audio or recording. No application pub cache is modified.
Separate synthetic PCM checks exercise the copy-only renderer, bounded queue,
AAC worker and owned temporary files, including 16/44.1/48 kHz conversion and
positive file closure. They do not receive RTP or use a microphone, a camera,
the full NoNetChat UI, or a physical Apple device.
The synthetic audiovisual fixture uses the same hardware-required Mac writer
and pinned reader as the app. Its positive case checks both tracks and their
timestamps. The input without video must never yield a playable recording.
Paired WiFiAware remains disabled pending device and provisioning validation.
The iOS demo embeds the real share extension and checks its entry point, bundle
identifier and versions without signing. App Group provisioning and the share
sheet on an iPhone need separate validation.

SOURCE.json records the source revision and each public file's SHA-256.
The included Apple sample notice applies to the adapted pairing UI.
Both Runner targets compile the original compact libsecp256k1 source under MIT.
The fixture checks its six app entry points in the finished binaries.
