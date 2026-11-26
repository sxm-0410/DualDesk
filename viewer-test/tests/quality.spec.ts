import { expect, test, type Browser } from "@playwright/test";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { enterCode, expectLiveVideo } from "./helpers";
import { inboundVideo, NativeApp, probePeerConnections, type AppStats } from "./native-app";
import { installQualityProbe } from "./quality-probe";

// Picture quality of the REAL Mac app, measured in the real viewer page (Chromium).
//
// The app runs headless (`--stream-test`) with its deterministic text pattern
// (`--synthetic 1920x1080 --pattern text`, mac/DualDesk/Streaming/TextTestPattern.swift) and writes
// the pattern's planes to a temp dir. The viewer's screen is 1920x1080 CSS px at dpr 1, so the
// frame is shown 1:1. For each configuration (bitrate cap and fps, changed between sessions over
// the app's stdin) a fresh viewer pairs, the test waits for the bandwidth estimate to ramp, then
// draws received frames to a canvas, reads each frame's index from its barcode, rebuilds the exact
// reference frame and computes PSNR / SSIM / text-region error (see quality-probe.ts).
//
// Skipped unless DUALDESK_NATIVE_APP is the app's executable. Optional:
//   DUALDESK_QUALITY_CONFIGS="4@60,8@60,12@60,20@60,25@60,25@30"  (Mbps@fps)
//   DUALDESK_QUALITY_OUT=/path/results.json                        (machine-readable results)
// Prints one `[quality] {...}` line per configuration and a summary table.
const APP = process.env.DUALDESK_NATIVE_APP;
const CONFIGS = (process.env.DUALDESK_QUALITY_CONFIGS ?? "4@60,8@60,12@60,20@60,25@60,25@30")
  .split(",").map((c) => c.trim()).filter(Boolean)
  .map((c) => { const [m, f] = c.split("@"); return { mbps: Number(m), fps: Number(f ?? 60) }; });
const SAMPLES = 16;
const VIEWER = { viewport: { width: 1920, height: 1080 }, screen: { width: 1920, height: 1080 }, deviceScaleFactor: 1 };

type Metric = { psnr: number; ssim: number; mae: number; bad: number };
const mean = (xs: number[]) => xs.reduce((a, b) => a + b, 0) / Math.max(1, xs.length);
const r1 = (x: number) => Math.round(x * 10) / 10;
const r3 = (x: number) => Math.round(x * 1000) / 1000;
function avgMetric(ms: Metric[]): Metric {
  return { psnr: r1(mean(ms.map((m) => m.psnr))), ssim: r3(mean(ms.map((m) => m.ssim))), mae: r1(mean(ms.map((m) => m.mae))), bad: r1(mean(ms.map((m) => m.bad))) };
}

