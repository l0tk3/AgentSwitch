/** Edge Policy Engine (§1.2, §2.2, #6635, #6637, A4):
 *  - Unknown-semantics HTTP GET/HEAD escalates to `mutating` with `readOnlyUnverified: true`.
 *  - Exact canonical action path (traversal rejected, never `startsWith` prefix match).
 *  - Network grants require explicit non-null `networkEpoch` match, exact path match, and exact `paramsScopeDigest` match.
 */

import { assertSafeRelativePath } from "./ssrf.js";
import {
  canonicalJson,
  computeApprovalDigest,
  EdgeError,
  MAX_MUTATING_GRANT_TTL_MS,
  RISK_RANK,
  sha256Hex,
  type CapabilityManifest,
  type EdgeGrantRow,
  type FrozenApprovalSnapshot,
  type RiskLevel,
} from "./types.js";

const READONLY_HTTP_METHODS = new Set(["GET", "HEAD"]);

/** Determine effective risk for an invocation (risk only escalates, never drops below `riskFloor`). */
export function evaluateEffectiveRisk(
  cap: CapabilityManifest,
  params: Record<string, unknown>,
): { readonly effectiveRisk: RiskLevel; readonly method: string | null; readonly readOnlyUnverified: boolean } {
  let effective: RiskLevel = cap.riskFloor;
  let method: string | null = null;
  let readOnlyUnverified = false;

  if (typeof params.method === "string") {
    method = params.method.trim().toUpperCase();
    if (!READONLY_HTTP_METHODS.has(method)) {
      effective = escalateRisk(effective, "mutating");
    } else if (cap.id.endsWith(".net.http")) {
      effective = escalateRisk(effective, "mutating");
      readOnlyUnverified = true;
    }
  }

  return { effectiveRisk: effective, method, readOnlyUnverified };
}

export function escalateRisk(a: RiskLevel, b: RiskLevel): RiskLevel {
  return RISK_RANK[a] >= RISK_RANK[b] ? a : b;
}

/** Build a canonical, traversal-safe action path for approval display and exact snapshot binding (A4). */
export function canonicalActionPathOf(cap: CapabilityManifest, params: Record<string, unknown>): string {
  if (typeof params.path === "string" && params.path.trim()) {
    const safeRel = assertSafeRelativePath(params.path.trim());
    const qIdx = safeRel.indexOf("?");
    const pathname = qIdx >= 0 ? safeRel.slice(0, qIdx) : safeRel;
    const method = typeof params.method === "string" ? params.method.trim().toUpperCase() : "";
    return method ? `${method} ${pathname}` : pathname;
  }
  return cap.id;
}

/** Build a sanitized impact summary (never includes raw credentials or query secrets). */
export function impactSummaryOf(
  cap: CapabilityManifest,
  effectiveRisk: RiskLevel,
  targetOrigin: string | null,
  canonicalActionPath: string,
  credentialRef: string,
): string {
  const parts = [`${cap.title} (${effectiveRisk})`];
  if (targetOrigin) parts.push(`target=${targetOrigin}`);
  parts.push(`action=${canonicalActionPath}`);
  parts.push(`credential=${credentialRef}`);
  return parts.join(" · ");
}

/** Construct a FrozenApprovalSnapshot (§2.2) and its canonical SHA-256 digest. */
export function buildFrozenSnapshot(input: {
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
  readonly params: Record<string, unknown>;
  readonly credentialRef: string;
  readonly credentialVersion: string;
  readonly allowApprovedPrivate?: boolean;
  readonly expiresAt: number;
}): { readonly snapshot: FrozenApprovalSnapshot; readonly approvalDigest: string; readonly paramsDigest: string } {
  const paramsDigest = sha256Hex(canonicalJson(input.params));
  const snapshot: FrozenApprovalSnapshot = {
    requesterScope: input.requesterScope,
    pairingEpoch: input.pairingEpoch,
    networkEpoch: input.networkEpoch,
    providerId: input.providerId,
    capabilityId: input.capabilityId,
    manifestHash: input.manifestHash,
    effectiveRisk: input.effectiveRisk,
    targetOrigin: input.targetOrigin,
    targetIdentity: input.targetIdentity,
    canonicalActionPath: input.canonicalActionPath,
    paramsDigest,
    credentialRef: input.credentialRef,
    credentialVersion: input.credentialVersion,
    ...(input.allowApprovedPrivate !== undefined ? { allowApprovedPrivate: input.allowApprovedPrivate } : {}),
    expiresAt: input.expiresAt,
  };
  return { snapshot, approvalDigest: computeApprovalDigest(snapshot), paramsDigest };
}

