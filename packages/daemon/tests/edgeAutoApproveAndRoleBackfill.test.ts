/** Tests for #7393 (per-node switch auto-approve without per-request popups) & #7397 (zero-repair legacy role backfill). */

import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import https from "node:https";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it, vi } from "vitest";
import { mountEdge } from "../src/api/edge.js";
import { markRemote } from "../src/core/caller.js";
import { EdgeEngine } from "../src/edge/jobs.js";
import { PcProvider } from "../src/edge/pcProvider.js";
import { NodeBook } from "../src/nodes/book.js";
import { backfillLegacyDeviceRoles, DeviceStore } from "../src/remote/deviceStore.js";
import { PasswordBook } from "../src/vault/passwords.js";

function makeSelfSignedCert(): { key: string; cert: string } {
  const dir = mkdtempSync(join(tmpdir(), "as-edge-auto-cert-"));
  try {
    const keyPath = join(dir, "key.pem");
    const certPath = join(dir, "cert.pem");
    execFileSync("openssl", [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes",
      "-keyout", keyPath, "-out", certPath,
      "-days", "1", "-subj", "/CN=localhost",
      "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
    ], { stdio: "ignore" });
    return {
      key: execFileSync("cat", [keyPath], { encoding: "utf8" }),
      cert: execFileSync("cat", [certPath], { encoding: "utf8" }),
    };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("Edge Auto-Approve (#7393) & Legacy Device Role Backfill (#7397)", () => {
  const cleanups: Array<() => void | Promise<void>> = [];

  afterEach(async () => {
    vi.restoreAllMocks();
    while (cleanups.length) {
      await cleanups.pop()!();
    }
  });

  function setup(opts: {
    readonly ssrf?: { readonly lookupAll?: (h: string) => Promise<readonly { address: string; family: 4 | 6 }[]>; readonly testAllowLoopbackHosts?: ReadonlySet<string> };
    readonly testAllowSelfSignedTls?: boolean;
    readonly withVault?: boolean;
  } = {}) {
    const home = mkdtempSync(join(tmpdir(), "as-edge-auto-"));
    const devices = new DeviceStore({ dbPath: join(home, "agentswitch.db") });
    const nodeBook = new NodeBook(join(home, "nodes.json"));
    const passwords = opts.withVault ? new PasswordBook(home, [Buffer.alloc(32, 7)]) : null;
    const engine = new EdgeEngine({
      home,
      passwords,
      ...(opts.ssrf ? { ssrf: opts.ssrf } : {}),
      ...(opts.testAllowSelfSignedTls ? { testAllowSelfSignedTls: true } : {}),
    });
    engine.start();
    const app = new Hono();
    mountEdge(app, { engine, devices, nodeBook });
    cleanups.push(() => {
      engine.stop();
      devices.close();
      rmSync(home, { recursive: true, force: true });
    });
    return { home, app, devices, nodeBook, engine, passwords };
  }

  it("#7397: backfills active legacy phones & inbound peer nodes without re-pairing while keeping unknown/revoked/paused safe", async () => {
    const { app, devices, nodeBook, engine } = setup();

    const legacyIphone = devices.createDevice({ name: "iPhone", platform: "ios", tokenHash: "h-ios" });
    const legacyIpad = devices.createDevice({ name: "iPad", platform: "ipados", tokenHash: "h-ipados" });
    const legacyPixel = devices.createDevice({ name: "Pixel 6a", platform: "android", tokenHash: "h-and" });
    const pausedPhone = devices.createDevice({ name: "Paused Android", platform: "android", tokenHash: "h-paused" });
    const legacyPeerMac = devices.createDevice({ name: "Office Mac", platform: "macos", tokenHash: "h-peer-mac" });
    const inboundLabeledIos = devices.createDevice({ name: "Peer Inbound", platform: "ios", tokenHash: "h-peer-ios" });
    const orphanMac = devices.createDevice({ name: "Orphan Mac", platform: "macos", tokenHash: "h-orphan-mac" });
    const revokedPhone = devices.createDevice({ name: "Old iPhone", platform: "ios", tokenHash: "h-revoked" });
    const existingPhone = devices.createDevice({ name: "Explicit Phone", platform: "ios", tokenHash: "h-existing", role: "phone" });

    // Explicitly paused legacy phone keeps explicit=1, edge_enabled=0
    engine.store.setDeviceEnabled(pausedPhone.id, false);
    // Legacy auto-inserted row with explicit=0, edge_enabled=0 should auto-enable after backfill
    engine.store.ensureDeviceSetting(legacyIphone.id, { edgeEnabled: false });

    devices.revokeDevice(revokedPhone.id);

    nodeBook.put({
      name: "Office Mac", kind: "mac", port: 4713, fingerprint: "a".repeat(64),
      lan: [], tailnet: [], last: null, gate: null, deviceId: "out-a", token: "tok-a", pairedAt: 1, inbound: legacyPeerMac.id,
    });
    nodeBook.put({
      name: "Peer Inbound", kind: "mac", port: 4713, fingerprint: "b".repeat(64),
      lan: [], tailnet: [], last: null, gate: null, deviceId: "out-b", token: "tok-b", pairedAt: 1, inbound: inboundLabeledIos.id,
    });

    const summary = backfillLegacyDeviceRoles(devices, (id) => Boolean(nodeBook.byInbound(id)));
    expect(summary).toEqual({ phones: 4, nodes: 2 });

    // Idempotent second run changes nothing
    expect(backfillLegacyDeviceRoles(devices, (id) => Boolean(nodeBook.byInbound(id)))).toEqual({ phones: 0, nodes: 0 });

    expect(devices.getDevice(legacyIphone.id)?.role).toBe("phone");
    expect(devices.getDevice(legacyIpad.id)?.role).toBe("phone");
    expect(devices.getDevice(legacyPixel.id)?.role).toBe("phone");
    expect(devices.getDevice(pausedPhone.id)?.role).toBe("phone");
    expect(devices.getDevice(legacyPeerMac.id)?.role).toBe("node");
    expect(devices.getDevice(inboundLabeledIos.id)?.role).toBe("node");
    expect(devices.getDevice(orphanMac.id)?.role).toBeUndefined();
    expect(devices.getDevice(revokedPhone.id)?.role).toBeUndefined();
    expect(devices.getDevice(existingPhone.id)?.role).toBe("phone");

    // Verify GET /edge/devices reflects backfilled roles and safe defaults
    const res = await app.fetch(new Request("http://local/edge/devices"));
    expect(res.status).toBe(200);
    const body = await res.json() as { devices: Array<{ deviceId: string; role: string | null; edgeEnabled: boolean }> };
    const byId = new Map(body.devices.map((d) => [d.deviceId, d]));
    expect(byId.get(legacyIphone.id)).toMatchObject({ role: "phone", edgeEnabled: true });
    expect(byId.get(legacyIpad.id)).toMatchObject({ role: "phone", edgeEnabled: true });
    expect(byId.get(legacyPixel.id)).toMatchObject({ role: "phone", edgeEnabled: true });
    expect(byId.get(pausedPhone.id)).toMatchObject({ role: "phone", edgeEnabled: false });
    expect(byId.get(legacyPeerMac.id)).toMatchObject({ role: "node", edgeEnabled: false });
    expect(byId.get(orphanMac.id)).toMatchObject({ role: null, edgeEnabled: false });

    // Backfilled iPhone can immediately poll /edge/jobs/pending with zero re-pairing
    const phoneEnv = markRemote({}, { deviceId: legacyIphone.id, platform: "ios", role: "phone" });
    expect((await app.fetch(new Request("http://local/edge/jobs/pending"), phoneEnv)).status).toBe(200);

    // Backfilled peer Mac stays blocked on /edge/mesh/providers until explicitly toggled ON
    const peerEnv = markRemote({}, { deviceId: legacyPeerMac.id, platform: "macos", role: "node" });
    expect((await app.fetch(new Request("http://local/edge/mesh/providers"), peerEnv)).status).toBe(403);
    expect((await app.fetch(new Request(`http://local/edge/devices/${legacyPeerMac.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: true }),
    }))).status).toBe(200);
    expect((await app.fetch(new Request("http://local/edge/mesh/providers"), peerEnv)).status).toBe(200);

    // Orphan Mac (not in nodeBook) remains fail-closed (403 on PATCH)
    expect((await app.fetch(new Request(`http://local/edge/devices/${orphanMac.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: true }),
    }))).status).toBe(403);
  });

  it("#7393: /edge/settings defaults localAutoApprove=true, supports partial patches, rejects empty/unknown/remote", async () => {
    const { app, devices } = setup();
    const phone = devices.createDevice({ name: "Phone", platform: "ios", tokenHash: "h-set-p", role: "phone" });
    const phoneEnv = markRemote({}, { deviceId: phone.id, platform: "ios", role: "phone" });

    expect(await (await app.fetch(new Request("http://local/edge/settings"))).json()).toEqual({
      settings: { localAutoApprove: true, remotePhoneApprovals: false },
    });

    // Empty patch & unknown field -> 400
    expect((await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({}),
    }))).status).toBe(400);
    expect((await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ localAutoApprove: false, extra: 1 }),
    }))).status).toBe(400);

    // Remote rejected 403
    expect((await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ localAutoApprove: false }),
    }), phoneEnv)).status).toBe(403);

    // Partial updates preserve the other field
    expect(await (await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ remotePhoneApprovals: true }),
    }))).json()).toEqual({ settings: { localAutoApprove: true, remotePhoneApprovals: true } });

    expect(await (await app.fetch(new Request("http://local/edge/settings", {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ localAutoApprove: false }),
    }))).json()).toEqual({ settings: { localAutoApprove: false, remotePhoneApprovals: true } });
  });

  it("#7393: localAutoApprove=true auto-executes pc.net.diag without popup, keeps SSRF hard-blocks & Vault credentialRef approval intact", async () => {
    const cert = makeSelfSignedCert();
    const srv = https.createServer({ key: cert.key, cert: cert.cert }, (_req, res) => {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ pong: true }));
    });
    cleanups.push(() => new Promise<void>((r) => srv.close(() => r())));
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as AddressInfo).port;

    const { engine, passwords } = setup({
      testAllowSelfSignedTls: true,
      withVault: true,
      ssrf: {
        testAllowLoopbackHosts: new Set([`127.0.0.1:${port}`]),
        lookupAll: async (host) => {
          if (host === "127.0.0.1") return [{ address: "127.0.0.1", family: 4 }];
          if (host === "metadata.invalid") return [{ address: "169.254.169.254", family: 4 }];
          if (host === "loopback.invalid") return [{ address: "127.0.0.2", family: 4 }];
          return [{ address: "192.168.50.10", family: 4 }];
        },
      },
    });

    // 1. Default localAutoApprove=true auto-executes pc.net.diag cleanly with zero approval prompt
    const autoOut = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: `https://127.0.0.1:${port}`,
      params: { timeoutSec: 5 },
      idempotencyKey: "auto-local-1",
      waitSec: 5,
    });
    expect(autoOut.job.executionState).toBe("succeeded");
    expect(engine.listAdminPending()).toHaveLength(0);

    // 2. SSRF hard-forbidden destinations (cloud metadata & loopback) are STILL blocked under localAutoApprove=true
    const metaOut = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.http",
      target: "https://metadata.invalid",
      params: { method: "GET", path: "/latest/meta-data/" },
      idempotencyKey: "auto-ssrf-meta",
      waitSec: 5,
    });
    expect(metaOut.job.executionState).toBe("failed");
    expect(metaOut.job.errorCode).toBe("edge_ssrf_blocked");

    const loopOut = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.http",
      target: "https://loopback.invalid",
      params: { method: "GET", path: "/" },
      idempotencyKey: "auto-ssrf-loopback",
      waitSec: 5,
    });
    expect(loopOut.job.executionState).toBe("failed");
    expect(loopOut.job.errorCode).toBe("edge_ssrf_blocked");

    // 3. Vault-credentialed calls ALWAYS stay pending_approval even when localAutoApprove=true
    const entry = passwords!.add({
      name: "API",
      account: "svc",
      password: "secret-value-123",
      sites: [`https://127.0.0.1:${port}`],
    });
    const vaultOut = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.http",
      target: `https://127.0.0.1:${port}`,
      params: { method: "GET", path: "/auth", credentialRef: `vault:${entry.id}` },
      idempotencyKey: "auto-vault-requires-approval",
      waitSec: 0,
    });
    expect(vaultOut.job.executionState).toBe("pending_approval");
    expect(engine.listAdminPending().map((p) => p.jobId)).toContain(vaultOut.job.id);

    // 4. Turning localAutoApprove=false restores manual pending_approval for local agents
    engine.updateSettings({ localAutoApprove: false });
    const manualOut = await engine.invoke({
      requesterScope: "local:terminal:t1:s1",
      requesterTerminalId: "t1",
      requesterSessionEpoch: "s1",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: `https://127.0.0.1:${port}`,
      params: { timeoutSec: 5 },
      idempotencyKey: "manual-local-1",
      waitSec: 0,
    });
    expect(manualOut.job.executionState).toBe("pending_approval");
  });

  it("#7393: enabled peer node auto-executes even if localAutoApprove=false; disabling/revoking peer mid-run aborts & cancels cleanly", async () => {
    const { app, devices, nodeBook, engine } = setup();
    const peer = devices.createDevice({ name: "Peer Mac", platform: "macos", tokenHash: "h-peer-auto", role: "node" });
    nodeBook.put({
      name: "Peer Mac", kind: "mac", port: 4713, fingerprint: "c".repeat(64),
      lan: [], tailnet: [], last: null, gate: null, deviceId: "out-c", token: "tok-c", pairedAt: 1, inbound: peer.id,
    });
    const peerEnv = markRemote({}, { deviceId: peer.id, platform: "macos", role: "node" });

    // Even with localAutoApprove=false, enabling this peer node explicitly pre-authorizes it
    engine.updateSettings({ localAutoApprove: false });
    expect((await app.fetch(new Request(`http://local/edge/devices/${peer.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: true }),
    }))).status).toBe(200);

    // 1. Immediate auto-approve & execution with allowApprovedPrivate=true
    const execSpy = vi.spyOn(PcProvider.prototype, "execute").mockResolvedValueOnce({ status: 200, ok: true });
    const res1 = await app.fetch(new Request("http://local/edge/mesh/jobs", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        capabilityId: "pc.net.diag",
        target: "https://192.168.10.20",
        params: { timeoutSec: 5 },
        idempotencyKey: "peer-auto-1",
        requesterTerminalId: "t-peer",
        requesterSessionEpoch: "s-peer",
        waitSec: 5,
      }),
    }), peerEnv);
    expect(res1.status).toBe(200);
    const body1 = await res1.json() as { jobId: string; executionState: string; result?: Record<string, unknown> };
    expect(body1.executionState).toBe("succeeded");
    expect(body1.result).toEqual({ status: 200, ok: true });
    expect(execSpy.mock.calls[0]?.[0].allowApprovedPrivate).toBe(true);

    // 2. Disabling peer mid-execution aborts the running local job via AbortSignal & rejects response with 403
    let abortObserved = false;
    let startedResolve!: () => void;
    const started = new Promise<void>((r) => { startedResolve = r; });
    execSpy.mockImplementationOnce((req) => new Promise((_resolve, reject) => {
      startedResolve();
      req.signal?.addEventListener("abort", () => {
        abortObserved = true;
        reject(new Error("aborted"));
      }, { once: true });
    }));

    const inflightPromise = app.fetch(new Request("http://local/edge/mesh/jobs", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        capabilityId: "pc.net.diag",
        target: "https://192.168.10.21",
        params: { timeoutSec: 10 },
        idempotencyKey: "peer-abort-on-disable",
        requesterTerminalId: "t-peer",
        requesterSessionEpoch: "s-peer",
        waitSec: 5,
      }),
    }), peerEnv);

    await started;
    expect((await app.fetch(new Request(`http://local/edge/devices/${peer.id}`, {
      method: "PATCH", headers: { "content-type": "application/json" }, body: JSON.stringify({ edgeEnabled: false }),
    }))).status).toBe(200);

    const inflightRes = await inflightPromise;
    expect(inflightRes.status).toBe(403);
    expect(abortObserved).toBe(true);
    // Allow microtasks to flush terminal transition
    await new Promise((r) => setTimeout(r, 20));
    const jobs = engine.store.listJobs({ limit: 10 });
    const abortedJob = jobs.find((j) => j.id !== body1.jobId)!;
    expect(abortedJob.executionState).toBe("canceled");
  });
});
