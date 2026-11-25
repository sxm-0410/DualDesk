import { expect, test, type Page } from "@playwright/test";
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { createInterface } from "node:readline";
import { enterCode, expectLiveVideo } from "./helpers";

// End to end against the REAL Mac app: the built DualDesk executable runs headless with
// `--stream-test` (mac/DualDesk/Streaming/StreamTestHarness.swift), registers with this run's
// `wrangler dev`, captures its synthetic 1080p60 test pattern, hardware-encodes it and streams it
// over WebRTC to the real viewer page in Chromium.
//
// Skipped unless DUALDESK_NATIVE_APP is the app's executable, e.g.
//   DUALDESK_NATIVE_APP=/tmp/dd-stream/Build/Products/Debug/DualDesk.app/Contents/MacOS/DualDesk npx playwright test
const APP = process.env.DUALDESK_NATIVE_APP;

type Stats = Record<string, any>;

/** The app process and what it prints (CODE=, STATE=, STATS=, ...). */
class NativeHost {
  readonly lines: string[] = [];
  readonly stderr: string[] = [];
  private waiters: Array<{ from: number; test: (l: string) => boolean; resolve: (l: string) => void }> = [];
  exited: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;

  private constructor(readonly proc: ChildProcess) {
    createInterface({ input: proc.stdout! }).on("line", (line) => {
      this.lines.push(line);
      for (const w of [...this.waiters]) {
        if (w.test(line)) { w.resolve(line); this.waiters.splice(this.waiters.indexOf(w), 1); }
      }
    });
    createInterface({ input: proc.stderr! }).on("line", (line) => { if (this.stderr.length < 2000) this.stderr.push(line); });
    this.exited = new Promise((resolve) => proc.on("exit", (code, signal) => resolve({ code, signal })));
  }

  static start(app: string, args: string[]): NativeHost {
    return new NativeHost(spawn(app, args, { stdio: ["ignore", "pipe", "pipe"] }));
  }

  get pid(): number { return this.proc.pid!; }
  get mark(): number { return this.lines.length; }

  /** The first line from index `from` on that passes `test`. */
  waitFor(test: (l: string) => boolean, what: string, { from = 0, timeout = 30_000 } = {}): Promise<string> {
    const hit = this.lines.slice(from).find(test);
    if (hit !== undefined) return Promise.resolve(hit);
    return new Promise((resolve, reject) => {
      const w = { from, test, resolve };
      this.waiters.push(w);
      setTimeout(() => {
        const i = this.waiters.indexOf(w);
        if (i >= 0) { this.waiters.splice(i, 1); reject(new Error(`timed out waiting for ${what}; app said:\n${this.lines.slice(-40).join("\n")}`)); }
      }, timeout);
    });
  }

  async code(notIn: string[] = [], from = 0): Promise<string> {
    const line = await this.waitFor((l) => /^CODE=\d{6}$/.test(l) && !notIn.includes(l.slice(5)), "CODE=", { from });
    return line.slice(5);
  }

  state(prefix: string, from = 0, timeout = 30_000): Promise<string> {
    return this.waitFor((l) => l.startsWith(`STATE=${prefix}`), `STATE=${prefix}`, { from, timeout });
  }

  async stats(test: (s: Stats) => boolean, what: string, from = 0): Promise<Stats> {
    const line = await this.waitFor((l) => l.startsWith("STATS=") && test(JSON.parse(l.slice(6))), what, { from });
    return JSON.parse(line.slice(6));
  }

  /** Accumulated CPU seconds of the app (ps TIME, user + system). */
  cpuSeconds(): number {
    const t = execFileSync("ps", ["-o", "time=", "-p", String(this.pid)]).toString().trim();
    return t.split(":").reduce((acc, part) => acc * 60 + Number(part), 0);
  }

  kill(): void { if (this.proc.exitCode === null && this.proc.signalCode === null) this.proc.kill("SIGKILL"); }
}

