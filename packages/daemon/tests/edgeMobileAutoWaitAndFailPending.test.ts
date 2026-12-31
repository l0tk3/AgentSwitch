import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Hono } from "hono";
import { afterEach, describe, expect, it } from "vitest";
import { mountEdge } from "../src/api/edge.js";
import { markRemote } from "../src/core/caller.js";
import { EdgeEngine } from "../src/edge/jobs.js";
import { EdgeTools } from "../src/edge/tools.js";
import { EdgeError, type CapabilityManifest } from "../src/edge/types.js";
import { NodeBook } from "../src/nodes/book.js";
import { DeviceStore } from "../src/remote/deviceStore.js";

const MOBILE_PATH_CAP: CapabilityManifest = {
  id: "mobile.net.path",
  version: "1",
  title: "Mobile Network Path",
  summary: "Report already-observed mobile network path without probing.",
  riskFloor: "observe",
  modes: ["oneshot"],
  cancelable: false,
  supportsStream: false,
  targetSpec: { required: false, kind: "none" },
  authModes: ["none"],
  limits: { maxTimeoutSec: 5, maxRequestBytes: 1024, maxResponseBytes: 16384 },
  runtimeAvailability: { status: "available" },
  paramsSchema: { type: "object", properties: {}, additionalProperties: false },
  resultSchema: { type: "object" },
  approvalTemplate: { action: "Inspect observed mobile network path", extraFields: ["impactSummary"] },
};

const MOBILE_HTTP_CAP: CapabilityManifest = {
  id: "mobile.net.http",
  version: "1",
  title: "Mobile Scoped HTTP(S)",
  summary: "Send one scoped HTTP(S) request from mobile.",
  riskFloor: "scoped_read",
  modes: ["oneshot"],
  cancelable: true,
  supportsStream: false,
  targetSpec: { required: true, kind: "origin", schemes: ["https", "http"], identityPinning: ["tls_sha256"] },
  authModes: ["none", "local_device_secret"],
  limits: { maxTimeoutSec: 30, maxRequestBytes: 65536, maxResponseBytes: 524288 },
  runtimeAvailability: { status: "available" },
  paramsSchema: {
    type: "object",
    required: ["method", "path"],
    properties: {
      method: { type: "string" },
      path: { type: "string" },
      credentialRef: { type: "string" },
    },
  },
  resultSchema: { type: "object" },
  approvalTemplate: { action: "Send {{method}} to {{target.origin}}{{path}}", extraFields: ["impactSummary"] },
};

