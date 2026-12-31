import Foundation
import Security

/// Strict local partition key `(fullNodeFingerprint, deviceId, pairingEpoch)` (§1.1 #4).
/// Switching Mac A → B → A keeps partitions isolated; re-pairing changes `pairingEpoch` so old jobs are never inherited.
public struct EdgePartitionKey: Codable, Sendable, Hashable {
    public let nodeFingerprint: String
    public let deviceId: String
    public let pairingEpoch: String

    public init(nodeFingerprint: String, deviceId: String, pairingEpoch: String) {
        self.nodeFingerprint = nodeFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.deviceId = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pairingEpoch = pairingEpoch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var storageId: String {
        EdgeCanonical.sha256Hex("\(nodeFingerprint)|\(deviceId)|\(pairingEpoch)")
    }
}

/// Locally persisted approval record saved at foreground approval time so `ExecLease` single-source verification
/// always checks `SHA-256(UTF8(lease.canonicalParamsJson)) == savedApproval.paramsDigest` (#6641 / #6649 / #6661).
public struct EdgeSavedApproval: Codable, Sendable, Equatable {
    public let jobId: String
    public let paramsDigest: String
    public let snapshot: EdgeApprovalSnapshot
    public let approvedAtMs: Int64
    public let allowApprovedPrivate: Bool
    public let grantId: String?

    public init(
        jobId: String,
        paramsDigest: String,
        snapshot: EdgeApprovalSnapshot,
        approvedAtMs: Int64,
        allowApprovedPrivate: Bool = false,
        grantId: String? = nil
    ) {
        self.jobId = jobId
        self.paramsDigest = paramsDigest
        self.snapshot = snapshot
        self.approvedAtMs = approvedAtMs
        self.allowApprovedPrivate = allowApprovedPrivate
        self.grantId = grantId
    }
}

/// Locally persisted grant scope returned by `/approval` when the user grants a short TTL (#6728, #6732 ①).
/// Allows matching subsequent `queued` jobs with new `jobId`s strictly within the exact approved scope & TTL.
public struct EdgeSavedGrant: Codable, Sendable, Equatable {
    public let grantId: String
    public let requesterScope: String
    public let providerId: String
    public let pairingEpoch: String
    public let networkEpoch: String?
    public let capabilityId: String
    public let manifestHash: String
    public let effectiveRisk: EdgeRiskLevel
    public let targetOrigin: String?
    public let targetIdentity: String?
    public let allowedMethod: String?
    public let actionPathScope: String
    public let paramsScopeDigest: String
    public let credentialRef: String
    public let credentialVersion: String
    public let allowApprovedPrivate: Bool
    public let expiresAtMs: Int64
    public let grantSeq: Int
    public let preExistingPendingJobIds: Set<String>

    public init(
        grantId: String,
        requesterScope: String,
        providerId: String,
        pairingEpoch: String,
        networkEpoch: String?,
        capabilityId: String,
        manifestHash: String,
        effectiveRisk: EdgeRiskLevel,
        targetOrigin: String?,
        targetIdentity: String?,
        allowedMethod: String?,
        actionPathScope: String,
        paramsScopeDigest: String,
        credentialRef: String,
        credentialVersion: String,
        allowApprovedPrivate: Bool,
        expiresAtMs: Int64,
        grantSeq: Int = 0,
        preExistingPendingJobIds: Set<String> = []
    ) {
        self.grantId = grantId
        self.requesterScope = requesterScope
        self.providerId = providerId
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.capabilityId = capabilityId
        self.manifestHash = manifestHash
        self.effectiveRisk = effectiveRisk
        self.targetOrigin = targetOrigin
        self.targetIdentity = targetIdentity
        self.allowedMethod = allowedMethod
        self.actionPathScope = actionPathScope
        self.paramsScopeDigest = paramsScopeDigest
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.allowApprovedPrivate = allowApprovedPrivate
        self.expiresAtMs = expiresAtMs
        self.grantSeq = grantSeq
        self.preExistingPendingJobIds = preExistingPendingJobIds
    }

