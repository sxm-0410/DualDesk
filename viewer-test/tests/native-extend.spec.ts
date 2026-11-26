import { expect, test, type Browser, type BrowserContext, type Page } from "@playwright/test";
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { createInterface } from "node:readline";
import { enterCode, expectLiveVideo } from "./helpers";
import { inboundVideo, OpenedApp, probePeerConnections, systemDisplays } from "./native-open";
import { OwnService } from "./own-service";

// Extend mode end to end on THIS Mac, with real ScreenCaptureKit capture of a real virtual display.
//
// The app runs headless with `--stream-test --extend` (mac/DualDesk/Streaming/StreamTestHarness+Extend.swift):
// the app's own AppModel + DisplayManager + StreamEngine, driven like the UI. A viewer joins in
// Chromium, the app creates "DualDesk Display" at the viewer's size, and a small helper
// (fixtures/paint-display.swift) covers THAT display, and only that display, with a known picture
// (four coloured quadrants, a 1-pixel grating, a moving bar). The viewer samples the received
// frames: seeing the picture proves the stream is the virtual display, not the built-in one.
//
// It briefly adds a real display to macOS, so it needs two opt-ins:
//   DUALDESK_NATIVE_APP=<...>/DualDesk.app/Contents/MacOS/DualDesk  (signed build with Screen Recording)
//   DUALDESK_REAL_DISPLAY=1
// The app is launched with `open` (see native-open.ts) so macOS checks Screen Recording for DualDesk
// itself. Every step is a few seconds; displays are always removed and checked at the end.
const APP = process.env.DUALDESK_NATIVE_APP;
const REAL = process.env.DUALDESK_REAL_DISPLAY === "1";
const VIRTUAL_NAME = "DualDesk Display";

type VDisplay = { id: number; x: number; y: number; w: number; h: number; pw: number; ph: number; hz: number; hiDPI: boolean };

/** `DISPLAY=id=5 origin=(1710,16) size=1920x1080pt pixels=1920x1080 @60Hz ... hiDPI=false` */
function parseDisplay(line: string): VDisplay | null {
  const m = /^DISPLAY=id=(\d+) origin=\((-?\d+),(-?\d+)\) size=(\d+)x(\d+)pt pixels=(\d+)x(\d+) @(\d+)Hz.* hiDPI=(true|false)$/.exec(line);
  if (!m) return null;
  return { id: +m[1], x: +m[2], y: +m[3], w: +m[4], h: +m[5], pw: +m[6], ph: +m[7], hz: +m[8], hiDPI: m[9] === "true" };
}

async function virtualDisplay(app: OpenedApp, what: string, test: (d: VDisplay) => boolean, from = 0, timeout = 20_000): Promise<VDisplay> {
  const line = await app.waitFor((l) => { const d = parseDisplay(l); return !!d && test(d); }, `DISPLAY= ${what}`, { from, timeout });
  return parseDisplay(line)!;
}

/** The built-in display as the app sees it (`DISPLAYS=` line): id and bounds. */
function builtIn(app: OpenedApp): { id: number; x: number; y: number; w: number; h: number } {
  const line = app.last("DISPLAYS=")!;
  const m = /(\d+)\(built-in\)@(-?\d+),(-?\d+),(\d+)x(\d+)/.exec(line)!;
  return { id: +m[1], x: +m[2], y: +m[3], w: +m[4], h: +m[5] };
}

