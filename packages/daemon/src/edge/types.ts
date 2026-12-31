/** Unified Edge Capability Layer v0 types, canonical digests, and fixed safe error codes (docs/edge-tools-v0.md). */

import { createHash } from "node:crypto";

/** Fixed safe error codes returned on remote `/edge/*` routes (never echo URLs, hostnames, params, or secrets;
 *  remote/app.ts:176 logs JSON `error` strings on non-GET responses). */
export const EDGE_ERROR_CODES = [
  "edge_denied",
  "edge_expired",
  "edge_ssrf_blocked",
  "edge_redirect_blocked",
  "edge_withheld",
  "approval_unavailable",
  "edge_disabled",
  "edge_canceled",
  "edge_unauthorized",
  "edge_forbidden",
  "edge_not_found",
  "edge_conflict",
  "edge_bad_request",
  "edge_capability_unavailable",
  "edge_stale_epoch",
  "edge_internal_error",
  "edge_wifi_unavailable",
  "edge_vpn_lockdown",
  "edge_permission_denied",
  "edge_unsupported",
] as const;

export type EdgeErrorCode = (typeof EDGE_ERROR_CODES)[number];
export const EDGE_ERROR_CODE_SET: ReadonlySet<string> = new Set(EDGE_ERROR_CODES);

/** Fixed safe progress step codes (§1.3, #6637): arbitrary free-form step text is rejected. */
export const ALLOWED_PROGRESS_STEPS = [
  "started",
  "executing",
  "dns_resolved",
  "tcp_connected",
  "tls_verified",
  "request_sent",
  "response_received",
  "redacting",
  "uploading",
  "reconciling",
] as const;

export type EdgeProgressStep = (typeof ALLOWED_PROGRESS_STEPS)[number];
export const ALLOWED_PROGRESS_STEP_SET: ReadonlySet<string> = new Set(ALLOWED_PROGRESS_STEPS);

export class EdgeError extends Error {
  readonly responseReceived: boolean;
  readonly requestSent: boolean;
  constructor(
    readonly status: number,
    readonly code: EdgeErrorCode,
    /** Local-only human detail; remote HTTP routes MUST serialize only `code` as `error`. */
    readonly localDetail?: string,
    opts?: { readonly responseReceived?: boolean; readonly requestSent?: boolean },
  ) {
    super(localDetail ?? code);
    this.name = "EdgeError";
    this.responseReceived = opts?.responseReceived === true;
    this.requestSent = opts?.requestSent === true;
  }
}

export type ProviderKind = "local" | "node" | "mobile" | "plugin";
export type ProviderPlatform = "macos" | "linux" | "ios" | "android" | "plugin";
export type ProviderTransport = "inproc" | "mesh_https" | "reverse_sse" | "local_rpc";
export type RiskLevel = "observe" | "scoped_read" | "mutating";
export type RuntimeAvailabilityStatus = "available" | "needs_user_action" | "unavailable";

export const EDGE_DEVICE_TYPES = [
  "mac",
  "linux_pc",
  "iphone",
  "ipad",
  "android_phone",
  "android_tablet",
] as const;

export type EdgeDeviceType = (typeof EDGE_DEVICE_TYPES)[number];
export const EDGE_DEVICE_TYPE_SET: ReadonlySet<string> = new Set(EDGE_DEVICE_TYPES);

/** Non-PII hardware & OS metadata reported by Edge providers (#7603). */
export type EdgeDeviceInfo = {
  readonly deviceType: EdgeDeviceType;
  readonly model?: string | null;
  readonly osVersion?: string | null;
};

/** Active client device that most recently interacted with this terminal session (#7596). */
export type EdgeSessionClient = {
  readonly providerId: string;
  readonly kind: "local" | "mobile" | "node";
  readonly platform: ProviderPlatform;
  readonly name: string;
  readonly deviceInfo?: EdgeDeviceInfo | null;
  readonly edgeEnabled: boolean;
  readonly lastActiveAt: number;
};

const CONTROL_CHARS_RE = /\p{Cc}+/gu;

function cleanMetaString(raw: unknown, maxLen: number): string | null | undefined {
  if (raw === undefined) return undefined;
  if (raw === null) return null;
  if (typeof raw !== "string") return undefined;
  const cleaned = raw.replace(CONTROL_CHARS_RE, " ").replace(/\s+/g, " ").trim();
  if (!cleaned) return null;
  return cleaned.length > maxLen ? cleaned.slice(0, maxLen) : cleaned;
}