    private enum CodingKeys: String, CodingKey {
        case grantId, requesterScope, providerId, pairingEpoch, networkEpoch, capabilityId, manifestHash
        case effectiveRisk, targetOrigin, targetIdentity, allowedMethod, actionPathScope, paramsScopeDigest
        case credentialRef, credentialVersion, allowApprovedPrivate, expiresAtMs, grantSeq, preExistingPendingJobIds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantId = try c.decode(String.self, forKey: .grantId)
        requesterScope = try c.decode(String.self, forKey: .requesterScope)
        providerId = try c.decode(String.self, forKey: .providerId)
        pairingEpoch = try c.decode(String.self, forKey: .pairingEpoch)
        networkEpoch = try c.decodeIfPresent(String.self, forKey: .networkEpoch)
        capabilityId = try c.decode(String.self, forKey: .capabilityId)
        manifestHash = try c.decode(String.self, forKey: .manifestHash)
        effectiveRisk = try c.decode(EdgeRiskLevel.self, forKey: .effectiveRisk)
        targetOrigin = try c.decodeIfPresent(String.self, forKey: .targetOrigin)
        targetIdentity = try c.decodeIfPresent(String.self, forKey: .targetIdentity)
        allowedMethod = try c.decodeIfPresent(String.self, forKey: .allowedMethod)
        actionPathScope = try c.decode(String.self, forKey: .actionPathScope)
        paramsScopeDigest = try c.decode(String.self, forKey: .paramsScopeDigest)
        credentialRef = try c.decode(String.self, forKey: .credentialRef)
        credentialVersion = try c.decode(String.self, forKey: .credentialVersion)
        allowApprovedPrivate = try c.decode(Bool.self, forKey: .allowApprovedPrivate)
        expiresAtMs = try c.decode(Int64.self, forKey: .expiresAtMs)
        grantSeq = try c.decodeIfPresent(Int.self, forKey: .grantSeq) ?? 0
        preExistingPendingJobIds = try c.decodeIfPresent(Set<String>.self, forKey: .preExistingPendingJobIds) ?? []
    }

    /// Canonical scope family key shared by grants and pending jobs of the same authorization scope (#6912).
    public static func makeScopeFamilyKey(
        requesterScope: String,
        providerId: String,
        pairingEpoch: String,
        networkEpoch: String?,
        capabilityId: String,
        manifestHash: String,
        targetOrigin: String?,
        allowedMethod: String?,
        actionPathScope: String,
        paramsScopeDigest: String,
        credentialRef: String
    ) -> String {
        let needsNet = EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: capabilityId, targetOrigin: targetOrigin)
        let netPart = needsNet ? (networkEpoch ?? "") : ""
        return [
            requesterScope,
            providerId,
            pairingEpoch,
            netPart,
            capabilityId,
            manifestHash,
            targetOrigin ?? "",
            allowedMethod ?? "",
            actionPathScope,
            paramsScopeDigest,
            credentialRef,
        ].joined(separator: "\u{1F}")
    }

    public static func scopeFamilyKey(for job: EdgePendingJob, networkEpoch: String?) -> String {
        makeScopeFamilyKey(
            requesterScope: job.requesterScope,
            providerId: job.providerId,
            pairingEpoch: job.pairingEpoch,
            networkEpoch: networkEpoch,
            capabilityId: job.capabilityId,
            manifestHash: job.manifestHash,
            targetOrigin: job.targetOrigin,
            allowedMethod: job.method,
            actionPathScope: job.resolvedActionPath,
            paramsScopeDigest: job.paramsDigest ?? "",
            credentialRef: job.resolvedCredentialRef
        )
    }

    public var scopeFamilyKey: String {
        Self.makeScopeFamilyKey(
            requesterScope: requesterScope,
            providerId: providerId,
            pairingEpoch: pairingEpoch,
            networkEpoch: networkEpoch,
            capabilityId: capabilityId,
            manifestHash: manifestHash,
            targetOrigin: targetOrigin,
            allowedMethod: allowedMethod,
            actionPathScope: actionPathScope,
            paramsScopeDigest: paramsScopeDigest,
            credentialRef: credentialRef
        )
    }

