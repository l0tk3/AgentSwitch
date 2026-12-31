/** Four static Agent MCP meta-tools (`edge_list`, `edge_describe`, `edge_invoke`, `edge_job`) exposed via RoomKit (§1.4).
 *  Always listed whenever the Edge subsystem is enabled so `LISTS_ONCE` CLIs (Codex, OpenCode, Grok, agy) have them. */

import type { EdgeEngine } from "./jobs.js";
import {
  DEFAULT_EDGE_WAIT_SEC,
  EdgeError,
  MAX_EDGE_WAIT_SEC,
  type EdgeSessionClient,
  type ProviderKind,
  type ProviderPlatform,
} from "./types.js";

export type EdgeKitTool = {
  readonly name: string;
  readonly description: string;
  readonly inputSchema: Record<string, unknown>;
};

export type EdgeKitAnswer = {
  readonly text: string;
  readonly isError?: true;
};

export const EDGE_TOOLS: readonly EdgeKitTool[] = [
  {
    name: "edge_list",
    description:
      "List Edge Capability Providers (this PC, 1-hop enabled peer PCs, and enabled paired mobile devices — including offline paired phones) with deviceInfo (deviceType/model/osVersion), health, available capabilities, and active sessionClient (which device most recently sent input to this session). Mobile network primitives (path, tcp_batch, tcp, dns, udp, diag, http) can also be orchestrated from shell/python scripts via `node \"$AGENTSWITCH_EDGE_CLI\"`. Capabilities are strictly limited to network primitives, diagnostics, scoped HTTP(S) probes, and PC system overview — NOT SIM/eSIM/USB/Bluetooth/hardware inspection.",
    inputSchema: {
      type: "object",
      properties: {
        kind: { type: "string", enum: ["local", "node", "mobile"] },
        platform: { type: "string", enum: ["macos", "linux", "ios", "android"] },
        namespace: { type: "string", description: "Optional capability namespace prefix such as 'pc' or 'mobile'." },
      },
      additionalProperties: false,
    },
  },
  {
    name: "edge_describe",
    description: "Inspect the full static schema, risk floor, limits, and three-state runtime availability of one capability on a specific Edge provider.",
    inputSchema: {
      type: "object",
      required: ["providerId", "capabilityId"],
      properties: {
        providerId: { type: "string" },
        capabilityId: { type: "string" },
      },
      additionalProperties: false,
    },
  },
  {
    name: "edge_invoke",
    description: `Invoke one Edge capability on an explicitly named provider. Waits up to waitSec (default ${DEFAULT_EDGE_WAIT_SEC}s, max ${MAX_EDGE_WAIT_SEC}s) for completion (including ready mobile auto-approval); if awaiting manual approval or still running, returns the jobId immediately for polling via edge_job.`,
    inputSchema: {
      type: "object",
      required: ["providerId", "capabilityId", "idempotencyKey"],
      properties: {
        providerId: { type: "string" },
        capabilityId: { type: "string" },
        target: { type: "string", description: "Structured origin (e.g. https://192.168.1.10:8443) or canonical host:port / [ipv6]:port (e.g. 192.168.1.10:22, [fd00::10]:22) depending on capability targetSpec.kind." },
        params: { type: "object", description: "Capability parameters matching edge_describe paramsSchema." },
        timeoutSec: { type: "number", minimum: 1, maximum: 30 },
        idempotencyKey: { type: "string", minLength: 1, maxLength: 128 },
        waitSec: { type: "number", minimum: 0, maximum: MAX_EDGE_WAIT_SEC },
        room: { type: "string", description: "Optional explicit room id to attach as additional scope attribution (never replaces terminal+session binding)." },
      },
      additionalProperties: false,
    },
  },
  {
    name: "edge_job",
    description: "Inspect an Edge job status, read paginated redacted result chunks, or request cancellation (persisted cancel_requested_at).",
    inputSchema: {
      type: "object",
      required: ["jobId", "action"],
      properties: {
        jobId: { type: "string" },
        action: { type: "string", enum: ["status", "result", "cancel"] },
        cursor: { type: "number", minimum: 0 },
        maxBytes: { type: "number", minimum: 256, maximum: 524288 },
        room: { type: "string" },
      },
      additionalProperties: false,
    },
  },
];

export type TerminalScopeInfo = {
  readonly sessionEpoch: string;
  readonly rooms: readonly { readonly host: string; readonly roomId: string; readonly member?: string; readonly handle: string; readonly leaseEpoch: string }[];
};

