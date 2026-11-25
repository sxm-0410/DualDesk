import { expect, test, type Page } from "@playwright/test";
import { enterCode, openMockHost, pairLive, randomCode, registerHost } from "./helpers";

// Runs in the "lockout" project against its own wrangler instance with production limits
// (5 viewer attempts per IP per minute) and fresh state, after every other test.
test.describe.configure({ mode: "serial" });

async function attempt(page: Page, code: string): Promise<void> {
  const opened = page.waitForEvent("websocket");
  await enterCode(page, code);
  const ws = await opened;
  if (!ws.isClosed()) await ws.waitForEvent("close");
}

test("6th viewer attempt within a minute is locked, successes included", async ({ page, context, baseURL }) => {
  // Attempt 1: a successful pairing still counts.
  const { host } = await pairLive(context, page, baseURL!);
  await host.evaluate(() => (window as any).mock.disconnect());
  await expect(page.locator("#status")).toHaveText("The Mac stopped sharing.");

  // Attempts 2-5: wrong codes are refused as invalid, not yet locked.
  for (let i = 2; i <= 5; i++) {
    await attempt(page, randomCode());
    await expect(page.locator("#status"), `attempt ${i}`).toHaveText("That code is not valid. Check the code on your Mac.");
  }

  // Attempt 6: even a valid, freshly registered code is refused with the locked message.
  const host2 = await openMockHost(context, baseURL!);
  const code = randomCode();
  await registerHost(host2, code);
  await attempt(page, code);
  await expect(page.locator("#status")).toHaveText(/^Too many wrong tries\. Wait and try again\. \(\d+s\)$/);
  await expect(page.locator("body")).not.toHaveClass(/\blive\b/);
  const hostSaw = await host2.evaluate(() => (window as any).mock.events.map((m: { type: string }) => m.type));
  expect(hostSaw).not.toContain("viewer-joined");
});
