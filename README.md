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

Requirements: Apple silicon Mac on macOS 14+, Xcode 16+, Node 20+, a free Cloudflare account for the pairing service (`cd server && npx wrangler login && npx wrangler deploy`).
