import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import http from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { serve as listen } from "@hono/node-server";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { mountEdge, type EdgeDeviceRecord } from "../src/api/edge.js";
import { LocalAuth } from "../src/api/localAuth.js";
import { guardLocal } from "../src/api/localGuard.js";
import { markRemote } from "../src/core/caller.js";
import { buildDaemon, defaultConfig } from "../src/daemon.js";
import { EdgeEngine } from "../src/edge/jobs.js";
import { parseHostPortTarget } from "../src/edge/ssrf.js";
import { EdgeTools } from "../src/edge/tools.js";
import type { CapabilityManifest, EdgeErrorCode } from "../src/edge/types.js";
import { remoteAllowed } from "../src/remote/routes.js";
import { agentLauncher, EDGE_CLI_SCRIPT } from "../src/terminals/launch.js";

const DIST_EDGE_CLI = resolve(fileURLToPath(new URL("../dist/terminals/edgeCli.js", import.meta.url)));

function makeRawCapability(
  id: "mobile.net.tcp_batch" | "mobile.net.tcp" | "mobile.net.dns" | "mobile.net.udp",
  overrides: Partial<CapabilityManifest> = {},
): CapabilityManifest {
  const isHostPort = id === "mobile.net.tcp" || id === "mobile.net.udp";
  return {
    id,
    version: "1",
    title: id,
    summary: `Composable primitive ${id}`,
    riskFloor: "scoped_read",
    modes: ["oneshot"],
    cancelable: true,
    supportsStream: false,
    targetSpec: isHostPort
      ? { required: true, kind: "host_port", ...(id === "mobile.net.tcp" ? { identityPinning: ["tls_sha256"] as const } : {}) }
      : { required: false, kind: "none" },
    authModes: ["none"],
    limits: { maxTimeoutSec: 20, maxRequestBytes: 65_536, maxResponseBytes: 262_144 },
    runtimeAvailability: { status: "available" },
    paramsSchema: { type: "object" },
    resultSchema: { type: "object" },
    approvalTemplate: { action: `Run ${id}` },
    ...overrides,
  };
}

