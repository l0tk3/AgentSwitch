/** EdgeEngine: unified job orchestrator, local PC executor, protected result store, and mobile SSE event hub (§1–§5, #6635–#6639). */

import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { arch, release } from "node:os";
import { basename, join, resolve } from "node:path";
import type { PasswordBook } from "../vault/passwords.js";
import type { RedactionStore } from "../vault/words.js";
import {
  buildFrozenSnapshot,
  canonicalActionPathOf,
  evaluateEffectiveRisk,
  grantMatchesSnapshot,
  impactSummaryOf,
  RAW_L4_CAPABILITY_RE,
  validateGrantPolicy,
} from "./policy.js";
import { PC_CAPABILITIES, PcProvider, pcPlatform, resolveVaultCredentialMeta } from "./pcProvider.js";
import { EdgeRedactor } from "./redact.js";
import { EdgeRegistry } from "./registry.js";
import { parseHostPortTarget, parseStructuredTarget, type SsrfPolicyOptions } from "./ssrf.js";
import { deviceIdFromProvider, EdgeStore, type GrantInsertInput } from "./store.js";
import {
  ALLOWED_PROGRESS_STEP_SET,
  canonicalJson,
  computeRequestDigest,
  DEFAULT_EDGE_WAIT_SEC,
  DEFAULT_RESULT_TTL_MS,
  defaultDeviceInfoForPlatform,
  defaultDeviceInfoForRawMobilePlatform,
  EDGE_ERROR_CODE_SET,
  EdgeError,
  MAX_EDGE_RESULT_BYTES,
  MAX_EDGE_WAIT_SEC,
  normalizeMobilePlatform,
  sanitizeEdgeDeviceInfo,
  sha256Hex,
  TERMINAL_STATES,
  type CapabilityManifest,
  type EdgeDeviceInfo,
  type EdgeErrorCode,
  type EdgeGrantRow,
  type EdgeJobRow,
  type EdgeProvider,
  type EdgeSettings,
  type ExecLease,
  type FrozenApprovalSnapshot,
  type PendingApprovalSummary,
  type ProviderKind,
  type ProviderPlatform,
  type RemoteLocalApprovalSnapshot,
  type RiskLevel,
} from "./types.js";

export type PartialApprovalSnapshot = {
  readonly [K in keyof FrozenApprovalSnapshot]?: FrozenApprovalSnapshot[K] | undefined;
};

type PendingJobContext = {
  readonly jobId: string;
  readonly requesterScope: string;
  readonly providerId: string;
  readonly pairingEpoch: string;
  readonly networkEpoch: string | null;
  readonly capabilityId: string;
  readonly manifestHash: string;
  readonly effectiveRisk: RiskLevel;
  readonly method: string | null;
  readonly readOnlyUnverified: boolean;
  readonly targetOrigin: string | null;
  readonly targetIdentity: string | null;
  readonly canonicalActionPath: string;
  readonly impactSummary: string;
  /** Immutable canonical JSON bytes frozen at enqueue time (prevents in-process mutation drift; #6653 ③, #6655 ③). */
  readonly canonicalParamsJson: string;
  readonly params: Record<string, unknown>;
  readonly paramsDigest: string;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly allowApprovedPrivate: boolean;
  readonly autoApprovedBy: "local_setting" | "peer_switch" | null;
  readonly credentialRooms: readonly string[];
  readonly redactionRooms: readonly string[];
  readonly timeoutMs: number;
};

type StreamListener = {
  readonly deviceId: string;
  readonly pairingEpoch: string;
  readonly connectionEpoch: string;
  lastSentSeq: number;
  readonly send: (event: string, data: unknown, id?: string) => void;
  readonly close: () => void;
};

export type EdgeCallLifecycle = {
  readonly signal?: AbortSignal;
  readonly assertAlive?: () => boolean;
};

export type EdgeInvokeRequest = {
  readonly requesterScope: string;
  readonly requesterTerminalId: string;
  readonly requesterSessionEpoch: string;
  readonly requesterRoomId?: string | null;
  readonly requesterHandle?: string | null;
  readonly originDeviceId?: string | null;
  readonly originPairingEpoch?: string | null;
  /** Strictly explicitly-approved local room(s) allowed for vault credential lookup (never unqualified multi-room or remote rooms; #6636 ②). */
  readonly rooms?: readonly string[];
  /** All local rooms the terminal sits in for defense-in-depth redaction. */
  readonly redactionRooms?: readonly string[];
  readonly providerId: string;
  readonly capabilityId: string;
  readonly target?: string | null;
  readonly params: Record<string, unknown>;
  readonly timeoutSec?: number;
  readonly idempotencyKey: string;
  readonly waitSec?: number;
  /** Optional caller abort signal (e.g. HTTP client disconnect on POST /terminals/edge; #7846). */
  readonly signal?: AbortSignal;
  /** When true, aborting while waiting cancels the non-terminal job immediately (CLI Ctrl-C cleanup; #7846). */
  readonly cancelOnAbort?: boolean;
  /** Live caller-session predicate re-checked before side effects and after async waits (#7848). */
  readonly assertAlive?: () => boolean;
};

/** Structural peer record & dialer contracts (keeps `edge/` decoupled from `nodes/` per `tests/layers.test.ts`). */
export type EdgePeerRecord = {
  readonly id: string;
  readonly name: string;
  readonly fingerprint: string;
  readonly port: number;
  readonly last: string | null;
  readonly lan: readonly string[];
  readonly tailnet: readonly string[];
  readonly deviceId: string;
  readonly token: string;
  readonly pairedAt: number;
};

export type EdgePeerMesh = {
  readonly book: {
    list(): readonly EdgePeerRecord[];
    getById(id: string): EdgePeerRecord | undefined;
  };
  readonly dialer: {
    reach(node: {
      readonly fingerprint: string;
      readonly port: number;
      readonly last: string | null;
      readonly lan: readonly string[];
      readonly tailnet: readonly string[];
    }): Promise<string | null>;
    json(
      target: { readonly host: string; readonly port: number; readonly fingerprint: string },
      method: string,
      path: string,
      opts?: { readonly token?: string; readonly json?: unknown; readonly timeoutMs?: number },
    ): Promise<{ readonly status: number; readonly body: Record<string, unknown> }>;
  };
};

export type EdgePairedPhoneRecord = {
  readonly id: string;
  readonly name: string;
  readonly platform: string;
  readonly role?: string;
  readonly revokedAt: number | null;
};

export type EdgeEngineDeps = {
  readonly home: string;
  readonly dbPath?: string;
  readonly nodeName?: () => string;
  readonly localDeviceInfo?: () => EdgeDeviceInfo;
  readonly pairedPhones?: () => readonly EdgePairedPhoneRecord[];
  readonly peerMesh?: () => EdgePeerMesh | null;
  readonly ssrf?: SsrfPolicyOptions;
  readonly passwords?: PasswordBook | null;
  readonly redactionStore?: Pick<RedactionStore, "words"> | null;
  readonly now?: () => number;
  readonly enabled?: boolean;
  readonly heartbeatTtlMs?: number;
  readonly onEnabledChanged?: () => void;
  /** Tests only: allow self-signed TLS certs on local mock servers. */
  readonly testAllowSelfSignedTls?: boolean;
};

/** Extract peer pairingEpoch from `node:<fp>:<pairingEpoch>:...` scope when caller did not pass explicit `originPairingEpoch`. */
function extractOriginPairingEpoch(requesterScope: string): string | null {
  const m = /^node:[^:]+:([^:]+):/.exec(requesterScope);
  return m ? m[1]! : null;
}

/** Step back from `end` over UTF-8 continuation bytes (`10xxxxxx`) so chunks never bisect a multi-byte character (#6637 ③). */
function utf8SafeEnd(buf: Buffer, start: number, maxBytes: number): number {
  let end = Math.min(buf.byteLength, start + maxBytes);
  if (end >= buf.byteLength) return buf.byteLength;
  while (end > start && (buf[end]! & 0xc0) === 0x80) {
    end--;
  }
  return end > start ? end : Math.min(buf.byteLength, start + maxBytes);
}

/** Stable pairing identity for a peer node (full cert fingerprint + outbound deviceId + pairedAt + token; never mutable display `name`; #7445). */
function peerPairingKeyOf(peer: EdgePeerRecord): string {
  return sha256Hex(`${peer.fingerprint}\0${peer.deviceId}\0${peer.pairedAt}\0${peer.token}`);
}

let cachedLocalDeviceInfo: EdgeDeviceInfo | null = null;

/** Detect non-PII hardware model & OS version for this PC once per process (#7603). */
export function detectLocalDeviceInfo(): EdgeDeviceInfo {
  if (cachedLocalDeviceInfo) return cachedLocalDeviceInfo;
  if (process.platform === "darwin") {
    let model: string | null = null;
    let osVersion: string | null = null;
    try {
      const m = execFileSync("/usr/sbin/sysctl", ["-n", "hw.model"], {
        encoding: "utf8",
        timeout: 1500,
        stdio: ["ignore", "pipe", "ignore"],
      }).trim();
      if (m) model = m;
    } catch { /* fallback below */ }
    try {
      const v = execFileSync("/usr/bin/sw_vers", ["-productVersion"], {
        encoding: "utf8",
        timeout: 1500,
        stdio: ["ignore", "pipe", "ignore"],
      }).trim();
      if (v) osVersion = `macOS ${v}`;
    } catch { /* fallback below */ }
    cachedLocalDeviceInfo = sanitizeEdgeDeviceInfo({
      deviceType: "mac",
      model: model ?? arch(),
      osVersion: osVersion ?? `Darwin ${release()}`,
    }) ?? { deviceType: "mac" };
    return cachedLocalDeviceInfo;
  }
  cachedLocalDeviceInfo = sanitizeEdgeDeviceInfo({
    deviceType: "linux_pc",
    model: arch(),
    osVersion: `Linux ${release()}`,
  }) ?? { deviceType: "linux_pc" };
  return cachedLocalDeviceInfo;
}

function deviceTypeMatchesPlatform(platform: "ios" | "android", deviceType: EdgeDeviceInfo["deviceType"]): boolean {
  return platform === "ios"
    ? (deviceType === "iphone" || deviceType === "ipad")
    : (deviceType === "android_phone" || deviceType === "android_tablet");
}

export class EdgeEngine {
  readonly store: EdgeStore;
  readonly registry: EdgeRegistry;
  private readonly pc: PcProvider;
  private readonly resultsDir: string;
  private readonly now: () => number;
  private readonly localPairingEpoch: string;
  private readonly pendingContexts = new Map<string, PendingJobContext>();
  /** Server-side lease issuance evidence for reachability updates (shared monotonic seq across `/approval` & `/claim`; #6685, #6687). */
  private readonly leaseEvidence = new Map<string, { readonly networkEpoch: string; readonly issuedAt: number; readonly issueSeq: number }>();
  private leaseIssueSeq = 0;
  private readonly waiters = new Map<string, Set<() => void>>();
  private readonly runningAborts = new Map<string, AbortController>();
  private readonly activePeerJobsByTerminal = new Map<
    string,
    Map<
      string,
      {
        readonly requesterScope: string;
        readonly requesterTerminalId: string;
        readonly requesterSessionEpoch: string;
        readonly deadlineAt: number;
      }
    >
  >();
  private readonly deviceDisableEpoch = new Map<string, number>();
  private readonly streams = new Set<StreamListener>();
  private tunnelHooks: {
    readonly onDisableAll: (reason: string) => void;
    readonly onDisableDevice: (deviceId: string, reason: string) => void;
    readonly onRevokeDevice: (deviceId: string) => void;
    readonly onCancelTerminal: (terminalId: string, exceptSessionEpoch?: string) => void;
    readonly onStop: () => void;
  } | null = null;
  private sweepTimer: ReturnType<typeof setInterval> | null = null;
  private enableEpoch = 0;
  private stopped = false;
  private _enabled: boolean;

  constructor(private readonly deps: EdgeEngineDeps) {
    this.now = deps.now ?? Date.now;
    this._enabled = deps.enabled ?? true;
    this.localPairingEpoch = `local-${randomBytes(8).toString("hex")}`;

    const edgeDir = join(deps.home, "edge");
    this.resultsDir = join(edgeDir, "results");
    mkdirSync(this.resultsDir, { recursive: true, mode: 0o700 });
    try { chmodSync(edgeDir, 0o700); chmodSync(this.resultsDir, 0o700); } catch { /* ignore */ }

    this.store = new EdgeStore({ dbPath: deps.dbPath ?? join(deps.home, "agentswitch.db"), now: this.now });
    this.registry = new EdgeRegistry({
      now: this.now,
      ...(deps.heartbeatTtlMs !== undefined ? { heartbeatTtlMs: deps.heartbeatTtlMs } : {}),
    });
    this.pc = new PcProvider({
      home: deps.home,
      ...(deps.ssrf ? { ssrf: deps.ssrf } : {}),
      passwords: deps.passwords ?? null,
      redactionStore: deps.redactionStore ?? null,
      ...(deps.testAllowSelfSignedTls ? { testAllowSelfSignedTls: true } : {}),
    });
  }

  get enabled(): boolean {
    return this._enabled;
  }

  /** Monotonic disable/revocation epoch for a paired phone or peer node (#7861 R2). */
  deviceDisableEpochOf(deviceId: string): number {
    return this.deviceDisableEpoch.get(deviceId) ?? 0;
  }

  /** Monotonic enablement epoch bumped whenever Edge is disabled or stopped (#7848, #7856). */
  currentEnableEpoch(): number {
    return this.enableEpoch;
  }

  /** Verify Edge is still enabled at the same authorization epoch, not stopped, not aborted, and caller session is alive. */
  assertCallActive(startEnableEpoch: number, opts?: EdgeCallLifecycle): void {
    if (this.stopped || !this._enabled || this.enableEpoch !== startEnableEpoch) {
      throw new EdgeError(503, "edge_disabled", "Edge subsystem was disabled or stopped");
    }
    if (opts?.signal?.aborted) {
      throw new EdgeError(409, "edge_canceled", "request aborted");
    }
    if (opts?.assertAlive && !opts.assertAlive()) {
      throw new EdgeError(403, "edge_forbidden", "caller session is no longer active");
    }
  }

  private makeCallGuard(opts?: EdgeCallLifecycle): () => void {
    const startEnableEpoch = this.enableEpoch;
    return () => this.assertCallActive(startEnableEpoch, opts);
  }

  /** Attach in-memory Edge v1b tunnel revocation hooks so engine disable/revoke/stop/terminal-cancel tear down tunnels synchronously. */
  attachTunnelHooks(hooks: {
    readonly onDisableAll: (reason: string) => void;
    readonly onDisableDevice: (deviceId: string, reason: string) => void;
    readonly onRevokeDevice: (deviceId: string) => void;
    readonly onCancelTerminal: (terminalId: string, exceptSessionEpoch?: string) => void;
    readonly onStop: () => void;
  } | null): void {
    this.tunnelHooks = hooks;
  }

  /** Send a strictly in-memory ephemeral SSE notification to active mobile streams matching `(deviceId, pairingEpoch)`.
   *  NEVER persisted to SQLite (`edge_events`) so cold starts replay zero stale tunnel notifications (Edge v1b §4.1). */
  sendEphemeralDeviceEvent(
    deviceId: string,
    pairingEpoch: string,
    eventType: string,
    payload: Record<string, unknown>,
  ): boolean {
    if (this.stopped) return false;
    let delivered = false;
    for (const s of [...this.streams]) {
      if (s.deviceId === deviceId && s.pairingEpoch === pairingEpoch) {
        s.send(eventType, payload);
        delivered = true;
      }
    }
    return delivered;
  }

