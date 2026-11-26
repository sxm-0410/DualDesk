# DualDesk: status and next tasks (as of 2026-11-26)

Resume with `/savvy-flow` and point it at this file. Everything below is committed on `main` unless noted. Nothing is pushed to GitHub yet.

## Done and verified
| Piece | Evidence |
| --- | --- |
| Protocol spec `docs/protocol.md` | Source of truth for Mac, service, viewer |
| Pairing service (Cloudflare Worker + Durable Objects) | Live at https://dualdesk.sxm-labs.workers.dev; 13 unit tests; 10 e2e checks over wss; security-reviewed and hardened |
| Web viewer `web/` | Playwright suite with a mock Mac (`viewer-test/`), incl. full screen on iPhone-style browsers (video `webkitEnterFullscreen` fallback, button hidden without any API) and the ICE-failure path |
| Mac pairing client, display engine, streaming engine | XCTests (137 total, 1 skipped without `DUALDESK_TEST_URL`); native-host Playwright test streams 1080p60 H.264 (VideoToolbox) to Chromium |
| Real screen to Windows laptop (Mirror, Chrome) | Works (tested by the user on 2026-11-26) |
| Signing | Apple Development, team `LFFCQHYW9K`, Automatic; Screen Recording survives rebuilds (one re-grant after the switch; see `mac/README.md`) |
| A. Video quality pass | Capture geometry fitted to the viewer, 20 Mbps default, fast bandwidth ramp, H.264 Main/High at level 5.1, `QualityPreset`; `viewer-test/tests/quality.spec.ts` |
| B. App shell | `AppModel`, Mirror/Extend with live arrangement/resolution, menu bar item, persistence, Start at login; Mirror and Extend verified on the real Mac; `native-extend.spec.ts` (with `DUALDESK_REAL_DISPLAY=1`) |
| Window-open fix | Main window always opens on launch, Dock click, `open`, menu bar; a `--stream-test` instance forwards a plain `open`; repeated-launch check 10/10 |
| Optional menu bar icon | Settings > Show menu bar icon (`AppSettings.showMenuBarIcon`, default on, `MenuBarExtra(isInserted:)`); window opening no longer depends on the item; launch check 10/10 (icon on), launch + close + reopen 10/10 with the icon on and 10/10 hidden (Debug `--settings-suite`) |
| Small fixes batch | Resizable main window that fits a 13" screen; menu bar text (code / Connecting / Live); real Settings scene (Cmd-,); iPhone full screen; `ContentView.swift` removed; Swift 6 warning in `AppModel` fixed; `PairingClient.closeViewerSession` closes the viewer's socket after ICE failure; README (Extend flags, control file, signing, manual Extend test) |

## Small tasks (cheap; do first)
1. ~~Stable Apple Development certificate~~ Done (see Signing above).
2. Ask the user whether to push `main` to https://github.com/sxm-0410/DualDesk (never pushed so far).
3. Manual viewer checks the workers cannot do: Brave, Edge, Safari (iPad/iPhone, incl. the Full screen button), Android Chrome.
4. Optional: redeploy the viewer (`web/`) so the iPhone full-screen fallback and the ICE-failure message reach the hosted page.
5. ~~Accessory app?~~ Decided: DualDesk stays a regular Dock app; the menu bar icon is optional. Accepted limit: "Show window" from another app's full-screen Space switches to the desktop Space.

## Big tasks
A (video quality) and B (app shell) are done (see the table above).

### C. Next (Light/Medium)
- Wire quality presets into the shell UI (`AppSettings` has no preset yet; the engine has `setPreset`).
- Release (only when sharing): build script, DMG via `create-dmg`, README, test matrix (Wi-Fi vs Ethernet; Chrome, Brave, Safari; laptop, tablet, phone). Signed and notarized builds need the $99 Apple Developer membership; skip until sharing with friends.
- Known leftovers: ~~viewer signaling socket stays open after ICE failure~~ (fixed: `PairingClient.closeViewerSession`); room state (spent-code flag) is in memory only (see protocol.md Known limits); several viewers at once (F15) needs distinct display serial numbers.

## How to verify quickly
```
cd server && npx tsc --noEmit && npx vitest run
cd mac && xcodegen generate && xcodebuild -project DualDesk.xcodeproj -scheme DualDesk -destination 'platform=macOS' -derivedDataPath /tmp/dd-review -allowProvisioningUpdates test
APP=$(find /tmp/dd-review/Build/Products -path "*DualDesk.app/Contents/MacOS/DualDesk" | head -1)
cd viewer-test && DUALDESK_NATIVE_APP="$APP" npx playwright test   # add DUALDESK_REAL_DISPLAY=1 once to include the real Extend test (briefly adds a display)
```
