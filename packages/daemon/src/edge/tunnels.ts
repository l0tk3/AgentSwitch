/** Edge v1b Reverse Jump-Host L4 TCP Tunnel Manager (`wss://` Multiplexer + Zero-Port Zero-Credential Local Stream Relay).
 *
 *  Strictly implements Edge-v1b-Contract-7846.md (Rev 5):
 *  - Explicit foreground phone confirmation (default OFF; deny/timeout/lock/background never activates; Stop never auto-reopens).
 *  - ZERO extra listening TCP ports on Mac, ZERO SOCKS5 credentials, ZERO plaintext secret-fetch endpoints.
 *  - Strictly in-memory tunnel state & single-use `attachToken` (NEVER persisted to SQLite/disk -> 0 restored tunnels on cold start).
 *  - Hardware sleep-inclusive monotonic clock (`CLOCK_MONOTONIC_RAW` on macOS libuv>=1.45, `/proc/uptime` `CLOCK_BOOTTIME` on Linux;
 *    unsupported OS or unreadable/backwards clock fails closed immediately).
 *  - Synchronous inline `assertFresh()` at the top of EVERY callback/entry point BEFORE timers fire and BEFORE updating activity/pong.
 *  - Full ownership & revocation invariance across ALL non-terminal states (`pending_approval`, `accepted`, `opening`, `active`, `closing`).
 */

import { randomBytes, timingSafeEqual } from "node:crypto";
import { readFileSync } from "node:fs";
import type { IncomingMessage } from "node:http";
import net from "node:net";
import type { Duplex } from "node:stream";
import { classifyIp, hasAmbiguousIpSpelling, normalizeIp } from "./ssrf.js";
import { EdgeError, type EdgeErrorCode } from "./types.js";
import {
  INITIAL_STREAM_WINDOW,
  isValidSecWebSocketKey,
  MAX_DATA_FRAME_BYTES,
  MAX_STREAM_WINDOW,
  MUX_TYPE,
  RST_REASON,
  WINDOW_BATCH_THRESHOLD,
  writeUpgradeError,
  WsMuxSession,
  type MuxFrame,
  type RstReason,
} from "./wsMux.js";

export type TunnelState =
  | "pending_approval"
  | "accepted"
  | "opening"
  | "active"
  | "closing"
  | "closed";

export const NON_TERMINAL_TUNNEL_STATES: ReadonlySet<TunnelState> = new Set([
  "pending_approval",
  "accepted",
  "opening",
  "active",
  "closing",
]);

export type TunnelHostType = "ipv4" | "ipv6" | "domain";

export type TunnelBootClock = {
  /** False on platforms without a verified sleep-inclusive hardware monotonic clock -> fail-closed `edge_unsupported`. */
  readonly supported: boolean;
  /** Hardware sleep-inclusive monotonic milliseconds (must NEVER freeze during sleep or jump backwards). */
  readonly bootMonoMs: () => number;
  /** Wall-clock milliseconds ONLY for display timestamps (`expiresAt` hint) & audit rows (NEVER authoritative for deadlines). */
  readonly wallMs: () => number;
};

export function parseLibuvVersion(raw: string | undefined): readonly [number, number] | null {
  if (!raw) return null;
  const m = /^(\d+)\.(\d+)/.exec(raw.trim());
  if (!m) return null;
  return [Number(m[1]), Number(m[2])];
}

function readLinuxBootTimeMs(): number {
  try {
    const raw = readFileSync("/proc/uptime", "utf8").trim();
    const first = raw.split(/\s+/)[0];
    if (!first) return Number.NaN;
    const secs = Number(first);
    return Number.isFinite(secs) && secs >= 0 ? secs * 1000 : Number.NaN;
  } catch {
    return Number.NaN;
  }
}

export function createDefaultTunnelBootClock(opts?: {
  readonly platform?: NodeJS.Platform;
  readonly uvVersion?: string;
}): TunnelBootClock {
  const platform = opts?.platform ?? process.platform;
  const uv = opts?.uvVersion ?? process.versions.uv;
  if (platform === "darwin") {
    const parsed = parseLibuvVersion(uv);
    // libuv >= 1.45 on Darwin uses `clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)` (sleep-inclusive & NTP-immune; #7919/#7920).
    const ok = parsed !== null && (parsed[0] > 1 || (parsed[0] === 1 && parsed[1] >= 45));
    return {
      supported: ok,
      bootMonoMs: () => Number(process.hrtime.bigint()) / 1_000_000,
      wallMs: Date.now,
    };
  }
  if (platform === "linux") {
    const probe = readLinuxBootTimeMs();
    return {
      supported: Number.isFinite(probe),
      bootMonoMs: readLinuxBootTimeMs,
      wallMs: Date.now,
    };
  }
  return {
    supported: false,
    bootMonoMs: () => Number.NaN,
    wallMs: Date.now,
  };
}

export const TUNNEL_EGRESS_MODES = ["lan_only", "public_only", "lan_and_public"] as const;
export type TunnelEgressMode = (typeof TUNNEL_EGRESS_MODES)[number];

export type TunnelPublicInfo = {
  readonly tunnelId: string;
  readonly providerId: string;
  readonly state: TunnelState;
  readonly egressMode: TunnelEgressMode;
  readonly allowedSubnet: string | null;
  readonly networkEpoch: string | null;
  readonly expiresAt: number;
  readonly idleTimeoutSec: number;
  readonly activeStreams: number;
  readonly bytesIn: number;
  readonly bytesOut: number;
  readonly closeReason: string | null;
  readonly hint?: string;
};

export type TunnelAdminInfo = TunnelPublicInfo & {
  readonly deviceId: string;
  readonly ownerTerminalId: string;
  readonly requesterLabel: string;
  readonly createdAt: number;
};

export type TunnelVerifiedTerminal = {
  readonly terminalId: string;
  readonly sessionEpoch: string;
  readonly generation: string;
};

export type TunnelEngineBridge = {
  readonly enabled: boolean;
  currentEnableEpoch(): number;
  deviceDisableEpochOf(deviceId: string): number;
  getMobileProvider(deviceId: string): {
    readonly providerId: string;
    readonly pairingEpoch: string;
    readonly networkEpoch: string | null;
    readonly online: boolean;
    readonly edgeEnabled: boolean;
    readonly revoked: boolean;
  } | null;
  sendEphemeralDeviceEvent(
    deviceId: string,
    pairingEpoch: string,
    eventType: string,
    payload: Record<string, unknown>,
  ): boolean;
  recordAudit(entry: {
    readonly ts: number;
    readonly tunnelId: string;
    readonly actor: string;
    readonly event: string;
    readonly providerId: string;
    readonly allowedSubnet: string | null;
    readonly reason: string | null;
  }): void;
};

export type EdgeTunnelManagerDeps = {
  readonly engine: TunnelEngineBridge;
  readonly nodeName: () => string;
  readonly isTerminalAlive: (terminalId: string, expectedSessionEpoch: string) => boolean;
  readonly verifyTerminalHook?: (terminalId: string, token: string) => TunnelVerifiedTerminal | null;
  readonly authenticateRemotePhone?: (authHeader: string | undefined) => {
    readonly deviceId: string;
    readonly role: "phone";
  } | null;
  readonly clock?: TunnelBootClock;
  /** Injectable timers/limits for deterministic tests. */
  readonly limits?: {
    readonly approvalTimeoutMs?: number;
    readonly attachTimeoutMs?: number;
    readonly pingIntervalMs?: number;
    readonly pongDeadlineMs?: number;
    readonly localHandshakeTimeoutMs?: number;
    readonly localOpenTimeoutMs?: number;
    readonly sweepIntervalMs?: number;
    readonly minTtlSec?: number;
    readonly minIdleSec?: number;
  };
};

type ActiveStream = {
  readonly streamId: number;
  readonly localSocket: Duplex;
  readonly host: string;
  readonly port: number;
  readonly hostType: TunnelHostType;
  opened: boolean;
  abortedBeforeOpen: boolean;
  openTimer: ReturnType<typeof setTimeout> | null;
  pendingHead: Buffer;
  outboundQueue: Buffer[];
  outboundQueuedBytes: number;
  sendWindow: number;
  recvWindow: number;
  unackedRecvBytes: number;
  pendingDrainBytes: number;
  drainListenerAttached: boolean;
  localFinSent: boolean;
  remoteFinReceived: boolean;
  closed: boolean;
  detachPreOpen: (() => void) | null;
  readonly onOpenOk: (connectedIp: string, connectedPort: number) => void;
  readonly onOpenErr: (code: string) => void;
};

type TunnelRecord = {
  readonly id: string;
  readonly deviceId: string;
  readonly providerId: string;
  readonly ownerTerminalId: string;
  readonly ownerSessionEpoch: string;
  readonly enableEpoch: number;
  readonly devicePairingEpoch: string;
  readonly deviceDisableEpoch: number;
  readonly requesterName: string;
  readonly requesterLabel: string;
  readonly dnsServer: string | null;
  readonly ttlMs: number;
  readonly idleTimeoutMs: number;
  readonly approvalTimeoutMs: number;
  readonly attachTimeoutMs: number;
  readonly pongDeadlineMs: number;
  readonly createdAtWall: number;
  readonly createdBootMs: number;
  stateChangedBootMs: number;
  activatedBootMs: number | null;
  lastBootObservedMs: number;
  lastActivityBootMs: number;
  lastPongBootMs: number;
  expiresAtWall: number;
  state: TunnelState;
  egressMode: TunnelEgressMode;
  networkEpoch: string | null;
  allowedSubnet: string | null;
  attachToken: string | null;
  wsMux: WsMuxSession | null;
  pingTimer: ReturnType<typeof setInterval> | null;
  pingNonce: bigint;
  nextStreamId: number;
  readonly streams: Map<number, ActiveStream>;
  readonly localSockets: Set<Duplex>;
  readonly waiters: Set<() => void>;
  bytesIn: number;
  bytesOut: number;
  closeReason: string | null;
  closeErrorCode: EdgeErrorCode | null;
};

type ClosedSummary = {
  readonly tunnelId: string;
  readonly deviceId: string;
  readonly providerId: string;
  readonly ownerTerminalId: string;
  readonly ownerSessionEpoch: string;
  readonly enableEpoch: number;
  readonly deviceDisableEpoch: number;
  readonly egressMode: TunnelEgressMode;
  readonly allowedSubnet: string | null;
  readonly networkEpoch: string | null;
  readonly expiresAt: number;
  readonly idleTimeoutSec: number;
  readonly bytesIn: number;
  readonly bytesOut: number;
  readonly closeReason: string;
};