/** Resolve strict `requester_scope` (§1.4, #6636 ②): ALWAYS bound to `local:terminal:<tid>:<sessionEpoch>`,
 *  with optional verified room attribution appended ONLY when explicitly requested and unambiguous.
 *  Splits `roomIds` (credential scope: ONLY explicitly verified LOCAL room; empty when unqualified or remote!)
 *  from `redactionRoomIds` (all local rooms the terminal sits in, for defense-in-depth redaction). */
export function buildLocalRequesterScope(
  terminalId: string,
  info: TerminalScopeInfo,
  askedRoom?: string,
): {
  readonly scope: string;
  readonly roomId: string | null;
  readonly handle: string | null;
  readonly roomIds: readonly string[];
  readonly redactionRoomIds: readonly string[];
} {
  const base = `local:terminal:${terminalId}:${info.sessionEpoch}`;
  const localRedactionRoomIds = info.rooms.filter((r) => r.host === "local").map((r) => r.roomId);
  if (!askedRoom || !askedRoom.trim()) {
    // Unqualified invocation NEVER borrows any room's credential scope (#6636 ②)
    return { scope: base, roomId: null, handle: null, roomIds: [], redactionRoomIds: localRedactionRoomIds };
  }
  const q = askedRoom.trim();
  const matches = info.rooms.filter((r) => r.roomId === q || `${r.host}/${r.roomId}` === q);
  if (matches.length !== 1) {
    throw new EdgeError(400, "edge_bad_request", "ambiguous or unknown room attribution");
  }
  const r = matches[0]!;
  // Remote federated room IDs may NEVER query local PasswordBook room credentials (#6636 ②)
  const credentialRoomIds = r.host === "local" ? [r.roomId] : [];
  // Use immutable seat `member` identity in scope (display `handle` is mutable; #6647 ③)
  const memberId = r.member ?? r.handle;
  return {
    scope: `${base}+room:${r.host}:${r.roomId}:${memberId}:${r.leaseEpoch}`,
    roomId: r.roomId,
    handle: r.handle,
    roomIds: credentialRoomIds,
    redactionRoomIds: localRedactionRoomIds,
  };
}

export class EdgeTools {
  constructor(private readonly o: {
    readonly engine: EdgeEngine;
    readonly scopeOf: (terminalId: string) => TerminalScopeInfo;
    readonly sessionClientOf?: (terminalId: string) => EdgeSessionClient | null;
    /** Verify caller terminal & session epoch are still active across async waits (#7848). */
    readonly isAlive?: (terminalId: string, expectedSessionEpoch: string) => boolean;
  }) {}

  tools(): readonly EdgeKitTool[] {
    return this.o.engine.enabled ? EDGE_TOOLS : [];
  }

  has(name: string): boolean {
    return EDGE_TOOLS.some((t) => t.name === name);
  }

