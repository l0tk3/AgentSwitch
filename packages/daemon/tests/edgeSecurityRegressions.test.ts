/** Comprehensive security & protocol regression suite covering #6635–#6639 (24 audit tests + A1–A5). */

import { randomBytes } from "node:crypto";
import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { brotliCompressSync, deflateRawSync } from "node:zlib";
import { afterEach, describe, expect, it, vi } from "vitest";
import { EdgeEngine } from "../src/edge/jobs.js";
import { PC_CAPABILITIES, PcProvider, resolveVaultCredentialMeta, siteStrictlyMatchesTarget } from "../src/edge/pcProvider.js";
import { canonicalActionPathOf } from "../src/edge/policy.js";
import { EdgeRedactor } from "../src/edge/redact.js";
import { classifyIp, parseStructuredTarget, resolveAndVerifyTarget } from "../src/edge/ssrf.js";
import { buildLocalRequesterScope } from "../src/edge/tools.js";
import type { CapabilityManifest } from "../src/edge/types.js";
import { PasswordBook } from "../src/vault/passwords.js";

const cap: CapabilityManifest = {
  ...PC_CAPABILITIES.find((x) => x.id === "pc.net.http")!,
  id: "mobile.net.http",
  authModes: ["none"],
  runtimeAvailability: { status: "available" },
};
const origin = "https://example.invalid";
const targetIdentity = "tls_sha256:" + "a".repeat(64);
const base = {
  requesterScope: "local:terminal:t:s",
  requesterTerminalId: "t",
  requesterSessionEpoch: "s",
  target: origin,
  params: { path: "/status", method: "GET", expectedTlsIdentity: targetIdentity },
  waitSec: 0,
  idempotencyKey: "one",
};
const local = { ...base, providerId: "local", capabilityId: "pc.net.http" };
const mob = { ...base, providerId: "device:d", capabilityId: cap.id };
const approve = { decision: "approve" as const, grantTtlSec: 30, snapshot: { targetIdentity, networkEpoch: "office" } };

