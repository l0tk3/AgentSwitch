import Foundation

// MARK: - Edge Capability Layer v0 Models (docs/edge-tools-v0.md, packages/daemon/src/edge/types.ts)

public enum EdgeRiskLevel: String, Codable, Sendable, Equatable, CaseIterable {
    case observe
    case scopedRead = "scoped_read"
    case mutating

    public var label: String {
        switch self {
        case .observe: return "Observe"
        case .scopedRead: return "Scoped Read"
        case .mutating: return "Mutating"
        }
    }
}

public enum EdgeRuntimeAvailabilityStatus: String, Codable, Sendable, Equatable {
    case available
    case needsUserAction = "needs_user_action"
    case unavailable

    public var label: String {
        switch self {
        case .available: return "Available"
        case .needsUserAction: return "Needs Action"
        case .unavailable: return "Unavailable"
        }
    }
}

public enum EdgeBackhaulStatus: String, Codable, Sendable, Equatable {
    case ready
    case unknown
    case offline

    public var label: String {
        switch self {
        case .ready: return "Ready"
        case .unknown: return "Unknown"
        case .offline: return "Offline"
        }
    }
}

public enum EdgeProviderKind: String, Codable, Sendable, Equatable {
    case local
    case node
    case mobile
    case plugin

    public var label: String {
        switch self {
        case .local: return "Local PC"
        case .node: return "Node"
        case .mobile: return "Mobile"
        case .plugin: return "Plugin"
        }
    }
}

public enum EdgeProviderPlatform: String, Codable, Sendable, Equatable {
    case macos
    case linux
    case ios
    case android
    case plugin

    public var label: String {
        switch self {
        case .macos: return "macOS"
        case .linux: return "Linux"
        case .ios: return "iOS"
        case .android: return "Android"
        case .plugin: return "Plugin"
        }
    }
}

public enum EdgeProviderTransport: String, Codable, Sendable, Equatable {
    case inproc
    case meshHttps = "mesh_https"
    case reverseSse = "reverse_sse"
    case localRpc = "local_rpc"
}

public struct EdgeCapabilityAvailability: Codable, Sendable, Equatable {
    public let status: EdgeRuntimeAvailabilityStatus
    public let reason: String?

    public init(status: EdgeRuntimeAvailabilityStatus, reason: String? = nil) {
        self.status = status
        self.reason = reason
    }
}

public struct EdgeCapabilityTargetSpec: Codable, Sendable, Equatable {
    public let required: Bool
    public let kind: String
    public let schemes: [String]?
    public let identityPinning: [String]?

    public init(required: Bool, kind: String, schemes: [String]? = nil, identityPinning: [String]? = nil) {
        self.required = required
        self.kind = kind
        self.schemes = schemes
        self.identityPinning = identityPinning
    }
}

public struct EdgeCapabilityLimits: Codable, Sendable, Equatable {
    public let maxTimeoutSec: Int
    public let maxRequestBytes: Int
    public let maxResponseBytes: Int

    public init(maxTimeoutSec: Int, maxRequestBytes: Int, maxResponseBytes: Int) {
        self.maxTimeoutSec = maxTimeoutSec
        self.maxRequestBytes = maxRequestBytes
        self.maxResponseBytes = maxResponseBytes
    }
}

public struct EdgeCapabilityManifest: Identifiable, Decodable, Sendable, Equatable {
    public let id: String
    public let version: String
    public let title: String
    public let summary: String
    public let riskFloor: EdgeRiskLevel
    public let modes: [String]
    public let cancelable: Bool
    public let supportsStream: Bool
    public let targetSpec: EdgeCapabilityTargetSpec
    public let authModes: [String]
    public let limits: EdgeCapabilityLimits
    public let runtimeAvailability: EdgeCapabilityAvailability

    public init(
        id: String,
        version: String,
        title: String,
        summary: String,
        riskFloor: EdgeRiskLevel,
        modes: [String] = ["oneshot"],
        cancelable: Bool = true,
        supportsStream: Bool = false,
        targetSpec: EdgeCapabilityTargetSpec = EdgeCapabilityTargetSpec(required: false, kind: "none"),
        authModes: [String] = ["none"],
        limits: EdgeCapabilityLimits = EdgeCapabilityLimits(maxTimeoutSec: 30, maxRequestBytes: 0, maxResponseBytes: 524_288),
        runtimeAvailability: EdgeCapabilityAvailability = EdgeCapabilityAvailability(status: .available)
    ) {
        self.id = id
        self.version = version
        self.title = title
        self.summary = summary
        self.riskFloor = riskFloor
        self.modes = modes
        self.cancelable = cancelable
        self.supportsStream = supportsStream
        self.targetSpec = targetSpec
        self.authModes = authModes
        self.limits = limits
        self.runtimeAvailability = runtimeAvailability
    }
}

