# Dual Display: action plan

Nov 25, 2026 · @Sampath

## Summary

We build one native macOS app and one web page. The Mac app creates a virtual second display, captures it, hardware-encodes it as H.264 and streams it over the local network with WebRTC. Any device with a browser (your Windows laptop first, but also a tablet, phone or another computer) opens a page, types a one-time 6-digit code, and becomes the second screen. The viewer is view-only: every control lives in the Mac app, and audio stays on the Mac.

Key decisions, each explained below:

- **Host:** native Swift app (SwiftUI), macOS 14 Sonoma or later, built for Apple silicon.
- **Extend:** a virtual display via Apple's private `CGVirtualDisplay` API. This rules out the Mac App Store, so the app ships as a download.
- **Mirror:** capture the built-in display directly. No virtual display is needed.
- **Capture and encode:** ScreenCaptureKit, then VideoToolbox H.264 (hardware), through the WebRTC library.
- **Transport:** WebRTC over the LAN, peer to peer, video only.
- **Pairing:** code only. A small hosted pairing service (Cloudflare, free tier) serves the viewer page at one fixed web address and matches each one-time code to your Mac. It only passes the setup messages; the video goes directly over your Wi-Fi and never touches it.
- **Viewer:** a single HTML and JavaScript page on that fixed address, over HTTPS. Nothing to install on the viewing device, and it never controls the Mac.
- **Target for the MVP:** 1080p at 60 fps, under 50 ms glass-to-glass on good Wi-Fi or Ethernet.

## How you use it

1. **Install on the Mac.** Download the `.dmg`, drag the app to Applications, open it. On first run it asks for Screen Recording permission.
2. **The Mac app shows a code.** It connects to the pairing service and shows a 6-digit code, the viewer's web address (one fixed address, name to be picked) and a QR code.
3. **Open the address on any device.** Chrome, Brave, Edge or Safari, on a laptop, tablet or phone. Type the code, or scan the QR from a phone or tablet.
4. **Pair.** The service matches the code to your Mac and introduces the two. From then on video flows directly over your Wi-Fi. The Mac immediately makes a new code, so every code works exactly once. The Mac shows "Connected: Windows laptop, 1920 x 1080".
5. **Choose a mode on the Mac.**
   - **Mirror:** the viewing device shows exactly what the Mac's built-in display shows.
   - **Extend:** macOS gains a second display. You drag windows onto it like a real monitor.
6. **Choose the arrangement (Extend only).** Pick Left, Right, Above or Below, and optionally an alignment (start, centre, end). The app positions the virtual display next to the main one, so the mouse crosses over on that edge. A small preview in the app shows the layout.
7. **Tune settings on the Mac.** Resolution ("Match viewer screen" by default, or 1280x720 to 2560x1440), HiDPI on or off, 30 or 60 fps and quality (bitrate).
8. **Go full screen on the viewing device.** One click on the page. The page only shows video; mouse, keyboard and audio stay on the Mac.
9. **Disconnect.** Close the tab, or press Stop on the Mac. The virtual display disappears and windows on it move back to the main screen.

Changes on the Mac apply live without re-pairing. Switching between Mirror and Extend restarts capture for about a second.

## Architecture

&#91;embedded content: components · Mac app, hosted pairing service, viewing device\]

Everything heavy runs on the Mac; the browser page is about 300 lines of JavaScript. The connection is set up in four steps:

1. The Mac app opens a secure WebSocket to the hosted pairing service and registers its current code.
2. The viewing device loads the page from the service's fixed address and sends the code plus its screen size.
3. The service matches the code, connects the two, and retires the code. The Mac sends a WebRTC offer and the page answers, both through the service. Both sides swap network candidates the same way.
4. Video then flows peer to peer over UDP on your Wi-Fi, encrypted. The service drops out of the picture.

**Why a hosted pairing service (your choice, Nov 25):** any device can open one easy address and type a code, with nothing to look up. The service is a few hundred lines of TypeScript on Cloudflare's free tier, holds no accounts and never sees the video. It needs internet to pair; once paired, the stream itself is local. Because the page is served over HTTPS, browsers also allow features like the screen wake lock.

## Languages, frameworks and tools

Two languages carry the whole product: Swift on the Mac, plain JavaScript in the browser. A thin Objective-C header is the only other code.

