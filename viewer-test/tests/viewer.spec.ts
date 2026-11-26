import { expect, test } from "@playwright/test";
import { enterCode, expectLiveVideo, openMockHost, pairLive, randomCode, registerHost } from "./helpers";

const INVALID = "That code is not valid. Check the code on your Mac.";

test("happy path: host registers, viewer joins and receives video", async ({ page, context, baseURL }) => {
  const host = await openMockHost(context, baseURL!);
  const code = randomCode();
  await registerHost(host, code);

  await page.goto("/");
  await enterCode(page, code);
  await expectLiveVideo(page);
  await expect(page.locator("#status")).toHaveText("");
  await expect(page.locator("#pair")).toBeHidden();

  const screenSize = await page.evaluate(() => ({ width: screen.width, height: screen.height, dpr: window.devicePixelRatio || 1 }));
  const joined = await host.evaluate(() => (window as any).mock.waitFor("viewer-joined"));
  expect(joined.viewer).toMatchObject(screenSize);
  expect(typeof joined.viewer.name).toBe("string");
  await expect.poll(() => host.evaluate(() => (window as any).mock.connectionState())).toBe("connected");
});

test("wrong code shows the invalid-code message and no video", async ({ page }) => {
  await page.goto("/");
  await enterCode(page, randomCode()); // no host registered this code
  await expect(page.locator("#status")).toHaveText(INVALID);
  await expect(page.locator("body")).not.toHaveClass(/\blive\b/);
  await expect(page.locator("#pair")).toBeVisible();
  await expect(page.locator("#screen")).toBeHidden();
  const v = await page.locator("#screen").evaluate((el: HTMLVideoElement) => ({ src: el.srcObject, w: el.videoWidth }));
  expect(v).toEqual({ src: null, w: 0 });
});

test("?code= only pre-fills; nothing connects until Connect is clicked", async ({ page, baseURL }) => {
  const sockets: string[] = [];
  page.on("websocket", (ws) => sockets.push(ws.url()));

  await page.goto("/?code=123456");
  await expect(page.locator("#code")).toHaveValue("123456");
  await expect(page).toHaveURL(`${baseURL}/`);
  expect(new URL(page.url()).search).toBe("");
  await page.waitForTimeout(1500); // give any eager connect a chance to show up
  expect(sockets).toEqual([]);
  await expect(page.locator("#status")).toHaveText("");

  const opened = page.waitForEvent("websocket");
  await page.locator("#go").click();
  expect(new URL((await opened).url()).pathname + new URL((await opened).url()).search).toBe("/ws/viewer?code=123456");
  expect(sockets).toHaveLength(1);
});

test("host disconnect returns the viewer to the entry screen", async ({ page, context, baseURL }) => {
  const { host } = await pairLive(context, page, baseURL!);
  await host.evaluate(() => (window as any).mock.disconnect());

  await expect(page.locator("#status")).toHaveText("The Mac stopped sharing.");
  await expect(page.locator("body")).not.toHaveClass(/\blive\b/);
  await expect(page.locator("#pair")).toBeVisible();
  await expect(page.locator("#screen")).toBeHidden();
  expect(await page.locator("#screen").evaluate((el: HTMLVideoElement) => el.srcObject)).toBeNull();
});

test("stats button toggles the overlay, which shows fps while live", async ({ page, context, baseURL }) => {
  await pairLive(context, page, baseURL!);
  const stats = page.locator("#stats");
  await expect(stats).toBeHidden();

  await page.locator("#st").click();
  await expect(page.locator("body")).toHaveClass(/\bstats\b/);
  await expect(stats).toBeVisible();
  await expect(stats).toHaveText(/^[1-9]\d* fps · \d+ kbps/, { timeout: 15_000 });

  await page.locator("#st").click();
  await expect(stats).toBeHidden();
});