    /// Strict scope match for a server-issued `queued` job with a new `jobId` (#6773 ①).
    public func matches(_ job: EdgePendingJob, currentNetworkEpoch: String?, nowMs: Int64) -> Bool {
        guard !EdgeMobileCapabilities.isRawL4NoCredentialOnly(capabilityId) else { return false }
        guard nowMs < expiresAtMs else { return false }
        guard !paramsScopeDigest.isEmpty,
              !actionPathScope.isEmpty,
              !requesterScope.isEmpty,
              !providerId.isEmpty,
              !pairingEpoch.isEmpty else {
            return false
        }
        guard job.resolvedRisk <= effectiveRisk else { return false }
        guard requesterScope == job.requesterScope,
              providerId == job.providerId,
              pairingEpoch == job.pairingEpoch,
              capabilityId == job.capabilityId,
              manifestHash == job.manifestHash,
              targetOrigin == job.targetOrigin,
              allowedMethod == job.method,
              actionPathScope == job.resolvedActionPath,
              credentialRef == job.resolvedCredentialRef,
              credentialVersion == job.resolvedCredentialVersion else {
            return false
        }
        guard let digest = job.paramsDigest, !digest.isEmpty, digest == paramsScopeDigest else {
            return false
        }
        if let origin = targetOrigin, !origin.isEmpty {
            // Plaintext `http://` targets NEVER qualify for persistent TTL grants (§2.2, #6789 P0-3)
            guard origin.lowercased().hasPrefix("https://") else { return false }
            guard let grantNet = networkEpoch, !grantNet.isEmpty, grantNet == currentNetworkEpoch else {
                return false
            }
            guard let grantPin = targetIdentity, grantPin.lowercased().hasPrefix("tls_sha256:") else {
                return false
            }
            if let jobIdentity = job.targetIdentity, !jobIdentity.isEmpty, targetIdentity != jobIdentity {
                return false
            }
        }
        return true
    }

    /// True when two local grants cover the exact same authorization scope (used to atomically replace revoked grants, #6889).
    public func sameScope(as other: EdgeSavedGrant) -> Bool {
        requesterScope == other.requesterScope
            && providerId == other.providerId
            && pairingEpoch == other.pairingEpoch
            && networkEpoch == other.networkEpoch
            && capabilityId == other.capabilityId
            && manifestHash == other.manifestHash
            && targetOrigin == other.targetOrigin
            && targetIdentity == other.targetIdentity
            && allowedMethod == other.allowedMethod
            && actionPathScope == other.actionPathScope
            && paramsScopeDigest == other.paramsScopeDigest
            && credentialRef == other.credentialRef
            && credentialVersion == other.credentialVersion
    }

    public func materializeApproval(for job: EdgePendingJob, nowMs: Int64) -> EdgeSavedApproval? {
        guard !paramsScopeDigest.isEmpty, job.paramsDigest == paramsScopeDigest else { return nil }
        let snap = EdgeApprovalSnapshot(
            requesterScope: requesterScope,
            pairingEpoch: pairingEpoch,
            networkEpoch: networkEpoch,
            providerId: providerId,
            capabilityId: capabilityId,
            manifestHash: manifestHash,
            targetOrigin: targetOrigin,
            targetIdentity: targetIdentity,
            paramsDigest: paramsScopeDigest,
            credentialRef: credentialRef,
            credentialVersion: credentialVersion,
            expiresAt: min(job.deadlineAt, expiresAtMs)
        )
        return EdgeSavedApproval(
            jobId: job.jobId,
            paramsDigest: paramsScopeDigest,
            snapshot: snap,
            approvedAtMs: nowMs,
            allowApprovedPrivate: allowApprovedPrivate,
            grantId: grantId
        )
    }
}

public struct EdgeActiveJobRecord: Codable, Sendable, Equatable {
    public let jobId: String
    public let dispatchEpoch: Int
    public var lastStep: EdgeProgressStep
    public var resumable: Bool
    public var reconciling: Bool
    public let startedAtMs: Int64

    public init(
        jobId: String,
        dispatchEpoch: Int,
        lastStep: EdgeProgressStep = .started,
        resumable: Bool = false,
        reconciling: Bool = false,
        startedAtMs: Int64
    ) {
        self.jobId = jobId
        self.dispatchEpoch = dispatchEpoch
        self.lastStep = lastStep
        self.resumable = resumable
        self.reconciling = reconciling
        self.startedAtMs = startedAtMs
    }