/** Keeps every RTCPeerConnection the viewer page creates, so the test can read its stats. */
async function probePeerConnections(page: Page): Promise<void> {
  await page.addInitScript(() => {
    const Orig = window.RTCPeerConnection;
    const pcs: RTCPeerConnection[] = [];
    (window as any).__pcs = pcs;
    const P = function (this: unknown, ...args: ConstructorParameters<typeof RTCPeerConnection>) {
      const pc = new Orig(...args);
      pcs.push(pc);
      return pc;
    } as unknown as typeof RTCPeerConnection;
    P.prototype = Orig.prototype;
    Object.setPrototypeOf(P, Orig);
    window.RTCPeerConnection = P;
  });
}

/** The viewer's inbound video stats from its latest peer connection. */
function inbound(page: Page) {
  return page.evaluate(async () => {
    const pcs = (window as any).__pcs as RTCPeerConnection[];
    const pc = pcs[pcs.length - 1];
    const rep = await pc.getStats();
    let out: any = null;
    const codecs: Record<string, any> = {};
    rep.forEach((r: any) => {
      if (r.type === "codec") codecs[r.id] = r;
      if (r.type === "inbound-rtp" && r.kind === "video") out = r;
    });
    if (!out) return null;
    return {
      timestamp: out.timestamp as number,
      framesDecoded: out.framesDecoded as number,
      framesDropped: (out.framesDropped ?? 0) as number,
      framesPerSecond: (out.framesPerSecond ?? 0) as number,
      bytesReceived: out.bytesReceived as number,
      frameWidth: out.frameWidth as number,
      frameHeight: out.frameHeight as number,
      decoderImplementation: out.decoderImplementation as string,
      codec: codecs[out.codecId]?.mimeType as string,
      fmtp: codecs[out.codecId]?.sdpFmtpLine as string,
      jitterBufferMs: out.jitterBufferEmittedCount ? (out.jitterBufferDelay / out.jitterBufferEmittedCount) * 1000 : null,
    };
  });
}

const videoSize = (page: Page) =>
  page.locator("#screen").evaluate((v: HTMLVideoElement) => ({ width: v.videoWidth, height: v.videoHeight }));

