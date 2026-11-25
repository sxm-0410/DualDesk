import { expect, type BrowserContext, type Page } from "@playwright/test";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const MOCK_HOST_HTML = readFileSync(fileURLToPath(new URL("../fixtures/mock-host.html", import.meta.url)), "utf8");
export const MOCK_HOST_PATH = "/__mock-host.html";

let seq = 0;
/** A 6-digit code unlikely to collide between parallel workers. */
export function randomCode(): string {
  const n = (Math.floor(Math.random() * 900_000) + seq++ * 7919 + process.pid) % 900_000;
  return String(100_000 + n);
}

/**
 * Opens the mock Mac host as a second page in the same test. The fixture is served by
 * page.route at a path on the pairing service's origin so its WebSocket Origin matches.
 */
export async function openMockHost(context: BrowserContext, baseURL: string): Promise<Page> {
  const host = await context.newPage();
  await host.route(`${baseURL}${MOCK_HOST_PATH}`, (route) =>
    route.fulfill({ status: 200, contentType: "text/html; charset=utf-8", body: MOCK_HOST_HTML }),
  );
  await host.goto(MOCK_HOST_PATH);
  await host.waitForFunction(() => typeof (window as any).mock === "object");
  return host;
}

/** Registers `code` on the mock host; asserts the service accepted it. */
export async function registerHost(host: Page, code: string): Promise<void> {
  const first = await host.evaluate((c) => (window as any).mock.register(c), code);
  expect(first).toMatchObject({ type: "registered", code });
}

export async function enterCode(viewer: Page, code: string): Promise<void> {
  await viewer.locator("#code").fill(code);
  await viewer.locator("#go").click();
}

/** Waits until the viewer is showing decoded, advancing video. */
export async function expectLiveVideo(viewer: Page): Promise<void> {
  await expect(viewer.locator("body")).toHaveClass(/\blive\b/);
  await expect
    .poll(() => viewer.locator("#screen").evaluate((v: HTMLVideoElement) => v.videoWidth), { timeout: 20_000 })
    .toBeGreaterThan(0);
  const t0 = await viewer.locator("#screen").evaluate((v: HTMLVideoElement) => v.currentTime);
  await expect
    .poll(() => viewer.locator("#screen").evaluate((v: HTMLVideoElement) => v.currentTime), { timeout: 10_000 })
    .toBeGreaterThan(t0);
}

/** Host registers, viewer connects with the code, video becomes live. */
export async function pairLive(context: BrowserContext, viewer: Page, baseURL: string): Promise<{ host: Page; code: string }> {
  const host = await openMockHost(context, baseURL);
  const code = randomCode();
  await registerHost(host, code);
  await viewer.goto("/");
  await enterCode(viewer, code);
  await expectLiveVideo(viewer);
  return { host, code };
}
