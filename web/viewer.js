"use strict";
// DualDesk viewer: view-only WebRTC receiver. Protocol: docs/protocol.md
(function () {
  const $ = (id) => document.getElementById(id);
  const ICE = { iceServers: [{ urls: "stun:stun.cloudflare.com:3478" }] };
  const CANNOT_CONNECT = "Cannot connect. Join the same Wi-Fi as your Mac.";
  const REASONS = {
    invalid_code: "That code is not valid. Check the code on your Mac.",
    locked: "Too many wrong tries. Wait and try again.",
    bad_request: "Could not read this screen's size.",
  };

  let ws = null;
  let pc = null;
  let statsTimer = null;
  let wakeLock = null;
  let live = false;

  const setStatus = (t) => { $("status").textContent = t; };

  function connect(code) {
    teardown();
    setStatus("Connecting...");
    const proto = location.protocol === "https:" ? "wss:" : "ws:";
    ws = new WebSocket(`${proto}//${location.host}/ws/viewer?code=${encodeURIComponent(code)}`);
    ws.onmessage = (e) => {
      let m;
      try { m = JSON.parse(e.data); } catch (_) { return; }
      onSignal(m).catch(() => setStatus("Connection error."));
    };
    ws.onclose = () => { if (live) { setStatus("Disconnected. Enter a new code from your Mac."); teardown(); } };
    ws.onerror = () => setStatus("Cannot reach the pairing service.");
  }

  function send(msg) { if (ws && ws.readyState === 1) ws.send(JSON.stringify(msg)); }

  async function onSignal(m) {
    if (!m || typeof m.type !== "string") return;
    switch (m.type) {
      case "joined":
        send({ type: "hello", width: screen.width, height: screen.height, dpr: window.devicePixelRatio || 1, name: deviceName() });
        setStatus("Paired. Waiting for video...");
        break;
      case "offer": if (ws && typeof m.sdp === "string") await onOffer(m); break;
      case "candidate":
        if (pc) { try { await pc.addIceCandidate({ candidate: m.candidate, sdpMid: m.sdpMid, sdpMLineIndex: m.sdpMLineIndex }); } catch (_) { /* late candidate */ } }
        break;
      case "peer-left":
        // After an ICE failure the Mac closes the session too: keep saying why it ended.
        setStatus(pc && (pc.connectionState === "failed" || pc.connectionState === "disconnected") ? CANNOT_CONNECT : "The Mac stopped sharing.");
        teardown();
        break;
      case "error":
        setStatus(m.reason === "locked" ? `${REASONS.locked} (${m.retryAfter}s)` : (Object.prototype.hasOwnProperty.call(REASONS, m.reason) && REASONS[m.reason]) || "Connection error.");
        break;
    }
  }

  async function onOffer(m) {
    if (pc) pc.close();
    pc = new RTCPeerConnection(ICE);
    pc.ontrack = (e) => {
      $("screen").srcObject = e.streams[0] || new MediaStream([e.track]);
      document.body.classList.add("live");
      live = true;
      setStatus("");
      acquireWakeLock();
      startStats();
    };
    pc.onicecandidate = (e) => {
      if (e.candidate) send({ type: "candidate", candidate: e.candidate.candidate, sdpMid: e.candidate.sdpMid, sdpMLineIndex: e.candidate.sdpMLineIndex });
    };
    pc.onconnectionstatechange = () => {
      // Back to the code entry with the reason; closing the socket ends the session on the Mac too.
      if (pc && pc.connectionState === "failed") { setStatus(CANNOT_CONNECT); teardown(); }
    };
    await pc.setRemoteDescription({ type: "offer", sdp: m.sdp });
    const answer = await pc.createAnswer();
    await pc.setLocalDescription(answer);
    send({ type: "answer", sdp: answer.sdp });
  }

  function deviceName() {
    const ua = navigator.userAgent;
    return /Windows/.test(ua) ? "Windows" : /iPad|iPhone/.test(ua) ? "iOS" : /Android/.test(ua) ? "Android" : /Mac/.test(ua) ? "Mac" : "Browser";
  }

  async function acquireWakeLock() {
    try { if ("wakeLock" in navigator) wakeLock = await navigator.wakeLock.request("screen"); } catch (_) { /* unsupported or denied */ }
  }

  function startStats() {
    clearInterval(statsTimer);
    let last = null;
    statsTimer = setInterval(async () => {
      if (!pc) return;
      const rep = await pc.getStats();
      rep.forEach((r) => {
        if (r.type !== "inbound-rtp" || r.kind !== "video") return;
        let line = `${Math.round(r.framesPerSecond || 0)} fps`;
        if (last) line += ` · ${Math.round(((r.bytesReceived - last.bytes) * 8) / ((r.timestamp - last.ts) / 1000) / 1000)} kbps`;
        if (r.jitterBufferDelay && r.jitterBufferEmittedCount) line += ` · ${Math.round((r.jitterBufferDelay / r.jitterBufferEmittedCount) * 1000)} ms buffer`;
        $("stats").textContent = line;
        last = { bytes: r.bytesReceived, ts: r.timestamp };
      });
    }, 1000);
  }

  function teardown() {
    live = false;
    clearInterval(statsTimer);
    if (wakeLock) { wakeLock.release().catch(() => {}); wakeLock = null; }
    if (pc) { pc.close(); pc = null; }
    if (ws) { const s = ws; ws = null; s.onclose = null; s.close(); }
    $("screen").srcObject = null;
    document.body.classList.remove("live");
  }

  $("go").onclick = () => {
    const code = $("code").value.trim();
    if (!/^\d{6}$/.test(code)) return setStatus("Enter the 6-digit code.");
    connect(code);
  };
  $("code").addEventListener("keydown", (e) => { if (e.key === "Enter") $("go").click(); });
  $("code").addEventListener("input", (e) => { e.target.value = e.target.value.replace(/\D/g, "").slice(0, 6); });
  // Full screen: the standard API on the page where it exists (desktop, Android, iPad); else the
  // video element's own WebKit full screen (iPhone Safari has no element full screen); else no button.
  const video = $("screen");
  const fsStandard = typeof document.documentElement.requestFullscreen === "function";
  const fsVideo = !fsStandard && (typeof video.webkitEnterFullscreen === "function" || typeof video.webkitRequestFullscreen === "function");
  if (!fsStandard && !fsVideo) $("fs").hidden = true;
  $("fs").onclick = () => {
    try {
      if (fsStandard) {
        Promise.resolve(document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen()).catch(() => {});
      } else if (typeof video.webkitEnterFullscreen === "function") {
        video.webkitEnterFullscreen();
      } else if (typeof video.webkitRequestFullscreen === "function") {
        video.webkitRequestFullscreen();
      }
    } catch (_) { /* not allowed right now */ }
  };
  // iOS may pause the video when its native full screen ends; keep it playing.
  video.addEventListener("webkitendfullscreen", () => { if (live) video.play().catch(() => {}); });
  $("st").onclick = () => document.body.classList.toggle("stats");
  document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible" && live && !wakeLock) acquireWakeLock(); });

  // A ?code= link only pre-fills the field; the user must press Connect, so a crafted link
  // cannot silently join someone else's room. The code is then removed from the URL.
  const qp = new URLSearchParams(location.search).get("code");
  if (qp && /^\d{6}$/.test(qp)) { $("code").value = qp; history.replaceState(null, "", location.pathname); }
})();