  /** Resolve live mobile provider authorization snapshot for Edge v1b tunnels (phones only; never peer nodes; #7946 D4). */
  getMobileProviderForTunnel(deviceId: string): {
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly networkEpoch: string | null;
    readonly online: boolean;
    readonly edgeEnabled: boolean;
    readonly revoked: boolean;
  } | null {
    const providerId = `device:${deviceId}`;
    const phones = this.deps.pairedPhones?.();
    if (phones) {
      const paired = phones.find((p) => p.id === deviceId && p.role === "phone");
      if (!paired) return null;
      const setting = this.store.getDeviceSetting(deviceId);
      const ensured = setting ?? this.store.ensureDeviceSetting(deviceId, { role: "phone" });
      const live = this.registry.get(providerId);
      const hasStream = [...this.streams].some((s) => s.deviceId === deviceId && s.pairingEpoch === ensured.pairingEpoch);
      return {
        providerId,
        pairingEpoch: ensured.pairingEpoch,
        networkEpoch: live?.availability.networkEpoch ?? null,
        online: Boolean((live && live.availability.backhaulReady === "ready") || hasStream),
        edgeEnabled: ensured.edgeEnabled,
        revoked: paired.revokedAt !== null,
      };
    }
    const live = this.registry.get(providerId);
    if (!live || live.kind !== "mobile") return null;
    const setting = this.store.getDeviceSetting(deviceId);
    const ensured = setting ?? this.store.ensureDeviceSetting(deviceId, { role: "phone" });
    const hasStream = [...this.streams].some((s) => s.deviceId === deviceId && s.pairingEpoch === ensured.pairingEpoch);
    return {
      providerId,
      pairingEpoch: ensured.pairingEpoch,
      networkEpoch: live.availability.networkEpoch ?? null,
      online: Boolean(live.availability.backhaulReady === "ready" || hasStream),
      edgeEnabled: ensured.edgeEnabled,
      revoked: false,
    };
  }

  setEnabled(on: boolean): void {
    if (this._enabled === on) return;
    this._enabled = on;
    if (!on && !this.stopped) {
      this.enableEpoch++;
      this.tunnelHooks?.onDisableAll("edge_disabled");
      const now = this.now();
      const active = this.store.listActiveUncanceledJobs();
      const affectedDevices = new Map<string, { readonly deviceId: string; readonly pairingEpoch: string }>();
      for (const job of active) {
        const updated = this.store.requestCancel(job.id, { actor: "local-admin", now });
        this.runningAborts.get(job.id)?.abort();
        const deviceId = deviceIdFromProvider(job.providerId);
        if (deviceId) {
          affectedDevices.set(`${deviceId}:${job.pairingEpoch}`, { deviceId, pairingEpoch: job.pairingEpoch });
        }
        if (!updated || TERMINAL_STATES.has(updated.executionState)) {
          this.pendingContexts.delete(job.id);
        }
        this.notifyJob(job.id);
      }
      for (const dev of affectedDevices.values()) {
        this.pushDeviceEvents(dev.deviceId, dev.pairingEpoch);
      }
      for (const ac of this.runningAborts.values()) ac.abort();
      for (const jobId of [...this.waiters.keys()]) this.notifyJob(jobId);
    }
    this.deps.onEnabledChanged?.();
  }

  localDeviceInfo(): EdgeDeviceInfo {
    const raw = this.deps.localDeviceInfo?.();
    return (raw ? sanitizeEdgeDeviceInfo(raw) : null) ?? detectLocalDeviceInfo();
  }

  /** Sync local provider display name after deferred `nodes` initialization or rename (#7603). */
  refreshLocalIdentity(): void {
    const name = this.deps.nodeName?.()?.trim();
    if (name) this.registry.updateName("local", name);
  }

  start(): { readonly expiredCount: number; readonly reconcilingCount: number } {
    this.stopped = false;
    const recovered = this.store.startupRecover(this.now());
    this.registry.register({
      providerId: "local",
      kind: "local",
      platform: pcPlatform(),
      name: this.deps.nodeName?.() ?? "This PC",
      deviceInfo: this.localDeviceInfo(),
      transport: "inproc",
      pairingEpoch: this.localPairingEpoch,
      capabilities: PC_CAPABILITIES,
      canAcceptNewJob: true,
      online: true,
    });
    if (!this.sweepTimer) {
      this.sweepTimer = setInterval(() => {
        try { this.tick(); } catch { /* next tick */ }
      }, 5_000);
      this.sweepTimer.unref();
    }
    return recovered;
  }

  stop(): void {
    if (this.stopped) return;
    this.stopped = true;
    this.enableEpoch++;
    this.tunnelHooks?.onStop();
    if (this.sweepTimer) { clearInterval(this.sweepTimer); this.sweepTimer = null; }
    for (const ac of this.runningAborts.values()) ac.abort();
    this.runningAborts.clear();
    for (const set of [...this.waiters.values()]) {
      for (const fn of [...set]) fn();
    }
    this.waiters.clear();
    for (const s of [...this.streams]) s.close();
    this.streams.clear();
    this.activePeerJobsByTerminal.clear();
    this.pendingContexts.clear();
    this.leaseEvidence.clear();
    this.store.close();
  }

  /** Read-only count of currently active waitForJob listeners (for leak verification). */
  activeWaiterCount(): number {
    let total = 0;
    for (const set of this.waiters.values()) total += set.size;
    return total;
  }

  /** Read-only count of in-memory job contexts (for leak/expiry verification). */
  activeContextCount(): number {
    return this.pendingContexts.size;
  }

  /** Cancel all non-terminal local-origin jobs AND revoke old persistent grants for a terminal that exited, was removed, or rotated session (#7846, #7848, #7856). */
  cancelJobsForTerminal(terminalId: string, opts?: { readonly exceptSessionEpoch?: string }): number {
    if (this.stopped || !terminalId) return 0;
    this.tunnelHooks?.onCancelTerminal(terminalId, opts?.exceptSessionEpoch);
    const now = this.now();
    this.store.revokeGrantsForTerminal(terminalId, {
      ...(opts?.exceptSessionEpoch !== undefined ? { exceptSessionEpoch: opts.exceptSessionEpoch } : {}),
      now,
    });
    const active = this.store.listActiveLocalJobsForTerminal(terminalId, opts);
    const affectedDevices = new Map<string, { readonly deviceId: string; readonly pairingEpoch: string }>();
    let count = 0;
    for (const job of active) {
      const updated = this.store.requestCancel(job.id, { actor: `terminal-exit:${terminalId}`, now });
      this.runningAborts.get(job.id)?.abort();
      const deviceId = deviceIdFromProvider(job.providerId);
      if (deviceId) {
        affectedDevices.set(`${deviceId}:${job.pairingEpoch}`, { deviceId, pairingEpoch: job.pairingEpoch });
      }
      if (!updated || TERMINAL_STATES.has(updated.executionState)) {
        this.pendingContexts.delete(job.id);
      }
      // Wake any waiters immediately even for leased jobs so revoked callers exit promptly (#7848)
      this.notifyJob(job.id);
      count++;
    }
    for (const dev of affectedDevices.values()) {
      this.pushDeviceEvents(dev.deviceId, dev.pairingEpoch);
    }
    const peerJobs = this.activePeerJobsByTerminal.get(terminalId);
    if (peerJobs) {
      for (const [fullJobId, meta] of [...peerJobs.entries()]) {
        if (meta.deadlineAt <= now) {
          peerJobs.delete(fullJobId);
          continue;
        }
        if (opts?.exceptSessionEpoch !== undefined && meta.requesterSessionEpoch === opts.exceptSessionEpoch) {
          continue;
        }
        peerJobs.delete(fullJobId);
        count++;
        void this.peerJobAction({
          jobId: fullJobId,
          action: "cancel",
          requesterScope: meta.requesterScope,
          requesterTerminalId: meta.requesterTerminalId,
          requesterSessionEpoch: meta.requesterSessionEpoch,
        }).catch(() => {});
      }
      if (peerJobs.size === 0) this.activePeerJobsByTerminal.delete(terminalId);
    }
    return count;
  }

  /** Periodic maintenance: expire timed-out unleased jobs, push `job_expired` to connected streams (#6638 ②),
   *  reclaim stale in-memory contexts & expired peer tracking entries (#7848, #7858), and sweep expired results (#6637 ①). */
  tick(now = this.now()): void {
    if (this.stopped) return;
    const { count, affectedDevices } = this.store.expireTimedOut(now);
    if (count > 0) {
      for (const dev of affectedDevices) {
        this.pushDeviceEvents(dev.deviceId, dev.pairingEpoch);
      }
      for (const jobId of [...this.waiters.keys()]) {
        const j = this.store.getJob(jobId);
        if (!j || TERMINAL_STATES.has(j.executionState)) this.notifyJob(jobId);
      }
    }
    const LEASE_ORPHAN_GRACE_MS = 5 * 60_000;
    for (const jobId of [...this.pendingContexts.keys()]) {
      const j = this.store.getJob(jobId);
      if (!j || TERMINAL_STATES.has(j.executionState) || (j.execLeaseIssued && now > j.deadlineAt + LEASE_ORPHAN_GRACE_MS)) {
        this.pendingContexts.delete(jobId);
      }
    }
    for (const jobId of [...this.leaseEvidence.keys()]) {
      const j = this.store.getJob(jobId);
      if (!j || TERMINAL_STATES.has(j.executionState) || now > j.deadlineAt + LEASE_ORPHAN_GRACE_MS) {
        this.leaseEvidence.delete(jobId);
      }
    }
    for (const [tid, peerMap] of [...this.activePeerJobsByTerminal.entries()]) {
      for (const [fullJobId, meta] of [...peerMap.entries()]) {
        if (meta.deadlineAt <= now) peerMap.delete(fullJobId);
      }
      if (peerMap.size === 0) this.activePeerJobsByTerminal.delete(tid);
    }
    const stalePaths = this.store.takeExpiredResultPaths(now);
    for (const rel of stalePaths) {
      const safe = this.resolveResultPath(rel);
      if (safe) { try { rmSync(safe, { force: true }); } catch { /* ignore */ } }
    }
  }

  getSettings(): EdgeSettings {
    return this.store.getSettings();
  }

  updateSettings(patch: Partial<EdgeSettings>): EdgeSettings {
    const updated = this.store.updateSettings(patch);
    // Turning localAutoApprove OFF immediately cancels/aborts queued & in-flight jobs that were auto-approved by this setting
    // without touching manually-approved local jobs or peer-node-authorized jobs (#7410 ②).
    if (patch.localAutoApprove === false) {
      for (const [jobId, ctx] of [...this.pendingContexts.entries()]) {
        if (ctx.autoApprovedBy !== "local_setting") continue;
        const j = this.store.getJob(jobId);
        if (j && !TERMINAL_STATES.has(j.executionState)) {
          const canceled = this.store.requestCancel(jobId, { actor: "local-admin", now: this.now() });
          this.runningAborts.get(jobId)?.abort();
          if (!canceled || TERMINAL_STATES.has(canceled.executionState)) {
            this.pendingContexts.delete(jobId);
            this.notifyJob(jobId);
          }
        }
      }
    }
    return updated;
  }

  /** Require a paired peer node (`role === "node"`) to be explicitly enabled by this PC before using `/edge/mesh/*` (#7191). */
  requireEnabledPeerNode(deviceId: string) {
    const setting = this.store.ensureDeviceSetting(deviceId, { role: "node" });
    if (!setting.edgeEnabled) {
      throw new EdgeError(403, "edge_disabled", "edge mesh access is not enabled for this peer node");
    }
    return setting;
  }

  /** Toggle edge enablement for a paired phone (consumer kill-switch) or peer node (provider allow-list); disabling immediately closes live SSE streams & cancels unleased jobs (A5 #2, #7191). */
  setDeviceEnabled(deviceId: string, enabled: boolean) {
    const setting = this.store.setDeviceEnabled(deviceId, enabled);
    if (!enabled) {
      this.deviceDisableEpoch.set(deviceId, (this.deviceDisableEpoch.get(deviceId) ?? 0) + 1);
      this.tunnelHooks?.onDisableDevice(deviceId, "device_disabled");
      // Cancel any in-flight or disconnected reconciling leased jobs on the disabled mobile provider BEFORE pushing `device_disabled` (#7848, #7870, #7885)
      const activeMobile = this.store.listActiveUncanceledJobs({
        providerId: `device:${deviceId}`,
        states: ["accepted", "running", "reconciling"],
      });
      for (const mj of activeMobile) {
        this.store.requestCancel(mj.id, { actor: "local-admin", now: this.now() });
      }
      // Push committed `device_disabled` event to active same-epoch streams BEFORE closing them (#7415 ①).
      this.pushDeviceEvents(deviceId, setting.pairingEpoch);
      this.registry.remove(`device:${deviceId}`);
      for (const s of [...this.streams]) {
        if (s.deviceId === deviceId) {
          s.close();
          this.streams.delete(s);
        }
      }
      for (const [jobId, ctx] of [...this.pendingContexts.entries()]) {
        const j = this.store.getJob(jobId);
        if (ctx.providerId === `device:${deviceId}` || j?.originDeviceId === deviceId) {
          if (j?.originDeviceId === deviceId) {
            if (!TERMINAL_STATES.has(j.executionState)) {
              this.store.requestCancel(jobId, { actor: "local-admin", now: this.now() });
            }
            this.runningAborts.get(jobId)?.abort();
          }
          if (!j || TERMINAL_STATES.has(j.executionState)) {
            this.pendingContexts.delete(jobId);
          }
          this.notifyJob(jobId);
        }
      }
    }
    return setting;
  }

