/** Edge Capability Layer HTTP & SSE routes (§2.1 Route × Role × Resource Ownership matrix).
 *
 *  - Local-only admin routes (`/edge/providers`, `/edge/grants`, `/edge/devices`, `/edge/admin/*`):
 *    NEVER on `REMOTE_ROUTES`, explicitly refuse any remote caller (`remoteCaller(c.env) !== null`).
 *  - Phone-only remote routes (`/edge/providers/register`, `/edge/heartbeat`, `/edge/jobs/pending`,
 *    `/edge/stream`, `/edge/jobs/:id/{notice-ack,approval,claim,progress,result}`):
 *    Hard check `caller.role === "phone"` (missing `role` rejected). All errors return fixed safe codes only.
 *  - Node-only remote routes (`/edge/mesh/*`):
 *    Hard check `caller.role === "node"` (no `fromNode` legacy platform fallback); resolves full fingerprint
 *    via `book.byInbound(caller.deviceId)` and `pairingEpoch` via `edge.store` keyed by authenticated `deviceId`.
 */

import type { Context, Hono } from "hono";
import { bodyLimit } from "hono/body-limit";
import { streamSSE } from "hono/streaming";
import { z } from "zod";
import { remoteCaller, type RemoteCaller } from "../core/caller.js";
import type { EdgeEngine } from "../edge/jobs.js";
import type { EdgeTools } from "../edge/tools.js";
import { TUNNEL_EGRESS_MODES, type EdgeTunnelManager } from "../edge/tunnels.js";
import {
  ALLOWED_PROGRESS_STEPS,
  EDGE_DEVICE_TYPES,
  EDGE_ERROR_CODES,
  EdgeError,
  normalizeMobilePlatform,
  type CapabilityManifest,
  type EdgeErrorCode,
} from "../edge/types.js";
import type { NodeBook } from "../nodes/book.js";

export type EdgeDeviceRecord = {
  readonly id: string;
  readonly name: string;
  readonly platform: string;
  readonly role?: "node" | "phone";
  readonly revokedAt: number | null;
};

export type EdgeDevicesView = {
  getDevice(id: string): EdgeDeviceRecord | undefined;
  listDevices(): readonly EdgeDeviceRecord[];
};

export type EdgeApiDeps = {
  readonly engine: EdgeEngine;
  readonly tunnels?: EdgeTunnelManager;
  readonly devices: EdgeDevicesView;
  readonly nodeBook?: Pick<NodeBook, "byInbound">;
  readonly sseHeartbeatMs?: number;
  /** Terminal-scoped local Edge CLI endpoint (`POST /terminals/edge`; #7846, #7848).
   *  `verifyTerminal` returns a non-null live session generation string when the terminal is alive
   *  and its hook token matches, or `null` when exited/unknown/mismatched. */
  readonly terminalEdge?: {
    readonly tools: EdgeTools;
    readonly verifyTerminal: (id: string, token: string) => string | null;
  };
};

const RiskEnum = z.enum(["observe", "scoped_read", "mutating"]);
const RuntimeStatusEnum = z.enum(["available", "needs_user_action", "unavailable"]);

const CapabilitySchema = z.object({
  id: z.string().min(1).max(128),
  version: z.string().min(1).max(32),
  title: z.string().min(1).max(120),
  summary: z.string().min(1).max(400),
  riskFloor: RiskEnum,
  modes: z.array(z.enum(["oneshot", "subscribe"])).min(1),
  cancelable: z.boolean(),
  supportsStream: z.boolean(),
  targetSpec: z.object({
    required: z.boolean(),
    kind: z.enum(["origin", "host_port", "none"]),
    schemes: z.array(z.enum(["https", "http"])).optional(),
    identityPinning: z.array(z.literal("tls_sha256")).optional(),
  }),
  authModes: z.array(z.enum(["none", "local_device_secret", "vault"])).min(1),
  limits: z.object({
    maxTimeoutSec: z.number().int().min(1).max(300),
    maxRequestBytes: z.number().int().min(0).max(4 * 1024 * 1024),
    maxResponseBytes: z.number().int().min(0).max(4 * 1024 * 1024),
  }),
  runtimeAvailability: z.object({
    status: RuntimeStatusEnum,
    reason: z.string().max(200).optional(),
  }),
  paramsSchema: z.record(z.string(), z.unknown()),
  resultSchema: z.record(z.string(), z.unknown()),
  approvalTemplate: z.object({
    action: z.string().min(1).max(300),
    extraFields: z.array(z.string().max(64)).optional(),
  }),
});

const DeviceInfoSchema = z.object({
  deviceType: z.enum(EDGE_DEVICE_TYPES),
  model: z.string().max(80).nullable().optional(),
  osVersion: z.string().max(64).nullable().optional(),
});

