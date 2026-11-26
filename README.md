# DualDesk

Extend or mirror your Mac screen to any device with a browser.

DualDesk is a native Mac app. It adds a second display to your Mac (or mirrors the one you have), and streams it over your local network to any device that can open a web page: a Windows laptop, an iPad, a phone, another computer. The other device only needs a browser. It shows the picture and nothing else: it never controls your Mac, and no audio, mouse or keyboard is sent.

## Download

1. Go to the **[latest release](https://github.com/sxm-0410/DualDesk/releases/latest)**.
2. Under **Assets**, download **`DualDesk-<version>.dmg`** (about 14 MB). Download the matching `.sha256` file too if you want to check it.
3. *(Optional)* Check the download is intact. In Terminal, run the command below and compare the result with the text in the `.sha256` file; they must match exactly.

   ```sh
   shasum -a 256 ~/Downloads/DualDesk-*.dmg
   ```

You need an **Apple silicon Mac (M1 or newer) on macOS 14 or later**. The Mac and the other device must be on the same Wi-Fi or Ethernet network.

## Install

1. Open the downloaded `.dmg`.
2. Drag **DualDesk** onto the **Applications** shortcut in the window.
3. Eject the DMG (right-click it in the Finder sidebar > Eject), then open **DualDesk** from Applications.

### First launch: macOS will warn you

DualDesk is signed but **not notarized by Apple** (notarization needs a paid developer membership), so macOS blocks the first launch with a message like "Apple could not verify DualDesk". This is expected. To open it anyway:

1. Try to open DualDesk once, then click **Done** (not "Move to Trash").
2. Open **System Settings > Privacy & Security**, scroll down to **Security**.
3. Next to "DualDesk was blocked", click **Open Anyway** and enter your Mac password.
4. Open DualDesk again and click **Open**.

You only do this once. If you prefer Terminal, this does the same thing:

```sh
xattr -dr com.apple.quarantine /Applications/DualDesk.app
```

### Allow Screen Recording (once)

DualDesk needs permission to capture the screen.

1. In DualDesk, click the button to request Screen Recording, or open **System Settings > Privacy & Security > Screen & System Audio Recording**.
2. Switch **DualDesk** on.
3. Quit DualDesk and open it again, so the permission applies.

macOS may also ask to allow **Local Network** access and, if your firewall is on, incoming connections. Allow both.

## Use it

1. Open DualDesk on the Mac. It shows a **6-digit code**, a **QR code** and the viewer address, `https://dualdesk.sxm-labs.workers.dev`.
2. On the other device, open that address in a browser (Chrome, Brave, Edge or Safari). Type the code, or scan the QR code and press **Connect**.
3. Choose a mode in the Mac app:
   - **Extend**: your Mac gains a second display. Drag windows onto it like a real monitor. Pick where it sits (left, right, above or below) in the app.
   - **Mirror**: the other device shows exactly what your Mac's screen shows.
4. On the other device, press **Full screen**. Close the tab, or press **Stop** on the Mac, to end the session.

Each code works once and is replaced after every use. Settings (resolution, frame rate, quality presets Sharp / Balanced / Smooth, display position) are in the app and apply live.

### If something doesn't work

| Problem | What to try |
| --- | --- |
| The window doesn't open | Quit DualDesk from the Dock, then open it again from Applications |
| "Needs Screen Recording permission" | Switch DualDesk on in System Settings > Privacy & Security > Screen & System Audio Recording, then quit and reopen the app |
| Code accepted, but no picture | Put both devices on the same Wi-Fi or Ethernet. Guest Wi-Fi, VPNs and phones on mobile data often block it |
| Black or no video in Brave | Turn off Shields for the viewer page, and set WebRTC IP handling to Default in `brave://settings/privacy` |
| Laggy or blurry | Use 5 GHz Wi-Fi or Ethernet, and try the Sharp or Smooth preset |

## How it works and what it sees

A small pairing service on Cloudflare matches the code you type with your Mac and passes the connection setup messages between the two. **The video goes directly between your devices over your own network and never passes through that service.** The service keeps no accounts and no logs of your screen. Video is encrypted end to end (WebRTC DTLS-SRTP). The app has no accounts and no telemetry.

## Project layout

| Folder | What |
| --- | --- |
| `mac/` | The macOS app (SwiftUI, ScreenCaptureKit, a virtual display, WebRTC) |
| `server/` | The pairing service (Cloudflare Worker + Durable Objects) |
| `web/` | The viewer page, served by the Worker |
| `viewer-test/` | Browser tests of the viewer, against a mock Mac and the real Mac app |
| `docs/` | `protocol.md` (message spec) and `NEXT-TASKS.md` (status and plan) |

## Build from source

Requirements: Apple silicon Mac on macOS 14+, Xcode 16+, Node 20+, and `brew install xcodegen create-dmg`.

```sh
scripts/build-release.sh    # builds, signs and writes dist/DualDesk-<version>.dmg and its SHA-256
```

Build and manual test details, and the later Developer ID + notarization stage: [mac/README.md](mac/README.md). To run your own pairing service, you need a free Cloudflare account: `cd server && npx wrangler login && npx wrangler deploy`. The app's address is set in the code (`PairingClient.Configuration.defaultBaseURL`).

Status and what's next: [docs/NEXT-TASKS.md](docs/NEXT-TASKS.md).
