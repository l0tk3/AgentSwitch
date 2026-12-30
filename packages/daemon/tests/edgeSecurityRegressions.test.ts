/** Comprehensive security & protocol regression suite covering #6635–#6639 (24 audit tests + A1–A5). */

import { createHash, randomBytes } from "node:crypto";
import { EventEmitter } from "node:events";
import { mkdtempSync, readdirSync, rmSync } from "node:fs";
import http from "node:http";
import net from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { brotliCompressSync, deflateRawSync } from "node:zlib";
import { afterEach, describe, expect, it, vi } from "vitest";
import { EdgeEngine } from "../src/edge/jobs.js";
import { PC_CAPABILITIES, PcProvider, resolveVaultCredentialMeta, siteStrictlyMatchesTarget } from "../src/edge/pcProvider.js";
import { canonicalActionPathOf } from "../src/edge/policy.js";
import { EdgeRedactor } from "../src/edge/redact.js";
import { classifyIp, parseStructuredTarget, pinnedHttpRequest, resolveAndVerifyTarget } from "../src/edge/ssrf.js";
import { buildLocalRequesterScope } from "../src/edge/tools.js";
import { canonicalJson, sha256Hex, type CapabilityManifest } from "../src/edge/types.js";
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

function fullDecision(
  e: EdgeEngine,
  id: string,
  opts: { readonly grantTtlSec?: number; readonly snapshotOverrides?: Record<string, unknown> } = {},
) {
  const j = e.getPendingForDevice("d").jobs.find((x) => x.jobId === id)!;
  return {
    decision: "approve" as const,
    grantTtlSec: opts.grantTtlSec ?? 30,
    snapshot: {
      requesterScope: j.requesterScope as string,
      providerId: "device:d",
      pairingEpoch: j.pairingEpoch as string,
      capabilityId: j.capabilityId as string,
      manifestHash: j.manifestHash as string,
      targetOrigin: (j.targetOrigin as string | null) ?? undefined,
      targetIdentity,
      networkEpoch: "office",
      paramsDigest: j.paramsDigest as string,
      credentialRef: j.credentialRef as string,
      credentialVersion: j.credentialVersion as string,
      ...(opts.snapshotOverrides ?? {}),
    },
  };
}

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
    e.updateSettings({ localAutoApprove: false });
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
    const dec = fullDecision(e, job.id);
    e.mobileApproval("d", job.id, dec);
    expect(() => e.mobileApproval("d", job.id, dec)).toThrow();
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
    const dec = fullDecision(e, job.id);
    register("field");
    expect(() => e.mobileApproval("d", job.id, dec)).toThrow();
  });

  it("changed manifest invalidates a pending mobile approval", async () => {
    const { e, register } = fixture();
    const { job } = await e.invoke(mob);
    const dec = fullDecision(e, job.id);
    register("office", { ...cap, version: "2" });
    expect(() => e.mobileApproval("d", job.id, dec)).toThrow();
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
    e.mobileApproval("d", job.id, fullDecision(e, job.id));
    first.detach();
    expect(e.store.getJob(job.id)?.executionState).toBe("accepted");
  });

  it("stale heartbeat does not revoke a current grant", async () => {
    const { e, stream } = fixture();
    const first = stream();
    stream();
    const { job } = await e.invoke(mob);
    e.mobileApproval("d", job.id, fullDecision(e, job.id));
    expect(() => e.heartbeatMobileProvider({
      deviceId: "d", pairingEpoch: first.pairingEpoch, connectionEpoch: first.connectionEpoch, networkEpoch: "old", canAcceptNewJob: true,
    })).toThrow();
    expect(e.store.listGrants()).toHaveLength(1);
  });

  it("a result from a different dispatch epoch cannot receive the current ACK", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    const lease = e.mobileApproval("d", job.id, fullDecision(e, job.id)).lease!;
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
    const { lease } = e.mobileApproval("d", job.id, fullDecision(e, job.id));
    expect(() => e.mobileProgress("d", job.id, { dispatchEpoch: lease!.dispatchEpoch, step: "private fixture text" })).toThrow();
    expect(e.store.getJob(job.id)?.lastCompletedStep).not.toBe("private fixture text");
  });

  it("unrecognized failure data cannot become the stored error code", async () => {
    const { e } = fixture();
    const { job } = await e.invoke(mob);
    const { lease } = e.mobileApproval("d", job.id, fullDecision(e, job.id));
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

    const { lease } = e.mobileApproval("d", job.id, fullDecision(e, job.id));
    expect(lease?.params).toEqual(mob.params);
    expect(lease?.canonicalParamsJson).toBe(canonicalJson(mob.params));
    expect(createHash("sha256").update(lease!.canonicalParamsJson!, "utf8").digest("hex")).toBe(payload.paramsDigest);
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

  // --- #6646 / #6647 / #6648 Round-3 Regressions ---

  it("#6646 ①: request hint never grants private destination; explicit owner consent does; missing HTTP method rejected", async () => {
    const { e } = fixture();
    const { job: j1 } = await e.invoke({ ...local, params: { ...local.params, allowApprovedPrivate: true } });
    expect(e.listAdminPending().find((p) => p.jobId === j1.id)?.allowApprovedPrivate).toBe(false);
    await e.adminDecide(j1.id, { decision: "approve" });
    expect(vi.mocked(PcProvider.prototype.execute).mock.calls[0]?.[0].allowApprovedPrivate).not.toBe(true);

    const { job: j2 } = await e.invoke({ ...local, idempotencyKey: "priv-2" });
    await e.adminDecide(j2.id, { decision: "approve", allowApprovedPrivate: true });
    expect(vi.mocked(PcProvider.prototype.execute).mock.calls[1]?.[0].allowApprovedPrivate).toBe(true);

    await expect(e.invoke({ ...local, idempotencyKey: "no-method", params: { path: "/status" } })).rejects.toMatchObject({ status: 400 });
  });

  it("#6646 ② + #6648 ③: snapshot.expiresAt caps lease even with longer grant; PC network approval creates 0 dead grants", async () => {
    const f = fixture();
    const s = f.stream();
    ping(f, s);
    const { job } = await f.e.invoke(mob);
    const req = fullDecision(f.e, job.id, { snapshotOverrides: { expiresAt: 2000 } });
    const approved = f.e.mobileApproval("d", job.id, req);
    expect(approved.lease!.leaseExpiresAt).toBeLessThanOrEqual(2000);

    // PC network approval with grantTtlSec creates NO dead grant (networkEpoch is null)
    const { job: pcJob } = await f.e.invoke({ ...local, idempotencyKey: "pc-no-dead-grant" });
    await f.e.adminDecide(pcJob.id, { decision: "approve", grantTtlSec: 30 });
    expect(f.e.store.listGrants().filter((g) => g.providerId === "local")).toHaveLength(0);
  });

  it("#6646 ③ + #6648 ②: heartbeat(null), credentialRef swap, incomplete snapshot, and unavailable capability block approval/claim", async () => {
    const f = fixture();
    const s = f.stream();
    const heartbeat = (networkEpoch: string | null) =>
      f.e.heartbeatMobileProvider({ deviceId: "d", pairingEpoch: s.pairingEpoch, connectionEpoch: s.connectionEpoch, networkEpoch, canAcceptNewJob: true });
    heartbeat("office");

    // 1) Incomplete snapshot rejected
    const { job: jInc } = await f.e.invoke({ ...mob, idempotencyKey: "inc-1" });
    expect(() => f.e.mobileApproval("d", jInc.id, {
      decision: "approve",
      snapshot: { targetIdentity, networkEpoch: "office" },
    })).toThrow();

    // 2) Swapping credentialRef rejected
    const reqInc = fullDecision(f.e, jInc.id, { snapshotOverrides: { credentialRef: "local:fixture", credentialVersion: "test" } });
    expect(() => f.e.mobileApproval("d", jInc.id, reqInc)).toThrow();

    // 3) heartbeat(null) invalidates pending approval
    const reqValid = fullDecision(f.e, jInc.id);
    heartbeat(null);
    expect(() => f.e.mobileApproval("d", jInc.id, reqValid)).toThrow();
    heartbeat("office");

    // 4) Establish grant + queued job; verify claim requires matching networkEpoch, echoes networkEpoch, delivers canonicalParamsJson once, then test heartbeat(null) & unavailable cap (#6736)
    const r1 = f.e.mobileApproval("d", jInc.id, reqValid);
    expect(r1.lease?.networkEpoch).toBe("office");
    f.e.mobileResult("d", jInc.id, { dispatchEpoch: r1.lease!.dispatchEpoch, state: "succeeded", result: { status: 200 } });

    const { job: q1 } = await f.e.invoke({ ...mob, idempotencyKey: "q-ok" });
    expect(q1.executionState).toBe("queued");
    // Missing, whitespace-padded, or mismatched networkEpoch MUST reject 409 without consuming lease (#6736, #6741)
    expect(() => f.e.mobileClaimQueued("d", q1.id, q1.dispatchEpoch)).toThrow();
    expect(() => f.e.mobileClaimQueued("d", q1.id, q1.dispatchEpoch, null)).toThrow();
    expect(() => f.e.mobileClaimQueued("d", q1.id, q1.dispatchEpoch, " office ")).toThrow();
    expect(() => f.e.mobileClaimQueued("d", q1.id, q1.dispatchEpoch, "field")).toThrow();
    expect(f.e.store.getJob(q1.id)?.executionState).toBe("queued");
    expect(f.e.store.getJob(q1.id)?.execLeaseIssued).toBe(false);

    const claimed = f.e.mobileClaimQueued("d", q1.id, q1.dispatchEpoch, "office");
    expect(claimed.lease.networkEpoch).toBe("office");
    expect(claimed.lease.params).toEqual(mob.params);
    expect(claimed.lease.canonicalParamsJson).toBe(canonicalJson(mob.params));
    expect(() => f.e.mobileClaimQueued("d", q1.id, q1.dispatchEpoch, "office")).toThrow();

    const { job: q2 } = await f.e.invoke({ ...mob, idempotencyKey: "q-null-net" });
    expect(q2.executionState).toBe("queued");
    heartbeat(null);
    expect(() => f.e.mobileClaimQueued("d", q2.id, q2.dispatchEpoch, "office")).toThrow();
    heartbeat("office");

    const { job: q3 } = await f.e.invoke({ ...mob, idempotencyKey: "q-unavail" });
    expect(q3.executionState).toBe("queued");
    f.register("office", { ...cap, runtimeAvailability: { status: "unavailable" } });
    expect(() => f.e.mobileClaimQueued("d", q3.id, q3.dispatchEpoch, "office")).toThrow();
  });

  it("#6646 ④: getJobForScope hides expired resultSummary before periodic sweep", async () => {
    const { e, advance } = fixture();
    const { job } = await e.invoke(local);
    await e.adminDecide(job.id, { decision: "approve" });
    const row = e.getJobForScope(job.id, base.requesterScope);
    expect(row.resultSummary).toBeTruthy();
    advance(row.resultExpiresAt! - 1000);
    const expired = e.getJobForScope(job.id, base.requesterScope);
    expect(expired.resultSummary).toBeNull();
    expect(expired.resultPath).toBeNull();
  });

  it("#6647 ①–③: restart revokes mutating grants, late local write save failure records unknown, opaque version hides account/sites, room scope binds immutable member", async () => {
    // 1) Opaque metadata version hides account and unrelated sites while invalidating same-tick rotation
    const vaultHome = mkdtempSync(join(tmpdir(), "as-edge-opaque-"));
    cleanup.push(() => rmSync(vaultHome, { recursive: true, force: true }));
    const book = new PasswordBook(vaultHome, [randomBytes(32)], () => 1000);
    const id = book.add({ name: "Fixture", sites: [origin, "https://secondary.invalid"], account: "fixture-user", password: "mock1" }).id;
    const oldMeta = resolveVaultCredentialMeta(book, `vault:${id}`, origin);
    expect(oldMeta.version).not.toMatch(/fixture-user|secondary\.invalid/);
    const revealSpy = vi.spyOn(book, "reveal");
    book.update(id, { password: "mock2" });
    expect(resolveVaultCredentialMeta(book, `vault:${id}`, origin).version).not.toBe(oldMeta.version);
    expect(() => oldMeta.revealSecretAfterVerify(oldMeta.version)).toThrow();
    expect(revealSpy).not.toHaveBeenCalled();

    // 2) Room scope binds immutable member even when timestamp & handle match
    const scopeOf = (member: string) =>
      buildLocalRequesterScope("t", { sessionEpoch: "s", rooms: [{ host: "local", roomId: "r", member, handle: "u", leaseEpoch: "seat:1000" }] }, "r").scope;
    expect(scopeOf("first")).not.toBe(scopeOf("second"));

    // 3) Restart revokes old mutating grants
    const f = fixture();
    const s = f.stream();
    ping(f, s);
    const { job } = await f.e.invoke(mob);
    const r = f.e.mobileApproval("d", job.id, fullDecision(f.e, job.id));
    expect(r.grant?.effectiveRisk).toBe("mutating");
    f.e.mobileResult("d", job.id, { dispatchEpoch: r.lease!.dispatchEpoch, state: "succeeded", result: { status: 200 } });
    const unclaimed = await f.e.invoke({ ...mob, idempotencyKey: "old-queued" });
    expect(unclaimed.job.executionState).toBe("queued");

    f.e.stop();
    const next = new EdgeEngine({ home: f.home, now: () => 1500 });
    cleanup.push(() => next.stop());
    next.start();
    expect(next.store.getJob(unclaimed.job.id)?.executionState).toBe("expired");
    next.registerMobileProvider({ deviceId: "d", deviceName: "mock", platform: "ios", capabilities: [cap], networkEpoch: "office", canAcceptNewJob: true });
    const s2 = next.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: () => {}, close: () => {} });
    next.heartbeatMobileProvider({ deviceId: "d", pairingEpoch: s2.pairingEpoch, connectionEpoch: s2.connectionEpoch, networkEpoch: "office", canAcceptNewJob: true });
    const fresh = await next.invoke({ ...mob, idempotencyKey: "post-restart-new" });
    expect(fresh.job.executionState).toBe("pending_approval");

    // 4) Late local write whose result cannot be saved records `unknown`, NOT `failed`
    const f2 = fixture();
    const { job: writeJob } = await f2.e.invoke({ ...local, params: { ...local.params, method: "POST" } });
    rmSync(join(f2.home, "edge", "results"), { recursive: true, force: true });
    await f2.e.adminDecide(writeJob.id, { decision: "approve" });
    expect(PcProvider.prototype.execute).toHaveBeenCalled();
    expect(f2.e.store.getJob(writeJob.id)?.executionState).toBe("unknown");
  });

  it("#6648 ①–③: redactUnknown scrubs object keys safely; canonicalJson matches all 7 cross-platform vectors; pre-aborted SSRF never unseals credential", async () => {
    // 1) Object key redaction scrubs full secrets without breaking harmless keys like "status"
    const red = new EdgeRedactor({ secrets: [{ label: "vault:1", value: "SuperSecret99" }, { label: "vault:2", value: "status_pass" }] });
    const res = red.redactUnknown({ leaked_SuperSecret99: "ok", status: "ok", nested: { token_status_pass: "val" } });
    expect(res.ok).toBe(true);
    if (res.ok) {
      const obj = res.value as Record<string, unknown>;
      expect(JSON.stringify(obj)).not.toContain("SuperSecret99");
      expect(JSON.stringify(obj)).not.toContain("status_pass");
      expect(obj.status).toBe("ok");
      expect(obj["leaked_[REDACTED:vault:1]"]).toBe("ok");
    }

    // 2) All 7 shared cross-platform vectors from edge-params-vectors-6641.json
    const vectors: { id: string; params: unknown; canonical: string; paramsDigest: string }[] = [
      { id: "http-base", params: { path: "/status", method: "GET" }, canonical: '{"method":"GET","path":"/status"}', paramsDigest: "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44" },
      { id: "http-changed-query", params: { path: "/status?view=more", method: "GET" }, canonical: '{"method":"GET","path":"/status?view=more"}', paramsDigest: "c68d0ae5a377fa9d58b6968a286f33923ac0a4b5964fb44c1329ebf7ebe296bc" },
      { id: "encoding", params: { text: "中文 🌍", list: [null, false, true, { b: 2, a: 1 }], escaped: 'quote" slash/ backslash\\ newline\n tab\t' }, canonical: '{"escaped":"quote\\" slash/ backslash\\\\ newline\\n tab\\t","list":[null,false,true,{"a":1,"b":2}],"text":"中文 🌍"}', paramsDigest: "7b04ef607f73407889d2667c186888d6da7e4290262ea79f60809b926687fd02" },
      { id: "utf16-key-order", params: { "\ue000": 1, "😀": 2, "中文": 3, abc: 4 }, canonical: '{"abc":4,"中文":3,"😀":2,"\ue000":1}', paramsDigest: "44ca46237e8accb9e08c83e74c6e280acd5744a063c3c25e79f809449a4188c4" },
      { id: "numbers", params: { z: 1e-7, y: 0.000001, x: 0.5, w: 0, v: 9007199254740991 }, canonical: '{"v":9007199254740991,"w":0,"x":0.5,"y":0.000001,"z":1e-7}', paramsDigest: "7d9855038f3ab8f5b7cc83420339332c27fc8788e1bac7ee6e342607a4b08ff3" },
      { id: "composed", params: { text: "é" }, canonical: '{"text":"é"}', paramsDigest: "42d3cbf59fdccced04e5dff14433fb52d34d58e385e9770ffd896ff517d63b92" },
      { id: "decomposed", params: { text: "e\u0301" }, canonical: '{"text":"e\u0301"}', paramsDigest: "9b53287cd41955684903378d2b1b4a3ddea9d80d67dcd026319a7c5a9a8a8b42" },
    ];
    for (const v of vectors) {
      const c = canonicalJson(v.params);
      expect(c, v.id).toBe(v.canonical);
      expect(sha256Hex(c), v.id).toBe(v.paramsDigest);
    }

    // 3) Pre-aborted AbortSignal blocks SSRF connect before resolveAuthorizationAfterVerify is called
    const ac = new AbortController();
    ac.abort();
    const unsealSpy = vi.fn(() => "Bearer SHOULD_NOT_UNSEAL");
    await expect(pinnedHttpRequest({
      origin: "https://example.invalid",
      path: "/test",
      method: "GET",
      signal: ac.signal,
      resolveAuthorizationAfterVerify: unsealSpy,
    }, {
      lookupAll: async () => [{ address: "93.184.216.34", family: 4 }],
    })).rejects.toMatchObject({ code: "edge_expired" });
    expect(unsealSpy).not.toHaveBeenCalled();
  });

  it("#6653 ①–③ + #6655: colliding redacted keys withheld, Unicode case-folding offsets preserved, post-restart reconciling keeps redactionRooms, preview/notice obey room words, nested caller mutation cannot drift ExecLease", async () => {
    const marker = "SyntheticMarker";
    const redactionStore = { words: (room?: string) => (room === "r" ? [{ id: "w", value: marker, restore: false, addedAt: 1 }] : []) };
    const red = new EdgeRedactor({ store: redactionStore, rooms: ["r"] });

    // 1) Dynamic key redaction preserves status, withholds colliding redacted keys, and handles __proto__ safely
    const okKey = red.redactUnknown({ status: 200, [marker]: 1 });
    expect(okKey.ok).toBe(true);
    if (okKey.ok) {
      expect(okKey.value).toMatchObject({ status: 200 });
      expect(JSON.stringify(okKey.value)).not.toContain(marker);
    }
    const collide = red.redactUnknown({ status: 200, [marker]: 1, [marker.toLowerCase()]: 2 });
    expect(collide).toEqual({ ok: false, withheld: true, errorCode: "edge_withheld" });

    // 2) Unicode case-folding expansion ('İ' -> 'i\u0307') preserves exact offsets of following literals
    const folded = red.redactText(`İ ${marker} tail`);
    expect(folded.ok).toBe(true);
    if (folded.ok) expect(folded.value).toBe("İ [REDACTED:word] tail");

    // 3) Post-restart reconciling mobileResult still applies persisted room redaction scope
    for (const restart of [false, true]) {
      const home = mkdtempSync(join(tmpdir(), "as-edge-red-restart-"));
      cleanup.push(() => rmSync(home, { recursive: true, force: true }));
      let e = new EdgeEngine({ home, redactionStore, now: () => 1000 });
      e.start();
      e.setDeviceEnabled("d", true);
      e.registerMobileProvider({ deviceId: "d", deviceName: "mock", platform: "ios", capabilities: [cap], networkEpoch: "office", canAcceptNewJob: true });
      const s = e.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: () => {}, close: () => {} });
      e.heartbeatMobileProvider({ deviceId: "d", pairingEpoch: s.pairingEpoch, connectionEpoch: s.connectionEpoch, networkEpoch: "office", canAcceptNewJob: true });

      const { job } = await e.invoke({ ...mob, redactionRooms: ["r"] });
      const { lease } = e.mobileApproval("d", job.id, fullDecision(e, job.id));
      if (restart) {
        e.stop();
        e = new EdgeEngine({ home, redactionStore, now: () => 1500 });
        e.start();
        expect(e.store.getJob(job.id)?.executionState).toBe("reconciling");
      }
      const receipt = e.mobileResult("d", job.id, { dispatchEpoch: lease!.dispatchEpoch, state: "succeeded", result: { status: 200, body: marker } });
      expect(receipt.deliveryAcked).toBe(true);
      const res = e.readJobResultForScope(job.id, mob.requesterScope);
      expect(res.chunk ?? "").toContain("REDACTED");
      expect(res.chunk ?? "").not.toContain(marker);
      expect(res.job.resultSummary ?? "").not.toContain(marker);
      e.stop();
    }

    // 4) Approval preview & durable SSE notice obey room word rules (sensitive path rejected fail-closed)
    const home2 = mkdtempSync(join(tmpdir(), "as-edge-notice-red-"));
    cleanup.push(() => rmSync(home2, { recursive: true, force: true }));
    const e2 = new EdgeEngine({ home: home2, redactionStore, now: () => 1000 });
    cleanup.push(() => e2.stop());
    e2.start();
    e2.setDeviceEnabled("d", true);
    const reg2 = e2.registerMobileProvider({ deviceId: "d", deviceName: "mock", platform: "ios", capabilities: [cap], networkEpoch: "office", canAcceptNewJob: true });
    await expect(e2.invoke({ ...mob, params: { ...mob.params, path: `/resource/${marker}` }, redactionRooms: ["r"] })).rejects.toMatchObject({ code: "edge_withheld" });
    expect(JSON.stringify(e2.store.listEventsAfter("d", reg2.pairingEpoch, 0))).not.toContain(marker);
    expect(JSON.stringify(e2.getPendingForDevice("d"))).not.toContain(marker);

    // 5) Mutating nested caller object after invoke cannot drift ExecLease canonicalParamsJson from paramsDigest
    const headers = { Accept: "text/plain" };
    const { job: jMut } = await e2.invoke({ ...mob, idempotencyKey: "nested-mut", params: { ...mob.params, headers } });
    const approval = fullDecision(e2, jMut.id);
    headers.Accept = "application/json";
    const approved = e2.mobileApproval("d", jMut.id, approval);
    expect(sha256Hex(approved.lease!.canonicalParamsJson!)).toBe(approval.snapshot.paramsDigest);
    expect(approved.lease!.params).toMatchObject({ headers: { Accept: "text/plain" } });
  });

  it("#6660 ①–④: contextual Greek lowercase matches; legacy/malformed redaction_rooms fail closed; credentialRef room word rejected; HTTP 200 oversize/interrupted POST records unknown", async () => {
    // 1) Contextual lowercase (Greek final sigma ΚΟΣΜΟΣ) matches identically on both sides
    const greek = "ΚΟΣΜΟΣ";
    const gr = new EdgeRedactor({ store: { words: () => [{ id: "w", value: greek, restore: false, addedAt: 1 }] } }).redactText(greek);
    expect(gr.ok).toBe(true);
    if (gr.ok) expect(gr.value).not.toContain(greek);

    // 2) Legacy DB without redaction_rooms_json & malformed JSON both fail closed on post-restart mobileResult
    const marker = "SyntheticMarker";
    const redactionStore = { words: (room?: string) => (room === "r" ? [{ id: "w", value: marker, restore: false, addedAt: 1 }] : []) };
    for (const mode of ["valid", "malformed", "legacy"] as const) {
      const home = mkdtempSync(join(tmpdir(), `as-edge-mig-${mode}-`));
      cleanup.push(() => rmSync(home, { recursive: true, force: true }));
      const e = new EdgeEngine({ home, redactionStore, now: () => 1000 });
      e.start();
      e.setDeviceEnabled("d", true);
      e.registerMobileProvider({ deviceId: "d", deviceName: "mock", platform: "ios", capabilities: [cap], networkEpoch: "office", canAcceptNewJob: true });
      const s = e.attachDeviceStream({ deviceId: "d", afterSeq: 0, send: () => {}, close: () => {} });
      e.heartbeatMobileProvider({ deviceId: "d", pairingEpoch: s.pairingEpoch, connectionEpoch: s.connectionEpoch, networkEpoch: "office", canAcceptNewJob: true });
      const { job } = await e.invoke({ ...mob, redactionRooms: ["r"] });
      const { lease } = e.mobileApproval("d", job.id, fullDecision(e, job.id));
      e.stop();

      const db = new DatabaseSync(join(home, "agentswitch.db"));
      try {
        if (mode === "malformed") db.prepare("UPDATE edge_jobs SET redaction_rooms_json = ? WHERE id = ?").run("{", job.id);
        if (mode === "legacy") db.exec("ALTER TABLE edge_jobs DROP COLUMN redaction_rooms_json");
      } finally {
        db.close();
      }

      const next = new EdgeEngine({ home, redactionStore, now: () => 1600 });
      try {
        next.start();
        expect(next.store.getJob(job.id)?.executionState).toBe("reconciling");
        const res = next.mobileResult("d", job.id, { dispatchEpoch: lease!.dispatchEpoch, state: "succeeded", result: { status: 200, body: marker } });
        expect(res.deliveryAcked).toBe(true);
        const { chunk, job: done } = next.readJobResultForScope(job.id, mob.requesterScope);
        if (mode === "valid") expect(chunk).toContain("REDACTED");
        expect((chunk ?? "") + (done.resultSummary ?? "")).not.toContain(marker);
      } finally {
        next.stop();
      }
    }

    // 3) Room word inside credentialRef rejected before notice/pending storage
    const home3 = mkdtempSync(join(tmpdir(), "as-edge-cred-red-"));
    cleanup.push(() => rmSync(home3, { recursive: true, force: true }));
    const e3 = new EdgeEngine({ home: home3, redactionStore, now: () => 1000 });
    cleanup.push(() => e3.stop());
    e3.start();
    e3.setDeviceEnabled("d", true);
    const reg3 = e3.registerMobileProvider({
      deviceId: "d", deviceName: "mock", platform: "ios",
      capabilities: [{ ...cap, authModes: ["local_device_secret"] }],
      networkEpoch: "office", canAcceptNewJob: true,
    });
    await expect(e3.invoke({ ...mob, redactionRooms: ["r"], params: { ...mob.params, credentialRef: `local:${marker}` } })).rejects.toMatchObject({ code: "edge_withheld" });
    expect(JSON.stringify(e3.store.listEventsAfter("d", reg3.pairingEpoch, 0))).not.toContain(marker);
    expect(JSON.stringify(e3.getPendingForDevice("d"))).not.toContain(marker);

    // 4) Real PcProvider + ssrf with mocked net/http: POST 200 then ok/invalid/oversize/interrupted
    for (const mode of ["ok", "invalid", "oversize", "interrupted"] as const) {
      vi.restoreAllMocks();
      const home4 = mkdtempSync(join(tmpdir(), `as-edge-http-tx-${mode}-`));
      cleanup.push(() => rmSync(home4, { recursive: true, force: true }));
      const e4 = new EdgeEngine({ home: home4, ssrf: { testAllowLoopbackHosts: new Set(["127.0.0.1:19091"]) } });
      cleanup.push(() => e4.stop());
      e4.start();
      e4.updateSettings({ localAutoApprove: false });
      vi.spyOn(net, "connect").mockImplementation((() => {
        const sock = Object.assign(new EventEmitter(), { remoteAddress: "127.0.0.1", remotePort: 19091, destroy: vi.fn(), setTimeout: vi.fn() });
        queueMicrotask(() => sock.emit("connect"));
        return sock;
      }) as unknown as typeof net.connect);
      const reqSpy = vi.spyOn(http, "request").mockImplementation(((_opts: unknown, cb: (r: EventEmitter) => void) => {
        const resp = Object.assign(new EventEmitter(), {
          headers: { "content-type": "text/plain" },
          statusCode: 200,
          // Simulate Node 26 synchronous `aborted` on `res.destroy()` (#6665)
          destroy: vi.fn(() => { resp.emit("aborted"); }),
        });
        return Object.assign(new EventEmitter(), {
          end: () => {
            cb(resp);
            if (mode === "interrupted") { resp.emit("error", new Error("fixture interrupted")); return; }
            resp.emit("data", mode === "oversize" ? Buffer.alloc(524289, 65) : mode === "invalid" ? Buffer.from([255]) : Buffer.from("ok"));
            resp.emit("end");
          },
        });
      }) as unknown as typeof http.request);

      const { job } = await e4.invoke({ ...base, providerId: "local", capabilityId: "pc.net.http", target: "http://127.0.0.1:19091", params: { method: "POST", path: "/fixture" } });
      const { job: done } = await e4.adminDecide(job.id, { decision: "approve", allowApprovedPrivate: true });
      expect(reqSpy).toHaveBeenCalledOnce();
      expect(done.executionState, mode).toBe(mode === "ok" ? "succeeded" : "unknown");
      if (mode === "oversize" || mode === "invalid") {
        expect(done.errorCode, mode).toBe("edge_withheld");
      }
    }
  });

  it("#6678: late result from network A ACKs without overwriting network B evidence; null epoch & TTL expiry project unverified", async () => {
    const f = fixture();
    const s = f.stream();
    const heartbeat = (networkEpoch: string | null) =>
      f.e.heartbeatMobileProvider({
        deviceId: "d",
        pairingEpoch: s.pairingEpoch,
        connectionEpoch: s.connectionEpoch,
        networkEpoch,
        canAcceptNewJob: true,
      });

    // 1) Approve jobA on network A ("office")
    heartbeat("office");
    const { job: jobA } = await f.e.invoke({ ...mob, idempotencyKey: "reach-A" });
    const leaseA = f.e.mobileApproval("d", jobA.id, fullDecision(f.e, jobA.id)).lease!;

    // 2) Switch to network B ("field") and report origin unreachable on B
    f.register("field");
    heartbeat("field");
    const { job: jobB } = await f.e.invoke({ ...mob, idempotencyKey: "reach-B" });
    const leaseB = f.e.mobileApproval("d", jobB.id, fullDecision(f.e, jobB.id, { grantTtlSec: 0, snapshotOverrides: { networkEpoch: "field" } })).lease!;
    const resB = f.e.mobileResult("d", jobB.id, {
      dispatchEpoch: leaseB.dispatchEpoch,
      state: "failed",
      errorCode: "edge_internal_error",
      targetReachable: { origin, status: "unreachable", networkEpoch: "field" },
    });
    expect(resB.deliveryAcked).toBe(true);
    expect(f.e.registry.get("device:d")?.availability.targetReachable[origin]).toMatchObject({
      status: "unreachable",
      networkEpoch: "field",
    });

    // 3) Late receipt from jobA on network A MUST ACK normally AND MUST NOT overwrite B's unreachable
    const resA = f.e.mobileResult("d", jobA.id, {
      dispatchEpoch: leaseA.dispatchEpoch,
      state: "succeeded",
      result: { status: 200 },
      targetReachable: { origin, status: "reachable", networkEpoch: "office" },
    });
    expect(resA.deliveryAcked).toBe(true);
    expect(f.e.registry.get("device:d")?.availability.targetReachable[origin]).toMatchObject({
      status: "unreachable",
      networkEpoch: "field",
    });

    // 4) Unrelated origin in targetReachable MUST NOT pollute other origins
    const { job: jobC } = await f.e.invoke({ ...mob, idempotencyKey: "reach-C" });
    const leaseC = f.e.mobileApproval("d", jobC.id, fullDecision(f.e, jobC.id, { grantTtlSec: 0, snapshotOverrides: { networkEpoch: "field" } })).lease!;
    f.e.mobileResult("d", jobC.id, {
      dispatchEpoch: leaseC.dispatchEpoch,
      state: "succeeded",
      result: { status: 200 },
      targetReachable: { origin: "https://other.invalid", status: "reachable", networkEpoch: "field" },
    });
    expect(f.e.registry.get("device:d")?.availability.targetReachable["https://other.invalid"]).toBeUndefined();

    // 5) Heartbeat with networkEpoch: null immediately projects unverified
    heartbeat(null);
    expect(f.e.registry.get("device:d")?.availability.targetReachable[origin]).toMatchObject({
      status: "unverified",
      networkEpoch: null,
    });

    // 6) Same network evidence expires to unverified after TTL even when heartbeats continue
    f.register("field");
    heartbeat("field");
    const { job: jobD } = await f.e.invoke({ ...mob, idempotencyKey: "reach-D" });
    const leaseD = f.e.mobileApproval("d", jobD.id, fullDecision(f.e, jobD.id, { grantTtlSec: 0, snapshotOverrides: { networkEpoch: "field" } })).lease!;
    f.e.mobileResult("d", jobD.id, {
      dispatchEpoch: leaseD.dispatchEpoch,
      state: "succeeded",
      result: { status: 200 },
      targetReachable: { origin, status: "reachable", networkEpoch: "field" },
    });
    expect(f.e.registry.get("device:d")?.availability.targetReachable[origin]?.status).toBe("reachable");
    f.advance(6 * 60_000);
    heartbeat("field");
    expect(f.e.registry.get("device:d")?.availability.targetReachable[origin]).toMatchObject({
      status: "unverified",
      networkEpoch: "field",
    });

    // 7) #6685 ①–③ & #6687: out-of-order same-network probe, mislabeled submission network, 24h delayed probe, and same-ms /claim vs /approval order
    const f2 = fixture();
    const s2 = f2.stream();
    const hb2 = (net: string | null) => f2.e.heartbeatMobileProvider({
      deviceId: "d", pairingEpoch: s2.pairingEpoch, connectionEpoch: s2.connectionEpoch, networkEpoch: net, canAcceptNewJob: true,
    });
    hb2("office");
    const { job: o1 } = await f2.e.invoke({ ...mob, idempotencyKey: "ord-1" });
    const l1 = f2.e.mobileApproval("d", o1.id, fullDecision(f2.e, o1.id, { grantTtlSec: 30 })).lease!;
    // Same-millisecond /claim on queued job o2 has higher monotonic issueSeq than o1
    const { job: o2 } = await f2.e.invoke({ ...mob, idempotencyKey: "ord-2" });
    expect(o2.executionState).toBe("queued");
    const l2 = f2.e.mobileClaimQueued("d", o2.id, o2.dispatchEpoch, "office").lease;
    f2.e.mobileResult("d", o2.id, { dispatchEpoch: l2.dispatchEpoch, state: "failed", errorCode: "edge_internal_error", targetReachable: { origin, status: "unreachable", networkEpoch: "office" } });
    const afterO2 = f2.e.registry.get("device:d")?.availability.targetReachable[origin];
    expect(afterO2?.status).toBe("unreachable");
    f2.advance(100);
    // Older o1 delivered later MUST NOT overwrite o2's unreachable
    expect(f2.e.mobileResult("d", o1.id, { dispatchEpoch: l1.dispatchEpoch, state: "succeeded", result: { status: 200 }, targetReachable: { origin, status: "reachable", networkEpoch: "office" } }).deliveryAcked).toBe(true);
    expect(f2.e.registry.get("device:d")?.availability.targetReachable[origin]).toEqual(afterO2);

    // Mislabeled submission network: job leased on office, switched to field, late receipt falsely labeled "field" MUST NOT overwrite field's unreachable
    const { job: mis } = await f2.e.invoke({ ...mob, idempotencyKey: "mis-1", params: { ...mob.params, path: "/mis" } });
    const lMis = f2.e.mobileApproval("d", mis.id, fullDecision(f2.e, mis.id, { grantTtlSec: 0 })).lease!;
    f2.advance(100);
    hb2("field");
    const { job: fld } = await f2.e.invoke({ ...mob, idempotencyKey: "fld-1", params: { ...mob.params, path: "/fld" } });
    const lFld = f2.e.mobileApproval("d", fld.id, fullDecision(f2.e, fld.id, { grantTtlSec: 0, snapshotOverrides: { networkEpoch: "field" } })).lease!;
    f2.e.mobileResult("d", fld.id, { dispatchEpoch: lFld.dispatchEpoch, state: "failed", errorCode: "edge_internal_error", targetReachable: { origin, status: "unreachable", networkEpoch: "field" } });
    const curField = f2.e.registry.get("device:d")?.availability.targetReachable[origin];
    f2.advance(100);
    expect(f2.e.mobileResult("d", mis.id, { dispatchEpoch: lMis.dispatchEpoch, state: "succeeded", result: { status: 200 }, targetReachable: { origin, status: "reachable", networkEpoch: "field" } }).deliveryAcked).toBe(true);
    expect(f2.e.registry.get("device:d")?.availability.targetReachable[origin]).toEqual(curField);

    // 24h delayed submission ACKs but NEVER makes an old probe look fresh
    const { job: oldJob } = await f2.e.invoke({ ...mob, idempotencyKey: "old-24h", params: { ...mob.params, path: "/old" } });
    const lOld = f2.e.mobileApproval("d", oldJob.id, fullDecision(f2.e, oldJob.id, { grantTtlSec: 0, snapshotOverrides: { networkEpoch: "field" } })).lease!;
    f2.advance(86_400_000);
    hb2("field");
    expect(f2.e.mobileResult("d", oldJob.id, { dispatchEpoch: lOld.dispatchEpoch, state: "succeeded", result: { status: 200 }, targetReachable: { origin, status: "reachable", networkEpoch: "field" } }).deliveryAcked).toBe(true);
    expect(f2.e.registry.get("device:d")?.availability.targetReachable[origin]?.status ?? "unverified").toBe("unverified");
  });
});