| Part | Language | Frameworks and libraries | Why |
| --- | --- | --- | --- |
| Mac app UI and settings | Swift 5.10+ | SwiftUI, AppKit (menu bar item), Combine | Native look, small, fast to build |
| Virtual display | Objective-C header + Swift | `CGVirtualDisplay` (private, in CoreGraphics), `CGConfigureDisplayOrigin` for arrangement | Only way to add a real extra display without a driver; used by DeskPad and BetterDisplay |
| Screen capture | Swift | ScreenCaptureKit (`SCStream`) | Apple's supported, low-latency capture, gives GPU-backed NV12 frames |
| Video encoding | Swift (via WebRTC) | VideoToolbox H.264 hardware encoder, through WebRTC's built-in encoder factory | Hardware encode keeps CPU low; H.264 decodes in hardware on almost every laptop, tablet and phone |
| Streaming | Swift | Google WebRTC for macOS (`stasel/WebRTC` Swift package) | Handles jitter, bitrate adaptation, NAT and encryption (DTLS-SRTP) for free |
| Signaling and pairing server | Swift | `URLSessionWebSocketTask to the hosted servic`e | Built into macOS, no extra dependency |
| Viewer page | HTML, CSS, JavaScript (ES2020, no framework) | Browser WebRTC (`RTCPeerConnection`), Fullscreen API, Wake Lock where available | Works in Chrome, Brave, Edge, Safari and Firefox, nothing to install |
| Build and packaging | Shell, Xcode 16 | Swift Package Manager or an XcodeGen project, `codesign`, `notarytool`, `create-dmg` | Reproducible builds from the command line |
| Testing | Swift, JavaScript | XCTest, Playwright (headless Chromium and WebKit) for the viewer, a mock Mac sender | Lets the viewer be tested without a Mac |
| Hosted pairing service and page | TypeScript | Cloudflare Workers + Durable Objects for signaling, Cloudflare Pages for the viewer page (free tier) | Pairing by code alone on any device, no address to type; video still stays on your network |

Why WebRTC and not a simpler WebSocket video stream: WebRTC finds the direct path between the two devices on your network, encrypts it, and already does jitter buffering and bitrate control, in every major browser including Safari. A home-made stream would have to rebuild all of that.

## Requirements

### Must have (MVP)

| ID | Requirement |
| --- | --- |
| F1 | Mac app installs by drag-to-Applications and runs on macOS 14+, built and tuned for Apple silicon |
| F2 | Mac app shows the viewer's fixed web address, a QR code and a 6-digit pairing code; pairing works with the code alone |
| F3 | Viewer pairs only with the right code; 5 wrong tries lock pairing for 60 seconds |
| F4 | Each code works once: it is replaced the moment a viewer pairs, and also after 5 minutes unused |
| F5 | Mirror mode shows the Mac's main display in the browser |
| F6 | Extend mode adds a virtual display macOS treats as a real monitor |
| F7 | Arrangement: Left, Right, Above, Below, applied live |
| F8 | Resolution: match the viewer's screen, or presets from 1280x720 to 2560x1440, HiDPI toggle |
| F9 | Frame rate 30 or 60, quality slider (about 4 to 25 Mbps) |
| F10 | One viewer at a time; a new pairing replaces the old one |
| F11 | Viewer is view-only: full-screen button, keeps the screen awake, small stats overlay (fps, bitrate, delay); no mouse, keyboard or audio sent either way |
| F12 | Stopping, quitting or disconnecting removes the virtual display cleanly |

### Should have (after MVP)

| ID | Requirement |
| --- | --- |
| F13 | Menu bar item with Start, Stop, Mirror or Extend, so the main window can stay closed |
| F14 | Remember last settings and start on login |
| F15 | Several viewers at once, each its own virtual display |
| F16 | Signed and notarized build to share with friends |

### Quality targets

| Area | Target |
| --- | --- |
| Latency | Under 50 ms on 5 GHz Wi-Fi or Ethernet, under 100 ms on busy Wi-Fi |
| Smoothness | 60 fps at 1080p, up to 1440p, on Apple silicon (your M5) |
| Mac load | Under 15% CPU while streaming 1080p60 (hardware encode) |
| Security | One-time pairing codes, video encrypted by WebRTC (DTLS-SRTP), video never leaves your network, the viewer cannot control the Mac |
| Privacy | No account and no telemetry in the MVP |
| Browsers | Chrome and Brave first (your choice), then Edge, Safari on iPad and iPhone, Firefox, Android Chrome |

## Work streams (agents)

The build splits into seven work streams. Each can run as its own Claude thread in this project, with one shared repository and one written protocol spec that all of them code against. Anything that must compile or run on macOS runs on your Mac through Remote Control, because the cloud machines are Linux and cannot build a Mac app.

| # | Agent | Owns | Language | Starts after | Hands off |
| --- | --- | --- | --- | --- | --- |
| A1 | Architect | Repo layout, protocol spec (pairing and signaling messages), settings model, coding rules | Markdown, JSON schema | Nothing | `docs/protocol.md`, empty app and web skeletons in `DualDesk` |
| A2 | Display engine | Virtual display create and destroy, resolutions, HiDPI, arrangement (left, right, above, below), mirror source selection | Swift + Obj-C header | A1 | `DisplayManager` with a tiny test app that adds and moves a display |
| A3 | Pairing server | Hosted pairing service (code matching, one-time codes, lockout, signaling relay) and the Mac side that talks to it | TypeScript + Swift | A1 | `Deployed service + PairingClient` + a test that pairs a fake viewer |
| A4 | Web viewer | The page: code entry, WebRTC receive, full screen, wake lock, reconnect prompt, stats | HTML, CSS, JS | A1 | `web/index.html`, tested in Playwright against a mock Mac |
| A5 | Capture and stream | ScreenCaptureKit stream of the chosen display into WebRTC, H.264 preference, bitrate and fps control, live re-targeting on mode change | Swift | A2, A3 | First end-to-end picture on the Windows laptop |
| A6 | Mac app shell | SwiftUI window and menu bar item, settings UI, arrangement preview, permission prompts, persistence | Swift | A2, A3, A5 | Usable app |
| A7 | Release and QA | Build scripts, signing, notarization, DMG, README, test matrix (Wi-Fi vs Ethernet; Chrome, Brave, Safari; laptop, tablet, phone) | Shell, Markdown | A6 | DMG and a test report |