test("viewer is view-only: no data channel, no getUserMedia, nothing sent", async ({ page, context, baseURL }) => {
  await page.addInitScript(() => {
    const w = window as any;
    w.__probe = { pcs: [] as RTCPeerConnection[], dataChannels: 0, getUserMedia: 0, getDisplayMedia: 0, addTrack: 0 };
    const Orig = window.RTCPeerConnection;
    const P = function (this: unknown, ...args: ConstructorParameters<typeof RTCPeerConnection>) {
      const pc = new Orig(...args);
      w.__probe.pcs.push(pc);
      return pc;
    } as unknown as typeof RTCPeerConnection;
    P.prototype = Orig.prototype;
    Object.setPrototypeOf(P, Orig);
    window.RTCPeerConnection = P;
    const proto = Orig.prototype as any;
    const wrap = (obj: any, name: string, counter: string) => {
      const f = obj[name];
      if (typeof f !== "function") return;
      obj[name] = function (this: unknown, ...a: unknown[]) { w.__probe[counter]++; return f.apply(this, a); };
    };
    wrap(proto, "createDataChannel", "dataChannels");
    wrap(proto, "addTrack", "addTrack");
    if (navigator.mediaDevices) {
      wrap(navigator.mediaDevices, "getUserMedia", "getUserMedia");
      wrap(navigator.mediaDevices, "getDisplayMedia", "getDisplayMedia");
    }
    wrap(navigator as any, "getUserMedia", "getUserMedia");
    wrap(navigator as any, "webkitGetUserMedia", "getUserMedia");
  });

  await pairLive(context, page, baseURL!);

  const r = await page.evaluate(() => {
    const p = (window as any).__probe;
    return {
      pcs: p.pcs.length,
      dataChannels: p.dataChannels,
      getUserMedia: p.getUserMedia,
      getDisplayMedia: p.getDisplayMedia,
      addTrack: p.addTrack,
      senders: p.pcs.flatMap((pc: RTCPeerConnection) => pc.getSenders().map((s) => s.track && s.track.kind)),
      transceivers: p.pcs.flatMap((pc: RTCPeerConnection) => pc.getTransceivers().map((t) => ({ kind: t.receiver.track.kind, dir: t.currentDirection }))),
      sdpSends: p.pcs.some((pc: RTCPeerConnection) => /a=(sendrecv|sendonly)/.test(pc.localDescription?.sdp ?? "")),
      sdpData: p.pcs.some((pc: RTCPeerConnection) => /m=application/.test(pc.localDescription?.sdp ?? "")),
    };
  });
  expect(r.pcs).toBe(1);
  expect(r.dataChannels).toBe(0);
  expect(r.getUserMedia).toBe(0);
  expect(r.getDisplayMedia).toBe(0);
  expect(r.addTrack).toBe(0);
  expect(r.senders.filter(Boolean)).toEqual([]); // no sender carries an audio/video track
  expect(r.transceivers).toEqual([{ kind: "video", dir: "recvonly" }]);
  expect(r.sdpSends).toBe(false);
  expect(r.sdpData).toBe(false);
});

// Full screen: standard API when present; else the <video>'s WebKit full screen (iPhone Safari);
// else the button is hidden. The APIs are stubbed so each browser shape can be simulated.
type FsShape = "standard" | "video" | "none";
async function stubFullscreen(page: import("@playwright/test").Page, shape: FsShape) {
  await page.addInitScript((shape: FsShape) => {
    const w = window as any;
    w.__fsCalls = [] as string[];
    const drop = (proto: any, names: string[]) => {
      for (const n of names) {
        for (let p = proto; p; p = Object.getPrototypeOf(p)) {
          if (Object.prototype.hasOwnProperty.call(p, n)) delete p[n];
        }
      }
    };
    // Remove every real full-screen entry point Chromium has, then add back the simulated ones.
    drop(HTMLVideoElement.prototype, ["requestFullscreen", "webkitRequestFullscreen", "webkitRequestFullScreen",
      "webkitEnterFullscreen", "webkitEnterFullScreen"]);
    if (shape === "standard") {
      (Element.prototype as any).requestFullscreen = function (this: Element) {
        w.__fsCalls.push(`requestFullscreen:${this.tagName}`);
        return Promise.resolve();
      };
    } else if (shape === "video") {
      (HTMLVideoElement.prototype as any).webkitEnterFullscreen = function (this: HTMLVideoElement) {
        w.__fsCalls.push(`webkitEnterFullscreen:${this.id}`);
      };
    }
  }, shape);
}

