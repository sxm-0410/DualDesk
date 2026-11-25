import { defineConfig, devices } from "@playwright/test";
import { execFileSync } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// The config is evaluated by the runner and again by every worker. Pick ports and fresh
// state dirs once (in the runner) and hand them to workers through the environment.
function freePort(): number {
  const js = "const s=require('net').createServer();s.listen(0,'127.0.0.1',()=>{console.log(s.address().port);s.close()})";
  return Number(execFileSync(process.execPath, ["-e", js]).toString().trim());
}
function once(name: string, make: () => string): string {
  return (process.env[name] ??= make());
}

const MAIN_PORT = once("DD_MAIN_PORT", () => String(freePort()));
const LOCK_PORT = once("DD_LOCK_PORT", () => String(freePort()));
const MAIN_INSPECT = once("DD_MAIN_INSPECT", () => String(freePort()));
const LOCK_INSPECT = once("DD_LOCK_INSPECT", () => String(freePort()));
const MAIN_STATE = once("DD_MAIN_STATE", () => mkdtempSync(join(tmpdir(), "dualdesk-main-")));
const LOCK_STATE = once("DD_LOCK_STATE", () => mkdtempSync(join(tmpdir(), "dualdesk-lock-")));

const MAIN_URL = `http://127.0.0.1:${MAIN_PORT}`;
const LOCK_URL = `http://127.0.0.1:${LOCK_PORT}`;

const wrangler = (port: string, inspect: string, state: string, extra = "") =>
  `npx wrangler dev --ip 127.0.0.1 --port ${port} --inspector-port ${inspect} --persist-to ${state} --show-interactive-dev-session=false ${extra}`.trim();

export default defineConfig({
  testDir: "./tests",
  timeout: 45_000,
  expect: { timeout: 15_000 },
  reporter: process.env.CI ? "line" : "list",
  use: {
    ...devices["Desktop Chrome"],
    headless: true,
    launchOptions: {
      // WebRtcHideLocalIpsWithMdns: two pages on one machine; expose real host candidates
      // instead of mDNS names so ICE completes on loopback with no network or STUN server.
      // LocalNetworkAccessChecks: a page.route-fulfilled document has no known IP address
      // space, so Chromium would block its WebSocket to 127.0.0.1 (the mock host page).
      args: [
        "--disable-features=WebRtcHideLocalIpsWithMdns,LocalNetworkAccessChecks",
        "--autoplay-policy=no-user-gesture-required",
      ],
    },
    trace: "retain-on-failure",
  },
  projects: [
    {
      // Uses a raised viewer limit so the suite's join attempts do not trip F3.
      name: "viewer",
      testIgnore: /lockout\.spec\.ts/,
      use: { baseURL: MAIN_URL },
      retries: 1,
    },
    {
      // Production limit (5/min), on its own wrangler instance with fresh state, run last.
      name: "lockout",
      testMatch: /lockout\.spec\.ts/,
      use: { baseURL: LOCK_URL },
      dependencies: ["viewer"],
      retries: 0,
      fullyParallel: false,
    },
  ],
  webServer: [
    {
      command: wrangler(MAIN_PORT, MAIN_INSPECT, MAIN_STATE, "--var VIEWER_MAX_ATTEMPTS:100"),
      cwd: "../server",
      url: `${MAIN_URL}/`,
      reuseExistingServer: false,
      timeout: 120_000,
      stdout: "ignore",
      stderr: "pipe",
    },
    {
      command: wrangler(LOCK_PORT, LOCK_INSPECT, LOCK_STATE),
      cwd: "../server",
      url: `${LOCK_URL}/`,
      reuseExistingServer: false,
      timeout: 120_000,
      stdout: "ignore",
      stderr: "pipe",
    },
  ],
});