    public var mayHaveSideEffect: Bool {
        switch lastStep {
        case .requestSent, .responseReceived, .redacting, .uploading: true
        case .started, .executing, .dnsResolved, .tcpConnected, .tlsVerified, .reconciling: false
        }
    }
}

public struct EdgeTargetReachableReport: Codable, Sendable, Equatable {
    public let origin: String
    public let status: String // "reachable" | "unreachable"
    public let networkEpoch: String?

    public init(origin: String, status: String, networkEpoch: String?) {
        self.origin = origin
        self.status = status
        self.networkEpoch = networkEpoch
    }
}

/// Terminal result buffered locally until Daemon responds `deliveryAcked: true` (§1.1 #3).
public struct EdgePendingResultRecord: Codable, Sendable, Equatable {
    public let jobId: String
    public let dispatchEpoch: Int
    public let state: EdgeExecutionState
    public let result: [String: EdgeJSONValue]?
    public let errorCode: EdgeErrorCode?
    public let targetReachable: EdgeTargetReachableReport?
    public let recordedAtMs: Int64

    public init(
        jobId: String,
        dispatchEpoch: Int,
        state: EdgeExecutionState,
        result: [String: EdgeJSONValue]? = nil,
        errorCode: EdgeErrorCode? = nil,
        targetReachable: EdgeTargetReachableReport? = nil,
        recordedAtMs: Int64
    ) {
        self.jobId = jobId
        self.dispatchEpoch = dispatchEpoch
        self.state = state
        self.result = result
        self.errorCode = errorCode
        self.targetReachable = targetReachable
        self.recordedAtMs = recordedAtMs
    }
}

/// Durable pre-submit intent persisted BEFORE calling `/approval` or `/claim` so a lost lease reply (503/crash after
/// server issued lease, #6802/#6803) can be safely reconciled against fixed server fields without ever re-executing.
public struct EdgeLeaseRequestIntent: Codable, Sendable, Equatable {
    public let jobId: String
    public let providerId: String
    public let pairingEpoch: String
    public let expectedDispatchEpoch: Int
    public let kind: String // "approval" | "claim"
    public let recordedAtMs: Int64
    public let grantId: String?
    public var rejectedByServer: Bool

    public init(
        jobId: String,
        providerId: String,
        pairingEpoch: String,
        expectedDispatchEpoch: Int,
        kind: String,
        recordedAtMs: Int64,
        grantId: String? = nil,
        rejectedByServer: Bool = false
    ) {
        self.jobId = jobId
        self.providerId = providerId
        self.pairingEpoch = pairingEpoch
        self.expectedDispatchEpoch = expectedDispatchEpoch
        self.kind = kind
        self.recordedAtMs = recordedAtMs
        self.grantId = grantId
        self.rejectedByServer = rejectedByServer
    }

    private enum CodingKeys: String, CodingKey {
        case jobId, providerId, pairingEpoch, expectedDispatchEpoch, kind, recordedAtMs, grantId, rejectedByServer
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decode(String.self, forKey: .jobId)
        providerId = try c.decode(String.self, forKey: .providerId)
        pairingEpoch = try c.decode(String.self, forKey: .pairingEpoch)
        expectedDispatchEpoch = try c.decode(Int.self, forKey: .expectedDispatchEpoch)
        kind = try c.decode(String.self, forKey: .kind)
        recordedAtMs = try c.decode(Int64.self, forKey: .recordedAtMs)
        grantId = try c.decodeIfPresent(String.self, forKey: .grantId)
        rejectedByServer = try c.decodeIfPresent(Bool.self, forKey: .rejectedByServer) ?? false
    }
}