/** Check whether an existing active grant authorizes this exact frozen snapshot (§2.2, #6635 ②, #6637 ②). */
export function grantMatchesSnapshot(grant: EdgeGrantRow, snapshot: FrozenApprovalSnapshot, method: string | null, now: number): boolean {
  if (grant.revokedAt !== null) return false;
  if (grant.expiresAt <= now) return false;
  if (grant.requesterScope !== snapshot.requesterScope) return false;
  if (grant.providerId !== snapshot.providerId) return false;
  if (grant.pairingEpoch !== snapshot.pairingEpoch) return false;
  if (grant.capabilityId !== snapshot.capabilityId) return false;
  if (grant.manifestHash !== snapshot.manifestHash) return false;
  if (RISK_RANK[grant.effectiveRisk] < RISK_RANK[snapshot.effectiveRisk]) return false;

  if (snapshot.effectiveRisk === "observe" && snapshot.targetOrigin === null && snapshot.credentialRef === "none") {
    return grant.credentialRef === "none";
  }

  if (snapshot.targetOrigin?.startsWith("http://")) return false;
  if (snapshot.credentialRef !== "none" && !snapshot.targetIdentity) return false;

  // Network-target grant reuse REQUIRES a verifiable non-null networkEpoch (disables PC network grant reuse when null; #6635 ②)
  if (snapshot.targetOrigin !== null) {
    if (!grant.networkEpoch || !snapshot.networkEpoch || grant.networkEpoch !== snapshot.networkEpoch) return false;
    if (!grant.targetIdentity || !snapshot.targetIdentity || grant.targetIdentity !== snapshot.targetIdentity) return false;
  } else if (grant.networkEpoch !== snapshot.networkEpoch) {
    return false;
  }

  if (grant.targetOrigin !== snapshot.targetOrigin) return false;
  if (grant.credentialRef !== snapshot.credentialRef) return false;
  if (grant.credentialVersion !== snapshot.credentialVersion) return false;

  if (method && grant.allowedMethods && !grant.allowedMethods.includes(method)) return false;
  // Exact canonical action path match — NEVER `startsWith` (#6635 ②)
  if (!grant.actionPathScope || grant.actionPathScope !== snapshot.canonicalActionPath) return false;
  // Exact parameter digest match — query/header/body changes ALWAYS require fresh approval (#6635 ②, #6637 ②)
  if (!grant.paramsScopeDigest || grant.paramsScopeDigest !== snapshot.paramsDigest) return false;

  return true;
}

/** Validate grant TTL rules (§2.2): plaintext HTTP cannot persist grants; mutating short window <= 10 min. */
export function validateGrantPolicy(input: {
  readonly effectiveRisk: RiskLevel;
  readonly targetOrigin: string | null;
  readonly targetIdentity: string | null;
  readonly credentialRef: string;
  readonly ttlMs: number;
}): number {
  if (input.targetOrigin?.startsWith("http://")) {
    throw new EdgeError(400, "edge_denied", "plaintext http targets cannot create persistent grants");
  }
  if (input.credentialRef !== "none" && (!input.targetIdentity || !input.targetIdentity.startsWith("tls_sha256:"))) {
    throw new EdgeError(400, "edge_denied", "credential-bearing grants require tls_sha256 target identity");
  }
  if (input.effectiveRisk === "mutating") {
    return Math.min(Math.max(input.ttlMs, 1_000), MAX_MUTATING_GRANT_TTL_MS);
  }
  return Math.min(Math.max(input.ttlMs, 1_000), 24 * 60 * 60_000);
}
