import type { Page } from "@playwright/test";
import { execFileSync, spawn, type ChildProcess } from "node:child_process";
import { createInterface } from "node:readline";

// The headless DualDesk app (`--stream-test`, mac/DualDesk/Streaming/StreamTestHarness.swift) as a
// child process: its stdout lines (CODE=, STATE=, STATS=, PATTERN=, CONTROL=, ...) and, with
// `--control-stdin`, live commands on stdin (`bitrate <Mbps>`, `fps <30|60>`, `preset <name>`).
// Used by quality.spec.ts; native-host.spec.ts keeps its own copy.

export type AppStats = Record<string, any>;

export class NativeApp {
  readonly lines: string[] = [];
  /** Host time (ms) at which each line in `lines` arrived. */
  readonly times: number[] = [];
  readonly stderr: string[] = [];
  private waiters: Array<{ from: number; test: (l: string) => boolean; resolve: (l: string) => void }> = [];
  readonly exited: Promise<{ code: number | null; signal: NodeJS.Signals | null }>;

  private constructor(readonly proc: ChildProcess) {
    createInterface({ input: proc.stdout! }).on("line", (line) => {
      this.lines.push(line);
      this.times.push(Date.now());
      for (const w of [...this.waiters]) {
        if (this.lines.length - 1 >= w.from && w.test(line)) {
          w.resolve(line);
          this.waiters.splice(this.waiters.indexOf(w), 1);
        }
      }
    });
    createInterface({ input: proc.stderr! }).on("line", (line) => { if (this.stderr.length < 2000) this.stderr.push(line); });
    this.exited = new Promise((resolve) => proc.on("exit", (code, signal) => resolve({ code, signal })));
  }

  static start(app: string, args: string[]): NativeApp {
    return new NativeApp(spawn(app, args, { stdio: ["pipe", "pipe", "pipe"] }));
  }

  get pid(): number { return this.proc.pid!; }
  get mark(): number { return this.lines.length; }

  send(command: string): void { this.proc.stdin!.write(command + "\n"); }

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

  /** Every STATS= line from index `from` on, with its arrival time. */
  statsSince(from: number): Array<{ t: number; s: AppStats }> {
    const out: Array<{ t: number; s: AppStats }> = [];
    for (let i = from; i < this.lines.length; i++) {
      if (this.lines[i].startsWith("STATS=")) out.push({ t: this.times[i], s: JSON.parse(this.lines[i].slice(6)) });
    }
    return out;
  }

  /** Accumulated CPU seconds of the app (ps TIME, user + system). */
  cpuSeconds(): number {
    const t = execFileSync("ps", ["-o", "time=", "-p", String(this.pid)]).toString().trim();
    return t.split(":").reduce((acc, part) => acc * 60 + Number(part), 0);
  }

  kill(): void { if (this.proc.exitCode === null && this.proc.signalCode === null) this.proc.kill("SIGKILL"); }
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

/** The viewer's inbound video stats from its latest peer connection. */
export function inboundVideo(page: Page) {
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
      bytesReceived: out.bytesReceived as number,
      frameWidth: out.frameWidth as number,
      frameHeight: out.frameHeight as number,
      qpSum: (out.qpSum ?? null) as number | null,
      decoderImplementation: out.decoderImplementation as string,
      codec: codecs[out.codecId]?.mimeType as string,
      fmtp: codecs[out.codecId]?.sdpFmtpLine as string,
    };
  });
}