/** The helper that paints the virtual display. */
class Painter {
  readonly lines: string[] = [];
  private constructor(readonly proc: ChildProcess) {
    createInterface({ input: proc.stdout! }).on("line", (l) => this.lines.push(l));
  }
  static start(bin: string, animate: boolean, extra: string[] = []): Painter {
    return new Painter(spawn(bin, [...(animate ? ["--animate"] : []), ...extra, "--max-seconds", "90"], { stdio: ["pipe", "pipe", "inherit"] }));
  }
  async line(prefix: string, timeout = 5000): Promise<string> {
    const deadline = Date.now() + timeout;
    for (;;) {
      const hit = this.lines.find((l) => l.startsWith(prefix));
      if (hit) return hit;
      if (Date.now() > deadline) throw new Error(`painter never said ${prefix}; said: ${this.lines.slice(-5).join(" | ")}`);
      await new Promise((r) => setTimeout(r, 50));
    }
  }
  /** Waits until the helper covers display `id` with the frame size `w`x`h` points. */
  async ready(id: number, w: number, h: number, timeout = 10_000): Promise<string> {
    const re = new RegExp(`^READY id=${id} frame=-?\\d+,-?\\d+,${w}x${h} `);
    const deadline = Date.now() + timeout;
    for (;;) {
      const hit = [...this.lines].reverse().find((l) => l.startsWith("READY") || l === "GONE");
      if (hit && re.test(hit)) return hit;
      if (Date.now() > deadline) throw new Error(`painter not ready on display ${id} ${w}x${h}; said: ${this.lines.slice(-5).join(" | ")}`);
      await new Promise((r) => setTimeout(r, 50));
    }
  }
  async stop(): Promise<void> {
    if (this.proc.exitCode !== null || this.proc.signalCode !== null) return;
    const gone = new Promise((r) => this.proc.once("exit", r));
    this.proc.stdin!.end();
    this.proc.kill("SIGTERM");
    await Promise.race([gone, new Promise((r) => setTimeout(r, 2000))]);
    if (this.proc.exitCode === null && this.proc.signalCode === null) this.proc.kill("SIGKILL");
  }
}

// What paint-display.swift draws (sRGB), and where to sample it (fractions of the frame).
const PICTURE = {
  red: { at: [0.1, 0.1], rgb: [230, 40, 40] },
  green: { at: [0.75, 0.2], rgb: [40, 190, 70] },
  blue: { at: [0.25, 0.6], rgb: [40, 70, 230] },
  yellow: { at: [0.75, 0.6], rgb: [235, 215, 30] },
} as const;
const TOLERANCE = 45; // per channel, after H.264 4:2:0 and two colour conversions

type Sample = { width: number; height: number; colors: Record<string, number[]>; grating: number };

/** Draws the next presented video frame to a canvas and reads the picture's probe points. */
function sample(page: Page): Promise<Sample> {
  return page.evaluate(async (points) => {
    const v = document.getElementById("screen") as HTMLVideoElement;
    await new Promise<void>((resolve) => {
      const t = setTimeout(resolve, 1500); // a static picture may only be re-sent twice a second
      (v as any).requestVideoFrameCallback(() => { clearTimeout(t); resolve(); });
    });
    const W = v.videoWidth, H = v.videoHeight;
    const c = document.createElement("canvas");
    c.width = W; c.height = H;
    const ctx = c.getContext("2d", { willReadFrequently: true })!;
    ctx.drawImage(v, 0, 0, W, H);
    const colors: Record<string, number[]> = {};
    for (const [name, [fx, fy]] of Object.entries(points)) {
      const d = ctx.getImageData(Math.round(fx * W) - 4, Math.round(fy * H) - 4, 9, 9).data;
      const s = [0, 0, 0];
      for (let i = 0; i < d.length; i += 4) { s[0] += d[i]; s[1] += d[i + 1]; s[2] += d[i + 2]; }
      colors[name] = s.map((x) => Math.round(x / 81));
    }
    // The 1-pixel grating (128 px, centred at 0.25, 0.20): mean luma step between neighbouring
    // columns over its middle 64x8 pixels. About 255 at 1:1; near 0 once the frame is rescaled.
    const g = ctx.getImageData(Math.round(0.25 * W) - 32, Math.round(0.2 * H) - 4, 64, 8).data;
    let steps = 0, n = 0;
    for (let y = 0; y < 8; y++) {
      for (let x = 0; x < 63; x++) {
        const i = (y * 64 + x) * 4, j = i + 4;
        const a = 0.2126 * g[i] + 0.7152 * g[i + 1] + 0.0722 * g[i + 2];
        const b = 0.2126 * g[j] + 0.7152 * g[j + 1] + 0.0722 * g[j + 2];
        steps += Math.abs(a - b); n++;
      }
    }
    return { width: W, height: H, colors, grating: Math.round(steps / n) };
  }, Object.fromEntries(Object.entries(PICTURE).map(([k, v]) => [k, v.at])));
}