export const MAX_TUNNELS_PER_TERMINAL_DEVICE = 1;
export const MAX_TUNNELS_PER_DEVICE = 2;
export const MAX_STREAMS_PER_TUNNEL = 16;
export const MAX_PENDING_LOCAL_UPGRADES = 32;
export const MAX_LOCAL_HEAD_BYTES = 65_536;
export const DEFAULT_TUNNEL_TTL_SEC = 300;
export const MIN_TUNNEL_TTL_SEC = 60;
export const MAX_TUNNEL_TTL_SEC = 900;
export const DEFAULT_TUNNEL_IDLE_SEC = 180;
export const MIN_TUNNEL_IDLE_SEC = 30;
export const MAX_TUNNEL_IDLE_SEC = 600;
export const DEFAULT_TUNNEL_WAIT_SEC = 20;
export const MAX_TUNNEL_WAIT_SEC = 25;
export const DEFAULT_APPROVAL_TIMEOUT_MS = 30_000;
export const DEFAULT_ATTACH_TIMEOUT_MS = 10_000;
export const DEFAULT_PING_INTERVAL_MS = 10_000;
export const DEFAULT_PONG_DEADLINE_MS = 25_000;
export const DEFAULT_LOCAL_HANDSHAKE_TIMEOUT_MS = 5_000;
export const DEFAULT_LOCAL_OPEN_TIMEOUT_MS = 10_000;
export const DEFAULT_SWEEP_INTERVAL_MS = 1_000;

const MAX_CLOSED_SUMMARIES = 64;
const MAX_OUTBOUND_QUEUE_BYTES = 262_144;
const STRICT_PORT_RE = /^[1-9]\d{0,4}$/;
const DNS_LABEL_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
const NUMERIC_OR_HEX_LABEL_RE = /^(?:\d+|0x[0-9a-f]+)$/i;
const FORBIDDEN_HOST_CHARS_RE = /[\s\p{Cc}/?#@\\%]/u;
const IPV4_MAPPED_V6_RE = /^::ffff:/i;
const SUBNET_RE = /^[0-9a-fA-F:.]{3,45}\/\d{1,3}$/;
const CONTROL_CHARS_RE = /[\p{Cc}\p{Cf}]+/gu;

function equalSecret(a: string, b: string): boolean {
  const x = Buffer.from(a, "utf8");
  const y = Buffer.from(b, "utf8");
  return x.length === y.length && timingSafeEqual(x, y);
}

function isLoopbackRemote(address: string | undefined): boolean {
  if (!address) return false;
  const a = address.trim().toLowerCase();
  return a === "127.0.0.1" || a === "::1" || a === "::ffff:127.0.0.1";
}

function cleanLabel(raw: string, maxLen: number): string {
  const cleaned = raw.replace(CONTROL_CHARS_RE, " ").replace(/\s+/g, " ").trim();
  return cleaned.length > maxLen ? cleaned.slice(0, maxLen) : cleaned;
}

/** Validate optional `dnsServer`: must be a canonical private LAN literal IP (never loopback/metadata/Fake-IP/public). */
export function validatePrivateDnsServer(raw: unknown): string | null {
  if (raw === undefined || raw === null || raw === "") return null;
  if (typeof raw !== "string") throw new EdgeError(400, "edge_bad_request", "dnsServer must be a string IP");
  const trimmed = raw.trim();
  if (FORBIDDEN_HOST_CHARS_RE.test(trimmed) || hasAmbiguousIpSpelling(trimmed)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "invalid dnsServer IP literal");
  }
  const unbracketed = trimmed.startsWith("[") && trimmed.endsWith("]") ? trimmed.slice(1, -1) : trimmed;
  if (IPV4_MAPPED_V6_RE.test(unbracketed)) {
    throw new EdgeError(400, "edge_ssrf_blocked", "IPv4-mapped IPv6 dnsServer is forbidden");
  }
  const ipVer = net.isIP(unbracketed);
  if (ipVer !== 4 && ipVer !== 6) {
    throw new EdgeError(400, "edge_bad_request", "dnsServer must be an IPv4 or IPv6 literal");
  }
  const cls = classifyIp(unbracketed, new Set());
  if (cls !== "private_lan") {
    throw new EdgeError(400, "edge_ssrf_blocked", "dnsServer must be a private LAN IP address");
  }
  const norm = normalizeIp(unbracketed);
  return norm ? norm.ip : unbracketed;
}

/** Returns true for Carrier-Grade NAT (100.64.0.0/10), always forbidden for mobile jump tunnels (#8076). */
function isCgnat4(ip: string): boolean {
  const parts = ip.split(".");
  if (parts.length !== 4) return false;
  const a = Number(parts[0]);
  const b = Number(parts[1]);
  return a === 100 && b >= 64 && b <= 127;
}

/** Validate target `{ host, port, hostType }` on local stream upgrade (Phone still independently enforces full Hard ACL). */
export function validateTunnelTarget(
  rawHost: string | undefined,
  rawPort: string | undefined,
  rawHostType: string | undefined,
  egressMode: TunnelEgressMode = "lan_only",
): { readonly host: string; readonly port: number; readonly hostType: TunnelHostType } | { readonly error: string } {
  if (!rawHost || !rawPort || !rawHostType) return { error: "edge_bad_request" };
  const hostTrim = rawHost.trim();
  const portTrim = rawPort.trim();
  const hostType = rawHostType.trim().toLowerCase();
  if (hostType !== "ipv4" && hostType !== "ipv6" && hostType !== "domain") {
    return { error: "edge_bad_request" };
  }
  if (!STRICT_PORT_RE.test(portTrim)) return { error: "edge_bad_request" };
  const port = Number(portTrim);
  if (!Number.isInteger(port) || port < 1 || port > 65535) return { error: "edge_bad_request" };
  if (hostTrim.length === 0 || hostTrim.length > 253 || FORBIDDEN_HOST_CHARS_RE.test(hostTrim)) {
    return { error: "edge_ssrf_blocked" };
  }

  if (hostType === "ipv4") {
    if (hasAmbiguousIpSpelling(hostTrim) || !net.isIPv4(hostTrim)) return { error: "edge_ssrf_blocked" };
    if (isCgnat4(hostTrim)) return { error: "acl_denied" };
    const cls = classifyIp(hostTrim, new Set());
    if (egressMode === "lan_only" && cls !== "private_lan") return { error: "acl_denied" };
    if (egressMode === "public_only" && cls !== "public") return { error: "acl_denied" };
    if (egressMode === "lan_and_public" && cls !== "private_lan" && cls !== "public") return { error: "acl_denied" };
    return { host: hostTrim, port, hostType };
  }

  if (hostType === "ipv6") {
    const unbracketed = hostTrim.startsWith("[") && hostTrim.endsWith("]") ? hostTrim.slice(1, -1) : hostTrim;
    if (!unbracketed || IPV4_MAPPED_V6_RE.test(unbracketed) || !net.isIPv6(unbracketed)) {
      return { error: "edge_ssrf_blocked" };
    }
    const cls = classifyIp(unbracketed, new Set());
    if (egressMode === "lan_only" && cls !== "private_lan") return { error: "acl_denied" };
    if (egressMode === "public_only" && cls !== "public") return { error: "acl_denied" };
    if (egressMode === "lan_and_public" && cls !== "private_lan" && cls !== "public") return { error: "acl_denied" };
    return { host: unbracketed.toLowerCase(), port, hostType };
  }

  // domain
  const stripped = hostTrim.endsWith(".") ? hostTrim.slice(0, -1) : hostTrim;
  const lower = stripped.toLowerCase();
  if (!lower || lower.length > 253 || lower.includes("[") || lower.includes("]") || lower.includes(":")) {
    return { error: "edge_ssrf_blocked" };
  }
  if (net.isIP(lower) !== 0 || hasAmbiguousIpSpelling(lower)) return { error: "edge_ssrf_blocked" };
  if (lower === "localhost" || lower.endsWith(".localhost")) return { error: "acl_denied" };
  const labels = lower.split(".");
  if (labels.some((l) => !DNS_LABEL_RE.test(l))) return { error: "edge_bad_request" };
  const last = labels[labels.length - 1]!;
  if (NUMERIC_OR_HEX_LABEL_RE.test(last)) return { error: "edge_ssrf_blocked" };
  return { host: lower, port, hostType };
}

function validateAllowedSubnet(raw: unknown): string | null {
  if (raw === undefined || raw === null || raw === "") return null;
  if (typeof raw !== "string") return null;
  const s = raw.trim();
  if (!SUBNET_RE.test(s)) return null;
  const [ipPart, prefixStr] = s.split("/");
  const prefix = Number(prefixStr);
  if (!ipPart || !Number.isInteger(prefix)) return null;
  if (IPV4_MAPPED_V6_RE.test(ipPart) || hasAmbiguousIpSpelling(ipPart)) return null;
  const ver = net.isIP(ipPart);
  if (ver === 4 && (prefix < 8 || prefix > 32)) return null;
  if (ver === 6 && (prefix < 8 || prefix > 128)) return null;
  if (ver === 0) return null;
  if (ver === 4 && isCgnat4(ipPart)) return null;
  // Require private LAN CIDR only (blocks loopback, metadata, Fake-IP, CGNAT, multicast, public CIDRs; #7946 D3, #8076)
  if (classifyIp(ipPart, new Set()) !== "private_lan") return null;
  return `${ipPart.toLowerCase()}/${prefix}`;
}

function deviceIdFromProviderId(providerId: string): string | null {
  if (!providerId.startsWith("device:")) return null;
  const id = providerId.slice("device:".length).trim();
  return id.length > 0 ? id : null;
}

function openErrHttpStatus(code: string): [number, string] {
  switch (code) {
    case "acl_denied":
    case "perm_denied":
      return [403, "Forbidden"];
    case "limit_exceeded":
      return [429, "Too Many Requests"];
    case "timeout":
      return [504, "Gateway Timeout"];
    case "wifi_unavailable":
    case "vpn_lockdown":
      return [503, "Service Unavailable"];
    default:
      return [502, "Bad Gateway"];
  }
}

export class EdgeTunnelManager {
  private readonly clock: TunnelBootClock;
  private readonly tunnels = new Map<string, TunnelRecord>();
  private readonly closedSummaries = new Map<string, ClosedSummary>();
  private readonly pendingLocalUpgrades = new Set<Duplex>();
  private readonly activeLocalTimers = new Set<ReturnType<typeof setTimeout>>();
  private sweepTimer: ReturnType<typeof setInterval> | null = null;
  private stopped = false;

