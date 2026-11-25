// Fake DualDesk viewer for the Mac pairing integration test (modelled on server/test/e2e.mjs).
// Usage: node fake-viewer.mjs <baseUrl> <code> [width] [height] [name]
//   baseUrl: http(s):// or ws(s):// root of the service, e.g. http://localhost:8799
// Script: join -> hello -> wait offer -> answer ("answer-for:" + offer.sdp) -> candidate (viewer->host)
//   -> wait candidate (host->viewer) -> close (host sees peer-left) -> exit 0.
// Prints one JSON line per step on stdout; exits 1 on any timeout or unexpected message.
const [, , rawBase, code, width = "1366", height = "768", name = "fake-viewer"] = process.argv;
if (!rawBase || !code) {
  console.error("usage: node fake-viewer.mjs <baseUrl> <code> [width] [height] [name]");
  process.exit(2);
}
const base = rawBase.replace(/^http/, "ws").replace(/\/+$/, "");
const log = (o) => console.log(JSON.stringify(o));
const fail = (why) => { log({ step: "fail", why }); process.exit(1); };

const ws = new WebSocket(`${base}/ws/viewer?code=${encodeURIComponent(code)}`);
const q = [];
let waiter = null;
ws.addEventListener("message", (e) => {
  let m;
  try { m = JSON.parse(e.data); } catch { return; }
  waiter ? (waiter(m), (waiter = null)) : q.push(m);
});
ws.addEventListener("error", () => fail("socket error"));
const next = (ms = 10000) => new Promise((res, rej) => {
  if (q.length) return res(q.shift());
  const t = setTimeout(() => rej(new Error("timeout")), ms);
  waiter = (m) => { clearTimeout(t); res(m); };
});
const expect = async (type) => {
  const m = await next().catch(() => fail(`timeout waiting for ${type}`));
  if (m.type !== type) fail(`expected ${type}, got ${JSON.stringify(m)}`);
  log({ step: "received", msg: m });
  return m;
};

await new Promise((r) => ws.addEventListener("open", r));
await expect("joined");
ws.send(JSON.stringify({ type: "hello", width: Number(width), height: Number(height), dpr: 2, name }));
log({ step: "sent", type: "hello" });

const offer = await expect("offer");
ws.send(JSON.stringify({ type: "answer", sdp: `answer-for:${offer.sdp}` }));
ws.send(JSON.stringify({ type: "candidate", candidate: `viewer-candidate:${code}`, sdpMid: "0", sdpMLineIndex: 0 }));
log({ step: "sent", type: "answer+candidate" });

await expect("candidate");
const closed = new Promise((r) => ws.addEventListener("close", r));
ws.close(1000, "done");
await closed;
log({ step: "done" });
process.exit(0);
