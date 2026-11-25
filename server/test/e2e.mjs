// End-to-end check against `wrangler dev` (npm run dev). Usage: node test/e2e.mjs [baseWsUrl]
const BASE = process.argv[2] ?? "ws://localhost:8787";
let failed = 0;
const ok = (name, cond) => { console.log(`${cond ? "PASS" : "FAIL"}  ${name}`); if (!cond) failed++; };

function open(path) {
  const ws = new WebSocket(BASE + path);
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

const code = String(Math.floor(100000 + Math.random() * 899999));

// Happy path
const host = await open(`/ws/host?code=${code}`);
const reg = await host.next();
ok("host registered", reg.type === "registered" && reg.code === code);

const dup = await open(`/ws/host?code=${code}`);
ok("duplicate host code rejected", (await dup.next()).reason === "code_in_use");

const viewer = await open(`/ws/viewer?code=${code}`);
ok("viewer joined", (await viewer.next()).type === "joined");
viewer.send(JSON.stringify({ type: "hello", width: 1920, height: 1080, dpr: 1, name: "t" }));
const vj = await host.next();
ok("host got viewer-joined with size", vj.type === "viewer-joined" && vj.viewer.width === 1920);

host.send(JSON.stringify({ type: "offer", sdp: "x" }));
ok("offer relayed host->viewer", (await viewer.next()).type === "offer");
viewer.send(JSON.stringify({ type: "answer", sdp: "y" }));
ok("answer relayed viewer->host", (await host.next()).type === "answer");
viewer.send(JSON.stringify({ type: "offer", sdp: "evil" }));
host.send(JSON.stringify({ type: "candidate", candidate: "c", sdpMid: "0", sdpMLineIndex: 0 }));
const c = await viewer.next();
ok("viewer cannot inject offer; candidate flows", c.type === "candidate");

// F4: spent code
const late = await open(`/ws/viewer?code=${code}`);
ok("spent code rejected", (await late.next()).reason === "invalid_code");

viewer.close();
ok("host told peer-left", (await host.next()).type === "peer-left");
host.close();

// F3: every viewer attempt counts. Used so far: viewer(1) + late(1). Three more, then locked.
for (let i = 0; i < 3; i++) { const w = await open(`/ws/viewer?code=000000`); await w.next(); }
const locked = await open(`/ws/viewer?code=000002`);
const lm = await locked.next();
ok("locked after 5 attempts", lm.reason === "locked" && lm.retryAfter > 0);

console.log(failed ? `${failed} FAILED` : "ALL PASSED");
process.exit(failed ? 1 : 0);