  private readonly approvalTimeoutMs: number;
  private readonly attachTimeoutMs: number;
  private readonly pingIntervalMs: number;
  private readonly pongDeadlineMs: number;
  private readonly localOpenTimeoutMs: number;
  private readonly sweepIntervalMs: number;
  private readonly minTtlSec: number;
  private readonly minIdleSec: number;

  constructor(private readonly deps: EdgeTunnelManagerDeps) {
    this.clock = deps.clock ?? createDefaultTunnelBootClock();
    this.approvalTimeoutMs = deps.limits?.approvalTimeoutMs ?? DEFAULT_APPROVAL_TIMEOUT_MS;
    this.attachTimeoutMs = deps.limits?.attachTimeoutMs ?? DEFAULT_ATTACH_TIMEOUT_MS;
    this.pingIntervalMs = deps.limits?.pingIntervalMs ?? DEFAULT_PING_INTERVAL_MS;
    this.pongDeadlineMs = deps.limits?.pongDeadlineMs ?? DEFAULT_PONG_DEADLINE_MS;
    this.localOpenTimeoutMs = deps.limits?.localOpenTimeoutMs ?? DEFAULT_LOCAL_OPEN_TIMEOUT_MS;
    this.sweepIntervalMs = deps.limits?.sweepIntervalMs ?? DEFAULT_SWEEP_INTERVAL_MS;
    this.minTtlSec = deps.limits?.minTtlSec ?? MIN_TUNNEL_TTL_SEC;
    this.minIdleSec = deps.limits?.minIdleSec ?? MIN_TUNNEL_IDLE_SEC;
  }

  start(): void {
    this.stopped = false;
    if (!this.sweepTimer) {
      this.sweepTimer = setInterval(() => {
        try { this.sweep(); } catch { /* next tick */ }
      }, this.sweepIntervalMs);
      this.sweepTimer.unref();
    }
  }

  stop(): void {
    if (this.stopped) return;
    this.stopped = true;
    if (this.sweepTimer) {
      clearInterval(this.sweepTimer);
      this.sweepTimer = null;
    }
    for (const t of [...this.tunnels.values()]) {
      this.closeTunnelInternal(t, "daemon_stopped", { notifyPhone: false, errorCode: "edge_disabled" });
    }
    for (const s of [...this.pendingLocalUpgrades]) {
      this.pendingLocalUpgrades.delete(s);
      try { if (!s.destroyed) s.destroy(); } catch { /* ignore */ }
    }
    for (const timer of [...this.activeLocalTimers]) {
      clearTimeout(timer);
      this.activeLocalTimers.delete(timer);
    }
    this.tunnels.clear();
    this.closedSummaries.clear();
  }

  // ---------------------------------------------------------------------------
  // Diagnostic counters for leak / baseline verification (#7848, #7895 ④)
  // ---------------------------------------------------------------------------

  activeTunnelCount(): number {
    return this.tunnels.size;
  }

  activeStreamCount(): number {
    let n = 0;
    for (const t of this.tunnels.values()) n += t.streams.size;
    return n;
  }

  activeLocalSocketCount(): number {
    let n = this.pendingLocalUpgrades.size;
    for (const t of this.tunnels.values()) n += t.localSockets.size;
    return n;
  }

  pendingUpgradeCount(): number {
    return this.pendingLocalUpgrades.size;
  }

  activeWaiterCount(): number {
    let n = 0;
    for (const t of this.tunnels.values()) n += t.waiters.size;
    return n;
  }

  activeTimerCount(): number {
    let n = this.activeLocalTimers.size;
    for (const t of this.tunnels.values()) {
      if (t.pingTimer) n++;
      for (const s of t.streams.values()) {
        if (s.openTimer) n++;
      }
    }
    return n;
  }

  // ---------------------------------------------------------------------------
  // Boot-monotonic clock + inline synchronous freshness check (Rev 5 §4.2)
  // ---------------------------------------------------------------------------

  private readBootMonoSafe(): number {
    try {
      const v = this.clock.bootMonoMs();
      return typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : Number.NaN;
    } catch {
      return Number.NaN;
    }
  }

  /** MUST be called synchronously at the VERY TOP of every callback & API handler ahead of timers.
   *  Returns true iff tunnel is still live, authorized, and within all hardware sleep-inclusive monotonic deadlines. */
  private assertFresh(tunnel: TunnelRecord): boolean {
    if (tunnel.state === "closed" || tunnel.state === "closing") return false;
    if (this.stopped) {
      this.closeTunnelInternal(tunnel, "daemon_stopped", { notifyPhone: false, errorCode: "edge_disabled" });
      return false;
    }
    if (!this.deps.engine.enabled || this.deps.engine.currentEnableEpoch() !== tunnel.enableEpoch) {
      this.closeTunnelInternal(tunnel, "edge_disabled", { notifyPhone: true, errorCode: "edge_disabled" });
      return false;
    }
    if (!this.deps.isTerminalAlive(tunnel.ownerTerminalId, tunnel.ownerSessionEpoch)) {
      this.closeTunnelInternal(tunnel, "owner_revoked", { notifyPhone: true, errorCode: "edge_forbidden" });
      return false;
    }
    if (this.deps.engine.deviceDisableEpochOf(tunnel.deviceId) !== tunnel.deviceDisableEpoch) {
      this.closeTunnelInternal(tunnel, "device_disabled", { notifyPhone: true, errorCode: "edge_disabled" });
      return false;
    }
    const prov = this.deps.engine.getMobileProvider(tunnel.deviceId);
    if (!prov || prov.revoked || !prov.edgeEnabled || prov.pairingEpoch !== tunnel.devicePairingEpoch) {
      this.closeTunnelInternal(tunnel, "device_revoked", { notifyPhone: false, errorCode: "edge_disabled" });
      return false;
    }

    const nowBoot = this.readBootMonoSafe();
    if (!Number.isFinite(nowBoot) || nowBoot < tunnel.lastBootObservedMs) {
      this.closeTunnelInternal(tunnel, "clock_untrusted", { notifyPhone: true, errorCode: "edge_expired" });
      return false;
    }
    tunnel.lastBootObservedMs = nowBoot;

    if (tunnel.state === "pending_approval") {
      if (nowBoot - tunnel.createdBootMs >= tunnel.approvalTimeoutMs) {
        this.closeTunnelInternal(tunnel, "approval_timeout", { notifyPhone: true, errorCode: "edge_expired" });
        return false;
      }
      return true;
    }

    if (tunnel.state === "accepted" || tunnel.state === "opening") {
      if (nowBoot - tunnel.stateChangedBootMs >= tunnel.attachTimeoutMs) {
        this.closeTunnelInternal(tunnel, "attach_timeout", { notifyPhone: true, errorCode: "edge_expired" });
        return false;
      }
      return true;
    }

    if (tunnel.state === "active") {
      const activeStart = tunnel.activatedBootMs ?? tunnel.stateChangedBootMs;
      if (nowBoot - activeStart >= tunnel.ttlMs) {
        this.closeTunnelInternal(tunnel, "ttl_expired", { notifyPhone: true, errorCode: "edge_expired" });
        return false;
      }
      if (nowBoot - tunnel.lastActivityBootMs >= tunnel.idleTimeoutMs) {
        this.closeTunnelInternal(tunnel, "idle_timeout", { notifyPhone: true, errorCode: "edge_expired" });
        return false;
      }
      if (nowBoot - tunnel.lastPongBootMs >= tunnel.pongDeadlineMs) {
        this.closeTunnelInternal(tunnel, "pong_timeout", { notifyPhone: true, errorCode: "edge_expired" });
        return false;
      }
      return true;
    }

    return false;
  }

  sweep(): void {
    for (const t of [...this.tunnels.values()]) {
      this.assertFresh(t);
    }
  }

  // ---------------------------------------------------------------------------
  // Terminal-scoped API (`edge_tunnel` open / status / close)
  // ---------------------------------------------------------------------------

