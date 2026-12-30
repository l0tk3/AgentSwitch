/** Tests for #7393 (per-node switch auto-approve without per-request popups) & #7397 (zero-repair legacy role backfill). */

import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import https from "node:https";
import { createServer, type AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it, vi } from "vitest";
import { mountEdge } from "../src/api/edge.js";
import { markRemote } from "../src/core/caller.js";
import { buildDaemon, startRemote } from "../src/daemon.js";
import { EdgeEngine } from "../src/edge/jobs.js";
import { PcProvider } from "../src/edge/pcProvider.js";
import { EdgeTools } from "../src/edge/tools.js";
import { NodeBook, NODES_KEY_HEADER } from "../src/nodes/book.js";
import { backfillLegacyDeviceRoles, DeviceStore } from "../src/remote/deviceStore.js";
import { remoteRuntime } from "../src/remote/runtime.js";
import { ensureTls } from "../src/remote/tls.js";
import { PasswordBook } from "../src/vault/passwords.js";
import { TARGETS_PATH } from "./helpers.js";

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

  it("#7407 ②: buildDaemon handles legacy peers.json missing `inbound` safely without crashing role backfill", () => {
    const home = mkdtempSync(join(tmpdir(), "as-legacy-no-inbound-"));
    cleanups.push(() => rmSync(home, { recursive: true, force: true }));
    const store = new DeviceStore({ dbPath: join(home, "agentswitch.db") });
    store.createDevice({ platform: "ios", name: "Old iPhone", tokenHash: "h-no-inb" });
    store.close();
    const book = new NodeBook(join(home, "nodes"));
    const p = book.put({
      fingerprint: "d".repeat(64), name: "LegacyPeer", kind: "mac", lan: [], tailnet: [],
      port: 4713, last: null, gate: null, pairedAt: 1, inbound: null, deviceId: "out-d", token: "tok-d",
    });
    const { inbound: _drop, ...withoutInbound } = p;
    writeFileSync(join(home, "nodes", "peers.json"), JSON.stringify({ peers: [withoutInbound] }));

    const d = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { remote: null });
    cleanups.push(() => d.close());
    expect(d.devices.listDevices()[0]?.role).toBe("phone");
    expect(d.nodes.book.byInbound("anything")).toBeUndefined();
  });

  it("#7407 ①: 1-hop consumer EdgeTools supports node:* discovery, describe, invoke, and job status/result/cancel over real HTTPS", async () => {
    const freePort = (): Promise<number> => new Promise((resolve, reject) => {
      const s = createServer();
      s.once("error", reject);
      s.listen(0, "127.0.0.1", () => { const { port } = s.address() as AddressInfo; s.close(() => resolve(port)); });
    });
    const makeNode = async (name: string) => {
      const home = mkdtempSync(join(tmpdir(), `as-mesh-edge-${name}-`));
      const runtime = remoteRuntime({
        home, port: await freePort(), name, gate: () => null, tls: ensureTls(join(home, "remote")),
        addresses: async () => ({ lan: ["127.0.0.1"], tailnet: [] }),
        gateKey: async () => ({ publicKey: Buffer.alloc(32, 9).toString("base64url"), keypair: "default" }),
      });
      const d = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { remote: runtime });
      const listener = await startRemote(d, runtime, "127.0.0.1");
      const key = readFileSync(join(home, "nodes", "key"), "utf8").trim();
      cleanups.push(async () => { await listener.close(); d.close(); rmSync(home, { recursive: true, force: true }); });
      const local = async (method: string, path: string, json?: unknown) => {
        const res = await d.app.request(path, {
          method,
          headers: { [NODES_KEY_HEADER]: key, ...(json !== undefined ? { "content-type": "application/json" } : {}) },
          ...(json !== undefined ? { body: JSON.stringify(json) } : {}),
        });
        return { status: res.status, body: await res.json().catch(() => ({})) as Record<string, unknown> };
      };
      return { d, local };
    };

    const a = await makeNode("A");
    const b = await makeNode("B");
    const shown = await b.local("POST", "/pairing");
    expect(shown.status).toBe(200);
    expect((await a.local("POST", "/nodes", { link: shown.body.link })).status).toBe(200);
    const peer = a.d.nodes.book.list()[0]!;
    const providerId = `node:${peer.id}`;
    const tools = new EdgeTools({ engine: a.d.edge, scopeOf: () => ({ sessionEpoch: "S1", rooms: [] }) });

    // Peer disabled on B -> omitted from edge_list and 403 edge_disabled on describe/invoke
    const beforeList = JSON.parse((await tools.call("T1", "edge_list", { kind: "node" })).text) as { providers: Array<{ providerId: string }> };
    expect(beforeList.providers).toHaveLength(0);
    const beforeDesc = await tools.call("T1", "edge_describe", { providerId, capabilityId: "pc.system.info" });
    expect(beforeDesc.isError).toBe(true);
    expect(JSON.parse(beforeDesc.text)).toMatchObject({ error: "edge_disabled" });

    // Enable A on B -> edge_list/describe/invoke/job(status, result) all succeed
    expect((await b.local("PATCH", `/edge/devices/${peer.deviceId}`, { edgeEnabled: true })).status).toBe(200);
    const afterList = JSON.parse((await tools.call("T1", "edge_list", { kind: "node" })).text) as { providers: Array<{ providerId: string; kind: string }> };
    expect(afterList.providers.map((p) => p.providerId)).toContain(providerId);

    const desc = await tools.call("T1", "edge_describe", { providerId, capabilityId: "pc.system.info" });
    expect(desc.isError).toBeUndefined();
    expect(JSON.parse(desc.text)).toMatchObject({ providerId, kind: "node" });

    const inv = await tools.call("T1", "edge_invoke", {
      providerId, capabilityId: "pc.system.info", params: {}, idempotencyKey: "mesh-mcp-1", waitSec: 3,
    });
    expect(inv.isError).toBeUndefined();
    const invJson = JSON.parse(inv.text) as { jobId: string; executionState: string };
    expect(invJson.jobId.startsWith(`${providerId}:`)).toBe(true);
    expect(invJson.executionState).toBe("succeeded");

    const status = await tools.call("T1", "edge_job", { jobId: invJson.jobId, action: "status" });
    expect(status.isError).toBeUndefined();
    expect(JSON.parse(status.text)).toMatchObject({ jobId: invJson.jobId, executionState: "succeeded", hasResult: true });

    const resChunk = await tools.call("T1", "edge_job", { jobId: invJson.jobId, action: "result", cursor: 0, maxBytes: 4096 });
    expect(resChunk.isError).toBeUndefined();
    expect((JSON.parse(resChunk.text) as { chunk: string | null }).chunk).toBeTruthy();

    // Disable A on B -> immediately blocked again
    expect((await b.local("PATCH", `/edge/devices/${peer.deviceId}`, { edgeEnabled: false })).status).toBe(200);
    const revokedList = JSON.parse((await tools.call("T1", "edge_list", { kind: "node" })).text) as { providers: Array<{ providerId: string }> };
    expect(revokedList.providers).toHaveLength(0);
  });

  it("#7408 ①–② & #7410 ①–②: mutating POST sent before disable records unknown; stop wakes waiters cleanly; localAutoApprove=false holds pc.system.info and aborts local auto jobs only", async () => {
    // 1. Mutating POST already written to wire before peer disable -> unknown + cancelRequestedAt != null
    const cert = makeSelfSignedCert();
    let received = 0;
    let engineRef!: EdgeEngine;
    const srv = https.createServer({ key: cert.key, cert: cert.cert }, (req, _res) => {
      let body = "";
      req.on("data", (c) => { body += String(c); });
      req.on("end", () => {
        if (body === "mut-body") received += 1;
        engineRef.setDeviceEnabled("peer-mut", false);
      });
    });
    cleanups.push(() => new Promise<void>((r) => { srv.closeAllConnections(); srv.close(() => r()); }));
    await new Promise<void>((r) => srv.listen(0, "127.0.0.1", r));
    const port = (srv.address() as AddressInfo).port;
    const { engine } = setup({
      testAllowSelfSignedTls: true,
      ssrf: { testAllowLoopbackHosts: new Set([`127.0.0.1:${port}`]) },
    });
    engineRef = engine;
    const pe = engine.setDeviceEnabled("peer-mut", true).pairingEpoch;
    const mutOut = await engine.invoke({
      requesterScope: `node:${"e".repeat(64)}:${pe}:terminal:t:s`,
      requesterTerminalId: "t",
      requesterSessionEpoch: "s",
      originDeviceId: "peer-mut",
      originPairingEpoch: pe,
      providerId: "local",
      capabilityId: "pc.net.http",
      target: `https://127.0.0.1:${port}`,
      params: { method: "POST", path: "/write", body: "mut-body" },
      idempotencyKey: "mut-sent-disable",
      waitSec: 2,
      timeoutSec: 4,
    });
    expect(received).toBe(1);
    expect(mutOut.job.cancelRequestedAt).not.toBeNull();
    expect(mutOut.job.executionState).toBe("unknown");

    // 2. localAutoApprove=false aborts running local auto-approved probe AND holds pc.system.info in pending_approval
    let localSignal: AbortSignal | undefined;
    let finishLocal!: () => void;
    vi.spyOn(PcProvider.prototype, "execute").mockImplementationOnce((i) => new Promise((resolve) => {
      localSignal = i.signal;
      finishLocal = () => resolve({ ok: true });
    }));
    const localRun = await engine.invoke({
      requesterScope: "local:terminal:t:s",
      requesterTerminalId: "t",
      requesterSessionEpoch: "s",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: "https://example.invalid",
      params: {},
      idempotencyKey: "local-optout-abort",
      waitSec: 0,
    });
    expect(localRun.job.executionState).toBe("running");
    engine.updateSettings({ localAutoApprove: false });
    finishLocal();
    await Promise.resolve();
    expect(localSignal?.aborted).toBe(true);
    expect(engine.store.getJob(localRun.job.id)?.executionState).toBe("canceled");

    const sysPending = await engine.invoke({
      requesterScope: "local:terminal:t:s",
      requesterTerminalId: "t",
      requesterSessionEpoch: "s",
      providerId: "local",
      capabilityId: "pc.system.info",
      params: {},
      idempotencyKey: "sys-optout-pending",
      waitSec: 0,
    });
    expect(sysPending.job.executionState).toBe("pending_approval");

    // 3. stop() wakes waiting invoke() cleanly with EdgeError("edge_disabled"), never SQLite ERR_INVALID_STATE
    const { engine: stopEng } = setup();
    let startedResolve!: () => void;
    const started = new Promise<void>((r) => { startedResolve = r; });
    vi.spyOn(PcProvider.prototype, "execute").mockImplementationOnce((i) => new Promise((_r, reject) => {
      startedResolve();
      i.signal?.addEventListener("abort", () => reject(new Error("stopped")), { once: true });
    }));
    const waitOutcome = stopEng.invoke({
      requesterScope: "local:terminal:t:s",
      requesterTerminalId: "t",
      requesterSessionEpoch: "s",
      providerId: "local",
      capabilityId: "pc.net.diag",
      target: "https://example.invalid",
      params: {},
      idempotencyKey: "stop-wake",
      waitSec: 2,
    }).then(() => "ok", (err: { code?: string; message?: string }) => err.code ?? err.message);
    await started;
    stopEng.stop();
    expect(await waitOutcome).toBe("edge_disabled");

    // 4. #7415 ①–②: Hono /edge/stream flushes committed device_disabled before EOF & clears heartbeat; adminDecide handles stop() cleanly
    const { app: sseApp, devices: sseDevs, engine: sseEng } = setup();
    const ssePhone = sseDevs.createDevice({ name: "PhoneSSE", platform: "ios", tokenHash: "h-sse", role: "phone" });
    const sseEnv = markRemote({}, { deviceId: ssePhone.id, platform: "ios", role: "phone" });
    const sseSetting = sseEng.setDeviceEnabled(ssePhone.id, true);
    const streamRes = await sseApp.request(`/edge/stream?after=${sseSetting.eventSeq}`, {}, sseEnv);
    expect(streamRes.status).toBe(200);
    const reader = streamRes.body!.getReader();
    const dec = new TextDecoder();
    const firstChunk = await reader.read();
    expect(dec.decode(firstChunk.value)).toContain("event: heartbeat");
    const disabledSetting = sseEng.setDeviceEnabled(ssePhone.id, false);
    let rest = "";
    for (;;) {
      const next = await reader.read();
      if (next.done) break;
      rest += dec.decode(next.value);
    }
    expect(rest).toContain("event: device_disabled");
    expect(rest).toContain(`id: ${disabledSetting.eventSeq}`);

    const { engine: admEng } = setup();
    admEng.updateSettings({ localAutoApprove: false });
    let finishAdm!: () => void;
    vi.spyOn(PcProvider.prototype, "execute").mockImplementationOnce(() => new Promise((r) => { finishAdm = () => r({ ok: true }); }));
    const admInv = await admEng.invoke({
      requesterScope: "local:terminal:t:s", requesterTerminalId: "t", requesterSessionEpoch: "s",
      providerId: "local", capabilityId: "pc.net.diag", target: "https://example.invalid", params: {},
      idempotencyKey: "adm-stop", waitSec: 0,
    });
    const admPromise = admEng.adminDecide(admInv.job.id, { decision: "approve" });
    admEng.stop();
    finishAdm();
    await expect(admPromise).rejects.toMatchObject({ code: "edge_disabled" });
  });

  it("#7432 ①–③: 1-hop peer jobs enforce global redaction, full-body redaction across page boundaries, and immutable room/member scope isolation", async () => {
    const freePort = (): Promise<number> => new Promise((resolve, reject) => {
      const s = createServer();
      s.once("error", reject);
      s.listen(0, "127.0.0.1", () => { const { port } = s.address() as AddressInfo; s.close(() => resolve(port)); });
    });
    const makeNode = async (name: string) => {
      const home = mkdtempSync(join(tmpdir(), `as-mesh-red-${name}-`));
      const runtime = remoteRuntime({
        home, port: await freePort(), name, gate: () => null, tls: ensureTls(join(home, "remote")),
        addresses: async () => ({ lan: ["127.0.0.1"], tailnet: [] }),
        gateKey: async () => ({ publicKey: Buffer.alloc(32, 9).toString("base64url"), keypair: "default" }),
      });
      const d = buildDaemon({ home, targetsPath: TARGETS_PATH, port: 0, opencodeBinary: "" }, { remote: runtime });
      const listener = await startRemote(d, runtime, "127.0.0.1");
      const key = readFileSync(join(home, "nodes", "key"), "utf8").trim();
      cleanups.push(async () => { await listener.close(); d.close(); rmSync(home, { recursive: true, force: true }); });
      const local = async (method: string, path: string, json?: unknown) => {
        const res = await d.app.request(path, {
          method,
          headers: { [NODES_KEY_HEADER]: key, ...(json !== undefined ? { "content-type": "application/json" } : {}) },
          ...(json !== undefined ? { body: JSON.stringify(json) } : {}),
        });
        return { status: res.status, body: await res.json().catch(() => ({})) as Record<string, unknown> };
      };
      return { d, local };
    };

    const a = await makeNode("A");
    const b = await makeNode("B");
    const shown = await b.local("POST", "/pairing");
    expect((await a.local("POST", "/nodes", { link: shown.body.link })).status).toBe(200);
    const peer = a.d.nodes.book.list()[0]!;
    expect((await b.local("PATCH", `/edge/devices/${peer.deviceId}`, { edgeEnabled: true })).status).toBe(200);

    const canary = "CANARY-7432-SECRET";
    const seat1 = { host: "local", roomId: "r1", member: "m1", handle: "alice", leaseEpoch: "e1" };
    let activeRooms: typeof seat1[] = [];
    const eHome = mkdtempSync(join(tmpdir(), "as-mesh-red-eng-"));
    cleanups.push(() => rmSync(eHome, { recursive: true, force: true }));
    const eng = new EdgeEngine({
      home: eHome,
      redactionStore: {
        words: (r?: string) => (r === undefined || r === "r1" ? [{ id: "w1", value: canary, restore: false, addedAt: 1 }] : []),
      },
      peerMesh: () => a.d.nodes,
    });
    eng.start();
    cleanups.push(() => eng.stop());
    const tools = new EdgeTools({ engine: eng, scopeOf: () => ({ sessionEpoch: "S1", rooms: activeRooms }) });

    // 1. Global word blocked outgoing AND redacted in result/status/split-pages even when terminal is in 0 rooms
    const execSpy = vi.spyOn(PcProvider.prototype, "execute").mockResolvedValue({ data: `${"x".repeat(242)}${canary}tail` });
    const outBlocked = JSON.parse((await tools.call("T1", "edge_invoke", {
      providerId: `node:${peer.id}`, capabilityId: "pc.system.info", params: { note: canary }, idempotencyKey: "out-g", waitSec: 2,
    })).text) as { error?: string };
    expect(outBlocked.error).toBe("edge_withheld");
    expect(execSpy).not.toHaveBeenCalled();

    const gInv = JSON.parse((await tools.call("T1", "edge_invoke", {
      providerId: `node:${peer.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: "in-g", waitSec: 2,
    })).text) as { jobId: string; result?: unknown };
    expect(JSON.stringify(gInv.result)).not.toContain(canary);
    const gStat = JSON.parse((await tools.call("T1", "edge_job", { jobId: gInv.jobId, action: "status" })).text) as Record<string, unknown>;
    expect(JSON.stringify(gStat)).not.toContain(canary);
    let joined = "";
    let cur = 0;
    for (let i = 0; i < 6; i++) {
      const page = JSON.parse((await tools.call("T1", "edge_job", { jobId: gInv.jobId, action: "result", cursor: cur, maxBytes: 256 })).text) as { chunk: string | null; nextCursor: number | null };
      joined += page.chunk ?? "";
      if (page.nextCursor == null) break;
      cur = page.nextCursor;
    }
    expect(joined).not.toContain(canary);
    expect(joined).toBe(JSON.stringify(gInv.result));

    // 2. Room member rotation isolates status/result/cancel and idempotency keys
    activeRooms = [seat1];
    const rInv = JSON.parse((await tools.call("T1", "edge_invoke", {
      room: "r1", providerId: `node:${peer.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: "room-k", waitSec: 2,
    })).text) as { jobId: string };
    activeRooms = [{ ...seat1, member: "m2", leaseEpoch: "e2" }];
    const crossStatus = JSON.parse((await tools.call("T1", "edge_job", { room: "r1", jobId: rInv.jobId, action: "status" })).text) as { error?: string };
    expect(crossStatus.error).toBe("edge_forbidden");
    const rInv2 = JSON.parse((await tools.call("T1", "edge_invoke", {
      room: "r1", providerId: `node:${peer.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: "room-k", waitSec: 2,
    })).text) as { jobId: string };
    expect(rInv2.jobId).not.toBe(rInv.jobId);

    // 3. #7446: persisted monotonic union redaction survives room-leave + consumer restart + lost-reply retry,
    //    and idempotencyKey containing a room word is hashed before reaching peer B
    activeRooms = [seat1];
    const dial = a.d.nodes.dialer;
    const realDialJson = dial.json.bind(dial);
    let droppedOnce = false;
    vi.spyOn(dial, "json").mockImplementation(async (...args) => {
      const res = await realDialJson(...args);
      if (!droppedOnce && args[1] === "POST" && args[2] === "/edge/mesh/jobs" && res.status === 200) {
        droppedOnce = true;
        throw new Error("simulated lost reply");
      }
      return res;
    });
    const lostRes = await tools.call("T1", "edge_invoke", {
      providerId: `node:${peer.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: `idem-${canary}`, waitSec: 2,
    });
    expect(droppedOnce).toBe(true);
    expect(lostRes.isError).toBe(true);
    // Raw canary inside idempotencyKey must NEVER appear in peer B's SQLite edge_jobs
    expect(JSON.stringify(b.d.edge.store.listJobs({ limit: 10 }))).not.toContain(canary);

    // Leave room & restart consumer EdgeEngine, then replay same idempotencyKey -> still redacted via durable binding!
    activeRooms = [];
    eng.stop();
    const eng2 = new EdgeEngine({
      home: eHome,
      redactionStore: {
        words: (r?: string) => (r === "r1" ? [{ id: "w1", value: canary, restore: false, addedAt: 1 }] : []),
      },
      peerMesh: () => a.d.nodes,
    });
    eng2.start();
    cleanups.push(() => eng2.stop());
    const tools2 = new EdgeTools({ engine: eng2, scopeOf: () => ({ sessionEpoch: "S1", rooms: activeRooms }) });
    const replayed = JSON.parse((await tools2.call("T1", "edge_invoke", {
      providerId: `node:${peer.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: `idem-${canary}`, waitSec: 2,
    })).text) as { jobId: string; result?: unknown };
    expect(JSON.stringify(replayed)).not.toContain(canary);
    const replayedRes = JSON.parse((await tools2.call("T1", "edge_job", {
      jobId: replayed.jobId, action: "result", cursor: 0, maxBytes: 256,
    })).text) as Record<string, unknown>;
    expect(JSON.stringify(replayedRes)).not.toContain(canary);

    // 4. #7445: re-pairing same-fingerprint peer invalidates old job handles locally without dialing new pairing
    const repaired = a.d.nodes.book.put({
      fingerprint: peer.fingerprint, name: peer.name, kind: peer.kind, lan: peer.lan, tailnet: peer.tailnet,
      port: peer.port, last: peer.last, gate: peer.gate, pairedAt: peer.pairedAt + 1,
      inbound: "in-new", deviceId: "out-new", token: "tok-new",
    });
    expect(repaired.id).toBe(peer.id);
    const staleCall = await tools2.call("T1", "edge_job", { jobId: replayed.jobId, action: "status" });
    expect(staleCall.isError).toBe(true);
    expect(JSON.parse(staleCall.text)).toMatchObject({ error: "edge_stale_epoch" });

    // 5. #7466: concurrent same-key invoke expanding redactionRooms while an earlier invoke is suspended at reach()
    //    forces the earlier invoke's inline response to use the latest persisted union
    const a2 = await makeNode("A2");
    const b2 = await makeNode("B2");
    const shown2 = await b2.local("POST", "/pairing");
    expect((await a2.local("POST", "/nodes", { link: shown2.body.link })).status).toBe(200);
    const peer2 = a2.d.nodes.book.list()[0]!;
    expect((await b2.local("PATCH", `/edge/devices/${peer2.deviceId}`, { edgeEnabled: true })).status).toBe(200);
    let rooms2: typeof seat1[] = [];
    const eHome2 = mkdtempSync(join(tmpdir(), "as-mesh-ov-"));
    cleanups.push(() => rmSync(eHome2, { recursive: true, force: true }));
    const engOv = new EdgeEngine({
      home: eHome2,
      redactionStore: { words: (r?: string) => (r === "r1" ? [{ id: "w1", value: canary, restore: false, addedAt: 1 }] : []) },
      peerMesh: () => a2.d.nodes,
    });
    engOv.start();
    cleanups.push(() => engOv.stop());
    const toolsOv = new EdgeTools({ engine: engOv, scopeOf: () => ({ sessionEpoch: "S2", rooms: rooms2 }) });
    const origReach = a2.d.nodes.dialer.reach.bind(a2.d.nodes.dialer);
    let releaseReach!: () => void;
    const reachGate = new Promise<void>((r) => { releaseReach = r; });
    let reachHit!: () => void;
    const reachEntered = new Promise<void>((r) => { reachHit = r; });
    vi.spyOn(a2.d.nodes.dialer, "reach").mockImplementationOnce(async (...args) => {
      const addr = await origReach(...args);
      reachHit();
      await reachGate;
      return addr;
    });
    const firstPending = toolsOv.call("T1", "edge_invoke", {
      providerId: `node:${peer2.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: "ov-key", waitSec: 2,
    });
    await reachEntered;
    rooms2 = [seat1];
    const secondOut = JSON.parse((await toolsOv.call("T1", "edge_invoke", {
      providerId: `node:${peer2.id}`, capabilityId: "pc.system.info", params: {}, idempotencyKey: "ov-key", waitSec: 2,
    })).text) as { jobId: string; result?: unknown };
    expect(JSON.stringify(secondOut)).not.toContain(canary);
    releaseReach();
    const firstOut = JSON.parse((await firstPending).text) as { jobId: string; result?: unknown };
    expect(firstOut.jobId).toBe(secondOut.jobId);
    expect(JSON.stringify(firstOut)).not.toContain(canary);
  });
});
