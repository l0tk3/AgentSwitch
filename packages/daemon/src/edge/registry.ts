/** Unified EdgeProvider Registry & 4D Independent Health Tracker (§1.1, §1.3, #6638 ①). */

import {
  computeManifestHash,
  type ActiveJobSummary,
  type CapabilityManifest,
  type EdgeProvider,
  type ProviderHealth,
  type ProviderKind,
  type ProviderPlatform,
  type ProviderTransport,
  type TargetReachability,
} from "./types.js";

const DEFAULT_HEARTBEAT_TTL_MS = 45_000;

type RegisteredEntry = {
  providerId: string;
  kind: ProviderKind;
  platform: ProviderPlatform;
  name: string;
  transport: ProviderTransport;
  pairingEpoch: string;
  capabilities: readonly CapabilityManifest[];
  manifestHash: string;
  canAcceptNewJob: boolean;
  activeJobs: readonly ActiveJobSummary[];
  targetReachable: Record<string, TargetReachability>;
  networkEpoch: string | null;
  connectionEpoch: string | null;
  lastHeartbeatAt: number | null;
  online: boolean;
};

export class EdgeRegistry {
  private readonly providers = new Map<string, RegisteredEntry>();
  private readonly now: () => number;
  private readonly heartbeatTtlMs: number;

  constructor(opts: { readonly now?: () => number; readonly heartbeatTtlMs?: number } = {}) {
    this.now = opts.now ?? Date.now;
    this.heartbeatTtlMs = opts.heartbeatTtlMs ?? DEFAULT_HEARTBEAT_TTL_MS;
  }

  /** Register or refresh a provider (local PC, mobile device, or 1-hop node). */
  register(input: {
    readonly providerId: string;
    readonly kind: ProviderKind;
    readonly platform: ProviderPlatform;
    readonly name: string;
    readonly transport: ProviderTransport;
    readonly pairingEpoch: string;
    readonly capabilities: readonly CapabilityManifest[];
    readonly canAcceptNewJob: boolean;
    readonly activeJobs?: readonly ActiveJobSummary[];
    readonly networkEpoch?: string | null;
    readonly connectionEpoch?: string | null;
    readonly online?: boolean;
  }): EdgeProvider {
    const prev = this.providers.get(input.providerId);
    const samePairing = prev?.pairingEpoch === input.pairingEpoch;
    const manifestHash = computeManifestHash(input.capabilities);
    const nextConn = input.connectionEpoch !== undefined ? input.connectionEpoch : (samePairing ? prev?.connectionEpoch ?? null : null);
    const connChanged = nextConn !== prev?.connectionEpoch;
    const entry: RegisteredEntry = {
      providerId: input.providerId,
      kind: input.kind,
      platform: input.platform,
      name: input.name,
      transport: input.transport,
      pairingEpoch: input.pairingEpoch,
      capabilities: input.capabilities,
      manifestHash,
      canAcceptNewJob: input.canAcceptNewJob,
      activeJobs: input.activeJobs ?? [],
      targetReachable: samePairing ? { ...(prev?.targetReachable ?? {}) } : {},
      networkEpoch: input.networkEpoch !== undefined ? input.networkEpoch : (samePairing ? prev?.networkEpoch ?? null : null),
      connectionEpoch: nextConn,
      lastHeartbeatAt: input.transport === "inproc"
        ? this.now()
        : (samePairing && !connChanged ? prev?.lastHeartbeatAt ?? null : null),
      online: input.online ?? (input.transport === "inproc" || (samePairing && Boolean(prev?.online))),
    };
    this.providers.set(input.providerId, entry);
    return this.snapshot(entry);
  }

  /** Record an authenticated heartbeat round-trip bound to the CURRENT active `(providerId, pairingEpoch, connectionEpoch)`.
   *  Rejects stale, disconnected, or replaced connection epochs (#6638 ①). */
  recordHeartbeat(input: {
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly connectionEpoch: string;
    readonly canAcceptNewJob: boolean;
    readonly activeJobs?: readonly ActiveJobSummary[];
    readonly networkEpoch?: string | null;
    readonly now?: number;
  }): EdgeProvider | null {
    const entry = this.providers.get(input.providerId);
    if (!entry) return null;
    if (entry.pairingEpoch !== input.pairingEpoch) return null;
    if (!entry.online || !entry.connectionEpoch || entry.connectionEpoch !== input.connectionEpoch) return null;
    entry.lastHeartbeatAt = input.now ?? this.now();
    entry.canAcceptNewJob = input.canAcceptNewJob;
    if (input.activeJobs) entry.activeJobs = input.activeJobs;
    if (input.networkEpoch !== undefined) entry.networkEpoch = input.networkEpoch;
    return this.snapshot(entry);
  }