public enum EdgeTargetReachabilityStatus: String, Codable, Sendable, Equatable {
    case reachable
    case unreachable
    case unverified
    case notApplicable = "not_applicable"

    public var label: String {
        switch self {
        case .reachable: return "Reachable"
        case .unreachable: return "Unreachable"
        case .unverified: return "Unverified"
        case .notApplicable: return "N/A"
        }
    }
}

public struct EdgeTargetReachability: Codable, Sendable, Equatable {
    public let status: EdgeTargetReachabilityStatus
    public let networkEpoch: String?
    public let checkedAt: Double

    public init(status: EdgeTargetReachabilityStatus, networkEpoch: String?, checkedAt: Double) {
        self.status = status
        self.networkEpoch = networkEpoch
        self.checkedAt = checkedAt
    }
}

public struct EdgeActiveJobSummary: Identifiable, Codable, Sendable, Equatable {
    public let jobId: String
    public let resumable: Bool

    public var id: String { jobId }

    public init(jobId: String, resumable: Bool) {
        self.jobId = jobId
        self.resumable = resumable
    }
}

public struct EdgeProviderHealth: Decodable, Sendable, Equatable {
    /// Maximum age (5 minutes, aligned with daemon `0aad893c` / `#6695` / `#6709`) before cached target
    /// reachability evidence is downgraded to `unverified`.
    public static let defaultReachabilityMaxAgeMs: Double = 300_000
    /// Maximum heartbeat age (45 seconds, aligned with daemon `0aad893c` / `#6761`) before cached `reverse_sse`
    /// readiness is downgraded to `unknown` / `canAcceptNewJob = false` when provider polls fail.
    public static let defaultHeartbeatMaxAgeMs: Double = 45_000

    public let backhaulReady: EdgeBackhaulStatus
    public let canAcceptNewJob: Bool
    public let activeJobs: [EdgeActiveJobSummary]
    public let targetReachable: [String: EdgeTargetReachability]
    public let networkEpoch: String?
    public let lastHeartbeatAt: Double?
    public let connectionEpoch: String?

    public init(
        backhaulReady: EdgeBackhaulStatus,
        canAcceptNewJob: Bool,
        activeJobs: [EdgeActiveJobSummary] = [],
        targetReachable: [String: EdgeTargetReachability] = [:],
        networkEpoch: String? = nil,
        lastHeartbeatAt: Double? = nil,
        connectionEpoch: String? = nil
    ) {
        self.backhaulReady = backhaulReady
        self.canAcceptNewJob = canAcceptNewJob
        self.activeJobs = activeJobs
        self.targetReachable = targetReachable
        self.networkEpoch = networkEpoch
        self.lastHeartbeatAt = lastHeartbeatAt
        self.connectionEpoch = connectionEpoch
    }

    private enum CodingKeys: String, CodingKey {
        case backhaulReady, canAcceptNewJob, activeJobs, targetReachable, networkEpoch, lastHeartbeatAt, connectionEpoch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        backhaulReady = try c.decode(EdgeBackhaulStatus.self, forKey: .backhaulReady)
        canAcceptNewJob = try c.decode(Bool.self, forKey: .canAcceptNewJob)
        activeJobs = try c.decodeIfPresent([EdgeActiveJobSummary].self, forKey: .activeJobs) ?? []
        targetReachable = try c.decodeIfPresent([String: EdgeTargetReachability].self, forKey: .targetReachable) ?? [:]
        networkEpoch = try c.decodeIfPresent(String.self, forKey: .networkEpoch)
        lastHeartbeatAt = try c.decodeIfPresent(Double.self, forKey: .lastHeartbeatAt)
        connectionEpoch = try c.decodeIfPresent(String.self, forKey: .connectionEpoch)
    }

