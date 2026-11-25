# DualDesk (macOS)

Requires Xcode and XcodeGen (`brew install xcodegen`). macOS 14+, Apple silicon.

```sh
cd mac && xcodegen generate
xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' build
xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' test
```

`DualDesk.xcodeproj` is generated from `project.yml` and is gitignored.

## Signing

The app is currently ad-hoc signed (`CODE_SIGN_IDENTITY "-"`), App Sandbox off, hardened runtime off.
Ad-hoc signatures change on every rebuild, so macOS will forget the Screen Recording permission.
Before working on capture, switch to a stable Apple Development certificate (set `DEVELOPMENT_TEAM`,
`CODE_SIGN_STYLE: Automatic`) so the permission survives rebuilds.

As of Nov 26 this Mac has **no** code-signing identity (`security find-identity -v -p codesigning`
prints `0 valid identities found`). To get one (free Apple ID is enough):

1. Xcode > Settings > Accounts > `+` > Apple ID, sign in. A "Personal Team" appears.
2. Select the team > Manage Certificates... > `+` > Apple Development.
3. `security find-identity -v -p codesigning` now lists `Apple Development: <name> (<ID>)`. The team
   ID is shown in Xcode's Accounts pane (10 characters).
4. `project.yml` must then change (base settings): `CODE_SIGN_IDENTITY: "Apple Development"`,
   `CODE_SIGN_STYLE: Automatic`, `DEVELOPMENT_TEAM: <team ID>`; run `xcodegen generate`.
   Screen Recording grants then survive rebuilds (TCC keys them to the bundle ID + certificate
   instead of the per-build hash).

WebRTC: stasel/WebRTC pinned to 158.0.0.

## Capture and streaming engine (`DualDesk/Streaming/`)

| File | What |
| --- | --- |
| `StreamEngine.swift` | `@MainActor ObservableObject`. Consumes `PairingClient.events`, owns one viewer session at a time, wires capture into WebRTC. |
| `WebRTCStreamSession.swift` | One `RTCPeerConnection`: host offers one sendonly video track, no audio, no data channel. Shared `RTCPeerConnectionFactory`, H.264 encoder factory, VideoToolbox diagnostics. |
| `ScreenCapturer.swift` | ScreenCaptureKit `SCStream` of one `CGDirectDisplayID` into an `RTCVideoCapturer`. |
| `SyntheticCapturer.swift` | Same interface: moving colour bars, a frame counter and a noise strip, no permission needed. |
| `VideoCapturing.swift` | Capturer protocol, `ScreenRecordingPermission`, frame hand-off. |
| `StreamModels.swift`, `CodecPolicy.swift`, `StreamStats.swift` | Pure, unit-tested policy: settings, capture geometry, codec order, H.264 level, SDP and stats parsing. |
| `StreamTestHarness.swift` | Headless `--stream-test` mode for end-to-end tests. |

```swift
let engine = StreamEngine(pairing: pairingClient)        // the engine is PairingClient.events' only consumer
engine.start(source: .display(DisplayManager.shared.mirrorSource()))   // or .synthetic(width:height:)
engine.retarget(newDisplayID)      // live: restarts only the SCStream, the viewer stays connected
engine.setBitrate(mbps: 18)        // 4...25, clamped, applied live
engine.setFrameRate(30)            // 30 or 60, applied live to SCK and the encoder
engine.stop()                      // closes the session, capture and every pairing socket
engine.state   // idle | waitingForViewer | connecting | streaming(codec:fps:bitrateMbps:) |
               // needsScreenRecordingPermission | failed(String)
engine.stats   // StreamStats: codec, encoderImplementation, hardwareAccelerated, frame size, fps, bitrate, rtt...
engine.requestPermission()         // the ONLY call that can show the Screen Recording prompt
```

For Extend, call `engine.retarget(info.displayID)` from `DisplayManager.resolutionChanged` (the
display ID changes when the virtual display is re-created).

Decisions the code follows:

- **Sizes are points; capture is 1x.** The stream is configured with the display's point size, so on
  a HiDPI display ScreenCaptureKit downscales the 2x framebuffer on the GPU. Nothing larger than
  2560x1440 pixels is ever encoded (larger desktops are scaled to fit, aspect kept, even sizes).
- **Frames:** NV12 `420v` IOSurface buffers, `queueDepth` 4, cursor shown, BT.709. They reach the
  VideoToolbox encoder without a copy. SCK only sends frames when the screen changes; the last frame
  is re-sent every 0.5 s while idle so a viewer that lost a packet is never stuck.