/** Validate and sanitize untrusted `deviceInfo` (strict enum, control-char strip, length clamp). */
export function sanitizeEdgeDeviceInfo(raw: unknown): EdgeDeviceInfo | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const rec = raw as Record<string, unknown>;
  if (typeof rec.deviceType !== "string" || !EDGE_DEVICE_TYPE_SET.has(rec.deviceType)) return null;
  const model = cleanMetaString(rec.model, 80);
  const osVersion = cleanMetaString(rec.osVersion, 64);
  return {
    deviceType: rec.deviceType as EdgeDeviceType,
    ...(model !== undefined ? { model } : {}),
    ...(osVersion !== undefined ? { osVersion } : {}),
  };
}

export function defaultDeviceInfoForPlatform(platform: ProviderPlatform): EdgeDeviceInfo | null {
  switch (platform) {
    case "macos": return { deviceType: "mac" };
    case "linux": return { deviceType: "linux_pc" };
    case "ios": return { deviceType: "iphone" };
    case "android": return { deviceType: "android_phone" };
    default: return null;
  }
}

/** Normalize paired phone platform strings (trim/lowercase; maps iPadOS/iPhone/iPad -> "ios", Android -> "android"; #7644). */
export function normalizeMobilePlatform(raw: string): "ios" | "android" | null {
  const p = raw.trim().toLowerCase();
  if (p === "ios" || p === "ipados" || p === "iphone" || p === "ipad") return "ios";
  if (p === "android") return "android";
  return null;
}

/** Derive non-PII fallback `deviceInfo` from a raw paired phone platform string (preserves iPadOS -> `ipad`; #7647). */
export function defaultDeviceInfoForRawMobilePlatform(raw: string): EdgeDeviceInfo | null {
  const p = raw.trim().toLowerCase();
  if (p === "ipados" || p === "ipad") return { deviceType: "ipad" };
  if (p === "ios" || p === "iphone") return { deviceType: "iphone" };
  if (p === "android") return { deviceType: "android_phone" };
  return null;
}

export const RISK_RANK: Readonly<Record<RiskLevel, number>> = {
  observe: 0,
  scoped_read: 1,
  mutating: 2,
};

export type CapabilityRuntimeAvailability = {
  readonly status: RuntimeAvailabilityStatus;
  readonly reason?: string;
};

export type CapabilityTargetSpec = {
  readonly required: boolean;
  readonly kind: "origin" | "host_port" | "none";
  readonly schemes?: readonly ("https" | "http")[];
  readonly identityPinning?: readonly ("tls_sha256")[];
};

export type CapabilityLimits = {
  readonly maxTimeoutSec: number;
  readonly maxRequestBytes: number;
  readonly maxResponseBytes: number;
};

/** Static contract fields hashed into `manifestHash` (excludes dynamic `runtimeAvailability`). */
export type CapabilityStaticContract = {
  readonly id: string;
  readonly version: string;
  readonly title: string;
  readonly summary: string;
  readonly riskFloor: RiskLevel;
  readonly modes: readonly ("oneshot" | "subscribe")[];
  readonly cancelable: boolean;
  readonly supportsStream: boolean;
  readonly targetSpec: CapabilityTargetSpec;
  readonly authModes: readonly ("none" | "local_device_secret" | "vault")[];
  readonly limits: CapabilityLimits;
  readonly paramsSchema: Record<string, unknown>;
  readonly resultSchema: Record<string, unknown>;
  readonly approvalTemplate: {
    readonly action: string;
    readonly extraFields?: readonly string[];
  };
};

export type CapabilityManifest = CapabilityStaticContract & {
  readonly runtimeAvailability: CapabilityRuntimeAvailability;
};

export type TargetReachability = {
  readonly status: "reachable" | "unreachable" | "unverified" | "not_applicable";
  readonly networkEpoch: string | null;
  readonly checkedAt: number;
};

export type ActiveJobSummary = {
  readonly jobId: string;
  readonly resumable: boolean;
};

/** Four-dimensional independent provider health (§1.3). */
export type ProviderHealth = {
  readonly backhaulReady: "ready" | "unknown" | "offline";
  readonly canAcceptNewJob: boolean;
  readonly activeJobs: readonly ActiveJobSummary[];
  readonly targetReachable: Readonly<Record<string, TargetReachability>>;
  readonly networkEpoch: string | null;
  readonly lastHeartbeatAt: number | null;
  readonly connectionEpoch: string | null;
};

