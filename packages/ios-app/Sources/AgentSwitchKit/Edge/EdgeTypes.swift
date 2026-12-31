import CryptoKit
import Foundation

// MARK: - Fixed Safe Enums (docs/edge-tools-v0.md, packages/daemon/src/edge/types.ts)

/// Fixed safe error codes returned on remote `/edge/*` routes (18 items, never echo URLs, hostnames, params, or secrets).
public enum EdgeErrorCode: String, Codable, CaseIterable, Sendable, Hashable {
    case edgeDenied = "edge_denied"
    case edgeExpired = "edge_expired"
    case edgeSSRFBlocked = "edge_ssrf_blocked"
    case edgeRedirectBlocked = "edge_redirect_blocked"
    case edgeWithheld = "edge_withheld"
    case approvalUnavailable = "approval_unavailable"
    case edgeDisabled = "edge_disabled"
    case edgeUnauthorized = "edge_unauthorized"
    case edgeForbidden = "edge_forbidden"
    case edgeNotFound = "edge_not_found"
    case edgeConflict = "edge_conflict"
    case edgeBadRequest = "edge_bad_request"
    case edgeCapabilityUnavailable = "edge_capability_unavailable"
    case edgeStaleEpoch = "edge_stale_epoch"
    case edgeInternalError = "edge_internal_error"
    case edgeWifiUnavailable = "edge_wifi_unavailable"
    case edgeVpnLockdown = "edge_vpn_lockdown"
    case edgePermissionDenied = "edge_permission_denied"
    case edgeUnsupported = "edge_unsupported"
}

/// Fixed safe progress step codes (§1.3, #6637): arbitrary free-form step text is forbidden.
public enum EdgeProgressStep: String, Codable, CaseIterable, Sendable, Hashable {
    case started
    case executing
    case dnsResolved = "dns_resolved"
    case tcpConnected = "tcp_connected"
    case tlsVerified = "tls_verified"
    case requestSent = "request_sent"
    case responseReceived = "response_received"
    case redacting
    case uploading
    case reconciling
}

public enum EdgeRiskLevel: String, Codable, Sendable, Hashable, Comparable {
    case observe
    case scopedRead = "scoped_read"
    case mutating

    private var rank: Int {
        switch self {
        case .observe: 0
        case .scopedRead: 1
        case .mutating: 2
        }
    }

    public static func < (lhs: EdgeRiskLevel, rhs: EdgeRiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public enum EdgeRuntimeAvailabilityStatus: String, Codable, Sendable, Hashable {
    case available
    case needsUserAction = "needs_user_action"
    case unavailable
}

public struct EdgeCapabilityRuntimeAvailability: Codable, Sendable, Hashable {
    public let status: EdgeRuntimeAvailabilityStatus
    public let reason: String?

    public init(status: EdgeRuntimeAvailabilityStatus, reason: String? = nil) {
        self.status = status
        self.reason = reason
    }
}

public enum EdgeExecutionState: String, Codable, Sendable, Hashable {
    case pendingApproval = "pending_approval"
    case queued
    case accepted
    case running
    case reconciling
    case succeeded
    case failed
    case denied
    case canceled
    case expired
    case interrupted
    case unknown

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .denied, .canceled, .expired, .interrupted, .unknown: true
        case .pendingApproval, .queued, .accepted, .running, .reconciling: false
        }
    }
}

public enum EdgeDeliveryState: String, Codable, Sendable, Hashable {
    case pending
    case delivered
    case acked
}

public enum EdgeBackhaulState: String, Codable, Sendable, Hashable {
    case ready
    case unknown
    case offline
}

/// Structured Edge failure carrying only a fixed `EdgeErrorCode` for remote reporting and an optional local-only detail.
public struct EdgeFailure: Error, Equatable, Sendable, LocalizedError {
    public let code: EdgeErrorCode
    public let localDetail: String?
    public let responseReceived: Bool
    public let requestSent: Bool
    public let targetUnreachable: Bool
    public let localNetworkPolicyDenied: Bool