  async openTunnel(input: {
    readonly providerId: string;
    readonly ownerTerminalId: string;
    readonly ownerSessionEpoch: string;
    readonly requesterLabel?: string | null;
    readonly ttlSec?: number;
    readonly idleTimeoutSec?: number;
    readonly dnsServer?: string | null;
    readonly waitSec?: number;
    readonly signal?: AbortSignal;
  }): Promise<TunnelPublicInfo> {
    if (this.stopped || !this.deps.engine.enabled) {
      throw new EdgeError(503, "edge_disabled", "Edge subsystem is disabled");
    }
    if (!this.clock.supported) {
      throw new EdgeError(503, "edge_unsupported", "sleep-inclusive hardware monotonic clock is unavailable on this host");
    }
    if (input.signal?.aborted) {
      throw new EdgeError(409, "edge_canceled", "request aborted");
    }
    if (!this.deps.isTerminalAlive(input.ownerTerminalId, input.ownerSessionEpoch)) {
      throw new EdgeError(403, "edge_forbidden", "caller session is no longer active");
    }

    this.sweep();

    const deviceId = deviceIdFromProviderId(input.providerId);
    if (!deviceId) {
      throw new EdgeError(400, "edge_bad_request", "providerId must target a paired mobile device (device:<id>)");
    }
    const prov = this.deps.engine.getMobileProvider(deviceId);
    if (!prov || prov.revoked) {
      throw new EdgeError(404, "edge_not_found", "mobile provider not found");
    }
    if (!prov.edgeEnabled) {
      throw new EdgeError(403, "edge_disabled", "edge is disabled for this mobile device");
    }
    if (!prov.online) {
      throw new EdgeError(503, "approval_unavailable", "mobile device is not connected");
    }

    const ttlSec = input.ttlSec ?? DEFAULT_TUNNEL_TTL_SEC;
    if (!Number.isInteger(ttlSec) || ttlSec < this.minTtlSec || ttlSec > MAX_TUNNEL_TTL_SEC) {
      throw new EdgeError(400, "edge_bad_request", `ttlSec must be an integer in ${this.minTtlSec}..${MAX_TUNNEL_TTL_SEC}`);
    }
    const idleSec = input.idleTimeoutSec ?? Math.min(DEFAULT_TUNNEL_IDLE_SEC, ttlSec);
    if (!Number.isInteger(idleSec) || idleSec < this.minIdleSec || idleSec > MAX_TUNNEL_IDLE_SEC) {
      throw new EdgeError(400, "edge_bad_request", `idleTimeoutSec must be an integer in ${this.minIdleSec}..${MAX_TUNNEL_IDLE_SEC}`);
    }
    if (idleSec > ttlSec) {
      throw new EdgeError(400, "edge_bad_request", "idleTimeoutSec must not exceed ttlSec");
    }
    const waitSec = input.waitSec ?? DEFAULT_TUNNEL_WAIT_SEC;
    if (typeof waitSec !== "number" || !Number.isFinite(waitSec) || waitSec < 0 || waitSec > MAX_TUNNEL_WAIT_SEC) {
      throw new EdgeError(400, "edge_bad_request", `waitSec must be in 0..${MAX_TUNNEL_WAIT_SEC}`);
    }
    const dnsServer = validatePrivateDnsServer(input.dnsServer);

    // Count ALL non-terminal tunnels against per-terminal and per-phone global caps (#7895 ④)
    let perTerminal = 0;
    let perDevice = 0;
    for (const existing of this.tunnels.values()) {
      if (!NON_TERMINAL_TUNNEL_STATES.has(existing.state)) continue;
      if (existing.deviceId === deviceId) {
        perDevice++;
        if (existing.ownerTerminalId === input.ownerTerminalId) perTerminal++;
      }
    }
    if (perTerminal >= MAX_TUNNELS_PER_TERMINAL_DEVICE) {
      throw new EdgeError(409, "edge_conflict", "terminal already has an active or pending tunnel on this device");
    }
    if (perDevice >= MAX_TUNNELS_PER_DEVICE) {
      throw new EdgeError(409, "edge_conflict", "device tunnel concurrency limit reached");
    }

    const nowBoot = this.readBootMonoSafe();
    if (!Number.isFinite(nowBoot)) {
      throw new EdgeError(503, "edge_unsupported", "monotonic clock failed");
    }
    const nowWall = this.clock.wallMs();
    const enableEpoch = this.deps.engine.currentEnableEpoch();
    const deviceDisableEpoch = this.deps.engine.deviceDisableEpochOf(deviceId);
    const tunnelId = `tun_${randomBytes(12).toString("hex")}`;
    const requesterName = cleanLabel(this.deps.nodeName() || "Mac", 64) || "Mac";
    const requesterLabel = cleanLabel(input.requesterLabel || input.ownerTerminalId, 64) || input.ownerTerminalId;

    const record: TunnelRecord = {
      id: tunnelId,
      deviceId,
      providerId: prov.providerId,
      ownerTerminalId: input.ownerTerminalId,
      ownerSessionEpoch: input.ownerSessionEpoch,
      enableEpoch,
      devicePairingEpoch: prov.pairingEpoch,
      deviceDisableEpoch,
      requesterName,
      requesterLabel,
      dnsServer,
      ttlMs: ttlSec * 1000,
      idleTimeoutMs: idleSec * 1000,
      approvalTimeoutMs: this.approvalTimeoutMs,
      attachTimeoutMs: this.attachTimeoutMs,
      pongDeadlineMs: this.pongDeadlineMs,
      createdAtWall: nowWall,
      createdBootMs: nowBoot,
      stateChangedBootMs: nowBoot,
      activatedBootMs: null,
      lastBootObservedMs: nowBoot,
      lastActivityBootMs: nowBoot,
      lastPongBootMs: nowBoot,
      expiresAtWall: nowWall + this.approvalTimeoutMs,
      state: "pending_approval",
      egressMode: "lan_only",
      networkEpoch: prov.networkEpoch,
      allowedSubnet: null,
      attachToken: null,
      wsMux: null,
      pingTimer: null,
      pingNonce: 0n,
      nextStreamId: 1,
      streams: new Map(),
      localSockets: new Set(),
      waiters: new Set(),
      bytesIn: 0,
      bytesOut: 0,
      closeReason: null,
      closeErrorCode: null,
    };

    this.tunnels.set(tunnelId, record);

    // Emit strictly NON-SECRET approval notification over ephemeral SSE (ZERO attachToken, ZERO SQLite persistence)
    const delivered = this.deps.engine.sendEphemeralDeviceEvent(
      deviceId,
      prov.pairingEpoch,
      "tunnel_open_requested",
      {
        tunnelId,
        pairingEpoch: prov.pairingEpoch,
        networkEpoch: prov.networkEpoch,
        requesterName,
        requesterLabel,
        ttlSec,
        idleTimeoutSec: idleSec,
        expiresAt: record.expiresAtWall,
        ...(dnsServer ? { dnsServer } : {}),
      },
    );
    if (!delivered) {
      this.closeTunnelInternal(record, "approval_unavailable", { notifyPhone: false, errorCode: "approval_unavailable" });
      throw new EdgeError(503, "approval_unavailable", "mobile device has no active event stream for approval");
    }

    this.safeAudit(record, `terminal:${input.ownerTerminalId}`, "tunnel_requested", null);

    // Wait up to waitSec for explicit user confirmation & ws attach; caller abort UNCONDITIONALLY cancels (#7899 ②)
    if (waitSec > 0 && record.state === "pending_approval") {
      await this.waitForActivationOrClose(record, Math.round(waitSec * 1000), input.signal);
    } else if (input.signal?.aborted) {
      this.closeTunnelInternal(record, "caller_aborted", { notifyPhone: true, errorCode: "edge_canceled" });
      throw new EdgeError(409, "edge_canceled", "caller aborted");
    }

    // Re-check caller abort and freshness before returning
    if (input.signal?.aborted) {
      this.closeTunnelInternal(record, "caller_aborted", { notifyPhone: true, errorCode: "edge_canceled" });
      throw new EdgeError(409, "edge_canceled", "caller aborted");
    }

    if (record.state !== "closed") {
      this.assertFresh(record);
    }

    if (record.state === "closed") {
      const code = record.closeErrorCode ?? "edge_canceled";
      const status = code === "edge_denied" ? 403 : code === "approval_unavailable" ? 503 : 409;
      throw new EdgeError(status, code, `tunnel closed: ${record.closeReason ?? code}`);
    }

    if (record.state === "pending_approval" || record.state === "accepted" || record.state === "opening") {
      return {
        ...this.toPublicInfo(record),
        hint: "Awaiting explicit foreground confirmation on the phone; poll edge_tunnel(status) or cancel with edge_tunnel(close).",
      };
    }

    return this.toPublicInfo(record);
  }

  getTunnelStatus(input: {
    readonly tunnelId: string;
    readonly ownerTerminalId: string;
    readonly ownerSessionEpoch: string;
  }): TunnelPublicInfo {
    if (this.stopped || !this.deps.engine.enabled) {
      throw new EdgeError(503, "edge_disabled", "Edge subsystem is disabled");
    }
    if (!this.deps.isTerminalAlive(input.ownerTerminalId, input.ownerSessionEpoch)) {
      throw new EdgeError(403, "edge_forbidden", "caller session is no longer active");
    }
    const active = this.tunnels.get(input.tunnelId);
    if (active) {
      // Ownership check BEFORE exposing any state
      if (
        active.ownerTerminalId !== input.ownerTerminalId ||
        active.ownerSessionEpoch !== input.ownerSessionEpoch ||
        active.enableEpoch !== this.deps.engine.currentEnableEpoch()
      ) {
        throw new EdgeError(403, "edge_forbidden", "tunnel belongs to another terminal or session");
      }
      this.assertFresh(active);
      return this.toPublicInfo(active);
    }
    const closed = this.closedSummaries.get(input.tunnelId);
    if (closed) {
      if (
        closed.ownerTerminalId !== input.ownerTerminalId ||
        closed.ownerSessionEpoch !== input.ownerSessionEpoch ||
        closed.enableEpoch !== this.deps.engine.currentEnableEpoch() ||
        closed.deviceDisableEpoch !== this.deps.engine.deviceDisableEpochOf(closed.deviceId)
      ) {
        throw new EdgeError(403, "edge_forbidden", "tunnel belongs to another terminal or session");
      }
      return {
        tunnelId: closed.tunnelId,
        providerId: closed.providerId,
        state: "closed",
        egressMode: closed.egressMode,
        allowedSubnet: closed.allowedSubnet,
        networkEpoch: closed.networkEpoch,
        expiresAt: closed.expiresAt,
        idleTimeoutSec: closed.idleTimeoutSec,
        activeStreams: 0,
        bytesIn: closed.bytesIn,
        bytesOut: closed.bytesOut,
        closeReason: closed.closeReason,
      };
    }
    throw new EdgeError(404, "edge_not_found", "tunnel not found");
  }

  closeTunnelForTerminal(input: {
    readonly tunnelId: string;
    readonly ownerTerminalId: string;
    readonly ownerSessionEpoch: string;
  }): TunnelPublicInfo {
    if (this.stopped || !this.deps.engine.enabled) {
      throw new EdgeError(503, "edge_disabled", "Edge subsystem is disabled");
    }
    if (!this.deps.isTerminalAlive(input.ownerTerminalId, input.ownerSessionEpoch)) {
      throw new EdgeError(403, "edge_forbidden", "caller session is no longer active");
    }
    const active = this.tunnels.get(input.tunnelId);
    if (active) {
      if (
        active.ownerTerminalId !== input.ownerTerminalId ||
        active.ownerSessionEpoch !== input.ownerSessionEpoch ||
        active.enableEpoch !== this.deps.engine.currentEnableEpoch()
      ) {
        throw new EdgeError(403, "edge_forbidden", "tunnel belongs to another terminal or session");
      }
      this.closeTunnelInternal(active, "terminal_closed", { notifyPhone: true, errorCode: "edge_canceled" });
      return this.toPublicInfo(active);
    }
    const closed = this.closedSummaries.get(input.tunnelId);
    if (closed) {
      if (
        closed.ownerTerminalId !== input.ownerTerminalId ||
        closed.ownerSessionEpoch !== input.ownerSessionEpoch ||
        closed.enableEpoch !== this.deps.engine.currentEnableEpoch() ||
        closed.deviceDisableEpoch !== this.deps.engine.deviceDisableEpochOf(closed.deviceId)
      ) {
        throw new EdgeError(403, "edge_forbidden", "tunnel belongs to another terminal or session");
      }
      return {
        tunnelId: closed.tunnelId,
        providerId: closed.providerId,
        state: "closed",
        egressMode: closed.egressMode,
        allowedSubnet: closed.allowedSubnet,
        networkEpoch: closed.networkEpoch,
        expiresAt: closed.expiresAt,
        idleTimeoutSec: closed.idleTimeoutSec,
        activeStreams: 0,
        bytesIn: closed.bytesIn,
        bytesOut: closed.bytesOut,
        closeReason: closed.closeReason,
      };
    }
    throw new EdgeError(404, "edge_not_found", "tunnel not found");
  }

  // ---------------------------------------------------------------------------
  // Local Admin API (`GET /edge/tunnels`, `DELETE /edge/tunnels/:id`)
  // ---------------------------------------------------------------------------

