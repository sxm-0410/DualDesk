import { spawn, type ChildProcess } from "node:child_process";
import { mkdtempSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// A private `wrangler dev` pairing service for one spec file. The service limits host
// registrations to 20 per IP per minute; a spec that pairs many viewers (each join registers the
// next code) would otherwise use up that budget for every other spec running against the shared
// instance from playwright.config.ts.

function freePort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const s = createServer();
    s.once("error", reject);
    s.listen(0, "127.0.0.1", () => {
      const port = (s.address() as { port: number }).port;
      s.close(() => resolve(port));
    });
  });
}

export class OwnService {
  private constructor(readonly url: string, private readonly proc: ChildProcess) {}

  static async start(timeoutMs = 90_000): Promise<OwnService> {
    const port = await freePort(), inspect = await freePort();
    const state = mkdtempSync(join(tmpdir(), "dualdesk-own-service-"));
    const cwd = fileURLToPath(new URL("../../server", import.meta.url));
    const proc = spawn("npx", ["wrangler", "dev", "--ip", "127.0.0.1", "--port", String(port), "--inspector-port", String(inspect),
      "--persist-to", state, "--show-interactive-dev-session=false", "--var", "VIEWER_MAX_ATTEMPTS:100"],
      { cwd, detached: true, stdio: ["ignore", "ignore", "pipe"] });
    const url = `http://127.0.0.1:${port}`;
    const service = new OwnService(url, proc);
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      try {
        if ((await fetch(`${url}/`)).ok) return service;
      } catch { /* not up yet */ }
      if (proc.exitCode !== null || Date.now() > deadline) {
        service.stop();
        throw new Error(`wrangler dev did not start on ${url}`);
      }
      await new Promise((r) => setTimeout(r, 250));
    }
  }

  /** Stops wrangler and its workerd children (the whole process group). */
  stop(): void {
    if (this.proc.pid && this.proc.exitCode === null) {
      try { process.kill(-this.proc.pid, "SIGTERM"); } catch { /* already gone */ }
    }
  }
}