    public init(
        _ code: EdgeErrorCode,
        localDetail: String? = nil,
        responseReceived: Bool = false,
        requestSent: Bool = false,
        targetUnreachable: Bool = false,
        localNetworkPolicyDenied: Bool = false
    ) {
        self.code = code
        self.localDetail = localDetail
        self.responseReceived = responseReceived
        self.requestSent = requestSent || responseReceived
        self.targetUnreachable = targetUnreachable
        self.localNetworkPolicyDenied = localNetworkPolicyDenied
    }

    public var errorDescription: String? {
        localDetail ?? code.rawValue
    }
}

// MARK: - Canonical JSON & SHA-256 (ECMAScript / Daemon `canonicalJson` 1:1 parity)

/// Recursive JSON value supporting exact ECMAScript/V8 canonical serialization (UTF-16 key ordering,
/// unescaped `/`, exact Unicode scalar preservation, and ECMAScript number formatting).
public enum EdgeJSONValue: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([EdgeJSONValue])
    case object([String: EdgeJSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([EdgeJSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: EdgeJSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return Int(i)
        case .double(let d) where d.isFinite && d.rounded(.towardZero) == d: return Int(d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var objectValue: [String: EdgeJSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var arrayValue: [EdgeJSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
}

public enum EdgeCanonical {
    /// Deterministic JSON stringification matching Daemon `packages/daemon/src/edge/types.ts` `canonicalJson`:
    /// - Object keys sorted by UTF-16 code unit order (exact JS `<` semantics: `"abc" < "中文" < "😀" < "\u{E000}"`).
    /// - Strings preserve exact Unicode scalars without normalization and do NOT escape `/`.
    /// - Numbers follow ECMAScript `Number.prototype.toString(10)`.
    public static func json(_ value: EdgeJSONValue) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            return formatECMAScriptDouble(d)
        case .string(let s):
            return quoteString(s)
        case .array(let arr):
            return "[" + arr.map(json).joined(separator: ",") + "]"
        case .object(let dict):
            let sortedKeys = dict.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
            let parts = sortedKeys.map { "\(quoteString($0)):\(json(dict[$0]!))" }
            return "{" + parts.joined(separator: ",") + "}"
        }
    }

    public static func json(_ dict: [String: EdgeJSONValue]) -> String {
        json(.object(dict))
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ text: String) -> String {
        sha256Hex(Data(text.utf8))
    }

    /// Static-only manifest hash (§1.1, #6615): excludes dynamic `runtimeAvailability`, sorted by UTF-16 `id`.
    public static func manifestHash(for capabilities: [EdgeCapabilityManifest]) -> String {
        let sorted = capabilities.sorted { $0.id.utf16.lexicographicallyPrecedes($1.id.utf16) }
        let staticValues = sorted.map { $0.staticContractJSONValue }
        return sha256Hex(json(.array(staticValues)))
    }

    /// JSON string quoting matching `JSON.stringify` (never escapes `/`, preserves exact Unicode scalars).
    static func quoteString(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.utf8.count + 2)
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x0C: out += "\\f"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00 ..< 0x20:
                out += String(format: "\\u%04x", scalar.value)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    /// ECMAScript `Number.prototype.toString(10)` formatting matching V8 / RFC 8785 JCS.
    static func formatECMAScriptDouble(_ d: Double) -> String {
        guard d.isFinite else { return "null" }
        if d == 0 { return "0" }
        let negative = d < 0
        let absVal = abs(d)

        // Exact safe integer fast path (up to 2^53 - 1 = 9007199254740991)
        if absVal < 9_007_199_254_740_992.0, absVal.rounded(.towardZero) == absVal {
            return (negative ? "-" : "") + String(UInt64(absVal))
        }

        // Swift's `String(absVal)` uses shortest round-trip decimal representation (Grisu/Ryu).
        let raw = String(absVal)
        let (digits, exponent) = parseDecimalComponents(raw)
        let k = digits.count
        let n = exponent + k // value = 0.<digits> * 10^n

        let formatted: String
        if k <= n && n <= 21 {
            formatted = digits + String(repeating: "0", count: n - k)
        } else if 0 < n && n <= 21 {
            let split = digits.index(digits.startIndex, offsetBy: n)
            formatted = "\(digits[..<split]).\(digits[split...])"
        } else if -6 < n && n <= 0 {
            formatted = "0." + String(repeating: "0", count: -n) + digits
        } else {
            let expVal = n - 1
            let expSign = expVal >= 0 ? "+" : "-"
            let expStr = "e\(expSign)\(abs(expVal))"
            if k == 1 {
                formatted = digits + expStr
            } else {
                let first = digits.prefix(1)
                let rest = digits.dropFirst()
                formatted = "\(first).\(rest)\(expStr)"
            }
        }
        return negative ? "-\(formatted)" : formatted
    }

    private static func parseDecimalComponents(_ raw: String) -> (digits: String, exponent: Int) {
        let lower = raw.lowercased()
        let parts = lower.split(separator: "e", maxSplits: 1)
        let mantissa = String(parts[0])
        var exp = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0

        var digits: String
        if let dot = mantissa.firstIndex(of: ".") {
            let intPart = mantissa[..<dot]
            let fracPart = mantissa[mantissa.index(after: dot)...]
            exp -= fracPart.count
            digits = String(intPart) + String(fracPart)
        } else {
            digits = mantissa
        }

        // Strip leading zeros
        while digits.count > 1 && digits.first == "0" {
            digits.removeFirst()
        }
        // Strip trailing zeros and adjust exponent
        while digits.count > 1 && digits.last == "0" {
            digits.removeLast()
            exp += 1
        }
        return (digits, exp)
    }
}

// MARK: - Capability Manifest & Provider Contracts

public struct EdgeTargetSpec: Codable, Sendable, Hashable {
    public let required: Bool
    public let kind: String // "origin" | "host_port" | "none"
    public let schemes: [String]?
    public let identityPinning: [String]?

    public init(required: Bool, kind: String, schemes: [String]? = nil, identityPinning: [String]? = nil) {
        self.required = required
        self.kind = kind
        self.schemes = schemes
        self.identityPinning = identityPinning
    }

    var jsonValue: EdgeJSONValue {
        var obj: [String: EdgeJSONValue] = [
            "required": .bool(required),
            "kind": .string(kind),
        ]
        if let schemes { obj["schemes"] = .array(schemes.map { .string($0) }) }
        if let identityPinning { obj["identityPinning"] = .array(identityPinning.map { .string($0) }) }
        return .object(obj)
    }
}

public struct EdgeCapabilityLimits: Codable, Sendable, Hashable {
    public let maxTimeoutSec: Int
    public let maxRequestBytes: Int
    public let maxResponseBytes: Int

    public init(maxTimeoutSec: Int, maxRequestBytes: Int, maxResponseBytes: Int) {
        self.maxTimeoutSec = maxTimeoutSec
        self.maxRequestBytes = maxRequestBytes
        self.maxResponseBytes = maxResponseBytes
    }

    var jsonValue: EdgeJSONValue {
        .object([
            "maxTimeoutSec": .int(Int64(maxTimeoutSec)),
            "maxRequestBytes": .int(Int64(maxRequestBytes)),
            "maxResponseBytes": .int(Int64(maxResponseBytes)),
        ])
    }
}

public struct EdgeApprovalTemplate: Codable, Sendable, Hashable {
    public let action: String
    public let extraFields: [String]?

    public init(action: String, extraFields: [String]? = nil) {
        self.action = action
        self.extraFields = extraFields
    }

    var jsonValue: EdgeJSONValue {
        var obj: [String: EdgeJSONValue] = ["action": .string(action)]
        if let extraFields { obj["extraFields"] = .array(extraFields.map { .string($0) }) }
        return .object(obj)
    }
}

public struct EdgeCapabilityManifest: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let version: String
    public let title: String
    public let summary: String
    public let riskFloor: EdgeRiskLevel
    public let modes: [String]
    public let cancelable: Bool
    public let supportsStream: Bool
    public let targetSpec: EdgeTargetSpec
    public let authModes: [String]
    public let limits: EdgeCapabilityLimits
    public let runtimeAvailability: EdgeCapabilityRuntimeAvailability
    public let paramsSchema: [String: EdgeJSONValue]
    public let resultSchema: [String: EdgeJSONValue]
    public let approvalTemplate: EdgeApprovalTemplate

    public init(
        id: String,
        version: String,
        title: String,
        summary: String,
        riskFloor: EdgeRiskLevel,
        modes: [String],
        cancelable: Bool,
        supportsStream: Bool,
        targetSpec: EdgeTargetSpec,
        authModes: [String],
        limits: EdgeCapabilityLimits,
        runtimeAvailability: EdgeCapabilityRuntimeAvailability,
        paramsSchema: [String: EdgeJSONValue],
        resultSchema: [String: EdgeJSONValue],
        approvalTemplate: EdgeApprovalTemplate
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
        self.paramsSchema = paramsSchema
        self.resultSchema = resultSchema
        self.approvalTemplate = approvalTemplate
    }

    /// Static contract excluding dynamic `runtimeAvailability`, matching Daemon `computeManifestHash`.
    var staticContractJSONValue: EdgeJSONValue {
        .object([
            "id": .string(id),
            "version": .string(version),
            "title": .string(title),
            "summary": .string(summary),
            "riskFloor": .string(riskFloor.rawValue),
            "modes": .array(modes.map { .string($0) }),
            "cancelable": .bool(cancelable),
            "supportsStream": .bool(supportsStream),
            "targetSpec": targetSpec.jsonValue,
            "authModes": .array(authModes.map { .string($0) }),
            "limits": limits.jsonValue,
            "paramsSchema": .object(paramsSchema),
            "resultSchema": .object(resultSchema),
            "approvalTemplate": approvalTemplate.jsonValue,
        ])
    }
}

public struct EdgeActiveJobSummary: Codable, Sendable, Hashable {
    public let jobId: String
    public let resumable: Bool

    public init(jobId: String, resumable: Bool) {
        self.jobId = jobId
        self.resumable = resumable
    }
}

// MARK: - Pending Jobs, Approval Snapshot & ExecLease Single-Source Verification

/// Complete sanitized approval metadata delivered via `GET /edge/jobs/pending` or SSE notices (NEVER contains raw `params`).
public struct EdgePendingJob: Codable, Sendable, Hashable, Identifiable {
    public let jobId: String
    public let providerId: String
    public let pairingEpoch: String
    public let dispatchEpoch: Int
    public let execLeaseIssued: Bool
    public let capabilityId: String
    public let manifestHash: String
    public let requesterScope: String
    public let requesterHandle: String?
    public let targetOrigin: String?
    public let executionState: EdgeExecutionState
    public let deliveryState: EdgeDeliveryState
    public let cancelRequestedAt: Int64?
    public let createdAt: Int64
    public let deadlineAt: Int64

    // Sanitized approval context fields
    public let effectiveRisk: EdgeRiskLevel?
    public let method: String?
    public let targetIdentity: String?
    public let canonicalActionPath: String?
    public let impactSummary: String?
    public let credentialRef: String?
    public let credentialVersion: String?
    public let paramsDigest: String?
    public let readOnlyUnverified: Bool?
    public let grantId: String?

    public var id: String { jobId }

    public init(
        jobId: String,
        providerId: String,
        pairingEpoch: String,
        dispatchEpoch: Int,
        execLeaseIssued: Bool = false,
        capabilityId: String,
        manifestHash: String,
        requesterScope: String,
        requesterHandle: String? = nil,
        targetOrigin: String? = nil,
        executionState: EdgeExecutionState,
        deliveryState: EdgeDeliveryState = .pending,
        cancelRequestedAt: Int64? = nil,
        createdAt: Int64,
        deadlineAt: Int64,
        effectiveRisk: EdgeRiskLevel? = nil,
        method: String? = nil,
        targetIdentity: String? = nil,
        canonicalActionPath: String? = nil,
        impactSummary: String? = nil,
        credentialRef: String? = nil,
        credentialVersion: String? = nil,
        paramsDigest: String? = nil,
        readOnlyUnverified: Bool? = nil,
        grantId: String? = nil
    ) {
        self.jobId = jobId
        self.providerId = providerId
        self.pairingEpoch = pairingEpoch
        self.dispatchEpoch = dispatchEpoch
        self.execLeaseIssued = execLeaseIssued
        self.capabilityId = capabilityId
        self.manifestHash = manifestHash
        self.requesterScope = requesterScope
        self.requesterHandle = requesterHandle
        self.targetOrigin = targetOrigin
        self.executionState = executionState
        self.deliveryState = deliveryState
        self.cancelRequestedAt = cancelRequestedAt
        self.createdAt = createdAt
        self.deadlineAt = deadlineAt
        self.effectiveRisk = effectiveRisk
        self.method = method
        self.targetIdentity = targetIdentity
        self.canonicalActionPath = canonicalActionPath
        self.impactSummary = impactSummary
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.paramsDigest = paramsDigest
        self.readOnlyUnverified = readOnlyUnverified
        self.grantId = grantId
    }

    public var resolvedRisk: EdgeRiskLevel { effectiveRisk ?? .scopedRead }
    public var resolvedCredentialRef: String { credentialRef ?? "none" }
    public var resolvedCredentialVersion: String { credentialVersion ?? "none" }
    public var resolvedActionPath: String { canonicalActionPath ?? "/" }
    public var resolvedImpactSummary: String { impactSummary ?? capabilityId }

    private enum CodingKeys: String, CodingKey {
        case jobId, providerId, pairingEpoch, dispatchEpoch, execLeaseIssued, capabilityId, manifestHash
        case requesterScope, requesterHandle, targetOrigin, executionState, deliveryState, cancelRequestedAt
        case createdAt, deadlineAt, effectiveRisk, method, targetIdentity, canonicalActionPath, impactSummary
        case credentialRef, credentialVersion, paramsDigest, readOnlyUnverified, grantId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decode(String.self, forKey: .jobId)
        providerId = try c.decode(String.self, forKey: .providerId)
        pairingEpoch = try c.decode(String.self, forKey: .pairingEpoch)
        dispatchEpoch = (try? c.decodeIfPresent(Int.self, forKey: .dispatchEpoch)) ?? 0
        execLeaseIssued = (try? c.decodeIfPresent(Bool.self, forKey: .execLeaseIssued)) ?? false
        capabilityId = try c.decode(String.self, forKey: .capabilityId)
        manifestHash = try c.decode(String.self, forKey: .manifestHash)
        requesterScope = try c.decode(String.self, forKey: .requesterScope)
        requesterHandle = try? c.decodeIfPresent(String.self, forKey: .requesterHandle)
        targetOrigin = try? c.decodeIfPresent(String.self, forKey: .targetOrigin)
        executionState = try c.decode(EdgeExecutionState.self, forKey: .executionState)
        deliveryState = (try? c.decodeIfPresent(EdgeDeliveryState.self, forKey: .deliveryState)) ?? .pending
        cancelRequestedAt = try? c.decodeIfPresent(Int64.self, forKey: .cancelRequestedAt)
        createdAt = (try? c.decodeIfPresent(Int64.self, forKey: .createdAt)) ?? 0
        deadlineAt = try c.decode(Int64.self, forKey: .deadlineAt)
        effectiveRisk = try? c.decodeIfPresent(EdgeRiskLevel.self, forKey: .effectiveRisk)
        method = try? c.decodeIfPresent(String.self, forKey: .method)
        targetIdentity = try? c.decodeIfPresent(String.self, forKey: .targetIdentity)
        canonicalActionPath = try? c.decodeIfPresent(String.self, forKey: .canonicalActionPath)
        impactSummary = try? c.decodeIfPresent(String.self, forKey: .impactSummary)
        credentialRef = try? c.decodeIfPresent(String.self, forKey: .credentialRef)
        credentialVersion = try? c.decodeIfPresent(String.self, forKey: .credentialVersion)
        paramsDigest = try? c.decodeIfPresent(String.self, forKey: .paramsDigest)
        readOnlyUnverified = try? c.decodeIfPresent(Bool.self, forKey: .readOnlyUnverified)
        grantId = try? c.decodeIfPresent(String.self, forKey: .grantId)
    }
}

public struct EdgePendingResponse: Codable, Sendable, Equatable {
    public let snapshot: Bool
    public let cursor: Int
    public let pairingEpoch: String
    public let jobs: [EdgePendingJob]

    public init(snapshot: Bool, cursor: Int, pairingEpoch: String, jobs: [EdgePendingJob]) {
        self.snapshot = snapshot
        self.cursor = cursor
        self.pairingEpoch = pairingEpoch
        self.jobs = jobs
    }
}

/// Complete required frozen approval snapshot submitted in `POST /edge/jobs/:id/approval` (§2.2, #6636, #6646, #6648).
public struct EdgeApprovalSnapshot: Codable, Sendable, Equatable {
    public let requesterScope: String
    public let pairingEpoch: String
    public let networkEpoch: String?
    public let providerId: String
    public let capabilityId: String
    public let manifestHash: String
    public let targetOrigin: String?
    public let targetIdentity: String?
    public let paramsDigest: String
    public let credentialRef: String
    public let credentialVersion: String
    public let expiresAt: Int64

    public init(
        requesterScope: String,
        pairingEpoch: String,
        networkEpoch: String?,
        providerId: String,
        capabilityId: String,
        manifestHash: String,
        targetOrigin: String?,
        targetIdentity: String?,
        paramsDigest: String,
        credentialRef: String,
        credentialVersion: String,
        expiresAt: Int64
    ) {
        self.requesterScope = requesterScope
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.providerId = providerId
        self.capabilityId = capabilityId
        self.manifestHash = manifestHash
        self.targetOrigin = targetOrigin
        self.targetIdentity = targetIdentity
        self.paramsDigest = paramsDigest
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.expiresAt = expiresAt
    }

    private enum CodingKeys: String, CodingKey {
        case requesterScope, pairingEpoch, networkEpoch, providerId, capabilityId, manifestHash
        case targetOrigin, targetIdentity, paramsDigest, credentialRef, credentialVersion, expiresAt
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requesterScope, forKey: .requesterScope)
        try c.encode(pairingEpoch, forKey: .pairingEpoch)
        try c.encode(networkEpoch, forKey: .networkEpoch)
        try c.encode(providerId, forKey: .providerId)
        try c.encode(capabilityId, forKey: .capabilityId)
        try c.encode(manifestHash, forKey: .manifestHash)
        try c.encode(targetOrigin, forKey: .targetOrigin)
        try c.encode(targetIdentity, forKey: .targetIdentity)
        try c.encode(paramsDigest, forKey: .paramsDigest)
        try c.encode(credentialRef, forKey: .credentialRef)
        try c.encode(credentialVersion, forKey: .credentialVersion)
        try c.encode(expiresAt, forKey: .expiresAt)
    }
}

/// Server-issued one-time execution permit (§1.1, §1.3, #6641, #6649, #6661).
/// Execution MUST verify `SHA-256(UTF8(canonicalParamsJson)) == savedParamsDigest` and parse ONLY `canonicalParamsJson`.
public struct EdgeExecLease: Codable, Sendable, Equatable {
    public let jobId: String
    public let approvalDigest: String
    public let pairingEpoch: String
    public let networkEpoch: String?
    public let dispatchEpoch: Int
    public let leaseExpiresAt: Int64
    public let params: [String: EdgeJSONValue]?
    public let canonicalParamsJson: String?

    public init(
        jobId: String,
        approvalDigest: String,
        pairingEpoch: String,
        networkEpoch: String? = nil,
        dispatchEpoch: Int,
        leaseExpiresAt: Int64,
        params: [String: EdgeJSONValue]? = nil,
        canonicalParamsJson: String? = nil
    ) {
        self.jobId = jobId
        self.approvalDigest = approvalDigest
        self.pairingEpoch = pairingEpoch
        self.networkEpoch = networkEpoch
        self.dispatchEpoch = dispatchEpoch
        self.leaseExpiresAt = leaseExpiresAt
        self.params = params
        self.canonicalParamsJson = canonicalParamsJson
    }

    /// Single-source verification and parsing (#6641 / #6649 / #6661 / #6737 / #6744):
    /// 1. Validates `jobId`, `pairingEpoch`, optional `expectedNetworkEpoch` (exact raw match for network jobs),
    ///    optional `expectedDispatchEpoch`, and `leaseExpiresAt > nowMs`.
    /// 2. Requires non-empty `canonicalParamsJson`.
    /// 3. Compares `SHA-256(UTF8(canonicalParamsJson))` byte-for-byte with `savedParamsDigest`.
    /// 4. Parses ONLY `canonicalParamsJson` (NEVER reading `lease.params`).
    public func verifyAndParseParams(
        expectedJobId: String,
        expectedPairingEpoch: String,
        expectedNetworkEpoch: String? = nil,
        expectedDispatchEpoch: Int? = nil,
        savedParamsDigest: String,
        nowMs: Int64
    ) throws -> [String: EdgeJSONValue] {
        guard jobId == expectedJobId else {
            throw EdgeFailure(.edgeConflict, localDetail: "lease jobId mismatch")
        }
        guard pairingEpoch == expectedPairingEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "lease pairingEpoch mismatch")
        }
        if let expectedNetworkEpoch {
            guard let leaseNet = networkEpoch,
                  !leaseNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  leaseNet == expectedNetworkEpoch else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "lease missing or mismatched networkEpoch")
            }
        }
        if let expectedDispatchEpoch, dispatchEpoch != expectedDispatchEpoch {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "lease dispatchEpoch mismatch")
        }
        guard leaseExpiresAt > nowMs else {
            throw EdgeFailure(.edgeExpired, localDetail: "exec lease expired before execution")
        }
        guard let canonical = canonicalParamsJson, !canonical.isEmpty else {
            throw EdgeFailure(.edgeConflict, localDetail: "lease missing canonicalParamsJson")
        }
        let expectedDigest = savedParamsDigest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expectedDigest.isEmpty else {
            throw EdgeFailure(.edgeConflict, localDetail: "missing saved paramsDigest")
        }
        let actualDigest = EdgeCanonical.sha256Hex(canonical)
        guard actualDigest == expectedDigest else {
            throw EdgeFailure(.edgeConflict, localDetail: "canonicalParamsJson SHA-256 mismatch")
        }
        let data = Data(canonical.utf8)
        let decoded: EdgeJSONValue
        do {
            decoded = try JSONDecoder().decode(EdgeJSONValue.self, from: data)
        } catch {
            throw EdgeFailure(.edgeBadRequest, localDetail: "canonicalParamsJson is not valid JSON")
        }
        guard case .object(let dict) = decoded else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "canonicalParamsJson must be a JSON object")
        }
        return dict
    }
}

// MARK: - SSE Events

public struct EdgeHeartbeatEvent: Codable, Sendable, Equatable {
    public let deviceId: String
    public let pairingEpoch: String
    public let connectionEpoch: String
    public let ts: Int64
}

public struct EdgeGapEvent: Codable, Sendable, Equatable {
    public let cursor: Int
    public let pairingEpoch: String
    public let requireFullReconcile: Bool
}

/// Envelope emitted by `GET /edge/stream` for sequenced device events (`EdgeEventRow` in Daemon).
public struct EdgeEventEnvelope: Codable, Sendable, Equatable {
    public let seq: Int
    public let deviceId: String
    public let pairingEpoch: String
    public let eventType: String
    public let jobId: String?
    public let payload: [String: EdgeJSONValue]
    public let createdAt: Int64
}

public enum EdgeConstants {
    public static let maxResultBytes = 512 * 1024
    public static let hardRedactCapBytes = 4 * 1024 * 1024
    public static let maxMutatingGrantTTLSec = 10 * 60
    public static let maxScopedReadGrantTTLSec = 30 * 60
}