test("full screen: the standard API is used where it exists", async ({ page, context, baseURL }) => {
  await stubFullscreen(page, "standard");
  await pairLive(context, page, baseURL!);
  await expect(page.locator("#fs")).toBeVisible();
  await page.locator("#fs").click();
  expect(await page.evaluate(() => (window as any).__fsCalls)).toEqual(["requestFullscreen:HTML"]);
});

test("full screen: falls back to the video's webkitEnterFullscreen (iPhone Safari)", async ({ page, context, baseURL }) => {
  await stubFullscreen(page, "video");
  await pairLive(context, page, baseURL!);
  expect(await page.evaluate(() => typeof (document.documentElement as any).requestFullscreen)).toBe("undefined");
  await expect(page.locator("#fs")).toBeVisible();
  await page.locator("#fs").click();
  expect(await page.evaluate(() => (window as any).__fsCalls)).toEqual(["webkitEnterFullscreen:screen"]);
});

test("full screen: the button is hidden when no full-screen API exists", async ({ page, context, baseURL }) => {
  await stubFullscreen(page, "none");
  await pairLive(context, page, baseURL!);
  await expect(page.locator("#st")).toBeVisible();
  await expect(page.locator("#fs")).toBeHidden();
});

// After an ICE failure the viewer returns to code entry with the reason and closes its socket, so
// the Mac's session ends too; if the Mac ends it first, the reason is kept.
async function trackPeerConnections(page: import("@playwright/test").Page) {
  await page.addInitScript(() => {
    const w = window as any;
    w.__pcs = [] as RTCPeerConnection[];
    w.__forcedState = null as string | null;
    const Orig = window.RTCPeerConnection;
    const P = function (this: unknown, ...args: ConstructorParameters<typeof RTCPeerConnection>) {
      const pc = new Orig(...args);
      w.__pcs.push(pc);
      return pc;
    } as unknown as typeof RTCPeerConnection;
    P.prototype = Orig.prototype;
    Object.setPrototypeOf(P, Orig);
    window.RTCPeerConnection = P;
    const desc = Object.getOwnPropertyDescriptor(Orig.prototype, "connectionState")!;
    Object.defineProperty(Orig.prototype, "connectionState", {
      configurable: true,
      get(this: RTCPeerConnection) { return w.__forcedState ?? desc.get!.call(this); },
    });
    w.__force = (state: string) => {
      w.__forcedState = state;
      for (const pc of w.__pcs) pc.onconnectionstatechange?.(new Event("connectionstatechange"));
    };
  });
}

const CANNOT = "Cannot connect. Join the same Wi-Fi as your Mac.";

test("ICE failure on the viewer returns to code entry and ends the session", async ({ page, context, baseURL }) => {
  await trackPeerConnections(page);
  const { host } = await pairLive(context, page, baseURL!);
  const left = host.evaluate(() => (window as any).mock.waitFor("peer-left"));
  await page.evaluate(() => (window as any).__force("failed"));
  await expect(page.locator("#status")).toHaveText(CANNOT);
  await expect(page.locator("#pair")).toBeVisible();
  await expect(page.locator("body")).not.toHaveClass(/\blive\b/);
  await left; // the service told the Mac the viewer is gone
});

test("the Mac closing the session after an ICE failure keeps the Cannot connect message", async ({ page, context, baseURL }) => {
  await trackPeerConnections(page);
  const { host } = await pairLive(context, page, baseURL!);
  await page.evaluate(() => (window as any).__force("disconnected"));
  await host.evaluate(() => (window as any).mock.disconnect());
  await expect(page.locator("#status")).toHaveText(CANNOT);
  await expect(page.locator("#pair")).toBeVisible();
});