/// All durable state belonging strictly to one `(fullNodeFingerprint, deviceId, pairingEpoch)` partition.
public struct EdgePartitionState: Codable, Sendable, Equatable {
    /// Normalized full lowercase node fingerprint that owns this partition file (used for collision-free `clearNode`, `#7239`).
    public var ownerFingerprint: String? = nil
    /// Last durable event cursor ONLY advanced after full event parsing & atomic disk write (NEVER `SSEParser.lastId`).
    public var cursor: Int = 0
    /// Persisted pending/queued job notices (sanitized metadata only, NO raw params).
    public var pendingJobs: [String: EdgePendingJob] = [:]
    /// Persisted foreground approvals keyed by `jobId`.
    public var approvedSnapshots: [String: EdgeSavedApproval] = [:]
    /// Persisted pre-submit `/approval` & `/claim` intents awaiting lease reply (#6802, #6803).
    public var inflightLeaseRequests: [String: EdgeLeaseRequestIntent] = [:]
    /// Persisted active TTL grants for matching subsequent `queued` jobs with new `jobId`s (#6728, #6732 ①).
    public var savedGrants: [EdgeSavedGrant] = []
    /// In-flight claimed/running jobs on this phone.
    public var activeJobs: [String: EdgeActiveJobRecord] = [:]
    /// Terminal job results awaiting Daemon `deliveryAcked: true`.
    public var pendingResults: [String: EdgePendingResultRecord] = [:]
    /// Job IDs already executed & acknowledged (prevents replay double-execution).
    public var completedJobIds: Set<String> = []
    /// Job IDs with known server cancel requests (`cancelRequestedAt != nil` / `job_cancel_requested`): never start execution.
    public var canceledJobIds: Set<String> = []
    /// Monotonic per-partition sequence tracking grant/pending_approval ordering within each scope (#6912).
    public var nextScopeSeq: Int = 0
    /// Latest scope-level sequence number observed per `EdgeSavedGrant.scopeFamilyKey` (#6912).
    public var latestScopeSeqByKey: [String: Int] = [:]
    /// Pending approval job IDs already observed so routine `/pending` polls do not spuriously bump scope order (#6912).
    public var seenPendingApprovalJobIds: Set<String> = []
    /// Queued `(jobId|dispatchEpoch|grantId)` tuples whose `/claim` was explicitly rejected by server (e.g. 409 `edge_expired`) with no lease issued: never auto-claim in a loop (#6918, #6919).
    public var claimRejectedJobIds: Set<String> = []
    /// Highest unfulfilled gap cursor required for this partition before auto-approve/sync can unfreeze (#7504 ②, #7506, #7507).
    public var requiredGapCursor: Int = 0

    public static func claimRejectedKey(jobId: String, dispatchEpoch: Int, grantId: String?) -> String {
        "\(jobId)|\(dispatchEpoch)|\(grantId ?? "")"
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case ownerFingerprint, cursor, pendingJobs, approvedSnapshots, inflightLeaseRequests, savedGrants, activeJobs, pendingResults, completedJobIds, canceledJobIds
        case nextScopeSeq, latestScopeSeqByKey, seenPendingApprovalJobIds, claimRejectedJobIds, requiredGapCursor
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Use `try decodeIfPresent` (NEVER `try?`) so missing fields default cleanly while corrupted entries fail closed
        // instead of silently erasing healthy sibling receipts (#6793 ③).
        ownerFingerprint = try c.decodeIfPresent(String.self, forKey: .ownerFingerprint)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        cursor = try c.decodeIfPresent(Int.self, forKey: .cursor) ?? 0
        pendingJobs = try c.decodeIfPresent([String: EdgePendingJob].self, forKey: .pendingJobs) ?? [:]
        approvedSnapshots = try c.decodeIfPresent([String: EdgeSavedApproval].self, forKey: .approvedSnapshots) ?? [:]
        inflightLeaseRequests = try c.decodeIfPresent([String: EdgeLeaseRequestIntent].self, forKey: .inflightLeaseRequests) ?? [:]
        savedGrants = try c.decodeIfPresent([EdgeSavedGrant].self, forKey: .savedGrants) ?? []
        activeJobs = try c.decodeIfPresent([String: EdgeActiveJobRecord].self, forKey: .activeJobs) ?? [:]
        pendingResults = try c.decodeIfPresent([String: EdgePendingResultRecord].self, forKey: .pendingResults) ?? [:]
        completedJobIds = try c.decodeIfPresent(Set<String>.self, forKey: .completedJobIds) ?? []
        canceledJobIds = try c.decodeIfPresent(Set<String>.self, forKey: .canceledJobIds) ?? []
        nextScopeSeq = try c.decodeIfPresent(Int.self, forKey: .nextScopeSeq) ?? 0
        latestScopeSeqByKey = try c.decodeIfPresent([String: Int].self, forKey: .latestScopeSeqByKey) ?? [:]
        seenPendingApprovalJobIds = try c.decodeIfPresent(Set<String>.self, forKey: .seenPendingApprovalJobIds) ?? []
        claimRejectedJobIds = try c.decodeIfPresent(Set<String>.self, forKey: .claimRejectedJobIds) ?? []
        requiredGapCursor = try c.decodeIfPresent(Int.self, forKey: .requiredGapCursor) ?? 0
    }
}

