import { describe, expect, it } from "vitest";
import {
  CODE_TTL_MS, Limiter, LOCK_MS, RETAIN_MS, advanceRoom, canJoinRoom, canRelay, generateCode, ipKey, isValidCode, parseHello,
  parseMessage, registerRoom, restoreRoom, retireRoom, roomAlarm, sanitizeRelay, type RoomRecord,
} from "../src/logic";

describe("code", () => {
  it("generates 6 digits, zero padded", () => {
    expect(generateCode((a) => ((a[0] = 42), a))).toBe("000042");
    for (let i = 0; i < 200; i++) expect(isValidCode(generateCode())).toBe(true);
  });
  it("rejects biased values", () => {
    const seq = [4294967295, 7];
    expect(generateCode((a) => ((a[0] = seq.shift()!), a))).toBe("000007");
  });
  it("validates format", () => {
    expect(isValidCode("123456")).toBe(true);
    for (const bad of ["12345", "1234567", "12a456", "", null, 123456]) expect(isValidCode(bad)).toBe(false);
  });
});

describe("limiter (F3)", () => {
  it("allows 5 attempts then locks for 60s, then recovers", () => {
    const l = new Limiter();
    for (let i = 0; i < 5; i++) expect(l.attempt(1000)).toBe(0);
    expect(l.attempt(1000)).toBe(60);
    expect(l.retryAfter(1000 + LOCK_MS - 1)).toBe(1);
    expect(l.attempt(1000 + LOCK_MS)).toBe(0);
  });
  it("successes count too, so self-pairing cannot reset the budget", () => {
    const l = new Limiter();
    for (let i = 0; i < 5; i++) l.attempt(0);
    expect(l.attempt(1)).toBeGreaterThan(0);
  });
  it("counter decays after the window", () => {
    const l = new Limiter();
    for (let i = 0; i < 4; i++) l.attempt(0);
    for (let i = 0; i < 5; i++) expect(l.attempt(LOCK_MS + 1)).toBe(0);
  });
  it("host limiter uses its own max", () => {
    const l = new Limiter(20);
    for (let i = 0; i < 20; i++) expect(l.attempt(0)).toBe(0);
    expect(l.attempt(0)).toBeGreaterThan(0);
  });
});

describe("ipKey", () => {
  it("keeps IPv4, buckets IPv6 by /64, rejects missing", () => {
    expect(ipKey("1.2.3.4")).toBe("1.2.3.4");
    expect(ipKey("2001:db8:1:2:aaaa::1")).toBe(ipKey("2001:0db8:0001:0002:bbbb:cccc:dddd:eeee"));
    expect(ipKey("2001:db8::1")).toBe("2001:db8:0:0");
    expect(ipKey(null)).toBeNull();
  });
});

describe("sanitizeRelay", () => {
  it("rebuilds known fields only", () => {
    expect(sanitizeRelay({ type: "offer", sdp: "v=0", extra: "x" })).toEqual({ type: "offer", sdp: "v=0" });
    expect(sanitizeRelay({ type: "candidate", candidate: "c", sdpMid: "0", sdpMLineIndex: 0, evil: 1 })).toEqual({ type: "candidate", candidate: "c", sdpMid: "0", sdpMLineIndex: 0 });
  });
  it("rejects malformed or oversized", () => {
    expect(sanitizeRelay({ type: "offer", sdp: 5 })).toBeNull();
    expect(sanitizeRelay({ type: "offer", sdp: "x".repeat(13000) })).toBeNull();
    expect(sanitizeRelay({ type: "candidate", candidate: "c" })).toBeNull();
  });
});

describe("messages", () => {
  it("parses valid and drops invalid", () => {
    expect(parseMessage('{"type":"offer"}')).toEqual({ type: "offer" });
    expect(parseMessage("nope")).toBeNull();
    expect(parseMessage('{"x":1}')).toBeNull();
    expect(parseMessage("x".repeat(20000))).toBeNull();
    expect(parseMessage(new ArrayBuffer(4))).toBeNull();
  });
  it("validates hello", () => {
    expect(parseHello({ type: "hello", width: 1920, height: 1080, dpr: 1, name: "Win" })).toEqual({ width: 1920, height: 1080, dpr: 1, name: "Win" });
    expect(parseHello({ type: "hello", width: -1, height: 1080, dpr: 1 })).toBeNull();
    expect(parseHello({ type: "hello", width: 1920, height: 1080 })).toBeNull();
    expect(parseHello({ type: "hello", width: 1, height: 1, dpr: 1, name: "a\u202Eb\u0007" })?.name).toBe("ab");
  });
  it("relays only allowed types per direction", () => {
    expect(canRelay("host", "offer")).toBe(true);
    expect(canRelay("viewer", "offer")).toBe(false);
    expect(canRelay("viewer", "answer")).toBe(true);
    expect(canRelay("host", "answer")).toBe(false);
    expect(canRelay("host", "candidate") && canRelay("viewer", "candidate")).toBe(true);
    expect(canRelay("host", "hello")).toBe(false);
  });
});

