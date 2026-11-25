# DualDesk viewer tests

Headless Chromium tests for the web viewer (`../web`), driven by Playwright against the real
pairing service (`../server`, `wrangler dev`). No Mac needed: a second page in each test,
`fixtures/mock-host.html`, plays the Mac host (registers a code, offers one sendonly video
track from an animated canvas, relays offer/answer/candidates per `docs/protocol.md`).

## Run

```sh
npm install
npx playwright install chromium
npm run test:viewer        # same as: npx playwright test
```

## How it is wired

- `playwright.config.ts` starts two `wrangler dev` instances on free ports, each with a fresh
  `--persist-to` temp dir per run (clean limiter state):
  - `viewer` project: started with `--var VIEWER_MAX_ATTEMPTS:100` so the suite's own joins do
    not trip the per-IP lockout.
  - `lockout` project: production limits (5 viewer attempts/min), runs after `viewer`.
- The mock host page is served with `page.route` at `/__mock-host.html` on the service's own
  origin, because the service rejects WebSocket upgrades from other origins.
- Chromium runs with `--disable-features=WebRtcHideLocalIpsWithMdns,LocalNetworkAccessChecks`:
  ICE completes on loopback without STUN, and the routed page may open its WebSocket to 127.0.0.1.
- Host registrations are limited to 20/min per IP; avoid large `--repeat-each` runs.
