# DualDesk (macOS)

Requires Xcode and XcodeGen (`brew install xcodegen`). macOS 14+, Apple silicon.

```sh
cd mac && xcodegen generate
xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' build
xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' test
```

`DualDesk.xcodeproj` is generated from `project.yml` and is gitignored.

## Signing

Set up: `project.yml` signs with `CODE_SIGN_IDENTITY: "Apple Development"`, `CODE_SIGN_STYLE: Automatic`,
`DEVELOPMENT_TEAM: LFFCQHYW9K` (App Sandbox off, hardened runtime off). Build with
`-allowProvisioningUpdates` so Xcode can fetch or renew the development profile. TCC now keys the Screen
Recording grant to the bundle ID and the certificate, so it survives rebuilds.

- The first signed build needs **one** Screen Recording re-grant (the earlier ad-hoc builds were a
  different identity to macOS): System Settings > Privacy & Security > Screen & System Audio Recording,
  remove the old DualDesk entry if it is there, add the new build and switch it on, relaunch.
- If `security find-identity -v -p codesigning` lists the certificate as not valid ("unable to build
  chain"), install Apple's **WWDR G3** intermediate (Apple Worldwide Developer Relations Certification
  Authority, G3, from https://www.apple.com/certificateauthority/) into the login keychain.

WebRTC: stasel/WebRTC pinned to 158.0.0.

## Release (DMG)

```sh
scripts/build-release.sh          # from the repo root; needs xcodegen and create-dmg (Homebrew)
```

It runs `xcodegen generate`, a clean Release build with `-allowProvisioningUpdates` into
`/tmp/dd-release` (`DERIVED_DATA=` to change), checks the version and icon in the built Info.plist,
runs `codesign --verify --deep --strict` and prints Authority/TeamIdentifier, copies the app to
`dist/DualDesk.app`, builds `dist/DualDesk-<version>.dmg` (volume "DualDesk", the app plus an
Applications link to drag it onto), mounts the DMG read-only to check the app inside (signature,
version), and prints the DMG's SHA-256 (also written to `dist/DualDesk-<version>.dmg.sha256`).
Re-running replaces `dist/` output; `dist/` is gitignored. It stops at the first error.

By default the DMG window is not arranged (create-dmg's `--skip-jenkins`), because arranging it
drives Finder by AppleScript and macOS asks once to let the terminal control Finder. With
`DMG_FINDER_LAYOUT=1 scripts/build-release.sh` the window opens with the app on the left and
Applications on the right.

- **Version:** `MARKETING_VERSION` (0.1.0) and `CURRENT_PROJECT_VERSION` (build number) in
  `project.yml` `settings.base` are the single source; Info.plist uses `$(MARKETING_VERSION)` and
  `$(CURRENT_PROJECT_VERSION)`, the script reads the same two lines. Bump them there.
- **Icon:** `DualDesk/Assets.xcassets/AppIcon.appiconset`, supplied artwork (1024 px master, cut out of its black background and scaled to the ten macOS sizes)
  (CoreGraphics, no external assets; re-run after changing the drawing and commit the PNGs).

**Installing the DMG** (on this Mac or a friend's): open the DMG, drag DualDesk onto Applications,
eject. The build is signed with an Apple Development certificate and is **not notarized**, so on
first open macOS blocks it ("Apple could not verify..."): right-click DualDesk in Applications >
Open > Open, or try to open it once and then System Settings > Privacy & Security > "DualDesk was
blocked" > Open Anyway. Only needed once. Then grant Screen Recording once (System Settings > Privacy &
Security > Screen & System Audio Recording, switch DualDesk on, relaunch). Gatekeeper behaviour on
another Mac has not been tested from here; an Apple Development build may also be refused outright
on Macs whose security settings only allow App Store apps.

### Inactive stage: Developer ID signing and notarization (needs the paid membership)

Not run by the script: it needs a "Developer ID Application" certificate ($99/year Apple Developer
Program). With it, friends can open the app with a plain double-click (F16). Steps, after
`scripts/build-release.sh` (replace `NAME`, `TEAMID`, the Apple ID and the app-specific password):

```sh
ID="Developer ID Application: NAME (TEAMID)"
APP=dist/DualDesk.app; DMG=dist/DualDesk-0.1.0.dmg

# 1. Re-sign inside-out with the hardened runtime and a secure timestamp (required for notarization).
codesign --force --options runtime --timestamp --sign "$ID" "$APP/Contents/Frameworks/WebRTC.framework"
codesign --force --options runtime --timestamp --sign "$ID" \
  --entitlements mac/DualDesk/DualDesk.entitlements "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# 2. Rebuild the DMG from the re-signed app (same create-dmg call as the script), then sign the DMG.
codesign --force --timestamp --sign "$ID" "$DMG"

# 3. Notarize (one-time: store the credentials in the keychain), then staple the ticket.
xcrun notarytool store-credentials dualdesk-notary --apple-id you@example.com --team-id TEAMID \
  --password <app-specific-password>
xcrun notarytool submit "$DMG" --keychain-profile dualdesk-notary --wait
xcrun notarytool log <submission-id> --keychain-profile dualdesk-notary   # if it was rejected
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

# 4. Check what Gatekeeper will say.
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"   # accepted, Notarized Developer ID
spctl --assess --type execute --verbose=2 "$APP"
```

Alternatively build it signed that way directly: in `project.yml` set `CODE_SIGN_IDENTITY:
"Developer ID Application"`, `ENABLE_HARDENED_RUNTIME: YES` and `OTHER_CODE_SIGN_FLAGS: --timestamp`.
Run the app with the hardened runtime once before shipping (Mirror, Extend, the WebRTC stream). A
Developer ID build is a new signing identity to TCC, so Screen Recording must be granted once again.

## App shell (`DualDesk/App/`, `DualDesk/UI/`)

- Main window: status, viewer address, code, QR, Start/Stop, permission help, Mirror/Extend and the live
  controls (Extend position/alignment/size/HiDPI, quality preset, frame rate, quality, stats). Resizable (min 420x360,
  opens at 480x640, never taller than the screen); the form scrolls.
- Quality preset (main window and Settings): Sharp (30 fps, 25 Mbps), Balanced (default, 60 fps,
  20 Mbps), Smooth (60 fps, 20 Mbps, keeps the frame rate under congestion), each with a one-line hint.
  A preset sets the frame rate and bitrate (`AppModel.setQuality`, live via `engine.setPreset`); moving
  either control by hand switches the picker to Custom (`AppSettings.quality`, remembered; a store
  from before the picker gets the preset its values match, else Custom).
- Settings (Cmd-, or DualDesk > Settings...): Start at login, Show menu bar icon, viewer address (Copy), and the remembered
  sharing settings (mode, quality preset, frame rate, quality, arrangement, size, HiDPI). They are the same values as
  the main window's and apply live.
- Menu bar item: icon only while stopped; the code while waiting, "Connecting", "Live" while streaming,
  "Permission" when Screen Recording is missing. Menu: Start/Stop, Disconnect viewer, Mode, Show window,
  Settings..., Quit. Optional: Settings > Show menu bar icon (on by default, applies live, remembered).
- DualDesk is a regular Dock app (decided; no accessory / menu-bar-only mode). The main window opens on
  launch, Dock click and `open` with or without the menu bar icon: closing it only orders it out, and the
  SwiftUI opener is registered by the main window and Settings too, not only by the menu bar item.
- Debug builds only: `--settings-suite <name>` keeps the settings in that UserDefaults suite instead of
  `com.sxm.dualdesk` (shared with the installed app), e.g. to launch with the icon hidden for a check.
- Known limit (accepted): "Show DualDesk window" from another app's full-screen Space switches to the desktop Space
  (macOS does this for every regular, Dock-icon app; only an accessory app without a Dock icon can show
  a window over a full-screen app).

## Capture and streaming engine (`DualDesk/Streaming/`)

| File | What |
| --- | --- |
| `StreamEngine.swift` | `@MainActor ObservableObject`. Consumes `PairingClient.events`, owns one viewer session at a time, wires capture into WebRTC. |
| `WebRTCStreamSession.swift` | One `RTCPeerConnection`: host offers one sendonly video track, no audio, no data channel. Shared `RTCPeerConnectionFactory`, H.264 encoder factory, VideoToolbox diagnostics. |
| `ScreenCapturer.swift` | ScreenCaptureKit `SCStream` of one `CGDirectDisplayID` into an `RTCVideoCapturer`. |
| `SyntheticCapturer.swift` | Same interface: moving colour bars, a frame counter and a noise strip (or the text pattern), no permission needed. |
| `TextTestPattern.swift` | Deterministic text-heavy grayscale screen with a frame-index barcode, for measuring quality (`viewer-test/tests/quality.spec.ts`). |
| `VideoCapturing.swift` | Capturer protocol, `ScreenRecordingPermission`, frame hand-off. |
| `StreamModels.swift`, `CodecPolicy.swift`, `StreamStats.swift` | Pure, unit-tested policy: settings and presets, capture geometry, codec order, H.264 level, SDP, SPS and stats parsing. |
| `StreamTestHarness.swift` | Headless `--stream-test` mode for end-to-end tests. |

```swift
let engine = StreamEngine(pairing: pairingClient)        // the engine is PairingClient.events' only consumer
engine.start(source: .display(DisplayManager.shared.mirrorSource()))   // or .synthetic(width:height:)
engine.retarget(newDisplayID)      // live: restarts only the SCStream, the viewer stays connected
engine.setBitrate(mbps: 18)        // 4...25, clamped, applied live (default 20)
engine.setFrameRate(30)            // 30 or 60, applied live to SCK and the encoder
engine.setPreset(.sharp)           // .sharp 30 fps 25 Mbps | .balanced (default) 60 fps 20 Mbps |
                                   // .smooth 60 fps 20 Mbps, keeps fps under congestion; engine.preset
engine.stop()                      // closes the session, capture and every pairing socket
engine.state   // idle | waitingForViewer | connecting | streaming(codec:fps:bitrateMbps:) |
               // needsScreenRecordingPermission | failed(String)
engine.stats   // StreamStats: codec, encoderImplementation, hardwareAccelerated, frame size, fps, bitrate, rtt...
engine.requestPermission()         // the ONLY call that can show the Screen Recording prompt
```

For Extend, call `engine.retarget(info.displayID)` from `DisplayManager.resolutionChanged` (the
display ID changes when the virtual display is re-created).

Decisions the code follows:

- **Capture size = native pixels fitted to the viewer** (`CaptureGeometry.captureSize`): the
  display's backing pixels (`captureResolution = .best`, 3024x1964 on a 14" MacBook Pro) fitted
  into the viewer's pixel box (hello `width`/`height` x `dpr`), never upscaled, aspect kept, even
  sizes, at most 2560x1440. A 14" MacBook Pro mirrored to a 1920x1080 screen is captured at
  1662x1080 and shown 1:1 (before: 1512x982 points, upscaled 1.1x by the browser). Extend with
  "Match viewer screen" is 1:1.
- **Frames:** NV12 `420v` IOSurface buffers, `queueDepth` 4, cursor shown, BT.709. They reach the
  VideoToolbox encoder without a copy. SCK only sends frames when the screen changes; the last frame
  is re-sent every 0.5 s while idle so a viewer that lost a packet is never stuck.
- **Codec:** `setCodecPreferences` (sender capabilities) orders H.264 Constrained High `640c1f`,
  High `64001f`, Main `4d001f`, Constrained Baseline `42e01f` (packetization-mode 1 first), then VP8
  as the fallback, then rtx/red/ulpfec. VP9/AV1/H265 are not offered. DualDesk's encoder factory adds
  High and Main to WebRTC's list. Chrome lists Main but neither High flavour, so Chrome negotiates
  Main (CABAC); Safari can take Constrained High, Firefox falls back to Constrained Baseline. The
  encoder is VideoToolbox, hardware (`AllowFrameReordering` off in WebRTC's encoder: no B-frames in
  any profile). `STATS` reports `bitstreamProfileLevelId`, read from the SPS (`4d0033` with Chrome).
- **H.264 level:** browsers answer level 3.1, and WebRTC's VideoToolbox encoder derives a frame-rate
  cap from the level: 13 fps at 1080p (measured: about 6 fps on the viewer). DualDesk's encoder factory
  builds the H.264 encoder for level 5.1 (covers 2560x1440@60); the SDP stays as negotiated
  (`level-asymmetry-allowed=1`). Chrome decodes it.
- **Sender:** `maxBitrateBps` = quality (default 20 Mbps), `maxFramerate` = 30/60, degradation
  preference maintain-resolution (drop frames before pixels; `.smooth` keeps the frame rate), no
  downscaling. Bandwidth estimate: starts at the cap and is set to it again 1 s after ICE connects
  (WebRTC's start-up probes otherwise drop it to about what has been sent so far and it climbs back
  over ~15 s); floor `min(cap/4, 3 Mbps)` for the estimate and the encoder. Raising the cap live
  moves the estimate up with it. Measured ramp to 90% of a 20 Mbps cap: 3-4 s (was ~16-20 s).
  ICE: `stun:stun.cloudflare.com:3478`.
- **Permission:** `CGPreflightScreenCaptureAccess()` is checked before anything touches
  ScreenCaptureKit (which would prompt). Without it a display source gives
  `.needsScreenRecordingPermission`; the engine never calls `CGRequestScreenCaptureAccess()` itself.

## Headless test mode

> **Warning: a running `--stream-test` instance swallows a plain `open` of the app.** LaunchServices
> treats the windowless harness as "the running DualDesk", so `open DualDesk.app`, a Finder double-click
> or a Dock click goes to it. The harness forwards that request to a normal instance (it starts one), but
> stop the harness first to be sure, or launch the app with `open -n`:
> `pkill -TERM -f 'MacOS/DualDesk --stream-test'`

```sh
DualDesk.app/Contents/MacOS/DualDesk --stream-test --service <baseURL> [--synthetic WxH] [--fps 30|60] [--bitrate Mbps] [--display ID]
    [--preset sharp|balanced|smooth] [--pattern bars|text] [--pattern-dump DIR] [--fit-viewer]
    [--control-stdin] [--control-file PATH] [--stats-interval seconds]
DualDesk.app/Contents/MacOS/DualDesk --stream-test --service <baseURL> --extend [--match-viewer | --size WxH]
    [--placement left|right|above|below] [--alignment start|center|end] [--hidpi]
    [--fps 30|60] [--bitrate Mbps] [--preset name] [--control-file PATH | --control-stdin]
```

It prints `CODE=`, `STATE=`, `PAIRING=`, `SOURCE=` lines, `STATS=<json>` every second while
streaming, and exits 0 on SIGTERM/SIGINT after stopping the engine. No window, no Dock icon, no
permission request. Without `--synthetic` it captures the main display (or
`--display ID`). `--pattern text` streams the measurable text pattern (`--pattern-dump` writes its
planes, `PATTERN=` prints frame checksums), `--fit-viewer` sizes synthetic frames for the viewer like
a real display, `--control-stdin` applies `bitrate <Mbps>`, `fps <n>` and `preset <name>` lines live;
`--control-file PATH` does the same for lines appended to a file.

**Extend (`--extend`)** runs the app's own `AppModel` headless: the virtual display is created when a
viewer joins (sized for it with `--match-viewer`, the default, or `--size 1280x720|1600x900|1920x1080|2560x1440`),
arranged by `--placement`/`--alignment`, 2x backing with `--hidpi`, and removed when the viewer leaves,
on `stop` and on exit (SIGTERM/SIGINT/SIGHUP). Saved app settings and login items are not touched.
It needs Screen Recording (it captures the virtual display). Control lines (stdin or the control file,
one per line):

| Line | Effect |
| --- | --- |
| `mode mirror` / `mode extend` | switch mode live (Mirror removes the virtual display) |
| `placement left\|right\|above\|below`, `alignment start\|center\|end` | re-arrange live |
| `size WxH` / `size match` | preset size or "Match viewer screen" |
| `hidpi on\|off` | 2x backing |
| `bitrate <Mbps>`, `fps 30\|60`, `preset sharp\|balanced\|smooth` | stream settings, live |
| `disconnect` | end the viewer's session, keep sharing (fresh code) |
| `stop` / `start` | stop sharing (display removed) / start again |
| `report` | print `DISPLAY=`/`DISPLAYS=` again |

Extra output lines: `APP=extend ...` (start settings), `VIEWER=<name> WxH dpr=` / `VIEWER=none`,
`PLAN=WxH hiDPI= note=`, `DISPLAY=id=<id> origin=(x,y) size=WxHpt pixels=WxH ... hiDPI=` or `DISPLAY=none`,
`DISPLAYS=<n> <id>(built-in|virtual|other)@x,y,WxH ...`, `DISPLAY_ERROR=<text>`, and
`CONTROL=ok(<line>) ...` / `CONTROL=error(<line>)` once a control line has been applied.

Picture quality is measured by `viewer-test/tests/quality.spec.ts` (also gated by
`DUALDESK_NATIVE_APP`): PSNR, SSIM and text-region error of the text pattern at 1:1 for 4, 8, 12, 20
and 25 Mbps at 60 fps and 25 Mbps at 30 fps, the bandwidth ramp, and the capture size of a
3024x1964 display for 1920x1080@1 and 1280x800@2 viewers.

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

1. Build once and copy it somewhere stable (signed builds keep the grant across rebuilds, see
   Signing; a stable path still makes the System Settings entry easy to find):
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
   pkill -TERM -f 'MacOS/DualDesk --stream-test'   # an older harness would swallow the launch
   open -n ~/Applications/DualDesk.app --stdout /tmp/dualdesk.out --stderr /tmp/dualdesk.err \
     --args --stream-test --service https://dualdesk.sxm-labs.workers.dev
   tail -f /tmp/dualdesk.out
   ```
   Expect `STATE=waitingForViewer` and `CODE=123456`. `STATE=needsScreenRecordingPermission` means
   the grant did not apply: check step 2 and launch again. Allow the Local Network prompt (and the
   firewall's incoming-connections prompt, if the firewall is on) if macOS asks.
4. On the Windows laptop, on the same Wi-Fi or Ethernet, open https://dualdesk.sxm-labs.workers.dev
   in Chrome, type the code, press Connect. Expected: the Mac's main display, live, with the mouse
   pointer, captured from its native pixels at the viewer's pixel size (for example 1662x1080 for a
   14" MacBook Pro on a 1920x1080 screen; `STATS` `frameWidth`/`frameHeight`), up to 60 fps. The Stats button shows fps, kbps and buffer delay; `/tmp/dualdesk.out` shows
   `STATE=streaming(codec=H264,...)` and `STATS={"codec":"H264","encoderImplementation":"VideoToolbox","hardwareAccelerated":true,...}`.
   Closing the tab prints `STATE=waitingForViewer`; the newest `CODE=` line is the next code.
5. Stop: `pkill -TERM -f 'MacOS/DualDesk --stream-test'` (prints `STATE=idle` and `EXIT=0`; the
   viewer shows "The Mac stopped sharing.").

## Manual test: Extend on a second device

1. Build and copy as in step 1 above; Screen Recording granted (step 2).
2. Stop any harness (`pkill -TERM -f 'MacOS/DualDesk --stream-test'`), then either
   - the app: `open -n ~/Applications/DualDesk.app`, choose **Extend** in the main window; or
   - headless: `open -n ~/Applications/DualDesk.app --stdout /tmp/dualdesk.out --args --stream-test
     --service https://dualdesk.sxm-labs.workers.dev --extend --control-file /tmp/dd.ctl` and
     `tail -f /tmp/dualdesk.out`.
3. On the other device open the viewer address, type the code, Connect. Expected: macOS gains a
   "DualDesk" display (System Settings > Displays; `DISPLAY=id=...` in the output) sized for the
   viewer, placed to the right and centred; the viewer shows an empty desktop. Drag a window onto it.
4. Change Position/Alignment (or `echo "placement left" >> /tmp/dd.ctl`): the display moves, the viewer
   stays connected. Change Size or HiDPI (`size 1920x1080`, `hidpi on`): the stream restarts within
   about a second at the new size, without re-pairing.
5. Close the viewer tab: the display goes away after about 1 s (`DISPLAY=none`) and windows that were on
   it move back to the built-in display. Stop (`stop` or the Stop button) and quit also remove it.
6. Check `system_profiler SPDisplaysDataType` lists only the built-in display afterwards.
