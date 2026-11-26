// Pure, dependency-free logic so it can be unit tested in plain Node.

export const CODE_TTL_MS = 5 * 60 * 1000;
export const MAX_FAILS = 5;
export const LOCK_MS = 60 * 1000;
export const MAX_MSG_BYTES = 16 * 1024;

export function isValidCode(code: unknown): code is string {
  return typeof code === "string" && /^\d{6}$/.test(code);
}

/** Uniform 6-digit code using rejection sampling (no modulo bias). */
export function generateCode(rand: (a: Uint32Array<ArrayBuffer>) => unknown = (a) => crypto.getRandomValues(a)): string {
  const limit = 4294967296 - (4294967296 % 1000000);
  const buf = new Uint32Array(new ArrayBuffer(4));
  for (;;) {
    rand(buf);
    if (buf[0] < limit) return String(buf[0] % 1000000).padStart(6, "0");
  }
}

/**
 * Per-client attempt limiter. Every attempt counts (success or failure), so a
 * success never resets the counter and parallel attempts cannot slip past.
 * After `max` attempts in a 60 s window the client is locked for 60 s.
 */
export class Limiter {
  count = 0;
  windowStart = 0;
  lockedUntil = 0;

  constructor(public max = MAX_FAILS) {}

  /** Seconds remaining if locked, else 0. */
  retryAfter(now: number): number {
    return now < this.lockedUntil ? Math.ceil((this.lockedUntil - now) / 1000) : 0;
  }

  /** Counts one attempt. Returns seconds to wait (0 = allowed). Atomic: call once per attempt. */
  attempt(now: number): number {
    const wait = this.retryAfter(now);
    if (wait > 0) return wait;
    if (now - this.windowStart >= LOCK_MS) {
      this.count = 0;
      this.windowStart = now;
    }
    if (this.count >= this.max) {
      this.lockedUntil = now + LOCK_MS;
      return LOCK_MS / 1000;
    }
    this.count += 1;
    return 0;
  }
}

/** Limiter key for a client IP. IPv6 is keyed by /64 so one subscriber cannot rotate addresses. */
export function ipKey(ip: string | null): string | null {
  if (!ip) return null;
  if (!ip.includes(":")) return ip;
  const [head, tail = ""] = ip.split("::");
  const h = head ? head.split(":") : [];
  const t = tail ? tail.split(":") : [];
  const groups = ip.includes("::") ? [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill("0"), ...t] : h;
  return groups.slice(0, 4).map((g) => g.toLowerCase().replace(/^0+(?=.)/, "")).join(":");
}

const SDP_MAX = 12 * 1024;
const str = (v: unknown, max: number): v is string => typeof v === "string" && v.length <= max;

/** Rebuilds a relayable message with only the known fields, or null if malformed. */
export function sanitizeRelay(m: Record<string, unknown>): Record<string, unknown> | null {
  if (m.type === "offer" || m.type === "answer") return str(m.sdp, SDP_MAX) ? { type: m.type, sdp: m.sdp } : null;
  if (m.type === "candidate") {
    if (!str(m.candidate, 2048) || !str(m.sdpMid, 64) || typeof m.sdpMLineIndex !== "number") return null;
    return { type: "candidate", candidate: m.candidate, sdpMid: m.sdpMid, sdpMLineIndex: m.sdpMLineIndex };
  }
  return null;
}

export type Role = "host" | "viewer";
const RELAY_TYPES = new Set(["offer", "answer", "candidate"]);

export interface Hello {
  width: number;
  height: number;
  dpr: number;
  name: string;
}

export function parseMessage(raw: string | ArrayBuffer): Record<string, unknown> | null {
  if (typeof raw !== "string" || raw.length > MAX_MSG_BYTES || new TextEncoder().encode(raw).length > MAX_MSG_BYTES) return null;
  try {
    const v = JSON.parse(raw);
    return v && typeof v === "object" && typeof v.type === "string" ? v : null;
  } catch {
    return null;
  }
}