describe("room lifecycle (F4, persisted)", () => {
  const T = 1_000_000;
  const open = registerRoom(null, T)!;

  it("a fresh code registers once and expires 5 min later", () => {
    expect(open).toEqual({ phase: "open", expiresAt: T + CODE_TTL_MS });
    expect(roomAlarm(open)).toBe(T + CODE_TTL_MS);
    expect(registerRoom(open, T + 1)).toBeNull(); // code_in_use
    expect(canJoinRoom(null, T)).toBe(false);
    expect(canJoinRoom(open, T + CODE_TTL_MS - 1)).toBe(true);
    expect(canJoinRoom(open, T + CODE_TTL_MS)).toBe(false);
  });

  it("is spent the moment a viewer joins, and the tombstone refuses everyone for 10 min", () => {
    const used = retireRoom(open, "used", T + 5)!;
    expect(used).toEqual({ phase: "retired", reason: "used", retiredAt: T + 5, purgeAt: T + 5 + RETAIN_MS });
    expect(roomAlarm(used)).toBe(T + 5 + RETAIN_MS); // replaces the expiry deadline
    expect(canJoinRoom(used, T + 6)).toBe(false);
    expect(registerRoom(used, T + 6)).toBeNull();
    expect(advanceRoom(used, T + CODE_TTL_MS, false)).toEqual({ rec: used, expired: false }); // no expiry after use
    expect(advanceRoom(used, T + 5 + RETAIN_MS - 1, false).rec).toBe(used);
  });

  it("keeps the first retirement reason and deadline", () => {
    const used = retireRoom(open, "used", T)!;
    expect(retireRoom(used, "host-left", T + 1000)).toBe(used);
    expect(retireRoom(null, "host-left", T)).toBeNull();
  });

  it("expires an unused code at its deadline (alarm), then refuses it", () => {
    expect(advanceRoom(open, T + CODE_TTL_MS - 1, true)).toEqual({ rec: open, expired: false });
    const { rec, expired } = advanceRoom(open, T + CODE_TTL_MS, true);
    expect(expired).toBe(true);
    expect(rec).toEqual({ phase: "retired", reason: "expired", retiredAt: T + CODE_TTL_MS, purgeAt: T + CODE_TTL_MS + RETAIN_MS });
    expect(registerRoom(rec, T + CODE_TTL_MS + 1)).toBeNull();
    expect(canJoinRoom(rec, T + CODE_TTL_MS + 1)).toBe(false);
  });

  it("purges the tombstone after 10 min, then the code is fresh again", () => {
    const left = retireRoom(open, "host-left", T)!;
    expect(advanceRoom(left, T + RETAIN_MS, false)).toEqual({ rec: null, expired: false });
    expect(roomAlarm(null)).toBeNull();
    expect(registerRoom(null, T + RETAIN_MS)).not.toBeNull();
  });

  it("defers the purge while a socket is still attached", () => {
    const used = retireRoom(open, "used", T)!;
    const { rec } = advanceRoom(used, T + RETAIN_MS, true);
    expect(rec).toEqual({ ...used, purgeAt: T + 2 * RETAIN_MS });
    expect(advanceRoom(rec, T + 2 * RETAIN_MS, false).rec).toBeNull();
  });

  it("after a restart (no sockets), an open code has lost its host and is retired", () => {
    expect(restoreRoom(null, T)).toBeNull();
    expect(restoreRoom(open, T + 10)).toEqual({ phase: "retired", reason: "host-left", retiredAt: T + 10, purgeAt: T + 10 + RETAIN_MS });
    const late = restoreRoom(open, T + CODE_TTL_MS + 1)!; // eviction past expiry: still refused
    expect(registerRoom(late, T + CODE_TTL_MS + 2)).toBeNull();
  });

  it("after a restart, a spent code stays refused within retention and is purged after it", () => {
    const used: RoomRecord = retireRoom(open, "used", T)!;
    const restored = restoreRoom(used, T + RETAIN_MS - 1);
    expect(restored).toBe(used);
    expect(registerRoom(restored, T + RETAIN_MS - 1)).toBeNull();
    expect(canJoinRoom(restored, T + RETAIN_MS - 1)).toBe(false);
    expect(restoreRoom(used, T + RETAIN_MS)).toBeNull();
  });
});