**Order.** A1 goes first and alone, because every stream codes against its spec. A2, A3 and A4 then run in parallel since they share nothing but the spec. A5 joins display, server and viewer, so it waits for all three. A6 follows, and A7 closes. A coordinator (the project chat) merges each stream's pull request and keeps the spec current.

## Milestones

&#91;embedded content: milestones · M0 to M5, each with its gate\]

Durations are rough estimates, assuming your Mac is available for builds and you test each milestone within a day. M2 is the real go or no-go: if the virtual display or latency disappoints there, we change course before building the polished app.

## Risks and mitigations

| Risk | Likelihood | Impact | Mitigation |
| --- | --- | --- | --- |
| `CGVirtualDisplay` is private; a macOS update could change or break it | Medium | Extend stops working | Isolate it behind one `DisplayManager` class; test each macOS beta; Mirror keeps working regardless; fallback is a signed display driver, a much bigger job |
| No Mac App Store because of the private API | Certain | Distribution by download only | Ship a DMG from GitHub Releases; notarize it once you share with friends |
| Wi-Fi latency and stutter, especially 2.4 GHz or a busy router | High | Laggy feel | Low-latency encoder settings, let WebRTC drop resolution under load, recommend 5 GHz or Ethernet, show live stats |
| Viewer cannot reach the Mac: macOS firewall, guest Wi-Fi with client isolation, VPN | Medium | Pairing fails or no video | Firewall prompt on first run, a clear "can't connect" checklist on the page |
| Brave's privacy shields or WebRTC setting block local connections | Medium | No video in Brave | Test Brave early (M1); the page detects it and tells you which Brave setting to change |
| `Devices on different networks (phone on mobile data, Mac on Wi-Fi`) | Medium | Pairs but no video | The page detects it and says "join the same Wi-Fi as your Mac"; video over the internet is out of scope |
| Pairing service down, or no internet | Low | Can't pair | Free tier is very reliable; a local-address fallback can be added later if needed |
| Text looks soft at low bitrate | Medium | Hard to read code or docs | Prefer resolution over frame rate for screen content, raise bitrate, HiDPI option |
| Screen Recording permission resets after each unsigned rebuild | High during development | Annoying for testing | Sign dev builds with a stable Apple Development certificate (free Apple ID) |
| Cannot compile or test Swift in the cloud | Certain | Slower feedback | Build and run on your Mac through Remote Control; keep the viewer testable in the cloud with a mock Mac |

## What you need

| Item | Needed for | Cost | Notes |
| --- | --- | --- | --- |
| MacBook with Apple silicon (your M5) on macOS 14 or later | Everything | You have it | Hardware H.264 encode is effortless on M-series chips |
| Xcode 16 (free, Mac App Store) and its command line tools | Building the Mac app | Free | About 10 GB of disk |
| Any device with Chrome or Brave (Windows laptop first) | Viewer | You have it | Same Wi-Fi network as the Mac, or both on Ethernet |
| A router on 5 GHz Wi-Fi, or Ethernet | Smooth video | Free to about $30 | 2.4 GHz works but lags |
| Free Apple ID signed in to Xcode | Running your own builds | Free | Enough while it's just you |
| Apple Developer Program membership | Signing with a Developer ID and notarizing, so friends' Macs open the app without warnings | $99 per year | Only when you share it; see Decisions below |
| GitHub repository `sxm-0410/DualDesk` | Source code, pull requests, releases | Free | Create it empty on GitHub and give the Claude GitHub app access; this session cannot create it for you |
| Your Mac reachable from this project (Remote Control) | Compiling and running Swift during the build | Free | The Mac must be awake when a Mac-side step runs |

Also needed: a free Cloudflare account for the pairing service. A custom web address (about $10 per year) is optional; the free workers.dev and pages.dev addresses work. No App Store review and no paid services are needed for the MVP.

## Decisions

Answered by Sampath on Nov 25, 2026:

| Question | Decision |
| --- | --- |
| Just you, or shared? | Just you for now; maybe friends later. Skip the $99 membership until then |
| Pairing | A new code after every use. The goal is any device with a browser. Code only, through a hosted pairing page; video stays on your Wi-Fi |
| Mouse and keyboard from the viewer | No. View-only; everything is operated from the Mac |
| Audio | Stays on the Mac; nothing is sent |
| Hardware | Apple silicon M5 Mac; Chrome or Brave as viewers |
| Repository | `sxm-0410/DualDesk` |