  listAdminTunnels(): TunnelAdminInfo[] {
    this.sweep();
    const out: TunnelAdminInfo[] = [];
    for (const t of this.tunnels.values()) {
      if (!NON_TERMINAL_TUNNEL_STATES.has(t.state)) continue;
      out.push({
        ...this.toPublicInfo(t),
        deviceId: t.deviceId,
        ownerTerminalId: t.ownerTerminalId,
        requesterLabel: t.requesterLabel,
        createdAt: t.createdAtWall,
      });
    }
    return out;
  }

  adminCloseTunnel(tunnelId: string): boolean {
    const t = this.tunnels.get(tunnelId);
    if (!t) return false;
    this.closeTunnelInternal(t, "admin_killed", { notifyPhone: true, errorCode: "edge_canceled" });
    return true;
  }

  // ---------------------------------------------------------------------------
  // Phone-Only Remote Control Routes (`/accept`, `/close`)
  // ---------------------------------------------------------------------------

  mobileAccept(
    deviceId: string,
    tunnelId: string,
    input: {
      readonly decision: "approve" | "deny";
      readonly errorCode?: EdgeErrorCode;
      readonly pairingEpoch: string;
      readonly networkEpoch?: string | null;
      readonly allowedSubnet?: string | null;
      readonly egressMode?: TunnelEgressMode;
    },
  ): {
    readonly ok: true;
    readonly tunnelId: string;
    readonly state: TunnelState;
    readonly egressMode?: TunnelEgressMode;
    readonly attachToken?: string;
    readonly wsPath?: "/edge/tunnel/ws";
    readonly expiresAt?: number;
    readonly idleTimeoutSec?: number;
  } {
    if (this.stopped || !this.deps.engine.enabled) {
      throw new EdgeError(403, "edge_disabled");
    }
    const t = this.tunnels.get(tunnelId);
    if (!t) throw new EdgeError(404, "edge_not_found");
    if (t.deviceId !== deviceId) throw new EdgeError(403, "edge_forbidden");
    // Inline freshness check BEFORE reading or mutating state (catches post-sleep pre-timer callback; #7899 ②)
    if (!this.assertFresh(t)) {
      throw new EdgeError(409, "edge_expired");
    }
    if (t.state !== "pending_approval") {
      throw new EdgeError(409, "edge_conflict");
    }
    if (input.pairingEpoch !== t.devicePairingEpoch) {
      throw new EdgeError(409, "edge_stale_epoch");
    }

    // Allow phone deny even when Wi-Fi/networkEpoch is null/unavailable (#7946 D1)
    if (input.decision === "deny") {
      const code: EdgeErrorCode = input.errorCode ?? "edge_denied";
      this.closeTunnelInternal(t, `phone_${code}`, { notifyPhone: false, errorCode: code });
      return { ok: true, tunnelId: t.id, state: "closed" };
    }

    const netEpoch = typeof input.networkEpoch === "string" ? input.networkEpoch.trim() : "";
    if (netEpoch.length === 0) {
      throw new EdgeError(400, "edge_bad_request");
    }
    if (t.networkEpoch !== null && netEpoch !== t.networkEpoch) {
      this.closeTunnelInternal(t, "network_changed", { notifyPhone: false, errorCode: "edge_stale_epoch" });
      throw new EdgeError(409, "edge_stale_epoch");
    }

    const egressMode: TunnelEgressMode = input.egressMode ?? "lan_only";
    let subnet: string | null = null;
    if (egressMode === "public_only") {
      if (input.allowedSubnet !== undefined && input.allowedSubnet !== null && input.allowedSubnet !== "") {
        throw new EdgeError(400, "edge_bad_request", "public_only tunnel must not declare an allowedSubnet");
      }
      if (t.dnsServer !== null) {
        throw new EdgeError(400, "edge_bad_request", "public_only tunnel cannot use a private LAN dnsServer");
      }
    } else {
      subnet = validateAllowedSubnet(input.allowedSubnet);
      if (!subnet) {
        throw new EdgeError(400, "edge_bad_request", "valid private LAN allowedSubnet CIDR is required on approve");
      }
    }

    const nowBoot = this.readBootMonoSafe();
    if (!Number.isFinite(nowBoot) || nowBoot < t.lastBootObservedMs) {
      this.closeTunnelInternal(t, "clock_untrusted", { notifyPhone: false, errorCode: "edge_expired" });
      throw new EdgeError(409, "edge_expired");
    }
    const nowWall = this.clock.wallMs();
    const attachToken = randomBytes(24).toString("base64url");

    t.state = "accepted";
    t.egressMode = egressMode;
    t.stateChangedBootMs = nowBoot;
    t.lastBootObservedMs = nowBoot;
    t.networkEpoch = netEpoch;
    t.allowedSubnet = subnet;
    t.attachToken = attachToken;
    t.expiresAtWall = nowWall + t.ttlMs;

    this.safeAudit(t, `device:${deviceId}`, "tunnel_accepted", null);

    return {
      ok: true,
      tunnelId: t.id,
      state: "accepted",
      egressMode: t.egressMode,
      attachToken,
      wsPath: "/edge/tunnel/ws",
      expiresAt: t.expiresAtWall,
      idleTimeoutSec: Math.round(t.idleTimeoutMs / 1000),
    };
  }

  mobileClose(deviceId: string, tunnelId: string, reason = "phone_stopped"): { readonly ok: true; readonly tunnelId: string; readonly state: "closed" } {
    const t = this.tunnels.get(tunnelId);
    if (!t) {
      const closed = this.closedSummaries.get(tunnelId);
      if (closed && closed.deviceId !== deviceId) {
        throw new EdgeError(403, "edge_forbidden");
      }
      return { ok: true, tunnelId, state: "closed" };
    }
    if (t.deviceId !== deviceId) {
      throw new EdgeError(403, "edge_forbidden");
    }
    const cleanReason = cleanLabel(reason || "phone_stopped", 48) || "phone_stopped";
    this.closeTunnelInternal(t, cleanReason, { notifyPhone: false, errorCode: "edge_canceled" });
    return { ok: true, tunnelId, state: "closed" };
  }

  // ---------------------------------------------------------------------------
  // Remote Listener RFC 6455 Upgrade (`/edge/tunnel/ws`)
  // ---------------------------------------------------------------------------

  handleRemoteWsUpgrade(req: IncomingMessage, socket: Duplex, head: Buffer): void {
    const urlStr = req.url ?? "/";
    let pathname: string;
    try {
      pathname = new URL(urlStr, "https://localhost").pathname;
    } catch {
      writeUpgradeError(socket, 400, "Bad Request");
      return;
    }
    if (pathname !== "/edge/tunnel/ws") {
      writeUpgradeError(socket, 404, "Not Found");
      return;
    }
    if (req.method !== "GET") {
      writeUpgradeError(socket, 405, "Method Not Allowed");
      return;
    }
    if ((req.headers.upgrade ?? "").toLowerCase() !== "websocket") {
      writeUpgradeError(socket, 400, "Bad Request");
      return;
    }
    if (req.headers["sec-websocket-version"] !== "13") {
      writeUpgradeError(socket, 426, "Upgrade Required");
      return;
    }
    const wsKey = typeof req.headers["sec-websocket-key"] === "string" ? req.headers["sec-websocket-key"] : undefined;
    if (!isValidSecWebSocketKey(wsKey)) {
      writeUpgradeError(socket, 400, "Bad Request");
      return;
    }

    if (this.stopped || !this.deps.engine.enabled) {
      writeUpgradeError(socket, 503, "Service Unavailable", { error: "edge_disabled" });
      return;
    }
    const authHeader = typeof req.headers.authorization === "string" ? req.headers.authorization : undefined;
    const phone = this.deps.authenticateRemotePhone?.(authHeader) ?? null;
    if (!phone || phone.role !== "phone") {
      writeUpgradeError(socket, 401, "Unauthorized", { error: "edge_unauthorized" });
      return;
    }
    const prov = this.deps.engine.getMobileProvider(phone.deviceId);
    if (!prov || prov.revoked || !prov.edgeEnabled) {
      writeUpgradeError(socket, 403, "Forbidden", { error: "edge_disabled" });
      return;
    }

    const tunnelId = headerStr(req, "x-edge-tunnel-id");
    const token = headerStr(req, "x-edge-tunnel-token");
    const pairingEpoch = headerStr(req, "x-edge-pairing-epoch");
    const networkEpoch = headerStr(req, "x-edge-network-epoch");
    if (!tunnelId || !token || !pairingEpoch || !networkEpoch) {
      writeUpgradeError(socket, 400, "Bad Request", { error: "edge_bad_request" });
      return;
    }

    const t = this.tunnels.get(tunnelId);
    if (!t || t.deviceId !== phone.deviceId) {
      writeUpgradeError(socket, 404, "Not Found", { error: "edge_not_found" });
      return;
    }

    // Inline freshness & revocation check BEFORE consuming token or upgrading (#7899 ②)
    if (!this.assertFresh(t)) {
      writeUpgradeError(socket, 409, "Conflict", { error: "edge_expired" });
      return;
    }
    if (t.state !== "accepted" || !t.attachToken) {
      writeUpgradeError(socket, 409, "Conflict", { error: "edge_conflict" });
      return;
    }
    if (pairingEpoch !== t.devicePairingEpoch || networkEpoch !== t.networkEpoch) {
      this.closeTunnelInternal(t, "stale_epoch_attach", { notifyPhone: false, errorCode: "edge_stale_epoch" });
      writeUpgradeError(socket, 409, "Conflict", { error: "edge_stale_epoch" });
      return;
    }

    // Single-use attachToken: atomically clear BEFORE comparison so replay or wrong guess permanently voids it
    const expectedToken = t.attachToken;
    t.attachToken = null;
    if (!equalSecret(token, expectedToken)) {
      this.closeTunnelInternal(t, "bad_attach_token", { notifyPhone: false, errorCode: "edge_unauthorized" });
      writeUpgradeError(socket, 401, "Unauthorized", { error: "edge_unauthorized" });
      return;
    }

    const nowBoot = this.readBootMonoSafe();
    if (!Number.isFinite(nowBoot) || nowBoot < t.lastBootObservedMs) {
      this.closeTunnelInternal(t, "clock_untrusted", { notifyPhone: false, errorCode: "edge_expired" });
      writeUpgradeError(socket, 409, "Conflict", { error: "edge_expired" });
      return;
    }

    t.state = "opening";
    t.stateChangedBootMs = nowBoot;

    const mux = new WsMuxSession(socket, {
      onFrame: (frame) => { this.handleWsFrame(t, frame); },
      onClose: (_code, reason) => {
        if (t.wsMux === mux) {
          this.closeTunnelInternal(t, `ws_closed:${reason}`, { notifyPhone: false, errorCode: "edge_canceled" });
        }
      },
    });
    t.wsMux = mux;
    t.state = "active";
    t.activatedBootMs = nowBoot;
    t.stateChangedBootMs = nowBoot;
    t.lastBootObservedMs = nowBoot;
    t.lastActivityBootMs = nowBoot;
    t.lastPongBootMs = nowBoot;
    t.expiresAtWall = this.clock.wallMs() + t.ttlMs;

    mux.acceptAndStart(wsKey, head);
    if (mux.isClosed || t.state !== "active") {
      this.closeTunnelInternal(t, "ws_start_failed", { notifyPhone: false, errorCode: "edge_canceled" });
      return;
    }

    t.pingTimer = setInterval(() => {
      if (!this.assertFresh(t)) return;
      t.pingNonce += 1n;
      t.wsMux?.sendPing(t.pingNonce);
    }, this.pingIntervalMs);
    t.pingTimer.unref();

    this.safeAudit(t, `device:${phone.deviceId}`, "tunnel_active", null);
    this.notifyWaiters(t);
  }