const RegisterSchema = z.object({
  platform: z.enum(["ios", "android"]),
  deviceInfo: DeviceInfoSchema.nullable().optional(),
  capabilities: z.array(CapabilitySchema).max(64),
  canAcceptNewJob: z.boolean(),
  activeJobs: z.array(z.object({ jobId: z.string().min(1).max(64), resumable: z.boolean() })).max(32).optional(),
  networkEpoch: z.string().max(128).nullable().optional(),
});

const HeartbeatSchema = z.object({
  pairingEpoch: z.string().min(1).max(128),
  connectionEpoch: z.string().min(1).max(128),
  canAcceptNewJob: z.boolean(),
  activeJobs: z.array(z.object({ jobId: z.string().min(1).max(64), resumable: z.boolean() })).max(32).optional(),
  networkEpoch: z.string().max(128).nullable().optional(),
});

const ApprovalSchema = z.object({
  decision: z.enum(["approve", "deny"]),
  grantTtlSec: z.number().int().min(1).max(86_400).optional(),
  errorCode: z.enum(EDGE_ERROR_CODES).optional(),
  snapshot: z.object({
    requesterScope: z.string().max(512).optional(),
    pairingEpoch: z.string().max(128).optional(),
    networkEpoch: z.string().max(128).nullable().optional(),
    providerId: z.string().max(128).optional(),
    capabilityId: z.string().max(128).optional(),
    manifestHash: z.string().max(128).optional(),
    targetOrigin: z.string().max(1024).nullable().optional(),
    targetIdentity: z.string().max(512).nullable().optional(),
    paramsDigest: z.string().max(128).optional(),
    credentialRef: z.string().max(128).optional(),
    credentialVersion: z.string().max(128).optional(),
    expiresAt: z.number().int().optional(),
  }).optional(),
});

const ClaimSchema = z.object({
  dispatchEpoch: z.number().int().min(0),
  networkEpoch: z.string().max(128).nullable().optional(),
});

const ProgressSchema = z.object({
  dispatchEpoch: z.number().int().min(0),
  step: z.enum(ALLOWED_PROGRESS_STEPS),
});

const ResultSchema = z.object({
  dispatchEpoch: z.number().int().min(0),
  state: z.enum(["succeeded", "failed", "canceled", "interrupted", "unknown"]),
  result: z.record(z.string(), z.unknown()).optional(),
  errorCode: z.enum(EDGE_ERROR_CODES).nullable().optional(),
  targetReachable: z.object({
    origin: z.string().max(300),
    status: z.enum(["reachable", "unreachable"]),
    networkEpoch: z.string().max(128).nullable(),
  }).optional(),
});

const AdminDecisionSchema = z.object({
  decision: z.enum(["approve", "deny"]),
  grantTtlSec: z.number().int().min(1).max(86_400).optional(),
  targetIdentity: z.string().max(256).nullable().optional(),
  allowApprovedPrivate: z.boolean().optional(),
});

const DevicePatchSchema = z.object({
  edgeEnabled: z.boolean(),
});

const SettingsPatchSchema = z.object({
  localAutoApprove: z.boolean().optional(),
  remotePhoneApprovals: z.boolean().optional(),
}).strict().refine((v) => v.localAutoApprove !== undefined || v.remotePhoneApprovals !== undefined, {
  message: "at least one setting must be provided",
});

const RemoteLocalDecisionSchema = z.object({
  decision: z.enum(["approve", "deny"]),
  grantTtlSec: z.number().int().min(1).max(86_400).optional(),
  targetIdentity: z.string().max(512).nullable().optional(),
  allowApprovedPrivate: z.boolean().optional(),
  snapshot: z.object({
    capabilityId: z.string().min(1).max(128),
    manifestHash: z.string().min(1).max(128),
    paramsDigest: z.string().min(1).max(128),
    effectiveRisk: RiskEnum,
    requesterScope: z.string().min(1).max(512),
    targetOrigin: z.string().max(1024).nullable(),
    method: z.string().max(32).nullable(),
    canonicalActionPath: z.string().min(1).max(4096),
    credentialRef: z.string().min(1).max(128),
    credentialVersion: z.string().min(1).max(128),
    pairingEpoch: z.string().min(1).max(128),
  }).optional(),
});

const TerminalEdgeCallSchema = z.object({
  tool: z.enum(["edge_list", "edge_describe", "edge_invoke", "edge_job", "edge_tunnel"]),
  args: z.record(z.string(), z.unknown()).default({}),
  cancelOnAbort: z.boolean().optional(),
}).strict();

