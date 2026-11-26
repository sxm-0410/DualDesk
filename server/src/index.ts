import { DurableObject } from "cloudflare:workers";
import {
  Limiter, advanceRoom, canJoinRoom, canRelay, ipKey, isValidCode, parseHello, parseMessage, registerRoom, restoreRoom,
  retireRoom, roomAlarm, sanitizeRelay, type Hello, type RetireReason, type Role, type RoomRecord,
} from "./logic";

const VIEWER_MAX_ATTEMPTS = 5; // F3
const HOST_MAX_ATTEMPTS = 20;
const RELAY_MAX_MSGS = 200; // per room per 10 s
const RELAY_WINDOW_MS = 10_000;

interface Env {
  ROOM: DurableObjectNamespace<Room>;
  LIMITER: DurableObjectNamespace<IpLimiter>;
  ASSETS: Fetcher;
  /** Optional override, for local test runs only (`wrangler dev --var VIEWER_MAX_ATTEMPTS:100`). Unset in production. */
  VIEWER_MAX_ATTEMPTS?: string;
}

function viewerMaxAttempts(env: Env): number {
  const n = Number(env.VIEWER_MAX_ATTEMPTS);
  return Number.isInteger(n) && n > 0 ? n : VIEWER_MAX_ATTEMPTS;
}

const HELLO_TIMEOUT_MS = 10_000;

function send(ws: WebSocket | undefined, msg: object): void {
  try { ws?.send(JSON.stringify(msg)); } catch { /* socket already closed */ }
}

function socketPair(): [client: WebSocket, server: WebSocket] {
  const p = new WebSocketPair();
  const server = p[1];
  server.accept();
  return [p[0], server];
}

function rejectSocket(msg: object): Response {
  const [client, server] = socketPair();
  send(server, msg);
  server.close(1008, "rejected");
  return new Response(null, { status: 101, webSocket: client });
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    const isHost = url.pathname === "/ws/host";
    const isViewer = url.pathname === "/ws/viewer";
    if (!isHost && !isViewer) return env.ASSETS.fetch(req);
    if (req.headers.get("Upgrade") !== "websocket") return new Response("Expected WebSocket", { status: 426 });

    // Browsers send Origin on WebSocket upgrades; refuse other sites driving a victim's browser.
    const origin = req.headers.get("Origin");
    if (origin && origin !== url.origin) return new Response("Forbidden", { status: 403 });

    const key = ipKey(req.headers.get("CF-Connecting-IP"));
    if (!key) return new Response("Bad request", { status: 400 });

    const code = url.searchParams.get("code");
    // One atomic, counted attempt per request, for both endpoints. Hosts get a wider budget
    // (a Mac registers a fresh code per pairing) but cannot probe codes at scale.
    const limiter = env.LIMITER.get(env.LIMITER.idFromName(`${isHost ? "h" : "v"}:${key}`));
    const wait = await limiter.attempt(isHost ? HOST_MAX_ATTEMPTS : viewerMaxAttempts(env));
    if (wait > 0) return rejectSocket({ type: "error", reason: "locked", retryAfter: wait });

    if (!isValidCode(code)) return rejectSocket({ type: "error", reason: isHost ? "bad_code" : "invalid_code" });
    const room = env.ROOM.get(env.ROOM.idFromName(code));
    return room.fetch(new Request(req.url, { headers: { Upgrade: "websocket", "x-role": isHost ? "host" : "viewer" } }));
  },
} satisfies ExportedHandler<Env>;

/**
 * One room per code. Holds at most one host and one viewer; relays signaling.
 * The code's lifecycle (open, retired, deadlines) is persisted with an alarm, so a spent or
 * expired code stays refused after eviction or restart until its tombstone is purged.
 */