  // ---------------------------------------------------------------------------
  // Local Server Zero-Port Stream Upgrade (`GET /terminals/edge/tunnel-stream`)
  // ---------------------------------------------------------------------------

  handleLocalStreamUpgrade(req: IncomingMessage, socket: Duplex, head: Buffer): void {
    // 1. Strict loopback remote address only
    if (!isLoopbackRemote((socket as unknown as { remoteAddress?: string }).remoteAddress)) {
      writeUpgradeError(socket, 403, "Forbidden", { error: "edge_forbidden" });
      return;
    }
    // 2. Reject ANY Origin header (blocks browser cross-origin WS/Upgrade CSRF)
    if (req.headers.origin !== undefined) {
      writeUpgradeError(socket, 403, "Forbidden", { error: "edge_forbidden" });
      return;
    }
    // 3. Exact path & Upgrade protocol
    let pathname: string;
    try {
      pathname = new URL(req.url ?? "/", "http://127.0.0.1").pathname;
    } catch {
      writeUpgradeError(socket, 400, "Bad Request", { error: "edge_bad_request" });
      return;
    }
    if (pathname !== "/terminals/edge/tunnel-stream") {
      writeUpgradeError(socket, 404, "Not Found");
      return;
    }
    if (req.method !== "GET" || (req.headers.upgrade ?? "").toLowerCase() !== "agentswitch-edge-stream") {
      writeUpgradeError(socket, 400, "Bad Request", { error: "edge_bad_request" });
      return;
    }

    // 4. Cap initial `head` <= 65536 bytes before OPEN_OK; pause only until pre-open listeners attach below (#7911 ③)
    socket.pause();
    if (head.length > MAX_LOCAL_HEAD_BYTES) {
      writeUpgradeError(socket, 413, "Payload Too Large", { error: "edge_bad_request" });
      return;
    }
    if (this.pendingLocalUpgrades.size >= MAX_PENDING_LOCAL_UPGRADES) {
      writeUpgradeError(socket, 503, "Service Unavailable", { error: "limit_exceeded" });
      return;
    }

    if (this.stopped || !this.deps.engine.enabled) {
      writeUpgradeError(socket, 503, "Service Unavailable", { error: "edge_disabled" });
      return;
    }
    if (!this.deps.verifyTerminalHook) {
      writeUpgradeError(socket, 503, "Service Unavailable", { error: "edge_disabled" });
      return;
    }

    // 5. Authenticate owning live terminal via hook token
    const terminalId = headerStr(req, "x-agentswitch-terminal-id") || headerStr(req, "x-agentswitch-terminal");
    const hookToken = headerStr(req, "x-agentswitch-hook-token") || bearerFromHeader(req.headers.authorization);
    const verified = terminalId && hookToken ? this.deps.verifyTerminalHook(terminalId, hookToken) : null;
    if (!verified) {
      writeUpgradeError(socket, 401, "Unauthorized", { error: "edge_unauthorized" });
      return;
    }

    const tunnelId = headerStr(req, "x-edge-tunnel-id");
    if (!tunnelId) {
      writeUpgradeError(socket, 400, "Bad Request", { error: "edge_bad_request" });
      return;
    }

    const t = this.tunnels.get(tunnelId);
    if (!t) {
      const closed = this.closedSummaries.get(tunnelId);
      if (
        closed &&
        closed.ownerTerminalId === verified.terminalId &&
        closed.ownerSessionEpoch === verified.sessionEpoch &&
        closed.enableEpoch === this.deps.engine.currentEnableEpoch() &&
        closed.deviceDisableEpoch === this.deps.engine.deviceDisableEpochOf(closed.deviceId)
      ) {
        writeUpgradeError(socket, 410, "Gone", { error: "edge_expired" });
      } else if (closed) {
        writeUpgradeError(socket, 403, "Forbidden", { error: "edge_forbidden" });
      } else {
        writeUpgradeError(socket, 404, "Not Found", { error: "edge_not_found" });
      }
      return;
    }

    // 6. Strict ownership & epoch check (holding tunnelId alone NEVER authorizes!)
    if (
      t.ownerTerminalId !== verified.terminalId ||
      t.ownerSessionEpoch !== verified.sessionEpoch ||
      t.enableEpoch !== this.deps.engine.currentEnableEpoch()
    ) {
      writeUpgradeError(socket, 403, "Forbidden", { error: "edge_forbidden" });
      return;
    }

    // 7. Synchronous inline freshness check BEFORE touching activity or opening stream
    if (!this.assertFresh(t)) {
      writeUpgradeError(socket, 410, "Gone", { error: "edge_expired" });
      return;
    }
    if (t.state !== "active" || !t.wsMux || t.wsMux.isClosed) {
      writeUpgradeError(socket, 409, "Conflict", { error: "edge_conflict" });
      return;
    }

    // 8. Validate target headers against tunnel's approved egressMode
    const target = validateTunnelTarget(
      headerStr(req, "x-edge-target-host"),
      headerStr(req, "x-edge-target-port"),
      headerStr(req, "x-edge-target-host-type"),
      t.egressMode,
    );
    if ("error" in target) {
      const [status, reason] = target.error === "acl_denied" ? [403, "Forbidden"] : [400, "Bad Request"];
      writeUpgradeError(socket, status, reason, { error: target.error });
      return;
    }

    // 9. Enforce max 16 concurrent streams & non-reusable monotonic uint32 StreamId
    if (t.streams.size >= MAX_STREAMS_PER_TUNNEL) {
      writeUpgradeError(socket, 429, "Too Many Requests", { error: "limit_exceeded" });
      return;
    }
    if (t.nextStreamId > 0xffffffff) {
      this.closeTunnelInternal(t, "stream_id_exhausted", { notifyPhone: true, errorCode: "edge_expired" });
      writeUpgradeError(socket, 410, "Gone", { error: "edge_expired" });
      return;
    }
    const streamId = t.nextStreamId++;

    // Record OPEN activity (post-assertFresh!)
    t.lastActivityBootMs = t.lastBootObservedMs;

    this.pendingLocalUpgrades.add(socket);
    t.localSockets.add(socket);

    const stream: ActiveStream = {
      streamId,
      localSocket: socket,
      host: target.host,
      port: target.port,
      hostType: target.hostType,
      opened: false,
      abortedBeforeOpen: false,
      openTimer: null,
      pendingHead: head.length > 0 ? Buffer.from(head) : Buffer.alloc(0),
      outboundQueue: [],
      outboundQueuedBytes: 0,
      sendWindow: INITIAL_STREAM_WINDOW,
      recvWindow: INITIAL_STREAM_WINDOW,
      unackedRecvBytes: 0,
      pendingDrainBytes: 0,
      drainListenerAttached: false,
      localFinSent: false,
      remoteFinReceived: false,
      closed: false,
      detachPreOpen: null,
      onOpenOk: (connectedIp, connectedPort) => {
        this.pendingLocalUpgrades.delete(socket);
        if (stream.openTimer) {
          clearTimeout(stream.openTimer);
          this.activeLocalTimers.delete(stream.openTimer);
          stream.openTimer = null;
        }
        if (stream.closed || stream.abortedBeforeOpen || socket.destroyed) {
          // Local socket closed while OPEN was in flight -> send RST so phone closes LAN socket (#7911 ③)
          t.wsMux?.sendRst(streamId, RST_REASON.EOF);
          this.cleanupStream(t, stream);
          return;
        }
        // Re-verify freshness AND live terminal generation BEFORE returning 101 Switching Protocols!
        const verifiedAfter = this.deps.verifyTerminalHook?.(terminalId, hookToken) ?? null;
        if (!verifiedAfter || verifiedAfter.generation !== verified.generation || !this.assertFresh(t)) {
          t.wsMux?.sendRst(streamId, RST_REASON.TUNNEL_CLOSING);
          writeUpgradeError(socket, 410, "Gone", { error: "edge_expired" });
          this.cleanupStream(t, stream);
          return;
        }

        stream.opened = true;
        const resp = [
          "HTTP/1.1 101 Switching Protocols",
          "Upgrade: agentswitch-edge-stream",
          "Connection: Upgrade",
          `X-Edge-Connected-Ip: ${cleanLabel(connectedIp, 64)}`,
          `X-Edge-Connected-Port: ${connectedPort}`,
          "",
          "",
        ].join("\r\n");
        try {
          socket.write(resp);
        } catch {
          this.rstStream(t, stream, RST_REASON.RESET);
          return;
        }

        this.attachLocalStreamIO(t, stream);
      },
      onOpenErr: (code) => {
        this.pendingLocalUpgrades.delete(socket);
        if (stream.openTimer) {
          clearTimeout(stream.openTimer);
          this.activeLocalTimers.delete(stream.openTimer);
          stream.openTimer = null;
        }
        if (!stream.closed && !socket.destroyed) {
          const [status, reason] = openErrHttpStatus(code);
          writeUpgradeError(socket, status, reason, { error: code });
        }
        this.cleanupStream(t, stream);
      },
    };

    t.streams.set(streamId, stream);

    const detachPreOpen = () => {
      socket.off("data", onPreOpenData);
      socket.off("end", onEarlyClose);
      socket.off("close", onEarlyClose);
      socket.off("error", onEarlyClose);
    };
    stream.detachPreOpen = detachPreOpen;

    const onPreOpenData = (chunk: Buffer) => {
      if (stream.opened || stream.closed) return;
      if (stream.pendingHead.length + chunk.length > MAX_LOCAL_HEAD_BYTES) {
        detachPreOpen();
        stream.abortedBeforeOpen = true;
        this.pendingLocalUpgrades.delete(socket);
        if (stream.openTimer) {
          clearTimeout(stream.openTimer);
          this.activeLocalTimers.delete(stream.openTimer);
          stream.openTimer = null;
        }
        t.wsMux?.sendRst(streamId, RST_REASON.PROTOCOL_ERROR);
        writeUpgradeError(socket, 413, "Payload Too Large", { error: "edge_bad_request" });
        this.cleanupStream(t, stream, true);
        return;
      }
      stream.pendingHead = stream.pendingHead.length === 0 ? Buffer.from(chunk) : Buffer.concat([stream.pendingHead, chunk]);
    };

    const onEarlyClose = () => {
      if (stream.opened || stream.closed) return;
      detachPreOpen();
      stream.abortedBeforeOpen = true;
      this.pendingLocalUpgrades.delete(socket);
      if (stream.openTimer) {
        clearTimeout(stream.openTimer);
        this.activeLocalTimers.delete(stream.openTimer);
        stream.openTimer = null;
      }
      // Notify phone immediately so in-flight or just-completed LAN dial tears down (#7911 ③)
      t.wsMux?.sendRst(streamId, RST_REASON.EOF);
      this.cleanupStream(t, stream, true);
    };
    socket.on("data", onPreOpenData);
    socket.once("end", onEarlyClose);
    socket.once("close", onEarlyClose);
    socket.once("error", onEarlyClose);
    // Resume so kernel FIN/RST disconnects surface immediately while pre-101 bytes stay hard-capped at 64 KiB
    socket.resume();

    const prevOnOpenOk = stream.onOpenOk;
    (stream as { onOpenOk: (ip: string, port: number) => void }).onOpenOk = (ip, port) => {
      detachPreOpen();
      socket.pause();
      try { (socket as unknown as { setTimeout?: (ms: number) => void }).setTimeout?.(0); } catch { /* ignore */ }
      prevOnOpenOk(ip, port);
    };
    const prevOnOpenErr = stream.onOpenErr;
    (stream as { onOpenErr: (code: string) => void }).onOpenErr = (code) => {
      detachPreOpen();
      prevOnOpenErr(code);
    };

    const openTimeout = Math.max(this.localOpenTimeoutMs, 50);
    stream.openTimer = setTimeout(() => {
      if (stream.openTimer) {
        this.activeLocalTimers.delete(stream.openTimer);
        stream.openTimer = null;
      }
      if (stream.opened || stream.closed) return;
      t.wsMux?.sendRst(streamId, RST_REASON.RESET);
      if (!socket.destroyed) {
        writeUpgradeError(socket, 504, "Gateway Timeout", { error: "timeout" });
      }
      this.pendingLocalUpgrades.delete(socket);
      this.cleanupStream(t, stream);
    }, openTimeout);
    stream.openTimer.unref();
    this.activeLocalTimers.add(stream.openTimer);

    const sent = t.wsMux.sendJsonFrame(MUX_TYPE.OPEN, streamId, {
      host: target.host,
      port: target.port,
      hostType: target.hostType,
    });
    if (!sent) {
      this.pendingLocalUpgrades.delete(socket);
      if (stream.openTimer) {
        clearTimeout(stream.openTimer);
        this.activeLocalTimers.delete(stream.openTimer);
        stream.openTimer = null;
      }
      writeUpgradeError(socket, 502, "Bad Gateway", { error: "internal" });
      this.cleanupStream(t, stream);
    }
  }