describe("Edge v1.8.6 mobile auto-approve wait & pre-probe failPending (#7583, #7587)", () => {
  const dirs: string[] = [];
  const cleanups: (() => void | Promise<void>)[] = [];

  afterEach(async () => {
    for (const fn of cleanups.splice(0)) await fn();
    for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true });
  });

  async function setup() {
    const home = mkdtempSync(join(tmpdir(), "as-edge-v186-"));
    dirs.push(home);
    const devices = new DeviceStore({ dbPath: join(home, "agentswitch.db") });
    const nodeBook = new NodeBook(join(home, "nodes"));
    const engine = new EdgeEngine({ home });
    engine.start();
    cleanups.push(() => {
      try { engine.stop(); } catch { /* already stopped */ }
      try { devices.close(); } catch { /* ignore */ }
    });

    const app = new Hono();
    mountEdge(app, { engine, devices, nodeBook });

    const phone = devices.createDevice({ name: "iPhone", platform: "ios", tokenHash: "h-phone", role: "phone" });
    const otherPhone = devices.createDevice({ name: "Android", platform: "android", tokenHash: "h-other", role: "phone" });
    engine.setDeviceEnabled(phone.id, true);
    engine.setDeviceEnabled(otherPhone.id, true);

    const phoneReq = async (method: string, path: string, body?: unknown, devId = phone.id, platform = "ios") => {
      const res = await app.fetch(
        new Request(`http://local${path}`, {
          method,
          headers: { "content-type": "application/json" },
          ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
        }),
        markRemote({}, { deviceId: devId, platform, role: "phone" }),
      );
      return { status: res.status, body: await res.json() as Record<string, unknown> };
    };

    const bringPhoneReady = async (canAcceptNewJob = true, networkEpoch = "net-1") => {
      const regRes = await phoneReq("POST", "/edge/providers/register", {
        platform: "ios",
        capabilities: [MOBILE_PATH_CAP, MOBILE_HTTP_CAP],
        canAcceptNewJob,
        networkEpoch,
      });
      expect(regRes.status).toBe(200);
      const reg = regRes.body.provider as { manifestHash: string; pairingEpoch: string };
      const stream = engine.attachDeviceStream({
        deviceId: phone.id,
        afterSeq: 0,
        send: () => {},
        close: () => {},
      });
      cleanups.push(() => { try { stream.detach(); } catch { /* ignore */ } });
      const hb = await phoneReq("POST", "/edge/heartbeat", {
        pairingEpoch: stream.pairingEpoch,
        connectionEpoch: stream.connectionEpoch,
        canAcceptNewJob,
        networkEpoch,
      });
      expect(hb.status).toBe(200);
      return { reg, stream };
    };

    const { reg } = await bringPhoneReady(true, "net-1");

    const tools = new EdgeTools({
      engine,
      scopeOf: () => ({ sessionEpoch: "S1", rooms: [] }),
    });

    return { engine, devices, tools, phone, otherPhone, reg, phoneReq, bringPhoneReady };
  }

  it("edge_invoke waits through pending_approval -> accepted -> succeeded for ready no-credential mobile in one call", async () => {
    const { engine, tools, phone, reg, phoneReq } = await setup();

    const invokePromise = tools.call("T1", "edge_invoke", {
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      params: {},
      idempotencyKey: "k-mobile-one-shot",
      waitSec: 5,
    });

    await new Promise((r) => setTimeout(r, 25));
    const pendingRes = await phoneReq("GET", "/edge/jobs/pending");
    expect(pendingRes.status).toBe(200);
    const jobs = pendingRes.body.jobs as {
      jobId: string;
      paramsDigest: string;
      requesterScope: string;
      pairingEpoch: string;
      deadlineAt: number;
    }[];
    expect(jobs).toHaveLength(1);
    const job = jobs[0]!;

    // Approving transitions pending_approval -> accepted and triggers notifyJob; invoke MUST NOT wake prematurely at accepted
    const approveRes = await phoneReq("POST", `/edge/jobs/${job.jobId}/approval`, {
      decision: "approve",
      snapshot: {
        requesterScope: job.requesterScope,
        pairingEpoch: job.pairingEpoch,
        networkEpoch: "net-1",
        providerId: `device:${phone.id}`,
        capabilityId: "mobile.net.path",
        manifestHash: reg.manifestHash,
        targetOrigin: null,
        targetIdentity: null,
        paramsDigest: job.paramsDigest,
        credentialRef: "none",
        credentialVersion: "none",
        expiresAt: job.deadlineAt,
      },
    });
    expect(approveRes.status).toBe(200);
    const lease = approveRes.body.lease as { dispatchEpoch: number };

    // Confirm invokePromise is STILL waiting after accepted
    let settledEarly = false;
    void invokePromise.then(() => { settledEarly = true; });
    await new Promise((r) => setTimeout(r, 40));
    expect(settledEarly).toBe(false);

    // Submitting final succeeded result wakes invokePromise immediately with inline result
    const resultRes = await phoneReq("POST", `/edge/jobs/${job.jobId}/result`, {
      dispatchEpoch: lease.dispatchEpoch,
      state: "succeeded",
      result: { status: "satisfied", interfaceTypes: ["wifi"] },
    });
    expect(resultRes.status).toBe(200);

    const out = JSON.parse((await invokePromise).text) as {
      jobId: string;
      executionState: string;
      result?: { status: string; interfaceTypes: string[] };
    };
    expect(out.jobId).toBe(job.jobId);
    expect(out.executionState).toBe("succeeded");
    expect(out.result).toEqual({ status: "satisfied", interfaceTypes: ["wifi"] });
    expect(engine.store.getJob(job.jobId)?.executionState).toBe("succeeded");
  });

  it("mobileApproval deny with errorCode transitions pending_approval -> failed and wakes waiting edge_invoke immediately", async () => {
    const { engine, tools, phone, phoneReq } = await setup();

    const invokePromise = tools.call("T1", "edge_invoke", {
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.http",
      target: "https://example.com",
      params: { method: "HEAD", path: "/" },
      idempotencyKey: "k-mobile-probe-fail",
      waitSec: 5,
    });

    await new Promise((r) => setTimeout(r, 25));
    const pendingRes = await phoneReq("GET", "/edge/jobs/pending");
    const job = (pendingRes.body.jobs as { jobId: string }[])[0]!;

    const t0 = Date.now();
    const denyRes = await phoneReq("POST", `/edge/jobs/${job.jobId}/approval`, {
      decision: "deny",
      errorCode: "edge_ssrf_blocked",
    });
    expect(denyRes.status).toBe(200);
    expect(denyRes.body.executionState).toBe("failed");

    const out = JSON.parse((await invokePromise).text) as {
      jobId: string;
      executionState: string;
      deliveryState: string;
      errorCode: string | null;
    };
    expect(Date.now() - t0).toBeLessThan(1000);
    expect(out.jobId).toBe(job.jobId);
    expect(out.executionState).toBe("failed");
    expect(out.deliveryState).toBe("acked");
    expect(out.errorCode).toBe("edge_ssrf_blocked");

    const audit = engine.store.listAudit(10).find((a) => a.jobId === job.jobId && a.event === "job_failed");
    expect(audit?.errorCode).toBe("edge_ssrf_blocked");
  });

  it("mobileApproval deny without errorCode or with edge_denied preserves denied semantics and enforces validation/ownership/CAS", async () => {
    const { engine, phone, otherPhone, phoneReq } = await setup();

    const j1 = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      target: null,
      params: {},
      idempotencyKey: "k-legacy-deny",
      waitSec: 0,
    });
    // Invalid arbitrary errorCode rejected with 400 (HTTP route AND direct store boundary)
    const bad = await phoneReq("POST", `/edge/jobs/${j1.job.id}/approval`, {
      decision: "deny",
      errorCode: "arbitrary_evil_code",
    });
    expect(bad.status).toBe(400);
    expect(bad.body.error).toBe("edge_bad_request");
    expect(() => engine.store.failPending(j1.job.id, {
      providerId: j1.job.providerId,
      pairingEpoch: j1.job.pairingEpoch,
      errorCode: "arbitrary_evil_code" as never,
      actor: j1.job.providerId,
    })).toThrowError(expect.objectContaining({ status: 400, code: "edge_bad_request" }));
    expect(engine.store.getJob(j1.job.id)?.executionState).toBe("pending_approval");
    expect(engine.store.listAudit(10).some((a) => a.errorCode === "arbitrary_evil_code")).toBe(false);

    // Another paired phone cannot fail someone else's job
    const wrongDev = await phoneReq("POST", `/edge/jobs/${j1.job.id}/approval`, {
      decision: "deny",
      errorCode: "edge_ssrf_blocked",
    }, otherPhone.id, "android");
    expect(wrongDev.status).toBe(404);
    expect(wrongDev.body.error).toBe("edge_not_found");

    // Plain deny -> denied / edge_denied
    const denied = await phoneReq("POST", `/edge/jobs/${j1.job.id}/approval`, { decision: "deny" });
    expect(denied.status).toBe(200);
    expect(denied.body.executionState).toBe("denied");
    expect(engine.store.getJob(j1.job.id)?.errorCode).toBe("edge_denied");

    // Re-submitting failPending on already-terminal job returns 409 edge_expired
    const replay = await phoneReq("POST", `/edge/jobs/${j1.job.id}/approval`, {
      decision: "deny",
      errorCode: "edge_ssrf_blocked",
    });
    expect(replay.status).toBe(409);
    expect(replay.body.error).toBe("edge_expired");
    expect(engine.store.getJob(j1.job.id)?.executionState).toBe("denied");

    // Explicit errorCode: "edge_denied" also keeps denied semantics
    const j2 = await engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      target: null,
      params: {},
      idempotencyKey: "k-explicit-edge-denied",
      waitSec: 0,
    });
    const d2 = await phoneReq("POST", `/edge/jobs/${j2.job.id}/approval`, {
      decision: "deny",
      errorCode: "edge_denied",
    });
    expect(d2.status).toBe(200);
    expect(d2.body.executionState).toBe("denied");
    expect(engine.store.getJob(j2.job.id)?.errorCode).toBe("edge_denied");
  });

  it("preserves immediate non-blocking return for credentialed, not-ready, and waitSec=0 mobile invokes, and wakes on disable/stop", async () => {
    const { engine, tools, phone, bringPhoneReady } = await setup();

    // 1. Credentialed mobile job MUST return immediately without blocking waitSec
    const tCred = Date.now();
    const credOut = JSON.parse((await tools.call("T1", "edge_invoke", {
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.http",
      target: "https://api.example.com",
      params: { method: "GET", path: "/me", credentialRef: "local:token1" },
      idempotencyKey: "k-cred-no-wait",
      waitSec: 5,
    })).text) as { executionState: string; hint?: string };
    expect(Date.now() - tCred).toBeLessThan(500);
    expect(credOut.executionState).toBe("pending_approval");
    expect(credOut.hint).toContain("Awaiting foreground user approval");

    // 2. waitSec=0 on ready no-credential mobile job returns immediately with auto-approval hint
    const tZero = Date.now();
    const zeroOut = JSON.parse((await tools.call("T1", "edge_invoke", {
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      params: {},
      idempotencyKey: "k-wait-zero",
      waitSec: 0,
    })).text) as { executionState: string; hint?: string };
    expect(Date.now() - tZero).toBeLessThan(500);
    expect(zeroOut.executionState).toBe("pending_approval");
    expect(zeroOut.hint).toContain("auto-approval");

    // 3. Disabling device mid-wait wakes waiting edge_invoke immediately as canceled
    const tDis = Date.now();
    const disableWait = tools.call("T1", "edge_invoke", {
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      params: {},
      idempotencyKey: "k-disable-mid-wait",
      waitSec: 5,
    });
    await new Promise((r) => setTimeout(r, 25));
    engine.setDeviceEnabled(phone.id, false);
    const disOut = JSON.parse((await disableWait).text) as { executionState: string };
    expect(Date.now() - tDis).toBeLessThan(1000);
    expect(disOut.executionState).toBe("canceled");

    // 4. Re-enable with canAcceptNewJob=false -> returns immediately without waiting
    engine.setDeviceEnabled(phone.id, true);
    await bringPhoneReady(false, "net-2");
    const tBusy = Date.now();
    const busyOut = JSON.parse((await tools.call("T1", "edge_invoke", {
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      params: {},
      idempotencyKey: "k-not-ready-no-wait",
      waitSec: 5,
    })).text) as { executionState: string };
    expect(Date.now() - tBusy).toBeLessThan(500);
    expect(busyOut.executionState).toBe("pending_approval");

    // 5. engine.stop() mid-wait wakes immediately with 503 edge_disabled
    await bringPhoneReady(true, "net-2");
    const tStop = Date.now();
    const stopWait = engine.invoke({
      requesterScope: "local:terminal:T1:S1",
      requesterTerminalId: "T1",
      requesterSessionEpoch: "S1",
      providerId: `device:${phone.id}`,
      capabilityId: "mobile.net.path",
      target: null,
      params: {},
      idempotencyKey: "k-stop-mid-wait",
      waitSec: 5,
    });
    await new Promise((r) => setTimeout(r, 25));
    engine.stop();
    await expect(stopWait).rejects.toMatchObject({ status: 503, code: "edge_disabled" } satisfies Partial<EdgeError>);
    expect(Date.now() - tStop).toBeLessThan(1000);
  });
});