function showsPicture(s: Sample): boolean {
  return Object.entries(PICTURE).every(([name, p]) => s.colors[name].every((c, i) => Math.abs(c - p.rgb[i]) <= TOLERANCE));
}

/** Polls frames until the viewer shows the helper's picture at `w`x`h`; returns it and the wait. */
async function expectPicture(page: Page, w: number, h: number, what: string, timeout = 10_000): Promise<{ s: Sample; ms: number }> {
  const t0 = Date.now();
  let last: Sample | null = null;
  while (Date.now() - t0 < timeout) {
    last = await sample(page);
    if (last.width === w && last.height === h && showsPicture(last)) return { s: last, ms: Date.now() - t0 };
  }
  throw new Error(`${what}: viewer did not show the virtual display's picture at ${w}x${h}; last frame ${JSON.stringify(last)}`);
}

async function openViewer(browser: Browser, baseURL: string, code: string, css: { width: number; height: number }, dpr = 1) {
  const ctx = await browser.newContext({ baseURL, viewport: css, screen: css, deviceScaleFactor: dpr });
  const page = await ctx.newPage();
  await probePeerConnections(page);
  await page.goto("/");
  await enterCode(page, code);
  await expectLiveVideo(page);
  return { ctx, page };
}

/** Viewer fps and bitrate, app fps and CPU over `ms`. */
async function measure(app: OpenedApp, page: Page, ms: number) {
  const a = (await inboundVideo(page))!;
  const cpu0 = app.cpuSeconds(), w0 = Date.now(), mark = app.mark;
  await page.waitForTimeout(ms);
  const b = (await inboundVideo(page))!;
  const cpu1 = app.cpuSeconds(), wall = (Date.now() - w0) / 1000;
  const secs = (b.timestamp - a.timestamp) / 1000;
  const stats = app.statsSince(mark).map((x) => x.s);
  const appFps = stats.length ? Math.round(stats.reduce((acc, s) => acc + (s.framesPerSecond ?? 0), 0) / stats.length) : null;
  return {
    viewerFps: Math.round(((b.framesDecoded - a.framesDecoded) / secs) * 10) / 10,
    viewerMbps: Math.round((((b.bytesReceived - a.bytesReceived) * 8) / secs / 1e6) * 100) / 100,
    viewerFrame: `${b.frameWidth}x${b.frameHeight}`,
    decoder: b.decoderImplementation,
    peerConnections: b.peerConnections,
    appSentFps: appFps,
    appEncoder: stats.at(-1)?.encoderImplementation,
    appFrame: stats.length ? `${stats.at(-1)!.frameWidth}x${stats.at(-1)!.frameHeight}` : null,
    appCpuPercent: Math.round(((cpu1 - cpu0) / wall) * 1000) / 10,
  };
}

const builtInOnly = () => systemDisplays().filter((d) => d.name !== VIRTUAL_NAME);
const virtualListed = () => systemDisplays().filter((d) => d.name === VIRTUAL_NAME);

