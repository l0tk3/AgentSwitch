/** EdgeEngine: unified job orchestrator, local PC executor, protected result store, and mobile SSE event hub (§1–§5). */

import { randomBytes } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import type { PasswordBook } from "../vault/passwords.js";
import type { RedactionStore } from "../vault/words.js";
import {
  buildFrozenSnapshot,
  canonicalActionPathOf,
  evaluateEffectiveRisk,
  grantMatchesSnapshot,
  impactSummaryOf,
  validateGrantPolicy,
} from "./policy.js";
import { PC_CAPABILITIES, PcProvider, pcPlatform, resolveVaultCredentialMeta } from "./pcProvider.js";
import { EdgeRedactor } from "./redact.js";
import { EdgeRegistry } from "./registry.js";
import { parseStructuredTarget, type SsrfPolicyOptions } from "./ssrf.js";
import { deviceIdFromProvider, EdgeStore } from "./store.js";
import {
  computeRequestDigest,
  DEFAULT_EDGE_WAIT_SEC,
  DEFAULT_RESULT_TTL_MS,
  EdgeError,
  MAX_EDGE_RESULT_BYTES,
  MAX_EDGE_WAIT_SEC,
  TERMINAL_STATES,
  type CapabilityManifest,
  type EdgeGrantRow,
  type EdgeJobRow,
  type EdgeProvider,
  type ExecLease,
  type FrozenApprovalSnapshot,
  type PendingApprovalSummary,
  type ProviderKind,
  type ProviderPlatform,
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
  readonly capabilityId: string;
  readonly manifestHash: string;
  readonly effectiveRisk: RiskLevel;
  readonly method: string | null;
  readonly readOnlyUnverified: boolean;
  readonly targetOrigin: string | null;
  readonly targetIdentity: string | null;
  readonly canonicalActionPath: string;
  readonly impactSummary: string;
  readonly params: Record<string, unknown>;
  readonly paramsDigest: string;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly rooms: readonly string[];
  readonly timeoutMs: number;
};

type StreamListener = {
  readonly deviceId: string;
  readonly pairingEpoch: string;
  readonly connectionEpoch: string;
  readonly send: (event: string, data: unknown, id?: string) => void;
  readonly close: () => void;
};

export type EdgeInvokeRequest = {
  readonly requesterScope: string;
  readonly requesterTerminalId: string;
  readonly requesterSessionEpoch: string;
  readonly requesterRoomId?: string | null;
  readonly requesterHandle?: string | null;
  readonly rooms?: readonly string[];
  readonly providerId: string;
  readonly capabilityId: string;
  readonly target?: string | null;
  readonly params: Record<string, unknown>;
  readonly timeoutSec?: number;
  readonly idempotencyKey: string;
  readonly waitSec?: number;
};

export type EdgeEngineDeps = {
  readonly home: string;
  readonly dbPath?: string;
  readonly nodeName?: () => string;
  readonly ssrf?: SsrfPolicyOptions;
  readonly passwords?: PasswordBook | null;
  readonly redactionStore?: Pick<RedactionStore, "words"> | null;
  readonly now?: () => number;
  /** Default true; can be toggled to test 0↔1 MCP exposure changes. */
  readonly enabled?: boolean;
  readonly heartbeatTtlMs?: number;
  readonly onEnabledChanged?: () => void;
};

export class EdgeEngine {
  readonly store: EdgeStore;
  readonly registry: EdgeRegistry;
  private readonly pc: PcProvider;
  private readonly resultsDir: string;
  private readonly now: () => number;
  private readonly localPairingEpoch: string;
  private readonly pendingContexts = new Map<string, PendingJobContext>();
  private readonly waiters = new Map<string, Set<() => void>>();
  private readonly runningAborts = new Map<string, AbortController>();
  private readonly streams = new Set<StreamListener>();
  private sweepTimer: ReturnType<typeof setInterval> | null = null;
  private _enabled: boolean;