const TunnelAcceptSchema = z.object({
  decision: z.enum(["approve", "deny"]),
  errorCode: z.enum(EDGE_ERROR_CODES).optional(),
  pairingEpoch: z.string().min(1).max(128),
  networkEpoch: z.string().max(128).nullable().optional(),
  allowedSubnet: z.string().min(3).max(64).nullable().optional(),
  egressMode: z.enum(TUNNEL_EGRESS_MODES).optional(),
});

const TunnelCloseSchema = z.object({
  reason: z.string().max(64).optional(),
});

const TERMINAL_EDGE_MAX_BODY_BYTES = 256 * 1024;

const MeshInvokeSchema = z.object({
  capabilityId: z.string().min(1).max(128),
  target: z.string().max(300).nullable().optional(),
  params: z.record(z.string(), z.unknown()).default({}),
  timeoutSec: z.number().int().min(1).max(30).optional(),
  idempotencyKey: z.string().min(1).max(128),
  requesterTerminalId: z.string().min(1).max(128),
  requesterSessionEpoch: z.string().min(1).max(128),
  requesterHandle: z.string().max(64).nullable().optional(),
  waitSec: z.number().min(0).max(25).optional(),
});

function safeError(c: Context, err: unknown, isRemote: boolean) {
  if (err instanceof EdgeError) {
    // Remote routes MUST serialize ONLY the fixed safe enum code (§2.2 #4, remote/app.ts:176)
    return c.json(
      isRemote ? { error: err.code } : { error: err.code, ...(err.localDetail ? { detail: err.localDetail } : {}) },
      err.status as 400 | 401 | 403 | 404 | 409 | 413 | 500 | 502 | 503 | 504,
    );
  }
  const code: EdgeErrorCode = "edge_internal_error";
  return c.json({ error: code }, 500);
}

function requireLocalOnly(c: Context): Response | null {
  if (remoteCaller(c.env) !== null) {
    return c.json({ error: "edge_forbidden" }, 403);
  }
  return null;
}

function requirePhoneCaller(c: Context, deps: EdgeApiDeps): RemoteCaller | Response {
  const caller = remoteCaller(c.env);
  // Strict role enforcement: legacy devices missing `role` are rejected (§2.1)
  if (!caller || caller.role !== "phone") {
    return c.json({ error: "edge_forbidden" }, 403);
  }
  const dev = deps.devices.getDevice(caller.deviceId);
  if (!dev || dev.revokedAt !== null || dev.role !== "phone") {
    return c.json({ error: "edge_unauthorized" }, 401);
  }
  return caller;
}

function requireNodeCaller(c: Context, deps: EdgeApiDeps): {
  readonly caller: RemoteCaller;
  readonly fingerprint: string;
  readonly pairingEpoch: string;
  readonly scopePrefix: string;
} | Response {
  const caller = remoteCaller(c.env);
  // Hard check `role === "node"` — NEVER fall back to `fromNode` legacy platform heuristic (§2.1, #6611)
  if (!caller || caller.role !== "node") {
    return c.json({ error: "edge_forbidden" }, 403);
  }
  const dev = deps.devices.getDevice(caller.deviceId);
  if (!dev || dev.revokedAt !== null || dev.role !== "node") {
    return c.json({ error: "edge_unauthorized" }, 401);
  }
  // Resolve mutual-pairing full certificate fingerprint via `nodes/book.ts:128` `byInbound(deviceId)`
  const peer = deps.nodeBook?.byInbound(caller.deviceId);
  if (!peer) {
    return c.json({ error: "edge_forbidden" }, 403);
  }
  // Resolve `pairingEpoch` from local `edge_device_settings` keyed by the same authenticated `deviceId` (#6621)
  // AND enforce explicit PC-side peer-node opt-in (#7191: default OFF per peer node).
  let setting;
  try {
    setting = deps.engine.requireEnabledPeerNode(caller.deviceId);
  } catch (err) {
    return safeError(c, err, true);
  }
  const scopePrefix = `node:${peer.fingerprint}:${setting.pairingEpoch}`;
  return { caller, fingerprint: peer.fingerprint, pairingEpoch: setting.pairingEpoch, scopePrefix };
}