  // ---------------------------------------------------------------------------
  // Bidirectional Stream I/O, Flow Control & Half-Close (Rev 5 §2.2)
  // ---------------------------------------------------------------------------

  private attachLocalStreamIO(t: TunnelRecord, stream: ActiveStream): void {
    const socket = stream.localSocket;

    const onLocalData = (chunk: Buffer) => {
      if (stream.closed || stream.localFinSent) return;
      if (!this.assertFresh(t)) return;
      if (chunk.length === 0) return;
      t.lastActivityBootMs = t.lastBootObservedMs;
      this.enqueueOutbound(t, stream, chunk);
    };

    const onLocalEnd = () => {
      if (stream.closed || stream.localFinSent) return;
      if (!this.assertFresh(t)) return;
      stream.localFinSent = true;
      // Flush remaining outbound bytes; if queue is already empty send FIN immediately, else flushOutbound sends FIN once drained
      if (stream.outboundQueuedBytes === 0) {
        t.wsMux?.sendFrame(MUX_TYPE.FIN, stream.streamId);
        if (stream.remoteFinReceived) {
          this.cleanupStream(t, stream);
        }
      }
    };

    const onLocalCloseOrError = () => {
      if (stream.closed) return;
      if (stream.localFinSent && stream.remoteFinReceived) {
        this.cleanupStream(t, stream);
      } else {
        this.rstStream(t, stream, RST_REASON.EOF);
      }
    };

    socket.on("data", onLocalData);
    socket.on("end", onLocalEnd);
    socket.on("close", onLocalCloseOrError);
    socket.on("error", onLocalCloseOrError);

    // Push any early client bytes captured in `head` before resuming socket
    if (stream.pendingHead.length > 0) {
      const head = stream.pendingHead;
      stream.pendingHead = Buffer.alloc(0);
      this.enqueueOutbound(t, stream, head);
    }
    if (!stream.closed && stream.sendWindow > 0 && stream.outboundQueuedBytes === 0) {
      socket.resume();
    }
  }

  private enqueueOutbound(t: TunnelRecord, stream: ActiveStream, chunk: Buffer): void {
    if (stream.outboundQueuedBytes + chunk.length > MAX_OUTBOUND_QUEUE_BYTES) {
      this.rstStream(t, stream, RST_REASON.PROTOCOL_ERROR);
      return;
    }
    stream.outboundQueue.push(chunk);
    stream.outboundQueuedBytes += chunk.length;
    this.flushOutbound(t, stream);
  }

  private flushOutbound(t: TunnelRecord, stream: ActiveStream): void {
    if (stream.closed || !t.wsMux || t.wsMux.isClosed) return;
    while (stream.outboundQueue.length > 0 && stream.sendWindow > 0) {
      const head = stream.outboundQueue[0]!;
      const maxSend = Math.min(head.length, stream.sendWindow, MAX_DATA_FRAME_BYTES);
      const piece = maxSend === head.length ? stream.outboundQueue.shift()! : head.subarray(0, maxSend);
      if (maxSend < head.length) {
        stream.outboundQueue[0] = head.subarray(maxSend);
      }
      stream.outboundQueuedBytes -= piece.length;
      stream.sendWindow -= piece.length;
      t.bytesOut += piece.length;
      if (!t.wsMux.sendFrame(MUX_TYPE.DATA, stream.streamId, piece)) {
        return;
      }
    }

    if (stream.outboundQueuedBytes > 0 || stream.sendWindow === 0) {
      stream.localSocket.pause();
    } else if (!stream.localFinSent) {
      stream.localSocket.resume();
    }

    if (stream.localFinSent && stream.outboundQueuedBytes === 0) {
      t.wsMux.sendFrame(MUX_TYPE.FIN, stream.streamId);
      if (stream.remoteFinReceived) {
        this.cleanupStream(t, stream);
      }
    }
  }

  private handleWsFrame(t: TunnelRecord, frame: MuxFrame): void {
    // Synchronous inline freshness check FIRST — BEFORE updating lastPong or lastActivity! (#7899 ②)
    if (!this.assertFresh(t)) return;

    switch (frame.type) {
      case MUX_TYPE.PING: {
        // Answer tunnel PING with PONG; does NOT reset idle activity clock!
        t.wsMux?.sendPong(frame.payload);
        return;
      }
      case MUX_TYPE.PONG: {
        // Updates liveness clock ONLY; NEVER resets idle clock!
        t.lastPongBootMs = t.lastBootObservedMs;
        return;
      }
      case MUX_TYPE.OPEN_OK: {
        const stream = t.streams.get(frame.streamId);
        if (!stream || stream.opened) return;
        let parsed: Record<string, unknown>;
        try {
          parsed = JSON.parse(frame.payload.toString("utf8")) as Record<string, unknown>;
        } catch {
          this.rstStream(t, stream, RST_REASON.PROTOCOL_ERROR);
          return;
        }
        const connectedIp = typeof parsed.connectedIp === "string" ? parsed.connectedIp : "";
        const connectedPort = typeof parsed.connectedPort === "number" ? parsed.connectedPort : 0;
        stream.onOpenOk(connectedIp, connectedPort);
        return;
      }
      case MUX_TYPE.OPEN_ERR: {
        const stream = t.streams.get(frame.streamId);
        if (!stream || stream.opened) return;
        let code = "internal";
        try {
          const parsed = JSON.parse(frame.payload.toString("utf8")) as Record<string, unknown>;
          if (typeof parsed.code === "string" && parsed.code.length > 0 && parsed.code.length <= 40) {
            code = parsed.code;
          }
        } catch { /* fallback internal */ }
        stream.onOpenErr(code);
        return;
      }
      case MUX_TYPE.DATA: {
        const stream = t.streams.get(frame.streamId);
        if (!stream || !stream.opened || stream.closed || stream.remoteFinReceived) return;
        if (frame.payload.length === 0) return;
        if (frame.payload.length > stream.recvWindow) {
          this.rstStream(t, stream, RST_REASON.PROTOCOL_ERROR);
          return;
        }
        t.lastActivityBootMs = t.lastBootObservedMs;
        stream.recvWindow -= frame.payload.length;
        t.bytesIn += frame.payload.length;
        const writtenLen = frame.payload.length;
        const flushRecvCredit = (bytes: number) => {
          if (stream.closed || stream.remoteFinReceived || t.state !== "active") return;
          stream.unackedRecvBytes += bytes;
          if (stream.unackedRecvBytes >= WINDOW_BATCH_THRESHOLD) {
            const delta = stream.unackedRecvBytes;
            stream.unackedRecvBytes = 0;
            stream.recvWindow += delta;
            t.wsMux?.sendWindow(stream.streamId, delta);
          }
        };
        try {
          const ok = stream.localSocket.write(frame.payload);
          if (ok && !stream.drainListenerAttached) {
            flushRecvCredit(writtenLen);
          } else {
            stream.pendingDrainBytes += writtenLen;
            if (!stream.drainListenerAttached) {
              stream.drainListenerAttached = true;
              stream.localSocket.once("drain", () => {
                stream.drainListenerAttached = false;
                const drained = stream.pendingDrainBytes;
                stream.pendingDrainBytes = 0;
                // Inline freshness check BEFORE sending WINDOW credit on wake/drain (#7946 D2)
                if (!this.assertFresh(t)) return;
                if (drained > 0) flushRecvCredit(drained);
              });
            }
          }
        } catch {
          this.rstStream(t, stream, RST_REASON.RESET);
        }
        return;
      }
      case MUX_TYPE.WINDOW: {
        const stream = t.streams.get(frame.streamId);
        if (!stream || !stream.opened || stream.closed) return;
        const delta = frame.payload.readUInt32BE(0);
        // Tight overflow guard <= 262144 (256 KiB; #7900 ②)
        if (delta === 0 || stream.sendWindow + delta > MAX_STREAM_WINDOW) {
          this.rstStream(t, stream, RST_REASON.PROTOCOL_ERROR);
          return;
        }
        stream.sendWindow += delta;
        this.flushOutbound(t, stream);
        return;
      }
      case MUX_TYPE.FIN: {
        const stream = t.streams.get(frame.streamId);
        if (!stream || !stream.opened || stream.closed || stream.remoteFinReceived) return;
        stream.remoteFinReceived = true;
        // Half-close write side of local socket (preserves local->phone reads until client closes!)
        try {
          if (!stream.localSocket.destroyed) stream.localSocket.end();
        } catch { /* ignore */ }
        if (stream.localFinSent) {
          this.cleanupStream(t, stream);
        }
        return;
      }
      case MUX_TYPE.RST: {
        const stream = t.streams.get(frame.streamId);
        if (!stream) return;
        this.cleanupStream(t, stream, true);
        return;
      }
      case MUX_TYPE.OPEN: {
        // Phone must never send OPEN to Daemon
        t.wsMux?.close(1002, "unexpected_open_from_phone");
        return;
      }
    }
  }

