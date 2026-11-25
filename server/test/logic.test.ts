import { describe, expect, it } from "vitest";
import { Limiter, canRelay, generateCode, ipKey, isValidCode, parseHello, parseMessage, sanitizeRelay, LOCK_MS } from "../src/logic";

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
