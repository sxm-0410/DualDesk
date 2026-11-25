import { DurableObject } from "cloudflare:workers";
import {
  CODE_TTL_MS, Limiter, canRelay, ipKey, isValidCode, parseHello, parseMessage, sanitizeRelay, type Hello, type Role,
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

/** One room per code. Holds at most one host and one viewer; relays signaling. */
export class Room extends DurableObject<Env> {
  private host?: WebSocket;
  private viewer?: WebSocket;
  private retired = false;
  private hello?: Hello;
  private expiry?: ReturnType<typeof setTimeout>;
  private helloTimer?: ReturnType<typeof setTimeout>;
  private relayWindow = 0;
  private relayCount = 0;

  async fetch(req: Request): Promise<Response> {
    const role = req.headers.get("x-role") as Role | null;
    if (role === "host") return this.onHost();
    if (role === "viewer") return this.onViewer();
    return new Response("bad request", { status: 400 });
  }

  private onHost(): Response {
    const [client, ws] = socketPair();
    if (this.host || this.retired) {
      send(ws, { type: "error", reason: "code_in_use" });
      ws.close(1008, "code in use");
      return new Response(null, { status: 101, webSocket: client });
    }
    this.host = ws;
    const expiresAt = Date.now() + CODE_TTL_MS;
    send(ws, { type: "registered", code: this.ctx.id.name, expiresAt });
    this.expiry = setTimeout(() => {
      if (this.retired) return;
      this.retired = true;
      send(this.host, { type: "code-expired" });
      this.host?.close(1000, "expired");
    }, CODE_TTL_MS);

    ws.addEventListener("message", (e) => this.onMessage("host", e.data));
    ws.addEventListener("close", () => this.onClose("host"));
    ws.addEventListener("error", () => this.onClose("host"));
    return new Response(null, { status: 101, webSocket: client });
  }

  private onViewer(): Response {
    const [client, ws] = socketPair();
    if (!this.host || this.retired || this.viewer) {
      send(ws, { type: "error", reason: "invalid_code" });
      ws.close(1008, "invalid code");
      return new Response(null, { status: 101, webSocket: client });
    }
    this.retired = true; // F4: code is spent the moment a viewer joins
    clearTimeout(this.expiry);
    this.viewer = ws;
    send(ws, { type: "joined" });
    this.helloTimer = setTimeout(() => {
      if (this.hello) return;
      send(this.host, { type: "code-expired" });
      this.viewer?.close(1008, "no hello");
      this.host?.close(1000, "no hello");
    }, HELLO_TIMEOUT_MS);

    ws.addEventListener("message", (e) => this.onMessage("viewer", e.data));
    ws.addEventListener("close", () => this.onClose("viewer"));
    ws.addEventListener("error", () => this.onClose("viewer"));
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
      this.retired = true;
      clearTimeout(this.expiry);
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