export function parseHello(m: Record<string, unknown>): Hello | null {
  const w = m.width, h = m.height, d = m.dpr;
  if (typeof w !== "number" || typeof h !== "number" || typeof d !== "number") return null;
  if (!(w > 0 && w <= 16384 && h > 0 && h <= 16384 && d > 0 && d <= 8)) return null;
  // Strip control and bidi-override characters; the Mac UI shows this name.
  const name = (typeof m.name === "string" ? m.name.replace(/[\p{Cc}\p{Cf}]/gu, "").slice(0, 64) : "") || "Viewer";
  return { width: Math.round(w), height: Math.round(h), dpr: d, name };
}

/** How long a retired code's record (tombstone) is kept, so a spent or expired code stays refused. */
export const RETAIN_MS = 10 * 60 * 1000;

export type RetireReason = "used" | "expired" | "host-left";

/**
 * Persisted room lifecycle (F4). `null` (no record) is a fresh code that a host may register.
 * - open: a host registered the code; one viewer may join before `expiresAt`.
 * - retired: spent, expired or abandoned; hosts and viewers are refused until `purgeAt`,
 *   then the record is deleted and the code is fresh again.
 * Invariant kept by the Room object: `open` only while the registering host socket is attached.
 * All functions are pure; they return the same object when nothing changes.
 */
export type RoomRecord =
  | { phase: "open"; expiresAt: number }
  | { phase: "retired"; reason: RetireReason; retiredAt: number; purgeAt: number };

/** A host registration: the new open record, or null if the code is open or retired. */
export function registerRoom(r: RoomRecord | null, now: number): RoomRecord | null {
  return r === null ? { phase: "open", expiresAt: now + CODE_TTL_MS } : null;
}

/** A viewer may join only an open, unexpired code. */
export function canJoinRoom(r: RoomRecord | null, now: number): boolean {
  return r?.phase === "open" && now < r.expiresAt;
}

/** Retires an open code. A retired code keeps its first reason and deadline; a fresh one stays fresh. */
export function retireRoom(r: RoomRecord | null, reason: RetireReason, now: number): RoomRecord | null {
  if (r?.phase !== "open") return r;
  return { phase: "retired", reason, retiredAt: now, purgeAt: now + RETAIN_MS };
}

/**
 * Applies due deadlines. An open code past `expiresAt` retires as expired (`expired: true`: tell
 * and close the host). A retired record past `purgeAt` is deleted (null), unless a socket of the
 * room is still attached (`live`): then deletion is deferred by another RETAIN_MS.
 */
export function advanceRoom(r: RoomRecord | null, now: number, live: boolean): { rec: RoomRecord | null; expired: boolean } {
  if (r?.phase === "open" && now >= r.expiresAt) return { rec: retireRoom(r, "expired", now), expired: true };
  if (r?.phase === "retired" && now >= r.purgeAt) return { rec: live ? { ...r, purgeAt: now + RETAIN_MS } : null, expired: false };
  return { rec: r, expired: false };
}

/**
 * State after the Room object starts (first use, eviction or restart). No sockets survive a
 * restart, so an open code has lost its host: it retires as host-left, as a host close would.
 */
export function restoreRoom(r: RoomRecord | null, now: number): RoomRecord | null {
  return advanceRoom(retireRoom(r, "host-left", now), now, false).rec;
}

/** When the room's alarm must fire next, or null when there is nothing to keep. */
export function roomAlarm(r: RoomRecord | null): number | null {
  if (r === null) return null;
  return r.phase === "open" ? r.expiresAt : r.purgeAt;
}

/** Which message types may be relayed peer to peer, and in which direction. */
export function canRelay(role: Role, type: string): boolean {
  if (!RELAY_TYPES.has(type)) return false;
  if (type === "offer") return role === "host";
  if (type === "answer") return role === "viewer";
  return true;
}
