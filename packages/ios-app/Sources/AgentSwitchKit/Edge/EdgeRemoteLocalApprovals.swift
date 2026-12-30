import Foundation

// MARK: - Phone-Only Remote Local-Approval Models & Isolated Service (`#7191`)
//
// Strictly isolated from mobile `EdgeRuntime`:
// - NEVER mixed into `EdgePendingJob`
// - NEVER claims an `ExecLease`
// - NEVER runs mobile TLS probe (`EdgeFieldClient.diagnose`)
// - Quietly ignores HTTP 403 (`remotePhoneApprovals == false` or phone disabled on Mac) and 404 (older Daemon)
//   WITHOUT setting mobile `disabledByMac` or surfacing error banners.

/// Exact 11-field frozen approval snapshot required by `POST /edge/local-approvals/:id/decision` when `decision == "approve"`.
/// Explicit `encode(to:)` preserves JSON `null` for `targetOrigin` and `method` (Zod `.nullable()`, not `.optional()`).
public struct EdgeLocalApprovalSnapshot: Codable, Sendable, Equatable {
    public let capabilityId: String
    public let manifestHash: String
    public let paramsDigest: String
    public let effectiveRisk: EdgeRiskLevel
    public let requesterScope: String
    public let targetOrigin: String?
    public let method: String?
    public let canonicalActionPath: String
    public let credentialRef: String
    public let credentialVersion: String
    public let pairingEpoch: String

    public init(
        capabilityId: String,
        manifestHash: String,
        paramsDigest: String,
        effectiveRisk: EdgeRiskLevel,
        requesterScope: String,
        targetOrigin: String?,
        method: String?,
        canonicalActionPath: String,
        credentialRef: String,
        credentialVersion: String,
        pairingEpoch: String
    ) {
        self.capabilityId = capabilityId
        self.manifestHash = manifestHash
        self.paramsDigest = paramsDigest
        self.effectiveRisk = effectiveRisk
        self.requesterScope = requesterScope
        self.targetOrigin = targetOrigin
        self.method = method
        self.canonicalActionPath = canonicalActionPath
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.pairingEpoch = pairingEpoch
    }

    private enum CodingKeys: String, CodingKey {
        case capabilityId, manifestHash, paramsDigest, effectiveRisk, requesterScope
        case targetOrigin, method, canonicalActionPath, credentialRef, credentialVersion, pairingEpoch
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(capabilityId, forKey: .capabilityId)
        try c.encode(manifestHash, forKey: .manifestHash)
        try c.encode(paramsDigest, forKey: .paramsDigest)
        try c.encode(effectiveRisk, forKey: .effectiveRisk)
        try c.encode(requesterScope, forKey: .requesterScope)
        try c.encode(targetOrigin, forKey: .targetOrigin)
        try c.encode(method, forKey: .method)
        try c.encode(canonicalActionPath, forKey: .canonicalActionPath)
        try c.encode(credentialRef, forKey: .credentialRef)
        try c.encode(credentialVersion, forKey: .credentialVersion)
        try c.encode(pairingEpoch, forKey: .pairingEpoch)
    }
}

/// Pending local PC (`providerId == "local"`, `pc.*`) approval item returned by `GET /edge/local-approvals/pending`.
/// Preserves every field untouched so `frozenSnapshot` passes verbatim to `POST /edge/local-approvals/:id/decision`.
public struct EdgeLocalPendingApproval: Codable, Sendable, Equatable, Identifiable {
    public let jobId: String
    public let providerId: String
    public let capabilityId: String
    public let effectiveRisk: EdgeRiskLevel
    public let targetOrigin: String?
    public let targetIdentity: String?
    public let method: String?
    public let canonicalActionPath: String
    public let impactSummary: String
    public let credentialRef: String
    public let credentialVersion: String
    public let requesterScope: String
    public let requesterHandle: String?
    public let pairingEpoch: String
    public let manifestHash: String
    public let paramsDigest: String
    public let createdAt: Int64
    public let deadlineAt: Int64
    public let allowApprovedPrivate: Bool
    public let readOnlyUnverified: Bool?