  private rstStream(t: TunnelRecord, stream: ActiveStream, reason: RstReason): void {
    if (!stream.closed) {
      t.wsMux?.sendRst(stream.streamId, reason);
    }
    this.cleanupStream(t, stream, true);
  }

  private cleanupStream(t: TunnelRecord, stream: ActiveStream, destroyLocal = false): void {
    if (stream.closed) return;
    stream.closed = true;
    stream.detachPreOpen?.();
    stream.detachPreOpen = null;
    if (stream.openTimer) {
      clearTimeout(stream.openTimer);
      this.activeLocalTimers.delete(stream.openTimer);
      stream.openTimer = null;
    }
    stream.outboundQueue = [];
    stream.outboundQueuedBytes = 0;
    stream.pendingHead = Buffer.alloc(0);
    this.pendingLocalUpgrades.delete(stream.localSocket);
    t.streams.delete(stream.streamId);
    t.localSockets.delete(stream.localSocket);
    if (destroyLocal) {
      try {
        if (!stream.localSocket.destroyed) stream.localSocket.destroy();
      } catch { /* ignore */ }
    }
  }

  // ---------------------------------------------------------------------------
  // Bulk Revocation Hooks (Engine & Terminal Lifecycle)
  // ---------------------------------------------------------------------------

  closeTunnelsForTerminal(
    terminalId: string,
    opts?: { readonly exceptSessionEpoch?: string; readonly reason?: string },
  ): number {
    let closed = 0;
    const reason = opts?.reason ?? "terminal_revoked";
    for (const t of [...this.tunnels.values()]) {
      if (t.ownerTerminalId !== terminalId) continue;
      if (opts?.exceptSessionEpoch !== undefined && t.ownerSessionEpoch === opts.exceptSessionEpoch) continue;
      this.closeTunnelInternal(t, reason, { notifyPhone: true, errorCode: "edge_forbidden" });
      closed++;
    }
    // Keep closedSummaries on session-switch so a surviving caller holding the old tunnelId under the new sessionEpoch
    // receives deterministic `403 edge_forbidden` (distinguishing auth-epoch rejection from `404`; #7941 ②).
    // Clear closedSummaries only when the terminal itself has exited/been removed.
    if (opts?.exceptSessionEpoch === undefined) {
      for (const [id, sum] of [...this.closedSummaries.entries()]) {
        if (sum.ownerTerminalId !== terminalId) continue;
        this.closedSummaries.delete(id);
      }
    }
    return closed;
  }

  closeTunnelsForDevice(deviceId: string, reason = "device_disabled"): number {
    let closed = 0;
    for (const t of [...this.tunnels.values()]) {
      if (t.deviceId !== deviceId) continue;
      this.closeTunnelInternal(t, reason, { notifyPhone: reason === "device_disabled", errorCode: "edge_disabled" });
      closed++;
    }
    return closed;
  }

  closeAll(reason = "edge_disabled"): number {
    let closed = 0;
    for (const t of [...this.tunnels.values()]) {
      this.closeTunnelInternal(t, reason, { notifyPhone: true, errorCode: "edge_disabled" });
      closed++;
    }
    return closed;
  }

  // ---------------------------------------------------------------------------
  // Internal Teardown & Waiters
  // ---------------------------------------------------------------------------

  private closeTunnelInternal(
    t: TunnelRecord,
    reason: string,
    opts: { readonly notifyPhone: boolean; readonly errorCode: EdgeErrorCode },
  ): void {
    if (t.state === "closed") return;
    t.state = "closing";
    t.closeReason = reason;
    t.closeErrorCode = opts.errorCode;
    t.attachToken = null;

    if (t.pingTimer) {
      clearInterval(t.pingTimer);
      t.pingTimer = null;
    }

    for (const stream of [...t.streams.values()]) {
      if (t.wsMux && !t.wsMux.isClosed) {
        t.wsMux.sendRst(stream.streamId, RST_REASON.TUNNEL_CLOSING);
      }
      this.cleanupStream(t, stream, true);
    }
    for (const sock of [...t.localSockets]) {
      this.pendingLocalUpgrades.delete(sock);
      t.localSockets.delete(sock);
      try { if (!sock.destroyed) sock.destroy(); } catch { /* ignore */ }
    }

    const mux = t.wsMux;
    t.wsMux = null;
    if (mux && !mux.isClosed) {
      mux.close(1000, reason.slice(0, 60));
    }

    t.state = "closed";
    this.tunnels.delete(t.id);

    this.closedSummaries.set(t.id, {
      tunnelId: t.id,
      deviceId: t.deviceId,
      providerId: t.providerId,
      ownerTerminalId: t.ownerTerminalId,
      ownerSessionEpoch: t.ownerSessionEpoch,
      enableEpoch: t.enableEpoch,
      deviceDisableEpoch: t.deviceDisableEpoch,
      egressMode: t.egressMode,
      allowedSubnet: t.allowedSubnet,
      networkEpoch: t.networkEpoch,
      expiresAt: t.expiresAtWall,
      idleTimeoutSec: Math.round(t.idleTimeoutMs / 1000),
      bytesIn: t.bytesIn,
      bytesOut: t.bytesOut,
      closeReason: reason,
    });
    if (this.closedSummaries.size > MAX_CLOSED_SUMMARIES) {
      const oldest = this.closedSummaries.keys().next().value;
      if (oldest !== undefined) this.closedSummaries.delete(oldest);
    }

    if (opts.notifyPhone && !this.stopped) {
      try {
        this.deps.engine.sendEphemeralDeviceEvent(
          t.deviceId,
          t.devicePairingEpoch,
          "tunnel_closed",
          {
            tunnelId: t.id,
            pairingEpoch: t.devicePairingEpoch,
            reason,
          },
        );
      } catch { /* never block teardown */ }
    }

    // Audit write failures MUST NEVER block teardown (#7895 ④)
    this.safeAudit(t, "system", "tunnel_closed", reason);
    this.notifyWaiters(t);
  }

  private safeAudit(t: TunnelRecord, actor: string, event: string, reason: string | null): void {
    try {
      this.deps.engine.recordAudit({
        ts: this.clock.wallMs(),
        tunnelId: t.id,
        actor,
        event,
        providerId: t.providerId,
        allowedSubnet: t.allowedSubnet,
        reason,
      });
    } catch {
      // Audit persistence failure must never block tunnel teardown or leak resources
    }
  }

  private notifyWaiters(t: TunnelRecord): void {
    if (t.waiters.size === 0) return;
    const fns = [...t.waiters];
    t.waiters.clear();
    for (const fn of fns) {
      try { fn(); } catch { /* ignore */ }
    }
  }

  private waitForActivationOrClose(t: TunnelRecord, maxWaitMs: number, signal?: AbortSignal): Promise<void> {
    if (t.state === "active" || t.state === "closed" || maxWaitMs <= 0) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve) => {
      let done = false;
      let timer: ReturnType<typeof setTimeout> | null = null;

      const finish = () => {
        if (done) return;
        done = true;
        t.waiters.delete(onNotify);
        if (timer) {
          clearTimeout(timer);
          this.activeLocalTimers.delete(timer);
          timer = null;
        }
        if (signal) signal.removeEventListener("abort", onAbort);
        resolve();
      };

      const onNotify = () => {
        if (t.state === "active" || t.state === "closed") finish();
      };

      const onAbort = () => {
        // Caller abort unconditionally cancels pending/accepted/opening tunnel (#7899 ②)
        this.closeTunnelInternal(t, "caller_aborted", { notifyPhone: true, errorCode: "edge_canceled" });
        finish();
      };

      t.waiters.add(onNotify);
      if (signal) {
        if (signal.aborted) {
          onAbort();
          return;
        }
        signal.addEventListener("abort", onAbort, { once: true });
      }

      timer = setTimeout(() => {
        this.assertFresh(t);
        finish();
      }, maxWaitMs);
      timer.unref();
      this.activeLocalTimers.add(timer);
    });
  }

  private toPublicInfo(t: TunnelRecord): TunnelPublicInfo {
    return {
      tunnelId: t.id,
      providerId: t.providerId,
      state: t.state,
      egressMode: t.egressMode,
      allowedSubnet: t.allowedSubnet,
      networkEpoch: t.networkEpoch,
      expiresAt: t.expiresAtWall,
      idleTimeoutSec: Math.round(t.idleTimeoutMs / 1000),
      activeStreams: t.streams.size,
      bytesIn: t.bytesIn,
      bytesOut: t.bytesOut,
      closeReason: t.closeReason,
    };
  }
}

function headerStr(req: IncomingMessage, name: string): string {
  const v = req.headers[name];
  if (typeof v === "string") return v.trim();
  if (Array.isArray(v) && v.length > 0 && typeof v[0] === "string") return v[0].trim();
  return "";
}

function bearerFromHeader(raw: string | undefined): string {
  if (!raw) return "";
  const m = /^Bearer\s+(\S+)\s*$/.exec(raw);
  return m ? m[1]! : "";
}