  /** Disconnect and invalidate a device or peer node on revocation/unpairing (§2.1, #6636 ②). */
  onDeviceRevoked(deviceId: string): void {
    this.deviceDisableEpoch.set(deviceId, (this.deviceDisableEpoch.get(deviceId) ?? 0) + 1);
    this.tunnelHooks?.onRevokeDevice(deviceId);
    this.store.revokeOrRotateDevice(deviceId, { disable: true });
    this.registry.remove(`device:${deviceId}`);
    for (const s of [...this.streams]) {
      if (s.deviceId === deviceId) {
        s.close();
        this.streams.delete(s);
      }
    }
    // Prune pendingContexts whose underlying SQLite job was expired by revocation, and abort running local jobs from revoked peer
    for (const jobId of [...this.pendingContexts.keys()]) {
      const j = this.store.getJob(jobId);
      if (j?.originDeviceId === deviceId) {
        if (!TERMINAL_STATES.has(j.executionState)) {
          this.store.requestCancel(jobId, { actor: "system", now: this.now() });
        }
        this.runningAborts.get(jobId)?.abort();
      }
      if (!j || TERMINAL_STATES.has(j.executionState)) {
        this.pendingContexts.delete(jobId);
        this.notifyJob(jobId);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Discovery
  // ---------------------------------------------------------------------------

  listProviders(filter?: { readonly kind?: ProviderKind; readonly platform?: ProviderPlatform; readonly namespace?: string }): EdgeProvider[] {
    this.refreshLocalIdentity();
    const live = this.registry.list(filter);
    const phones = this.deps.pairedPhones?.();
    if (!phones || phones.length === 0) return live;
    if (filter?.kind && filter.kind !== "mobile") return live;
    if (filter?.namespace) return live;

    const seen = new Set(live.map((p) => p.providerId));
    const merged = [...live];
    for (const phone of phones) {
      if (phone.revokedAt !== null || phone.role !== "phone") continue;
      const providerId = `device:${phone.id}`;
      if (seen.has(providerId)) continue;
      const setting = this.store.getDeviceSetting(phone.id);
      const edgeEnabled = setting ? (setting.edgeEnabled || !setting.explicit) : true;
      if (!edgeEnabled) continue;
      const platform = normalizeMobilePlatform(phone.platform);
      if (!platform) continue;
      if (filter?.platform && filter.platform !== platform) continue;
      const storedInfo = setting?.deviceInfo && deviceTypeMatchesPlatform(platform, setting.deviceInfo.deviceType)
        ? setting.deviceInfo
        : defaultDeviceInfoForRawMobilePlatform(phone.platform);
      merged.push({
        providerId,
        kind: "mobile",
        platform,
        name: phone.name,
        ...(storedInfo ? { deviceInfo: storedInfo } : {}),
        transport: "reverse_sse",
        pairingEpoch: setting?.pairingEpoch ?? "",
        capabilities: [],
        manifestHash: "",
        availability: {
          backhaulReady: "offline",
          canAcceptNewJob: false,
          activeJobs: [],
          targetReachable: {},
          networkEpoch: null,
          lastHeartbeatAt: null,
          connectionEpoch: null,
        },
      });
      seen.add(providerId);
    }
    return merged.sort((a, b) => (a.providerId < b.providerId ? -1 : a.providerId > b.providerId ? 1 : 0));
  }

  describeCapability(providerId: string, capabilityId: string): { readonly provider: EdgeProvider; readonly capability: CapabilityManifest } {
    if (providerId === "local") this.refreshLocalIdentity();
    const provider = this.registry.get(providerId);
    if (!provider) throw new EdgeError(404, "edge_not_found", `unknown provider: ${providerId}`);
    const capability = provider.capabilities.find((c) => c.id === capabilityId);
    if (!capability) throw new EdgeError(404, "edge_capability_unavailable", `capability ${capabilityId} not found on ${providerId}`);
    return { provider, capability };
  }

  // ---------------------------------------------------------------------------
  // Invocation & Wait (`edge_invoke` + mesh job submission)
  // ---------------------------------------------------------------------------

  async invoke(req: EdgeInvokeRequest): Promise<{ readonly job: EdgeJobRow; readonly result?: Record<string, unknown>; readonly hint?: string }> {
    if (this.stopped) throw new EdgeError(503, "edge_disabled", "Edge engine is stopped");
    if (!this._enabled) throw new EdgeError(503, "edge_disabled", "Edge subsystem is disabled");
    if (req.signal?.aborted) throw new EdgeError(409, "edge_canceled", "request aborted before invoke");
    if (req.assertAlive && !req.assertAlive()) {
      throw new EdgeError(403, "edge_forbidden", "caller terminal session is no longer active");
    }
    const startEnableEpoch = this.enableEpoch;
    if (!req.idempotencyKey || req.idempotencyKey.length > 128) {
      throw new EdgeError(400, "edge_bad_request", "idempotencyKey must be 1..128 chars");
    }

    const { provider, capability } = this.describeCapability(req.providerId, req.capabilityId);
    const targetDeviceId = deviceIdFromProvider(provider.providerId);
    const startDeviceDisableEpoch = targetDeviceId ? (this.deviceDisableEpoch.get(targetDeviceId) ?? 0) : 0;
    const originDeviceId = req.originDeviceId ?? null;
    const startOriginDisableEpoch = originDeviceId ? (this.deviceDisableEpoch.get(originDeviceId) ?? 0) : 0;
    if (capability.runtimeAvailability.status === "unavailable") {
      throw new EdgeError(409, "edge_capability_unavailable", capability.runtimeAvailability.reason ?? "capability unavailable");
    }

    let targetOrigin: string | null = null;
    if (capability.targetSpec.kind === "host_port") {
      if (capability.targetSpec.required && !req.target) {
        throw new EdgeError(400, "edge_bad_request", `${capability.id} requires target host:port`);
      }
      if (req.target) {
        targetOrigin = parseHostPortTarget(req.target).canonical;
      }
    } else if (capability.targetSpec.kind === "origin") {
      if (capability.targetSpec.required) {
        if (!req.target) throw new EdgeError(400, "edge_bad_request", `${capability.id} requires target origin`);
        const parsed = parseStructuredTarget(req.target, typeof req.params.path === "string" ? req.params.path : "/", {
          allowHttp: capability.targetSpec.schemes?.includes("http") ?? false,
        });
        targetOrigin = parsed.origin;
      } else if (req.target) {
        const parsed = parseStructuredTarget(req.target, "/", { allowHttp: true });
        targetOrigin = parsed.origin;
      }
    } else if (req.target) {
      if (RAW_L4_CAPABILITY_RE.test(capability.id)) {
        throw new EdgeError(400, "edge_bad_request", `${capability.id} does not accept target`);
      }
      const parsed = parseStructuredTarget(req.target, "/", { allowHttp: true });
      targetOrigin = parsed.origin;
    }

    // Enforce required HTTP method on `.net.http` BEFORE risk classification (#6646 ①)
    if (capability.id.endsWith(".net.http")) {
      const rawMethod = typeof req.params.method === "string" ? req.params.method.trim().toUpperCase() : "";
      if (!["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].includes(rawMethod)) {
        throw new EdgeError(400, "edge_bad_request", `${capability.id} requires a valid HTTP method`);
      }
    }

    const { effectiveRisk, method, readOnlyUnverified } = evaluateEffectiveRisk(capability, req.params);
    const canonicalActionPath = canonicalActionPathOf(capability, req.params);
    const credentialRef = typeof req.params.credentialRef === "string" && req.params.credentialRef.trim()
      ? req.params.credentialRef.trim()
      : "none";

    // Raw L4/DNS primitives & host_port targets NEVER accept credentials (#7846)
    if ((RAW_L4_CAPABILITY_RE.test(capability.id) || capability.targetSpec.kind === "host_port") && credentialRef !== "none") {
      throw new EdgeError(400, "edge_bad_request", `${capability.id} does not allow credentials`);
    }

    // Validate credentialRef against capability's declared `authModes` (#6646 ③)
    const neededAuthMode = credentialRef === "none"
      ? "none"
      : credentialRef.startsWith("vault:")
        ? "vault"
        : credentialRef.startsWith("local:")
          ? "local_device_secret"
          : null;
    if (!neededAuthMode || !capability.authModes.includes(neededAuthMode)) {
      throw new EdgeError(400, "edge_bad_request", `credentialRef authMode is not supported by ${capability.id}`);
    }

    const targetIdentity = typeof req.params.expectedTlsIdentity === "string" && req.params.expectedTlsIdentity.trim()
      ? req.params.expectedTlsIdentity.trim()
      : null;

    // Pre-authorized node switch = auto-approve without per-request approval popup (#7393):
    // - Local PC agents (`originDeviceId == null`) when `localAutoApprove === true` (default ON) and `credentialRef === "none"`.
    // - Paired peer PC nodes (`originDeviceId != null`, explicitly enabled on this PC) when `credentialRef === "none"`.
    // - Vault-credentialed calls (`credentialRef !== "none"`) ALWAYS require explicit approval.
    // - SSRF still hard-blocks loopback, link-local, cloud metadata, and local host IPs (`ssrf.ts`).
    const isPeerOrigin =
      (req.originDeviceId !== null && req.originDeviceId !== undefined) ||
      req.requesterScope.startsWith("node:");
    const peerOriginEnabled =
      req.originDeviceId !== null && req.originDeviceId !== undefined
        ? (this.store.getDeviceSetting(req.originDeviceId)?.edgeEnabled === true)
        : false;
    const autoApproveLocal =
      provider.kind === "local" &&
      capability.runtimeAvailability.status === "available" &&
      credentialRef === "none" &&
      (isPeerOrigin ? peerOriginEnabled : this.store.getSettings().localAutoApprove);
    const allowApprovedPrivate = autoApproveLocal;

    const credentialRooms = req.rooms ?? [];
    const redactionRooms = req.redactionRooms ?? credentialRooms;

    let credentialVersion = "none";
    if (provider.kind === "local" && credentialRef !== "none") {
      // Uses non-secret metadata version ONLY — never unseals plaintext before approval & TLS (#6635 ③)
      const meta = resolveVaultCredentialMeta(this.deps.passwords, credentialRef, targetOrigin, credentialRooms);
      credentialVersion = meta.version;
    } else if (credentialRef !== "none") {
      credentialVersion = typeof req.params.credentialVersion === "string" && req.params.credentialVersion.trim()
        ? req.params.credentialVersion.trim()
        : "pending_device";
    }

    if (targetOrigin?.startsWith("http://") && credentialRef !== "none") {
      throw new EdgeError(403, "edge_denied", "plaintext http targets cannot use credentials");
    }

    const now = this.now();
    const timeoutSec = Math.min(Math.max(req.timeoutSec ?? capability.limits.maxTimeoutSec, 1), capability.limits.maxTimeoutSec);
    const timeoutMs = timeoutSec * 1000;
    const deadlineAt = now + Math.max(timeoutMs, 60_000);
    const currentNetworkEpoch = provider.availability.networkEpoch;

    // Freeze canonical JSON bytes & isolated deep copy ONCE at enqueue time (#6653 ③, #6655 ③)
    const canonicalParamsJson = canonicalJson(req.params);
    const frozenParams = JSON.parse(canonicalParamsJson) as Record<string, unknown>;

    // Enforce room redaction rules on ALL preview/notice metadata BEFORE persisting job or emitting SSE (#6653 ①, #6655 ①, #6660 ③)
    const noticeRedactor = new EdgeRedactor({
      store: this.deps.redactionStore ?? null,
      rooms: redactionRooms,
      maxBytes: MAX_EDGE_RESULT_BYTES,
    });
    for (const [label, fieldVal] of [
      ["path", canonicalActionPath],
      ["targetOrigin", targetOrigin],
      ["credentialRef", credentialRef],
      ["credentialVersion", credentialVersion],
      ["targetIdentity", targetIdentity],
      ["requesterHandle", req.requesterHandle ?? null],
    ] as const) {
      if (!fieldVal) continue;
      const chk = noticeRedactor.redactText(fieldVal);
      if (!chk.ok || chk.redactedCount > 0) {
        throw new EdgeError(400, "edge_withheld", `request ${label} contains redacted term`);
      }
    }
    const rawImpactSummary = impactSummaryOf(capability, effectiveRisk, targetOrigin, canonicalActionPath, credentialRef);
    const summaryCheck = noticeRedactor.redactText(rawImpactSummary);
    if (!summaryCheck.ok) {
      throw new EdgeError(400, "edge_withheld", "impact summary withheld by redaction policy");
    }
    const impactSummary = summaryCheck.value;

    const requestDigest = computeRequestDigest({
      providerId: provider.providerId,
      capabilityId: capability.id,
      targetOrigin,
      params: frozenParams,
      credentialRef,
    });

    const { snapshot, approvalDigest, paramsDigest } = buildFrozenSnapshot({
      requesterScope: req.requesterScope,
      pairingEpoch: provider.pairingEpoch,
      networkEpoch: currentNetworkEpoch,
      providerId: provider.providerId,
      capabilityId: capability.id,
      manifestHash: provider.manifestHash,
      effectiveRisk,
      targetOrigin,
      targetIdentity,
      canonicalActionPath,
      params: frozenParams,
      credentialRef,
      credentialVersion,
      ...(allowApprovedPrivate ? { allowApprovedPrivate: true } : {}),
      expiresAt: deadlineAt,
    });
    if (sha256Hex(canonicalParamsJson) !== paramsDigest) {
      throw new EdgeError(500, "edge_internal_error", "canonical params digest mismatch");
    }

    let initialState: "pending_approval" | "queued" = "pending_approval";
    let initialApprovalDigest: string | null = null;
    let matchedGrantId: string | null = null;
    let matchedGrantExpiresAt: number | null = null;

    const autoApprovedBy: "local_setting" | "peer_switch" | null = autoApproveLocal
      ? (isPeerOrigin ? "peer_switch" : "local_setting")
      : null;

    if (capability.runtimeAvailability.status === "available") {
      if (autoApproveLocal) {
        initialState = "queued";
        initialApprovalDigest = approvalDigest;
      } else {
        const grants = this.store.findActiveGrants({
          requesterScope: req.requesterScope,
          providerId: provider.providerId,
          pairingEpoch: provider.pairingEpoch,
          capabilityId: capability.id,
          manifestHash: provider.manifestHash,
          now,
        });
        const matched = grants.find((g) => grantMatchesSnapshot(g, snapshot, method, now));
        if (matched) {
          initialState = "queued";
          initialApprovalDigest = approvalDigest;
          matchedGrantId = matched.id;
          matchedGrantExpiresAt = matched.expiresAt;
        }
      }
    }

    const originPairingEpoch = req.originPairingEpoch ?? extractOriginPairingEpoch(req.requesterScope);
    const { job, created } = this.store.createJob({
      requesterScope: req.requesterScope,
      idempotencyKey: req.idempotencyKey,
      requestDigest,
      approvalDigest: initialApprovalDigest,
      providerId: provider.providerId,
      pairingEpoch: provider.pairingEpoch,
      capabilityId: capability.id,
      manifestHash: provider.manifestHash,
      requesterTerminalId: req.requesterTerminalId,
      requesterSessionEpoch: req.requesterSessionEpoch,
      requesterRoomId: req.requesterRoomId ?? null,
      requesterHandle: req.requesterHandle ?? null,
      originDeviceId: req.originDeviceId ?? null,
      originPairingEpoch,
      redactionRooms,
      grantId: matchedGrantId,
      grantExpiresAt: matchedGrantExpiresAt,
      targetOrigin,
      executionState: initialState,
      deadlineAt,
      // Complete sanitized approval/status metadata on SSE notice — NO raw execution `params` (A1)
      eventPayload: {
        capabilityId: capability.id,
        manifestHash: provider.manifestHash,
        requesterScope: req.requesterScope,
        requesterHandle: req.requesterHandle ?? null,
        effectiveRisk,
        method,
        targetOrigin,
        targetIdentity,
        canonicalActionPath,
        impactSummary,
        paramsDigest,
        credentialRef,
        credentialVersion,
        readOnlyUnverified,
        ...(matchedGrantId ? { grantId: matchedGrantId } : {}),
      },
    });

    if (created) {
      this.pendingContexts.set(job.id, {
        jobId: job.id,
        requesterScope: req.requesterScope,
        providerId: provider.providerId,
        pairingEpoch: provider.pairingEpoch,
        networkEpoch: currentNetworkEpoch,
        capabilityId: capability.id,
        manifestHash: provider.manifestHash,
        effectiveRisk,
        method,
        readOnlyUnverified,
        targetOrigin,
        targetIdentity,
        canonicalActionPath,
        impactSummary,
        canonicalParamsJson,
        params: frozenParams,
        paramsDigest,
        credentialRef,
        credentialVersion,
        allowApprovedPrivate,
        autoApprovedBy,
        credentialRooms,
        redactionRooms: [...redactionRooms],
        timeoutMs,
      });

      const deviceId = deviceIdFromProvider(provider.providerId);
      if (deviceId) {
        this.pushDeviceEvents(deviceId, provider.pairingEpoch);
      } else if (provider.kind === "local" && job.executionState === "queued") {
        void this.dispatchLocalJob(job);
      }
    }

    const waitSec = Math.min(Math.max(req.waitSec ?? DEFAULT_EDGE_WAIT_SEC, 0), MAX_EDGE_WAIT_SEC);
    const waitThroughPending =
      provider.kind === "mobile" &&
      credentialRef === "none" &&
      provider.availability.backhaulReady === "ready" &&
      provider.availability.canAcceptNewJob === true;
    const shouldAbortWait = (): boolean =>
      this.stopped ||
      !this._enabled ||
      this.enableEpoch !== startEnableEpoch ||
      (req.assertAlive !== undefined && !req.assertAlive()) ||
      (targetDeviceId !== null && (this.deviceDisableEpoch.get(targetDeviceId) ?? 0) !== startDeviceDisableEpoch);

    if (waitSec > 0 && !TERMINAL_STATES.has(job.executionState) && (waitThroughPending || job.executionState !== "pending_approval")) {
      await this.waitForJob(job.id, waitSec * 1000, waitThroughPending, req.signal, shouldAbortWait);
    }
    if (this.stopped) {
      throw new EdgeError(503, "edge_disabled", "Edge engine stopped while waiting for job");
    }
    // Re-check caller liveness & subsystem enableEpoch AFTER async wait (even if disabled & re-enabled mid-wait; #7848)
    const originRevoked = originDeviceId !== null && (this.deviceDisableEpoch.get(originDeviceId) ?? 0) !== startOriginDisableEpoch;
    const subsystemRevoked = !this._enabled || this.enableEpoch !== startEnableEpoch;
    const callerRevoked = subsystemRevoked || (req.assertAlive !== undefined && !req.assertAlive());
    if (callerRevoked) {
      const beforeCancel = this.store.getJob(job.id);
      if (beforeCancel && !TERMINAL_STATES.has(beforeCancel.executionState)) {
        try { this.cancelJobForScope(job.id, req.requesterScope, req.requesterScope); } catch { /* ignore */ }
      }
      throw new EdgeError(
        subsystemRevoked ? 503 : 403,
        subsystemRevoked ? "edge_disabled" : "edge_forbidden",
        "edge authorization or caller session was revoked during wait",
      );
    }
    if (originRevoked) {
      const beforeCancel = this.store.getJob(job.id);
      if (beforeCancel && !TERMINAL_STATES.has(beforeCancel.executionState)) {
        try { this.cancelJobForScope(job.id, req.requesterScope, req.requesterScope); } catch { /* ignore */ }
      }
    }
    if (req.signal?.aborted && req.cancelOnAbort) {
      const beforeCancel = this.store.getJob(job.id);
      if (beforeCancel && !TERMINAL_STATES.has(beforeCancel.executionState)) {
        try { this.cancelJobForScope(job.id, req.requesterScope, req.requesterScope); } catch { /* ignore */ }
      }
    }

    const latest = this.store.getJob(job.id) ?? job;
    // If target mobile device or peer origin was disabled/revoked during wait (even if re-enabled afterwards), never hand back results (#7848, #7861 R2)
    const targetDeviceRevoked = targetDeviceId !== null && (this.deviceDisableEpoch.get(targetDeviceId) ?? 0) !== startDeviceDisableEpoch;
    // Enforce resultExpiresAt TTL on idempotent invoke replay too (#6637 ①)
    const resultValid = !targetDeviceRevoked && !originRevoked && (latest.resultExpiresAt === null || latest.resultExpiresAt > this.now());
    if (latest.executionState === "succeeded" && latest.resultPath && resultValid) {
      const data = this.loadResultJson(latest.resultPath);
      if (data) return { job: latest, result: data };
    }
    if ((targetDeviceRevoked || originRevoked) && latest.executionState === "succeeded") {
      throw new EdgeError(403, "edge_disabled", "device authorization was disabled or revoked during wait");
    }
    const hint = latest.executionState === "pending_approval"
      ? (provider.kind === "local"
          ? "Awaiting local owner approval (Mac approval card or `agentswitch edge approve <jobId>`). Poll with edge_job."
          : credentialRef === "none"
            ? "Awaiting mobile device auto-approval (ensure AgentSwitch is open in the foreground on the paired phone). Poll with edge_job."
            : "Awaiting foreground user approval on paired device. Poll with edge_job.")
      : undefined;
    return { job: latest, ...(hint ? { hint } : {}) };
  }

  // ---------------------------------------------------------------------------
  // Local Admin Approval (`GET /edge/admin/pending`, `POST /edge/admin/jobs/:id/decision`)
  // ---------------------------------------------------------------------------

  listAdminPending(): PendingApprovalSummary[] {
    const rows = this.store.listJobs({ states: ["pending_approval"], limit: 100 });
    const out: PendingApprovalSummary[] = [];
    for (const job of rows) {
      const ctx = this.pendingContexts.get(job.id);
      if (!ctx) continue;
      if (job.providerId !== "local") continue;
      out.push({
        jobId: job.id,
        providerId: job.providerId,
        capabilityId: job.capabilityId,
        effectiveRisk: ctx.effectiveRisk,
        targetOrigin: job.targetOrigin,
        targetIdentity: ctx.targetIdentity,
        method: ctx.method,
        canonicalActionPath: ctx.canonicalActionPath,
        impactSummary: ctx.impactSummary,
        credentialRef: ctx.credentialRef,
        credentialVersion: ctx.credentialVersion,
        requesterScope: job.requesterScope,
        requesterHandle: job.requesterHandle,
        pairingEpoch: job.pairingEpoch,
        manifestHash: job.manifestHash,
        paramsDigest: ctx.paramsDigest,
        createdAt: job.createdAt,
        deadlineAt: job.deadlineAt,
        allowApprovedPrivate: ctx.allowApprovedPrivate,
        ...(ctx.readOnlyUnverified ? { readOnlyUnverified: true } : {}),
      });
    }
    return out;
  }

  listRemoteLocalPending(phoneDeviceId: string): PendingApprovalSummary[] {
    this.requireEnabledDevice(phoneDeviceId);
    if (!this.store.getSettings().remotePhoneApprovals) {
      throw new EdgeError(403, "edge_disabled", "remote phone approvals for local PC jobs are disabled");
    }
    return this.listAdminPending();
  }

  async remoteLocalDecide(phoneDeviceId: string, jobId: string, input: {
    readonly decision: "approve" | "deny";
    readonly grantTtlSec?: number;
    readonly targetIdentity?: string | null;
    readonly allowApprovedPrivate?: boolean;
    readonly snapshot?: RemoteLocalApprovalSnapshot;
  }): Promise<{ readonly job: EdgeJobRow; readonly grant?: EdgeGrantRow }> {
    this.requireEnabledDevice(phoneDeviceId);
    if (!this.store.getSettings().remotePhoneApprovals) {
      throw new EdgeError(403, "edge_disabled", "remote phone approvals for local PC jobs are disabled");
    }
    const job = this.store.getJob(jobId);
    if (!job) throw new EdgeError(404, "edge_not_found", "job not found");
    if (job.providerId !== "local") {
      throw new EdgeError(403, "edge_forbidden", "only local PC jobs can be decided via remote local-approval route");
    }
    if (job.executionState !== "pending_approval") {
      throw new EdgeError(409, "edge_expired", "job is no longer pending approval");
    }
    if (input.decision === "approve") {
      const ctx = this.pendingContexts.get(jobId);
      if (!ctx) throw new EdgeError(409, "edge_expired", "pending job parameters no longer in memory");
      if (this.now() > job.deadlineAt) throw new EdgeError(409, "edge_expired", "approval deadline elapsed");
      const snap = input.snapshot;
      if (!snap) throw new EdgeError(400, "edge_bad_request", "frozen approval snapshot is required");
      const mismatch =
        snap.capabilityId !== job.capabilityId ||
        snap.manifestHash !== job.manifestHash ||
        snap.paramsDigest !== ctx.paramsDigest ||
        snap.effectiveRisk !== ctx.effectiveRisk ||
        snap.requesterScope !== job.requesterScope ||
        snap.targetOrigin !== job.targetOrigin ||
        snap.method !== ctx.method ||
        snap.canonicalActionPath !== ctx.canonicalActionPath ||
        snap.credentialRef !== ctx.credentialRef ||
        snap.credentialVersion !== ctx.credentialVersion ||
        snap.pairingEpoch !== job.pairingEpoch;
      if (mismatch) {
        throw new EdgeError(409, "edge_stale_epoch", "approval snapshot no longer matches live pending job");
      }
    }
    return this.adminDecide(jobId, {
      decision: input.decision,
      ...(input.grantTtlSec !== undefined ? { grantTtlSec: input.grantTtlSec } : {}),
      ...(input.targetIdentity !== undefined ? { targetIdentity: input.targetIdentity } : {}),
      ...(input.allowApprovedPrivate !== undefined ? { allowApprovedPrivate: input.allowApprovedPrivate } : {}),
      actor: `device:${phoneDeviceId}`,
    });
  }

  async adminDecide(jobId: string, input: {
    readonly decision: "approve" | "deny";
    readonly grantTtlSec?: number;
    readonly targetIdentity?: string | null;
    readonly allowApprovedPrivate?: boolean;
    readonly actor?: string;
  }): Promise<{ readonly job: EdgeJobRow; readonly grant?: EdgeGrantRow }> {
    if (this.stopped) throw new EdgeError(503, "edge_disabled", "Edge engine is stopped");
    const job = this.store.getJob(jobId);
    if (!job) throw new EdgeError(404, "edge_not_found", "job not found");
    if (job.providerId !== "local") {
      throw new EdgeError(403, "edge_forbidden", "mobile/remote provider jobs cannot be approved via local PC admin endpoint");
    }
    const actor = input.actor ?? "local-admin";
    if (input.decision === "deny") {
      const denied = this.store.denyPending(jobId, { pairingEpoch: job.pairingEpoch, actor });
      if (!denied) throw new EdgeError(409, "edge_expired", "job is no longer pending approval");
      this.pendingContexts.delete(jobId);
      this.notifyJob(jobId);
      return { job: denied };
    }

    const ctx = this.pendingContexts.get(jobId);
    if (!ctx) throw new EdgeError(409, "edge_expired", "pending job parameters no longer in memory");

    const now = this.now();
    const effectiveTargetIdentity = input.targetIdentity ?? ctx.targetIdentity;
    // Private/LAN permission comes strictly from explicit local owner approval (`allowApprovedPrivate === true`; #6646 ①)
    const effectiveAllowPrivate = input.allowApprovedPrivate === true;
    const { snapshot, approvalDigest } = buildFrozenSnapshot({
      requesterScope: ctx.requesterScope,
      pairingEpoch: ctx.pairingEpoch,
      networkEpoch: null,
      providerId: ctx.providerId,
      capabilityId: ctx.capabilityId,
      manifestHash: ctx.manifestHash,
      effectiveRisk: ctx.effectiveRisk,
      targetOrigin: ctx.targetOrigin,
      targetIdentity: effectiveTargetIdentity,
      canonicalActionPath: ctx.canonicalActionPath,
      params: ctx.params,
      credentialRef: ctx.credentialRef,
      credentialVersion: ctx.credentialVersion,
      allowApprovedPrivate: effectiveAllowPrivate,
      expiresAt: job.deadlineAt,
    });

    // Do NOT create dead unusable network grants on PC when `networkEpoch` is null (#6648 ③)
    let grantInput: GrantInsertInput | undefined;
    if (input.grantTtlSec && input.grantTtlSec > 0 && !(ctx.providerId === "local" && ctx.targetOrigin !== null)) {
      const ttlMs = validateGrantPolicy({
        effectiveRisk: ctx.effectiveRisk,
        targetOrigin: ctx.targetOrigin,
        targetIdentity: effectiveTargetIdentity,
        credentialRef: ctx.credentialRef,
        ttlMs: input.grantTtlSec * 1000,
        capabilityId: ctx.capabilityId,
      });
      grantInput = {
        requesterScope: snapshot.requesterScope,
        providerId: snapshot.providerId,
        pairingEpoch: snapshot.pairingEpoch,
        networkEpoch: snapshot.networkEpoch,
        capabilityId: snapshot.capabilityId,
        manifestHash: snapshot.manifestHash,
        effectiveRisk: snapshot.effectiveRisk,
        targetOrigin: snapshot.targetOrigin,
        targetIdentity: snapshot.targetIdentity,
        allowedMethods: ctx.method ? [ctx.method] : null,
        actionPathScope: snapshot.canonicalActionPath,
        paramsScopeDigest: snapshot.paramsDigest,
        credentialRef: snapshot.credentialRef,
        credentialVersion: snapshot.credentialVersion,
        expiresAt: now + ttlMs,
      };
    }

    const updatedCtx: PendingJobContext = {
      ...ctx,
      targetIdentity: effectiveTargetIdentity,
      allowApprovedPrivate: effectiveAllowPrivate,
    };
    this.pendingContexts.set(jobId, updatedCtx);

    const approved = this.store.approveToQueued(jobId, {
      approvalDigest,
      pairingEpoch: job.pairingEpoch,
      actor,
      ...(grantInput ? { grantInput } : {}),
      now,
    });
    if (!approved) throw new EdgeError(409, "edge_expired", "job could not be approved (expired, canceled, or stale)");

    const execPromise = this.dispatchLocalJob(approved.job);
    // Let fast/synchronous local executions settle briefly without blocking slow network calls
    await Promise.race([execPromise, new Promise<void>((r) => { setTimeout(r, 50).unref(); })]);
    if (this.stopped) {
      throw new EdgeError(503, "edge_disabled", "Edge engine stopped while executing job");
    }
    const latest = this.store.getJob(jobId) ?? approved.job;
    return { job: latest, ...(approved.grant ? { grant: approved.grant } : {}) };
  }

  private async dispatchLocalJob(job: EdgeJobRow): Promise<void> {
    if (this.stopped) return;
    const ctx = this.pendingContexts.get(job.id);
    if (!ctx) {
      this.store.expireTimedOut(this.now());
      this.notifyJob(job.id);
      return;
    }

    const claimed = this.store.claimQueued(job.id, {
      dispatchEpoch: job.dispatchEpoch,
      pairingEpoch: job.pairingEpoch,
      now: this.now(),
    });
    if (!claimed) return;

    const remainingBeforeRun = claimed.lease.leaseExpiresAt - this.now();
    if (remainingBeforeRun <= 0) {
      this.store.completeTerminal(job.id, {
        state: "failed",
        dispatchEpoch: claimed.lease.dispatchEpoch,
        pairingEpoch: claimed.lease.pairingEpoch,
        providerId: "local",
        errorCode: "edge_expired",
        actor: "local-provider",
        now: this.now(),
      });
      this.pendingContexts.delete(job.id);
      this.notifyJob(job.id);
      return;
    }

    if (sha256Hex(ctx.canonicalParamsJson) !== ctx.paramsDigest) {
      this.store.completeTerminal(job.id, {
        state: "failed",
        dispatchEpoch: claimed.lease.dispatchEpoch,
        pairingEpoch: claimed.lease.pairingEpoch,
        providerId: "local",
        errorCode: "edge_conflict",
        actor: "local-provider",
        now: this.now(),
      });
      this.pendingContexts.delete(job.id);
      this.notifyJob(job.id);
      return;
    }

    const ac = new AbortController();
    this.runningAborts.set(job.id, ac);
    this.store.markRunning(job.id, {
      dispatchEpoch: claimed.lease.dispatchEpoch,
      pairingEpoch: claimed.lease.pairingEpoch,
      step: "executing",
      now: this.now(),
    });

    const effectiveTimeoutMs = Math.min(ctx.timeoutMs, remainingBeforeRun);
    const effectiveDeadlineMs = Math.min(claimed.lease.leaseExpiresAt, this.now() + effectiveTimeoutMs);

    let executed = false;
    try {
      const output = await this.pc.execute({
        capabilityId: ctx.capabilityId,
        targetOrigin: ctx.targetOrigin,
        targetIdentity: ctx.targetIdentity,
        params: JSON.parse(ctx.canonicalParamsJson) as Record<string, unknown>,
        credentialRef: ctx.credentialRef,
        expectedCredentialVersion: ctx.credentialVersion,
        allowApprovedPrivate: ctx.allowApprovedPrivate,
        credentialRooms: ctx.credentialRooms,
        redactionRooms: ctx.redactionRooms,
        timeoutMs: effectiveTimeoutMs,
        deadlineMs: effectiveDeadlineMs,
        now: this.now,
        signal: ac.signal,
      });
      executed = true;
      if (this.stopped) return;
      if (ac.signal.aborted && ctx.effectiveRisk !== "mutating") {
        this.store.completeTerminal(job.id, {
          state: "canceled",
          dispatchEpoch: claimed.lease.dispatchEpoch,
          pairingEpoch: claimed.lease.pairingEpoch,
          providerId: "local",
          errorCode: "edge_canceled",
          actor: "local-provider",
        });
        return;
      }

      const relPath = this.writeResultFile(job.id, output);
      const summary = JSON.stringify(output).slice(0, 240);
      const done = this.store.completeTerminal(job.id, {
        state: "succeeded",
        dispatchEpoch: claimed.lease.dispatchEpoch,
        pairingEpoch: claimed.lease.pairingEpoch,
        providerId: "local",
        resultPath: relPath,
        resultExpiresAt: this.now() + DEFAULT_RESULT_TTL_MS,
        resultSummary: summary,
        actor: "local-provider",
      });
      if (!done.applied) {
        const safe = this.resolveResultPath(relPath);
        if (safe) { try { rmSync(safe, { force: true }); } catch { /* ignore */ } }
      }
    } catch (err) {
      if (this.stopped) return;
      const canceled = ac.signal.aborted || this.store.getJob(job.id)?.cancelRequestedAt !== null;
      const code = err instanceof EdgeError ? err.code : (canceled ? "edge_canceled" : "edge_internal_error");
      const responseReceived = err instanceof EdgeError && err.responseReceived;
      const requestSent = err instanceof EdgeError && err.requestSent;
      // §1.3, #6647 ②, #6654 ② & #7408 ①: failure/abort AFTER a mutating request was written to the wire MUST be `unknown`
      const terminalState = (executed || responseReceived || requestSent) && ctx.effectiveRisk === "mutating"
        ? "unknown"
        : canceled ? "canceled" : "failed";
      this.store.completeTerminal(job.id, {
        state: terminalState,
        dispatchEpoch: claimed.lease.dispatchEpoch,
        pairingEpoch: claimed.lease.pairingEpoch,
        providerId: "local",
        errorCode: code,
        actor: "local-provider",
      });
    } finally {
      this.runningAborts.delete(job.id);
      this.pendingContexts.delete(job.id);
      if (!this.stopped) this.notifyJob(job.id);
    }
  }

  // ---------------------------------------------------------------------------
  // Mobile Reverse-SSE Provider Endpoints (§1.1, §2.1, A1, #6636, #6638)
  // ---------------------------------------------------------------------------

  registerMobileProvider(input: {
    readonly deviceId: string;
    readonly deviceName: string;
    readonly platform: "ios" | "android";
    readonly pairedPlatform?: string;
    readonly deviceInfo?: EdgeDeviceInfo | null;
    readonly capabilities: readonly CapabilityManifest[];
    readonly canAcceptNewJob: boolean;
    readonly activeJobs?: readonly { readonly jobId: string; readonly resumable: boolean }[];
    readonly networkEpoch?: string | null;
  }): EdgeProvider {
    const setting = this.requireEnabledDevice(input.deviceId);
    if (input.pairedPlatform !== undefined) {
      const expectedPlatform = normalizeMobilePlatform(input.pairedPlatform);
      if (expectedPlatform && expectedPlatform !== input.platform) {
        throw new EdgeError(400, "edge_bad_request", "platform does not match paired device");
      }
    }
    for (const c of input.capabilities) {
      if (!c.id.startsWith("mobile.")) {
        throw new EdgeError(400, "edge_bad_request", `mobile provider may only declare mobile.* capabilities (got ${c.id})`);
      }
      if (RAW_L4_CAPABILITY_RE.test(c.id) || c.targetSpec.kind === "host_port") {
        if (c.authModes.length !== 1 || c.authModes[0] !== "none") {
          throw new EdgeError(400, "edge_bad_request", `${c.id} must declare authModes=["none"] only`);
        }
      }
    }
    let resolvedDeviceInfo: EdgeDeviceInfo | null = setting.deviceInfo && deviceTypeMatchesPlatform(input.platform, setting.deviceInfo.deviceType)
      ? setting.deviceInfo
      : (input.pairedPlatform ? defaultDeviceInfoForRawMobilePlatform(input.pairedPlatform) : null) ?? defaultDeviceInfoForPlatform(input.platform);
    if (input.deviceInfo !== undefined && input.deviceInfo !== null) {
      const sanitized = sanitizeEdgeDeviceInfo(input.deviceInfo);
      if (!sanitized || !deviceTypeMatchesPlatform(input.platform, sanitized.deviceType)) {
        throw new EdgeError(400, "edge_bad_request", "invalid or platform-mismatched deviceInfo");
      }
      this.store.setDeviceInfo(input.deviceId, sanitized);
      resolvedDeviceInfo = sanitized;
    }
    if (input.networkEpoch) {
      this.store.revokeGrantsByNetworkChange(`device:${input.deviceId}`, input.networkEpoch);
      this.registry.invalidateNetworkEpoch(`device:${input.deviceId}`, input.networkEpoch);
    } else if (input.networkEpoch === null) {
      this.registry.invalidateNetworkEpoch(`device:${input.deviceId}`, null);
    }
    return this.registry.register({
      providerId: `device:${input.deviceId}`,
      kind: "mobile",
      platform: input.platform,
      name: input.deviceName,
      deviceInfo: resolvedDeviceInfo,
      transport: "reverse_sse",
      pairingEpoch: setting.pairingEpoch,
      capabilities: input.capabilities,
      canAcceptNewJob: input.canAcceptNewJob,
      ...(input.activeJobs ? { activeJobs: input.activeJobs } : {}),
      ...(input.networkEpoch !== undefined ? { networkEpoch: input.networkEpoch } : {}),
    });
  }

  /** Validate active `(pairingEpoch, connectionEpoch)` BEFORE mutating grants or network epoch (#6636 ③, #6638 ①). */
  heartbeatMobileProvider(input: {
    readonly deviceId: string;
    readonly pairingEpoch: string;
    readonly connectionEpoch: string;
    readonly canAcceptNewJob: boolean;
    readonly activeJobs?: readonly { readonly jobId: string; readonly resumable: boolean }[];
    readonly networkEpoch?: string | null;
  }): EdgeProvider {
    const setting = this.requireEnabledDevice(input.deviceId);
    if (setting.pairingEpoch !== input.pairingEpoch) {
      throw new EdgeError(409, "edge_stale_epoch", "pairingEpoch mismatch");
    }
    const updated = this.registry.recordHeartbeat({
      providerId: `device:${input.deviceId}`,
      pairingEpoch: input.pairingEpoch,
      connectionEpoch: input.connectionEpoch,
      canAcceptNewJob: input.canAcceptNewJob,
      ...(input.activeJobs ? { activeJobs: input.activeJobs } : {}),
      ...(input.networkEpoch !== undefined ? { networkEpoch: input.networkEpoch } : {}),
      now: this.now(),
    });
    if (!updated) throw new EdgeError(409, "edge_stale_epoch", "provider not registered or stale connectionEpoch");
    // Only revoke grants AFTER active connectionEpoch heartbeat succeeded (#6636 ③, #6678)
    if (input.networkEpoch) {
      this.store.revokeGrantsByNetworkChange(`device:${input.deviceId}`, input.networkEpoch);
      this.registry.invalidateNetworkEpoch(`device:${input.deviceId}`, input.networkEpoch);
    } else if (input.networkEpoch === null) {
      this.registry.invalidateNetworkEpoch(`device:${input.deviceId}`, null);
    }
    return this.registry.get(`device:${input.deviceId}`) ?? updated;
  }

  /** Atomic same-snapshot `{ snapshot: true, cursor: S, pairingEpoch, jobs }` for `GET /edge/jobs/pending`.
   *  Carries complete sanitized approval metadata and NO raw execution `params` (A1). */
  getPendingForDevice(deviceId: string): {
    readonly snapshot: true;
    readonly cursor: number;
    readonly pairingEpoch: string;
    readonly jobs: readonly Record<string, unknown>[];
  } {
    const setting = this.requireEnabledDevice(deviceId);
    const snap = this.store.getPendingSnapshot(deviceId, setting.pairingEpoch);
    const jobs = snap.jobs.map((job) => {
      const ctx = this.pendingContexts.get(job.id);
      return {
        jobId: job.id,
        providerId: job.providerId,
        pairingEpoch: job.pairingEpoch,
        dispatchEpoch: job.dispatchEpoch,
        execLeaseIssued: job.execLeaseIssued,
        capabilityId: job.capabilityId,
        manifestHash: job.manifestHash,
        requesterScope: job.requesterScope,
        requesterHandle: job.requesterHandle,
        targetOrigin: job.targetOrigin,
        executionState: job.executionState,
        deliveryState: job.deliveryState,
        cancelRequestedAt: job.cancelRequestedAt,
        createdAt: job.createdAt,
        deadlineAt: job.deadlineAt,
        ...(job.grantId ? { grantId: job.grantId } : {}),
        ...(ctx ? {
          effectiveRisk: ctx.effectiveRisk,
          method: ctx.method,
          targetIdentity: ctx.targetIdentity,
          canonicalActionPath: ctx.canonicalActionPath,
          impactSummary: ctx.impactSummary,
          credentialRef: ctx.credentialRef,
          credentialVersion: ctx.credentialVersion,
          paramsDigest: ctx.paramsDigest,
          readOnlyUnverified: ctx.readOnlyUnverified,
        } : {}),
      };
    });
    return { snapshot: true, cursor: snap.cursor, pairingEpoch: setting.pairingEpoch, jobs };
  }

  /** Attach an authenticated mobile SSE stream starting strictly after cursor `S` (§1.1 #1–#2, #6636 ③, #6638 ①–②). */
  attachDeviceStream(input: {
    readonly deviceId: string;
    readonly afterSeq: number;
    readonly send: (event: string, data: unknown, id?: string) => void;
    readonly close: () => void;
  }): { readonly connectionEpoch: string; readonly pairingEpoch: string; readonly detach: () => void } {
    const setting = this.requireEnabledDevice(input.deviceId);
    const providerId = `device:${input.deviceId}`;
    const connectionEpoch = `conn-${randomBytes(8).toString("hex")}`;

    for (const prev of [...this.streams]) {
      if (prev.deviceId === input.deviceId) {
        prev.close();
        this.streams.delete(prev);
      }
    }
    this.registry.bindConnectionEpoch(providerId, setting.pairingEpoch, connectionEpoch);

    // Emit initial authenticated heartbeat challenge with `(pairingEpoch, connectionEpoch)`
    input.send("heartbeat", {
      deviceId: input.deviceId,
      pairingEpoch: setting.pairingEpoch,
      connectionEpoch,
      ts: this.now(),
    });

    const replay = this.store.listEventsAfter(input.deviceId, setting.pairingEpoch, input.afterSeq);
    let lastSentSeq = replay.cursor;
    if (replay.gap) {
      input.send("gap", { cursor: replay.cursor, pairingEpoch: setting.pairingEpoch, requireFullReconcile: true });
    } else {
      for (const ev of replay.events) {
        input.send(ev.eventType, ev, String(ev.seq));
        lastSentSeq = ev.seq;
      }
    }

    const listener: StreamListener = {
      deviceId: input.deviceId,
      pairingEpoch: setting.pairingEpoch,
      connectionEpoch,
      lastSentSeq,
      send: input.send,
      close: input.close,
    };
    this.streams.add(listener);

    return {
      connectionEpoch,
      pairingEpoch: setting.pairingEpoch,
      detach: () => {
        this.streams.delete(listener);
        // Only mark jobs `reconciling` if THIS stream was the currently active connection (never on stale replaced detach; #6636 ③, uncapped #7885)
        const wasActive = this.registry.disconnectConnectionEpoch(providerId, connectionEpoch);
        if (wasActive && !this.stopped) {
          this.store.markProviderJobsReconciling(providerId, this.now());
        }
      },
    };
  }

  /** Push every event after each listener's own `lastSentSeq` in strict order (#6638 ②). */
  private pushDeviceEvents(deviceId: string, pairingEpoch: string): void {
    const active = [...this.streams].filter((s) => s.deviceId === deviceId && s.pairingEpoch === pairingEpoch);
    if (!active.length) return;
    for (const s of active) {
      const replay = this.store.listEventsAfter(deviceId, pairingEpoch, s.lastSentSeq);
      if (replay.gap) {
        s.send("gap", { cursor: replay.cursor, pairingEpoch, requireFullReconcile: true });
        s.lastSentSeq = replay.cursor;
      } else {
        for (const ev of replay.events) {
          s.send(ev.eventType, ev, String(ev.seq));
          s.lastSentSeq = ev.seq;
        }
      }
    }
  }

  mobileNoticeAck(deviceId: string, jobId: string): EdgeJobRow {
    const setting = this.requireEnabledDevice(deviceId);
    const updated = this.store.markNoticeAcked(jobId, `device:${deviceId}`, setting.pairingEpoch);
    if (!updated) throw new EdgeError(404, "edge_not_found");
    return updated;
  }

  /** Mobile foreground approval submission: enforces complete frozen snapshot + current provider manifest/network epoch,
   *  atomically inserts optional grant + issues one-time `ExecLease` carrying `params` (A1, #6635 ①, #6636 ①). */
  mobileApproval(deviceId: string, jobId: string, input: {
    readonly decision: "approve" | "deny";
    readonly errorCode?: EdgeErrorCode;
    readonly snapshot?: PartialApprovalSnapshot;
    readonly grantTtlSec?: number;
  }): { readonly job: EdgeJobRow; readonly lease?: ExecLease; readonly grant?: EdgeGrantRow } {
    const setting = this.requireEnabledDevice(deviceId);
    const providerId = `device:${deviceId}`;
    const job = this.store.getJob(jobId);
    if (!job || job.providerId !== providerId) throw new EdgeError(404, "edge_not_found");
    if (job.pairingEpoch !== setting.pairingEpoch) throw new EdgeError(409, "edge_stale_epoch");

    if (input.decision === "deny") {
      const failCode = input.errorCode && input.errorCode !== "edge_denied" ? input.errorCode : null;
      const terminated = failCode
        ? this.store.failPending(jobId, {
            providerId,
            pairingEpoch: setting.pairingEpoch,
            errorCode: failCode,
            actor: providerId,
          })
        : this.store.denyPending(jobId, {
            providerId,
            pairingEpoch: setting.pairingEpoch,
            actor: providerId,
          });
      if (!terminated) throw new EdgeError(409, "edge_expired");
      this.pendingContexts.delete(jobId);
      this.notifyJob(jobId);
      return { job: terminated };
    }

    const ctx = this.pendingContexts.get(jobId);
    if (!ctx) throw new EdgeError(409, "edge_expired");

    // Require complete approval snapshot (#6636 ①, #6646 ③, #6648 ②)
    if (!input.snapshot) {
      throw new EdgeError(400, "edge_bad_request", "approval snapshot is required");
    }
    const s = input.snapshot;
    if (
      !s.requesterScope ||
      !s.providerId ||
      !s.pairingEpoch ||
      !s.capabilityId ||
      !s.manifestHash ||
      !s.paramsDigest ||
      !s.credentialRef ||
      !s.credentialVersion
    ) {
      throw new EdgeError(
        400,
        "edge_bad_request",
        "approval snapshot missing required fields (requesterScope, providerId, pairingEpoch, capabilityId, manifestHash, paramsDigest, credentialRef, credentialVersion)",
      );
    }

    // Cross-check against CURRENT registered provider manifestHash, runtimeAvailability, & networkEpoch (#6636 ①, #6646 ③)
    const currentProvider = this.registry.get(providerId);
    if (!currentProvider || currentProvider.pairingEpoch !== setting.pairingEpoch) {
      throw new EdgeError(409, "edge_stale_epoch");
    }
    if (currentProvider.manifestHash !== ctx.manifestHash) {
      throw new EdgeError(409, "edge_stale_epoch", "provider manifest changed since job creation");
    }
    const currentCap = currentProvider.capabilities.find((c) => c.id === ctx.capabilityId);
    if (!currentCap || currentCap.runtimeAvailability.status === "unavailable") {
      throw new EdgeError(409, "edge_capability_unavailable", "capability is unavailable on provider");
    }
    const currentNet = currentProvider.availability.networkEpoch;

    const needsNetworkEpoch = ctx.targetOrigin !== null || RAW_L4_CAPABILITY_RE.test(ctx.capabilityId);
    if (needsNetworkEpoch) {
      if (!s.networkEpoch || !s.networkEpoch.trim()) {
        throw new EdgeError(400, "edge_bad_request", "networkEpoch is required in approval snapshot for network capabilities");
      }
      if (!currentNet || !currentNet.trim()) {
        throw new EdgeError(409, "edge_stale_epoch", "provider networkEpoch is currently unknown/null");
      }
      if (s.networkEpoch !== currentNet) {
        throw new EdgeError(409, "edge_stale_epoch", "approval snapshot networkEpoch does not match current device network");
      }
      if (ctx.networkEpoch && ctx.networkEpoch !== currentNet) {
        throw new EdgeError(409, "edge_stale_epoch", "device network changed since job creation");
      }
    }

    if (ctx.targetOrigin !== null) {
      if (!s.targetOrigin || !s.targetOrigin.trim()) {
        throw new EdgeError(400, "edge_bad_request", "targetOrigin is required in approval snapshot for network capabilities");
      }
      if (ctx.targetOrigin.startsWith("https://") && (!s.targetIdentity || !s.targetIdentity.startsWith("tls_sha256:"))) {
        throw new EdgeError(400, "edge_bad_request", "tls_sha256 targetIdentity is required in approval snapshot for https targets");
      }
    }

    // Verify client did not tamper with ANY immutable server-side snapshot field (#6646 ③, #6648 ②)
    if (s.requesterScope !== ctx.requesterScope) throw new EdgeError(409, "edge_conflict");
    if (s.providerId !== providerId) throw new EdgeError(409, "edge_conflict");
    if (s.pairingEpoch !== setting.pairingEpoch) throw new EdgeError(409, "edge_stale_epoch");
    if (s.capabilityId !== ctx.capabilityId) throw new EdgeError(409, "edge_conflict");
    if (s.manifestHash !== ctx.manifestHash) throw new EdgeError(409, "edge_conflict");
    if (s.paramsDigest !== ctx.paramsDigest) throw new EdgeError(409, "edge_conflict");
    if (ctx.targetOrigin !== null && s.targetOrigin !== ctx.targetOrigin) throw new EdgeError(409, "edge_conflict");
    if (ctx.targetOrigin === null && s.targetOrigin !== undefined && s.targetOrigin !== null) throw new EdgeError(409, "edge_conflict");
    if (ctx.targetIdentity && s.targetIdentity && s.targetIdentity !== ctx.targetIdentity) throw new EdgeError(409, "edge_conflict");
    // Lock frozen credentialRef & known credentialVersion (cannot swap `none` to a credential or change known version; #6646 ③)
    if (s.credentialRef !== ctx.credentialRef) throw new EdgeError(409, "edge_conflict");
    if (ctx.credentialVersion === "pending_device") {
      if (s.credentialVersion === "pending_device") {
        throw new EdgeError(400, "edge_bad_request", "concrete credentialVersion is required for local_device_secret");
      }
    } else if (s.credentialVersion !== ctx.credentialVersion) {
      throw new EdgeError(409, "edge_conflict");
    }

    const now = this.now();
    const networkEpoch = s.networkEpoch ?? currentNet ?? null;
    const targetIdentity = s.targetIdentity ?? ctx.targetIdentity;
    const credentialRef = ctx.credentialRef;
    const credentialVersion = ctx.credentialVersion === "pending_device" ? s.credentialVersion : ctx.credentialVersion;
    const effectiveExpiresAt = Math.min(job.deadlineAt, s.expiresAt ?? job.deadlineAt);
    if (effectiveExpiresAt <= now) throw new EdgeError(409, "edge_expired");

    const { snapshot, approvalDigest } = buildFrozenSnapshot({
      requesterScope: ctx.requesterScope,
      pairingEpoch: setting.pairingEpoch,
      networkEpoch,
      providerId,
      capabilityId: ctx.capabilityId,
      manifestHash: ctx.manifestHash,
      effectiveRisk: ctx.effectiveRisk,
      targetOrigin: ctx.targetOrigin,
      targetIdentity,
      canonicalActionPath: ctx.canonicalActionPath,
      params: ctx.params,
      credentialRef,
      credentialVersion,
      expiresAt: effectiveExpiresAt,
    });

    let grantInput: GrantInsertInput | undefined;
    let grantExpiresAt = effectiveExpiresAt;
    if (input.grantTtlSec && input.grantTtlSec > 0) {
      const ttlMs = validateGrantPolicy({
        effectiveRisk: ctx.effectiveRisk,
        targetOrigin: ctx.targetOrigin,
        targetIdentity,
        credentialRef,
        ttlMs: input.grantTtlSec * 1000,
        capabilityId: ctx.capabilityId,
        targetSpecKind: currentCap.targetSpec.kind,
      });
      grantExpiresAt = now + ttlMs;
      grantInput = {
        requesterScope: snapshot.requesterScope,
        providerId: snapshot.providerId,
        pairingEpoch: snapshot.pairingEpoch,
        networkEpoch: snapshot.networkEpoch,
        capabilityId: snapshot.capabilityId,
        manifestHash: snapshot.manifestHash,
        effectiveRisk: snapshot.effectiveRisk,
        targetOrigin: snapshot.targetOrigin,
        targetIdentity: snapshot.targetIdentity,
        allowedMethods: ctx.method ? [ctx.method] : null,
        actionPathScope: snapshot.canonicalActionPath,
        paramsScopeDigest: snapshot.paramsDigest,
        credentialRef: snapshot.credentialRef,
        credentialVersion: snapshot.credentialVersion,
        expiresAt: grantExpiresAt,
      };
    }

    // Re-verify frozen canonical bytes match approved `paramsDigest` immediately before lease issuance (#6653 ③, #6655 ③)
    if (sha256Hex(ctx.canonicalParamsJson) !== ctx.paramsDigest) {
      throw new EdgeError(409, "edge_conflict", "frozen canonical params digest mismatch");
    }
    const frozenCopy = JSON.parse(ctx.canonicalParamsJson) as Record<string, unknown>;

    // Atomic CAS + optional grant insert + ExecLease carrying frozen `canonicalParamsJson`, `networkEpoch` & matching `params` (#6641, #6646 ②, #6653 ③, #6736, A1)
    const issued = this.store.approveAndIssueLease(jobId, {
      providerId,
      pairingEpoch: setting.pairingEpoch,
      approvalDigest,
      grantExpiresAt: Math.min(effectiveExpiresAt, grantExpiresAt),
      ...(grantInput ? { grantInput } : {}),
      networkEpoch,
      params: frozenCopy,
      canonicalParamsJson: ctx.canonicalParamsJson,
      actor: providerId,
      now,
    });
    if (!issued) throw new EdgeError(409, "edge_expired");
    if (ctx.targetOrigin !== null && networkEpoch && networkEpoch.trim().length > 0) {
      this.leaseEvidence.set(jobId, { networkEpoch, issuedAt: now, issueSeq: ++this.leaseIssueSeq });
    }
    this.notifyJob(jobId);
    return { job: issued.job, lease: issued.lease, ...(issued.grant ? { grant: issued.grant } : {}) };
  }

  /** Mobile claim for a pre-approved `queued` job: verifies caller-bound `networkEpoch` matches job, grant, and registered networkEpoch,
   *  capability is available, & frozen params digest matches; never consumes lease on mismatch (#6646 ③, #6648 ②, #6653 ③, #6736). */
  mobileClaimQueued(
    deviceId: string,
    jobId: string,
    dispatchEpoch: number,
    claimedNetworkEpoch?: string | null,
  ): { readonly job: EdgeJobRow; readonly lease: ExecLease } {
    const setting = this.requireEnabledDevice(deviceId);
    const job = this.store.getJob(jobId);
    if (!job || job.providerId !== `device:${deviceId}`) throw new EdgeError(404, "edge_not_found");
    const ctx = this.pendingContexts.get(jobId);
    if (!ctx) throw new EdgeError(409, "edge_expired");
    const currentProvider = this.registry.get(`device:${deviceId}`);
    if (!currentProvider || currentProvider.manifestHash !== ctx.manifestHash) {
      throw new EdgeError(409, "edge_stale_epoch");
    }
    const currentCap = currentProvider.capabilities.find((c) => c.id === ctx.capabilityId);
    if (!currentCap || currentCap.runtimeAvailability.status !== "available") {
      throw new EdgeError(409, "edge_capability_unavailable");
    }
    let claimNetworkEpoch: string | null = claimedNetworkEpoch ?? currentProvider.availability.networkEpoch;
    if (ctx.targetOrigin !== null || RAW_L4_CAPABILITY_RE.test(ctx.capabilityId)) {
      const currentNet = currentProvider.availability.networkEpoch;
      const reqNet = typeof claimedNetworkEpoch === "string" && claimedNetworkEpoch.trim().length > 0
        ? claimedNetworkEpoch
        : null;
      if (!reqNet || !currentNet || !ctx.networkEpoch || reqNet !== currentNet || reqNet !== ctx.networkEpoch) {
        throw new EdgeError(409, "edge_stale_epoch", "claimed networkEpoch missing or mismatched with active/job network");
      }
      claimNetworkEpoch = reqNet;
    }
    if (sha256Hex(ctx.canonicalParamsJson) !== ctx.paramsDigest) {
      throw new EdgeError(409, "edge_conflict", "frozen canonical params digest mismatch");
    }

    const now = this.now();
    const claimed = this.store.claimQueued(jobId, {
      dispatchEpoch,
      pairingEpoch: setting.pairingEpoch,
      ...(ctx.targetOrigin !== null ? { expectedNetworkEpoch: claimNetworkEpoch } : {}),
      networkEpoch: claimNetworkEpoch,
      params: JSON.parse(ctx.canonicalParamsJson) as Record<string, unknown>,
      canonicalParamsJson: ctx.canonicalParamsJson,
      now,
    });
    if (!claimed) throw new EdgeError(409, "edge_expired");
    if (ctx.targetOrigin !== null && claimNetworkEpoch && claimNetworkEpoch.trim().length > 0) {
      this.leaseEvidence.set(jobId, { networkEpoch: claimNetworkEpoch, issuedAt: now, issueSeq: ++this.leaseIssueSeq });
    }
    this.notifyJob(jobId);
    return claimed;
  }

  mobileProgress(deviceId: string, jobId: string, input: {
    readonly dispatchEpoch: number;
    readonly step: string;
  }): EdgeJobRow {
    const setting = this.requireEnabledDevice(deviceId);
    if (!ALLOWED_PROGRESS_STEP_SET.has(input.step)) {
      throw new EdgeError(400, "edge_bad_request", "invalid progress step code");
    }
    const updated = this.store.updateProgress(jobId, {
      providerId: `device:${deviceId}`,
      dispatchEpoch: input.dispatchEpoch,
      pairingEpoch: setting.pairingEpoch,
      step: input.step,
      now: this.now(),
    });
    if (!updated) throw new EdgeError(409, "edge_stale_epoch");
    return updated;
  }

  /** Mobile terminal result submission (#6636 ③, #6637 ①–②):
   *  - Validates fixed errorCode enum, active lease, state, and `(dispatchEpoch, pairingEpoch)` BEFORE writing any file.
   *  - Cleans up file if CAS fails; duplicate terminal callback ACKs ONLY for matching `(dispatchEpoch, pairingEpoch)`. */
  mobileResult(deviceId: string, jobId: string, input: {
    readonly dispatchEpoch: number;
    readonly state: "succeeded" | "failed" | "canceled" | "interrupted" | "unknown";
    readonly result?: Record<string, unknown>;
    readonly errorCode?: string | null;
    readonly targetReachable?: { readonly origin: string; readonly status: "reachable" | "unreachable"; readonly networkEpoch: string | null };
  }): { readonly deliveryAcked: true; readonly alreadyTerminal: boolean; readonly job: EdgeJobRow } {
    const setting = this.requireEnabledDevice(deviceId);
    if (input.errorCode !== undefined && input.errorCode !== null && !EDGE_ERROR_CODE_SET.has(input.errorCode)) {
      throw new EdgeError(400, "edge_bad_request", "invalid errorCode enum");
    }

    const providerId = `device:${deviceId}`;
    const existing = this.store.getJob(jobId);
    if (!existing || existing.providerId !== providerId) throw new EdgeError(404, "edge_not_found");

    // Epoch check MUST run BEFORE terminal idempotent ACK (#6636 ③)
    if (existing.pairingEpoch !== setting.pairingEpoch || existing.dispatchEpoch !== input.dispatchEpoch) {
      throw new EdgeError(409, "edge_stale_epoch");
    }
    if (TERMINAL_STATES.has(existing.executionState)) {
      return { deliveryAcked: true, alreadyTerminal: true, job: existing };
    }
    // Reject unleased or non-executing jobs BEFORE writing any file to disk (#6637 ①)
    if (!existing.execLeaseIssued || !["accepted", "running", "reconciling"].includes(existing.executionState)) {
      throw new EdgeError(409, "edge_stale_epoch");
    }

    let finalState = input.state;
    let finalErrorCode = input.errorCode ?? null;
    let resultPath: string | null = null;
    let resultSummary: string | null = null;

    if (input.state === "succeeded" && input.result !== undefined) {
      const ctx = this.pendingContexts.get(jobId);
      // Persist redactionRooms in SQLite so post-restart reconciling submissions NEVER lose room redaction (#6653 ①, #6655 ①)
      const persistedRooms = ctx ? ctx.redactionRooms : existing.redactionRooms;
      if (persistedRooms === null) {
        // Corrupted persisted redaction scope -> fail closed, never store plaintext
        finalState = "unknown";
        finalErrorCode = "edge_withheld";
      } else {
        const redactor = new EdgeRedactor({
          store: this.deps.redactionStore ?? null,
          rooms: persistedRooms,
          maxBytes: MAX_EDGE_RESULT_BYTES,
        });
        const scrubbed = redactor.redactUnknown(input.result);
        if (!scrubbed.ok) {
          finalState = "unknown";
          finalErrorCode = "edge_withheld";
        } else {
          resultPath = this.writeResultFile(jobId, scrubbed.value as Record<string, unknown>);
          resultSummary = JSON.stringify(scrubbed.value).slice(0, 240);
        }
      }
    }

    const done = this.store.completeTerminal(jobId, {
      state: finalState,
      dispatchEpoch: input.dispatchEpoch,
      pairingEpoch: setting.pairingEpoch,
      providerId,
      resultPath,
      resultExpiresAt: resultPath ? this.now() + DEFAULT_RESULT_TTL_MS : null,
      resultSummary,
      errorCode: finalErrorCode,
      actor: providerId,
      now: this.now(),
    });
    if (!done.applied && resultPath) {
      const safe = this.resolveResultPath(resultPath);
      if (safe) { try { rmSync(safe, { force: true }); } catch { /* ignore */ } }
    }
    if (!done.job) throw new EdgeError(404, "edge_not_found");
    if (!done.applied && !done.alreadyTerminal) throw new EdgeError(409, "edge_stale_epoch");

    // Only update reachability when server-side lease evidence exists (lost across restart -> ACK only),
    // targetOrigin matches, reported networkEpoch matches BOTH lease issuance network AND current provider network,
    // and monotonic issueSeq / TTL checks pass (#6678, #6685, #6687).
    const ev = this.leaseEvidence.get(jobId);
    this.leaseEvidence.delete(jobId);
    if (
      done.applied &&
      ev &&
      input.targetReachable &&
      existing.targetOrigin !== null &&
      input.targetReachable.origin === existing.targetOrigin &&
      input.targetReachable.networkEpoch === ev.networkEpoch
    ) {
      this.registry.noteTargetReachability(
        providerId,
        existing.targetOrigin,
        {
          status: input.targetReachable.status,
          networkEpoch: ev.networkEpoch,
          checkedAt: ev.issuedAt,
        },
        ev.issueSeq,
      );
    }

    this.pendingContexts.delete(jobId);
    this.notifyJob(jobId);
    return { deliveryAcked: true, alreadyTerminal: done.alreadyTerminal, job: done.job };
  }

  // ---------------------------------------------------------------------------
  // Job Inspection, UTF-8 Safe Paginated Result Read & Cancellation (`edge_job` + Mesh)
  // ---------------------------------------------------------------------------

  getJobForScope(jobId: string, requesterScope: string | null): EdgeJobRow {
    const job = this.store.getJob(jobId);
    if (!job) throw new EdgeError(404, "edge_not_found", "job not found");
    if (requesterScope !== null && job.requesterScope !== requesterScope) {
      throw new EdgeError(403, "edge_forbidden", "job belongs to another requester scope");
    }
    // Immediately hide expired resultPath & resultSummary before periodic sweep (#6646 ④)
    if (job.resultExpiresAt !== null && job.resultExpiresAt <= this.now()) {
      return { ...job, resultPath: null, resultSummary: null };
    }
    return job;
  }

  readJobResultForScope(jobId: string, requesterScope: string | null, opts: { readonly cursor?: number; readonly maxBytes?: number } = {}): {
    readonly job: EdgeJobRow;
    readonly chunk: string | null;
    readonly nextCursor: number | null;
    readonly totalBytes: number;
  } {
    const job = this.getJobForScope(jobId, requesterScope);
    if (!job.resultPath) {
      return { job, chunk: null, nextCursor: null, totalBytes: 0 };
    }
    if (job.resultExpiresAt !== null && job.resultExpiresAt <= this.now()) {
      return { job, chunk: null, nextCursor: null, totalBytes: 0 };
    }
    const fullPath = this.resolveResultPath(job.resultPath);
    if (!fullPath || !existsSync(fullPath)) {
      return { job, chunk: null, nextCursor: null, totalBytes: 0 };
    }
    const raw = readFileSync(fullPath);
    const start = Math.max(0, Math.floor(opts.cursor ?? 0));
    if (start >= raw.byteLength) {
      return { job, chunk: "", nextCursor: null, totalBytes: raw.byteLength };
    }
    const maxBytes = Math.min(Math.max(Math.floor(opts.maxBytes ?? 65_536), 4), MAX_EDGE_RESULT_BYTES);
    const end = utf8SafeEnd(raw, start, maxBytes);
    const slice = raw.subarray(start, end);
    const nextCursor = end < raw.byteLength ? end : null;
    return { job, chunk: slice.toString("utf8"), nextCursor, totalBytes: raw.byteLength };
  }

  cancelJobForScope(jobId: string, requesterScope: string | null, actor: string): EdgeJobRow {
    const job = this.getJobForScope(jobId, requesterScope);
    const updated = this.store.requestCancel(job.id, { actor, now: this.now() });
    if (!updated) throw new EdgeError(404, "edge_not_found");
    const ac = this.runningAborts.get(job.id);
    if (ac) ac.abort();
    const deviceId = deviceIdFromProvider(job.providerId);
    if (deviceId) this.pushDeviceEvents(deviceId, job.pairingEpoch);
    if (TERMINAL_STATES.has(updated.executionState)) {
      this.pendingContexts.delete(job.id);
      this.notifyJob(job.id);
    }
    return updated;
  }

  // ---------------------------------------------------------------------------
  // 1-Hop Peer Node Consumer Mesh (#7393, #7407)
  // ---------------------------------------------------------------------------

  private requirePeer(providerOrPeerId: string): { readonly mesh: EdgePeerMesh; readonly peer: EdgePeerRecord } {
    const mesh = this.deps.peerMesh?.();
    if (!mesh) throw new EdgeError(404, "edge_not_found", `unknown node provider: node:${providerOrPeerId}`);
    const peer = mesh.book.getById(providerOrPeerId);
    if (!peer) throw new EdgeError(404, "edge_not_found", `unknown node provider: node:${providerOrPeerId}`);
    return { mesh, peer };
  }

  private assertPeerStillPaired(mesh: EdgePeerMesh, peerId: string, expectedPairingKey: string): void {
    if (this.stopped) {
      throw new EdgeError(503, "edge_disabled", "Edge engine is stopped");
    }
    const cur = mesh.book.getById(peerId);
    if (!cur || peerPairingKeyOf(cur) !== expectedPairingKey) {
      throw new EdgeError(409, "edge_stale_epoch", `peer node ${peerId} was removed or re-paired`);
    }
  }

  private async dialPeerJson(
    mesh: EdgePeerMesh,
    peer: EdgePeerRecord,
    method: string,
    path: string,
    opts: { readonly json?: unknown; readonly timeoutMs?: number; readonly beforeSend?: () => void; readonly afterReply?: () => void } = {},
  ): Promise<{ readonly status: number; readonly body: Record<string, unknown> }> {
    const expectedPairingKey = peerPairingKeyOf(peer);
    this.assertPeerStillPaired(mesh, peer.id, expectedPairingKey);
    const host = await mesh.dialer.reach({
      fingerprint: peer.fingerprint,
      port: peer.port,
      last: peer.last,
      lan: peer.lan,
      tailnet: peer.tailnet,
    });
    // Re-verify !stopped, pairing identity, and caller authorization AFTER async reach() and BEFORE sending any request (#7445 ①, #7856 ②).
    this.assertPeerStillPaired(mesh, peer.id, expectedPairingKey);
    opts.beforeSend?.();
    if (!host) {
      throw new EdgeError(503, "edge_capability_unavailable", `peer node ${peer.id} is unreachable`);
    }
    let res: { readonly status: number; readonly body: Record<string, unknown> };
    try {
      res = await mesh.dialer.json(
        { host, port: peer.port, fingerprint: peer.fingerprint },
        method,
        path,
        {
          token: peer.token,
          ...(opts.json !== undefined ? { json: opts.json } : {}),
          ...(opts.timeoutMs !== undefined ? { timeoutMs: opts.timeoutMs } : {}),
        },
      );
    } catch {
      this.assertPeerStillPaired(mesh, peer.id, expectedPairingKey);
      opts.afterReply?.();
      throw new EdgeError(503, "edge_capability_unavailable", `peer node ${peer.id} request failed`);
    }
    // Re-verify !stopped, pairing identity, and caller authorization AFTER async response so stale/revoked calls never expose or store output (#7445 ①, #7856 ②).
    this.assertPeerStillPaired(mesh, peer.id, expectedPairingKey);
    opts.afterReply?.();
    return res;
  }

  private throwPeerHttpError(status: number, body: Record<string, unknown>): never {
    const raw = typeof body.error === "string" ? body.error : "";
    const code: EdgeErrorCode = EDGE_ERROR_CODE_SET.has(raw as EdgeErrorCode)
      ? (raw as EdgeErrorCode)
      : status === 403 ? "edge_disabled"
      : status === 401 ? "edge_unauthorized"
      : status === 404 ? "edge_not_found"
      : status === 409 ? "edge_conflict"
      : status === 400 ? "edge_bad_request"
      : status === 503 ? "edge_capability_unavailable"
      : "edge_internal_error";
    const safeStatus = status >= 400 && status < 600 ? status : 502;
    throw new EdgeError(safeStatus, code);
  }

  private parsePeerLocalProvider(peer: EdgePeerRecord, body: Record<string, unknown>): EdgeProvider | null {
    const list = Array.isArray(body.providers) ? body.providers : [];
    // Strictly 1-hop: accept ONLY the peer's own `kind === "local"` provider (never re-expose mobile/nested nodes).
    const raw = list.find(
      (item): item is Record<string, unknown> =>
        Boolean(item) && typeof item === "object" && (item as Record<string, unknown>).kind === "local",
    );
    if (!raw) return null;
    const platform = raw.platform;
    if (platform !== "macos" && platform !== "linux" && platform !== "ios" && platform !== "android" && platform !== "plugin") {
      return null;
    }
    const capabilities = Array.isArray(raw.capabilities)
      ? (raw.capabilities as CapabilityManifest[]).filter((c) => Boolean(c) && typeof c.id === "string")
      : [];
    const availRaw = raw.availability && typeof raw.availability === "object"
      ? (raw.availability as EdgeProvider["availability"])
      : {
          backhaulReady: "ready" as const,
          canAcceptNewJob: true,
          activeJobs: [],
          networkEpoch: null,
          targetReachable: {},
          lastHeartbeatAt: this.now(),
          connectionEpoch: null,
        };
    const rawDeviceInfo = sanitizeEdgeDeviceInfo(raw.deviceInfo);
    const peerDeviceTypeOk = rawDeviceInfo !== null && (
      (platform === "macos" && rawDeviceInfo.deviceType === "mac") ||
      (platform === "linux" && rawDeviceInfo.deviceType === "linux_pc")
    );
    const parsedDeviceInfo = (peerDeviceTypeOk ? rawDeviceInfo : null) ?? defaultDeviceInfoForPlatform(platform);
    return {
      providerId: `node:${peer.id}`,
      kind: "node",
      platform,
      name: peer.name,
      ...(parsedDeviceInfo ? { deviceInfo: parsedDeviceInfo } : {}),
      transport: "mesh_https",
      pairingEpoch: typeof raw.pairingEpoch === "string" ? raw.pairingEpoch : "",
      manifestHash: typeof raw.manifestHash === "string" ? raw.manifestHash : "",
      capabilities,
      availability: availRaw,
    };
  }

  async listPeerProviders(
    filter?: {
      readonly platform?: ProviderPlatform;
      readonly namespace?: string;
    },
    lifecycle?: EdgeCallLifecycle,
  ): Promise<EdgeProvider[]> {
    const guard = this.makeCallGuard(lifecycle);
    guard();
    const mesh = this.deps.peerMesh?.();
    if (!mesh) return [];
    const peers = mesh.book.list();
    if (peers.length === 0) return [];
    const settled = await Promise.allSettled(
      peers.map(async (peer): Promise<EdgeProvider | null> => {
        guard();
        const res = await this.dialPeerJson(mesh, peer, "GET", "/edge/mesh/providers", {
          timeoutMs: 3_000,
          beforeSend: guard,
          afterReply: guard,
        });
        if (res.status !== 200) return null;
        return this.parsePeerLocalProvider(peer, res.body);
      }),
    );
    // Re-verify caller authorization/liveness/enableEpoch/stop/abort AFTER allSettled so failures are never swallowed (#7856 ②)
    guard();
    const out: EdgeProvider[] = [];
    for (const s of settled) {
      if (s.status !== "fulfilled" || !s.value) continue;
      let p = s.value;
      if (filter?.platform && p.platform !== filter.platform) continue;
      if (filter?.namespace) {
        const prefix = `${filter.namespace}.`;
        const caps = p.capabilities.filter((c) => c.id.startsWith(prefix));
        if (caps.length === 0) continue;
        p = { ...p, capabilities: caps };
      }
      out.push(p);
    }
    return out;
  }

  async describePeerCapability(
    providerId: string,
    capabilityId: string,
    lifecycle?: EdgeCallLifecycle,
  ): Promise<{
    readonly provider: EdgeProvider;
    readonly capability: CapabilityManifest;
  }> {
    const guard = this.makeCallGuard(lifecycle);
    guard();
    if (!providerId.startsWith("node:")) {
      throw new EdgeError(404, "edge_not_found", `unknown provider: ${providerId}`);
    }
    const { mesh, peer } = this.requirePeer(providerId.slice("node:".length));
    const res = await this.dialPeerJson(mesh, peer, "GET", "/edge/mesh/providers", {
      timeoutMs: 5_000,
      beforeSend: guard,
      afterReply: guard,
    });
    guard();
    if (res.status !== 200) this.throwPeerHttpError(res.status, res.body);
    const provider = this.parsePeerLocalProvider(peer, res.body);
    if (!provider) throw new EdgeError(404, "edge_not_found", `peer provider unavailable: ${providerId}`);
    const capability = provider.capabilities.find((c) => c.id === capabilityId);
    if (!capability) {
      throw new EdgeError(404, "edge_capability_unavailable", `capability ${capabilityId} not found on ${providerId}`);
    }
    return { provider, capability };
  }

  async invokePeerJob(req: {
    readonly providerId: string;
    readonly capabilityId: string;
    readonly target: string | null;
    readonly params: Record<string, unknown>;
    readonly timeoutSec?: number;
    readonly idempotencyKey: string;
    readonly requesterScope: string;
    readonly requesterTerminalId: string;
    readonly requesterSessionEpoch: string;
    readonly requesterHandle?: string | null;
    readonly waitSec?: number;
    readonly redactionRooms?: readonly string[];
    readonly signal?: AbortSignal;
    readonly cancelOnAbort?: boolean;
    readonly assertAlive?: () => boolean;
  }): Promise<{
    readonly jobId: string;
    readonly providerId: string;
    readonly capabilityId: string;
    readonly executionState: string;
    readonly deliveryState: string;
    readonly cancelRequested: boolean;
    readonly errorCode: string | null;
    readonly result?: Record<string, unknown>;
  }> {
    if (this.stopped) throw new EdgeError(503, "edge_disabled", "Edge engine is stopped");
    if (!this._enabled) throw new EdgeError(503, "edge_disabled", "Edge subsystem is disabled");
    if (req.signal?.aborted) throw new EdgeError(409, "edge_canceled", "request aborted before invoke");
    if (req.assertAlive && !req.assertAlive()) {
      throw new EdgeError(403, "edge_forbidden", "caller terminal session is no longer active");
    }
    const startEnableEpoch = this.enableEpoch;
    const assertPeerCallerAlive = (): void => {
      if (this.stopped || !this._enabled || this.enableEpoch !== startEnableEpoch) {
        throw new EdgeError(503, "edge_disabled", "Edge subsystem was disabled or stopped");
      }
      if (req.signal?.aborted) {
        throw new EdgeError(409, "edge_canceled", "request aborted");
      }
      if (req.assertAlive && !req.assertAlive()) {
        throw new EdgeError(403, "edge_forbidden", "caller terminal session was revoked");
      }
    };
    if (!req.providerId.startsWith("node:")) {
      throw new EdgeError(404, "edge_not_found", `unknown provider: ${req.providerId}`);
    }
    if (!req.idempotencyKey || req.idempotencyKey.length > 128) {
      throw new EdgeError(400, "edge_bad_request", "idempotencyKey must be 1..128 chars");
    }
    const { mesh, peer } = this.requirePeer(req.providerId.slice("node:".length));
    const peerPairingKey = peerPairingKeyOf(peer);
    const idempotencyKeyHash = sha256Hex(req.idempotencyKey);
    const bindingKey = { peerId: peer.id, peerPairingKey, requesterScope: req.requesterScope, idempotencyKeyHash };
    const rawRedactionRooms = [...(req.redactionRooms ?? [])];
    // Persist & monotonically union local redaction rooms BEFORE sending the first POST so retries/restarts/lost replies NEVER shrink redaction (#7446 ①).
    const initialRedactionRooms = this.store.upsertPeerBinding({ ...bindingKey, redactionRooms: rawRedactionRooms });
    const latestRedactionRooms = (): readonly string[] => {
      const row = this.store.getPeerBindingByKey(bindingKey);
      if (!row || row.redactionRooms === null) {
        throw new EdgeError(500, "edge_withheld", "peer redaction binding unavailable or corrupted");
      }
      return [...new Set([...row.redactionRooms, ...rawRedactionRooms])];
    };
    const assertOutboundRedacted = (rooms: readonly string[]): void => {
      const outRedactor = new EdgeRedactor({ store: this.deps.redactionStore ?? null, rooms, maxBytes: MAX_EDGE_RESULT_BYTES });
      for (const [label, val] of [
        ["target", req.target],
        ["path", typeof req.params.path === "string" ? req.params.path : null],
        ["credentialRef", typeof req.params.credentialRef === "string" ? req.params.credentialRef : null],
        ["requesterHandle", req.requesterHandle ?? null],
      ] as const) {
        if (!val) continue;
        const chk = outRedactor.redactText(val);
        if (!chk.ok || chk.redactedCount > 0) {
          throw new EdgeError(400, "edge_withheld", `request ${label} contains redacted term`);
        }
      }
      const paramsChk = outRedactor.redactUnknown(req.params);
      if (!paramsChk.ok || paramsChk.redactedCount > 0) {
        throw new EdgeError(400, "edge_withheld", "request params contain redacted term");
      }
    };
    // Always enforce global + persisted union local-room redaction rules on outgoing peer requests (#7432 ①, #7446 ①).
    assertOutboundRedacted(initialRedactionRooms);

    // Bind peer-side scope & idempotency strictly to the full immutable local `requesterScope` (opaque SHA-256)
    // and send deterministic opaque `idempotencyKeyHash` so raw key strings never leak room words to the peer (#7432 ③, #7446 ②).
    const peerSessionEpoch = sha256Hex(req.requesterScope);
    const waitSec = Math.min(Math.max(req.waitSec ?? DEFAULT_EDGE_WAIT_SEC, 0), MAX_EDGE_WAIT_SEC);
    const dialTimeoutMs = Math.max((waitSec + 10) * 1000, 15_000);
    const res = await this.dialPeerJson(mesh, peer, "POST", "/edge/mesh/jobs", {
      json: {
        capabilityId: req.capabilityId,
        target: req.target,
        params: req.params,
        ...(req.timeoutSec !== undefined ? { timeoutSec: req.timeoutSec } : {}),
        idempotencyKey: idempotencyKeyHash,
        requesterTerminalId: req.requesterTerminalId,
        requesterSessionEpoch: peerSessionEpoch,
        requesterHandle: req.requesterHandle ?? null,
        waitSec,
      },
      timeoutMs: dialTimeoutMs,
      // Re-check caller liveness, enableEpoch & latest persisted union AFTER reach() and BEFORE sending POST (#7466 ①, #7848).
      beforeSend: () => {
        assertPeerCallerAlive();
        assertOutboundRedacted(latestRedactionRooms());
      },
    });
    if (res.status !== 200) this.throwPeerHttpError(res.status, res.body);
    const remoteJobId = typeof res.body.jobId === "string" ? res.body.jobId : "";
    if (!remoteJobId || !/^[A-Za-z0-9_.-]+$/.test(remoteJobId)) {
      throw new EdgeError(502, "edge_internal_error", "peer returned invalid jobId");
    }
    const fullJobId = `node:${peer.id}:${remoteJobId}`;
    this.store.bindPeerJobId({ ...bindingKey, fullJobId });

    const executionState = typeof res.body.executionState === "string" ? res.body.executionState : "unknown";
    // Re-check caller liveness & enableEpoch AFTER peer response arrives: if revoked mid-flight, cancel remote job & withhold result (#7848)
    const revokedAfterReply = this.stopped || !this._enabled || this.enableEpoch !== startEnableEpoch || (req.assertAlive !== undefined && !req.assertAlive());
    if (revokedAfterReply) {
      if (!TERMINAL_STATES.has(executionState as import("./types.js").EdgeExecutionState)) {
        void this.dialPeerJson(mesh, peer, "POST", `/edge/mesh/jobs/${encodeURIComponent(remoteJobId)}/cancel`, {
          json: { requesterTerminalId: req.requesterTerminalId, requesterSessionEpoch: peerSessionEpoch },
          timeoutMs: 5_000,
        }).catch(() => {});
      }
      throw new EdgeError(
        !this._enabled || this.enableEpoch !== startEnableEpoch ? 503 : 403,
        !this._enabled || this.enableEpoch !== startEnableEpoch ? "edge_disabled" : "edge_forbidden",
        "caller session or edge authorization was revoked during peer call",
      );
    }

    let result = res.body.result !== undefined && typeof res.body.result === "object" && res.body.result !== null
      ? (res.body.result as Record<string, unknown>)
      : undefined;
    let errorCode = typeof res.body.errorCode === "string" ? res.body.errorCode : null;
    if (result !== undefined) {
      // Re-read the latest persisted union AFTER response arrival so concurrent room expansions are never missed (#7466 ①②).
      const finalRedactor = new EdgeRedactor({
        store: this.deps.redactionStore ?? null,
        rooms: latestRedactionRooms(),
        maxBytes: MAX_EDGE_RESULT_BYTES,
      });
      const scrubbed = finalRedactor.redactUnknown(result);
      if (!scrubbed.ok) {
        result = undefined;
        errorCode = "edge_withheld";
      } else {
        result = scrubbed.value as Record<string, unknown>;
      }
    }

    if (!TERMINAL_STATES.has(executionState as import("./types.js").EdgeExecutionState)) {
      if (req.signal?.aborted && req.cancelOnAbort) {
        void this.peerJobAction({
          jobId: fullJobId,
          action: "cancel",
          requesterScope: req.requesterScope,
          requesterTerminalId: req.requesterTerminalId,
          requesterSessionEpoch: req.requesterSessionEpoch,
        }).catch(() => {});
      } else {
        const now = this.now();
        const defaultPeerTtlMs = Math.max((req.timeoutSec ?? 30) * 1000, 60_000);
        const peerDeadlineAt =
          typeof res.body.deadlineAt === "number" && Number.isFinite(res.body.deadlineAt) && res.body.deadlineAt > now
            ? Math.min(res.body.deadlineAt, now + 10 * 60_000)
            : now + defaultPeerTtlMs;
        let tracked = this.activePeerJobsByTerminal.get(req.requesterTerminalId);
        if (!tracked) { tracked = new Map(); this.activePeerJobsByTerminal.set(req.requesterTerminalId, tracked); }
        tracked.set(fullJobId, {
          requesterScope: req.requesterScope,
          requesterTerminalId: req.requesterTerminalId,
          requesterSessionEpoch: req.requesterSessionEpoch,
          deadlineAt: peerDeadlineAt,
        });
      }
    }

    return {
      jobId: fullJobId,
      providerId: `node:${peer.id}`,
      capabilityId: req.capabilityId,
      executionState,
      deliveryState: typeof res.body.deliveryState === "string" ? res.body.deliveryState : "acked",
      cancelRequested: Boolean(res.body.cancelRequested),
      errorCode,
      ...(result !== undefined ? { result } : {}),
    };
  }

  private async fetchAndRedactPeerResult(
    mesh: EdgePeerMesh,
    peer: EdgePeerRecord,
    remoteJobId: string,
    requesterTerminalId: string,
    peerSessionEpoch: string,
    resolveRedactionRooms: () => readonly string[] | null,
    guard?: () => void,
  ): Promise<{ readonly executionState: unknown; readonly errorCode: string | null; readonly redactedJson: string | null; readonly withheld: boolean }> {
    const chunks: Buffer[] = [];
    let collectedBytes = 0;
    let cursor = 0;
    let executionState: unknown = "unknown";
    let errorCode: string | null = null;
    for (let page = 0; page < 32; page++) {
      guard?.();
      const qs = new URLSearchParams({
        requesterTerminalId,
        requesterSessionEpoch: peerSessionEpoch,
        result: "1",
        cursor: String(cursor),
        maxBytes: "65536",
      });
      const res = await this.dialPeerJson(mesh, peer, "GET", `/edge/mesh/jobs/${encodeURIComponent(remoteJobId)}?${qs.toString()}`, {
        timeoutMs: 10_000,
        ...(guard ? { beforeSend: guard, afterReply: guard } : {}),
      });
      if (res.status !== 200) this.throwPeerHttpError(res.status, res.body);
      executionState = res.body.executionState;
      errorCode = typeof res.body.errorCode === "string" ? res.body.errorCode : null;
      const totalBytes = typeof res.body.totalBytes === "number" ? res.body.totalBytes : 0;
      if (totalBytes > MAX_EDGE_RESULT_BYTES) {
        return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
      }
      const chunk = typeof res.body.chunk === "string" ? res.body.chunk : null;
      if (chunk === null) {
        if (page === 0) return { executionState, errorCode, redactedJson: null, withheld: false };
        return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
      }
      const buf = Buffer.from(chunk, "utf8");
      collectedBytes += buf.byteLength;
      if (collectedBytes > MAX_EDGE_RESULT_BYTES) {
        return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
      }
      chunks.push(buf);
      const next = res.body.nextCursor;
      if (next === null || next === undefined) break;
      if (typeof next !== "number" || next <= cursor || page === 31) {
        return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
      }
      cursor = next;
    }

    const fullText = Buffer.concat(chunks).toString("utf8");
    let parsed: unknown;
    try {
      parsed = JSON.parse(fullText);
    } catch {
      return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
    }
    // Re-read the latest persisted union AFTER all response chunks arrived so concurrent room expansions are never missed (#7466 ②).
    const latestRooms = resolveRedactionRooms();
    if (latestRooms === null) {
      return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
    }
    const redactor = new EdgeRedactor({ store: this.deps.redactionStore ?? null, rooms: latestRooms, maxBytes: MAX_EDGE_RESULT_BYTES });
    const scrubbed = redactor.redactUnknown(parsed);
    if (!scrubbed.ok) {
      return { executionState, errorCode: "edge_withheld", redactedJson: null, withheld: true };
    }
    return { executionState, errorCode, redactedJson: JSON.stringify(scrubbed.value), withheld: false };
  }

  async peerJobAction(req: {
    readonly jobId: string;
    readonly action: "status" | "result" | "cancel";
    readonly requesterScope: string;
    readonly requesterTerminalId: string;
    readonly requesterSessionEpoch: string;
    readonly cursor?: number;
    readonly maxBytes?: number;
    readonly redactionRooms?: readonly string[];
    readonly signal?: AbortSignal;
    readonly assertAlive?: () => boolean;
  }): Promise<Record<string, unknown>> {
    const guard = this.makeCallGuard(req);
    guard();
    if (!req.jobId.startsWith("node:")) {
      throw new EdgeError(400, "edge_bad_request", "not a peer node jobId");
    }
    const rest = req.jobId.slice("node:".length);
    const sep = rest.indexOf(":");
    if (sep <= 0 || sep >= rest.length - 1) {
      throw new EdgeError(400, "edge_bad_request", "invalid peer node jobId format");
    }
    const peerId = rest.slice(0, sep);
    const remoteJobId = rest.slice(sep + 1);
    if (!/^[A-Za-z0-9_.-]+$/.test(remoteJobId)) {
      throw new EdgeError(400, "edge_bad_request", "invalid remote jobId");
    }
    // Fail closed if durable local binding is missing, corrupted, belongs to another scope, or peer was re-paired (#7432 ③, #7445 ②, #7446 ①).
    const binding = this.store.getPeerBindingByJobId(req.jobId);
    if (!binding || binding.requesterScope !== req.requesterScope) {
      throw new EdgeError(403, "edge_forbidden", "job belongs to another requester scope");
    }
    if (binding.redactionRooms === null) {
      throw new EdgeError(500, "edge_withheld", "corrupted peer redaction binding");
    }
    const { mesh, peer } = this.requirePeer(peerId);
    if (peerPairingKeyOf(peer) !== binding.peerPairingKey) {
      throw new EdgeError(409, "edge_stale_epoch", `peer node ${peerId} was re-paired since this job was created`);
    }
    const peerSessionEpoch = sha256Hex(binding.requesterScope);
    const resolveLatestActionRooms = (): readonly string[] | null => {
      if (this.stopped) return null;
      const latest = this.store.getPeerBindingByJobId(req.jobId);
      if (
        !latest ||
        latest.requesterScope !== req.requesterScope ||
        latest.peerPairingKey !== binding.peerPairingKey ||
        latest.redactionRooms === null
      ) {
        return null;
      }
      return [...new Set([...latest.redactionRooms, ...(req.redactionRooms ?? [])])];
    };

    if (req.action === "cancel") {
      const res = await this.dialPeerJson(mesh, peer, "POST", `/edge/mesh/jobs/${encodeURIComponent(remoteJobId)}/cancel`, {
        json: { requesterTerminalId: req.requesterTerminalId, requesterSessionEpoch: peerSessionEpoch },
        timeoutMs: 10_000,
        beforeSend: guard,
        afterReply: guard,
      });
      guard();
      if (res.status !== 200) this.throwPeerHttpError(res.status, res.body);
      const tracked = this.activePeerJobsByTerminal.get(req.requesterTerminalId);
      if (tracked) {
        tracked.delete(req.jobId);
        if (tracked.size === 0) this.activePeerJobsByTerminal.delete(req.requesterTerminalId);
      }
      return {
        jobId: req.jobId,
        executionState: res.body.executionState,
        cancelRequested: Boolean(res.body.cancelRequested),
      };
    }

    if (req.action === "result") {
      // Full-body structured redaction BEFORE UTF-8 safe pagination prevents cross-chunk redaction bypass (#7432 ②, #7466 ②).
      const fetched = await this.fetchAndRedactPeerResult(
        mesh,
        peer,
        remoteJobId,
        req.requesterTerminalId,
        peerSessionEpoch,
        resolveLatestActionRooms,
        guard,
      );
      guard();
      if (fetched.withheld || fetched.redactedJson === null) {
        return {
          jobId: req.jobId,
          executionState: fetched.executionState,
          chunk: null,
          nextCursor: null,
          totalBytes: 0,
          errorCode: fetched.errorCode,
        };
      }
      const raw = Buffer.from(fetched.redactedJson, "utf8");
      const start = Math.max(0, Math.floor(req.cursor ?? 0));
      if (start >= raw.byteLength) {
        return {
          jobId: req.jobId,
          executionState: fetched.executionState,
          chunk: "",
          nextCursor: null,
          totalBytes: raw.byteLength,
          errorCode: fetched.errorCode,
        };
      }
      const maxBytes = Math.min(Math.max(Math.floor(req.maxBytes ?? 65_536), 4), MAX_EDGE_RESULT_BYTES);
      const end = utf8SafeEnd(raw, start, maxBytes);
      const slice = raw.subarray(start, end);
      return {
        jobId: req.jobId,
        executionState: fetched.executionState,
        chunk: slice.toString("utf8"),
        nextCursor: end < raw.byteLength ? end : null,
        totalBytes: raw.byteLength,
        errorCode: fetched.errorCode,
      };
    }

    const qs = new URLSearchParams({
      requesterTerminalId: req.requesterTerminalId,
      requesterSessionEpoch: peerSessionEpoch,
    });
    const res = await this.dialPeerJson(mesh, peer, "GET", `/edge/mesh/jobs/${encodeURIComponent(remoteJobId)}?${qs.toString()}`, {
      timeoutMs: 10_000,
      beforeSend: guard,
      afterReply: guard,
    });
    guard();
    if (res.status !== 200) this.throwPeerHttpError(res.status, res.body);

    const hasResult = Boolean(res.body.hasResult);
    let resultSummary: string | null = null;
    if (hasResult) {
      // Derive status summary strictly from full structured redacted JSON using the latest persisted union (#7432 ①②, #7466 ②).
      const fetched = await this.fetchAndRedactPeerResult(
        mesh,
        peer,
        remoteJobId,
        req.requesterTerminalId,
        peerSessionEpoch,
        resolveLatestActionRooms,
        guard,
      );
      guard();
      resultSummary = !fetched.withheld && fetched.redactedJson !== null ? fetched.redactedJson.slice(0, 240) : null;
    }
    if (TERMINAL_STATES.has(res.body.executionState as import("./types.js").EdgeExecutionState)) {
      const tracked = this.activePeerJobsByTerminal.get(req.requesterTerminalId);
      if (tracked) {
        tracked.delete(req.jobId);
        if (tracked.size === 0) this.activePeerJobsByTerminal.delete(req.requesterTerminalId);
      }
    }
    return {
      jobId: req.jobId,
      providerId: `node:${peer.id}`,
      executionState: res.body.executionState,
      deliveryState: res.body.deliveryState,
      cancelRequested: Boolean(res.body.cancelRequested),
      hasResult,
      resultSummary,
      errorCode: typeof res.body.errorCode === "string" ? res.body.errorCode : null,
      deadlineAt: res.body.deadlineAt ?? null,
    };
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  private requireEnabledDevice(deviceId: string) {
    const setting = this.store.ensureDeviceSetting(deviceId, { role: "phone" });
    if (!setting.edgeEnabled) {
      throw new EdgeError(403, "edge_disabled", "edge execution is not enabled for this device");
    }
    return setting;
  }

  private resolveResultPath(relPath: string): string | null {
    const base = basename(relPath);
    if (!base || base !== relPath || !/^[A-Za-z0-9_.-]+$/.test(base)) return null;
    const full = resolve(this.resultsDir, base);
    if (!full.startsWith(resolve(this.resultsDir) + "/")) return null;
    return full;
  }

  private writeResultFile(jobId: string, data: Record<string, unknown>): string {
    const safeName = `${jobId.replace(/[^A-Za-z0-9_-]/g, "_")}-${randomBytes(4).toString("hex")}.json`;
    const fullPath = join(this.resultsDir, safeName);
    const tmp = `${fullPath}.${process.pid}.tmp`;
    try {
      writeFileSync(tmp, `${JSON.stringify(data)}\n`, { mode: 0o600 });
      renameSync(tmp, fullPath);
    } catch (err) {
      try { rmSync(tmp, { force: true }); } catch { /* ignore */ }
      throw err;
    }
    return safeName;
  }

  private loadResultJson(relPath: string): Record<string, unknown> | null {
    const full = this.resolveResultPath(relPath);
    if (!full || !existsSync(full)) return null;
    try {
      return JSON.parse(readFileSync(full, "utf8")) as Record<string, unknown>;
    } catch {
      return null;
    }
  }

  private waitForJob(
    jobId: string,
    timeoutMs: number,
    waitThroughPending = false,
    signal?: AbortSignal,
    shouldAbort?: () => boolean,
  ): Promise<void> {
    if (signal?.aborted || shouldAbort?.()) return Promise.resolve();
    const isSettled = (): boolean => {
      if (this.stopped) return true;
      if (signal?.aborted) return true;
      if (shouldAbort?.()) return true;
      const cur = this.store.getJob(jobId);
      if (!cur) return true;
      if (TERMINAL_STATES.has(cur.executionState)) return true;
      if (!waitThroughPending && cur.executionState === "pending_approval") return true;
      return false;
    };
    if (isSettled()) return Promise.resolve();
    return new Promise((resolvePromise) => {
      let set = this.waiters.get(jobId);
      if (!set) { set = new Set(); this.waiters.set(jobId, set); }
      let done = false;
      const cleanup = () => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        signal?.removeEventListener("abort", cleanup);
        set?.delete(onWake);
        if (set && set.size === 0) this.waiters.delete(jobId);
        resolvePromise();
      };
      const onWake = () => {
        if (isSettled()) cleanup();
      };
      const timer = setTimeout(cleanup, timeoutMs);
      timer.unref();
      set.add(onWake);
      signal?.addEventListener("abort", cleanup, { once: true });
    });
  }

  private notifyJob(jobId: string): void {
    const set = this.waiters.get(jobId);
    if (!set) return;
    for (const fn of [...set]) fn();
  }
}