export function mountEdge(app: Hono, deps: EdgeApiDeps): void {
  const { engine } = deps;

  // =========================================================================
  // 1. LOCAL-ONLY ADMIN & APPROVAL ROUTES (NEVER in REMOTE_ROUTES)
  // =========================================================================

  app.get("/edge/settings", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    return c.json({ settings: engine.getSettings() });
  });

  app.patch("/edge/settings", async (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    const raw = await c.req.json().catch(() => null);
    const parsed = SettingsPatchSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    const patch: Partial<import("../edge/types.js").EdgeSettings> = {
      ...(parsed.data.localAutoApprove !== undefined ? { localAutoApprove: parsed.data.localAutoApprove } : {}),
      ...(parsed.data.remotePhoneApprovals !== undefined ? { remotePhoneApprovals: parsed.data.remotePhoneApprovals } : {}),
    };
    return c.json({ settings: engine.updateSettings(patch) });
  });

  app.get("/edge/providers", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    return c.json({ enabled: engine.enabled, providers: engine.listProviders() });
  });

  app.get("/edge/devices", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    const devices = deps.devices.listDevices()
      .filter((d) => d.revokedAt === null)
      .map((d) => {
        const setting = engine.store.ensureDeviceSetting(d.id, d.role ? { role: d.role } : {});
        const fingerprint = d.role === "node" ? (deps.nodeBook?.byInbound(d.id)?.fingerprint ?? null) : null;
        return {
          deviceId: d.id,
          name: d.name,
          platform: d.platform,
          role: d.role ?? null,
          fingerprint,
          edgeEnabled: setting.edgeEnabled,
          pairingEpoch: setting.pairingEpoch,
          updatedAt: setting.updatedAt,
        };
      });
    return c.json({ devices });
  });

  app.patch("/edge/devices/:id", async (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    const id = c.req.param("id");
    const devBefore = deps.devices.getDevice(id);
    if (!devBefore || devBefore.revokedAt !== null) return c.json({ error: "edge_not_found" }, 404);
    if (devBefore.role !== "phone" && devBefore.role !== "node") {
      return c.json({ error: "edge_forbidden", detail: "only paired phones or peer nodes with explicit role can be toggled for edge access" }, 403);
    }
    const raw = await c.req.json().catch(() => null);
    const parsed = DevicePatchSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    const dev = deps.devices.getDevice(id);
    if (!dev || dev.revokedAt !== null) return c.json({ error: "edge_not_found" }, 404);
    if (dev.role !== "phone" && dev.role !== "node") {
      return c.json({ error: "edge_forbidden", detail: "only paired phones or peer nodes with explicit role can be toggled for edge access" }, 403);
    }
    const setting = engine.setDeviceEnabled(id, parsed.data.edgeEnabled);
    return c.json({ setting });
  });

  app.get("/edge/grants", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    const includeRevoked = c.req.query("includeRevoked") === "1";
    return c.json({ grants: engine.store.listGrants({ includeRevoked }) });
  });

  app.delete("/edge/grants/:id", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    const revoked = engine.store.revokeGrant(c.req.param("id"));
    if (!revoked) return c.json({ error: "edge_not_found" }, 404);
    return c.json({ ok: true });
  });

  app.get("/edge/admin/pending", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    return c.json({ pending: engine.listAdminPending() });
  });

  app.get("/edge/tunnels", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    return c.json({ tunnels: deps.tunnels ? deps.tunnels.listAdminTunnels() : [] });
  });

  app.delete("/edge/tunnels/:id", (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    if (!deps.tunnels) return c.json({ error: "edge_not_found" }, 404);
    const closed = deps.tunnels.adminCloseTunnel(c.req.param("id"));
    if (!closed) return c.json({ error: "edge_not_found" }, 404);
    return c.json({ ok: true });
  });

  app.post("/edge/admin/jobs/:id/decision", async (c) => {
    const blocked = requireLocalOnly(c);
    if (blocked) return blocked;
    const raw = await c.req.json().catch(() => null);
    const parsed = AdminDecisionSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = await engine.adminDecide(c.req.param("id"), {
        decision: parsed.data.decision,
        ...(parsed.data.grantTtlSec !== undefined ? { grantTtlSec: parsed.data.grantTtlSec } : {}),
        ...(parsed.data.targetIdentity !== undefined ? { targetIdentity: parsed.data.targetIdentity } : {}),
        ...(parsed.data.allowApprovedPrivate !== undefined ? { allowApprovedPrivate: parsed.data.allowApprovedPrivate } : {}),
      });
      return c.json(out);
    } catch (err) {
      return safeError(c, err, false);
    }
  });

  // =========================================================================
  // 1b. LOCAL-ONLY TERMINAL-SCOPED EDGE CLI ROUTE (`POST /terminals/edge`)
  // NEVER on REMOTE_ROUTES; authenticated strictly via terminal hook token;
  // ONLY exposes the 4 static `edge_*` tools, zero admin/grant/device access (#7846).
  // =========================================================================

  app.post(
    "/terminals/edge",
    bodyLimit({ maxSize: TERMINAL_EDGE_MAX_BODY_BYTES, onError: (c) => c.json({ error: "edge_bad_request" }, 413) }),
    async (c) => {
      const blocked = requireLocalOnly(c);
      if (blocked) return blocked;
      const te = deps.terminalEdge;
      if (!te) return c.json({ error: "edge_disabled" }, 503);
      const id = (c.req.header("x-agentswitch-terminal") ?? "").trim();
      const token = /^Bearer\s+(\S+)\s*$/.exec(c.req.header("authorization") ?? "")?.[1] ?? "";
      const genBefore = id && token ? te.verifyTerminal(id, token) : null;
      if (!genBefore) {
        return c.json({ error: "edge_forbidden" }, 403);
      }
      const raw = await c.req.json().catch(() => null);
      // Re-verify terminal is still alive with the same session generation after async body read (#7848)
      if (te.verifyTerminal(id, token) !== genBefore) {
        return c.json({ error: "edge_forbidden" }, 403);
      }
      const parsed = TerminalEdgeCallSchema.safeParse(raw);
      if (!parsed.success) {
        return c.json({ error: "edge_bad_request" }, 400);
      }
      const answer = await te.tools.call(id, parsed.data.tool, parsed.data.args, {
        signal: c.req.raw.signal,
        // `edge_tunnel` NEVER exempts caller abort from cancellation (#7899 ②)
        cancelOnAbort: parsed.data.tool === "edge_tunnel" ? true : parsed.data.cancelOnAbort === true,
      });
      // Re-verify terminal liveness & session generation AFTER async tool wait so revoked/rotated callers never get stale output (#7848)
      if (te.verifyTerminal(id, token) !== genBefore) {
        return c.json({ error: "edge_forbidden" }, 403);
      }
      return c.json(answer);
    },
  );

  // =========================================================================
  // 2. PHONE-ONLY REVERSE-SSE PROVIDER ROUTES (on REMOTE_ROUTES)
  // =========================================================================

  app.post("/edge/providers/register", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = RegisterSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    const dev = deps.devices.getDevice(callerAfter.deviceId)!;
    const expectedPlatform = normalizeMobilePlatform(dev.platform);
    if (expectedPlatform && expectedPlatform !== parsed.data.platform) {
      return c.json({ error: "edge_bad_request" }, 400);
    }
    try {
      const normalizedDeviceInfo = parsed.data.deviceInfo === undefined
        ? undefined
        : parsed.data.deviceInfo === null
          ? null
          : {
              deviceType: parsed.data.deviceInfo.deviceType,
              ...(parsed.data.deviceInfo.model !== undefined ? { model: parsed.data.deviceInfo.model } : {}),
              ...(parsed.data.deviceInfo.osVersion !== undefined ? { osVersion: parsed.data.deviceInfo.osVersion } : {}),
            };
      const provider = engine.registerMobileProvider({
        deviceId: callerAfter.deviceId,
        deviceName: dev.name,
        platform: parsed.data.platform,
        pairedPlatform: dev.platform,
        ...(normalizedDeviceInfo !== undefined ? { deviceInfo: normalizedDeviceInfo } : {}),
        capabilities: parsed.data.capabilities as CapabilityManifest[],
        canAcceptNewJob: parsed.data.canAcceptNewJob,
        ...(parsed.data.activeJobs ? { activeJobs: parsed.data.activeJobs } : {}),
        ...(parsed.data.networkEpoch !== undefined ? { networkEpoch: parsed.data.networkEpoch } : {}),
      });
      return c.json({ provider });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/heartbeat", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = HeartbeatSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const provider = engine.heartbeatMobileProvider({
        deviceId: callerAfter.deviceId,
        pairingEpoch: parsed.data.pairingEpoch,
        connectionEpoch: parsed.data.connectionEpoch,
        canAcceptNewJob: parsed.data.canAcceptNewJob,
        ...(parsed.data.activeJobs ? { activeJobs: parsed.data.activeJobs } : {}),
        ...(parsed.data.networkEpoch !== undefined ? { networkEpoch: parsed.data.networkEpoch } : {}),
      });
      return c.json({ ok: true, availability: provider.availability });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.get("/edge/jobs/pending", (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    try {
      return c.json(engine.getPendingForDevice(caller.deviceId));
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.get("/edge/stream", (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const setting = engine.store.ensureDeviceSetting(caller.deviceId, { role: "phone" });
    if (!setting.edgeEnabled) {
      return c.json({ error: "edge_disabled" }, 403);
    }
    const afterParam = c.req.query("after");
    const afterSeq = afterParam !== undefined && /^\d+$/.test(afterParam) ? Number(afterParam) : 0;
    const heartbeatMs = deps.sseHeartbeatMs ?? 20_000;

    return streamSSE(c, async (stream) => {
      let closed = false;
      let timer: ReturnType<typeof setInterval> | null = null;
      let attached: { readonly connectionEpoch: string; readonly pairingEpoch: string; readonly detach: () => void } | null = null;
      let resolveDone!: () => void;
      const done = new Promise<void>((r) => { resolveDone = r; });
      let writeChain = Promise.resolve();

      const cleanup = (): void => {
        if (timer) { clearInterval(timer); timer = null; }
        if (attached) {
          const prev = attached;
          attached = null;
          prev.detach();
        }
      };

      const send = (event: string, data: unknown, id?: string): void => {
        if (closed) return;
        writeChain = writeChain.then(() => stream.writeSSE({
          event,
          data: JSON.stringify(data),
          ...(id !== undefined ? { id } : {}),
        })).catch(() => {
          closed = true;
          cleanup();
          resolveDone();
        });
      };
      const close = (): void => {
        if (closed) return;
        closed = true;
        cleanup();
        void writeChain.finally(() => {
          void stream.close();
          resolveDone();
        });
      };

      attached = engine.attachDeviceStream({
        deviceId: caller.deviceId,
        afterSeq,
        send,
        close,
      });

      if (!closed) {
        timer = setInterval(() => {
          if (closed || !attached) return;
          // Explicit authenticated `event: heartbeat` (NOT `: ping` comment which SSEParser drops; §1.1 #2)
          send("heartbeat", {
            deviceId: caller.deviceId,
            pairingEpoch: attached.pairingEpoch,
            connectionEpoch: attached.connectionEpoch,
            ts: Date.now(),
          });
        }, heartbeatMs);
        timer.unref();
      }

      stream.onAbort(() => {
        closed = true;
        cleanup();
        resolveDone();
      });

      await done;
      await writeChain;
    });
  });

  app.post("/edge/jobs/:id/notice-ack", (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    try {
      const job = engine.mobileNoticeAck(caller.deviceId, c.req.param("id"));
      return c.json({ ok: true, jobId: job.id, deliveryState: job.deliveryState });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/jobs/:id/approval", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = ApprovalSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = engine.mobileApproval(callerAfter.deviceId, c.req.param("id"), {
        decision: parsed.data.decision,
        ...(parsed.data.grantTtlSec !== undefined ? { grantTtlSec: parsed.data.grantTtlSec } : {}),
        ...(parsed.data.errorCode !== undefined ? { errorCode: parsed.data.errorCode } : {}),
        ...(parsed.data.snapshot ? { snapshot: parsed.data.snapshot } : {}),
      });
      return c.json({
        ok: true,
        jobId: out.job.id,
        executionState: out.job.executionState,
        dispatchEpoch: out.job.dispatchEpoch,
        ...(out.lease ? { lease: out.lease } : {}),
        ...(out.grant ? { grantId: out.grant.id, grantExpiresAt: out.grant.expiresAt } : {}),
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/jobs/:id/claim", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = ClaimSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = engine.mobileClaimQueued(
        callerAfter.deviceId,
        c.req.param("id"),
        parsed.data.dispatchEpoch,
        parsed.data.networkEpoch,
      );
      return c.json({
        ok: true,
        jobId: out.job.id,
        executionState: out.job.executionState,
        ...(out.job.grantId ? { grantId: out.job.grantId } : {}),
        lease: out.lease,
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/jobs/:id/progress", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = ProgressSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const job = engine.mobileProgress(callerAfter.deviceId, c.req.param("id"), parsed.data);
      return c.json({ ok: true, jobId: job.id, executionState: job.executionState, lastCompletedStep: job.lastCompletedStep });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/jobs/:id/result", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = ResultSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = engine.mobileResult(callerAfter.deviceId, c.req.param("id"), {
        dispatchEpoch: parsed.data.dispatchEpoch,
        state: parsed.data.state,
        ...(parsed.data.result !== undefined ? { result: parsed.data.result } : {}),
        ...(parsed.data.errorCode !== undefined ? { errorCode: parsed.data.errorCode } : {}),
        ...(parsed.data.targetReachable ? { targetReachable: parsed.data.targetReachable } : {}),
      });
      return c.json({
        ok: true,
        deliveryAcked: out.deliveryAcked,
        alreadyTerminal: out.alreadyTerminal,
        jobId: out.job.id,
        executionState: out.job.executionState,
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  // =========================================================================
  // 2a. PHONE-ONLY JUMP TUNNEL CONTROL ROUTES (on REMOTE_ROUTES; Edge v1b)
  // =========================================================================

  app.post("/edge/tunnels/:id/accept", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    if (!deps.tunnels) return c.json({ error: "edge_disabled" }, 503);
    const parsed = TunnelAcceptSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = deps.tunnels.mobileAccept(callerAfter.deviceId, c.req.param("id"), {
        decision: parsed.data.decision,
        ...(parsed.data.errorCode !== undefined ? { errorCode: parsed.data.errorCode } : {}),
        pairingEpoch: parsed.data.pairingEpoch,
        networkEpoch: parsed.data.networkEpoch ?? null,
        ...(parsed.data.allowedSubnet !== undefined ? { allowedSubnet: parsed.data.allowedSubnet } : {}),
        ...(parsed.data.egressMode !== undefined ? { egressMode: parsed.data.egressMode } : {}),
      });
      return c.json(out);
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/tunnels/:id/close", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => ({}));
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    if (!deps.tunnels) return c.json({ ok: true, tunnelId: c.req.param("id"), state: "closed" });
    const parsed = TunnelCloseSchema.safeParse(raw ?? {});
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = deps.tunnels.mobileClose(callerAfter.deviceId, c.req.param("id"), parsed.data.reason);
      return c.json(out);
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  // =========================================================================
  // 2b. PHONE-ONLY REMOTE APPROVAL ROUTES FOR LOCAL PC JOBS (on REMOTE_ROUTES)
  // =========================================================================

  app.get("/edge/local-approvals/pending", (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    try {
      const pending = engine.listRemoteLocalPending(caller.deviceId);
      return c.json({ enabled: true, pending });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/local-approvals/:id/decision", async (c) => {
    const caller = requirePhoneCaller(c, deps);
    if (caller instanceof Response) return caller;
    const raw = await c.req.json().catch(() => null);
    // Re-verify caller revocation/role after async body read (#7200)
    const callerAfter = requirePhoneCaller(c, deps);
    if (callerAfter instanceof Response) return callerAfter;
    const parsed = RemoteLocalDecisionSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    try {
      const out = await engine.remoteLocalDecide(callerAfter.deviceId, c.req.param("id"), {
        decision: parsed.data.decision,
        ...(parsed.data.grantTtlSec !== undefined ? { grantTtlSec: parsed.data.grantTtlSec } : {}),
        ...(parsed.data.targetIdentity !== undefined ? { targetIdentity: parsed.data.targetIdentity } : {}),
        ...(parsed.data.allowApprovedPrivate !== undefined ? { allowApprovedPrivate: parsed.data.allowApprovedPrivate } : {}),
        ...(parsed.data.snapshot !== undefined ? { snapshot: parsed.data.snapshot } : {}),
      });
      return c.json({
        ok: true,
        jobId: out.job.id,
        executionState: out.job.executionState,
        ...(out.grant ? { grantId: out.grant.id, grantExpiresAt: out.grant.expiresAt } : {}),
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  // =========================================================================
  // 3. NODE-ONLY 1-HOP MESH ROUTES (on REMOTE_ROUTES; strict role="node" + byInbound)
  // =========================================================================

  app.get("/edge/mesh/providers", (c) => {
    const auth = requireNodeCaller(c, deps);
    if (auth instanceof Response) return auth;
    // Strictly 1-hop: expose ONLY this node's local PC provider (NEVER re-expose phones or other nodes; §1.1)
    const providers = engine.listProviders({ kind: "local" });
    return c.json({ providers });
  });

  app.post("/edge/mesh/jobs", async (c) => {
    const authBefore = requireNodeCaller(c, deps);
    if (authBefore instanceof Response) return authBefore;
    const raw = await c.req.json().catch(() => null);
    // Re-verify caller identity, fingerprint, pairingEpoch, and enablement after async body read (#7198 ③)
    const auth = requireNodeCaller(c, deps);
    if (auth instanceof Response) return auth;
    if (auth.pairingEpoch !== authBefore.pairingEpoch || auth.fingerprint !== authBefore.fingerprint) {
      return c.json({ error: "edge_stale_epoch" }, 409);
    }
    const parsed = MeshInvokeSchema.safeParse(raw);
    if (!parsed.success) return c.json({ error: "edge_bad_request" }, 400);
    const originDisableEpochBefore = engine.deviceDisableEpochOf(auth.caller.deviceId);
    try {
      // Force trusted origin fingerprint + pairingEpoch prefix into requesterScope (§1.4, §2.1, #6611, #6621)
      const requesterScope = `${auth.scopePrefix}:terminal:${parsed.data.requesterTerminalId}:${parsed.data.requesterSessionEpoch}`;
      const out = await engine.invoke({
        requesterScope,
        requesterTerminalId: parsed.data.requesterTerminalId,
        requesterSessionEpoch: parsed.data.requesterSessionEpoch,
        requesterHandle: parsed.data.requesterHandle ?? null,
        originDeviceId: auth.caller.deviceId,
        originPairingEpoch: auth.pairingEpoch,
        providerId: "local",
        capabilityId: parsed.data.capabilityId,
        target: parsed.data.target ?? null,
        params: parsed.data.params,
        ...(parsed.data.timeoutSec !== undefined ? { timeoutSec: parsed.data.timeoutSec } : {}),
        idempotencyKey: parsed.data.idempotencyKey,
        ...(parsed.data.waitSec !== undefined ? { waitSec: parsed.data.waitSec } : {}),
      });
      // Re-verify after awaiting waitSec so revoked/disabled (or disabled-then-reenabled) peers never receive execution output (#7199 ③, #7861 R2)
      const authFinal = requireNodeCaller(c, deps);
      if (authFinal instanceof Response) return authFinal;
      if (authFinal.pairingEpoch !== auth.pairingEpoch || authFinal.fingerprint !== auth.fingerprint) {
        return c.json({ error: "edge_stale_epoch" }, 409);
      }
      if (engine.deviceDisableEpochOf(auth.caller.deviceId) !== originDisableEpochBefore) {
        return c.json({ error: "edge_disabled" }, 403);
      }
      return c.json({
        jobId: out.job.id,
        executionState: out.job.executionState,
        deliveryState: out.job.deliveryState,
        cancelRequested: out.job.cancelRequestedAt !== null,
        errorCode: out.job.errorCode,
        ...(out.result !== undefined ? { result: out.result } : {}),
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.get("/edge/mesh/jobs/:id", (c) => {
    const auth = requireNodeCaller(c, deps);
    if (auth instanceof Response) return auth;
    try {
      const tid = (c.req.query("requesterTerminalId") ?? c.req.header("x-edge-terminal") ?? "").trim();
      const se = (c.req.query("requesterSessionEpoch") ?? c.req.header("x-edge-session") ?? "").trim();
      if (!tid || !se) return c.json({ error: "edge_bad_request" }, 400);
      const expectedScope = `${auth.scopePrefix}:terminal:${tid}:${se}`;
      const job = engine.getJobForScope(c.req.param("id"), expectedScope);
      const wantResult = c.req.query("result") === "1";
      if (wantResult) {
        const cursor = /^\d+$/.test(c.req.query("cursor") ?? "") ? Number(c.req.query("cursor")) : 0;
        const rawMax = c.req.query("maxBytes");
        const maxBytes = rawMax && /^\d+$/.test(rawMax) ? Number(rawMax) : undefined;
        const out = engine.readJobResultForScope(job.id, expectedScope, {
          cursor,
          ...(maxBytes !== undefined ? { maxBytes } : {}),
        });
        return c.json({
          jobId: out.job.id,
          executionState: out.job.executionState,
          chunk: out.chunk,
          nextCursor: out.nextCursor,
          totalBytes: out.totalBytes,
          errorCode: out.job.errorCode,
        });
      }
      return c.json({
        jobId: job.id,
        executionState: job.executionState,
        deliveryState: job.deliveryState,
        cancelRequested: job.cancelRequestedAt !== null,
        hasResult: job.resultPath !== null,
        resultSummary: job.resultSummary,
        errorCode: job.errorCode,
        deadlineAt: job.deadlineAt,
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });

  app.post("/edge/mesh/jobs/:id/cancel", async (c) => {
    const authBefore = requireNodeCaller(c, deps);
    if (authBefore instanceof Response) return authBefore;
    try {
      const raw = await c.req.json().catch(() => ({})) as Record<string, unknown>;
      const auth = requireNodeCaller(c, deps);
      if (auth instanceof Response) return auth;
      if (auth.pairingEpoch !== authBefore.pairingEpoch || auth.fingerprint !== authBefore.fingerprint) {
        return c.json({ error: "edge_stale_epoch" }, 409);
      }
      const tid = (typeof raw?.requesterTerminalId === "string" ? raw.requesterTerminalId : (c.req.query("requesterTerminalId") ?? c.req.header("x-edge-terminal") ?? "")).trim();
      const se = (typeof raw?.requesterSessionEpoch === "string" ? raw.requesterSessionEpoch : (c.req.query("requesterSessionEpoch") ?? c.req.header("x-edge-session") ?? "")).trim();
      if (!tid || !se) return c.json({ error: "edge_bad_request" }, 400);
      const expectedScope = `${auth.scopePrefix}:terminal:${tid}:${se}`;
      const updated = engine.cancelJobForScope(c.req.param("id"), expectedScope, expectedScope);
      return c.json({
        ok: true,
        jobId: updated.id,
        executionState: updated.executionState,
        cancelRequested: updated.cancelRequestedAt !== null,
      });
    } catch (err) {
      return safeError(c, err, true);
    }
  });
}