export type EdgeProvider = {
  readonly providerId: string;
  readonly kind: ProviderKind;
  readonly platform: ProviderPlatform;
  readonly name: string;
  readonly deviceInfo?: EdgeDeviceInfo | null;
  readonly transport: ProviderTransport;
  readonly pairingEpoch: string;
  readonly availability: ProviderHealth;
  readonly capabilities: readonly CapabilityManifest[];
  readonly manifestHash: string;
};

export type EdgeExecutionState =
  | "pending_approval"
  | "queued"
  | "accepted"
  | "running"
  | "reconciling"
  | "succeeded"
  | "failed"
  | "denied"
  | "canceled"
  | "expired"
  | "interrupted"
  | "unknown";

export const TERMINAL_STATES: ReadonlySet<EdgeExecutionState> = new Set<EdgeExecutionState>([
  "succeeded",
  "failed",
  "denied",
  "canceled",
  "expired",
  "interrupted",
  "unknown",
]);

export type EdgeDeliveryState = "pending" | "delivered" | "acked";

/** Frozen approval snapshot bound into `approval_digest` and `exec_lease` (§2.2). */
export type FrozenApprovalSnapshot = {
  readonly requesterScope: string;
  readonly pairingEpoch: string;
  readonly networkEpoch: string | null;
  readonly providerId: string;
  readonly capabilityId: string;
  readonly manifestHash: string;
  readonly effectiveRisk: RiskLevel;
  readonly targetOrigin: string | null;
  readonly targetIdentity: string | null;
  readonly canonicalActionPath: string;
  readonly paramsDigest: string;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly allowApprovedPrivate?: boolean;
  readonly expiresAt: number;
};

/** Server-issued one-time execution permit (§1.1, §1.3, #6621, #6641, A1).
 *  Execution `params` and its exact `canonicalParamsJson` (UTF-8 bytes whose SHA-256 === `paramsDigest`)
 *  are delivered ONLY inside an issued `ExecLease`, never in `/edge/jobs/pending` or SSE notices. */
export type ExecLease = {
  readonly jobId: string;
  readonly approvalDigest: string;
  readonly pairingEpoch: string;
  readonly dispatchEpoch: number;
  /** Approved/claimed field network epoch echoed by Daemon (non-null for all network-targeted mobile leases; #6736). */
  readonly networkEpoch?: string | null;
  /** Strictly `<= min(job.deadlineAt, snapshot.expiresAt, grant.expiresAt)`. */
  readonly leaseExpiresAt: number;
  readonly params?: Record<string, unknown>;
  readonly canonicalParamsJson?: string;
};

export type EdgeDeviceSettingRow = {
  readonly deviceId: string;
  readonly edgeEnabled: boolean;
  readonly explicit?: boolean;
  readonly pairingEpoch: string;
  readonly eventSeq: number;
  readonly lastAckedEventSeq: number;
  readonly trimmedThroughSeq: number;
  readonly deviceInfo?: EdgeDeviceInfo | null;
  readonly updatedAt: number;
};

export type EdgeSettings = {
  readonly localAutoApprove: boolean;
  readonly remotePhoneApprovals: boolean;
};

export type RemoteLocalApprovalSnapshot = {
  readonly capabilityId: string;
  readonly manifestHash: string;
  readonly paramsDigest: string;
  readonly effectiveRisk: RiskLevel;
  readonly requesterScope: string;
  readonly targetOrigin: string | null;
  readonly method: string | null;
  readonly canonicalActionPath: string;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly pairingEpoch: string;
};

export type EdgeGrantRow = {
  readonly id: string;
  readonly requesterScope: string;
  readonly providerId: string;
  readonly pairingEpoch: string;
  readonly networkEpoch: string | null;
  readonly capabilityId: string;
  readonly manifestHash: string;
  readonly effectiveRisk: RiskLevel;
  readonly targetOrigin: string | null;
  readonly targetIdentity: string | null;
  readonly allowedMethods: readonly string[] | null;
  readonly actionPathScope: string | null;
  readonly paramsScopeDigest: string | null;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly createdAt: number;
  readonly expiresAt: number;
  readonly revokedAt: number | null;
};