test.describe("Extend on the real Mac (adds a virtual display for a few seconds)", () => {
  test.skip(!APP || !REAL, "set DUALDESK_NATIVE_APP and DUALDESK_REAL_DISPLAY=1 (adds a real display briefly)");
  test.describe.configure({ mode: "serial", retries: 0 });

  let paintBin = "";
  let baseline: ReturnType<typeof systemDisplays> = [];
  // Its own pairing service: these tests pair many viewers (each join registers the next code), which
  // would use up the shared service's 20 host registrations per minute for the specs running beside them.
  let service: OwnService | null = null;

  test.beforeAll(async () => {
    test.setTimeout(120_000);
    service = await OwnService.start();
    const dir = mkdtempSync(join(tmpdir(), "dualdesk-paint-"));
    paintBin = join(dir, "paint-display");
    const src = fileURLToPath(new URL("../fixtures/paint-display.swift", import.meta.url));
    execFileSync("swiftc", ["-O", "-o", paintBin, src], { stdio: "inherit" });
    baseline = systemDisplays();
    if (baseline.some((d) => d.name === VIRTUAL_NAME)) throw new Error("a DualDesk Display already exists; quit DualDesk first");
  });

  test.afterAll(() => service?.stop());

  test.afterEach(() => {
    // Whatever happened, the Mac is back to its own displays, arranged as before.
    expect(virtualListed(), "no DualDesk display left behind").toEqual([]);
    expect(systemDisplays()).toEqual(baseline);
  });

  test("viewer join creates the display at its size; the viewer sees THAT display 1:1 at ~60 fps; arrangement and resolution change live; leave removes, rejoin recreates, SIGTERM removes", async ({ browser }, testInfo) => {
    test.setTimeout(150_000);
    const baseURL = service!.url;
    const report: Record<string, unknown> = {};
    const app = await OpenedApp.launch(APP!, ["--stream-test", "--service", baseURL, "--extend", "--match-viewer",
      "--placement", "right", "--alignment", "center", "--fps", "60"]);
    let painter: Painter | null = null;
    const contexts: BrowserContext[] = [];
    try {
      await app.state("waitingForViewer");
      expect(app.lines, "Screen Recording is granted to this build").not.toContain("STATE=needsScreenRecordingPermission");
      const code1 = await app.code();
      await app.waitFor((l) => l === "DISPLAY=none", "DISPLAY=none");
      expect(virtualListed(), "no virtual display before a viewer joins").toEqual([]);
      const main = builtIn(app);

      // 1. A 1920x1080 viewer joins: AppModel creates a 1920x1080 display to the right of the built-in one.
      const joinedAt = Date.now();
      const { ctx: ctx1, page: v1 } = await openViewer(browser, baseURL, code1, { width: 1920, height: 1080 });
      contexts.push(ctx1);
      const d1 = await virtualDisplay(app, "1920x1080", (d) => d.pw === 1920 && d.ph === 1080);
      expect(d1).toMatchObject({ w: 1920, h: 1080, hz: 60, hiDPI: false, x: main.x + main.w, y: main.y + Math.floor((main.h - 1080) / 2) });
      await app.waitFor((l) => l === `SOURCE=display(${d1.id})`, "engine on the virtual display");
      const listed = virtualListed();
      expect(listed.map((d) => [d.id, d.pixels]), "system_profiler lists it").toEqual([[d1.id, "1920 x 1080"]]);
      expect(listed[0].main, "the built-in display stays the main display").toBe(false);
      expect(app.last("DISPLAYS=")).toMatch(new RegExp(`^DISPLAYS=2 .*${d1.id}\\(virtual\\)`));

      // 2. The helper paints the virtual display; the viewer shows that picture, 1:1, in full detail.
      painter = Painter.start(paintBin, true);
      await painter.ready(d1.id, 1920, 1080);
      const first = await expectPicture(v1, 1920, 1080, "after join");
      report.joinToPictureMs = Date.now() - joinedAt;
      report.firstPicture = first.s;
      expect(first.s.grating, "1-pixel columns survive: the frame is 1:1 with the display").toBeGreaterThan(100);

      // 3. Smoothness and cost with the moving bar: ~60 fps, hardware H.264, low CPU.
      await v1.waitForTimeout(1500);
      const perf = await measure(app, v1, 4000);
      report.extend1080 = perf;
      expect(perf.viewerFrame).toBe("1920x1080");
      expect(perf.viewerFps, JSON.stringify(perf)).toBeGreaterThan(50);
      expect(perf.appEncoder).toMatch(/VideoToolbox/);

      // 4. Arrangement changes apply live; the stream follows without re-pairing.
      await app.control("placement left");
      await app.control("alignment start");
      const left = await virtualDisplay(app, "left/start", (d) => d.id === d1.id && d.x === main.x - 1920 && d.y === main.y);
      await painter.ready(left.id, 1920, 1080);
      await expectPicture(v1, 1920, 1080, "left/start");
      await app.control("placement above");
      await app.control("alignment end");
      await virtualDisplay(app, "above/end", (d) => d.x === main.x + main.w - 1920 && d.y === main.y - 1080);
      await expectPicture(v1, 1920, 1080, "above/end");
      await app.control("placement right");
      await app.control("alignment center");

      // 5. Resolution changes apply live: the display changes mode and capture restarts at the new size.
      let t = Date.now();
      await app.control("size 1600x900");
      const d900 = await virtualDisplay(app, "1600x900", (d) => d.pw === 1600 && d.ph === 900);
      await painter.ready(d900.id, 1600, 900);
      const p900 = await expectPicture(v1, 1600, 900, "1600x900");
      report.resize1600x900 = { sameDisplayId: d900.id === d1.id, msToPicture: Date.now() - t, grating: p900.s.grating };
      expect(p900.s.grating).toBeGreaterThan(100);

      t = Date.now();
      await app.control("hidpi on");
      const dHi = await virtualDisplay(app, "1600x900 HiDPI", (d) => d.w === 1600 && d.pw === 3200 && d.hiDPI);
      await painter.ready(dHi.id, 1600, 900);
      // 3200x1800 pixels fitted into the viewer's 1920x1080: 1920x1080, scaled (no longer 1:1).
      const pHi = await expectPicture(v1, 1920, 1080, "HiDPI");
      report.hiDPI = { display: `${dHi.w}x${dHi.h}pt ${dHi.pw}x${dHi.ph}px`, frame: `${pHi.s.width}x${pHi.s.height}`, msToPicture: Date.now() - t, grating: pHi.s.grating };

      await app.control("hidpi off");
      await app.control("size match");
      const back = await virtualDisplay(app, "back to 1920x1080", (d) => d.pw === 1920 && d.ph === 1080 && !d.hiDPI);
      await painter.ready(back.id, 1920, 1080);
      await expectPicture(v1, 1920, 1080, "back to match");
      expect((await inboundVideo(v1))!.peerConnections, "never re-paired").toBe(1);

      // 6. Nothing moving on the virtual display: the last frame keeps coming (idle re-send), never black.
      await painter.stop();
      painter = Painter.start(paintBin, false);
      await painter.ready(back.id, 1920, 1080);
      await expectPicture(v1, 1920, 1080, "static");
      await v1.waitForTimeout(1500);
      const idle = await measure(app, v1, 3000);
      report.static = idle;
      expect(idle.viewerFps, "idle re-send keeps frames coming").toBeGreaterThan(1);
      const stillPicture = await expectPicture(v1, 1920, 1080, "static, later", 3000);
      expect(stillPicture.s.grating).toBeGreaterThan(100);

      // 7. The viewer leaves: the virtual display goes, only the built-in display is left, and a
      //    window that was on it is moved onto the built-in display by macOS (F12).
      const code2 = await app.code([code1]);
      await painter.stop(); // the full-screen picture must never fall back onto the built-in display
      painter = Painter.start(paintBin, false, ["--probe-window"]); // a small ordinary window instead
      await painter.ready(back.id, 1920, 1080);
      let mark = app.mark;
      const leftAt = Date.now();
      await ctx1.close();
      await app.state("waitingForViewer", mark);
      await app.waitFor((l) => l === "DISPLAY=none", "DISPLAY=none after leave", { from: mark });
      report.leaveToRemovedMs = Date.now() - leftAt;
      await app.waitFor((l) => /^DISPLAYS=1 /.test(l), "built-in only", { from: mark });
      expect(virtualListed()).toEqual([]);
      expect(builtInOnly()).toEqual(baseline);
      const moved = await painter.line("MOVED");
      report.windowAfterRemoval = moved;
      const mb = /bounds=(-?\d+),(-?\d+),(\d+)x(\d+) onScreen=(.*)$/.exec(moved)!;
      expect(mb[5]).not.toBe(VIRTUAL_NAME);
      expect(+mb[1] >= main.x && +mb[2] >= main.y && +mb[1] + +mb[3] <= main.x + main.w && +mb[2] + +mb[4] <= main.y + main.h,
        `window moved inside the built-in display: ${moved}`).toBe(true);
      await painter.stop();
      painter = null;

      // 8. A viewer joins again: the display is created again (report whether its ID changed).
      mark = app.mark;
      const { ctx: ctx2, page: v2 } = await openViewer(browser, baseURL, code2, { width: 1920, height: 1080 });
      contexts.push(ctx2);
      const d2 = await virtualDisplay(app, "re-created", (d) => d.pw === 1920 && d.ph === 1080, mark);
      report.recreatedDisplayId = { before: d1.id, after: d2.id };
      painter = Painter.start(paintBin, true);
      await painter.ready(d2.id, 1920, 1080);
      await expectPicture(v2, 1920, 1080, "after rejoin");

      // 9. SIGTERM: the display is removed at once, the viewer is told, the app exits 0.
      await painter.stop();
      painter = null;
      mark = app.mark;
      app.signal("SIGTERM");
      expect(await app.waitForExit(8000), "app exits after SIGTERM").toBe(true);
      expect(app.lines.slice(mark)).toContain("EXIT=0");
      expect(virtualListed(), "SIGTERM removed the display").toEqual([]);
      await expect(v2.locator("#status")).toHaveText("The Mac stopped sharing.");
    } finally {
      await painter?.stop();
      for (const c of contexts) await c.close().catch(() => {});
      await app.close();
      report.captureStarts = app.lines.filter((l) => l.startsWith("CAPTURE=")).map((l) => l.slice(8));
      console.log(`[native-extend] ${JSON.stringify(report)}`);
      testInfo.annotations.push({ type: "measured", description: JSON.stringify(report) });
      writeFileSync(testInfo.outputPath("app-stdout.txt"), app.lines.join("\n"));
    }
  });

  test("Mirror <-> Extend while connected, a second viewer replaces the first, other viewer sizes are clamped, SIGKILL removes the display", async ({ browser }, testInfo) => {
    test.setTimeout(150_000);
    const baseURL = service!.url;
    const report: Record<string, unknown> = {};
    const app = await OpenedApp.launch(APP!, ["--stream-test", "--service", baseURL, "--extend"]);
    let painter: Painter | null = null;
    const contexts: BrowserContext[] = [];
    try {
      await app.state("waitingForViewer");
      const code1 = await app.code();
      await app.waitFor((l) => l.startsWith("DISPLAYS="), "DISPLAYS=");
      const main = builtIn(app);
      const { ctx: ctxA, page: vA } = await openViewer(browser, baseURL, code1, { width: 1920, height: 1080 });
      contexts.push(ctxA);
      const d1 = await virtualDisplay(app, "1920x1080", (d) => d.pw === 1920 && d.ph === 1080);
      painter = Painter.start(paintBin, true);
      await painter.ready(d1.id, 1920, 1080);
      await expectPicture(vA, 1920, 1080, "extend");

      // 1. Extend -> Mirror: the virtual display goes, the viewer gets the built-in display (fitted to
      //    1920x1080) about a second later, on the same connection.
      await painter.stop();
      painter = null;
      let t = Date.now();
      await app.control("mode mirror");
      await app.waitFor((l) => l === `SOURCE=display(${main.id})`, "engine on the built-in display");
      expect(virtualListed()).toEqual([]);
      // The built-in display's native pixels fitted into 1920x1080 (its aspect, so not 1920 wide).
      await expect.poll(async () => { const s = await sample(vA); return s.width !== 1920 && s.height === 1080; },
        { timeout: 10_000 }).toBe(true);
      report.extendToMirrorMs = Date.now() - t;
      const mirrorSample = await sample(vA);
      report.mirrorFrame = `${mirrorSample.width}x${mirrorSample.height}`;
      expect(showsPicture(mirrorSample), "Mirror shows the built-in display, not the virtual one").toBe(false);

      // 2. Mirror -> Extend: a display is created again and streamed.
      t = Date.now();
      const beforeExtend = app.mark;
      await app.control("mode extend");
      const d2 = await virtualDisplay(app, "extend again", (d) => d.pw === 1920 && d.ph === 1080, beforeExtend);
      painter = Painter.start(paintBin, true);
      await painter.ready(d2.id, 1920, 1080);
      await expectPicture(vA, 1920, 1080, "extend again");
      report.mirrorToExtendMs = Date.now() - t;
      expect((await inboundVideo(vA))!.peerConnections, "mode switches never re-pair").toBe(1);

      // 3. A second viewer (1366x768) pairs with the next code and replaces the first (F10): the one
      //    display is resized for it.
      const sizes: Record<string, unknown> = {};
      const usedCodes = [code1];
      let prevPage = vA;
      let prevDisplay = d2;
      const viewers: Array<{ name: string; css: { width: number; height: number }; dpr: number; display: [number, number]; frame: [number, number] }> = [
        { name: "1366x768", css: { width: 1366, height: 768 }, dpr: 1, display: [1366, 768], frame: [1366, 768] },
        // A 2560x1600 Retina screen (1280x800 CSS at dpr 2): the display is capped at 1440 high.
        { name: "2560x1600 dpr2", css: { width: 1280, height: 800 }, dpr: 2, display: [2304, 1440], frame: [2304, 1440] },
        // A portrait phone: clamped to 1280x1440 (the display range), captured to fit 1170x2532.
        { name: "390x844 dpr3", css: { width: 390, height: 844 }, dpr: 3, display: [1280, 1440], frame: [1170, 1316] },
      ];
      for (const v of viewers) {
        const code = await app.code(usedCodes);
        usedCodes.push(code);
        if (painter) { await painter.stop(); painter = null; }
        const mark = app.mark;
        const { ctx, page } = await openViewer(browser, baseURL, code, v.css, v.dpr);
        contexts.push(ctx);
        await expect(prevPage.locator("#status")).toHaveText("The Mac stopped sharing.");
        const d = await virtualDisplay(app, v.name, (x) => x.pw === v.display[0] && x.ph === v.display[1], mark);
        const plan = await app.waitFor((l) => l.startsWith("PLAN="), "PLAN=", { from: mark });
        expect(virtualListed().length, "still exactly one virtual display").toBe(1);
        painter = Painter.start(paintBin, true);
        await painter.ready(d.id, v.display[0], v.display[1]);
        const p = await expectPicture(page, v.frame[0], v.frame[1], v.name);
        sizes[v.name] = { display: `${d.pw}x${d.ph}`, id: d.id, frame: `${p.s.width}x${p.s.height}`, grating: p.s.grating, plan };
        expect(d.id, "a replacing viewer resizes the display; it is not removed and re-created").toBe(prevDisplay.id);
        prevPage = page;
        prevDisplay = d;
      }
      report.viewers = sizes;

      // 4. "Disconnect viewer" (stop + start): the display goes at once, pairing goes on with a new code.
      await painter?.stop();
      painter = null;
      let mark = app.mark;
      await app.control("disconnect");
      await app.waitFor((l) => l === "DISPLAY=none", "DISPLAY=none after disconnect", { from: mark });
      expect(virtualListed()).toEqual([]);
      await expect(prevPage.locator("#status")).toHaveText("The Mac stopped sharing.");
      const fresh = await app.code(usedCodes, mark);
      mark = app.mark;
      const { ctx: ctxZ, page: vZ } = await openViewer(browser, baseURL, fresh, { width: 1920, height: 1080 });
      contexts.push(ctxZ);
      const dZ = await virtualDisplay(app, "after disconnect", (d) => d.pw === 1920 && d.ph === 1080, mark);
      painter = Painter.start(paintBin, true);
      await painter.ready(dZ.id, 1920, 1080);
      await expectPicture(vZ, 1920, 1080, "after disconnect");

      // 5. SIGKILL: no code runs, the window server removes the display when the process dies.
      await painter?.stop();
      painter = null;
      app.signal("SIGKILL");
      expect(await app.waitForExit(5000)).toBe(true);
      await expect.poll(() => virtualListed().length, { timeout: 5000 }).toBe(0);
    } finally {
      await painter?.stop();
      for (const c of contexts) await c.close().catch(() => {});
      await app.close();
      report.captureStarts = app.lines.filter((l) => l.startsWith("CAPTURE=")).map((l) => l.slice(8));
      console.log(`[native-extend] ${JSON.stringify(report)}`);
      testInfo.annotations.push({ type: "measured", description: JSON.stringify(report) });
      writeFileSync(testInfo.outputPath("app-stdout.txt"), app.lines.join("\n"));
    }
  });
});