    public var id: String { jobId }

    public init(
        jobId: String,
        providerId: String = "local",
        capabilityId: String,
        effectiveRisk: EdgeRiskLevel,
        targetOrigin: String? = nil,
        targetIdentity: String? = nil,
        method: String? = nil,
        canonicalActionPath: String,
        impactSummary: String,
        credentialRef: String = "none",
        credentialVersion: String = "none",
        requesterScope: String,
        requesterHandle: String? = nil,
        pairingEpoch: String = "local",
        manifestHash: String,
        paramsDigest: String,
        createdAt: Int64,
        deadlineAt: Int64,
        allowApprovedPrivate: Bool = false,
        readOnlyUnverified: Bool? = nil
    ) {
        self.jobId = jobId
        self.providerId = providerId
        self.capabilityId = capabilityId
        self.effectiveRisk = effectiveRisk
        self.targetOrigin = targetOrigin
        self.targetIdentity = targetIdentity
        self.method = method
        self.canonicalActionPath = canonicalActionPath
        self.impactSummary = impactSummary
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.requesterScope = requesterScope
        self.requesterHandle = requesterHandle
        self.pairingEpoch = pairingEpoch
        self.manifestHash = manifestHash
        self.paramsDigest = paramsDigest
        self.createdAt = createdAt
        self.deadlineAt = deadlineAt
        self.allowApprovedPrivate = allowApprovedPrivate
        self.readOnlyUnverified = readOnlyUnverified
    }

    private enum CodingKeys: String, CodingKey {
        case jobId, providerId, capabilityId, effectiveRisk, targetOrigin, targetIdentity, method
        case canonicalActionPath, impactSummary, credentialRef, credentialVersion, requesterScope
        case requesterHandle, pairingEpoch, manifestHash, paramsDigest, createdAt, deadlineAt
        case allowApprovedPrivate, readOnlyUnverified
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decode(String.self, forKey: .jobId)
        providerId = try c.decode(String.self, forKey: .providerId)
        capabilityId = try c.decode(String.self, forKey: .capabilityId)
        effectiveRisk = try c.decode(EdgeRiskLevel.self, forKey: .effectiveRisk)
        targetOrigin = try c.decodeIfPresent(String.self, forKey: .targetOrigin)
        targetIdentity = try c.decodeIfPresent(String.self, forKey: .targetIdentity)
        method = try c.decodeIfPresent(String.self, forKey: .method)
        canonicalActionPath = try c.decode(String.self, forKey: .canonicalActionPath)
        impactSummary = try c.decode(String.self, forKey: .impactSummary)
        credentialRef = try c.decode(String.self, forKey: .credentialRef)
        credentialVersion = try c.decode(String.self, forKey: .credentialVersion)
        requesterScope = try c.decode(String.self, forKey: .requesterScope)
        requesterHandle = try c.decodeIfPresent(String.self, forKey: .requesterHandle)
        pairingEpoch = try c.decode(String.self, forKey: .pairingEpoch)
        manifestHash = try c.decode(String.self, forKey: .manifestHash)
        paramsDigest = try c.decode(String.self, forKey: .paramsDigest)
        createdAt = try c.decode(Int64.self, forKey: .createdAt)
        deadlineAt = try c.decode(Int64.self, forKey: .deadlineAt)
        allowApprovedPrivate = (try? c.decodeIfPresent(Bool.self, forKey: .allowApprovedPrivate)) ?? false
        readOnlyUnverified = try c.decodeIfPresent(Bool.self, forKey: .readOnlyUnverified)
    }

    /// Exact untouched 11-field frozen snapshot required when approving remotely.
    public var frozenSnapshot: EdgeLocalApprovalSnapshot {
        EdgeLocalApprovalSnapshot(
            capabilityId: capabilityId,
            manifestHash: manifestHash,
            paramsDigest: paramsDigest,
            effectiveRisk: effectiveRisk,
            requesterScope: requesterScope,
            targetOrigin: targetOrigin,
            method: method,
            canonicalActionPath: canonicalActionPath,
            credentialRef: credentialRef,
            credentialVersion: credentialVersion,
            pairingEpoch: pairingEpoch
        )
    }
}

