// Eviction check: room state must survive a restart of the Durable Object.
// Starts `wrangler dev` on a fresh --persist-to dir, spends a code and leaves another open,
// restarts wrangler on the same dir (all sockets drop, all memory is lost), then checks that
// neither code can be registered again and viewers are refused. Usage: node test/restart.mjs
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const SERVER_DIR = join(dirname(fileURLToPath(import.meta.url)), "..");
let failed = 0;
const ok = (name, cond) => { console.log(`${cond ? "PASS" : "FAIL"}  ${name}`); if (!cond) failed++; };

const freePort = () => new Promise((res) => { const s = createServer(); s.listen(0, "127.0.0.1", () => { const p = s.address().port; s.close(() => res(p)); }); });

async function startWrangler(port, inspect, state) {
  const child = spawn("npx", ["wrangler", "dev", "--ip", "127.0.0.1", "--port", String(port), "--inspector-port", String(inspect),
    "--persist-to", state, "--show-interactive-dev-session=false"], { cwd: SERVER_DIR, detached: true, stdio: "ignore" });
  const exited = new Promise((r) => child.on("exit", r));
  for (let i = 0; i < 240; i++) {
    try { if ((await fetch(`http://127.0.0.1:${port}/`)).ok) return { child, exited }; } catch { /* not up yet */ }
    await new Promise((r) => setTimeout(r, 250));
  }
  throw new Error("wrangler dev did not start");
}

async function stopWrangler(w) {
  try { process.kill(-w.child.pid, "SIGTERM"); } catch { /* already gone */ }
  await Promise.race([w.exited, new Promise((r) => setTimeout(r, 10_000))]);
  try { process.kill(-w.child.pid, "SIGKILL"); } catch { /* already gone */ }
}

function open(base, path) {
  const ws = new WebSocket(base + path);
  const q = [];
  let waiter = null;
  ws.addEventListener("message", (e) => { const m = JSON.parse(e.data); waiter ? (waiter(m), (waiter = null)) : q.push(m); });
  ws.closed = new Promise((r) => ws.addEventListener("close", r));
  ws.next = (ms = 3000) => new Promise((res, rej) => {
    if (q.length) return res(q.shift());
    const t = setTimeout(() => rej(new Error("timeout")), ms);
    waiter = (m) => { clearTimeout(t); res(m); };
  });
  return new Promise((res, rej) => { ws.addEventListener("open", () => res(ws)); ws.addEventListener("error", () => rej(new Error("ws error " + path))); });
}

const state = mkdtempSync(join(tmpdir(), "dualdesk-restart-"));
const [port, inspect] = [await freePort(), await freePort()];
const base = `ws://127.0.0.1:${port}`;
const rnd = () => String(Math.floor(100000 + Math.random() * 899999));
const codes = new Set();
while (codes.size < 3) codes.add(rnd());
const [spent, unused, fresh] = [...codes];

let w;
try {
  w = await startWrangler(port, inspect, state);
  const host = await open(base, `/ws/host?code=${spent}`);
  ok("host registered", (await host.next()).type === "registered");
  const viewer = await open(base, `/ws/viewer?code=${spent}`);
  ok("viewer joined (code spent)", (await viewer.next()).type === "joined");
  const idle = await open(base, `/ws/host?code=${unused}`);
  ok("second host registered (left open, unused)", (await idle.next()).type === "registered");

  const pid = w.child.pid;
  await stopWrangler(w);
  const dropped = await Promise.race([Promise.all([host.closed, viewer.closed, idle.closed]).then(() => true), new Promise((r) => setTimeout(() => r(false), 5000))]);
  ok("stop: all sockets dropped (room memory is gone)", dropped);
  w = await startWrangler(port, inspect, state);
  ok("restart: new wrangler process on the same persist dir", w.child.pid !== pid);

  const again = await open(base, `/ws/host?code=${spent}`);
  ok("after restart: spent code cannot be re-registered", (await again.next()).reason === "code_in_use");
  const late = await open(base, `/ws/viewer?code=${spent}`);
  ok("after restart: viewer refused on spent code", (await late.next()).reason === "invalid_code");
  const again2 = await open(base, `/ws/host?code=${unused}`);
  ok("after restart: open code whose host dropped cannot be re-registered", (await again2.next()).reason === "code_in_use");
  const other = await open(base, `/ws/host?code=${fresh}`);
  ok("after restart: an unrelated fresh code still registers", (await other.next()).type === "registered");
  other.close();
} catch (e) {
  console.log("ERROR", e.message);
  failed++;
} finally {
  if (w) await stopWrangler(w);
  rmSync(state, { recursive: true, force: true });
}

console.log(failed ? `${failed} FAILED` : "ALL PASSED");
process.exit(failed ? 1 : 0);