    /// Client-side defense-in-depth validation for `targetReachable` (#6678):
    /// downgrades stale, mismatched-epoch, or null-epoch reachability entries to `.unverified`.
    public func effectiveReachability(
        for origin: String,
        now: Date = Date(),
        maxAgeMs: Double = EdgeProviderHealth.defaultReachabilityMaxAgeMs
    ) -> EdgeTargetReachabilityStatus {
        guard let entry = targetReachable[origin] else { return .unverified }
        if entry.status == .notApplicable { return .notApplicable }
        guard let currentEpoch = networkEpoch, !currentEpoch.isEmpty else { return .unverified }
        guard let entryEpoch = entry.networkEpoch, !entryEpoch.isEmpty, entryEpoch == currentEpoch else {
            return .unverified
        }
        let nowMs = now.timeIntervalSince1970 * 1000
        if nowMs - entry.checkedAt > maxAgeMs {
            return .unverified
        }
        return entry.status
    }
}

public struct EdgeProvider: Identifiable, Decodable, Sendable, Equatable {
    public let providerId: String
    public let kind: EdgeProviderKind
    public let platform: EdgeProviderPlatform
    public let name: String
    public let transport: EdgeProviderTransport
    public let pairingEpoch: String
    public let availability: EdgeProviderHealth
    public let capabilities: [EdgeCapabilityManifest]
    public let manifestHash: String

    public var id: String { providerId }

    public init(
        providerId: String,
        kind: EdgeProviderKind,
        platform: EdgeProviderPlatform,
        name: String,
        transport: EdgeProviderTransport,
        pairingEpoch: String,
        availability: EdgeProviderHealth,
        capabilities: [EdgeCapabilityManifest],
        manifestHash: String
    ) {
        self.providerId = providerId
        self.kind = kind
        self.platform = platform
        self.name = name
        self.transport = transport
        self.pairingEpoch = pairingEpoch
        self.availability = availability
        self.capabilities = capabilities
        self.manifestHash = manifestHash
    }

    /// Downgrades stale cached `reverse_sse` readiness after `maxHeartbeatAgeMs` (45s) without touching local `inproc`
    /// providers and while preserving `activeJobs` and `targetReachable` (#6761).
    public func decayingStaleHeartbeat(
        now: Date = Date(),
        maxHeartbeatAgeMs: Double = EdgeProviderHealth.defaultHeartbeatMaxAgeMs
    ) -> EdgeProvider {
        guard transport == .reverseSse,
              availability.backhaulReady == .ready,
              let lastHeartbeatAt = availability.lastHeartbeatAt else {
            return self
        }
        let nowMs = now.timeIntervalSince1970 * 1000
        guard nowMs - lastHeartbeatAt > maxHeartbeatAgeMs else {
            return self
        }
        return EdgeProvider(
            providerId: providerId,
            kind: kind,
            platform: platform,
            name: name,
            transport: transport,
            pairingEpoch: pairingEpoch,
            availability: EdgeProviderHealth(
                backhaulReady: .unknown,
                canAcceptNewJob: false,
                activeJobs: availability.activeJobs,
                targetReachable: availability.targetReachable,
                networkEpoch: availability.networkEpoch,
                lastHeartbeatAt: availability.lastHeartbeatAt,
                connectionEpoch: availability.connectionEpoch
            ),
            capabilities: capabilities,
            manifestHash: manifestHash
        )
    }
}

public struct EdgeProvidersResponse: Decodable, Sendable, Equatable {
    public let enabled: Bool
    public let providers: [EdgeProvider]

    public init(enabled: Bool, providers: [EdgeProvider]) {
        self.enabled = enabled
        self.providers = providers
    }
}

public struct EdgeSettings: Codable, Sendable, Equatable {
    public var localAutoApprove: Bool
    public var remotePhoneApprovals: Bool
    /// True only when the decoded daemon payload explicitly included `localAutoApprove` (`v1.8.3+`).
    /// Older `v1.8.2` daemons return only `remotePhoneApprovals` and reject unknown keys on `PATCH /edge/settings`.
    public var localAutoApproveSupported: Bool

    public init(
        localAutoApprove: Bool = true,
        remotePhoneApprovals: Bool = false,
        localAutoApproveSupported: Bool = true
    ) {
        self.localAutoApprove = localAutoApprove
        self.remotePhoneApprovals = remotePhoneApprovals
        self.localAutoApproveSupported = localAutoApproveSupported
    }