public struct EdgeLocalApprovalsPendingReply: Decodable, Sendable, Equatable {
    public let enabled: Bool
    public let pending: [EdgeLocalPendingApproval]

    public init(enabled: Bool, pending: [EdgeLocalPendingApproval]) {
        self.enabled = enabled
        self.pending = pending
    }
}

/// Request payload for `POST /edge/local-approvals/:id/decision`.
/// Strictly omits `grantTtlSec` for one-time approvals (Zod requires `int >= 1 && <= 86400`).
public struct EdgeLocalApprovalDecisionRequest: Encodable, Sendable, Equatable {
    public let decision: String
    public let grantTtlSec: Int?
    public let targetIdentity: String?
    public let allowApprovedPrivate: Bool?
    public let snapshot: EdgeLocalApprovalSnapshot?

    public init(
        decision: String,
        grantTtlSec: Int? = nil,
        targetIdentity: String? = nil,
        allowApprovedPrivate: Bool? = nil,
        snapshot: EdgeLocalApprovalSnapshot? = nil
    ) {
        self.decision = decision
        if let ttl = grantTtlSec, ttl >= 1 {
            self.grantTtlSec = min(ttl, 86_400)
        } else {
            self.grantTtlSec = nil
        }
        self.targetIdentity = targetIdentity
        self.allowApprovedPrivate = allowApprovedPrivate
        self.snapshot = snapshot
    }

    /// Builds an approve request with the exact 11-field frozen snapshot untouched and `grantTtlSec` omitted for one-time approval.
    public static func approve(
        item: EdgeLocalPendingApproval,
        grantTtlSec: Int? = nil,
        allowApprovedPrivate: Bool = false
    ) -> EdgeLocalApprovalDecisionRequest {
        EdgeLocalApprovalDecisionRequest(
            decision: "approve",
            grantTtlSec: grantTtlSec,
            targetIdentity: item.targetIdentity,
            allowApprovedPrivate: allowApprovedPrivate,
            snapshot: item.frozenSnapshot
        )
    }

    public static func deny() -> EdgeLocalApprovalDecisionRequest {
        EdgeLocalApprovalDecisionRequest(decision: "deny")
    }

    private enum CodingKeys: String, CodingKey {
        case decision, grantTtlSec, targetIdentity, allowApprovedPrivate, snapshot
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(decision, forKey: .decision)
        if let ttl = grantTtlSec, ttl >= 1 {
            try c.encode(ttl, forKey: .grantTtlSec)
        }
        if let targetIdentity {
            try c.encode(targetIdentity, forKey: .targetIdentity)
        }
        if let allowApprovedPrivate {
            try c.encode(allowApprovedPrivate, forKey: .allowApprovedPrivate)
        }
        if let snapshot {
            try c.encode(snapshot, forKey: .snapshot)
        }
    }
}

public struct EdgeLocalApprovalDecisionReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let jobId: String
    public let executionState: EdgeExecutionState
    public let grantId: String?
    public let grantExpiresAt: Int64?

    public init(
        ok: Bool,
        jobId: String,
        executionState: EdgeExecutionState,
        grantId: String? = nil,
        grantExpiresAt: Int64? = nil
    ) {
        self.ok = ok
        self.jobId = jobId
        self.executionState = executionState
        self.grantId = grantId
        self.grantExpiresAt = grantExpiresAt
    }
}

/// Dedicated client protocol for phone-only remote Mac local approvals, strictly separate from `EdgeBackhaulAPI`.
public protocol EdgeLocalApprovalsAPI: Sendable {
    func edgeLocalApprovalsPending() async throws -> EdgeLocalApprovalsPendingReply
    func edgeLocalApprovalDecide(
        jobId: String,
        body: EdgeLocalApprovalDecisionRequest
    ) async throws -> EdgeLocalApprovalDecisionReply
}

extension AgentSwitchAPI: EdgeLocalApprovalsAPI {
    public func edgeLocalApprovalsPending() async throws -> EdgeLocalApprovalsPendingReply {
        try await get(["edge", "local-approvals", "pending"], alone: true)
    }