export class Room extends DurableObject<Env> {
  private host?: WebSocket;
  private viewer?: WebSocket;
  private rec: RoomRecord | null = null;
  private hello?: Hello;
  // A timer, not the alarm: it only matters while both sockets are open, and sockets do not
  // survive a restart (the code is already retired as used by then).
  private helloTimer?: ReturnType<typeof setTimeout>;
  private relayWindow = 0;
  private relayCount = 0;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.blockConcurrencyWhile(async () => {
      const stored = (await ctx.storage.get<RoomRecord>("room")) ?? null;
      this.rec = restoreRoom(stored, Date.now());
      if (this.rec !== stored) await this.save();
    });
  }

  async fetch(req: Request): Promise<Response> {
    await this.advance();
    const role = req.headers.get("x-role") as Role | null;
    if (role === "host") return this.onHost();
    if (role === "viewer") return this.onViewer();
    return new Response("bad request", { status: 400 });
  }

  /** Fires at the code's expiry or at the tombstone's purge time. */
  async alarm(): Promise<void> {
    if (!(await this.advance())) await this.save(); // re-arms the deadline if this alarm fired early
  }

  /** Persists the record and its next deadline; deletes everything once there is no record. */
  private async save(): Promise<void> {
    const s = this.ctx.storage;
    const at = roomAlarm(this.rec);
    if (this.rec === null || at === null) {
      await s.deleteAlarm();
      await s.deleteAll();
      return;
    }
    await s.put("room", this.rec);
    await s.setAlarm(at);
  }

  /** Applies due deadlines (expiry, purge) to the record. Returns whether it changed (and was saved). */
  private async advance(): Promise<boolean> {
    const { rec, expired } = advanceRoom(this.rec, Date.now(), !!(this.host || this.viewer));
    if (rec === this.rec) return false;
    this.rec = rec;
    if (expired) {
      send(this.host, { type: "code-expired" });
      this.host?.close(1000, "expired");
    }
    await this.save();
    return true;
  }

  private retire(reason: RetireReason): boolean {
    const rec = retireRoom(this.rec, reason, Date.now());
    if (rec === this.rec) return false;
    this.rec = rec;
    return true;
  }

  private async onHost(): Promise<Response> {
    const [client, ws] = socketPair();
    const rec = this.host ? null : registerRoom(this.rec, Date.now());
    if (!rec || rec.phase !== "open") {
      send(ws, { type: "error", reason: "code_in_use" });
      ws.close(1008, "code in use");
      return new Response(null, { status: 101, webSocket: client });
    }
    this.rec = rec;
    this.host = ws;
    ws.addEventListener("message", (e) => this.onMessage("host", e.data));
    ws.addEventListener("close", () => this.onClose("host"));
    ws.addEventListener("error", () => this.onClose("host"));
    await this.save(); // arms the expiry alarm at expiresAt
    send(ws, { type: "registered", code: this.ctx.id.name, expiresAt: rec.expiresAt });
    return new Response(null, { status: 101, webSocket: client });
  }

  private async onViewer(): Promise<Response> {
    const [client, ws] = socketPair();
    if (!this.host || this.viewer || !canJoinRoom(this.rec, Date.now())) {
      send(ws, { type: "error", reason: "invalid_code" });
      ws.close(1008, "invalid code");
      return new Response(null, { status: 101, webSocket: client });
    }
    this.retire("used"); // F4: code is spent the moment a viewer joins
    this.viewer = ws;
    this.helloTimer = setTimeout(() => {
      if (this.hello) return;
      send(this.host, { type: "code-expired" });
      this.viewer?.close(1008, "no hello");
      this.host?.close(1000, "no hello");
    }, HELLO_TIMEOUT_MS);

    ws.addEventListener("message", (e) => this.onMessage("viewer", e.data));
    ws.addEventListener("close", () => this.onClose("viewer"));
    ws.addEventListener("error", () => this.onClose("viewer"));
    await this.save(); // replaces the expiry alarm with the tombstone purge
    send(ws, { type: "joined" });
    return new Response(null, { status: 101, webSocket: client });
  }

  private onMessage(role: Role, data: string | ArrayBuffer): void {
    const m = parseMessage(data);
    if (!m) return;
    const type = m.type as string;

    if (role === "viewer" && !this.hello) {
      if (type !== "hello") return;
      const h = parseHello(m);
      if (!h) return send(this.viewer, { type: "error", reason: "bad_request" });
      this.hello = h;
      clearTimeout(this.helloTimer);
      send(this.host, { type: "viewer-joined", viewer: h });
      return;
    }
    if (!this.hello || !canRelay(role, type)) return;
    const now = Date.now();
    if (now - this.relayWindow >= RELAY_WINDOW_MS) { this.relayWindow = now; this.relayCount = 0; }
    if (++this.relayCount > RELAY_MAX_MSGS) {
      this.host?.close(1008, "rate limit");
      this.viewer?.close(1008, "rate limit");
      return;
    }
    const clean = sanitizeRelay(m);
    if (clean) send(role === "host" ? this.viewer : this.host, clean);
  }

  private onClose(role: Role): void {
    if (role === "host" && this.host) {
      this.host = undefined;
      if (this.retire("host-left")) void this.save();
      clearTimeout(this.helloTimer);
      send(this.viewer, { type: "peer-left" });
      this.viewer?.close(1000, "host left");
    } else if (role === "viewer" && this.viewer) {
      this.viewer = undefined;
      if (this.hello) send(this.host, { type: "peer-left" });
      else send(this.host, { type: "code-expired" });
    }
  }
}

/** Per-IP attempt limiter (F3). State is persisted so a lock survives eviction. */
export class IpLimiter extends DurableObject<Env> {
  /** Counts one attempt atomically (DO calls are serialized). Returns seconds to wait, 0 if allowed. */
  async attempt(max: number): Promise<number> {
    const l = new Limiter(max);
    Object.assign(l, (await this.ctx.storage.get<Partial<Limiter>>("l")) ?? {});
    const wait = l.attempt(Date.now());
    await this.ctx.storage.put("l", { count: l.count, windowStart: l.windowStart, lockedUntil: l.lockedUntil });
    return wait;
  }
}