function runCli(
  scriptPath: string,
  args: readonly string[],
  env: Record<string, string>,
  stdinText?: string,
): Promise<{ readonly code: number | null; readonly signal: NodeJS.Signals | null; readonly stdout: string; readonly stderr: string }> {
  return new Promise((resolvePromise, reject) => {
    const child = spawn(process.execPath, [scriptPath, ...args], {
      env: { PATH: process.env.PATH ?? "", ...env },
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (d: string) => { stdout += d; });
    child.stderr.on("data", (d: string) => { stderr += d; });
    child.on("error", reject);
    child.on("exit", (code, signal) => resolvePromise({ code, signal, stdout, stderr }));
    if (stdinText !== undefined) {
      child.stdin.end(stdinText);
    } else {
      child.stdin.end();
    }
  });
}

describe("Edge v1a: host_port primitives, error codes, /terminals/edge boundary, CLI & lifecycle cleanup (#7846)", () => {
  const dirs: string[] = [];
  const cleanups: (() => void | Promise<void>)[] = [];

  afterEach(async () => {
    for (const fn of cleanups.splice(0).reverse()) await fn();
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  function mkHome(): string {
    const d = mkdtempSync(join(tmpdir(), "as-edge-v1a-"));
    dirs.push(d);
    return d;
  }

  // -------------------------------------------------------------------------
  // 1. parseHostPortTarget strict syntax & anti-smuggling
  // -------------------------------------------------------------------------
  it("parseHostPortTarget accepts canonical IPv4/IPv6/DNS host:port and rejects ambiguous/smuggled inputs", () => {
    expect(parseHostPortTarget("192.168.31.10:22")).toEqual({
      hostname: "192.168.31.10",
      port: 22,
      canonical: "192.168.31.10:22",
      isIp: true,
      family: 4,
    });
    expect(parseHostPortTarget("[FD00:0000::0010]:443")).toEqual({
      hostname: "fd00::10",
      port: 443,
      canonical: "[fd00::10]:443",
      isIp: true,
      family: 6,
    });
    expect(parseHostPortTarget("Printer-01.Local:9100")).toEqual({
      hostname: "printer-01.local",
      port: 9100,
      canonical: "printer-01.local:9100",
      isIp: false,
      family: null,
    });

    const badTargets = [
      "",
      "192.168.31.10",
      "192.168.31.10:0",
      "192.168.31.10:65536",
      "192.168.31.10:080",
      "192.168.31.10:+22",
      "192.168.31.10:-22",
      "192.168.31.10:ssh",
      "http://192.168.31.10:80",
      "https://192.168.31.10:443",
      "tcp://192.168.31.10:22",
      "192.168.31.10:22/path",
      "192.168.31.10:22?q=1",
      "192.168.31.10:22#frag",
      "user@192.168.31.10:22",
      "192.168.31.10:22\\x",
      " 192.168.31.10:22",
      "192.168.31.10:22\r\n",
      "192.168.31.10:22\u0085",
      "0177.0.0.1:22",
      "127.1:22",
      "0x7f000001:22",
      "2130706433:22",
      "192.168.01.10:22",
      "192.168.31.10.:22",
      "192.168.31.256:22",
      "fd00::10:22",
      "[fe80::1%en0]:22",
      "[::ffff:127.0.0.1]:22",
      "[::ffff:192.168.31.10]:22",
      "[fd00::10]",
      ".printer.local:9100",
      "printer..local:9100",
      "-bad.local:9100",
    ];
    for (const bad of badTargets) {
      expect(() => parseHostPortTarget(bad), `expected reject for ${JSON.stringify(bad)}`).toThrow(/edge_ssrf_blocked|invalid|forbidden|port|host/i);
    }
  });

  // -------------------------------------------------------------------------
  // 2. Raw L4/DNS registration, credential lock, networkEpoch binding, grant ban & 3 new error codes
  // -------------------------------------------------------------------------
  it("enforces host_port validation, authModes=['none'], networkEpoch binding, persistent grant ban, and new error codes", async () => {
    const home = mkHome();
    const engine = new EdgeEngine({ home });
    engine.start();
    cleanups.push(() => engine.stop());

    const phone: EdgeDeviceRecord = { id: "ph1", name: "Test iPhone", platform: "ios", role: "phone", revokedAt: null };
    const app = new Hono();
    mountEdge(app, {
      engine,
      devices: { getDevice: (id) => (id === phone.id ? phone : undefined), listDevices: () => [phone] },
    });
    const phoneEnv = markRemote(undefined, { deviceId: phone.id, platform: "ios", role: "phone" });

    // Reject registration if raw L4 primitive claims vault or local_device_secret authMode
    const badReg = await app.request("/edge/providers/register", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        platform: "ios",
        canAcceptNewJob: true,
        networkEpoch: "wifi-net-1",
        capabilities: [makeRawCapability("mobile.net.tcp", { authModes: ["none", "vault"] })],
      }),
    }, phoneEnv);
    expect(badReg.status).toBe(400);
    expect(await badReg.json()).toEqual({ error: "edge_bad_request" });

    // Valid registration of all 4 v1a primitives
    const goodReg = await app.request("/edge/providers/register", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        platform: "ios",
        deviceInfo: { deviceType: "iphone", model: "iPhone18,1", osVersion: "iOS 27.3" },
        canAcceptNewJob: true,
        networkEpoch: "wifi-net-1",
        capabilities: [
          makeRawCapability("mobile.net.tcp_batch"),
          makeRawCapability("mobile.net.tcp"),
          makeRawCapability("mobile.net.dns"),
          makeRawCapability("mobile.net.udp"),
        ],
      }),
    }, phoneEnv);
    expect(goodReg.status).toBe(200);
    const { provider } = (await goodReg.json()) as { provider: { pairingEpoch: string; manifestHash: string } };

    // Reject missing target on mobile.net.tcp and reject origin URL on host_port
    await expect(engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph1",
      capabilityId: "mobile.net.tcp",
      params: {},
      idempotencyKey: "tcp-missing-target",
      waitSec: 0,
    })).rejects.toMatchObject({ code: "edge_bad_request" });

    await expect(engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph1",
      capabilityId: "mobile.net.tcp",
      target: "https://192.168.31.10:443",
      params: {},
      idempotencyKey: "tcp-bad-scheme",
      waitSec: 0,
    })).rejects.toMatchObject({ code: "edge_ssrf_blocked" });

    // Reject any credentialRef on raw L4 / DNS
    for (const capId of ["mobile.net.tcp_batch", "mobile.net.tcp", "mobile.net.dns", "mobile.net.udp"] as const) {
      await expect(engine.invoke({
        requesterScope: "local:terminal:T1:S1",
        requesterTerminalId: "T1",
        requesterSessionEpoch: "S1",
        providerId: "device:ph1",
        capabilityId: capId,
        target: capId === "mobile.net.tcp" || capId === "mobile.net.udp" ? "192.168.31.10:22" : null,
        params: { credentialRef: "vault:router" },
        idempotencyKey: `cred-${capId}`,
        waitSec: 0,
      })).rejects.toMatchObject({ code: "edge_bad_request" });
    }

    // Reject passing target to tcp_batch / dns
    await expect(engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph1",
      capabilityId: "mobile.net.tcp_batch",
      target: "192.168.31.10:22",
      params: { targets: [{ ip: "192.168.31.10", port: 22 }] },
      idempotencyKey: "batch-with-target",
      waitSec: 0,
    })).rejects.toMatchObject({ code: "edge_bad_request" });

    // Valid invoke of mobile.net.tcp with bracketed IPv6 host_port
    const tcpInv = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph1",
      capabilityId: "mobile.net.tcp",
      target: "[FD00::0010]:22",
      params: { connectTimeoutMs: 500 },
      idempotencyKey: "tcp-v6-ok",
      waitSec: 0,
    });
    expect(tcpInv.job.targetOrigin).toBe("[fd00::10]:22");

    // Fetch pending metadata to build exact snapshot
    const pendingRes = await app.request("/edge/jobs/pending", { method: "GET" }, phoneEnv);
    const pendingBody = (await pendingRes.json()) as { jobs: Array<{ jobId: string; paramsDigest: string }> };
    const tcpPending = pendingBody.jobs.find((j) => j.jobId === tcpInv.job.id)!;

    // Persistent grant creation MUST be refused for host_port
    const grantAttempt = await app.request(`/edge/jobs/${tcpInv.job.id}/approval`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        decision: "approve",
        grantTtlSec: 300,
        snapshot: {
          requesterScope: "local:terminal:T1:S1",
          pairingEpoch: provider.pairingEpoch,
          networkEpoch: "wifi-net-1",
          providerId: "device:ph1",
          capabilityId: "mobile.net.tcp",
          manifestHash: provider.manifestHash,
          targetOrigin: "[fd00::10]:22",
          paramsDigest: tcpPending.paramsDigest,
          credentialRef: "none",
          credentialVersion: "none",
        },
      }),
    }, phoneEnv);
    expect(grantAttempt.status).toBe(400);
    expect(await grantAttempt.json()).toEqual({ error: "edge_denied" });

    // One-shot approval without grantTtlSec succeeds & issues ExecLease
    const approveOk = await app.request(`/edge/jobs/${tcpInv.job.id}/approval`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        decision: "approve",
        snapshot: {
          requesterScope: "local:terminal:T1:S1",
          pairingEpoch: provider.pairingEpoch,
          networkEpoch: "wifi-net-1",
          providerId: "device:ph1",
          capabilityId: "mobile.net.tcp",
          manifestHash: provider.manifestHash,
          targetOrigin: "[fd00::10]:22",
          paramsDigest: tcpPending.paramsDigest,
          credentialRef: "none",
          credentialVersion: "none",
        },
      }),
    }, phoneEnv);
    expect(approveOk.status).toBe(200);
    const approveData = (await approveOk.json()) as { dispatchEpoch: number; lease: { jobId: string; networkEpoch: string } };
    expect(approveData.lease.jobId).toBe(tcpInv.job.id);
    expect(approveData.lease.networkEpoch).toBe("wifi-net-1");

    // Result submission accepts new fixed error codes (e.g. edge_vpn_lockdown)
    const resLockdown = await app.request(`/edge/jobs/${tcpInv.job.id}/result`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        dispatchEpoch: approveData.dispatchEpoch,
        state: "failed",
        errorCode: "edge_vpn_lockdown",
      }),
    }, phoneEnv);
    expect(resLockdown.status).toBe(200);
    expect(engine.store.getJob(tcpInv.job.id)?.errorCode).toBe("edge_vpn_lockdown");

    // mobile.net.tcp_batch (targetOrigin === null) MUST enforce networkEpoch match & ban persistent grants
    const batchInv = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph1",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.31.1", port: 80 }] },
      idempotencyKey: "batch-1",
      waitSec: 0,
    });
    const pending2 = (await (await app.request("/edge/jobs/pending", { method: "GET" }, phoneEnv)).json()) as { jobs: Array<{ jobId: string; paramsDigest: string }> };
    const batchPending = pending2.jobs.find((j) => j.jobId === batchInv.job.id)!;

    // Missing networkEpoch rejected
    const batchNoNet = await app.request(`/edge/jobs/${batchInv.job.id}/approval`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        decision: "approve",
        snapshot: {
          requesterScope: "local:terminal:T1:S1",
          pairingEpoch: provider.pairingEpoch,
          providerId: "device:ph1",
          capabilityId: "mobile.net.tcp_batch",
          manifestHash: provider.manifestHash,
          paramsDigest: batchPending.paramsDigest,
          credentialRef: "none",
          credentialVersion: "none",
        },
      }),
    }, phoneEnv);
    expect(batchNoNet.status).toBe(400);

    // Mismatched networkEpoch rejected
    const batchWrongNet = await app.request(`/edge/jobs/${batchInv.job.id}/approval`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        decision: "approve",
        snapshot: {
          requesterScope: "local:terminal:T1:S1",
          pairingEpoch: provider.pairingEpoch,
          networkEpoch: "wifi-other-net",
          providerId: "device:ph1",
          capabilityId: "mobile.net.tcp_batch",
          manifestHash: provider.manifestHash,
          paramsDigest: batchPending.paramsDigest,
          credentialRef: "none",
          credentialVersion: "none",
        },
      }),
    }, phoneEnv);
    expect(batchWrongNet.status).toBe(409);
    expect(await batchWrongNet.json()).toEqual({ error: "edge_stale_epoch" });

    // Grant creation rejected on tcp_batch
    const batchGrant = await app.request(`/edge/jobs/${batchInv.job.id}/approval`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        decision: "approve",
        grantTtlSec: 300,
        snapshot: {
          requesterScope: "local:terminal:T1:S1",
          pairingEpoch: provider.pairingEpoch,
          networkEpoch: "wifi-net-1",
          providerId: "device:ph1",
          capabilityId: "mobile.net.tcp_batch",
          manifestHash: provider.manifestHash,
          paramsDigest: batchPending.paramsDigest,
          credentialRef: "none",
          credentialVersion: "none",
        },
      }),
    }, phoneEnv);
    expect(batchGrant.status).toBe(400);
    expect(await batchGrant.json()).toEqual({ error: "edge_denied" });

    // Pre-execution failure with new error codes (edge_wifi_unavailable / edge_permission_denied) via deny
    for (const [idx, code] of (["edge_wifi_unavailable", "edge_permission_denied"] as const satisfies readonly EdgeErrorCode[]).entries()) {
      const inv = await engine.invoke({
        requesterScope: "local:terminal:T1:S1",
        requesterTerminalId: "T1",
        requesterSessionEpoch: "S1",
        providerId: "device:ph1",
        capabilityId: "mobile.net.dns",
        params: { name: `host${idx}.local` },
        idempotencyKey: `dns-err-${idx}`,
        waitSec: 0,
      });
      const r = await app.request(`/edge/jobs/${inv.job.id}/approval`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ decision: "deny", errorCode: code }),
      }, phoneEnv);
      expect(r.status).toBe(200);
      expect(engine.store.getJob(inv.job.id)).toMatchObject({ executionState: "failed", errorCode: code });
    }
  });

  // -------------------------------------------------------------------------
  // 3. POST /terminals/edge security isolation, LocalAuth & abort cleanup
  // -------------------------------------------------------------------------
  it("POST /terminals/edge enforces hook-token auth, blocks privilege escalation & remote access, and cleans waiters on client abort", async () => {
    const home = mkHome();
    const engine = new EdgeEngine({ home });
    engine.start();
    cleanups.push(() => engine.stop());

    const liveTerminals = new Map<string, { token: string; alive: boolean; session: string }>([
      ["termA", { token: "hook-secret-A", alive: true, session: "S-termA" }],
      ["termB", { token: "hook-secret-B", alive: true, session: "S-termB" }],
      ["termDead", { token: "hook-secret-dead", alive: false, session: "S-termDead" }],
    ]);

    const tools = new EdgeTools({
      engine,
      scopeOf: (tid) => ({ sessionEpoch: liveTerminals.get(tid)?.session ?? `S-${tid}`, rooms: [] }),
      isAlive: (tid, expectedSession) => {
        const t = liveTerminals.get(tid);
        return Boolean(t && t.alive && t.session === expectedSession);
      },
    });

    const phone: EdgeDeviceRecord = { id: "ph2", name: "Field Phone", platform: "android", role: "phone", revokedAt: null };
    const app = new Hono();
    mountEdge(app, {
      engine,
      devices: { getDevice: (id) => (id === phone.id ? phone : undefined), listDevices: () => [phone] },
      terminalEdge: {
        tools,
        verifyTerminal: (id, token) => {
          const t = liveTerminals.get(id);
          return t && t.alive && t.token === token ? `${t.session}:1` : null;
        },
      },
    });

    // Not on REMOTE_ROUTES & rejects remoteCaller directly
    expect(remoteAllowed("POST", "/terminals/edge")).toBe(false);
    const remoteAttempt = await app.request("/terminals/edge", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-agentswitch-terminal": "termA",
        authorization: "Bearer hook-secret-A",
      },
      body: JSON.stringify({ tool: "edge_list", args: {} }),
    }, markRemote(undefined, { deviceId: phone.id, platform: "android", role: "phone" }));
    expect(remoteAttempt.status).toBe(403);

    // Stand up real HTTP server behind LocalAuth + guardLocal (just like listenLocal)
    const adminToken = "a".repeat(48);
    const localAuth = new LocalAuth(adminToken);
    let port = 0;
    const server = listen(
      {
        fetch: guardLocal((request, env) => localAuth.check(request) ?? app.fetch(request, env)),
        hostname: "127.0.0.1",
        port: 0,
      },
      (info: AddressInfo) => { port = info.port; },
    );
    await new Promise<void>((r) => {
      if (port > 0) r();
      else server.once("listening", () => { port = (server.address() as AddressInfo).port; r(); });
    });
    cleanups.push(() => new Promise<void>((r) => server.close(() => r())));

    const base = `http://127.0.0.1:${port}`;
    const postJson = (path: string, headers: Record<string, string>, body?: unknown) =>
      fetch(`${base}${path}`, {
        method: body === undefined ? "GET" : "POST",
        headers: { ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers },
        ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
      });

    // Terminal hook token MUST NOT access admin routes
    for (const adminPath of ["/edge/settings", "/edge/devices", "/edge/grants", "/edge/admin/pending", "/edge/providers"]) {
      const r = await postJson(adminPath, {
        "x-agentswitch-terminal": "termA",
        authorization: "Bearer hook-secret-A",
      });
      expect(r.status, `${adminPath} must reject hook token with 401`).toBe(401);
    }

    // Wrong token, spoofed ID, exited terminal -> 403
    expect((await postJson("/terminals/edge", { "x-agentswitch-terminal": "termA", authorization: "Bearer wrong" }, { tool: "edge_list", args: {} })).status).toBe(403);
    expect((await postJson("/terminals/edge", { "x-agentswitch-terminal": "termB", authorization: "Bearer hook-secret-A" }, { tool: "edge_list", args: {} })).status).toBe(403);
    expect((await postJson("/terminals/edge", { "x-agentswitch-terminal": "termDead", authorization: "Bearer hook-secret-dead" }, { tool: "edge_list", args: {} })).status).toBe(403);

    // Non-edge tools & unknown body fields -> 400
    expect((await postJson("/terminals/edge", { "x-agentswitch-terminal": "termA", authorization: "Bearer hook-secret-A" }, { tool: "room_admin", args: {} })).status).toBe(400);
    expect((await postJson("/terminals/edge", { "x-agentswitch-terminal": "termA", authorization: "Bearer hook-secret-A" }, { tool: "passwords", args: {} })).status).toBe(400);
    expect((await postJson("/terminals/edge", { "x-agentswitch-terminal": "termA", authorization: "Bearer hook-secret-A" }, { tool: "edge_list", args: {}, extra: 1 })).status).toBe(400);

    // Valid call works for termA
    const listRes = await postJson("/terminals/edge", { "x-agentswitch-terminal": "termA", authorization: "Bearer hook-secret-A" }, { tool: "edge_list", args: {} });
    expect(listRes.status).toBe(200);
    const listPayload = (await listRes.json()) as { text: string; isError?: boolean };
    expect(listPayload.isError).toBeUndefined();
    expect(JSON.parse(listPayload.text).providers.some((p: { providerId: string }) => p.providerId === "local")).toBe(true);

    // Register ready mobile provider & attach SSE listener to verify abort & cancel push
    const reg = engine.registerMobileProvider({
      deviceId: phone.id,
      deviceName: phone.name,
      platform: "android",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-lan-9",
    });
    const sseEvents: Array<{ event: string; data: unknown }> = [];
    const attached = engine.attachDeviceStream({
      deviceId: phone.id,
      afterSeq: 0,
      send: (event, data) => sseEvents.push({ event, data }),
      close: () => {},
    });
    cleanups.push(() => attached.detach());
    engine.heartbeatMobileProvider({
      deviceId: phone.id,
      pairingEpoch: reg.pairingEpoch,
      connectionEpoch: attached.connectionEpoch,
      canAcceptNewJob: true,
      networkEpoch: "wifi-lan-9",
    });

    // Open a blocking invoke over raw http.request, verify waiter count == 1, then destroy socket with cancelOnAbort: true
    const abortKey = "abort-cancel-1";
    const reqBody = JSON.stringify({
      tool: "edge_invoke",
      args: {
        providerId: "device:ph2",
        capabilityId: "mobile.net.tcp_batch",
        params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
        idempotencyKey: abortKey,
        waitSec: 20,
      },
      cancelOnAbort: true,
    });
    const rawReq = http.request(`${base}/terminals/edge`, {
      method: "POST",
      agent: false,
      headers: {
        "content-type": "application/json",
        "content-length": String(Buffer.byteLength(reqBody)),
        "x-agentswitch-terminal": "termA",
        authorization: "Bearer hook-secret-A",
      },
    });
    rawReq.on("error", () => { /* expected ECONNRESET on destroy */ });
    rawReq.end(reqBody);

    // Wait until waiter is registered
    for (let i = 0; i < 40 && engine.activeWaiterCount() === 0; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(engine.activeWaiterCount()).toBe(1);
    const pendingJobs = engine.store.listJobs({ providerId: "device:ph2", states: ["pending_approval"] });
    expect(pendingJobs).toHaveLength(1);
    const abortedJobId = pendingJobs[0]!.id;

    // Cross-terminal isolation: termB CANNOT inspect or cancel termA's job
    const hijack = await postJson("/terminals/edge", { "x-agentswitch-terminal": "termB", authorization: "Bearer hook-secret-B" }, {
      tool: "edge_job",
      args: { jobId: abortedJobId, action: "status" },
    });
    expect(hijack.status).toBe(200);
    const hijackBody = (await hijack.json()) as { text: string; isError?: boolean };
    expect(hijackBody.isError).toBe(true);
    expect(JSON.parse(hijackBody.text).error).toBe("edge_forbidden");

    // Client disconnects abruptly -> waiter MUST drop to 0 AND job MUST be canceled AND phone SSE notified
    rawReq.destroy();
    for (let i = 0; i < 40 && (engine.activeWaiterCount() > 0 || engine.store.getJob(abortedJobId)?.executionState !== "canceled"); i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(engine.activeWaiterCount()).toBe(0);
    expect(engine.store.getJob(abortedJobId)?.executionState).toBe("canceled");
    expect(sseEvents.some((e) => e.event === "job_cancel_requested")).toBe(true);

    // Also test real edgeCli.ts (and dist/terminals/edgeCli.js when built) subprocesses (list, describe, invoke, job, non-loopback rejection, SIGINT cleanup)
    const cliEnv = {
      AGENTSWITCH_TERMINAL_URL: base,
      AGENTSWITCH_TERMINAL_ID: "termA",
      AGENTSWITCH_TERMINAL_HOOK_TOKEN: "hook-secret-A",
    };

    const cliPaths = existsSync(DIST_EDGE_CLI) ? [EDGE_CLI_SCRIPT, DIST_EDGE_CLI] : [EDGE_CLI_SCRIPT];
    for (const cliPath of cliPaths) {
      const listOut = await runCli(cliPath, ["list", "--kind", "local"], cliEnv);
      expect(listOut.code, listOut.stderr).toBe(0);
      expect(JSON.parse(listOut.stdout).providers).toHaveLength(1);

      const descOut = await runCli(cliPath, ["describe", "local", "pc.system.info"], cliEnv);
      expect(descOut.code, descOut.stderr).toBe(0);
      expect(JSON.parse(descOut.stdout).capability.id).toBe("pc.system.info");

      const invOut = await runCli(cliPath, ["invoke", "local", "pc.system.info", "--params-stdin", "--wait", "5"], cliEnv, "{}");
      expect(invOut.code, invOut.stderr).toBe(0);
      const invJson = JSON.parse(invOut.stdout) as { jobId: string; executionState: string };
      expect(invJson.executionState).toBe("succeeded");

      const jobStatusOut = await runCli(cliPath, ["job", "status", invJson.jobId], cliEnv);
      expect(jobStatusOut.code, jobStatusOut.stderr).toBe(0);
      expect(JSON.parse(jobStatusOut.stdout).executionState).toBe("succeeded");

      // Non-loopback URL rejected before sending any HTTP traffic
      const badUrlOut = await runCli(cliPath, ["list"], {
        ...cliEnv,
        AGENTSWITCH_TERMINAL_URL: "http://192.168.1.99:4711",
      });
      expect(badUrlOut.code).toBe(1);
      expect(badUrlOut.stderr).toContain("loopback");
    }

    // SIGINT mid-invoke on edgeCli cancels pending mobile job & exits cleanly with 130
    const child = spawn(process.execPath, [
      EDGE_CLI_SCRIPT,
      "invoke",
      "device:ph2",
      "mobile.net.tcp_batch",
      "--params-json",
      JSON.stringify({ targets: [{ ip: "192.168.1.2", port: 80 }] }),
      "--wait",
      "20",
      "--key",
      "sigint-cli-job",
    ], {
      env: { PATH: process.env.PATH ?? "", ...cliEnv },
      stdio: ["ignore", "pipe", "pipe"],
    });
    for (let i = 0; i < 60 && engine.activeWaiterCount() === 0; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(engine.activeWaiterCount()).toBe(1);
    const sigintJob = engine.store.listJobs({ providerId: "device:ph2", states: ["pending_approval"] })[0]!;
    expect(sigintJob).toBeTruthy();

    const exitPromise = new Promise<number | null>((r) => child.once("exit", (code) => r(code)));
    child.kill("SIGINT");
    const exitCode = await exitPromise;
    expect(exitCode).toBe(130);

    for (let i = 0; i < 40 && (engine.activeWaiterCount() > 0 || engine.store.getJob(sigintJob.id)?.executionState !== "canceled"); i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(engine.activeWaiterCount()).toBe(0);
    expect(engine.store.getJob(sigintJob.id)?.executionState).toBe("canceled");
  });

  // -------------------------------------------------------------------------
  // 4. cancelJobsForTerminal & launch.ts AGENTSWITCH_EDGE_CLI injection
  // -------------------------------------------------------------------------
  it("cancelJobsForTerminal cancels local terminal jobs (pending & leased), notifies mobile SSE, skips peer jobs, and is safe after stop()", async () => {
    const home = mkHome();
    const engine = new EdgeEngine({ home });
    engine.start();
    cleanups.push(() => engine.stop());

    const reg = engine.registerMobileProvider({
      deviceId: "ph3",
      deviceName: "Phone 3",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch"), makeRawCapability("mobile.net.tcp")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-3",
    });
    const events: Array<{ event: string; jobId?: string }> = [];
    const stream = engine.attachDeviceStream({
      deviceId: "ph3",
      afterSeq: 0,
      send: (event, data) => {
        const jobId = typeof (data as { jobId?: unknown })?.jobId === "string" ? (data as { jobId: string }).jobId : undefined;
        events.push({ event, ...(jobId ? { jobId } : {}) });
      },
      close: () => {},
    });
    cleanups.push(() => stream.detach());

    // Job 1: pending_approval for T1
    const jPending = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph3",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.5", port: 22 }] },
      idempotencyKey: "term-exit-pending",
      waitSec: 0,
    });

    // Job 2: accepted (leased) for T1
    const jLeased = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph3",
      capabilityId: "mobile.net.tcp",
      target: "192.168.1.5:22",
      params: {},
      idempotencyKey: "term-exit-leased",
      waitSec: 0,
    });
    const pendingSnap = engine.getPendingForDevice("ph3");
    const leasedMeta = pendingSnap.jobs.find((j) => j.jobId === jLeased.job.id)! as { paramsDigest: string };
    engine.mobileApproval("ph3", jLeased.job.id, {
      decision: "approve",
      snapshot: {
        requesterScope: "local:terminal:T1:S1",
        pairingEpoch: reg.pairingEpoch,
        networkEpoch: "wifi-3",
        providerId: "device:ph3",
        capabilityId: "mobile.net.tcp",
        manifestHash: reg.manifestHash,
        targetOrigin: "192.168.1.5:22",
        paramsDigest: leasedMeta.paramsDigest,
        credentialRef: "none",
        credentialVersion: "none",
      },
    });

    // Job 3: another local terminal T2 (must NOT be touched when T1 exits)
    const jOtherTerm = await engine.invoke({
      requesterScope: "local:terminal:T2:S2",
      requesterTerminalId: "T2",
      requesterSessionEpoch: "S2",
      providerId: "device:ph3",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.6", port: 80 }] },
      idempotencyKey: "other-term-job",
      waitSec: 0,
    });

    // Job 4: peer node job that happens to use requesterTerminalId="T1" (must NOT be touched by local T1 exit)
    engine.store.setDeviceEnabled("peer-dev-1", true);
    const peerSetting = engine.store.getDeviceSetting("peer-dev-1")!;
    const jPeerSameTid = await engine.invoke({
      requesterScope: `node:fp123:${peerSetting.pairingEpoch}:terminal:T1:S-peer`,
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S-peer",
      originDeviceId: "peer-dev-1",
      originPairingEpoch: peerSetting.pairingEpoch,
      providerId: "device:ph3",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.7", port: 80 }] },
      idempotencyKey: "peer-same-tid",
      waitSec: 0,
    });

    const canceledCount = engine.cancelJobsForTerminal("T1");
    expect(canceledCount).toBe(2);

    expect(engine.store.getJob(jPending.job.id)?.executionState).toBe("canceled");
    expect(engine.store.getJob(jLeased.job.id)?.executionState).toBe("accepted");
    expect(engine.store.getJob(jLeased.job.id)?.cancelRequestedAt).not.toBeNull();
    expect(events.some((e) => e.event === "job_cancel_requested" && e.jobId === jPending.job.id)).toBe(true);
    expect(events.some((e) => e.event === "job_cancel_requested" && e.jobId === jLeased.job.id)).toBe(true);

    // Other terminal & peer job untouched
    expect(engine.store.getJob(jOtherTerm.job.id)?.executionState).toBe("pending_approval");
    expect(engine.store.getJob(jPeerSameTid.job.id)?.executionState).toBe("pending_approval");

    // Calling cancelJobsForTerminal after stop() must never throw
    engine.stop();
    expect(engine.cancelJobsForTerminal("T1")).toBe(0);
  });

  it("agentLauncher injects AGENTSWITCH_EDGE_CLI into spawned terminal environments", () => {
    const stateDir = mkHome();
    const launch = agentLauncher({
      binaries: { "claude-code": "/bin/echo" },
      hookUrl: () => "http://127.0.0.1:4711",
      stateDir,
      edgeCliScript: "/opt/agentswitch/edgeCli.js",
    });
    const plan = launch({
      id: "t-edge-1",
      harness: "claude-code",
      cwd: stateDir,
      mode: "manual",
      hookToken: "tok-1",
    });
    expect(plan.env.AGENTSWITCH_EDGE_CLI).toBe("/opt/agentswitch/edgeCli.js");

    const launchDefault = agentLauncher({
      binaries: { "claude-code": "/bin/echo" },
      hookUrl: () => "http://127.0.0.1:4711",
      stateDir,
    });
    const planDefault = launchDefault({
      id: "t-edge-2",
      harness: "claude-code",
      cwd: stateDir,
      mode: "manual",
      hookToken: "tok-2",
    });
    expect(planDefault.env.AGENTSWITCH_EDGE_CLI).toBe(EDGE_CLI_SCRIPT);
  });

  it("buildDaemon wires /terminals/edge auth and cancels active Edge jobs automatically when a terminal exits", async () => {
    const home = mkHome();
    let capturedHookToken = "";
    const daemon = buildDaemon(
      { ...defaultConfig({ HOME: home, AGENTSWITCH_HOME: home }), terminals: true, watchSessions: false, browserHost: false, taskFolders: false, leftovers: false, forgetLogins: false, modelOffers: false },
      {
        remote: null,
        terminalLauncher: (req) => {
          capturedHookToken = req.hookToken;
          return {
            file: process.execPath,
            args: ["-e", "setInterval(() => {}, 1000)"],
            env: {
              PATH: process.env.PATH ?? "",
              AGENTSWITCH_TERMINAL_ID: req.id,
              AGENTSWITCH_TERMINAL_URL: "http://127.0.0.1:4711",
              AGENTSWITCH_TERMINAL_HOOK_TOKEN: req.hookToken,
            },
            hooks: false,
          };
        },
      },
    );
    cleanups.push(() => daemon.close());

    // Start a managed terminal via API
    const createRes = await daemon.app.request("/terminals", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "claude-code", cwd: home, mode: "manual" }),
    });
    expect(createRes.status).toBe(201);
    const created = (await createRes.json()) as { id?: string; terminal?: { id: string } };
    const termId = created.terminal?.id ?? created.id ?? "";
    expect(termId).toBeTruthy();
    expect(capturedHookToken).toBeTruthy();

    // Register a mobile device & submit a pending job through POST /terminals/edge
    daemon.edge.registerMobileProvider({
      deviceId: "ph-daemon",
      deviceName: "Daemon Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-d1",
    });

    const invokeRes = await daemon.app.request("/terminals/edge", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-agentswitch-terminal": termId,
        authorization: `Bearer ${capturedHookToken}`,
      },
      body: JSON.stringify({
        tool: "edge_invoke",
        args: {
          providerId: "device:ph-daemon",
          capabilityId: "mobile.net.tcp_batch",
          params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
          idempotencyKey: "daemon-term-exit-1",
          waitSec: 0,
        },
      }),
    });
    expect(invokeRes.status).toBe(200);
    const invBody = (await invokeRes.json()) as { text: string; isError?: boolean };
    expect(invBody.isError).toBeUndefined();
    const jobId = (JSON.parse(invBody.text) as { jobId: string }).jobId;
    expect(daemon.edge.store.getJob(jobId)?.executionState).toBe("pending_approval");

    // Delete/stop the terminal -> onExit/onRemove MUST automatically cancel its Edge job
    const delRes = await daemon.app.request(`/terminals/${termId}`, { method: "DELETE" });
    expect(delRes.status).toBe(200);

    for (let i = 0; i < 40 && daemon.edge.store.getJob(jobId)?.executionState !== "canceled"; i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    expect(daemon.edge.store.getJob(jobId)?.executionState).toBe("canceled");

    // Dead terminal's hook token MUST be rejected by /terminals/edge
    const afterDead = await daemon.app.request("/terminals/edge", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-agentswitch-terminal": termId,
        authorization: `Bearer ${capturedHookToken}`,
      },
      body: JSON.stringify({ tool: "edge_list", args: {} }),
    });
    expect(afterDead.status).toBe(403);
  });

  // -------------------------------------------------------------------------
  // 5. #7848 Adversarial Revocation & Lifecycle Baseline Checks
  // -------------------------------------------------------------------------
  it("#7848 ①: revoke-and-restore during async wait blocks new peer calls, lease reuse, and stale result delivery without affecting sibling sessions", async () => {
    const home = mkHome();
    let releaseReach!: () => void;
    const reachGate = new Promise<void>((r) => { releaseReach = r; });
    let peerJsonCalls = 0;

    const fakePeer = {
      id: "peer1",
      name: "Peer Mac",
      fingerprint: "fp-peer-1",
      port: 4713,
      last: "127.0.0.1",
      lan: ["127.0.0.1"],
      tailnet: [],
      deviceId: "dev-peer-1",
      token: "tok-peer-1",
      pairedAt: 1000,
    };

    const engine = new EdgeEngine({
      home,
      peerMesh: () => ({
        book: {
          list: () => [fakePeer],
          getById: (id) => (id === fakePeer.id ? fakePeer : undefined),
        },
        dialer: {
          reach: async () => {
            await reachGate;
            return "127.0.0.1";
          },
          json: async () => {
            peerJsonCalls++;
            return { status: 200, body: { jobId: "rj1", executionState: "succeeded", deliveryState: "acked", result: { ok: true } } };
          },
        },
      }),
    });
    engine.start();
    cleanups.push(() => engine.stop());

    // 1) Revoke caller terminal during async dialer.reach() -> then "restore" as a new session -> old callback MUST NOT send POST /edge/mesh/jobs
    let sessionOfT1 = "S1";
    const t1Alive = () => sessionOfT1 === "S1";
    const peerCallPromise = engine.invokePeerJob({
      providerId: "node:peer1",
      capabilityId: "pc.system.info",
      target: null,
      params: {},
      idempotencyKey: "peer-revoke-mid-reach",
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      assertAlive: t1Alive,
    });
    await new Promise((r) => setTimeout(r, 20));
    sessionOfT1 = "S2"; // rotated to a new session while reach() was pending
    releaseReach();
    await expect(peerCallPromise).rejects.toMatchObject({ code: "edge_forbidden" });
    expect(peerJsonCalls).toBe(0);

    // 2) Disable then re-enable Edge subsystem during async waitForJob -> old waiter MUST NOT receive result; sibling session afterwards works cleanly
    const reg = engine.registerMobileProvider({
      deviceId: "ph7848",
      deviceName: "Revoke Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-7848",
    });
    const stream = engine.attachDeviceStream({
      deviceId: "ph7848",
      afterSeq: 0,
      send: () => {},
      close: () => {},
    });
    cleanups.push(() => stream.detach());
    engine.heartbeatMobileProvider({
      deviceId: "ph7848",
      pairingEpoch: reg.pairingEpoch,
      connectionEpoch: stream.connectionEpoch,
      canAcceptNewJob: true,
      networkEpoch: "wifi-7848",
    });

    const waitPromise = engine.invoke({
      requesterScope: "local:terminal:T1:S2",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S2",
      providerId: "device:ph7848",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
      idempotencyKey: "reenable-mid-wait",
      waitSec: 20,
    });
    for (let i = 0; i < 40 && engine.activeWaiterCount() === 0; i++) {
      await new Promise((r) => setTimeout(r, 10));
    }
    expect(engine.activeWaiterCount()).toBe(1);
    engine.setEnabled(false);
    engine.setEnabled(true); // immediately restored before callback settles!
    await expect(waitPromise).rejects.toMatchObject({ code: "edge_disabled" });
    expect(engine.activeWaiterCount()).toBe(0);

    // 3) Session rotation on T1 cancels T1's old S2 job while keeping T2's sibling job completely untouched
    const t1Old = await engine.invoke({
      requesterScope: "local:terminal:T1:S2",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S2",
      providerId: "device:ph7848",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.2", port: 80 }] },
      idempotencyKey: "t1-s2-job",
      waitSec: 0,
    });
    const t2Sibling = await engine.invoke({
      requesterScope: "local:terminal:T2:S99",
      requesterTerminalId: "T2",
      requesterSessionEpoch: "S99",
      providerId: "device:ph7848",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.3", port: 80 }] },
      idempotencyKey: "t2-sibling-job",
      waitSec: 0,
    });
    const rotated = engine.cancelJobsForTerminal("T1", { exceptSessionEpoch: "S3" });
    expect(rotated).toBe(1);
    expect(engine.store.getJob(t1Old.job.id)?.executionState).toBe("canceled");
    expect(engine.store.getJob(t2Sibling.job.id)?.executionState).toBe("pending_approval");
  });

  it("#7848 ②: local expiry reclaim, repeated close idempotency, and cold-start recovery return waiters/contexts/files to baseline", async () => {
    const home = mkHome();
    let clock = 1_700_000_000_000;
    const engine = new EdgeEngine({ home, now: () => clock });
    engine.start();

    const reg = engine.registerMobileProvider({
      deviceId: "ph-expire",
      deviceName: "Offline Phone",
      platform: "android",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-exp",
    });

    // Unleased pending job + leased running job (simulating vanished phone with SIGKILL / airplane mode)
    const jPending = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph-expire",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.10", port: 80 }] },
      idempotencyKey: "exp-pending",
      waitSec: 0,
    });
    const jLeased = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: "device:ph-expire",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.11", port: 80 }] },
      idempotencyKey: "exp-leased",
      waitSec: 0,
    });
    const snap = engine.getPendingForDevice("ph-expire");
    const meta = snap.jobs.find((j) => j.jobId === jLeased.job.id)! as { paramsDigest: string };
    engine.mobileApproval("ph-expire", jLeased.job.id, {
      decision: "approve",
      snapshot: {
        requesterScope: "local:terminal:T1:S1",
        pairingEpoch: reg.pairingEpoch,
        networkEpoch: "wifi-exp",
        providerId: "device:ph-expire",
        capabilityId: "mobile.net.tcp_batch",
        manifestHash: reg.manifestHash,
        paramsDigest: meta.paramsDigest,
        credentialRef: "none",
        credentialVersion: "none",
      },
    });
    expect(engine.activeContextCount()).toBe(2);

    // Advance past deadline + 5 min grace -> tick() expires unleased job AND reclaims vanished leased job's in-memory context
    clock += 10 * 60_000;
    engine.tick(clock);
    expect(engine.store.getJob(jPending.job.id)?.executionState).toBe("expired");
    expect(engine.activeContextCount()).toBe(0);
    expect(engine.activeWaiterCount()).toBe(0);

    // Repeated stop() & cancelJobsForTerminal() are completely idempotent
    engine.stop();
    engine.stop();
    expect(engine.cancelJobsForTerminal("T1")).toBe(0);

    // Cold restart recovers remaining leased job cleanly into reconciling with zero waiters/contexts
    const engine2 = new EdgeEngine({ home, now: () => clock });
    const recovered = engine2.start();
    cleanups.push(() => engine2.stop());
    expect(recovered.reconcilingCount).toBe(1);
    expect(engine2.store.getJob(jLeased.job.id)?.executionState).toBe("reconciling");
    expect(engine2.activeContextCount()).toBe(0);
    expect(engine2.activeWaiterCount()).toBe(0);
  });

  // -------------------------------------------------------------------------
  // 6. #7856 Regressions: Eager session switch + monotonic epoch + async read lifecycle
  // -------------------------------------------------------------------------
  it("#7856 ①: eager onSessionSwitch immediately revokes grants & cancels jobs (incl. A->B->A switch-back) while preserving first-fill", async () => {
    const home = mkHome();
    let hookToken = "";
    const daemon = buildDaemon(
      { ...defaultConfig({ HOME: home, AGENTSWITCH_HOME: home }), terminals: true, watchSessions: false, browserHost: false, taskFolders: false, leftovers: false, forgetLogins: false, modelOffers: false },
      {
        remote: null,
        terminalLauncher: (req) => {
          hookToken = req.hookToken;
          return { file: process.execPath, args: ["-e", "setInterval(() => {}, 1000)"], env: { PATH: process.env.PATH ?? "" }, hooks: false };
        },
      },
    );
    cleanups.push(() => daemon.close());

    const created = await daemon.app.request("/terminals", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ harness: "claude-code", cwd: home, mode: "manual" }),
    });
    expect(created.status).toBe(201);
    const tid = ((await created.json()) as { terminal?: { id: string }; id?: string }).terminal?.id ?? "";
    expect(tid).toBeTruthy();

    const bind = async (sid: string) => {
      await daemon.terminals!.hook(tid, hookToken, { event: "SessionStart", payload: { session_id: sid } });
      expect(daemon.terminals!.get(tid)?.agentSessionId).toBe(sid);
    };

    daemon.edge.registerMobileProvider({
      deviceId: "ph-sw",
      deviceName: "Switch Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: false,
      networkEpoch: "wifi-sw",
    });

    const invokeOne = async (key: string) => {
      const r = await daemon.app.request("/terminals/edge", {
        method: "POST",
        headers: { "content-type": "application/json", "x-agentswitch-terminal": tid, authorization: `Bearer ${hookToken}` },
        body: JSON.stringify({
          tool: "edge_invoke",
          args: {
            providerId: "device:ph-sw",
            capabilityId: "mobile.net.tcp_batch",
            params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
            idempotencyKey: key,
            waitSec: 0,
          },
        }),
      });
      const b = (await r.json()) as { text: string };
      return JSON.parse(b.text) as { jobId: string };
    };

    // First backfill (null -> session-a) MUST keep pending job alive
    const firstJob = await invokeOne("first-fill-k");
    await bind("session-a");
    expect(daemon.edge.store.getJob(firstJob.jobId)?.executionState).toBe("pending_approval");
    // Same session re-bind MUST keep pending job alive
    await bind("session-a");
    expect(daemon.edge.store.getJob(firstJob.jobId)?.executionState).toBe("pending_approval");

    // Seed a persistent grant under the pre-switch scope to confirm switch revokes it too
    const origScope = daemon.edge.store.getJob(firstJob.jobId)!.requesterScope;
    const grant = daemon.edge.store.createGrant({
      requesterScope: origScope,
      providerId: "local",
      pairingEpoch: "local-1",
      networkEpoch: null,
      capabilityId: "pc.system.info",
      manifestHash: "mh",
      effectiveRisk: "observe",
      targetOrigin: null,
      targetIdentity: null,
      allowedMethods: null,
      actionPathScope: "pc.system.info",
      paramsScopeDigest: "pd",
      credentialRef: "none",
      credentialVersion: "none",
      expiresAt: Date.now() + 60_000,
    });

    // Switch session-a -> session-b MUST immediately cancel firstJob and revoke grant with ZERO subsequent Edge request
    await bind("session-b");
    expect(daemon.edge.store.getJob(firstJob.jobId)?.executionState).toBe("canceled");
    expect(daemon.edge.store.getGrant(grant.id)?.revokedAt).not.toBeNull();

    // Switch back session-b -> session-a MUST assign a brand-new non-reusable epoch (cannot collide with earlier session-a scope)
    const jobB = await invokeOne("job-b");
    await bind("session-a");
    expect(daemon.edge.store.getJob(jobB.jobId)?.executionState).toBe("canceled");
    const jobA2 = await invokeOne("first-fill-k"); // same idempotencyKey succeeds as a fresh job under new epoch!
    expect(jobA2.jobId).not.toBe(firstJob.jobId);
    expect(daemon.edge.store.getJob(jobA2.jobId)?.requesterScope).not.toBe(origScope);
  });

  it("#7856 ②: async read paths (edge_list, edge_describe, edge_job) abort before sending and fail closed on exit, disable-restore, abort, and stop", async () => {
    for (const mode of ["normal", "exit", "disable-restore", "abort", "stop"] as const) {
      let resume!: () => void;
      let reached!: () => void;
      const gate = new Promise<void>((r) => { resume = r; });
      const waiting = new Promise<void>((r) => { reached = r; });
      const peer = { id: "p", name: "fake", fingerprint: "fp", port: 1, last: "fake", lan: [], tailnet: [], deviceId: "d", token: "t", pairedAt: 1 };
      let calls = 0;
      let live = true;
      const engine = new EdgeEngine({
        home: mkHome(),
        peerMesh: () => ({
          book: { list: () => [peer], getById: (id) => (id === "p" ? peer : undefined) },
          dialer: {
            reach: async () => { reached(); await gate; return "stub.invalid"; },
            json: async () => { calls++; return { status: 200, body: { providers: [] } }; },
          },
        }),
      });
      engine.start();
      cleanups.push(() => engine.stop());
      const tools = new EdgeTools({
        engine,
        scopeOf: () => ({ sessionEpoch: "A", rooms: [] }),
        isAlive: () => live,
      });
      const ac = new AbortController();
      const callPromise = tools.call("T", "edge_list", {}, { signal: ac.signal, cancelOnAbort: true });
      await waiting;
      if (mode === "exit") live = false;
      if (mode === "disable-restore") { engine.setEnabled(false); engine.setEnabled(true); }
      if (mode === "abort") ac.abort();
      if (mode === "stop") engine.stop();
      resume();
      const ans = await callPromise;
      expect({ mode, sent: calls, ok: !ans.isError }).toEqual({
        mode,
        sent: mode === "normal" ? 1 : 0,
        ok: mode === "normal",
      });
    }
  });

  it("#7858 ①–③: idempotent repeat cancel for leased jobs, peer tracking local expiry reclaim, and setEnabled(false) cancel without waiters", async () => {
    let clock = 1_700_000_000_000;
    let peerCancels = 0;
    const peer = { id: "p", name: "peer", fingerprint: "fp", port: 1, last: "127.0.0.1", lan: [], tailnet: [], deviceId: "d", token: "t", pairedAt: 1 };
    const engine = new EdgeEngine({
      home: mkHome(),
      now: () => clock,
      peerMesh: () => ({
        book: { list: () => [peer], getById: (id) => (id === "p" ? peer : undefined) },
        dialer: {
          reach: async () => "127.0.0.1",
          json: async (_ep, _m, path) => {
            if (path.endsWith("/cancel")) peerCancels++;
            return { status: 200, body: { jobId: "pj1", executionState: path.endsWith("/cancel") ? "canceled" : "pending_approval", deadlineAt: clock + 60_000 } };
          },
        },
      }),
    });
    engine.start();
    cleanups.push(() => engine.stop());

    const reg = engine.registerMobileProvider({
      deviceId: "ph-idemp",
      deviceName: "Idemp Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-i",
    });

    // 1) Repeat cancel on leased job only counts & emits job_cancel_requested ONCE
    const j1 = await engine.invoke({
      requesterScope: "local:terminal:A:s1",
      requesterTerminalId: "A",
      requesterSessionEpoch: "s1",
      providerId: "device:ph-idemp",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
      idempotencyKey: "idemp-leased",
      waitSec: 0,
    });
    const meta1 = engine.getPendingForDevice("ph-idemp").jobs.find((j) => j.jobId === j1.job.id)! as { paramsDigest: string };
    engine.mobileApproval("ph-idemp", j1.job.id, {
      decision: "approve",
      snapshot: {
        requesterScope: "local:terminal:A:s1",
        pairingEpoch: reg.pairingEpoch,
        networkEpoch: "wifi-i",
        providerId: "device:ph-idemp",
        capabilityId: "mobile.net.tcp_batch",
        manifestHash: reg.manifestHash,
        paramsDigest: meta1.paramsDigest,
        credentialRef: "none",
        credentialVersion: "none",
      },
    });
    const cancelEvCount = () => engine.store.listEventsAfter("ph-idemp", reg.pairingEpoch, 0).events.filter((e) => e.eventType === "job_cancel_requested").length;
    expect(engine.cancelJobsForTerminal("A")).toBe(1);
    expect(cancelEvCount()).toBe(1);
    expect(engine.cancelJobsForTerminal("A")).toBe(0);
    expect(cancelEvCount()).toBe(1);

    // 2) setEnabled(false -> true) with zero waiters cancels active pending & leased jobs
    const jPending = await engine.invoke({
      requesterScope: "local:terminal:B:s1",
      requesterTerminalId: "B",
      requesterSessionEpoch: "s1",
      providerId: "device:ph-idemp",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.2", port: 80 }] },
      idempotencyKey: "dis-pending",
      waitSec: 0,
    });
    expect(engine.activeWaiterCount()).toBe(0);
    engine.setEnabled(false);
    engine.setEnabled(true);
    expect(engine.store.getJob(jPending.job.id)?.executionState).toBe("canceled");
    expect(engine.store.getJob(jPending.job.id)?.cancelRequestedAt).not.toBeNull();

    // 3) Peer job tracking expires on local deadline via tick() without dialing stale peer cancel
    await engine.invokePeerJob({
      providerId: "node:p",
      capabilityId: "pc.system.info",
      target: null,
      params: {},
      idempotencyKey: "peer-exp",
      requesterScope: "local:terminal:C:s1",
      requesterTerminalId: "C",
      requesterSessionEpoch: "s1",
    });
    clock += 24 * 3600_000;
    engine.tick(clock);
    expect(engine.cancelJobsForTerminal("C")).toBe(0);
    await new Promise<void>((r) => setImmediate(r));
    expect(peerCancels).toBe(0);
  });

  it("#7861 R2 & R3: originDeviceId disable->re-enable mid-wait rejects /edge/mesh/jobs, and SIGINT on edgeCli job status does NOT cancel the inspected job", async () => {
    // R2: originDeviceId disabled and immediately re-enabled while POST /edge/mesh/jobs is awaiting local execution
    let releaseDns!: () => void;
    const dnsGate = new Promise<void>((r) => { releaseDns = r; });
    const engine = new EdgeEngine({
      home: mkHome(),
      ssrf: {
        lookupAll: async () => {
          await dnsGate;
          return [{ address: "127.0.0.1", family: 4 }];
        },
      },
    });
    engine.start();
    cleanups.push(() => engine.stop());
    engine.setDeviceEnabled("node-origin-1", true);

    const meshApp = new Hono();
    mountEdge(meshApp, {
      engine,
      devices: {
        getDevice: (id) => (id === "node-origin-1" ? { id, name: "Peer", platform: "macos", role: "node", revokedAt: null } : undefined),
        listDevices: () => [],
      },
      nodeBook: {
        byInbound: (id) => (id === "node-origin-1" ? ({ fingerprint: "fp-origin-1" } as never) : undefined),
      },
    });

    const meshReq = meshApp.request("/edge/mesh/jobs", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        capabilityId: "pc.net.diag",
        target: "https://example.invalid:443",
        params: {},
        idempotencyKey: "origin-toggle-1",
        requesterTerminalId: "T1",
        requesterSessionEpoch: "S1",
        waitSec: 10,
      }),
    }, markRemote({}, { deviceId: "node-origin-1", platform: "macos", role: "node" }));

    for (let i = 0; i < 40 && engine.activeWaiterCount() === 0; i++) {
      await new Promise((r) => setTimeout(r, 10));
    }
    expect(engine.activeWaiterCount()).toBe(1);
    engine.setDeviceEnabled("node-origin-1", false);
    engine.setDeviceEnabled("node-origin-1", true);
    releaseDns();

    const meshRes = await meshReq;
    expect(meshRes.status).toBe(403);
    expect(await meshRes.json()).toEqual({ error: "edge_disabled" });

    // R3: SIGINT during read-only `edgeCli job status <jobId>` MUST NOT cancel the job
    engine.registerMobileProvider({
      deviceId: "ph-ro",
      deviceName: "ReadOnly Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-ro",
    });
    const inv = await engine.invoke({
      requesterScope: "local:terminal:term-ro:S1",
      requesterTerminalId: "term-ro",
      requesterSessionEpoch: "S1",
      providerId: "device:ph-ro",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
      idempotencyKey: "keep-alive-on-status-sigint",
      waitSec: 0,
    });

    let releaseStatus!: () => void;
    const statusGate = new Promise<void>((r) => { releaseStatus = r; });
    let markStatusReceived!: () => void;
    const statusReceived = new Promise<void>((r) => { markStatusReceived = r; });
    cleanups.push(() => releaseStatus());
    const roTools = new EdgeTools({ engine, scopeOf: () => ({ sessionEpoch: "S1", rooms: [] }) });
    const roApp = new Hono();
    let holdFirst = true;
    roApp.post("/terminals/edge", async (c) => {
      const body = (await c.req.json()) as { tool: string; args: Record<string, unknown> };
      if (holdFirst && body.tool === "edge_job" && body.args.action === "status") {
        holdFirst = false;
        markStatusReceived();
        await statusGate;
      }
      return c.json(await roTools.call("term-ro", body.tool, body.args));
    });
    const roServer = listen({ fetch: roApp.fetch, hostname: "127.0.0.1", port: 0 });
    await new Promise<void>((r) => roServer.once("listening", () => r()));
    cleanups.push(() => new Promise<void>((r) => roServer.close(() => r())));
    const roPort = (roServer.address() as AddressInfo).port;

    const child = spawn(process.execPath, [EDGE_CLI_SCRIPT, "job", "status", inv.job.id], {
      env: {
        PATH: process.env.PATH ?? "",
        AGENTSWITCH_TERMINAL_URL: `http://127.0.0.1:${roPort}`,
        AGENTSWITCH_TERMINAL_ID: "term-ro",
        AGENTSWITCH_TERMINAL_HOOK_TOKEN: "tok-ro",
      },
      stdio: ["ignore", "pipe", "pipe"],
    });
    await statusReceived;
    child.kill("SIGINT");
    const exitCode = await new Promise<number | null>((r) => child.once("exit", (code) => r(code)));
    expect(exitCode).toBe(130);
    expect(engine.store.getJob(inv.job.id)?.executionState).toBe("pending_approval");
  });

  it("#7870: setEnabled(false) cancels >500 active jobs without row cap and does not duplicate cancel events on already-canceled leases", async () => {
    const engine = new EdgeEngine({ home: mkHome() });
    engine.start();
    cleanups.push(() => engine.stop());

    const reg = engine.registerMobileProvider({
      deviceId: "ph-bulk",
      deviceName: "Bulk Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-bulk",
    });

    // Create 501 pending jobs + 1 leased job
    const pendingIds: string[] = [];
    for (let i = 0; i < 501; i++) {
      const { job } = await engine.invoke({
        requesterScope: `local:terminal:tb-${i}:s1`,
        requesterTerminalId: `tb-${i}`,
        requesterSessionEpoch: "s1",
        providerId: "device:ph-bulk",
        capabilityId: "mobile.net.tcp_batch",
        params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
        idempotencyKey: `bulk-${i}`,
        waitSec: 0,
      });
      pendingIds.push(job.id);
    }
    const leased = await engine.invoke({
      requesterScope: "local:terminal:tb-leased:s1",
      requesterTerminalId: "tb-leased",
      requesterSessionEpoch: "s1",
      providerId: "device:ph-bulk",
      capabilityId: "mobile.net.tcp_batch",
      params: { targets: [{ ip: "192.168.1.2", port: 80 }] },
      idempotencyKey: "bulk-leased",
      waitSec: 0,
    });
    const leasedMeta = engine.getPendingForDevice("ph-bulk").jobs.find((j) => j.jobId === leased.job.id)! as { paramsDigest: string };
    engine.mobileApproval("ph-bulk", leased.job.id, {
      decision: "approve",
      snapshot: {
        requesterScope: "local:terminal:tb-leased:s1",
        pairingEpoch: reg.pairingEpoch,
        networkEpoch: "wifi-bulk",
        providerId: "device:ph-bulk",
        capabilityId: "mobile.net.tcp_batch",
        manifestHash: reg.manifestHash,
        paramsDigest: leasedMeta.paramsDigest,
        credentialRef: "none",
        credentialVersion: "none",
      },
    });

    const cursorBeforeDisable = engine.store.getDeviceSetting("ph-bulk")!.eventSeq;
    engine.setEnabled(false);
    const remainingPending = pendingIds.filter((id) => {
      const j = engine.store.getJob(id);
      return !j || j.executionState !== "canceled" || j.cancelRequestedAt === null;
    });
    expect(remainingPending).toHaveLength(0);
    expect(engine.store.getJob(leased.job.id)?.cancelRequestedAt).not.toBeNull();

    // Toggling enabled back ON then OFF again MUST NOT emit a duplicate job_cancel_requested for the already-canceled leased job
    const leasedEventsBefore = engine.store
      .listEventsAfter("ph-bulk", reg.pairingEpoch, cursorBeforeDisable)
      .events.filter((e) => e.eventType === "job_cancel_requested" && e.jobId === leased.job.id).length;
    expect(leasedEventsBefore).toBe(1);
    engine.setEnabled(true);
    engine.setEnabled(false);
    const leasedEventsAfter = engine.store
      .listEventsAfter("ph-bulk", reg.pairingEpoch, cursorBeforeDisable)
      .events.filter((e) => e.eventType === "job_cancel_requested" && e.jobId === leased.job.id).length;
    expect(leasedEventsAfter).toBe(1);
  }, 15_000);

  it("#7885: detach transitions >100 leases to reconciling and setDeviceEnabled(false) marks disconnected reconciling leases once", async () => {
    const engine = new EdgeEngine({ home: mkHome() });
    engine.start();
    cleanups.push(() => engine.stop());

    const reg = engine.registerMobileProvider({
      deviceId: "ph-rec",
      deviceName: "Recon Phone",
      platform: "ios",
      capabilities: [makeRawCapability("mobile.net.tcp_batch")],
      canAcceptNewJob: true,
      networkEpoch: "wifi-rec",
    });

    const ids: string[] = [];
    for (let i = 0; i < 101; i++) {
      const { job } = await engine.invoke({
        requesterScope: `local:terminal:tr-${i}:s1`,
        requesterTerminalId: `tr-${i}`,
        requesterSessionEpoch: "s1",
        providerId: "device:ph-rec",
        capabilityId: "mobile.net.tcp_batch",
        params: { targets: [{ ip: "192.168.1.1", port: 80 }] },
        idempotencyKey: `rec-${i}`,
        waitSec: 0,
      });
      const meta = engine.getPendingForDevice("ph-rec").jobs.find((j) => j.jobId === job.id)! as { paramsDigest: string };
      engine.mobileApproval("ph-rec", job.id, {
        decision: "approve",
        snapshot: {
          requesterScope: `local:terminal:tr-${i}:s1`,
          pairingEpoch: reg.pairingEpoch,
          networkEpoch: "wifi-rec",
          providerId: "device:ph-rec",
          capabilityId: "mobile.net.tcp_batch",
          manifestHash: reg.manifestHash,
          paramsDigest: meta.paramsDigest,
          credentialRef: "none",
          credentialVersion: "none",
        },
      });
      ids.push(job.id);
    }

    const stream = engine.attachDeviceStream({ deviceId: "ph-rec", afterSeq: 0, send: () => {}, close: () => {} });
    stream.detach();
    expect(ids.filter((id) => engine.store.getJob(id)?.executionState === "reconciling")).toHaveLength(101);

    const cursorBefore = engine.store.getDeviceSetting("ph-rec")!.eventSeq;
    engine.setDeviceEnabled("ph-rec", false);
    engine.setDeviceEnabled("ph-rec", true);
    engine.setDeviceEnabled("ph-rec", false);

    expect(ids.filter((id) => engine.store.getJob(id)?.cancelRequestedAt !== null)).toHaveLength(101);
    expect(ids.filter((id) => engine.store.getJob(id)?.executionState === "reconciling")).toHaveLength(101);
    const cancelEvs = engine.store
      .listEventsAfter("ph-rec", reg.pairingEpoch, cursorBefore)
      .events.filter((e) => e.eventType === "job_cancel_requested");
    expect(cancelEvs).toHaveLength(101);
  }, 15_000);
});