  constructor(private readonly deps: EdgeEngineDeps) {
    this.now = deps.now ?? Date.now;
    this._enabled = deps.enabled ?? true;
    this.localPairingEpoch = `local-${randomBytes(8).toString("hex")}`;

    const edgeDir = join(deps.home, "edge");
    this.resultsDir = join(edgeDir, "results");
    mkdirSync(this.resultsDir, { recursive: true, mode: 0o700 });
    try { chmodSync(edgeDir, 0o700); chmodSync(this.resultsDir, 0o700); } catch { /* ignore on special fs */ }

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
    });
  }

  get enabled(): boolean {
    return this._enabled;
  }

  setEnabled(on: boolean): void {
    if (this._enabled === on) return;
    this._enabled = on;
    this.deps.onEnabledChanged?.();
  }

  /** MUST run before HTTP/remote listeners accept traffic (#6621): expires unleased pre-restart jobs,
   *  moves leased jobs to `reconciling`, and registers the local PC provider. */
  start(): { readonly expiredCount: number; readonly reconcilingCount: number } {
    const recovered = this.store.startupRecover(this.now());
    this.registry.register({
      providerId: "local",
      kind: "local",
      platform: pcPlatform(),
      name: this.deps.nodeName?.() ?? "This PC",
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
    if (this.sweepTimer) { clearInterval(this.sweepTimer); this.sweepTimer = null; }
    for (const ac of this.runningAborts.values()) ac.abort();
    this.runningAborts.clear();
    for (const s of [...this.streams]) s.close();
    this.streams.clear();
    this.store.close();
  }

  /** Periodic maintenance: expire timed-out unleased jobs & sweep expired result files. */
  tick(now = this.now()): void {
    const expired = this.store.expireTimedOut(now);
    if (expired > 0) {
      // Wake any wait loops whose jobs expired
      for (const jobId of [...this.waiters.keys()]) {
        const j = this.store.getJob(jobId);
        if (!j || TERMINAL_STATES.has(j.executionState)) this.notifyJob(jobId);
      }
      // Remove expired pending contexts
      for (const jobId of [...this.pendingContexts.keys()]) {
        const j = this.store.getJob(jobId);
        if (!j || TERMINAL_STATES.has(j.executionState)) this.pendingContexts.delete(jobId);
      }
    }
    const stalePaths = this.store.takeExpiredResultPaths(now);
    for (const rel of stalePaths) {
      const safe = this.resolveResultPath(rel);
      if (safe) { try { rmSync(safe, { force: true }); } catch { /* ignore */ } }
    }
  }

  /** Disconnect and invalidate a device on revocation or unpairing (§2.1). */
  onDeviceRevoked(deviceId: string): void {
    this.store.revokeOrRotateDevice(deviceId, { disable: true });
    this.registry.remove(`device:${deviceId}`);
    for (const s of [...this.streams]) {
      if (s.deviceId === deviceId) {
        s.close();
        this.streams.delete(s);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Discovery
  // ---------------------------------------------------------------------------

  listProviders(filter?: { readonly kind?: ProviderKind; readonly platform?: ProviderPlatform; readonly namespace?: string }): EdgeProvider[] {
    return this.registry.list(filter);
  }

  describeCapability(providerId: string, capabilityId: string): { readonly provider: EdgeProvider; readonly capability: CapabilityManifest } {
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
    if (!this._enabled) throw new EdgeError(503, "edge_disabled", "Edge subsystem is disabled");
    if (!req.idempotencyKey || req.idempotencyKey.length > 128) {
      throw new EdgeError(400, "edge_bad_request", "idempotencyKey must be 1..128 chars");
    }

    const { provider, capability } = this.describeCapability(req.providerId, req.capabilityId);
    if (capability.runtimeAvailability.status === "unavailable") {
      throw new EdgeError(409, "edge_capability_unavailable", capability.runtimeAvailability.reason ?? "capability unavailable");
    }

    // Validate structured target origin if required or supplied (§2.3)
    let targetOrigin: string | null = null;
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

    const { effectiveRisk, method, readOnlyUnverified } = evaluateEffectiveRisk(capability, req.params);
    const canonicalActionPath = canonicalActionPathOf(capability, req.params);
    const credentialRef = typeof req.params.credentialRef === "string" && req.params.credentialRef.trim()
      ? req.params.credentialRef.trim()
      : "none";
    const targetIdentity = typeof req.params.expectedTlsIdentity === "string" && req.params.expectedTlsIdentity.trim()
      ? req.params.expectedTlsIdentity.trim()
      : null;

    let credentialVersion = "none";
    if (provider.kind === "local" && credentialRef !== "none") {
      const meta = resolveVaultCredentialMeta(this.deps.passwords, credentialRef, targetOrigin, req.rooms ?? []);
      credentialVersion = meta.version;
    } else if (credentialRef !== "none") {
      credentialVersion = typeof req.params.credentialVersion === "string" && req.params.credentialVersion.trim()
        ? req.params.credentialVersion.trim()
        : "pending_device";
    }

    // Plaintext HTTP cannot attach credentials (§2.2 #2)
    if (targetOrigin?.startsWith("http://") && credentialRef !== "none") {
      throw new EdgeError(403, "edge_denied", "plaintext http targets cannot use credentials");
    }

    const now = this.now();
    const timeoutSec = Math.min(Math.max(req.timeoutSec ?? capability.limits.maxTimeoutSec, 1), capability.limits.maxTimeoutSec);
    const timeoutMs = timeoutSec * 1000;
    const deadlineAt = now + Math.max(timeoutMs, 60_000);

    const requestDigest = computeRequestDigest({
      providerId: provider.providerId,
      capabilityId: capability.id,
      targetOrigin,
      params: req.params,
      credentialRef,
    });

    const impactSummary = impactSummaryOf(capability, effectiveRisk, targetOrigin, canonicalActionPath, credentialRef);
    const { snapshot, approvalDigest, paramsDigest } = buildFrozenSnapshot({
      requesterScope: req.requesterScope,
      pairingEpoch: provider.pairingEpoch,
      networkEpoch: null,
      providerId: provider.providerId,
      capabilityId: capability.id,
      manifestHash: provider.manifestHash,
      effectiveRisk,
      targetOrigin,
      targetIdentity,
      canonicalActionPath,
      params: req.params,
      credentialRef,
      credentialVersion,
      expiresAt: deadlineAt,
    });

    // Determine whether an existing active grant (or auto-approved local `observe`) authorizes immediate queuing
    let initialState: "pending_approval" | "queued" = "pending_approval";
    let initialApprovalDigest: string | null = null;

    if (capability.runtimeAvailability.status === "available") {
      if (provider.kind === "local" && effectiveRisk === "observe" && targetOrigin === null && credentialRef === "none") {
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
        }
      }
    }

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
      targetOrigin,
      executionState: initialState,
      deadlineAt,
      eventPayload: {
        capabilityId: capability.id,
        effectiveRisk,
        targetOrigin,
        canonicalActionPath,
        impactSummary,
        credentialRef,
        readOnlyUnverified,
      },
    });

    if (created) {
      this.pendingContexts.set(job.id, {
        jobId: job.id,
        requesterScope: req.requesterScope,
        providerId: provider.providerId,
        pairingEpoch: provider.pairingEpoch,
        capabilityId: capability.id,
        manifestHash: provider.manifestHash,
        effectiveRisk,
        method,
        readOnlyUnverified,
        targetOrigin,
        targetIdentity,
        canonicalActionPath,
        impactSummary,
        params: { ...req.params },
        paramsDigest,
        credentialRef,
        credentialVersion,
        rooms: req.rooms ?? [],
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
    if (waitSec > 0 && job.executionState !== "pending_approval" && !TERMINAL_STATES.has(job.executionState)) {
      await this.waitForJob(job.id, waitSec * 1000);
    }

    const latest = this.store.getJob(job.id) ?? job;
    if (latest.executionState === "succeeded" && latest.resultPath) {
      const data = this.loadResultJson(latest.resultPath);
      if (data) return { job: latest, result: data };
    }
    const hint = latest.executionState === "pending_approval"
      ? (provider.kind === "local"
          ? "Awaiting local owner approval (Mac approval card or `agentswitch edge approve <jobId>`). Poll with edge_job."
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
      // Only local-node jobs are approved on this node's admin surface (mobile jobs are approved on the phone itself)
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
        ...(ctx.readOnlyUnverified ? { readOnlyUnverified: true } : {}),
      });
    }
    return out;
  }

  async adminDecide(jobId: string, input: {
    readonly decision: "approve" | "deny";
    readonly grantTtlSec?: number;
    readonly targetIdentity?: string | null;
    readonly actor?: string;
  }): Promise<{ readonly job: EdgeJobRow; readonly grant?: EdgeGrantRow }> {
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
      expiresAt: job.deadlineAt,
    });

    let grant: EdgeGrantRow | undefined;
    if (input.grantTtlSec && input.grantTtlSec > 0) {
      const ttlMs = validateGrantPolicy({
        effectiveRisk: ctx.effectiveRisk,
        targetOrigin: ctx.targetOrigin,
        targetIdentity: effectiveTargetIdentity,
        credentialRef: ctx.credentialRef,
        ttlMs: input.grantTtlSec * 1000,
      });
      grant = this.store.createGrant({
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
        paramsScopeDigest: null,
        credentialRef: snapshot.credentialRef,
        credentialVersion: snapshot.credentialVersion,
        expiresAt: now + ttlMs,
      });
    }

    if (effectiveTargetIdentity !== ctx.targetIdentity) {
      this.pendingContexts.set(jobId, { ...ctx, targetIdentity: effectiveTargetIdentity });
    }

    const queued = this.store.approveToQueued(jobId, {
      approvalDigest,
      pairingEpoch: job.pairingEpoch,
      actor,
      now,
    });
    if (!queued) throw new EdgeError(409, "edge_expired", "job could not be approved (expired, canceled, or stale)");
    void this.dispatchLocalJob(queued);
    return { job: queued, ...(grant ? { grant } : {}) };
  }

  private async dispatchLocalJob(job: EdgeJobRow): Promise<void> {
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

    const ac = new AbortController();
    this.runningAborts.set(job.id, ac);
    this.store.markRunning(job.id, {
      dispatchEpoch: claimed.lease.dispatchEpoch,
      pairingEpoch: claimed.lease.pairingEpoch,
      step: "executing",
      now: this.now(),
    });

    try {
      const output = await this.pc.execute({
        capabilityId: ctx.capabilityId,
        targetOrigin: ctx.targetOrigin,
        targetIdentity: ctx.targetIdentity,
        params: ctx.params,
        credentialRef: ctx.credentialRef,
        expectedCredentialVersion: ctx.credentialVersion,
        rooms: ctx.rooms,
        timeoutMs: ctx.timeoutMs,
        signal: ac.signal,
      });

      const relPath = this.writeResultFile(job.id, output);
      const summary = JSON.stringify(output).slice(0, 240);
      this.store.completeTerminal(job.id, {
        state: "succeeded",
        dispatchEpoch: claimed.lease.dispatchEpoch,
        pairingEpoch: claimed.lease.pairingEpoch,
        providerId: "local",
        resultPath: relPath,
        resultExpiresAt: this.now() + DEFAULT_RESULT_TTL_MS,
        resultSummary: summary,
        actor: "local-provider",
      });
    } catch (err) {
      const canceled = ac.signal.aborted || this.store.getJob(job.id)?.cancelRequestedAt !== null;
      const code = err instanceof EdgeError ? err.code : "edge_internal_error";
      this.store.completeTerminal(job.id, {
        state: canceled ? "canceled" : "failed",
        dispatchEpoch: claimed.lease.dispatchEpoch,
        pairingEpoch: claimed.lease.pairingEpoch,
        providerId: "local",
        errorCode: code,
        actor: "local-provider",
      });
    } finally {
      this.runningAborts.delete(job.id);
      this.pendingContexts.delete(job.id);
      this.notifyJob(job.id);
    }
  }

  // ---------------------------------------------------------------------------
  // Mobile Reverse-SSE Provider Endpoints (§1.1, §2.1)
  // ---------------------------------------------------------------------------

  registerMobileProvider(input: {
    readonly deviceId: string;
    readonly deviceName: string;
    readonly platform: "ios" | "android";
    readonly capabilities: readonly CapabilityManifest[];
    readonly canAcceptNewJob: boolean;
    readonly activeJobs?: readonly { readonly jobId: string; readonly resumable: boolean }[];
    readonly networkEpoch?: string | null;
  }): EdgeProvider {
    const setting = this.requireEnabledDevice(input.deviceId);
    // Reject plugin/pc namespace spoofing from mobile clients (§1.2)
    for (const c of input.capabilities) {
      if (!c.id.startsWith("mobile.")) {
        throw new EdgeError(400, "edge_bad_request", `mobile provider may only declare mobile.* capabilities (got ${c.id})`);
      }
    }
    if (input.networkEpoch) {
      this.store.revokeGrantsByNetworkChange(`device:${input.deviceId}`, input.networkEpoch);
      this.registry.invalidateNetworkEpoch(`device:${input.deviceId}`, input.networkEpoch);
    }
    return this.registry.register({
      providerId: `device:${input.deviceId}`,
      kind: "mobile",
      platform: input.platform,
      name: input.deviceName,
      transport: "reverse_sse",
      pairingEpoch: setting.pairingEpoch,
      capabilities: input.capabilities,
      canAcceptNewJob: input.canAcceptNewJob,
      ...(input.activeJobs ? { activeJobs: input.activeJobs } : {}),
      online: true,
    });
  }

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
    if (input.networkEpoch) {
      this.store.revokeGrantsByNetworkChange(`device:${input.deviceId}`, input.networkEpoch);
      this.registry.invalidateNetworkEpoch(`device:${input.deviceId}`, input.networkEpoch);
    }
    const updated = this.registry.recordHeartbeat({
      providerId: `device:${input.deviceId}`,
      pairingEpoch: input.pairingEpoch,
      connectionEpoch: input.connectionEpoch,
      canAcceptNewJob: input.canAcceptNewJob,
      ...(input.activeJobs ? { activeJobs: input.activeJobs } : {}),
      now: this.now(),
    });
    if (!updated) throw new EdgeError(409, "edge_stale_epoch", "provider not registered or stale connectionEpoch");
    return updated;
  }

  /** Atomic same-snapshot `{ snapshot: true, cursor: S, pairingEpoch, jobs }` for `GET /edge/jobs/pending`. */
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
        ...(ctx ? {
          effectiveRisk: ctx.effectiveRisk,
          method: ctx.method,
          canonicalActionPath: ctx.canonicalActionPath,
          impactSummary: ctx.impactSummary,
          credentialRef: ctx.credentialRef,
          credentialVersion: ctx.credentialVersion,
          paramsDigest: ctx.paramsDigest,
          readOnlyUnverified: ctx.readOnlyUnverified,
          params: ctx.params,
        } : {}),
      };
    });
    return { snapshot: true, cursor: snap.cursor, pairingEpoch: setting.pairingEpoch, jobs };
  }

  /** Attach an authenticated mobile SSE stream starting strictly after cursor `S` (§1.1 #1–#2). */
  attachDeviceStream(input: {
    readonly deviceId: string;
    readonly afterSeq: number;
    readonly send: (event: string, data: unknown, id?: string) => void;
    readonly close: () => void;
  }): { readonly connectionEpoch: string; readonly pairingEpoch: string; readonly detach: () => void } {
    const setting = this.requireEnabledDevice(input.deviceId);
    const providerId = `device:${input.deviceId}`;
    const connectionEpoch = `conn-${randomBytes(8).toString("hex")}`;

    // Close any older stream for this device before binding the new connection epoch
    for (const prev of [...this.streams]) {
      if (prev.deviceId === input.deviceId) {
        prev.close();
        this.streams.delete(prev);
      }
    }
    this.registry.bindConnectionEpoch(providerId, setting.pairingEpoch, connectionEpoch);

    const listener: StreamListener = {
      deviceId: input.deviceId,
      pairingEpoch: setting.pairingEpoch,
      connectionEpoch,
      send: input.send,
      close: input.close,
    };
    this.streams.add(listener);

    // Emit initial authenticated heartbeat challenge with `(pairingEpoch, connectionEpoch)`
    input.send("heartbeat", {
      deviceId: input.deviceId,
      pairingEpoch: setting.pairingEpoch,
      connectionEpoch,
      ts: this.now(),
    });

    // Replay events strictly after cursor `S` or signal `gap` for full reconciliation
    const replay = this.store.listEventsAfter(input.deviceId, setting.pairingEpoch, input.afterSeq);
    if (replay.gap) {
      input.send("gap", { cursor: replay.cursor, pairingEpoch: setting.pairingEpoch, requireFullReconcile: true });
    } else {
      for (const ev of replay.events) {
        input.send(ev.eventType, ev, String(ev.seq));
      }
    }

    return {
      connectionEpoch,
      pairingEpoch: setting.pairingEpoch,
      detach: () => {
        this.streams.delete(listener);
        this.registry.disconnectConnectionEpoch(providerId, connectionEpoch);
        // Move any running jobs on this device into `reconciling` on stream drop (never falsely `interrupted`)
        const active = this.store.listJobs({ providerId, states: ["accepted", "running"] });
        for (const j of active) {
          this.store.markReconciling(j.id, { dispatchEpoch: j.dispatchEpoch, now: this.now() });
        }
      },
    };
  }

  private pushDeviceEvents(deviceId: string, pairingEpoch: string): void {
    const active = [...this.streams].filter((s) => s.deviceId === deviceId && s.pairingEpoch === pairingEpoch);
    if (!active.length) return;
    const latest = this.store.listEventsAfter(deviceId, pairingEpoch, Math.max(0, (this.store.getDeviceSetting(deviceId)?.eventSeq ?? 1) - 1));
    for (const ev of latest.events) {
      for (const s of active) s.send(ev.eventType, ev, String(ev.seq));
    }
  }

  mobileNoticeAck(deviceId: string, jobId: string): EdgeJobRow {
    const setting = this.requireEnabledDevice(deviceId);
    const updated = this.store.markNoticeAcked(jobId, `device:${deviceId}`, setting.pairingEpoch);
    if (!updated) throw new EdgeError(404, "edge_not_found");
    return updated;
  }

  /** Mobile foreground approval submission: verifies frozen snapshot & atomically issues one-time `ExecLease`. */
  mobileApproval(deviceId: string, jobId: string, input: {
    readonly decision: "approve" | "deny";
    readonly snapshot?: PartialApprovalSnapshot;
    readonly grantTtlSec?: number;
  }): { readonly job: EdgeJobRow; readonly lease?: ExecLease; readonly grant?: EdgeGrantRow } {
    const setting = this.requireEnabledDevice(deviceId);
    const providerId = `device:${deviceId}`;
    const job = this.store.getJob(jobId);
    if (!job || job.providerId !== providerId) throw new EdgeError(404, "edge_not_found");
    if (job.pairingEpoch !== setting.pairingEpoch) throw new EdgeError(409, "edge_stale_epoch");

    if (input.decision === "deny") {
      const denied = this.store.denyPending(jobId, {
        providerId,
        pairingEpoch: setting.pairingEpoch,
        actor: providerId,
      });
      if (!denied) throw new EdgeError(409, "edge_expired");
      this.pendingContexts.delete(jobId);
      this.notifyJob(jobId);
      return { job: denied };
    }

    const ctx = this.pendingContexts.get(jobId);
    if (!ctx) throw new EdgeError(409, "edge_expired");

    const s = input.snapshot ?? {};
    // Verify client did not tamper with immutable server-side snapshot fields
    if (s.requesterScope && s.requesterScope !== ctx.requesterScope) throw new EdgeError(409, "edge_conflict");
    if (s.providerId && s.providerId !== providerId) throw new EdgeError(409, "edge_conflict");
    if (s.pairingEpoch && s.pairingEpoch !== setting.pairingEpoch) throw new EdgeError(409, "edge_stale_epoch");
    if (s.capabilityId && s.capabilityId !== ctx.capabilityId) throw new EdgeError(409, "edge_conflict");
    if (s.manifestHash && s.manifestHash !== ctx.manifestHash) throw new EdgeError(409, "edge_conflict");
    if (s.paramsDigest && s.paramsDigest !== ctx.paramsDigest) throw new EdgeError(409, "edge_conflict");
    if (s.targetOrigin !== undefined && s.targetOrigin !== ctx.targetOrigin) throw new EdgeError(409, "edge_conflict");

    const now = this.now();
    const networkEpoch = s.networkEpoch ?? null;
    const targetIdentity = s.targetIdentity ?? ctx.targetIdentity;
    const credentialRef = s.credentialRef ?? ctx.credentialRef;
    const credentialVersion = s.credentialVersion ?? ctx.credentialVersion;
    const effectiveExpiresAt = Math.min(job.deadlineAt, s.expiresAt ?? job.deadlineAt);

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

    let grant: EdgeGrantRow | undefined;
    let grantExpiresAt = job.deadlineAt;
    if (input.grantTtlSec && input.grantTtlSec > 0) {
      const ttlMs = validateGrantPolicy({
        effectiveRisk: ctx.effectiveRisk,
        targetOrigin: ctx.targetOrigin,
        targetIdentity,
        credentialRef,
        ttlMs: input.grantTtlSec * 1000,
      });
      grantExpiresAt = now + ttlMs;
      grant = this.store.createGrant({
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
        paramsScopeDigest: null,
        credentialRef: snapshot.credentialRef,
        credentialVersion: snapshot.credentialVersion,
        expiresAt: grantExpiresAt,
      });
    }

    const issued = this.store.approveAndIssueLease(jobId, {
      providerId,
      pairingEpoch: setting.pairingEpoch,
      approvalDigest,
      grantExpiresAt: Math.min(effectiveExpiresAt, grantExpiresAt),
      actor: providerId,
      now,
    });
    if (!issued) throw new EdgeError(409, "edge_expired");
    this.notifyJob(jobId);
    return { job: issued.job, lease: issued.lease, ...(grant ? { grant } : {}) };
  }

  /** Mobile claim for a pre-approved `queued` job: returns one-time `ExecLease` (atomic `[1, 0]`). */
  mobileClaimQueued(deviceId: string, jobId: string, dispatchEpoch: number): { readonly job: EdgeJobRow; readonly lease: ExecLease } {
    const setting = this.requireEnabledDevice(deviceId);
    const job = this.store.getJob(jobId);
    if (!job || job.providerId !== `device:${deviceId}`) throw new EdgeError(404, "edge_not_found");
    const claimed = this.store.claimQueued(jobId, {
      dispatchEpoch,
      pairingEpoch: setting.pairingEpoch,
      now: this.now(),
    });
    if (!claimed) throw new EdgeError(409, "edge_expired");
    this.notifyJob(jobId);
    return claimed;
  }

  mobileProgress(deviceId: string, jobId: string, input: {
    readonly dispatchEpoch: number;
    readonly step: string;
  }): EdgeJobRow {
    const setting = this.requireEnabledDevice(deviceId);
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

  /** Mobile terminal result submission (defense-in-depth `EdgeRedactor`, allows late post-deadline evidence, idempotent ACK). */
  mobileResult(deviceId: string, jobId: string, input: {
    readonly dispatchEpoch: number;
    readonly state: "succeeded" | "failed" | "canceled" | "interrupted" | "unknown";
    readonly result?: Record<string, unknown>;
    readonly errorCode?: string | null;
    readonly targetReachable?: { readonly origin: string; readonly status: "reachable" | "unreachable"; readonly networkEpoch: string | null };
  }): { readonly deliveryAcked: true; readonly alreadyTerminal: boolean; readonly job: EdgeJobRow } {
    const setting = this.requireEnabledDevice(deviceId);
    const providerId = `device:${deviceId}`;
    const existing = this.store.getJob(jobId);
    if (!existing || existing.providerId !== providerId) throw new EdgeError(404, "edge_not_found");
    if (TERMINAL_STATES.has(existing.executionState)) {
      return { deliveryAcked: true, alreadyTerminal: true, job: existing };
    }
    if (existing.pairingEpoch !== setting.pairingEpoch || existing.dispatchEpoch !== input.dispatchEpoch) {
      throw new EdgeError(409, "edge_stale_epoch");
    }

    let finalState = input.state;
    let finalErrorCode = input.errorCode ?? null;
    let resultPath: string | null = null;
    let resultSummary: string | null = null;

    if (input.state === "succeeded" && input.result !== undefined) {
      const ctx = this.pendingContexts.get(jobId);
      const redactor = new EdgeRedactor({
        store: this.deps.redactionStore ?? null,
        rooms: ctx?.rooms ?? [],
        maxBytes: MAX_EDGE_RESULT_BYTES,
      });
      const scrubbed = redactor.redactUnknown(input.result);
      if (!scrubbed.ok) {
        finalState = "failed";
        finalErrorCode = "edge_withheld";
      } else {
        resultPath = this.writeResultFile(jobId, scrubbed.value as Record<string, unknown>);
        resultSummary = JSON.stringify(scrubbed.value).slice(0, 240);
      }
    }

    if (input.targetReachable) {
      this.registry.noteTargetReachability(providerId, input.targetReachable.origin, {
        status: input.targetReachable.status,
        networkEpoch: input.targetReachable.networkEpoch,
        checkedAt: this.now(),
      });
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
    if (!done.job) throw new EdgeError(404, "edge_not_found");
    if (!done.applied && !done.alreadyTerminal) throw new EdgeError(409, "edge_stale_epoch");
    this.pendingContexts.delete(jobId);
    this.notifyJob(jobId);
    return { deliveryAcked: true, alreadyTerminal: done.alreadyTerminal, job: done.job };
  }

  // ---------------------------------------------------------------------------
  // Job Inspection, Paginated Result Read & Cancellation (`edge_job` + Mesh)
  // ---------------------------------------------------------------------------

  getJobForScope(jobId: string, requesterScope: string | null): EdgeJobRow {
    const job = this.store.getJob(jobId);
    if (!job) throw new EdgeError(404, "edge_not_found", "job not found");
    if (requesterScope !== null && job.requesterScope !== requesterScope) {
      throw new EdgeError(403, "edge_forbidden", "job belongs to another requester scope");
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
    const maxBytes = Math.min(Math.max(Math.floor(opts.maxBytes ?? 65_536), 256), MAX_EDGE_RESULT_BYTES);
    const slice = raw.subarray(start, start + maxBytes);
    const nextCursor = start + slice.byteLength < raw.byteLength ? start + slice.byteLength : null;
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
  // Internal helpers
  // ---------------------------------------------------------------------------

  private requireEnabledDevice(deviceId: string) {
    const setting = this.store.getDeviceSetting(deviceId);
    if (!setting || !setting.edgeEnabled) {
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
    const safeName = `${jobId.replace(/[^A-Za-z0-9_-]/g, "_")}.json`;
    const fullPath = join(this.resultsDir, safeName);
    const tmp = `${fullPath}.${process.pid}.tmp`;
    writeFileSync(tmp, `${JSON.stringify(data)}\n`, { mode: 0o600 });
    renameSync(tmp, fullPath);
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

  private waitForJob(jobId: string, timeoutMs: number): Promise<void> {
    const cur = this.store.getJob(jobId);
    if (!cur || TERMINAL_STATES.has(cur.executionState) || cur.executionState === "pending_approval") {
      return Promise.resolve();
    }
    return new Promise((resolvePromise) => {
      let set = this.waiters.get(jobId);
      if (!set) { set = new Set(); this.waiters.set(jobId, set); }
      const onDone = () => {
        clearTimeout(timer);
        set?.delete(onDone);
        if (set && set.size === 0) this.waiters.delete(jobId);
        resolvePromise();
      };
      const timer = setTimeout(onDone, timeoutMs);
      timer.unref();
      set.add(onDone);
    });
  }

  private notifyJob(jobId: string): void {
    const set = this.waiters.get(jobId);
    if (!set) return;
    for (const fn of [...set]) fn();
  }
}
