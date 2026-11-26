# DualDesk protocol (v1)

Single source of truth for the Mac app, pairing service and web viewer.

## Roles
- **Host**: the Mac app. **Viewer**: the browser page. **Service**: Cloudflare Worker + Durable Objects (relay only; never sees video).

## Transport
JSON text frames over WebSocket (`wss://`). One `Room` Durable Object per code.

| Endpoint | Who | Purpose |
| --- | --- | --- |
| `GET /ws/host?code=NNNNNN` | Mac | Register a code the Mac generated (6 digits). |
| `GET /ws/viewer?code=NNNNNN` | Browser | Join the room for that code. |
| `GET /` and static files | Browser | Viewer page. |

The Mac generates the code (cryptographically random, 6 digits). If the code is already registered the service replies `error: code_in_use` and the Mac picks another.

## Code rules
- F4: a code is valid for one pairing. It is retired the moment a viewer joins, and expires 5 min after registration if unused. It is also retired when its host socket closes, or when the service restarts while it is registered (sockets do not survive a restart).
- A retired code refuses hosts (`code_in_use`) and viewers (`invalid_code`). The room's state (open or retired, with reason `used`, `expired` or `host-left`) and its deadlines are persisted in the room's Durable Object storage and driven by a Durable Object alarm, so they survive eviction and restarts.
- Retention: a retired code's record (tombstone) is deleted 10 min after it was retired, and the code is then free to be registered again (codes are host-chosen and random, so this is reuse by chance). If a socket of that room is still open at that point (an active session), deletion is re-checked every 10 min, so the tombstone outlives the session's last socket by at most 10 min.
- After a viewer joins, the Mac opens a **new** host socket with a **new** code so the next pairing is possible. The old socket stays open as the signaling channel for the active session.
- F3: per client IP (IPv6 keyed by /64), every viewer join attempt counts, successful or not. The 6th attempt within 60 s is refused and the IP is locked for 60 s (`error: locked`, `retryAfter`). A success never resets the count.
- Host registrations are limited to 20 per IP per 60 s, so `code_in_use` cannot be used to probe for live codes at scale.
- WebSocket upgrades carrying an `Origin` header must match the service's own origin.
- Relayed messages are rebuilt with known fields only (`offer`/`answer`: `sdp` up to 12 KiB; `candidate`). A room is closed if it relays more than 200 messages in 10 s.

## Messages

All messages have `type`. Unknown types are dropped.

Service -> Host:
- `{type:"registered", code, expiresAt}` (ms epoch)
- `{type:"viewer-joined", viewer:{width,height,dpr,name}}` (code is now retired)
- `{type:"code-expired"}` then socket closes (only if unused)
- `{type:"peer-left"}` viewer disconnected
- `{type:"error", reason, retryAfter?}` reasons: `code_in_use`, `bad_code`, `locked` (host registration limit; wait `retryAfter` seconds)
- `{type:"code-expired"}` is also sent if a viewer joined but never sent `hello` within 10 s or left before sending it; the host should register a fresh code.

Service -> Viewer:
- `{type:"joined"}` host found; viewer should send `hello`
- `{type:"peer-left"}` host disconnected
- `{type:"error", reason, retryAfter?}` reasons: `invalid_code`, `locked` (retryAfter seconds), `bad_request`

Viewer -> Service:
- `{type:"hello", width, height, dpr, name}` sent once after `joined`; forwarded to host as `viewer-joined`.

Relayed verbatim in both directions (host <-> viewer), after pairing:
- `{type:"offer", sdp}` host -> viewer
- `{type:"answer", sdp}` viewer -> host
- `{type:"candidate", candidate, sdpMid, sdpMLineIndex}` both ways

`candidate` needs string `candidate` and `sdpMid` (a null `sdpMid` is dropped) and a numeric `sdpMLineIndex`. If a room exceeds its relay rate limit, both sockets are closed with no message; treat it as `peer-left`.

Messages larger than 16 KiB (bytes) are dropped. Viewer messages before `hello` other than `hello` are dropped.

## Media (WebRTC, video only)
- Host is the offerer, viewer answers. Host adds one sendonly video track; viewer adds none, no data channels, no audio.
- H.264 preferred (VideoToolbox hardware on Mac). No audio, mouse or keyboard is ever sent.
- ICE: host candidates on LAN first; a public STUN server is configured only so browsers that obfuscate host candidates with mDNS still resolve.
- Viewer UI: fullscreen button, Screen Wake Lock, stats overlay (fps, bitrate, delay).

## Known limits (MVP)
- 6-digit codes are brute-forceable by a distributed attacker within the 5 min window; per-IP lockout and one-time use bound the risk. Revisit if shared beyond a single user.
- One viewer at a time (F10).
- The 10 s `hello` timeout is an in-memory timer: it only matters while both sockets are open, and a restart closes them (the code is already retired by then).
