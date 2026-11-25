# DualDesk: status and next tasks (as of 2026-11-26)

Resume with `/savvy-flow` and point it at this file. Everything below is committed on `main` unless noted. Nothing is pushed to GitHub yet.

## Done and verified
| Piece | Evidence |
| --- | --- |
| Protocol spec `docs/protocol.md` | Source of truth for Mac, service, viewer |
| Pairing service (Cloudflare Worker + Durable Objects) | Live at https://dualdesk.sxm-labs.workers.dev; 13 unit tests; 10 e2e checks over wss; security-reviewed and hardened |
| Web viewer `web/` | 7 Playwright tests with a mock Mac (`viewer-test/`) |
| Mac scaffold, pairing client, display engine, streaming engine | 60 XCTests; Playwright native-host test streams 1080p60 H.264 (VideoToolbox) to Chromium |
| Real screen to Windows laptop (Mirror, Chrome) | Works (tested by the user on 2026-11-26) |

## Small tasks (cheap; do first)
1. Create a stable Apple Development certificate (the user does this in Xcode: Settings > Accounts > Apple ID > Manage Certificates > `+` > Apple Development). Then set in `mac/project.yml` base settings: `CODE_SIGN_IDENTITY: "Apple Development"`, `CODE_SIGN_STYLE: Automatic`, `DEVELOPMENT_TEAM: <team id>`, and run `xcodegen generate`. Without it, every rebuild resets the Screen Recording permission.
2. Ask the user whether to push `main` to https://github.com/sxm-0410/DualDesk (never pushed so far).
3. Manual viewer checks the workers cannot do: Brave, Edge, Safari (iPad/iPhone), Android Chrome.
4. Optional: redeploy is NOT needed for anything done so far (`VIEWER_MAX_ATTEMPTS` is test-only and unset in production).

## Big tasks (tomorrow)
Tiers per the savvy-flow plan. Run A and B in parallel: they must not edit each other's files.

### A. Video quality pass (Heavy, owns `mac/DualDesk/Streaming/*`, its tests, new files in `viewer-test/`)
Goal: sharper text and better fidelity, proven with numbers. Keep the `StreamEngine` public API backward compatible (additive only).
1. Capture geometry: for display sources capture native pixels fitted into the viewer's native pixel box (viewer-joined gives CSS size and dpr; native = size x dpr), never upscale, keep aspect, even sizes, hard cap 2560x1440. Capture 1:1 when the display already equals the viewer's pixel size (Extend with Match-viewer). Pure, unit-tested function.
2. Bitrate: today default 12 Mbps and a 4 Mbps start estimate. Try ~20 Mbps default inside the 4-25 range, a sensible minimum, a higher start (`setBweMinBitrateBps:currentBitrateBps:maxBitrateBps:` and/or encoding `minBitrateBps`). Under congestion drop fps before resolution. Report ramp time.
3. H.264 profile/level and VideoToolbox tuning for screen content (High / Constrained High if Chrome negotiates it, Baseline fallback). Do not fork WebRTC. Report what is reachable.
4. No regression: 60 fps at 1080p, CPU low, no B-frames.
5. Additive `QualityPreset` (.sharp 30 fps high bitrate, .balanced default, .smooth 60 fps).
6. Evidence: gated Playwright spec `viewer-test/tests/quality.spec.ts` (needs `DUALDESK_NATIVE_APP`). Synthetic text-heavy test pattern at 1:1, viewer draws received frames to a canvas and computes PSNR/SSIM and text-region error at 4, 8, 12, 20, 25 Mbps. Measure BEFORE first, then AFTER; give a table. Existing suites must stay green (`xcodebuild test`, 60 tests; Playwright 8 with `DUALDESK_NATIVE_APP`).
Constraints: own `-derivedDataPath /tmp/dd-quality`; never touch `~/Applications/DualDesk.app`; never trigger the Screen Recording prompt.

### B. App shell (Medium, owns new `mac/DualDesk/App/` and `mac/DualDesk/UI/`; may edit `DualDeskApp.swift` only to route normal launch; code against public APIs only)
A partial, unreviewed start exists on branch `wip/app-shell-partial` (files in `mac/DualDesk/App/`); reuse or discard it.
1. `AppModel` (@MainActor) owns `PairingClient`, `StreamEngine`, `DisplayManager`, settings. Normal launch starts pairing and shows the viewer address, a large 6-digit code, a QR code of `<address>/?code=<code>` (viewer only pre-fills; user presses Connect), and a status line.
2. Mirror (built-in display, no virtual display) and Extend (virtual display created on viewer join, captured). Arrangement Left/Right/Above/Below + alignment start/centre/end applied live, with a small schematic preview. Mode switches restart capture (~1 s) via `StreamEngine.retarget` without re-pairing. Viewer leaves, Stop pressed, or app quits: remove the virtual display (F12).
3. Resolution default "Match viewer screen": native pixels = viewer width*dpr by height*dpr, even, clamped to 1280x720..2560x1440 landscape (DisplayManager rejects other sizes; say so in the UI for portrait/tiny viewers). HiDPI off by default (HiDPI = 2x backing). Presets 1280x720, 1600x900, 1920x1080, 2560x1440, HiDPI toggle; changes apply live (`changeResolution` then `retarget`).
4. fps 30/60 and quality slider 4-25 Mbps live; show live stats.
5. One viewer at a time (F10).
6. Screen Recording status with a Request button (`engine.requestPermission()`), an Open System Settings button and clear instructions; `.needsScreenRecordingPermission` must be visible and actionable; mention the Local Network prompt.
7. Menu bar item (Start/Stop, Mirror/Extend, Quit); window can close while running; Stop keeps pairing available.
8. Persist settings in UserDefaults; optional Start at login via `SMAppService.mainApp`.
9. XCTests for pure logic with fakes (resolution matching/clamping, mode state machine creating/removing the display exactly once, persistence round trip, QR payload). Existing 60 tests stay green. No virtual display in unit tests.
10. Smoke: launch the Debug app once with `open`, confirm it stays up ~5 s, terminate; verify with `system_profiler SPDisplaysDataType` only the built-in display remains.
Constraints: own `-derivedDataPath /tmp/dd-shell`; do not edit `Streaming/`, `Pairing/`, `Display/`; never touch `~/Applications/DualDesk.app`; no permission prompt in automated runs.

### C. After A and B (Light/Medium)
- Wire quality presets into the shell UI.
- Release (only when sharing): build script, DMG via `create-dmg`, README, test matrix (Wi-Fi vs Ethernet; Chrome, Brave, Safari; laptop, tablet, phone). Signed and notarized builds need the $99 Apple Developer membership; skip until sharing with friends.
- Known leftovers: viewer signaling socket stays open after ICE failure (needs a `PairingClient` close call); room state (spent-code flag) is in memory only (see protocol.md Known limits); several viewers at once (F15) needs distinct display serial numbers.

## How to verify quickly
```
cd server && npx tsc --noEmit && npx vitest run
cd mac && xcodegen generate && xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' -derivedDataPath /tmp/dd-review test
APP=$(find /tmp/dd-review/Build/Products -path "*DualDesk.app/Contents/MacOS/DualDesk" | head -1)
cd viewer-test && DUALDESK_NATIVE_APP="$APP" npx playwright test
```