async function measure(browser: Browser, baseURL: string, host: NativeApp, dump: string, mbps: number, fps: number, used: string[]) {
  const before = host.mark;
  host.send(`fps ${fps}`);
  host.send(`bitrate ${mbps}`);
  await host.waitFor((l) => l === `CONTROL=bitrateMbps=${mbps},fps=${fps}`, "CONTROL=", { from: before });
  const code = await host.code(used);
  used.push(code);

  const ctx = await browser.newContext({ baseURL, ...VIEWER });
  for (const name of ["layout.json", "static.y", "strip.y"]) {
    await ctx.route(`**/__quality/${name}`, (route) =>
      route.fulfill({ status: 200, contentType: name.endsWith(".json") ? "application/json" : "application/octet-stream", body: readFileSync(join(dump, name)) }));
  }
  const page = await ctx.newPage();
  await probePeerConnections(page);
  await page.goto("/");
  const join0 = Date.now();
  const markJoin = host.mark;
  await enterCode(page, code);
  await expectLiveVideo(page);
  await host.state("streaming(codec=", markJoin);
  await page.evaluate(installQualityProbe);
  const checks = await page.evaluate(() => (window as any).__quality.load("/__quality/"));

  // Ramp: STATS every 0.25 s from the moment the peer connection is up.
  const cap = mbps * 1e6;
  const firstStats = await host.waitFor((l) => l.startsWith("STATS="), "first STATS", { from: markJoin });
  const tConnected = host.times[host.lines.indexOf(firstStats, markJoin)];

  // Early picture: what the viewer sees during the first 5 s of a session.
  const early: any[] = [];
  while (Date.now() < tConnected + 5000) {
    const s = await page.evaluate(() => (window as any).__quality.sample());
    if (s && !s.mismatch) early.push(s);
    await page.waitForTimeout(100);
  }
  let rampS: number | null = null;
  const deadline = Date.now() + 20_000;
  while (Date.now() < deadline) {
    const hit = host.statsSince(markJoin).find((x) => (x.s.targetBitrateBps ?? 0) >= 0.9 * cap);
    if (hit) { rampS = (hit.t - tConnected) / 1000; break; }
    await page.waitForTimeout(250);
  }
  // Settle: at least 6 s of streaming before measuring.
  const settle = tConnected + 6000 - Date.now();
  if (settle > 0) await page.waitForTimeout(settle);

  const markMeasure = host.mark;
  const a = (await inboundVideo(page))!;
  const cpu0 = host.cpuSeconds();
  const w0 = Date.now();
  const samples: any[] = [];
  let unreadable = 0;
  while (samples.length < SAMPLES && Date.now() - w0 < 30_000) {
    const s = await page.evaluate(() => (window as any).__quality.sample());
    if (s && s.mismatch) throw new Error(`video is ${s.mismatch}, expected 1:1`);
    if (s) samples.push(s); else unreadable++;
    await page.waitForTimeout(150);
  }
  const b = (await inboundVideo(page))!;
  const cpu1 = host.cpuSeconds();
  const wall = (Date.now() - w0) / 1000;
  const seconds = (b.timestamp - a.timestamp) / 1000;
  const app: AppStats[] = host.statsSince(markMeasure).map((x) => x.s);
  const appMean = (k: string) => r1(mean(app.map((s) => s[k]).filter((v) => typeof v === "number")));

  const result = {
    config: `${mbps} Mbps @ ${fps} fps`,
    mbps, fps,
    frames: samples.length, unreadable,
    full: avgMetric(samples.map((s) => s.full)),
    static: avgMetric(samples.map((s) => s.static)),
    scroll: avgMetric(samples.map((s) => s.scroll)),
    churn: avgMetric(samples.map((s) => s.churn)),
    worstStaticPsnr: r1(Math.min(...samples.map((s) => s.static.psnr))),
    earlyFrames: early.length,
    earlyStatic: early.length ? avgMetric(early.map((s) => s.static)) : null,
    earlyFull: early.length ? avgMetric(early.map((s) => s.full)) : null,
    rampToTargetS: rampS,
    // Encoder target / bandwidth estimate (Mbps) every 0.5 s from connection, first 10 s.
    rampSeries: host.statsSince(markJoin).filter((_, i) => i % 2 === 0).slice(0, 20)
      .map((x) => [r1((x.t - tConnected) / 1000), r1((x.s.targetBitrateBps ?? 0) / 1e6), r1((x.s.availableOutgoingBitrateBps ?? 0) / 1e6),
        r1((x.s.bitrateBps ?? 0) / 1e6), x.s.nackCount ?? 0, x.s.pliCount ?? 0, x.s.keyFramesEncoded ?? 0]),
    joinToConnectedS: r1((tConnected - join0) / 1000),
    appBitrateMbps: r1(appMean("bitrateBps") / 1e6),
    appTargetMbps: r1(appMean("targetBitrateBps") / 1e6),
    appSentFps: appMean("framesPerSecond"),
    appAverageQp: appMean("averageQp"),
    appQualityLimitation: [...new Set(app.map((s) => s.qualityLimitationReason))].join("/"),
    appCpuPercent: r1(((cpu1 - cpu0) / wall) * 100),
    negotiatedFmtp: b.fmtp,
    bitstreamProfileLevelId: app.at(-1)?.bitstreamProfileLevelId ?? null,
    encoder: app.at(-1)?.encoderImplementation,
    hardwareAccelerated: app.at(-1)?.hardwareAccelerated,
    viewerDecoder: b.decoderImplementation,
    viewerSize: `${b.frameWidth}x${b.frameHeight}`,
    viewerFps: r1((b.framesDecoded - a.framesDecoded) / seconds),
    viewerBitrateMbps: r1(((b.bytesReceived - a.bytesReceived) * 8) / seconds / 1e6),
    viewerFramesDropped: b.framesDropped - a.framesDropped,
    calibration: samples[0]?.calibration,
    probeMs: Math.round(mean(samples.map((s) => s.ms))),
  };

  const beforeClose = host.mark;
  await ctx.close();
  await host.state("waitingForViewer", beforeClose);
  return { result, checks, codec: b.codec };
}

