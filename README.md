# DualDesk

Extend or mirror your Mac screen to any device with a browser.

A native macOS app (Swift) captures a display, hardware-encodes it as H.264 and streams it over WebRTC on your local network. Any browser opens the viewer page, enters a one-time 6-digit code and becomes the screen. The viewer is view-only: no mouse, keyboard or audio is sent.

| Folder | What |
| --- | --- |
| `mac/` | macOS app (SwiftUI, XcodeGen project, ScreenCaptureKit, `CGVirtualDisplay`, WebRTC) |
| `server/` | Pairing service: Cloudflare Worker + Durable Objects (matches codes, relays setup messages only; video never touches it) |
| `web/` | The viewer page, served by the Worker |
| `viewer-test/` | Playwright tests of the viewer against a mock Mac and against the real Mac app |
| `docs/` | `protocol.md` (message spec), `NEXT-TASKS.md` (status and plan) |

Status and what to do next: [docs/NEXT-TASKS.md](docs/NEXT-TASKS.md). Mac build and manual test steps: [mac/README.md](mac/README.md).

## Install the Mac app

There is no hosted download yet: build the DMG with `scripts/build-release.sh` (needs Xcode, `brew install xcodegen create-dmg`); it writes `dist/DualDesk-<version>.dmg` and its SHA-256. Open the DMG and drag DualDesk onto Applications. The build is not notarized, so the first launch needs right-click > Open (or System Settings > Privacy & Security > Open Anyway), and Screen Recording must be granted once (System Settings > Privacy & Security > Screen & System Audio Recording). Details, and the Developer ID + notarization stage for later: [mac/README.md](mac/README.md#release-dmg).

## Build from source

Requirements: Apple silicon Mac on macOS 14+, Xcode 16+, Node 20+, a free Cloudflare account for the pairing service (`cd server && npx wrangler login && npx wrangler deploy`).