    private enum CodingKeys: String, CodingKey {
        case localAutoApprove
        case remotePhoneApprovals
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedAuto = try c.decodeIfPresent(Bool.self, forKey: .localAutoApprove)
        self.localAutoApprove = decodedAuto ?? true
        self.localAutoApproveSupported = decodedAuto != nil
        self.remotePhoneApprovals = try c.decode(Bool.self, forKey: .remotePhoneApprovals)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if localAutoApproveSupported {
            try c.encode(localAutoApprove, forKey: .localAutoApprove)
        }
        try c.encode(remotePhoneApprovals, forKey: .remotePhoneApprovals)
    }
}

struct EdgeSettingsResponse: Decodable, Sendable {
    let settings: EdgeSettings
}

public struct EdgeDeviceSetting: Identifiable, Decodable, Sendable, Equatable {
    public let deviceId: String
    public let name: String
    public let platform: String
    public let role: String?
    public let fingerprint: String?
    public let edgeEnabled: Bool
    public let pairingEpoch: String
    public let updatedAt: Double

    public var id: String { deviceId }
    public var isPhone: Bool { role == "phone" }
    public var isPeerNode: Bool { role == "node" }
    /// Daemon `PATCH /edge/devices/:id` accepts paired phones (`role == "phone"`) and peer nodes (`role == "node"`).
    public var canToggleEdge: Bool { isPhone || isPeerNode }
    public var isMissingRole: Bool { role == nil }

    /// Short lowercase fingerprint prefix for peer node display, or `nil` when absent/empty.
    public var shortFingerprint: String? {
        guard let raw = fingerprint?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return String(raw.prefix(8))
    }

    public init(
        deviceId: String,
        name: String,
        platform: String,
        role: String?,
        fingerprint: String? = nil,
        edgeEnabled: Bool,
        pairingEpoch: String,
        updatedAt: Double
    ) {
        self.deviceId = deviceId
        self.name = name
        self.platform = platform
        self.role = role
        self.fingerprint = fingerprint
        self.edgeEnabled = edgeEnabled
        self.pairingEpoch = pairingEpoch
        self.updatedAt = updatedAt
    }
}

public struct EdgeDevicesResponse: Decodable, Sendable, Equatable {
    public let devices: [EdgeDeviceSetting]

    public init(devices: [EdgeDeviceSetting]) {
        self.devices = devices
    }
}

public struct EdgeDeviceSettingPatchResult: Decodable, Sendable, Equatable {
    public let deviceId: String
    public let edgeEnabled: Bool
    public let pairingEpoch: String
    public let updatedAt: Double

    public init(deviceId: String, edgeEnabled: Bool, pairingEpoch: String, updatedAt: Double) {
        self.deviceId = deviceId
        self.edgeEnabled = edgeEnabled
        self.pairingEpoch = pairingEpoch
        self.updatedAt = updatedAt
    }
}

struct EdgeDevicePatchResponse: Decodable, Sendable {
    let setting: EdgeDeviceSettingPatchResult
}

public struct EdgeGrant: Identifiable, Decodable, Sendable, Equatable {
    public let id: String
    public let requesterScope: String
    public let providerId: String
    public let pairingEpoch: String
    public let networkEpoch: String?
    public let capabilityId: String
    public let manifestHash: String
    public let effectiveRisk: EdgeRiskLevel
    public let targetOrigin: String?
    public let targetIdentity: String?
    public let allowedMethods: [String]?
    public let actionPathScope: String?
    public let paramsScopeDigest: String?
    public let credentialRef: String
    public let credentialVersion: String
    public let createdAt: Double
    public let expiresAt: Double
    public let revokedAt: Double?

    public var isRevoked: Bool { revokedAt != nil }

    public func isExpired(now: Date = Date()) -> Bool {
        expiresAt <= now.timeIntervalSince1970 * 1000
    }

    public func isActive(now: Date = Date()) -> Bool {
        !isRevoked && !isExpired(now: now)
    }