test.describe("native macOS host", () => {
  test.skip(!APP, "set DUALDESK_NATIVE_APP to the built DualDesk.app/Contents/MacOS/DualDesk");

  test("Mac app streams 1080p60 H.264 (VideoToolbox) to the viewer, replaces viewers, stops cleanly", async ({ browser, baseURL }, testInfo) => {
    test.setTimeout(180_000);
    const host = NativeHost.start(APP!, ["--stream-test", "--service", baseURL!, "--synthetic", "1920x1080", "--fps", "60"]);
    try {
      // 1. The app registers a code.
      await host.state("waitingForViewer");
      const code1 = await host.code();

      // 2. First viewer pairs and shows live 1920x1080 video.
      const ctx1 = await browser.newContext({ baseURL });
      const v1 = await ctx1.newPage();
      await probePeerConnections(v1);
      await v1.goto("/");
      await enterCode(v1, code1);
      await expectLiveVideo(v1);
      await expect.poll(() => videoSize(v1), { timeout: 15_000 }).toEqual({ width: 1920, height: 1080 });
      await host.state("streaming(codec=H264,fps=60");
      const t0 = await v1.locator("#screen").evaluate((v: HTMLVideoElement) => v.currentTime);
      await expect.poll(() => v1.locator("#screen").evaluate((v: HTMLVideoElement) => v.currentTime)).toBeGreaterThan(t0 + 0.5);

      // 3. The viewer's own fps stat stays above 20 for several seconds.
      await v1.locator("#st").click();
      const overlay = v1.locator("#stats");
      await expect(overlay).toHaveText(/^\d+ fps/, { timeout: 15_000 });
      await expect.poll(async () => Number((await overlay.textContent())!.split(" ")[0]), { timeout: 20_000 }).toBeGreaterThan(20);
      const overlayFps: number[] = [];
      for (let i = 0; i < 5; i++) {
        await v1.waitForTimeout(1000);
        overlayFps.push(Number((await overlay.textContent())!.split(" ")[0]));
      }
      expect(Math.min(...overlayFps), `viewer fps samples ${overlayFps}`).toBeGreaterThan(20);

      // 4. The app reports H.264 from VideoToolbox's hardware encoder.
      const appStats = await host.stats(
        (s) => s.codec === "H264" && /VideoToolbox/.test(s.encoderImplementation ?? "") && s.hardwareAccelerated === true,
        "STATS with H264 + VideoToolbox + hardwareAccelerated");
      expect(appStats.frameWidth).toBe(1920);
      expect(appStats.frameHeight).toBe(1080);

      // Measurements over 5 s: viewer fps/bitrate, app CPU.
      const a = (await inbound(v1))!;
      const cpu0 = host.cpuSeconds();
      const w0 = Date.now();
      await v1.waitForTimeout(5000);
      const b = (await inbound(v1))!;
      const cpu1 = host.cpuSeconds();
      const wall = (Date.now() - w0) / 1000;
      const seconds = (b.timestamp - a.timestamp) / 1000;
      const lastAppStats = await host.stats(() => true, "STATS", host.mark - 1).catch(() => appStats);
      const measured = {
        negotiatedCodec: b.codec,
        negotiatedFmtp: b.fmtp,
        appEncoder: lastAppStats.encoderImplementation,
        appHardwareAccelerated: lastAppStats.hardwareAccelerated,
        appSentFps: lastAppStats.framesPerSecond,
        appBitrateMbps: lastAppStats.bitrateBps / 1e6,
        appQualityLimitation: lastAppStats.qualityLimitationReason,
        viewerDecoder: b.decoderImplementation,
        viewerSize: `${b.frameWidth}x${b.frameHeight}`,
        viewerFps: Math.round(((b.framesDecoded - a.framesDecoded) / seconds) * 10) / 10,
        viewerBitrateMbps: Math.round((((b.bytesReceived - a.bytesReceived) * 8) / seconds / 1e6) * 100) / 100,
        viewerFramesDropped: b.framesDropped - a.framesDropped,
        viewerJitterBufferMs: b.jitterBufferMs && Math.round(b.jitterBufferMs),
        appCpuPercent: Math.round(((cpu1 - cpu0) / wall) * 1000) / 10,
      };
      console.log(`[native-host] ${JSON.stringify(measured)}`);
      testInfo.annotations.push({ type: "measured", description: JSON.stringify(measured) });
      expect(b.codec).toBe("video/H264");
      expect(measured.viewerFps).toBeGreaterThan(20);

      // 5. The app registered the next code as soon as viewer 1 joined. Closing viewer 1 returns the
      //    app to waiting; a second viewer pairs with the next code.
      const code2 = await host.code([code1]);
      const beforeClose = host.mark;
      await ctx1.close();
      await host.state("waitingForViewer", beforeClose);

      const ctx2 = await browser.newContext({ baseURL });
      const v2 = await ctx2.newPage();
      await v2.goto("/");
      const beforeJoin2 = host.mark;
      await enterCode(v2, code2);
      await expectLiveVideo(v2);
      await expect.poll(() => videoSize(v2), { timeout: 15_000 }).toEqual({ width: 1920, height: 1080 });
      await host.state("streaming(codec=H264", beforeJoin2);
      const code3 = await host.code([code1, code2]);

      // 6. Stopping the app (SIGTERM) ends the session cleanly: the app exits 0, the viewer is told,
      //    and the code it had registered for the next viewer is gone.
      host.proc.kill("SIGTERM");
      const exit = await host.exited;
      expect(exit, `app output:\n${host.lines.slice(-20).join("\n")}`).toEqual({ code: 0, signal: null });
      expect(host.lines).toContain("STATE=idle");
      await expect(v2.locator("#status")).toHaveText("The Mac stopped sharing.");
      await expect(v2.locator("body")).not.toHaveClass(/\blive\b/);
      await enterCode(v2, code3);
      await expect(v2.locator("#status")).toHaveText("That code is not valid. Check the code on your Mac.");
      await ctx2.close();
    } finally {
      host.kill();
      await testInfo.attach("app-stdout", { body: host.lines.join("\n"), contentType: "text/plain" });
      if (host.stderr.length) await testInfo.attach("app-stderr", { body: host.stderr.join("\n"), contentType: "text/plain" });
    }
  });
});
