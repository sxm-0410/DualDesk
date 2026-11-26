import type { Page } from "@playwright/test";
import { appendFileSync, closeSync, mkdtempSync, openSync, readSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { join } from "node:path";

// The headless DualDesk app (`--stream-test`) launched through LaunchServices (`open -n`) instead
// of as a child process. Needed for REAL capture: macOS checks Screen Recording for the
// "responsible" app, which is DualDesk itself only when LaunchServices starts it (a child of the
// test runner is checked as the terminal / IDE that runs the tests). Consequences:
//   - stdout goes to a file (`open --stdout`), read here by polling;
//   - live commands go through `--control-file` (lines appended to a file), not stdin;
//   - the PID comes from the app's own `PID=` line; signals are sent with process.kill(pid).
// Used by native-extend.spec.ts.

export type AppStats = Record<string, any>;

export class OpenedApp {
  readonly lines: string[] = [];
  readonly times: number[] = [];
  private waiters: Array<{ from: number; test: (l: string) => boolean; resolve: (l: string) => void }> = [];
  private offset = 0;
  private partial = "";
  private readonly poller: NodeJS.Timeout;
  pid = 0;

  private constructor(readonly dir: string, readonly outFile: string, readonly errFile: string, readonly controlFile: string) {
    this.poller = setInterval(() => this.poll(), 25);
  }

  /** `executable` is DualDesk.app/Contents/MacOS/DualDesk (as in DUALDESK_NATIVE_APP). */
  static async launch(executable: string, args: string[]): Promise<OpenedApp> {
    const bundle = executable.replace(/\/Contents\/MacOS\/[^/]+$/, "");
    const dir = mkdtempSync(join(tmpdir(), "dualdesk-open-"));
    const out = join(dir, "stdout.txt"), err = join(dir, "stderr.txt"), ctl = join(dir, "control.txt");
    writeFileSync(out, "");
    writeFileSync(err, "");
    writeFileSync(ctl, "");
    const app = new OpenedApp(dir, out, err, ctl);
    execFileSync("open", ["-n", bundle, "--stdout", out, "--stderr", err, "--args", ...args, "--control-file", ctl]);
    const pidLine = await app.waitFor((l) => /^PID=\d+$/.test(l), "PID=", { timeout: 15_000 });
    app.pid = Number(pidLine.slice(4));
    return app;
  }

  private poll(): void {
    let fd: number;
    try { fd = openSync(this.outFile, "r"); } catch { return; }
    try {
      const buf = Buffer.alloc(1 << 16);
      for (;;) {
        const n = readSync(fd, buf, 0, buf.length, this.offset);
        if (n <= 0) break;
        this.offset += n;
        this.partial += buf.subarray(0, n).toString("utf8");
      }
    } finally {
      closeSync(fd);
    }
    let nl: number;
    while ((nl = this.partial.indexOf("\n")) >= 0) {
      const line = this.partial.slice(0, nl);
      this.partial = this.partial.slice(nl + 1);
      this.lines.push(line);
      this.times.push(Date.now());
      for (const w of [...this.waiters]) {
        if (this.lines.length - 1 >= w.from && w.test(line)) {
          w.resolve(line);
          this.waiters.splice(this.waiters.indexOf(w), 1);
        }
      }
    }
  }

  get mark(): number { return this.lines.length; }

  waitFor(test: (l: string) => boolean, what: string, { from = 0, timeout = 30_000 } = {}): Promise<string> {
    const hit = this.lines.slice(from).find(test);
    if (hit !== undefined) return Promise.resolve(hit);
    return new Promise((resolve, reject) => {
      const w = { from, test, resolve };
      this.waiters.push(w);
      setTimeout(() => {
        const i = this.waiters.indexOf(w);
        if (i >= 0) {
          this.waiters.splice(i, 1);
          reject(new Error(`timed out waiting for ${what}; app said:\n${this.lines.slice(-40).join("\n")}`));
        }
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

  /** The latest line starting with `prefix` (or undefined). */
  last(prefix: string): string | undefined {
    for (let i = this.lines.length - 1; i >= 0; i--) if (this.lines[i].startsWith(prefix)) return this.lines[i];
    return undefined;
  }

  statsSince(from: number): Array<{ t: number; s: AppStats }> {
    const out: Array<{ t: number; s: AppStats }> = [];
    for (let i = from; i < this.lines.length; i++) {
      if (this.lines[i].startsWith("STATS=")) out.push({ t: this.times[i], s: JSON.parse(this.lines[i].slice(6)) });
    }
    return out;
  }

  /** Appends a control line and waits until the app has fully applied it (`CONTROL=ok(<line>)`). */
  async control(line: string, timeout = 20_000): Promise<string> {
    const from = this.mark;
    appendFileSync(this.controlFile, line + "\n");
    const reply = await this.waitFor((l) => l.startsWith(`CONTROL=ok(${line})`) || l.startsWith(`CONTROL=error(${line})`),
      `CONTROL for "${line}"`, { from, timeout });
    if (reply.startsWith("CONTROL=error")) throw new Error(`app rejected control line "${line}"`);
    return reply;
  }

  alive(): boolean {
    if (!this.pid) return false;
    try { process.kill(this.pid, 0); return true; } catch { return false; }
  }

  signal(sig: NodeJS.Signals): void { if (this.alive()) process.kill(this.pid, sig); }

  async waitForExit(timeout = 10_000): Promise<boolean> {
    const deadline = Date.now() + timeout;
    while (this.alive()) {
      if (Date.now() > deadline) return false;
      await new Promise((r) => setTimeout(r, 50));
    }
    this.poll();
    return true;
  }

  /** Accumulated CPU seconds of the app (ps TIME, user + system). */
  cpuSeconds(): number {
    const t = execFileSync("ps", ["-o", "time=", "-p", String(this.pid)]).toString().trim();
    return t.split(":").reduce((acc, part) => acc * 60 + Number(part), 0);
  }

  /** SIGTERM, then SIGKILL if it does not go; stops reading. Safe to call twice. */
  async close(): Promise<void> {
    if (this.alive()) {
      this.signal("SIGTERM");
      if (!(await this.waitForExit(6_000))) this.signal("SIGKILL");
      await this.waitForExit(3_000);
    }
    this.poll();
    clearInterval(this.poller);
  }
}

/** Keeps every RTCPeerConnection the viewer page creates, so a test can read its stats. */
export async function probePeerConnections(page: Page): Promise<void> {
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

/** The viewer's inbound video counters from its latest peer connection. */
export function inboundVideo(page: Page) {
  return page.evaluate(async () => {
    const pcs = (window as any).__pcs as RTCPeerConnection[];
    const pc = pcs[pcs.length - 1];
    const rep = await pc.getStats();
    let out: any = null;
    rep.forEach((r: any) => { if (r.type === "inbound-rtp" && r.kind === "video") out = r; });
    if (!out) return null;
    return {
      peerConnections: pcs.length,
      timestamp: out.timestamp as number,
      framesDecoded: out.framesDecoded as number,
      bytesReceived: out.bytesReceived as number,
      frameWidth: out.frameWidth as number,
      frameHeight: out.frameHeight as number,
      decoderImplementation: out.decoderImplementation as string,
    };
  });
}

/** One display as `system_profiler SPDisplaysDataType` lists it (independent of the app's process). */
/** `id` is the CGDirectDisplayID (system_profiler prints it in hex). */
export type SystemDisplay = { name: string; id: number; pixels: string; resolution: string; main: boolean };

export function systemDisplays(): SystemDisplay[] {
  const json = JSON.parse(execFileSync("system_profiler", ["SPDisplaysDataType", "-json"]).toString());
  const out: SystemDisplay[] = [];
  for (const gpu of json.SPDisplaysDataType ?? []) {
    for (const d of gpu.spdisplays_ndrvs ?? []) {
      out.push({
        name: d._name, id: parseInt(String(d._spdisplays_displayID ?? "0"), 16), pixels: d._spdisplays_pixels ?? "",
        resolution: d._spdisplays_resolution ?? "", main: d.spdisplays_main === "spdisplays_yes",
      });
    }
  }
  return out;
}