public protocol EdgePartitionStoring: Sendable {
    func load(for key: EdgePartitionKey) throws -> EdgePartitionState
    func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws
    func delete(for key: EdgePartitionKey) throws
    func clearNode(fingerprint: String) throws
}

/// File-backed atomic partition store under `<Application Support>/AgentSwitch/edge/`.
/// Written with `.atomic` + `.completeFileProtection` on iOS so pending approvals/results are inaccessible while locked.
public struct FileEdgePartitionStore: EdgePartitionStoring {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static func standard() throws -> FileEdgePartitionStore {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw StoreError.io("no Application Support directory")
        }
        return FileEdgePartitionStore(directory: base.appendingPathComponent("AgentSwitch/edge", isDirectory: true))
    }

    /// Full-fingerprint SHA-256 prefixed path preventing 16-char prefix collisions across nodes (`#7239`, `#7248 ③`).
    private func fileURL(for key: EdgePartitionKey) -> URL {
        let fpHash = EdgeCanonical.sha256Hex(key.nodeFingerprint)
        return directory.appendingPathComponent("\(fpHash)-\(key.storageId).json")
    }

    /// Legacy v1.8.0/v1.8.1 path (`<fp16>-<storageId>.json`) read seamlessly and migrated on next `save`.
    private func legacyFileURL(for key: EdgePartitionKey) -> URL {
        let fpPrefix = String(key.nodeFingerprint.prefix(16))
        return directory.appendingPathComponent("\(fpPrefix)-\(key.storageId).json")
    }

    public func load(for key: EdgePartitionKey) throws -> EdgePartitionState {
        let primary = fileURL(for: key)
        if FileManager.default.fileExists(atPath: primary.path) {
            let data = try Data(contentsOf: primary)
            return try JSONDecoder().decode(EdgePartitionState.self, from: data)
        }
        let legacy = legacyFileURL(for: key)
        if FileManager.default.fileExists(atPath: legacy.path) {
            let data = try Data(contentsOf: legacy)
            return try JSONDecoder().decode(EdgePartitionState.self, from: data)
        }
        return EdgePartitionState()
    }

    public func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var stamped = state
        stamped.ownerFingerprint = key.nodeFingerprint
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(stamped)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        let primary = fileURL(for: key)
        try data.write(to: primary, options: options)
        let legacy = legacyFileURL(for: key)
        if legacy != primary, FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.removeItem(at: legacy)
        }
    }

    public func delete(for key: EdgePartitionKey) throws {
        let primary = fileURL(for: key)
        if FileManager.default.fileExists(atPath: primary.path) {
            try FileManager.default.removeItem(at: primary)
        }
        let legacy = legacyFileURL(for: key)
        if legacy != primary, FileManager.default.fileExists(atPath: legacy.path) {
            try FileManager.default.removeItem(at: legacy)
        }
    }

    private struct OwnerHeader: Decodable {
        let ownerFingerprint: String?
    }

    public func clearNode(fingerprint: String) throws {
        let targetFp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetFp.isEmpty else { return }
        let fullHashPrefix = EdgeCanonical.sha256Hex(targetFp) + "-"
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for url in files where url.pathExtension == "json" {
            // 1. Provable full-fingerprint hash filename match: safe to remove even if contents are corrupted.
            if url.lastPathComponent.hasPrefix(fullHashPrefix) {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            // 2. Legacy filename: remove ONLY when decoded `ownerFingerprint` positively matches `targetFp` (#7248 ③).
            guard let data = try? Data(contentsOf: url),
                  let header = try? JSONDecoder().decode(OwnerHeader.self, from: data),
                  let owner = header.ownerFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  owner == targetFp else {
                continue
            }
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// In-memory partition store for deterministic unit tests.
public final class MemoryEdgePartitionStore: EdgePartitionStoring {
    private let box = LockedBox<[EdgePartitionKey: EdgePartitionState]>([:])

    public init() {}

    public func load(for key: EdgePartitionKey) throws -> EdgePartitionState {
        box.withLock { $0[key] ?? EdgePartitionState() }
    }

    public func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws {
        box.withLock { $0[key] = state }
    }

    public func delete(for key: EdgePartitionKey) throws {
        _ = box.withLock { $0.removeValue(forKey: key) }
    }

    public func clearNode(fingerprint: String) throws {
        let fp = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        box.withLock { dict in
            for k in dict.keys where k.nodeFingerprint == fp {
                dict.removeValue(forKey: k)
            }
        }
    }

    public var allKeys: Set<EdgePartitionKey> {
        box.withLock { Set($0.keys) }
    }
}

// MARK: - Device-Local Field Credential Vault (kSecAttrAccessibleWhenUnlockedThisDeviceOnly, non-secret version metadata)

public struct EdgeLocalSecretRecord: Codable, Sendable, Equatable {
    public let ref: String
    public let version: String
    public let value: String
    public let account: String?

    public init(ref: String, version: String, value: String, account: String? = nil) {
        self.ref = ref
        self.version = version
        self.value = value
        self.account = account
    }
}

public protocol EdgeCredentialVault: Sendable {
    /// Non-secret version lookup WITHOUT unsealing Keychain plaintext (#6725 ②).
    func version(ref: String) throws -> String?
    /// Plaintext unseal — MUST ONLY be called inside deferred `beforeWrite` after DNS + peer IP + TLS verification!
    func load(ref: String) throws -> EdgeLocalSecretRecord?
    func save(_ record: EdgeLocalSecretRecord) throws
    func delete(ref: String) throws
}

public extension EdgeCredentialVault {
    func version(ref: String) throws -> String? { nil }
}

/// Isolated Keychain vault for phone-local field credentials (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, §2.4).
/// Stores non-secret `version` in `kSecAttrGeneric` so `version(ref:)` reads metadata WITHOUT `kSecReturnData`.
public struct KeychainEdgeCredentialVault: EdgeCredentialVault {
    public static let defaultService = "com.agentswitch.ios.edge-field-cred"
    public let service: String

    public init(service: String = KeychainEdgeCredentialVault.defaultService) {
        self.service = service
    }

    public func save(_ record: EdgeLocalSecretRecord) throws {
        try delete(ref: record.ref)
        let data = try JSONEncoder().encode(record)
        var query = baseQuery(ref: record.ref)
        query[kSecValueData as String] = data
        query[kSecAttrGeneric as String] = Data(record.version.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
    }

    public func version(ref: String) throws -> String? {
        var query = baseQuery(ref: ref)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
        guard let dict = item as? [String: Any],
              let meta = dict[kSecAttrGeneric as String] as? Data,
              let ver = String(data: meta, encoding: .utf8), !ver.isEmpty else { return nil }
        return ver
    }

    public func load(ref: String) throws -> EdgeLocalSecretRecord? {
        var query = baseQuery(ref: ref)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
        guard let data = item as? Data else { throw VaultError.corrupt }
        return try JSONDecoder().decode(EdgeLocalSecretRecord.self, from: data)
    }

    public func delete(ref: String) throws {
        let status = SecItemDelete(baseQuery(ref: ref) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VaultError.keychain(status) }
    }

    private func baseQuery(ref: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ref,
            kSecUseDataProtectionKeychain as String: true,
        ]
    }
}

public final class MemoryEdgeCredentialVault: EdgeCredentialVault {
    private let items = LockedBox<[String: EdgeLocalSecretRecord]>([:])

    public init() {}

    public func version(ref: String) throws -> String? { items.withLock { $0[ref]?.version } }
    public func load(ref: String) throws -> EdgeLocalSecretRecord? { items.withLock { $0[ref] } }
    public func save(_ record: EdgeLocalSecretRecord) throws { items.withLock { $0[record.ref] = record } }
    public func delete(ref: String) throws { _ = items.withLock { $0.removeValue(forKey: ref) } }
}