describe("Edge Phase 1 Security & Protocol Regressions (#6635–#6639, A1–A5)", () => {
  const cleanup: (() => void)[] = [];

  afterEach(() => {
    vi.restoreAllMocks();
    for (const f of cleanup.splice(0)) f();
  });

  function fixture() {
    const home = mkdtempSync(join(tmpdir(), "as-edge-reg-"));
    let now = 1000;
    const e = new EdgeEngine({ home, now: () => now });
    cleanup.push(() => { e.stop(); rmSync(home, { recursive: true, force: true }); });
    vi.spyOn(PcProvider.prototype, "execute").mockResolvedValue({ status: 200 });
    e.start();
    e.setDeviceEnabled("d", true);
    const register = (networkEpoch: string, capability = cap) => e.registerMobileProvider({
      deviceId: "d", deviceName: "mock", platform: "ios", capabilities: [capability], networkEpoch, canAcceptNewJob: true,
    });
    const reg = register("office");
    const stream = () => e.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: () => {}, close: () => {} });
    return { home, e, register, reg, stream, advance: (delta: number) => { now += delta; } };
  }

  function ping(f: ReturnType<typeof fixture>, s: ReturnType<ReturnType<typeof fixture>["stream"]>) {
    return f.e.heartbeatMobileProvider({
      deviceId: "d", pairingEpoch: s.pairingEpoch, connectionEpoch: s.connectionEpoch, networkEpoch: "office", canAcceptNewJob: true,
    });
  }

  // --- #6635 / #6636 (Review6632.test.ts 10 cases) ---

  it("expired admin decision creates no grant", async () => {
    const { e, advance } = fixture();
    const { job } = await e.invoke(local);
    advance(61_000);
    await expect(e.adminDecide(job.id, { decision: "approve", grantTtlSec: 30 })).rejects.toMatchObject({ status: 409 });
    expect(e.store.listGrants()).toHaveLength(0);
  });

  it("repeated mobile decision does not create a second grant", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    e.mobileApproval("d", job.id, approve);
    expect(() => e.mobileApproval("d", job.id, approve)).toThrow();
    expect(e.store.listGrants()).toHaveLength(1);
  });

  it("no lease when the mobile approval snapshot is missing", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    expect(() => e.mobileApproval("d", job.id, { decision: "approve" })).toThrow();
  });

  it("network change invalidates a pending mobile approval", async () => {
    const { e, register } = fixture();
    const { job } = await e.invoke(mob);
    register("field");
    expect(() => e.mobileApproval("d", job.id, approve)).toThrow();
  });

  it("changed manifest invalidates a pending mobile approval", async () => {
    const { e, register } = fixture();
    const { job } = await e.invoke(mob);
    register("office", { ...cap, version: "2" });
    expect(() => e.mobileApproval("d", job.id, approve)).toThrow();
  });

  it("pending local PC job belongs to its peer until revocation only", async () => {
    const { e } = fixture();
    const pe = e.store.ensureDeviceSetting("peer").pairingEpoch;
    const { job } = await e.invoke({ ...local, requesterScope: `node:${"b".repeat(64)}:${pe}:terminal:t:s` });
    e.onDeviceRevoked("peer");
    expect(e.listAdminPending().map((x) => x.jobId)).not.toContain(job.id);
  });

  it("late detach of replaced stream does not disrupt jobs accepted on its replacement", async () => {
    const { e, stream } = fixture();
    const first = stream();
    stream();
    const { job } = await e.invoke(mob);
    e.mobileApproval("d", job.id, approve);
    first.detach();
    expect(e.store.getJob(job.id)?.executionState).toBe("accepted");
  });

  it("stale heartbeat does not revoke a current grant", async () => {
    const { e, stream } = fixture();
    const first = stream();
    stream();
    const { job } = await e.invoke(mob);
    e.mobileApproval("d", job.id, approve);
    expect(() => e.heartbeatMobileProvider({
      deviceId: "d", pairingEpoch: first.pairingEpoch, connectionEpoch: first.connectionEpoch, networkEpoch: "old", canAcceptNewJob: true,
    })).toThrow();
    expect(e.store.listGrants()).toHaveLength(1);
  });

  it("a result from a different dispatch epoch cannot receive the current ACK", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    const lease = e.mobileApproval("d", job.id, approve).lease!;
    e.mobileResult("d", job.id, { dispatchEpoch: lease.dispatchEpoch, state: "succeeded", result: { count: 1 } });
    expect(() => e.mobileResult("d", job.id, { dispatchEpoch: 0, state: "succeeded", result: { count: 1 } })).toThrow();
  });

  it("an unqualified invocation in multiple rooms has no room credential scope and remote rooms never query local book", () => {
    const info = {
      sessionEpoch: "s",
      rooms: [
        { host: "local", roomId: "r1", handle: "tester", leaseEpoch: "seat:1" },
        { host: "local", roomId: "r2", handle: "tester", leaseEpoch: "seat:2" },
        { host: "nodeB", roomId: "r3", handle: "tester", leaseEpoch: "1" },
      ],
    };
    expect(buildLocalRequesterScope("t", info).roomIds).toEqual([]);
    expect(buildLocalRequesterScope("t", info, "r1").roomIds).toEqual(["r1"]);
    expect(buildLocalRequesterScope("t", info, "nodeB/r3").roomIds).toEqual([]);
  });

  // --- #6637 (Review6632More.test.ts 7 cases) ---

  it("expired results cannot be returned by reusing the idempotency key before the sweep", async () => {
    const { e, advance } = fixture();
    const { job } = await e.invoke(local);
    await e.adminDecide(job.id, { decision: "approve" });
    const row = e.store.getJob(job.id)!;
    expect(row.executionState).toBe("succeeded");
    advance(row.resultExpiresAt! - 1000);
    expect(e.readJobResultForScope(job.id, local.requesterScope).chunk).toBeNull();
    expect((await e.invoke(local)).result).toBeUndefined();
  });

  it("swept results also drop the body preview", async () => {
    const { e, advance } = fixture();
    const { job } = await e.invoke(local);
    await e.adminDecide(job.id, { decision: "approve" });
    const row = e.store.getJob(job.id)!;
    expect(row.executionState).toBe("succeeded");
    advance(row.resultExpiresAt! - 1000);
    e.tick();
    const after = e.store.getJob(job.id)!;
    expect(after.resultPath).toBeNull();
    expect(after.resultSummary).toBeNull();
  });

  it("a rejected unleased mobile result never leaves a result file", async () => {
    const { home, e } = fixture();
    const { job } = await e.invoke(mob);
    expect(() => e.mobileResult("d", job.id, { state: "succeeded", dispatchEpoch: job.dispatchEpoch, result: { count: 1 } })).toThrow();
    expect(readdirSync(join(home, "edge", "results"))).toEqual([]);
  });

  it("step text outside the fixed protocol cannot be persisted verbatim", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    const { lease } = e.mobileApproval("d", job.id, approve);
    expect(() => e.mobileProgress("d", job.id, { dispatchEpoch: lease!.dispatchEpoch, step: "private fixture text" })).toThrow();
    expect(e.store.getJob(job.id)?.lastCompletedStep).not.toBe("private fixture text");
  });

  it("unrecognized failure data cannot become the stored error code", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    const { lease } = e.mobileApproval("d", job.id, approve);
    expect(() => e.mobileResult("d", job.id, { dispatchEpoch: lease!.dispatchEpoch, state: "failed", errorCode: "private fixture text" })).toThrow();
    expect(e.store.getJob(job.id)?.errorCode).not.toBe("private fixture text");
  });

  it("changed PC request parameters need fresh approval", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(local);
    await e.adminDecide(job.id, { decision: "approve", grantTtlSec: 30 });
    const other = await e.invoke({ ...local, idempotencyKey: "two", params: { ...local.params, path: "/status?view=more" } });
    expect(other.job.executionState).toBe("pending_approval");
  });

  it("paginated JSON containing Chinese text round-trips cleanly at every UTF-8 boundary", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(local);
    const payload = { text: "汉字".repeat(120) };
    vi.mocked(PcProvider.prototype.execute).mockResolvedValue(payload);
    await e.adminDecide(job.id, { decision: "approve" });
    let joined = "";
    let cursor: number | null = 0;
    while (cursor !== null) {
      const part: ReturnType<EdgeEngine["readJobResultForScope"]> = e.readJobResultForScope(job.id, local.requesterScope, { cursor, maxBytes: 257 });
      joined += part.chunk;
      cursor = part.nextCursor;
    }
    expect(JSON.parse(joined).text).toBe(payload.text);
  });

  // --- #6638 (Review6632Stream.test.ts 7 cases) ---

  it("fresh heartbeat on current SSE makes ready; replacement stream must prove own round-trip; closed stream stays offline", () => {
    const f = fixture();
    const s1 = f.stream();
    expect(ping(f, s1).availability.backhaulReady).toBe("ready");

    const s2 = f.stream();
    expect(f.e.registry.get("device:d")?.availability.backhaulReady).not.toBe("ready");
    expect(ping(f, s2).availability.backhaulReady).toBe("ready");

    s2.detach();
    expect(() => ping(f, s2)).toThrow();
    expect(f.e.registry.get("device:d")?.availability.backhaulReady).not.toBe("ready");
  });

  it("connected SSE receives every expiry in a batch before later work", async () => {
    const { e, advance } = fixture();
    const seen: string[] = [];
    e.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: (event) => seen.push(event), close: () => {} });
    await e.invoke(mob);
    await e.invoke({ ...mob, idempotencyKey: "two" });
    advance(61_000);
    e.tick();
    await e.invoke({ ...mob, idempotencyKey: "three" });
    expect(seen.filter((x) => x === "job_expired")).toHaveLength(2);
  });

  it("cursor 0 signals gap when history was truncated, replays cleanly when non-truncated, and isolates across devices (A5 #3)", async () => {
    const f1 = fixture();
    const c0 = f1.e.getPendingForDevice("d").cursor;
    expect(c0).toBe(0);
    await f1.e.invoke(mob);
    await f1.e.invoke({ ...mob, idempotencyKey: "two" });
    const nonTrunc = f1.e.store.listEventsAfter("d", f1.reg.pairingEpoch, 0);
    expect(nonTrunc.gap).toBe(false);
    expect(nonTrunc.events).toHaveLength(2);

    // Interleave a second device d2 — must NEVER trigger false gap on d!
    f1.e.setDeviceEnabled("d2", true);
    const reg2 = f1.e.registerMobileProvider({ deviceId: "d2", deviceName: "m2", platform: "android", capabilities: [cap], networkEpoch: "office", canAcceptNewJob: true });
    await f1.e.invoke({ ...mob, providerId: "device:d2", idempotencyKey: "d2-1" });
    await f1.e.invoke({ ...mob, providerId: "device:d2", idempotencyKey: "d2-2" });
    const replayD = f1.e.store.listEventsAfter("d", f1.reg.pairingEpoch, 1);
    expect(replayD.gap).toBe(false);
    expect(replayD.events).toHaveLength(1);
    expect(f1.e.store.listEventsAfter("d2", reg2.pairingEpoch, 0).events).toHaveLength(2);

    // Now truncate d past 1000 events from cursor 0 -> MUST report gap: true
    for (let i = 0; i < 1001; i++) {
      await f1.e.invoke({ ...mob, idempotencyKey: `bulk-${i}` });
    }
    const trunc = f1.e.store.listEventsAfter("d", f1.reg.pairingEpoch, 0);
    expect(trunc.gap).toBe(true);
  });

  // --- #6639 A1–A5 + #6635 ③ ---

  it("A1: SSE notice carries full approval metadata without raw params; ExecLease delivers params", async () => {
    const { e } = fixture();
    const events: { event: string; data: Record<string, unknown> }[] = [];
    e.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: (event, data) => events.push({ event, data: data as Record<string, unknown> }), close: () => {} });
    const { job } = await e.invoke(mob);

    const createdEv = events.find((x) => x.event === "job_pending_approval");
    expect(createdEv).toBeTruthy();
    const payload = createdEv!.data.payload as Record<string, unknown>;
    expect(payload.requesterScope).toBe(mob.requesterScope);
    expect(payload.manifestHash).toBe(job.manifestHash);
    expect(payload.paramsDigest).toBeTruthy();
    expect(payload.method).toBe("GET");
    expect(payload.deadlineAt).toBe(job.deadlineAt);
    expect(payload.params).toBeUndefined();

    const { lease } = e.mobileApproval("d", job.id, approve);
    expect(lease?.params).toEqual(mob.params);
  });

  it("A2 + #6638 ③: EdgeRedactor rejects compressed Content-Encoding and invalid UTF-8 fail-closed", () => {
    const r = new EdgeRedactor({ secrets: [{ label: "vault:1", value: "SuperSecret99" }] });
    expect(r.redactBuffer(Buffer.from([0xff, 0xfe, 65]), "text/plain")).toEqual({ ok: false, withheld: true, errorCode: "edge_withheld" });
    expect(r.redactBuffer(deflateRawSync("secret=SuperSecret99"), "text/plain", "deflate")).toEqual({ ok: false, withheld: true, errorCode: "edge_withheld" });
    expect(r.redactBuffer(brotliCompressSync('{"token":"SuperSecret99"}'), "application/json", "br")).toEqual({ ok: false, withheld: true, errorCode: "edge_withheld" });
  });

  it("A3: EdgeRedactor single-pass redaction avoids placeholder self-corruption and structured redactUnknown preserves JSON", () => {
    const r1 = new EdgeRedactor({ secrets: [{ label: "vault:1", value: "x_vault_reda_999" }] });
    const out1 = r1.redactText("token=x_vault_reda_999 ok");
    expect(out1).toEqual({ ok: true, value: "token=[REDACTED:vault:1] ok", redactedCount: 1 });

    const r2 = new EdgeRedactor({ secrets: [{ label: "vault:2", value: 'ab"cd1234' }] });
    const out2 = r2.redactUnknown({ status: "ok", leak: 'val=ab"cd1234!' });
    expect(out2.ok).toBe(true);
    if (out2.ok) expect(out2.value).toEqual({ status: "ok", leak: "val=[REDACTED:vault:2]!" });

    const r3 = new EdgeRedactor({ secrets: [{ label: "vault:3", value: "status_pass" }] });
    const out3 = r3.redactUnknown({ status: "ok", secret: "status_pass" });
    expect(out3.ok).toBe(true);
    if (out3.ok) expect(out3.value).toEqual({ status: "ok", secret: "[REDACTED:vault:3]" });
  });

  it("A4: SSRF blocks IPv6 transition/reserved ranges, private rebinding without explicit approval, and path traversal", async () => {
    const localIps = new Set<string>();
    for (const ip of [
      "64:ff9b::127.0.0.1",
      "64:ff9b:1::10.0.0.1",
      "2002:7f00:0001::1",
      "2001::1",
      "::ffff:0:127.0.0.1",
      "100::1",
      "198.18.0.1",
    ]) {
      expect(classifyIp(ip, localIps), ip).toBe("forbidden");
    }

    // Public hostname resolving to private LAN MUST be rejected when allowApprovedPrivate is false (default)
    await expect(
      resolveAndVerifyTarget("https://public.example", "/api", {
        lookupAll: async () => [{ address: "192.168.1.50", family: 4 }],
      }),
    ).rejects.toMatchObject({ code: "edge_ssrf_blocked" });

    // Traversal segments rejected in both parseStructuredTarget and canonicalActionPathOf
    for (const badPath of ["/api/v1/../../secret", "/api/%2e%2e/secret", "/a/./b"]) {
      expect(() => parseStructuredTarget("https://example.com", badPath)).toThrow();
      expect(() => canonicalActionPathOf(cap, { method: "GET", path: badPath })).toThrow();
    }
  });

  it("A5 #2 + #6635 ③: disabling device closes SSE stream; site match enforces exact scheme/host/effective port & deferred unseal", () => {
    const { e } = fixture();
    let closed = false;
    e.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: () => {}, close: () => { closed = true; } });
    e.setDeviceEnabled("d", false);
    expect(closed).toBe(true);

    // Missing port defaults to 443, NEVER matches arbitrary port 8443
    expect(siteStrictlyMatchesTarget("https://example.com", "https://example.com")).toBe(true);
    expect(siteStrictlyMatchesTarget("https://example.com", "https://example.com:443")).toBe(true);
    expect(siteStrictlyMatchesTarget("https://example.com", "https://example.com:8443")).toBe(false);
    expect(siteStrictlyMatchesTarget("http://example.com", "https://example.com")).toBe(false);

    // resolveVaultCredentialMeta MUST NOT call passwords.reveal() before TLS verification
    const vaultHome = mkdtempSync(join(tmpdir(), "as-edge-defer-"));
    cleanup.push(() => rmSync(vaultHome, { recursive: true, force: true }));
    const book = new PasswordBook(vaultHome, [randomBytes(32)]);
    const entry = book.add({ name: "Svc", sites: ["https://svc.example:8443"], account: "u", password: "SecretValue#1" });
    const spy = vi.spyOn(book, "reveal");
    const meta = resolveVaultCredentialMeta(book, `vault:${entry.id}`, "https://svc.example:8443");
    expect(meta.version).not.toContain("SecretValue#1");
    expect(spy).not.toHaveBeenCalled();
  });
});