    public init(
        id: String,
        requesterScope: String,
        providerId: String,
        pairingEpoch: String,
        networkEpoch: String? = nil,
        capabilityId: String,
        manifestHash: String,
        effectiveRisk: EdgeRiskLevel,
        targetOrigin: String? = nil,
        targetIdentity: String? = nil,
        allowedMethods: [String]? = nil,
        actionPathScope: String? = nil,
        paramsScopeDigest: String? = nil,
        credentialRef: String = "none",
        credentialVersion: String = "0",
        createdAt: Double,
        expiresAt: Double,
        revokedAt: Double? = nil
    ) {
        self.id = id
        self.requesterScope = requesterScope
        self.providerId = providerId
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.capabilityId = capabilityId
        self.manifestHash = manifestHash
        self.effectiveRisk = effectiveRisk
        self.targetOrigin = targetOrigin
        self.targetIdentity = targetIdentity
        self.allowedMethods = allowedMethods
        self.actionPathScope = actionPathScope
        self.paramsScopeDigest = paramsScopeDigest
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.revokedAt = revokedAt
    }
}

public struct EdgeGrantsResponse: Decodable, Sendable, Equatable {
    public let grants: [EdgeGrant]

    public init(grants: [EdgeGrant]) {
        self.grants = grants
    }
}

/// Sanitized local PC approval summary from `GET /edge/admin/pending` (§2.1, §2.2).
public struct EdgePendingApproval: Identifiable, Decodable, Sendable, Equatable {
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
    public let createdAt: Double
    public let deadlineAt: Double
    public let allowApprovedPrivate: Bool
    public let readOnlyUnverified: Bool

    public var id: String { jobId }

    public init(
        jobId: String,
        providerId: String,
        capabilityId: String,
        effectiveRisk: EdgeRiskLevel,
        targetOrigin: String?,
        targetIdentity: String?,
        method: String?,
        canonicalActionPath: String,
        impactSummary: String,
        credentialRef: String,
        credentialVersion: String,
        requesterScope: String,
        requesterHandle: String?,
        pairingEpoch: String,
        manifestHash: String,
        paramsDigest: String,
        createdAt: Double,
        deadlineAt: Double,
        allowApprovedPrivate: Bool = false,
        readOnlyUnverified: Bool = false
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
        case canonicalActionPath, impactSummary, credentialRef, credentialVersion
        case requesterScope, requesterHandle, pairingEpoch, manifestHash, paramsDigest
        case createdAt, deadlineAt, allowApprovedPrivate, readOnlyUnverified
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
        createdAt = try c.decode(Double.self, forKey: .createdAt)
        deadlineAt = try c.decode(Double.self, forKey: .deadlineAt)
        allowApprovedPrivate = try c.decodeIfPresent(Bool.self, forKey: .allowApprovedPrivate) ?? false
        readOnlyUnverified = try c.decodeIfPresent(Bool.self, forKey: .readOnlyUnverified) ?? false
    }
}

public struct EdgePendingResponse: Decodable, Sendable, Equatable {
    public let pending: [EdgePendingApproval]

    public init(pending: [EdgePendingApproval]) {
        self.pending = pending
    }
}

public enum EdgeDecision: String, Encodable, Sendable, Equatable {
    case approve
    case deny
}

public struct EdgeDecisionRequest: Encodable, Sendable, Equatable {
    public let decision: EdgeDecision
    public let grantTtlSec: Int?
    public let targetIdentity: String?
    public let allowApprovedPrivate: Bool?

    public init(
        decision: EdgeDecision,
        grantTtlSec: Int? = nil,
        targetIdentity: String? = nil,
        allowApprovedPrivate: Bool? = nil
    ) {
        self.decision = decision
        self.grantTtlSec = grantTtlSec
        self.targetIdentity = targetIdentity
        self.allowApprovedPrivate = allowApprovedPrivate
    }
}

public struct EdgeJobOutcome: Decodable, Sendable, Equatable {
    public let id: String
    public let executionState: String
    public let errorCode: String?

    public init(id: String, executionState: String, errorCode: String? = nil) {
        self.id = id
        self.executionState = executionState
        self.errorCode = errorCode
    }
}

public struct EdgeDecisionResponse: Decodable, Sendable, Equatable {
    public let job: EdgeJobOutcome
    public let grant: EdgeGrant?

    public init(job: EdgeJobOutcome, grant: EdgeGrant? = nil) {
        self.job = job
        self.grant = grant
    }
}

// MARK: - Approval Policy & Formatting (mirrors daemon/src/edge/jobs.ts & policy.ts)

public enum EdgeApprovalPolicy {
    public static let maxMutatingGrantTtlSec = 600
    public static let maxStandardGrantTtlSec = 86_400