  async call(
    terminal: string,
    name: string,
    args: Record<string, unknown>,
    opts?: { readonly signal?: AbortSignal; readonly cancelOnAbort?: boolean },
  ): Promise<EdgeKitAnswer> {
    if (!this.o.engine.enabled) {
      return { text: JSON.stringify({ error: "edge_disabled" }), isError: true };
    }
    try {
      const termInfo = this.o.scopeOf(terminal);
      const expectedSessionEpoch = termInfo.sessionEpoch;
      const assertAlive = this.o.isAlive ? () => this.o.isAlive!(terminal, expectedSessionEpoch) : undefined;
      if (assertAlive && !assertAlive()) {
        return { text: JSON.stringify({ error: "edge_forbidden" }), isError: true };
      }
      const askedRoom = typeof args.room === "string" ? args.room : undefined;

      switch (name) {
        case "edge_list": {
          const kind = typeof args.kind === "string" ? (args.kind as ProviderKind) : undefined;
          const platform = typeof args.platform === "string" ? (args.platform as ProviderPlatform) : undefined;
          const namespace = typeof args.namespace === "string" ? args.namespace : undefined;
          const peerProviders = (!kind || kind === "node")
            ? await this.o.engine.listPeerProviders({
                ...(platform ? { platform } : {}),
                ...(namespace ? { namespace } : {}),
              })
            : [];
          if (assertAlive && !assertAlive()) {
            return { text: JSON.stringify({ error: "edge_forbidden" }), isError: true };
          }
          // Read synchronous local/mobile providers and sessionClient in the same turn AFTER awaiting peers (#7654).
          const localProviders = this.o.engine.listProviders({
            ...(kind ? { kind } : {}),
            ...(platform ? { platform } : {}),
            ...(namespace ? { namespace } : {}),
          });
          const providers = [...localProviders, ...peerProviders].map((p) => ({
            providerId: p.providerId,
            kind: p.kind,
            platform: p.platform,
            name: p.name,
            ...(p.deviceInfo ? { deviceInfo: p.deviceInfo } : {}),
            transport: p.transport,
            availability: p.availability,
            capabilities: p.capabilities.map((c) => ({
              id: c.id,
              title: c.title,
              riskFloor: c.riskFloor,
              runtimeAvailability: c.runtimeAvailability,
            })),
          }));
          const sessionClient = this.o.sessionClientOf?.(terminal) ?? null;
          return {
            text: JSON.stringify({
              ...(sessionClient ? { sessionClient } : {}),
              providers,
            }, null, 2),
          };
        }

        case "edge_describe": {
          const providerId = typeof args.providerId === "string" ? args.providerId : "";
          const capabilityId = typeof args.capabilityId === "string" ? args.capabilityId : "";
          const { provider, capability } = providerId.startsWith("node:")
            ? await this.o.engine.describePeerCapability(providerId, capabilityId)
            : this.o.engine.describeCapability(providerId, capabilityId);
          if (assertAlive && !assertAlive()) {
            return { text: JSON.stringify({ error: "edge_forbidden" }), isError: true };
          }
          return {
            text: JSON.stringify({
              providerId: provider.providerId,
              kind: provider.kind,
              platform: provider.platform,
              ...(provider.deviceInfo ? { deviceInfo: provider.deviceInfo } : {}),
              manifestHash: provider.manifestHash,
              availability: provider.availability,
              capability,
            }, null, 2),
          };
        }

        case "edge_invoke": {
          const providerId = typeof args.providerId === "string" ? args.providerId : "";
          const capabilityId = typeof args.capabilityId === "string" ? args.capabilityId : "";
          const idempotencyKey = typeof args.idempotencyKey === "string" ? args.idempotencyKey : "";
          const target = typeof args.target === "string" ? args.target : null;
          const params = args.params && typeof args.params === "object" && !Array.isArray(args.params)
            ? (args.params as Record<string, unknown>)
            : {};
          const timeoutSec = typeof args.timeoutSec === "number" ? args.timeoutSec : undefined;
          const waitSec = typeof args.waitSec === "number" ? args.waitSec : undefined;
          const scoped = buildLocalRequesterScope(terminal, termInfo, askedRoom);

          if (providerId.startsWith("node:")) {
            const peerOut = await this.o.engine.invokePeerJob({
              providerId,
              capabilityId,
              target,
              params,
              ...(timeoutSec !== undefined ? { timeoutSec } : {}),
              idempotencyKey,
              requesterScope: scoped.scope,
              requesterTerminalId: terminal,
              requesterSessionEpoch: termInfo.sessionEpoch,
              requesterHandle: scoped.handle,
              ...(waitSec !== undefined ? { waitSec } : {}),
              redactionRooms: scoped.redactionRoomIds,
              ...(opts?.signal ? { signal: opts.signal } : {}),
              ...(opts?.cancelOnAbort !== undefined ? { cancelOnAbort: opts.cancelOnAbort } : {}),
              ...(assertAlive ? { assertAlive } : {}),
            });
            if (assertAlive && !assertAlive()) {
              return { text: JSON.stringify({ error: "edge_forbidden" }), isError: true };
            }
            return {
              text: JSON.stringify(peerOut, null, 2),
              ...(peerOut.executionState === "failed" || peerOut.executionState === "denied" ? { isError: true as const } : {}),
            };
          }

          const out = await this.o.engine.invoke({
            requesterScope: scoped.scope,
            requesterTerminalId: terminal,
            requesterSessionEpoch: termInfo.sessionEpoch,
            requesterRoomId: scoped.roomId,
            requesterHandle: scoped.handle,
            rooms: scoped.roomIds,
            redactionRooms: scoped.redactionRoomIds,
            providerId,
            capabilityId,
            target,
            params,
            ...(timeoutSec !== undefined ? { timeoutSec } : {}),
            idempotencyKey,
            ...(waitSec !== undefined ? { waitSec } : {}),
            ...(opts?.signal ? { signal: opts.signal } : {}),
            ...(opts?.cancelOnAbort !== undefined ? { cancelOnAbort: opts.cancelOnAbort } : {}),
            ...(assertAlive ? { assertAlive } : {}),
          });
          if (assertAlive && !assertAlive()) {
            return { text: JSON.stringify({ error: "edge_forbidden" }), isError: true };
          }

          return {
            text: JSON.stringify({
              jobId: out.job.id,
              providerId: out.job.providerId,
              capabilityId: out.job.capabilityId,
              executionState: out.job.executionState,
              deliveryState: out.job.deliveryState,
              cancelRequested: out.job.cancelRequestedAt !== null,
              errorCode: out.job.errorCode,
              ...(out.result !== undefined ? { result: out.result } : {}),
              ...(out.hint ? { hint: out.hint } : {}),
            }, null, 2),
            ...(out.job.executionState === "failed" || out.job.executionState === "denied" ? { isError: true as const } : {}),
          };
        }

        case "edge_job": {
          const jobId = typeof args.jobId === "string" ? args.jobId : "";
          const action = typeof args.action === "string" ? args.action : "";
          const scoped = buildLocalRequesterScope(terminal, termInfo, askedRoom);

          if (jobId.startsWith("node:")) {
            if (action !== "status" && action !== "result" && action !== "cancel") {
              return { text: JSON.stringify({ error: "edge_bad_request", detail: "action must be status, result, or cancel" }), isError: true };
            }
            const cursor = typeof args.cursor === "number" ? args.cursor : 0;
            const maxBytes = typeof args.maxBytes === "number" ? args.maxBytes : undefined;
            const peerRes = await this.o.engine.peerJobAction({
              jobId,
              action,
              requesterScope: scoped.scope,
              requesterTerminalId: terminal,
              requesterSessionEpoch: termInfo.sessionEpoch,
              cursor,
              ...(maxBytes !== undefined ? { maxBytes } : {}),
              redactionRooms: scoped.redactionRoomIds,
            });
            if (assertAlive && !assertAlive()) {
              return { text: JSON.stringify({ error: "edge_forbidden" }), isError: true };
            }
            return { text: JSON.stringify(peerRes, null, 2) };
          }

          if (action === "status") {
            const job = this.o.engine.getJobForScope(jobId, scoped.scope);
            return {
              text: JSON.stringify({
                jobId: job.id,
                providerId: job.providerId,
                capabilityId: job.capabilityId,
                executionState: job.executionState,
                deliveryState: job.deliveryState,
                cancelRequested: job.cancelRequestedAt !== null,
                lastCompletedStep: job.lastCompletedStep,
                hasResult: job.resultPath !== null,
                resultSummary: job.resultSummary,
                errorCode: job.errorCode,
                deadlineAt: job.deadlineAt,
              }, null, 2),
            };
          }
          if (action === "result") {
            const cursor = typeof args.cursor === "number" ? args.cursor : 0;
            const maxBytes = typeof args.maxBytes === "number" ? args.maxBytes : undefined;
            const res = this.o.engine.readJobResultForScope(jobId, scoped.scope, {
              cursor,
              ...(maxBytes !== undefined ? { maxBytes } : {}),
            });
            return {
              text: JSON.stringify({
                jobId: res.job.id,
                executionState: res.job.executionState,
                chunk: res.chunk,
                nextCursor: res.nextCursor,
                totalBytes: res.totalBytes,
                errorCode: res.job.errorCode,
              }, null, 2),
            };
          }
          if (action === "cancel") {
            const job = this.o.engine.cancelJobForScope(jobId, scoped.scope, scoped.scope);
            return {
              text: JSON.stringify({
                jobId: job.id,
                executionState: job.executionState,
                cancelRequested: job.cancelRequestedAt !== null,
                cancelRequestedAt: job.cancelRequestedAt,
              }, null, 2),
            };
          }
          return { text: JSON.stringify({ error: "edge_bad_request", detail: "action must be status, result, or cancel" }), isError: true };
        }

        default:
          return { text: JSON.stringify({ error: "edge_not_found" }), isError: true };
      }
    } catch (err) {
      if (err instanceof EdgeError) {
        return { text: JSON.stringify({ error: err.code, detail: err.localDetail }), isError: true };
      }
      return { text: JSON.stringify({ error: "edge_internal_error" }), isError: true };
    }
  }
}