export type EdgeJobRow = {
  readonly id: string;
  readonly requesterScope: string;
  readonly idempotencyKey: string;
  readonly requestDigest: string;
  readonly approvalDigest: string | null;
  readonly providerId: string;
  readonly pairingEpoch: string;
  readonly dispatchEpoch: number;
  readonly execLeaseIssued: boolean;
  readonly capabilityId: string;
  readonly manifestHash: string;
  readonly requesterTerminalId: string;
  readonly requesterSessionEpoch: string;
  readonly requesterRoomId: string | null;
  readonly requesterHandle: string | null;
  readonly originDeviceId: string | null;
  readonly originPairingEpoch: string | null;
  /** Persisted strictly for post-restart redaction ONLY (never used for credential lookup; #6653 ①). `null` indicates corrupted storage -> fail closed. */
  readonly redactionRooms: readonly string[] | null;
  readonly grantId: string | null;
  readonly grantExpiresAt: number | null;
  readonly targetOrigin: string | null;
  readonly executionState: EdgeExecutionState;
  readonly deliveryState: EdgeDeliveryState;
  readonly cancelRequestedAt: number | null;
  readonly lastCompletedStep: string | null;
  readonly resultPath: string | null;
  readonly resultExpiresAt: number | null;
  readonly resultSummary: string | null;
  readonly errorCode: string | null;
  readonly createdAt: number;
  readonly updatedAt: number;
  readonly deadlineAt: number;
};

export type EdgeAuditRow = {
  readonly id: number;
  readonly ts: number;
  readonly jobId: string | null;
  readonly actor: string;
  readonly event: string;
  readonly providerId: string;
  readonly capabilityId: string;
  readonly targetOrigin: string | null;
  readonly errorCode: string | null;
};

export type EdgeEventRow = {
  readonly seq: number;
  readonly deviceId: string;
  readonly pairingEpoch: string;
  readonly eventType: string;
  readonly jobId: string | null;
  readonly payload: Record<string, unknown>;
  readonly createdAt: number;
};

/** Minimal sanitized approval summary returned by `GET /edge/admin/pending` (§2.1, §1.2). */
export type PendingApprovalSummary = {
  readonly jobId: string;
  readonly providerId: string;
  readonly capabilityId: string;
  readonly effectiveRisk: RiskLevel;
  readonly targetOrigin: string | null;
  readonly targetIdentity: string | null;
  readonly method: string | null;
  readonly canonicalActionPath: string;
  readonly impactSummary: string;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly requesterScope: string;
  readonly requesterHandle: string | null;
  readonly pairingEpoch: string;
  readonly manifestHash: string;
  readonly paramsDigest: string;
  readonly createdAt: number;
  readonly deadlineAt: number;
  readonly allowApprovedPrivate: boolean;
  readonly readOnlyUnverified?: boolean;
};

/** Deterministic JSON stringification with recursively sorted object keys. */
export function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map((v) => (v === undefined ? "null" : canonicalJson(v))).join(",")}]`;
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return `{${entries.map(([k, v]) => `${JSON.stringify(k)}:${canonicalJson(v)}`).join(",")}}`;
}

export function sha256Hex(input: string | Buffer): string {
  return createHash("sha256").update(input).digest("hex");
}

/** Static-only manifest hash (§1.1, #6615): excludes dynamic `runtimeAvailability`. */
export function computeManifestHash(capabilities: readonly CapabilityManifest[]): string {
  const staticCaps = [...capabilities]
    .sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0))
    .map(({ runtimeAvailability: _dyn, ...rest }) => rest);
  return sha256Hex(canonicalJson(staticCaps));
}

export function computeRequestDigest(input: {
  readonly providerId: string;
  readonly capabilityId: string;
  readonly targetOrigin: string | null;
  readonly params: Record<string, unknown>;
  readonly credentialRef: string;
}): string {
  return sha256Hex(canonicalJson(input));
}

export function computeApprovalDigest(snapshot: FrozenApprovalSnapshot): string {
  return sha256Hex(canonicalJson(snapshot));
}

/** Max `waitSec` allowed by `edge_invoke` (strictly below `roomKitClient.ts:25` 60s timeout). */
export const MAX_EDGE_WAIT_SEC = 25;
export const DEFAULT_EDGE_WAIT_SEC = 10;
export const MAX_EDGE_RESULT_BYTES = 512 * 1024;
export const HARD_EDGE_REDACT_CAP_BYTES = 4 * 1024 * 1024;
export const MAX_MUTATING_GRANT_TTL_MS = 10 * 60_000;
export const DEFAULT_RESULT_TTL_MS = 30 * 60_000;