    /// Mirrors `jobs.ts:650` and `policy.ts:155-172`:
    /// - Local PC network jobs (`providerId == "local"` && `targetOrigin != nil`) have `networkEpoch == null` and cannot create persistent grants.
    /// - Plaintext `http://` targets cannot create persistent grants.
    /// - Credential-bearing requests require `tls_sha256:` target identity pinning to create grants.
    public static func supportsGrant(for pending: EdgePendingApproval) -> Bool {
        if pending.providerId == "local", pending.targetOrigin != nil {
            return false
        }
        if let origin = pending.targetOrigin, origin.lowercased().hasPrefix("http://") {
            return false
        }
        if pending.credentialRef != "none", !(pending.targetIdentity?.hasPrefix("tls_sha256:") ?? false) {
            return false
        }
        return true
    }

    /// Preset TTL choices (in seconds) eligible for this request; empty when grants are disallowed.
    public static func grantTtlPresets(for pending: EdgePendingApproval) -> [Int] {
        guard supportsGrant(for: pending) else { return [] }
        switch pending.effectiveRisk {
        case .mutating:
            return [300, maxMutatingGrantTtlSec]
        case .observe, .scopedRead:
            return [300, 600, 3_600]
        }
    }

    /// Constructs a policy-compliant admin decision payload.
    /// `allowApprovedPrivate` is ONLY true when the owner explicitly opts in (`allowApprovedPrivate == true`),
    /// never defaulted on, and omitted on `deny`.
    public static func buildDecision(
        for pending: EdgePendingApproval,
        approve: Bool,
        grantTtlSec: Int? = nil,
        allowApprovedPrivate: Bool = false
    ) -> EdgeDecisionRequest {
        guard approve else {
            return EdgeDecisionRequest(decision: .deny, grantTtlSec: nil, targetIdentity: nil, allowApprovedPrivate: nil)
        }
        let sanitizedTtl: Int?
        if let ttl = grantTtlSec, ttl > 0, supportsGrant(for: pending) {
            let cap = pending.effectiveRisk == .mutating ? maxMutatingGrantTtlSec : maxStandardGrantTtlSec
            sanitizedTtl = min(ttl, cap)
        } else {
            sanitizedTtl = nil
        }
        // Only send allowApprovedPrivate: true when explicitly opted-in for a network target; otherwise explicitly false.
        let effectivePrivate = pending.targetOrigin != nil ? allowApprovedPrivate : false
        return EdgeDecisionRequest(
            decision: .approve,
            grantTtlSec: sanitizedTtl,
            targetIdentity: nil,
            allowApprovedPrivate: effectivePrivate
        )
    }

    public static func formatDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped >= 3_600, clamped % 3_600 == 0 {
            let h = clamped / 3_600
            return h == 1 ? "1 hour" : "\(h) hours"
        }
        if clamped >= 60, clamped % 60 == 0 {
            let m = clamped / 60
            return "\(m) min"
        }
        if clamped >= 60 {
            return "\(clamped / 60)m \(clamped % 60)s"
        }
        return "\(clamped)s"
    }

    public static func remainingText(deadlineAtMs: Double, now: Date = Date()) -> String {
        let remaining = Int(floor((deadlineAtMs / 1000.0) - now.timeIntervalSince1970))
        if remaining <= 0 { return "Expired" }
        return "\(formatDuration(seconds: remaining)) left"
    }

    public static func shortDigest(_ digest: String) -> String {
        guard digest.count > 20 else { return digest }
        return "\(digest.prefix(12))…\(digest.suffix(8))"
    }

    public static func explainError(_ error: Error) -> String {
        if case DaemonError.notSupported = error {
            return "The running daemon does not support Edge Tools yet."
        }
        if case DaemonError.http(let status, let message) = error {
            switch message {
            case "edge_expired":
                return "This approval request expired or was already decided."
            case "edge_denied":
                return "Action denied by Edge policy."
            case "edge_forbidden":
                return "Edge admin actions are restricted to this Mac and paired phones with explicit phone role."
            case "edge_not_found":
                return "The requested Edge item was not found."
            case "edge_disabled":
                return "Edge Tools are disabled on this device."
            case "edge_ssrf_blocked":
                return "Target blocked by private/LAN network protection."
            case "edge_conflict":
                return "Conflict updating Edge state; refreshed latest status."
            default:
                return status == 409 ? "Request is no longer pending (\(message))." : message
            }
        }
        return (error as? DaemonError)?.reason ?? error.localizedDescription
    }
}