    public func edgeLocalApprovalDecide(
        jobId: String,
        body: EdgeLocalApprovalDecisionRequest
    ) async throws -> EdgeLocalApprovalDecisionReply {
        try await post(["edge", "local-approvals", jobId, "decision"], body: body)
    }
}

/// Pure outcome classification for remote Mac local-approval polling.
public enum EdgeRemoteLocalFetchOutcome: Sendable, Equatable {
    case items([EdgeLocalPendingApproval])
    /// HTTP 403 (`edge_disabled` / `edge_forbidden`) or HTTP 404 (older Daemon) — handle quietly with empty list.
    case disabledOrUnsupported(status: Int)
    /// HTTP 401 — device revoked; clear immediately.
    case unauthorized
    /// Network or 5xx transient error — retry gently.
    case transientError(String)
}

/// Pure outcome classification for submitting a remote Mac local-approval decision.
public enum EdgeRemoteLocalDecisionOutcome: Sendable, Equatable {
    case decided(EdgeLocalApprovalDecisionReply)
    /// HTTP 409 (`edge_stale_epoch` / `edge_expired`) or HTTP 404 (`edge_not_found`) — dismiss stale card & refresh.
    case stale(EdgeErrorCode)
    /// HTTP 403 (`edge_disabled` / `edge_forbidden`) — clear quietly.
    case disabled
    /// HTTP 401 — device revoked; clear immediately.
    case unauthorized
    case failed(String)
}

/// Stateless helper keeping remote Mac local-approval transport semantics unit-testable and isolated from `EdgeRuntime`.
public enum EdgeRemoteLocalApprovalsService {
    public static func fetchPending(api: any EdgeLocalApprovalsAPI) async throws -> EdgeRemoteLocalFetchOutcome {
        do {
            let reply = try await api.edgeLocalApprovalsPending()
            guard reply.enabled else {
                return .disabledOrUnsupported(status: 403)
            }
            // Defense-in-depth: only expose local PC jobs (`providerId == "local"`), never mobile provider jobs.
            let localOnly = reply.pending.filter { $0.providerId == "local" }
            return .items(localOnly)
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as APIError {
            switch err {
            case .unauthorized:
                return .unauthorized
            case .http(let status, _) where status == 401:
                return .unauthorized
            case .http(let status, _) where status == 403 || status == 404:
                return .disabledOrUnsupported(status: status)
            default:
                return .transientError(err.localizedDescription)
            }
        } catch {
            return .transientError(error.localizedDescription)
        }
    }

    public static func approveOnce(
        api: any EdgeLocalApprovalsAPI,
        item: EdgeLocalPendingApproval,
        allowApprovedPrivate: Bool = false
    ) async -> EdgeRemoteLocalDecisionOutcome {
        await submitDecision(
            api: api,
            jobId: item.jobId,
            body: .approve(item: item, grantTtlSec: nil, allowApprovedPrivate: allowApprovedPrivate)
        )
    }

    public static func deny(
        api: any EdgeLocalApprovalsAPI,
        item: EdgeLocalPendingApproval
    ) async -> EdgeRemoteLocalDecisionOutcome {
        await submitDecision(api: api, jobId: item.jobId, body: .deny())
    }

    public static func submitDecision(
        api: any EdgeLocalApprovalsAPI,
        jobId: String,
        body: EdgeLocalApprovalDecisionRequest
    ) async -> EdgeRemoteLocalDecisionOutcome {
        do {
            let reply = try await api.edgeLocalApprovalDecide(jobId: jobId, body: body)
            return .decided(reply)
        } catch let err as APIError {
            switch err {
            case .unauthorized:
                return .unauthorized
            case .http(let status, _) where status == 401:
                return .unauthorized
            case .http(let status, _) where status == 403:
                return .disabled
            case .http(let status, _) where status == 404:
                return .stale(.edgeNotFound)
            case .http(let status, _) where status == 409:
                return .stale(err.edgeErrorCode ?? .edgeExpired)
            default:
                return .failed(err.localizedDescription)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