- **Codec:** `setCodecPreferences` orders H.264 (Constrained High, then Constrained Baseline;
  packetization-mode 1 first), then VP8 as the fallback, then rtx/red/ulpfec. VP9/AV1/H265 are not
  offered. Chrome answers with H.264 Constrained Baseline `42e01f` (it does not list Constrained High).
  The encoder is VideoToolbox, hardware (`AllowFrameReordering` off in WebRTC's encoder: no B-frames).
- **H.264 level:** browsers answer level 3.1, and WebRTC's VideoToolbox encoder derives a frame-rate
  cap from the level: 13 fps at 1080p (measured: about 6 fps on the viewer). DualDesk's encoder factory
  builds the H.264 encoder for level 5.1 (covers 2560x1440@60); the SDP stays as negotiated
  (`level-asymmetry-allowed=1`). Chrome decodes it.
- **Sender:** `maxBitrateBps` = quality (default 12 Mbps), `maxFramerate` = 30/60, degradation
  preference maintain-resolution, no downscaling, bandwidth estimate starts at 4 Mbps.
  ICE: `stun:stun.cloudflare.com:3478`.
- **Permission:** `CGPreflightScreenCaptureAccess()` is checked before anything touches
  ScreenCaptureKit (which would prompt). Without it a display source gives
  `.needsScreenRecordingPermission`; the engine never calls `CGRequestScreenCaptureAccess()` itself.

## Headless test mode

```sh
DualDesk.app/Contents/MacOS/DualDesk --stream-test --service <baseURL> [--synthetic WxH] [--fps 30|60] [--bitrate Mbps] [--display ID]
```

It prints `CODE=`, `STATE=`, `PAIRING=`, `SOURCE=` lines, `STATS=<json>` every second while
streaming, and exits 0 on SIGTERM/SIGINT after stopping the engine. No window, no Dock icon, no
virtual display, no permission request. Without `--synthetic` it captures the main display (or
`--display ID`).

End-to-end test against the real viewer (`viewer-test/tests/native-host.spec.ts`, skipped without
the variable):

```sh
cd mac && xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -configuration Release \
  -destination 'platform=macOS' -derivedDataPath /tmp/dd-stream build
cd ../viewer-test && DUALDESK_NATIVE_APP=/tmp/dd-stream/Build/Products/Release/DualDesk.app/Contents/MacOS/DualDesk npx playwright test
```

## Manual test: real capture of the main display (Mirror) on the Windows laptop

Automated tests use the synthetic source because Screen Recording cannot be granted without you.
TCC grants the permission to the *responsible* app: run the executable from a terminal and macOS
checks the terminal app; launch it with `open` and macOS checks DualDesk. These steps use `open`.

1. Build once and copy it somewhere stable (an ad-hoc signed app loses the grant on every rebuild
   until a stable certificate is set up, see Signing):
   ```sh
   cd mac && xcodegen generate
   xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -configuration Release -destination 'platform=macOS' -derivedDataPath /tmp/dd-stream build
   mkdir -p ~/Applications && ditto /tmp/dd-stream/Build/Products/Release/DualDesk.app ~/Applications/DualDesk.app
   ```
2. Grant Screen Recording to that copy, either way:
   - `open -n ~/Applications/DualDesk.app --args --stream-test --request-screen-recording`, then answer
     the macOS prompt (Open System Settings, switch DualDesk on); or
   - System Settings > Privacy & Security > Screen & System Audio Recording > `+` > choose
     `~/Applications/DualDesk.app`, switch it on.
3. Start the stream against the deployed service, with stdout in a file:
   ```sh
   open -n ~/Applications/DualDesk.app --stdout /tmp/dualdesk.out --stderr /tmp/dualdesk.err \
     --args --stream-test --service https://dualdesk.sxm-labs.workers.dev
   tail -f /tmp/dualdesk.out
   ```
   Expect `STATE=waitingForViewer` and `CODE=123456`. `STATE=needsScreenRecordingPermission` means
   the grant did not apply: check step 2 and launch again. Allow the Local Network prompt (and the
   firewall's incoming-connections prompt, if the firewall is on) if macOS asks.
4. On the Windows laptop, on the same Wi-Fi or Ethernet, open https://dualdesk.sxm-labs.workers.dev
   in Chrome, type the code, press Connect. Expected: the Mac's main display, live, with the mouse
   pointer, at its point size (for example 1512x982 for a 14" MacBook Pro at the default scaling),
   up to 60 fps. The Stats button shows fps, kbps and buffer delay; `/tmp/dualdesk.out` shows
   `STATE=streaming(codec=H264,...)` and `STATS={"codec":"H264","encoderImplementation":"VideoToolbox","hardwareAccelerated":true,...}`.
   Closing the tab prints `STATE=waitingForViewer`; the newest `CODE=` line is the next code.
5. Stop: `pkill -TERM -f 'MacOS/DualDesk --stream-test'` (prints `STATE=idle` and `EXIT=0`; the
   viewer shows "The Mac stopped sharing.").