test.describe("picture quality (native macOS host)", () => {
  test.skip(!APP, "set DUALDESK_NATIVE_APP to the built DualDesk.app/Contents/MacOS/DualDesk");

  test("text pattern at 1:1: PSNR / SSIM / text error per bitrate", async ({ browser, baseURL }, testInfo) => {
    test.setTimeout(60_000 + CONFIGS.length * 75_000);
    const dump = mkdtempSync(join(tmpdir(), "dualdesk-quality-"));
    const host = NativeApp.start(APP!, [
      "--stream-test", "--service", baseURL!, "--synthetic", "1920x1080", "--fps", "60",
      "--pattern", "text", "--pattern-dump", dump, "--control-stdin", "--stats-interval", "0.25",
    ]);
    const results: any[] = [];
    try {
      const patternLine = await host.waitFor((l) => l.startsWith("PATTERN=text"), "PATTERN=");
      const sums = Object.fromEntries(patternLine.split(" ").slice(1).map((kv) => kv.split("=")));
      expect(sums.size).toBe("1920x1080");
      await host.state("waitingForViewer");
      const used: string[] = [];

      for (const { mbps, fps } of CONFIGS) {
        const { result, checks, codec } = await measure(browser, baseURL!, host, dump, mbps, fps, used);
        // The page's rebuild of the pattern is bit-exact with what the app streams.
        expect(checks).toEqual({ checksum1: sums.checksum1, checksum4321: sums.checksum4321 });
        expect(codec).toBe("video/H264");
        expect(result.viewerSize).toBe("1920x1080");
        expect(result.frames, `readable frames (unreadable ${result.unreadable})`).toBeGreaterThanOrEqual(SAMPLES / 2);
        for (const k of ["full", "static", "scroll", "churn"] as const) {
          expect(Number.isFinite(result[k].psnr)).toBe(true);
          expect(result[k].ssim).toBeGreaterThan(0);
        }
        console.log(`[quality] ${JSON.stringify(result)}`);
        results.push(result);
      }

      // Sanity floors only: the numbers themselves are the evidence (see the printed table).
      const best = results.reduce((x, y) => (y.mbps > x.mbps ? y : x));
      expect(best.static.psnr).toBeGreaterThan(25);
      expect(best.static.ssim).toBeGreaterThan(0.8);

      const header = "config            | full PSNR/SSIM | static PSNR/SSIM/MAE/bad% | scroll PSNR/SSIM/MAE/bad% | churn PSNR | first 5 s static PSNR/bad% | QP   | Mbps sent | ramp s | fps  | CPU%";
      const rows = results.map((r) =>
        `${r.config.padEnd(17)} | ${r.full.psnr} / ${r.full.ssim} | ${r.static.psnr} / ${r.static.ssim} / ${r.static.mae} / ${r.static.bad} | ` +
        `${r.scroll.psnr} / ${r.scroll.ssim} / ${r.scroll.mae} / ${r.scroll.bad} | ${r.churn.psnr} | ${r.earlyStatic?.psnr} / ${r.earlyStatic?.bad} | ` +
        `${r.appAverageQp} | ${r.appBitrateMbps} | ${r.rampToTargetS} | ${r.viewerFps} | ${r.appCpuPercent}`);
      console.log(["[quality] summary", header, ...rows, `profile: negotiated ${results[0].negotiatedFmtp}; bitstream ${results[0].bitstreamProfileLevelId}`].join("\n"));
      testInfo.annotations.push({ type: "quality", description: JSON.stringify(results) });
      if (process.env.DUALDESK_QUALITY_OUT) writeFileSync(process.env.DUALDESK_QUALITY_OUT, JSON.stringify(results, null, 2));

      host.proc.kill("SIGTERM");
      expect(await host.exited).toEqual({ code: 0, signal: null });
    } finally {
      host.kill();
      await testInfo.attach("app-stdout", { body: host.lines.join("\n"), contentType: "text/plain" });
      if (host.stderr.length) await testInfo.attach("app-stderr", { body: host.stderr.join("\n"), contentType: "text/plain" });
      if (results.length) await testInfo.attach("quality.json", { body: JSON.stringify(results, null, 2), contentType: "application/json" });
    }
  });

  // CaptureGeometry.captureSize (mac/DualDesk/Streaming/StreamModels.swift, unit tested in
  // StreamPolicyTests): a display's native pixels fitted into the viewer's pixel box
  // (CSS screen x dpr), never upscaled, even, at most 2560x1440. `--fit-viewer` makes the synthetic
  // source a 3024x1964 "display" (a 14" MacBook Pro's panel) sized exactly like a real one.
  test("capture geometry: a 3024x1964 display is encoded at the viewer's pixel size", async ({ browser, baseURL }, testInfo) => {
    test.setTimeout(120_000);
    const host = NativeApp.start(APP!, ["--stream-test", "--service", baseURL!, "--synthetic", "3024x1964", "--fit-viewer", "--fps", "60"]);
    const cases = [
      // 1920x1080 CSS at dpr 1: box 1920x1080, height-limited: 3024 * 1080 / 1964 = 1662.9 -> 1662.
      { screen: { width: 1920, height: 1080 }, dpr: 1, expected: { width: 1662, height: 1080 } },
      // 1280x800 CSS at dpr 2: box 2560x1600, so the 1440-row cap decides: 3024 * 1440 / 1964 -> 2216.
      { screen: { width: 1280, height: 800 }, dpr: 2, expected: { width: 2216, height: 1440 } },
    ];
    const measured: any[] = [];
    try {
      await host.state("waitingForViewer");
      const used: string[] = [];
      for (const c of cases) {
        const code = await host.code(used);
        used.push(code);
        const ctx = await browser.newContext({ baseURL, viewport: c.screen, screen: c.screen, deviceScaleFactor: c.dpr });
        const page = await ctx.newPage();
        await page.goto("/");
        const mark = host.mark;
        await enterCode(page, code);
        await expectLiveVideo(page);
        const size = () => page.locator("#screen").evaluate((v: HTMLVideoElement) => ({ width: v.videoWidth, height: v.videoHeight }));
        await expect.poll(size, { timeout: 15_000 }).toEqual(c.expected);
        const line = await host.waitFor((l) => l.startsWith("STATS=") && JSON.parse(l.slice(6)).frameWidth > 0, "STATS with a frame size", { from: mark });
        const s = JSON.parse(line.slice(6));
        expect({ width: s.frameWidth, height: s.frameHeight }).toEqual(c.expected);
        measured.push({ viewer: `${c.screen.width}x${c.screen.height}@${c.dpr}`, encoded: `${s.frameWidth}x${s.frameHeight}`, shown: await size() });
        const beforeClose = host.mark;
        await ctx.close();
        await host.state("waitingForViewer", beforeClose);
      }
      console.log(`[geometry] ${JSON.stringify(measured)}`);
      host.proc.kill("SIGTERM");
      expect(await host.exited).toEqual({ code: 0, signal: null });
    } finally {
      host.kill();
      await testInfo.attach("app-stdout", { body: host.lines.join("\n"), contentType: "text/plain" });
    }
  });
});