  /** Attach a new SSE connection epoch: clears `lastHeartbeatAt` so the replacement stream MUST prove its own round-trip (#6638 ①). */
  bindConnectionEpoch(providerId: string, pairingEpoch: string, connectionEpoch: string): boolean {
    const entry = this.providers.get(providerId);
    if (!entry || entry.pairingEpoch !== pairingEpoch) return false;
    entry.connectionEpoch = connectionEpoch;
    entry.lastHeartbeatAt = null;
    entry.online = true;
    return true;
  }

  /** True iff `connectionEpoch` is the currently active online stream epoch for `providerId`. */
  isActiveConnection(providerId: string, connectionEpoch: string): boolean {
    const entry = this.providers.get(providerId);
    return Boolean(entry && entry.online && entry.connectionEpoch === connectionEpoch);
  }

  /** Disconnect a stream matching `connectionEpoch`; invalidates its epoch and clears heartbeat so late heartbeats cannot revive it (#6638 ①). */
  disconnectConnectionEpoch(providerId: string, connectionEpoch: string): boolean {
    const entry = this.providers.get(providerId);
    if (!entry || entry.connectionEpoch !== connectionEpoch) return false;
    entry.online = false;
    entry.canAcceptNewJob = false;
    entry.connectionEpoch = null;
    entry.lastHeartbeatAt = null;
    return true;
  }

  /** Record target-scoped reachability for `(providerId, targetOrigin, networkEpoch)` (§1.3). */
  noteTargetReachability(
    providerId: string,
    targetOrigin: string,
    reach: TargetReachability,
  ): void {
    const entry = this.providers.get(providerId);
    if (!entry) return;
    entry.targetReachable[targetOrigin] = reach;
  }

  /** Invalidate cached target reachability when a device changes network epoch. */
  invalidateNetworkEpoch(providerId: string, newNetworkEpoch: string): void {
    const entry = this.providers.get(providerId);
    if (!entry) return;
    entry.networkEpoch = newNetworkEpoch;
    const now = this.now();
    for (const [origin, prev] of Object.entries(entry.targetReachable)) {
      if (prev.networkEpoch !== newNetworkEpoch) {
        entry.targetReachable[origin] = {
          status: "unverified",
          networkEpoch: newNetworkEpoch,
          checkedAt: now,
        };
      }
    }
  }

  remove(providerId: string): void {
    this.providers.delete(providerId);
  }

  get(providerId: string): EdgeProvider | null {
    const entry = this.providers.get(providerId);
    return entry ? this.snapshot(entry) : null;
  }

  list(filter: { readonly kind?: ProviderKind; readonly platform?: ProviderPlatform; readonly namespace?: string } = {}): EdgeProvider[] {
    const out: EdgeProvider[] = [];
    for (const entry of this.providers.values()) {
      if (filter.kind && entry.kind !== filter.kind) continue;
      if (filter.platform && entry.platform !== filter.platform) continue;
      const snap = this.snapshot(entry);
      if (filter.namespace) {
        const prefix = filter.namespace.endsWith(".") ? filter.namespace : `${filter.namespace}.`;
        const matched = snap.capabilities.filter((c) => c.id.startsWith(prefix));
        if (!matched.length) continue;
        out.push({ ...snap, capabilities: matched });
      } else {
        out.push(snap);
      }
    }
    return out.sort((a, b) => (a.providerId < b.providerId ? -1 : a.providerId > b.providerId ? 1 : 0));
  }

  private snapshot(entry: RegisteredEntry): EdgeProvider {
    const now = this.now();
    let backhaulReady: ProviderHealth["backhaulReady"];
    if (entry.transport === "inproc") {
      backhaulReady = "ready";
    } else if (!entry.online) {
      backhaulReady = "offline";
    } else if (entry.lastHeartbeatAt !== null && now - entry.lastHeartbeatAt <= this.heartbeatTtlMs) {
      backhaulReady = "ready";
    } else {
      backhaulReady = "unknown";
    }

    const availability: ProviderHealth = {
      backhaulReady,
      canAcceptNewJob: entry.transport === "inproc" ? true : (backhaulReady === "ready" && entry.canAcceptNewJob),
      activeJobs: [...entry.activeJobs],
      targetReachable: { ...entry.targetReachable },
      networkEpoch: entry.networkEpoch,
      lastHeartbeatAt: entry.lastHeartbeatAt,
      connectionEpoch: entry.connectionEpoch,
    };

    return {
      providerId: entry.providerId,
      kind: entry.kind,
      platform: entry.platform,
      name: entry.name,
      transport: entry.transport,
      pairingEpoch: entry.pairingEpoch,
      capabilities: [...entry.capabilities],
      manifestHash: entry.manifestHash,
      availability,
    };
  }
}
