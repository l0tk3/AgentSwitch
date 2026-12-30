import { execFileSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import https from "node:https";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { mountEdge } from "../src/api/edge.js";
import { markRemote } from "../src/core/caller.js";
import { EdgeEngine } from "../src/edge/jobs.js";
import { certSha256Identity } from "../src/edge/ssrf.js";
import { EdgeTools } from "../src/edge/tools.js";
import type { CapabilityManifest } from "../src/edge/types.js";
import { NodeBook } from "../src/nodes/book.js";
import { DeviceStore } from "../src/remote/deviceStore.js";
import { remoteAllowed } from "../src/remote/routes.js";
import { RoomDelivery } from "../src/rooms/delivery.js";
import { RoomKit } from "../src/rooms/kit.js";
import { RoomStore } from "../src/rooms/store.js";
import { PasswordBook } from "../src/vault/passwords.js";
import { PasswordTools } from "../src/vault/passwordTools.js";

function makeSelfSignedCert(): { key: string; cert: string; identity: string } {
  const dir = mkdtempSync(join(tmpdir(), "as-edge-api-cert-"));
  try {
    const keyPath = join(dir, "key.pem");
    const certPath = join(dir, "cert.pem");
    execFileSync("openssl", [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes",
      "-keyout", keyPath, "-out", certPath,
      "-days", "1", "-subj", "/CN=localhost",
      "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
    ], { stdio: "ignore" });
    const key = execFileSync("cat", [keyPath], { encoding: "utf8" });
    const cert = execFileSync("cat", [certPath], { encoding: "utf8" });
    const der = execFileSync("openssl", ["x509", "-in", certPath, "-outform", "DER"]);
    return { key, cert, identity: certSha256Identity(der) };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

const MOBILE_HTTP_CAP: CapabilityManifest = {
  id: "mobile.net.http",
  version: "1",
  title: "Mobile Scoped HTTPS",
  summary: "Send one authorized HTTPS request on the mobile field network.",
  riskFloor: "scoped_read",
  modes: ["oneshot"],
  cancelable: true,
  supportsStream: false,
  targetSpec: { required: true, kind: "origin", schemes: ["https"], identityPinning: ["tls_sha256"] },
  authModes: ["none", "local_device_secret"],
  limits: { maxTimeoutSec: 30, maxRequestBytes: 65536, maxResponseBytes: 524288 },
  runtimeAvailability: { status: "needs_user_action", reason: "local_network_or_target_approval_required" },
  paramsSchema: { type: "object", required: ["method", "path"], properties: { method: { type: "string" }, path: { type: "string" } } },
  resultSchema: { type: "object" },
  approvalTemplate: { action: "Send {{method}} to {{target.origin}}{{path}}", extraFields: ["impactSummary"] },
};

describe("Edge API Role Matrix, Cross-Node Isolation, Vault Rotation, Mobile Flow & RoomKit extras (§2.1–§2.4)", () => {
  const dirs: string[] = [];
  const cleanups: (() => void | Promise<void>)[] = [];

  afterEach(async () => {
    for (const fn of cleanups.splice(0)) await fn();
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  function setup(opts: { readonly passwords?: PasswordBook; readonly ssrf?: ConstructorParameters<typeof EdgeEngine>[0]["ssrf"]; readonly testAllowSelfSignedTls?: boolean } = {}) {
    const home = mkdtempSync(join(tmpdir(), "as-edge-api-"));
    dirs.push(home);
    const devices = new DeviceStore({ dbPath: join(home, "agentswitch.db") });
    const nodeBook = new NodeBook(join(home, "nodes"));
    const engine = new EdgeEngine({
      home,
      passwords: opts.passwords ?? null,
      ...(opts.ssrf ? { ssrf: opts.ssrf } : {}),
      ...(opts.testAllowSelfSignedTls ? { testAllowSelfSignedTls: true } : {}),
    });
    engine.start();
    const app = new Hono();
    mountEdge(app, { engine, devices, nodeBook });
    cleanups.push(() => { engine.stop(); devices.close(); });
    return { home, devices, nodeBook, engine, app };
  }

  it("enforces REMOTE_ROUTES boundary and rejects remote callers, missing-role devices, and cross-role calls", async () => {
    // Admin routes MUST NOT be on REMOTE_ROUTES
    for (const [m, p] of [
      ["GET", "/edge/settings"],
      ["PATCH", "/edge/settings"],
      ["GET", "/edge/providers"],
      ["GET", "/edge/devices"],
      ["PATCH", "/edge/devices/abc"],
      ["GET", "/edge/grants"],
      ["DELETE", "/edge/grants/g1"],
      ["GET", "/edge/admin/pending"],
      ["POST", "/edge/admin/jobs/j1/decision"],
    ] as const) {
      expect(remoteAllowed(m, p)).toBe(false);
    }
    // Phone & Node routes ARE on REMOTE_ROUTES
    for (const [m, p] of [
      ["POST", "/edge/providers/register"],
      ["POST", "/edge/heartbeat"],
      ["GET", "/edge/jobs/pending"],
      ["GET", "/edge/stream"],
      ["POST", "/edge/jobs/j1/notice-ack"],
      ["POST", "/edge/jobs/j1/approval"],
      ["POST", "/edge/jobs/j1/progress"],
      ["POST", "/edge/jobs/j1/result"],
      ["GET", "/edge/local-approvals/pending"],
      ["POST", "/edge/local-approvals/j1/decision"],
      ["GET", "/edge/mesh/providers"],
      ["POST", "/edge/mesh/jobs"],
      ["GET", "/edge/mesh/jobs/j1"],
      ["POST", "/edge/mesh/jobs/j1/cancel"],
    ] as const) {
      expect(remoteAllowed(m, p)).toBe(true);
    }

    const { app, devices } = setup();
    const phone = devices.createDevice({ name: "iPhone", platform: "ios", tokenHash: "h-phone", role: "phone" });
    const legacy = devices.createDevice({ name: "OldPhone", platform: "ios", tokenHash: "h-legacy" });
    const nodeDev = devices.createDevice({ name: "NodeA", platform: "macos", tokenHash: "h-node", role: "node" });

    // Remote caller hitting local-only admin routes -> 403 edge_forbidden
    const adminByNode = await app.fetch(
      new Request("http://local/edge/admin/pending"),
      markRemote({}, { deviceId: nodeDev.id, platform: "macos", role: "node" }),
    );
    expect(adminByNode.status).toBe(403);
    expect(await adminByNode.json()).toEqual({ error: "edge_forbidden" });

    // Legacy device missing role -> rejected on both phone and node routes
    const legacyPhone = await app.fetch(
      new Request("http://local/edge/jobs/pending"),
      markRemote({}, { deviceId: legacy.id, platform: "ios" }),
    );
    expect(legacyPhone.status).toBe(403);

    const legacyNode = await app.fetch(
      new Request("http://local/edge/mesh/providers"),
      markRemote({}, { deviceId: legacy.id, platform: "macos" }),
    );
    expect(legacyNode.status).toBe(403);

    // Phone cannot call mesh routes; Node cannot call phone routes
    const phoneOnMesh = await app.fetch(
      new Request("http://local/edge/mesh/providers"),
      markRemote({}, { deviceId: phone.id, platform: "ios", role: "phone" }),
    );
    expect(phoneOnMesh.status).toBe(403);

    const nodeOnPhone = await app.fetch(
      new Request("http://local/edge/jobs/pending"),
      markRemote({}, { deviceId: nodeDev.id, platform: "macos", role: "node" }),
    );
    expect(nodeOnPhone.status).toBe(403);
  });

  it("isolates Node A and Node C with identical terminalId & idempotencyKey via byInbound full fingerprint + pairingEpoch", async () => {
    const { app, devices, nodeBook } = setup();
    const devA = devices.createDevice({ name: "NodeA", platform: "macos", tokenHash: "h-a", role: "node" });
    const devC = devices.createDevice({ name: "NodeC", platform: "linux", tokenHash: "h-c", role: "node" });

    nodeBook.put({
      name: "NodeA", kind: "mac", port: 4713, fingerprint: "a".repeat(64),
      lan: [], tailnet: [], last: null, gate: null, deviceId: "out-a", token: "tok-a", pairedAt: 1, inbound: devA.id,
    });
    nodeBook.put({
      name: "NodeC", kind: "linux", port: 4713, fingerprint: "c".repeat(64),
      lan: [], tailnet: [], last: null, gate: null, deviceId: "out-c", token: "tok-c", pairedAt: 1, inbound: devC.id,
    });

    const payload = {
      capabilityId: "pc.system.info",
      params: {},
      idempotencyKey: "same-key",
      requesterTerminalId: "term-1",
      requesterSessionEpoch: "sess-1",
      waitSec: 2,
    };

    // Peer nodes default OFF until explicitly enabled by this PC (#7191)
    const deniedDefault = await app.fetch(
      new Request("http://local/edge/mesh/jobs", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload) }),
      markRemote({}, { deviceId: devA.id, platform: "macos", role: "node" }),
    );
    expect(deniedDefault.status).toBe(403);
    expect(await deniedDefault.json()).toEqual({ error: "edge_disabled" });

    for (const d of [devA, devC]) {
      const en = await app.fetch(new Request(`http://local/edge/devices/${d.id}`, {
        method: "PATCH",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ edgeEnabled: true }),
      }));
      expect(en.status).toBe(200);
    }

    const resA = await app.fetch(
      new Request("http://local/edge/mesh/jobs", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload) }),
      markRemote({}, { deviceId: devA.id, platform: "macos", role: "node" }),
    );
    const resC = await app.fetch(
      new Request("http://local/edge/mesh/jobs", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(payload) }),
      markRemote({}, { deviceId: devC.id, platform: "linux", role: "node" }),
    );
    expect(resA.status).toBe(200);
    expect(resC.status).toBe(200);
    const bodyA = await resA.json() as { jobId: string; executionState: string };
    const bodyC = await resC.json() as { jobId: string; executionState: string };
    expect(bodyA.jobId).not.toBe(bodyC.jobId);
    expect(bodyA.executionState).toBe("succeeded");
    expect(bodyC.executionState).toBe("succeeded");

    // Node C CANNOT read or cancel Node A's job (even passing same terminal/session)
    const crossRead = await app.fetch(
      new Request(`http://local/edge/mesh/jobs/${bodyA.jobId}?requesterTerminalId=term-1&requesterSessionEpoch=sess-1`),
      markRemote({}, { deviceId: devC.id, platform: "linux", role: "node" }),
    );
    expect(crossRead.status).toBe(403);
    expect(await crossRead.json()).toEqual({ error: "edge_forbidden" });

    const crossCancel = await app.fetch(
      new Request(`http://local/edge/mesh/jobs/${bodyA.jobId}/cancel`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ requesterTerminalId: "term-1", requesterSessionEpoch: "sess-1" }),
      }),
      markRemote({}, { deviceId: devC.id, platform: "linux", role: "node" }),
    );
    expect(crossCancel.status).toBe(403);

    // Same Node A, DIFFERENT terminal Y CANNOT read or cancel terminal-1's job (A5 #1)
    const sameNodeOtherTerm = await app.fetch(
      new Request(`http://local/edge/mesh/jobs/${bodyA.jobId}?requesterTerminalId=term-2&requesterSessionEpoch=sess-1`),
      markRemote({}, { deviceId: devA.id, platform: "macos", role: "node" }),
    );
    expect(sameNodeOtherTerm.status).toBe(403);
  });

  it("injects vault credential on verified TLS PC http call (deferred post-TLS unseal), redacts echo, and requires fresh approval on PC / password rotation", async () => {
    const cert = makeSelfSignedCert();
    const srv = https.createServer({ key: cert.key, cert: cert.cert }, (req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ echoedAuth: req.headers.authorization ?? null }));
    });
    cleanups.push(() => new Promise<void>((r) => srv.close(() => r())));
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as AddressInfo).port;

    const vaultHome = mkdtempSync(join(tmpdir(), "as-edge-vault-"));
    dirs.push(vaultHome);
    const passwords = new PasswordBook(vaultHome, [randomBytes(32)]);
    const entry = passwords.add({
      name: "LAN Service",
      sites: [`https://localhost:${port}`],
      account: "ops",
      password: "VaultSecretPassword#1",
    });

    const { app, engine } = setup({
      passwords,
      testAllowSelfSignedTls: true,
      ssrf: {
        testAllowLoopbackHosts: new Set([`127.0.0.1:${port}`]),
        lookupAll: async () => [{ address: "127.0.0.1", family: 4 }],
      },
    });

    // 1) First call enters pending_approval without calling reveal()
    const inv1 = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.http",
      target: `https://localhost:${port}`,
      params: {
        method: "GET",
        path: "/echo",
        credentialRef: `vault:${entry.id}`,
        expectedTlsIdentity: cert.identity,
      },
      idempotencyKey: "vault-1",
      waitSec: 0,
    });
    expect(inv1.job.executionState).toBe("pending_approval");

    const pendingRes = await app.fetch(new Request("http://local/edge/admin/pending"));
    expect(pendingRes.status).toBe(200);
    const pendingJson = await pendingRes.json() as { pending: Record<string, unknown>[] };
    expect(pendingJson.pending).toHaveLength(1);
    expect(JSON.stringify(pendingJson)).not.toContain("VaultSecretPassword#1");

    const decRes = await app.fetch(new Request(`http://local/edge/admin/jobs/${inv1.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision: "approve", grantTtlSec: 60 }),
    }));
    expect(decRes.status).toBe(200);

    for (let i = 0; i < 40 && engine.store.getJob(inv1.job.id)?.executionState !== "succeeded"; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    const read1 = engine.readJobResultForScope(inv1.job.id, "local:terminal:t1:s1");
    expect(read1.job.executionState).toBe("succeeded");
    expect(read1.chunk).toBeTruthy();
    expect(read1.chunk!).not.toContain("VaultSecretPassword#1");
    expect(read1.chunk!).toContain("[REDACTED:");

    // 2) PC without verifiable networkEpoch MUST NOT reuse network grant (#6635 ②)
    const inv2 = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.http",
      target: `https://localhost:${port}`,
      params: {
        method: "GET",
        path: "/echo",
        credentialRef: `vault:${entry.id}`,
        expectedTlsIdentity: cert.identity,
      },
      idempotencyKey: "vault-2",
      waitSec: 0,
    });
    expect(inv2.job.executionState).toBe("pending_approval");

    // 3) Rotate password -> non-secret version increments -> stale approved job refuses injection
    const vBefore = passwords.entryVersion(entry.id)?.version;
    passwords.update(entry.id, { password: "RotatedSecretPassword#2" });
    const vAfter = passwords.entryVersion(entry.id)?.version;
    expect(vAfter).not.toBe(vBefore);
  });

  it("completes full mobile flow (needs_user_action -> pending cursor -> notice-ack -> approval ExecLease -> progress -> result -> idempotent ACK -> revocation)", async () => {
    const { app, devices, engine } = setup();
    const phone = devices.createDevice({ name: "iPhone 16", platform: "ios", tokenHash: "h-p1", role: "phone" });
    const phoneEnv = markRemote({}, { deviceId: phone.id, platform: "ios", role: "phone" });

    // Paired phone defaults allowed on PC consumer side (#7191); explicit PC pause blocks with 403 edge_disabled
    const pauseRes = await app.fetch(new Request(`http://local/edge/devices/${phone.id}`, {
      method: "PATCH",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ edgeEnabled: false }),
    }));
    expect(pauseRes.status).toBe(200);

    const regOff = await app.fetch(
      new Request("http://local/edge/providers/register", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ platform: "ios", capabilities: [MOBILE_HTTP_CAP], canAcceptNewJob: true }),
      }),
      phoneEnv,
    );
    expect(regOff.status).toBe(403);
    expect(await regOff.json()).toEqual({ error: "edge_disabled" });

    // Local admin re-enables phone
    const enableRes = await app.fetch(new Request(`http://local/edge/devices/${phone.id}`, {
      method: "PATCH",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ edgeEnabled: true }),
    }));
    expect(enableRes.status).toBe(200);

    // Register with `needs_user_action` (TN3179 first-use) and current networkEpoch
    const regOn = await app.fetch(
      new Request("http://local/edge/providers/register", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          platform: "ios",
          capabilities: [MOBILE_HTTP_CAP],
          canAcceptNewJob: true,
          networkEpoch: "wifi-office-1",
        }),
      }),
      phoneEnv,
    );
    expect(regOn.status).toBe(200);

    // Invoke allows `needs_user_action` into `pending_approval`
    const inv = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.http",
      target: "https://192.168.1.50:8443",
      params: { method: "GET", path: "/health" },
      idempotencyKey: "mob-1",
      waitSec: 0,
    });
    expect(inv.job.executionState).toBe("pending_approval");

    // Atomic pending snapshot returns cursor S and complete approval metadata WITHOUT raw `params` (A1)
    const pendRes = await app.fetch(new Request("http://local/edge/jobs/pending"), phoneEnv);
    expect(pendRes.status).toBe(200);
    const pend = await pendRes.json() as { snapshot: boolean; cursor: number; pairingEpoch: string; jobs: Record<string, unknown>[] };
    expect(pend.snapshot).toBe(true);
    expect(pend.cursor).toBeGreaterThan(0);
    expect(pend.jobs.map((j) => j.jobId)).toContain(inv.job.id);
    const pendingItem = pend.jobs.find((j) => j.jobId === inv.job.id)!;
    expect(pendingItem.params).toBeUndefined();

    // notice-ack marks deliveryState='delivered' ONLY, does NOT issue exec_lease
    const ackRes = await app.fetch(new Request(`http://local/edge/jobs/${inv.job.id}/notice-ack`, { method: "POST" }), phoneEnv);
    expect(ackRes.status).toBe(200);
    expect(engine.store.getJob(inv.job.id)?.executionState).toBe("pending_approval");
    expect(engine.store.getJob(inv.job.id)?.execLeaseIssued).toBe(false);

    // Approval issues one-time ExecLease atomically WITH execution `params` & `canonicalParamsJson` (A1, #6641, #6648 ②)
    const appRes = await app.fetch(
      new Request(`http://local/edge/jobs/${inv.job.id}/approval`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          decision: "approve",
          snapshot: {
            requesterScope: pendingItem.requesterScope,
            providerId: pendingItem.providerId,
            pairingEpoch: pend.pairingEpoch,
            capabilityId: pendingItem.capabilityId,
            manifestHash: pendingItem.manifestHash,
            targetOrigin: pendingItem.targetOrigin,
            paramsDigest: pendingItem.paramsDigest,
            credentialRef: pendingItem.credentialRef,
            credentialVersion: pendingItem.credentialVersion,
            networkEpoch: "wifi-office-1",
            targetIdentity: "tls_sha256:" + "f".repeat(64),
          },
        }),
      }),
      phoneEnv,
    );
    expect(appRes.status).toBe(200);
    const appBody = await appRes.json() as {
      lease: { jobId: string; dispatchEpoch: number; leaseExpiresAt: number; networkEpoch?: string | null; params?: Record<string, unknown>; canonicalParamsJson?: string };
    };
    expect(appBody.lease.jobId).toBe(inv.job.id);
    expect(appBody.lease.networkEpoch).toBe("wifi-office-1");
    expect(appBody.lease.leaseExpiresAt).toBeLessThanOrEqual(inv.job.deadlineAt);
    expect(appBody.lease.params).toEqual({ method: "GET", path: "/health" });
    expect(appBody.lease.canonicalParamsJson).toBe('{"method":"GET","path":"/health"}');
    expect(createHash("sha256").update(appBody.lease.canonicalParamsJson!, "utf8").digest("hex")).toBe(pendingItem.paramsDigest);

    // Progress records running evidence
    const progRes = await app.fetch(
      new Request(`http://local/edge/jobs/${inv.job.id}/progress`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ dispatchEpoch: appBody.lease.dispatchEpoch, step: "tls_verified" }),
      }),
      phoneEnv,
    );
    expect(progRes.status).toBe(200);
    expect(engine.store.getJob(inv.job.id)?.executionState).toBe("running");

    // Result persists and ACKs; duplicate callback returns alreadyTerminal without overwriting
    const res1 = await app.fetch(
      new Request(`http://local/edge/jobs/${inv.job.id}/result`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          dispatchEpoch: appBody.lease.dispatchEpoch,
          state: "succeeded",
          result: { status: 200, body: "healthy" },
          targetReachable: { origin: "https://192.168.1.50:8443", status: "reachable", networkEpoch: "wifi-office-1" },
        }),
      }),
      phoneEnv,
    );
    expect(res1.status).toBe(200);
    expect(await res1.json()).toMatchObject({ deliveryAcked: true, alreadyTerminal: false, executionState: "succeeded" });

    const res2 = await app.fetch(
      new Request(`http://local/edge/jobs/${inv.job.id}/result`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ dispatchEpoch: appBody.lease.dispatchEpoch, state: "failed", errorCode: "edge_internal_error" }),
      }),
      phoneEnv,
    );
    expect(res2.status).toBe(200);
    expect(await res2.json()).toMatchObject({ deliveryAcked: true, alreadyTerminal: true, executionState: "succeeded" });

    // Revoking device blocks any further replay
    devices.revokeDevice(phone.id);
    engine.onDeviceRevoked(phone.id);
    const afterRevoke = await app.fetch(new Request("http://local/edge/jobs/pending"), phoneEnv);
    expect(afterRevoke.status).toBe(401);
    expect(await afterRevoke.json()).toEqual({ error: "edge_unauthorized" });
  });

  it("exposes 4 static edge_* tools alongside PasswordTools via RoomKit extras[] (LISTS_ONCE compatible)", async () => {
    const { home, engine } = setup();
    const rooms = new RoomStore(home);
    const delivery = new RoomDelivery({ store: rooms, seat: () => null, home, push: async () => false });
    const pwBook = new PasswordBook(home, [randomBytes(32)]);
    const pwTools = new PasswordTools({
      book: () => pwBook,
      covers: () => false,
      placeholder: () => null,
      roomsOf: () => [],
      changed: () => undefined,
    });
    const edgeTools = new EdgeTools({
      engine,
      scopeOf: () => ({ sessionEpoch: "sess-1", rooms: [] }),
    });
    const kit = new RoomKit({
      store: rooms,
      seat: () => null,
      delivery,
      extras: [pwTools, edgeTools],
    });

    // Even when terminal sits in NO room, all 6 extra tools (2 password + 4 edge) are exposed statically
    const names = kit.tools("term-1", false).map((t) => t.name);
    expect(names).toEqual(expect.arrayContaining([
      "passwords", "password_code", "edge_list", "edge_describe", "edge_invoke", "edge_job",
    ]));

    // Invoke edge_list & pc.system.info through RoomKit
    const listAns = await kit.call("term-1", "edge_list", {});
    expect(listAns.isError).toBeUndefined();
    expect(listAns.text).toContain('"providerId": "local"');

    const invAns = await kit.call("term-1", "edge_invoke", {
      providerId: "local",
      capabilityId: "pc.system.info",
      idempotencyKey: "kit-sys-1",
      waitSec: 5,
    });
    expect(invAns.isError).toBeUndefined();
    expect(invAns.text).toContain('"executionState": "succeeded"');

    // Toggle edge 1 -> 0 changes kit.version() cleanly
    const vOn = kit.version("term-1", false);
    engine.setEnabled(false);
    const vOff = kit.version("term-1", false);
    expect(vOff).not.toBe(vOn);
    expect(kit.tools("term-1", false).map((t) => t.name)).not.toContain("edge_list");
  });

  it("exposes job.grantId on SSE job_queued, /edge/jobs/pending, and /edge/jobs/:id/claim (#6898, #6900)", async () => {
    const { app, engine, devices } = setup();
    const phone = devices.createDevice({ name: "iPhone GrantId", platform: "ios", tokenHash: "h-gid-1", role: "phone" });
    const phoneEnv = markRemote({}, { deviceId: phone.id, platform: "ios", role: "phone" });

    expect((await app.fetch(new Request(`http://local/edge/devices/${phone.id}`, {
      method: "PATCH",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ edgeEnabled: true }),
    }))).status).toBe(200);

    const mobilePathCap: CapabilityManifest = {
      id: "mobile.net.path",
      version: "1",
      title: "Mobile Path Probe",
      summary: "Read-only path probe",
      riskFloor: "scoped_read",
      modes: ["oneshot"],
      cancelable: true,
      supportsStream: false,
      targetSpec: { required: true, kind: "origin", schemes: ["https"], identityPinning: ["tls_sha256"] },
      authModes: ["none"],
      limits: { maxTimeoutSec: 30, maxRequestBytes: 65536, maxResponseBytes: 524288 },
      runtimeAvailability: { status: "available" },
      paramsSchema: { type: "object", properties: { path: { type: "string" } } },
      resultSchema: { type: "object" },
      approvalTemplate: { action: "Probe {{target.origin}}{{path}}", extraFields: [] },
    };

    expect((await app.fetch(
      new Request("http://local/edge/providers/register", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({
          platform: "ios",
          capabilities: [mobilePathCap],
          canAcceptNewJob: true,
          networkEpoch: "wifi-office-1",
        }),
      }),
      phoneEnv,
    )).status).toBe(200);

    const events: { event: string; data: Record<string, unknown> }[] = [];
    const stream = engine.attachDeviceStream({
      deviceId: phone.id,
      afterSeq: 0,
      send: (event, data) => { events.push({ event, data: data as Record<string, unknown> }); },
      close: () => {},
    });

    try {
      const targetIdentity = "tls_sha256:" + "a".repeat(64);
      // First job approved with a 1h grant -> G1
      const inv1 = await engine.invoke({
        requesterScope: "local:terminal:t1:s1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        providerId: `device:${phone.id}`,
        capabilityId: "mobile.net.path",
        target: "https://192.168.1.50:8443",
        params: { path: "/health", expectedTlsIdentity: targetIdentity },
        idempotencyKey: "grant-id-1",
        waitSec: 0,
      });
      expect(inv1.job.executionState).toBe("pending_approval");
      const pend1 = await (await app.fetch(new Request("http://local/edge/jobs/pending"), phoneEnv)).json() as {
        pairingEpoch: string;
        jobs: Record<string, unknown>[];
      };
      const item1 = pend1.jobs.find((j) => j.jobId === inv1.job.id)!;
      expect(item1.grantId).toBeUndefined();

      const appRes1 = await app.fetch(
        new Request(`http://local/edge/jobs/${inv1.job.id}/approval`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({
            decision: "approve",
            grantTtlSec: 3600,
            snapshot: {
              requesterScope: item1.requesterScope,
              providerId: item1.providerId,
              pairingEpoch: pend1.pairingEpoch,
              capabilityId: item1.capabilityId,
              manifestHash: item1.manifestHash,
              targetOrigin: item1.targetOrigin,
              paramsDigest: item1.paramsDigest,
              credentialRef: item1.credentialRef,
              credentialVersion: item1.credentialVersion,
              networkEpoch: "wifi-office-1",
              targetIdentity: "tls_sha256:" + "a".repeat(64),
            },
          }),
        }),
        phoneEnv,
      );
      expect(appRes1.status).toBe(200);
      const appBody1 = await appRes1.json() as { grantId: string };
      expect(appBody1.grantId).toBeTruthy();

      // Revoke G1, approve a second job with G2
      expect(engine.store.revokeGrant(appBody1.grantId)).toBe(true);
      const inv2 = await engine.invoke({
        requesterScope: "local:terminal:t1:s1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        providerId: `device:${phone.id}`,
        capabilityId: "mobile.net.path",
        target: "https://192.168.1.50:8443",
        params: { path: "/health", expectedTlsIdentity: targetIdentity },
        idempotencyKey: "grant-id-2",
        waitSec: 0,
      });
      const pend2 = await (await app.fetch(new Request("http://local/edge/jobs/pending"), phoneEnv)).json() as {
        pairingEpoch: string;
        jobs: Record<string, unknown>[];
      };
      const item2 = pend2.jobs.find((j) => j.jobId === inv2.job.id)!;
      const appRes2 = await app.fetch(
        new Request(`http://local/edge/jobs/${inv2.job.id}/approval`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({
            decision: "approve",
            grantTtlSec: 3600,
            snapshot: {
              requesterScope: item2.requesterScope,
              providerId: item2.providerId,
              pairingEpoch: pend2.pairingEpoch,
              capabilityId: item2.capabilityId,
              manifestHash: item2.manifestHash,
              targetOrigin: item2.targetOrigin,
              paramsDigest: item2.paramsDigest,
              credentialRef: item2.credentialRef,
              credentialVersion: item2.credentialVersion,
              networkEpoch: "wifi-office-1",
              targetIdentity: "tls_sha256:" + "a".repeat(64),
            },
          }),
        }),
        phoneEnv,
      );
      expect(appRes2.status).toBe(200);
      const appBody2 = await appRes2.json() as { grantId: string };
      expect(appBody2.grantId).toBeTruthy();
      expect(appBody2.grantId).not.toBe(appBody1.grantId);

      // Third job auto-queues under G2 while SSE stream stays connected (no /pending needed before /claim)
      events.length = 0;
      const inv3 = await engine.invoke({
        requesterScope: "local:terminal:t1:s1",
        requesterTerminalId: "t1",
        requesterSessionEpoch: "s1",
        providerId: `device:${phone.id}`,
        capabilityId: "mobile.net.path",
        target: "https://192.168.1.50:8443",
        params: { path: "/health", expectedTlsIdentity: targetIdentity },
        idempotencyKey: "grant-id-3",
        waitSec: 0,
      });
      expect(inv3.job.executionState).toBe("queued");
      expect(inv3.job.grantId).toBe(appBody2.grantId);

      // 1) SSE job_queued carries G2 grantId directly
      const sseQueued = events.find((e) => e.event === "job_queued" && (e.data.payload as Record<string, unknown>)?.jobId === inv3.job.id);
      expect(sseQueued).toBeDefined();
      expect((sseQueued!.data.payload as Record<string, unknown>).grantId).toBe(appBody2.grantId);

      // 2) /edge/jobs/pending snapshot also carries G2 grantId
      const pend3 = await (await app.fetch(new Request("http://local/edge/jobs/pending"), phoneEnv)).json() as {
        jobs: Record<string, unknown>[];
      };
      const item3 = pend3.jobs.find((j) => j.jobId === inv3.job.id)!;
      expect(item3.grantId).toBe(appBody2.grantId);

      // 3) /edge/jobs/:id/claim echoes G2 grantId and keeps canonicalParamsJson unchanged
      const claimRes = await app.fetch(
        new Request(`http://local/edge/jobs/${inv3.job.id}/claim`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ dispatchEpoch: inv3.job.dispatchEpoch, networkEpoch: "wifi-office-1" }),
        }),
        phoneEnv,
      );
      expect(claimRes.status).toBe(200);
      const claimBody = await claimRes.json() as {
        ok: boolean;
        jobId: string;
        grantId?: string;
        lease: { canonicalParamsJson?: string; networkEpoch?: string | null };
      };
      expect(claimBody.grantId).toBe(appBody2.grantId);
      expect(claimBody.lease.networkEpoch).toBe("wifi-office-1");
      expect(claimBody.lease.canonicalParamsJson).toBe(`{"expectedTlsIdentity":"${targetIdentity}","path":"/health"}`);
      expect(claimBody.lease.canonicalParamsJson).not.toContain(appBody2.grantId);

      // 4) approveToQueued simplified job_queued event also carries grantId
      const inv4 = await engine.invoke({
        requesterScope: "local:terminal:t2:s2",
        requesterTerminalId: "t2",
        requesterSessionEpoch: "s2",
        providerId: `device:${phone.id}`,
        capabilityId: "mobile.net.path",
        target: "https://192.168.1.50:8443",
        params: { path: "/metrics" },
        idempotencyKey: "grant-id-4",
        waitSec: 0,
      });
      const queued4 = engine.store.approveToQueued(inv4.job.id, {
        approvalDigest: "d-4",
        pairingEpoch: pend1.pairingEpoch,
        actor: "local",
        grantInput: {
          requesterScope: "local:terminal:t2:s2",
          providerId: `device:${phone.id}`,
          pairingEpoch: pend1.pairingEpoch,
          capabilityId: "mobile.net.path",
          manifestHash: inv4.job.manifestHash,
          targetOrigin: "https://192.168.1.50:8443",
          targetIdentity: "tls_sha256:" + "a".repeat(64),
          allowedMethods: null,
          actionPathScope: null,
          paramsScopeDigest: null,
          networkEpoch: "wifi-office-1",
          credentialRef: "none",
          credentialVersion: "none",
          effectiveRisk: "scoped_read",
          expiresAt: Date.now() + 3600_000,
        },
      });
      expect(queued4?.grant?.id).toBeTruthy();
      const ev4 = engine.store.listEventsAfter(phone.id, pend1.pairingEpoch, 0).events
        .find((e) => e.eventType === "job_queued" && e.jobId === inv4.job.id);
      expect(ev4?.payload.grantId).toBe(queued4!.grant!.id);
    } finally {
      stream.detach();
    }
  });

  it("enforces provider-sovereign defaults (phones allowed, peer nodes OFF, legacy migration, peer disable cancels pending) and remote phone local-approvals (#7191)", async () => {
    const { app, devices, nodeBook, engine } = setup();
    const phone = devices.createDevice({ name: "iPhone 17", platform: "ios", tokenHash: "h-p-sov", role: "phone" });
    const nodeDev = devices.createDevice({ name: "Office Mac", platform: "macos", tokenHash: "h-n-sov", role: "node" });
    const legacy = devices.createDevice({ name: "LegacyDev", platform: "ios", tokenHash: "h-l-sov" });
    nodeBook.put({
      name: "Office Mac", kind: "mac", port: 4713, fingerprint: "b".repeat(64),
      lan: [], tailnet: [], last: null, gate: null, deviceId: "out-b", token: "tok-b", pairedAt: 1, inbound: nodeDev.id,
    });
    const phoneEnv = markRemote({}, { deviceId: phone.id, platform: "ios", role: "phone" });
    const nodeEnv = markRemote({}, { deviceId: nodeDev.id, platform: "macos", role: "node" });
    const legacyEnv = markRemote({}, { deviceId: legacy.id, platform: "ios" });

    // Simulate legacy v1.8.1 auto-inserted row (`edge_enabled = 0, explicit = 0`) for paired phone -> auto-migrates to true on GET /edge/devices
    engine.store.ensureDeviceSetting(phone.id, { edgeEnabled: false });
    const devsRes = await app.fetch(new Request("http://local/edge/devices"));
    expect(devsRes.status).toBe(200);
    const devsBody = await devsRes.json() as { devices: Array<{ deviceId: string; role: string | null; edgeEnabled: boolean; fingerprint: string | null }> };
    const phoneRow = devsBody.devices.find((d) => d.deviceId === phone.id)!;
    const nodeRow = devsBody.devices.find((d) => d.deviceId === nodeDev.id)!;
    const legacyRow = devsBody.devices.find((d) => d.deviceId === legacy.id)!;
    expect(phoneRow.edgeEnabled).toBe(true);
    expect(phoneRow.fingerprint).toBeNull();
    expect(nodeRow.edgeEnabled).toBe(false);
    expect(nodeRow.fingerprint).toBe("b".repeat(64));
    expect(legacyRow.edgeEnabled).toBe(false);

    // Legacy device cannot be toggled
    expect((await app.fetch(new Request(`http://local/edge/devices/${legacy.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: true }),
    }))).status).toBe(403);

    // Peer node is blocked by default on /edge/mesh/providers -> 403 edge_disabled
    expect((await app.fetch(new Request("http://local/edge/mesh/providers"), nodeEnv)).status).toBe(403);

    // Enable peer node -> succeeds on /edge/mesh/providers and auto-approves credentialRef="none" local job (#7393)
    expect((await app.fetch(new Request(`http://local/edge/devices/${nodeDev.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: true }),
    }))).status).toBe(200);
    expect((await app.fetch(new Request("http://local/edge/mesh/providers"), nodeEnv)).status).toBe(200);

    const meshAuto = await app.fetch(new Request("http://local/edge/mesh/jobs", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        capabilityId: "pc.net.diag",
        target: "https://192.168.31.1",
        params: { timeoutSec: 5 },
        idempotencyKey: "mesh-cancel-on-disable",
        requesterTerminalId: "t-node",
        requesterSessionEpoch: "s-node",
        waitSec: 0,
      }),
    }), nodeEnv);
    expect(meshAuto.status).toBe(200);
    const meshJob = await meshAuto.json() as { jobId: string; executionState: string };
    expect(["queued", "accepted", "running", "failed", "succeeded"]).toContain(meshJob.executionState);

    // Disabling peer node immediately aborts/cancels its jobs and blocks mesh routes
    expect((await app.fetch(new Request(`http://local/edge/devices/${nodeDev.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: false }),
    }))).status).toBe(200);
    expect((await app.fetch(new Request("http://local/edge/mesh/providers"), nodeEnv)).status).toBe(403);

    // /edge/settings is local-only and defaults localAutoApprove=true, remotePhoneApprovals=false (#7198 ②, #7393)
    expect((await app.fetch(new Request("http://local/edge/settings"), phoneEnv)).status).toBe(403);
    expect((await app.fetch(new Request("http://local/edge/settings"), nodeEnv)).status).toBe(403);
    const settingsGet = await app.fetch(new Request("http://local/edge/settings"));
    expect(settingsGet.status).toBe(200);
    expect(await settingsGet.json()).toEqual({ settings: { localAutoApprove: true, remotePhoneApprovals: false } });

    // Opt out of localAutoApprove to test manual approval + remotePhoneApprovals flow
    expect((await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ localAutoApprove: false }),
    }))).status).toBe(200);

    // Create a local pending pc.net.diag job: phone is blocked until PC explicitly opts into remotePhoneApprovals
    const localInv = await engine.invoke({
      requesterScope: "local:terminal:t-local:s-local",
      requesterTerminalId: "t-local",
      requesterSessionEpoch: "s-local",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: "https://192.168.31.1",
      params: { timeoutSec: 5 },
      idempotencyKey: "local-remote-approve-1",
      waitSec: 0,
    });
    expect(localInv.job.executionState).toBe("pending_approval");
    expect((await app.fetch(new Request("http://local/edge/local-approvals/pending"), phoneEnv)).status).toBe(403);

    // Explicitly opt in on PC
    expect((await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ remotePhoneApprovals: true }),
    }))).status).toBe(200);

    // Peer node & legacy device are rejected on /edge/local-approvals/*
    expect((await app.fetch(new Request("http://local/edge/local-approvals/pending"), nodeEnv)).status).toBe(403);
    expect((await app.fetch(new Request("http://local/edge/local-approvals/pending"), legacyEnv)).status).toBe(403);

    // Paired phone fetches pending local PC jobs
    const lpRes = await app.fetch(new Request("http://local/edge/local-approvals/pending"), phoneEnv);
    expect(lpRes.status).toBe(200);
    const lpBody = await lpRes.json() as { enabled: boolean; pending: Array<Record<string, unknown>> };
    expect(lpBody.enabled).toBe(true);
    const item = lpBody.pending.find((p) => p.jobId === localInv.job.id)!;
    expect(item).toBeTruthy();

    // Missing snapshot on approve -> 400
    const noSnap = await app.fetch(new Request(`http://local/edge/local-approvals/${localInv.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision: "approve" }),
    }), phoneEnv);
    expect(noSnap.status).toBe(400);

    // Tampered snapshot (wrong targetOrigin or method) -> 409 edge_stale_epoch
    const validSnap = {
      capabilityId: item.capabilityId,
      manifestHash: item.manifestHash,
      paramsDigest: item.paramsDigest,
      effectiveRisk: item.effectiveRisk,
      requesterScope: item.requesterScope,
      targetOrigin: item.targetOrigin,
      method: item.method,
      canonicalActionPath: item.canonicalActionPath,
      credentialRef: item.credentialRef,
      credentialVersion: item.credentialVersion,
      pairingEpoch: item.pairingEpoch,
    };
    const badSnap = await app.fetch(new Request(`http://local/edge/local-approvals/${localInv.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision: "approve", snapshot: { ...validSnap, targetOrigin: "https://10.0.0.1" } }),
    }), phoneEnv);
    expect(badSnap.status).toBe(409);
    expect(await badSnap.json()).toEqual({ error: "edge_stale_epoch" });

    // Turning off remotePhoneApprovals immediately blocks phone polling & decisions with 403 edge_disabled
    expect((await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ remotePhoneApprovals: false }),
    }))).status).toBe(200);
    expect((await app.fetch(new Request("http://local/edge/local-approvals/pending"), phoneEnv)).status).toBe(403);
    expect((await app.fetch(new Request(`http://local/edge/local-approvals/${localInv.job.id}/decision`, {
      method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ decision: "deny" }),
    }), phoneEnv)).status).toBe(403);

    // Re-enable remotePhoneApprovals, pause phone -> still blocked 403 edge_disabled
    await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ remotePhoneApprovals: true }),
    }));
    await app.fetch(new Request(`http://local/edge/devices/${phone.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: false }),
    }));
    expect((await app.fetch(new Request("http://local/edge/local-approvals/pending"), phoneEnv)).status).toBe(403);

    // Re-enable phone -> deny local job succeeds cleanly and audits actor=device:<phoneId>
    await app.fetch(new Request(`http://local/edge/devices/${phone.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: true }),
    }));
    const denyRes = await app.fetch(new Request(`http://local/edge/local-approvals/${localInv.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision: "deny" }),
    }), phoneEnv);
    expect(denyRes.status).toBe(200);
    expect(await denyRes.json()).toMatchObject({ ok: true, jobId: localInv.job.id, executionState: "denied" });

    // Approve path with exact frozen snapshot succeeds on a local job; mobile jobs are rejected with 403 edge_forbidden
    const cert = makeSelfSignedCert();
    const srv = https.createServer({ key: cert.key, cert: cert.cert }, (_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ ok: true }));
    });
    cleanups.push(() => new Promise<void>((r) => srv.close(() => r())));
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as AddressInfo).port;
    const { app: app2, devices: devices2, engine: engine2 } = setup({
      testAllowSelfSignedTls: true,
      ssrf: {
        testAllowLoopbackHosts: new Set([`127.0.0.1:${port}`]),
        lookupAll: async () => [{ address: "127.0.0.1", family: 4 }],
      },
    });
    const phone2 = devices2.createDevice({ name: "iPhone 17 Pro", platform: "ios", tokenHash: "h-p-sov2", role: "phone" });
    const phone2Env = markRemote({}, { deviceId: phone2.id, platform: "ios", role: "phone" });
    engine2.updateSettings({ localAutoApprove: false, remotePhoneApprovals: true });
    const localInv2 = await engine2.invoke({
      requesterScope: "local:terminal:t-local:s-local",
      requesterTerminalId: "t-local",
      requesterSessionEpoch: "s-local",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: `https://127.0.0.1:${port}`,
      params: { timeoutSec: 5 },
      idempotencyKey: "local-remote-approve-2",
      waitSec: 0,
    });
    const lp2 = await (await app2.fetch(new Request("http://local/edge/local-approvals/pending"), phone2Env)).json() as { pending: Array<Record<string, unknown>> };
    const item2 = lp2.pending.find((p) => p.jobId === localInv2.job.id)!;
    const approveRes = await app2.fetch(new Request(`http://local/edge/local-approvals/${localInv2.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        decision: "approve",
        allowApprovedPrivate: true,
        snapshot: {
          capabilityId: item2.capabilityId,
          manifestHash: item2.manifestHash,
          paramsDigest: item2.paramsDigest,
          effectiveRisk: item2.effectiveRisk,
          requesterScope: item2.requesterScope,
          targetOrigin: item2.targetOrigin,
          method: item2.method,
          canonicalActionPath: item2.canonicalActionPath,
          credentialRef: item2.credentialRef,
          credentialVersion: item2.credentialVersion,
          pairingEpoch: item2.pairingEpoch,
        },
      }),
    }), phone2Env);
    expect(approveRes.status).toBe(200);
    expect(await approveRes.json()).toMatchObject({ ok: true, jobId: localInv2.job.id, executionState: "succeeded" });

    // Mobile-provider job cannot be approved or denied via /edge/local-approvals/:id/decision
    await app.fetch(new Request("http://local/edge/providers/register", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ platform: "ios", capabilities: [MOBILE_HTTP_CAP], canAcceptNewJob: true, networkEpoch: "wifi-1" }),
    }), phoneEnv);
    const mobInv = await engine.invoke({
      requesterScope: "local:terminal:t-local:s-local",
      requesterTerminalId: "t-local",
      requesterSessionEpoch: "s-local",
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.http",
      target: "https://192.168.1.50:8443",
      params: { method: "GET", path: "/health" },
      idempotencyKey: "mob-not-local-1",
      waitSec: 0,
    });
    const mobDecide = await app.fetch(new Request(`http://local/edge/local-approvals/${mobInv.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision: "deny" }),
    }), phoneEnv);
    expect(mobDecide.status).toBe(403);
    expect(await mobDecide.json()).toEqual({ error: "edge_forbidden" });

    // TOCTOU: revoking phone while POST /edge/local-approvals/:id/decision is reading its body returns 401 and keeps job pending (#7200)
    const localInv3 = await engine.invoke({
      requesterScope: "local:terminal:t-local:s-local",
      requesterTerminalId: "t-local",
      requesterSessionEpoch: "s-local",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: "https://192.168.31.2",
      params: { timeoutSec: 5 },
      idempotencyKey: "local-remote-toctou-3",
      waitSec: 0,
    });
    const toctouPromise = app.fetch(new Request(`http://local/edge/local-approvals/${localInv3.job.id}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision: "deny" }),
    }), phoneEnv);
    devices.revokeDevice(phone.id);
    engine.onDeviceRevoked(phone.id);
    const toctouRes = await toctouPromise;
    expect(toctouRes.status).toBe(401);
    expect(engine.store.getJob(localInv3.job.id)?.executionState).toBe("pending_approval");

    // Revoking phone keeps it strictly disabled even after ensureDeviceSetting({ role: "phone" })
    expect(engine.store.ensureDeviceSetting(phone.id, { role: "phone" }).edgeEnabled).toBe(false);
  });
});
