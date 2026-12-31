import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Wire Payloads for Phone-Only `/edge/*` Routes (packages/daemon/src/api/edge.ts)

/// Strictly non-PII hardware & OS metadata reported in `POST /edge/providers/register` (`#7603`, `#7620`).
/// Excluded from `manifestHash` — never contains serial numbers, UDIDs, IPs, SSIDs, or personal identifiers.
public struct EdgeDeviceInfo: Codable, Sendable, Equatable {
    public let deviceType: String
    public let model: String?
    public let osVersion: String?

    public init(deviceType: String, model: String? = nil, osVersion: String? = nil) {
        self.deviceType = deviceType
        self.model = Self.sanitize(model, maxLength: 80)
        self.osVersion = Self.sanitize(osVersion, maxLength: 64)
    }

    internal static func sanitize(_ raw: String?, maxLength: Int) -> String? {
        guard let raw else { return nil }
        let filtered = raw.unicodeScalars.filter {
            !$0.properties.isDefaultIgnorableCodePoint && !CharacterSet.controlCharacters.contains($0)
        }
        let trimmed = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxLength))
    }

    /// Non-PII hardware machine identifier via POSIX `uname().machine` (e.g. `"iPhone17,1"`, `"iPad16,3"`).
    internal static func hardwareMachineIdentifier() -> String? {
        var info = utsname()
        guard uname(&info) == 0 else { return nil }
        let machine = info.machine
        let cap = MemoryLayout.size(ofValue: machine)
        let raw = withUnsafePointer(to: machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: cap) {
                String(cString: $0)
            }
        }
        return sanitize(raw, maxLength: 80)
    }

    /// Formats `OperatingSystemVersion` as `"iOS x.y"` or `"iOS x.y.z"` (omitting `.0` patch).
    internal static func formatOSVersion(_ version: OperatingSystemVersion, prefix: String = "iOS") -> String {
        if version.patchVersion > 0 {
            return "\(prefix) \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        }
        return "\(prefix) \(version.majorVersion).\(version.minorVersion)"
    }

    /// Nonisolated helper for deterministic construction & unit testing across iPhone/iPad forms.
    public static func current(isPad: Bool?) -> EdgeDeviceInfo {
        let machine = hardwareMachineIdentifier()
        let resolvedIsPad: Bool
        if let isPad {
            resolvedIsPad = isPad
        } else if let m = machine?.lowercased(), m.hasPrefix("ipad") {
            resolvedIsPad = true
        } else {
            resolvedIsPad = false
        }
        let osVer = formatOSVersion(ProcessInfo.processInfo.operatingSystemVersion, prefix: "iOS")
        return EdgeDeviceInfo(
            deviceType: resolvedIsPad ? "ipad" : "iphone",
            model: machine,
            osVersion: osVer
        )
    }

    #if canImport(UIKit)
    @MainActor
    public static func current() -> EdgeDeviceInfo {
        current(isPad: UIDevice.current.userInterfaceIdiom == .pad)
    }
    #else
    public static func current() -> EdgeDeviceInfo {
        current(isPad: nil)
    }
    #endif
}

public struct EdgeRegisterBody: Encodable, Sendable {
    public let platform: String
    public let capabilities: [EdgeCapabilityManifest]
    public let canAcceptNewJob: Bool
    public let activeJobs: [EdgeActiveJobSummary]
    public let networkEpoch: String?
    public let deviceInfo: EdgeDeviceInfo?

    public init(
        platform: String = "ios",
        capabilities: [EdgeCapabilityManifest],
        canAcceptNewJob: Bool,
        activeJobs: [EdgeActiveJobSummary] = [],
        networkEpoch: String? = nil,
        deviceInfo: EdgeDeviceInfo? = nil
    ) {
        self.platform = platform
        self.capabilities = capabilities
        self.canAcceptNewJob = canAcceptNewJob
        self.activeJobs = activeJobs
        self.networkEpoch = networkEpoch
        self.deviceInfo = deviceInfo
    }

    private enum CodingKeys: String, CodingKey {
        case platform, capabilities, canAcceptNewJob, activeJobs, networkEpoch, deviceInfo
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(platform, forKey: .platform)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(canAcceptNewJob, forKey: .canAcceptNewJob)
        try c.encode(activeJobs, forKey: .activeJobs)
        try c.encode(networkEpoch, forKey: .networkEpoch)
        try c.encodeIfPresent(deviceInfo, forKey: .deviceInfo)
    }
}

public struct EdgeRegisteredProvider: Decodable, Sendable, Equatable {
    public let providerId: String
    public let pairingEpoch: String
    public let manifestHash: String

    public init(providerId: String, pairingEpoch: String, manifestHash: String) {
        self.providerId = providerId
        self.pairingEpoch = pairingEpoch
        self.manifestHash = manifestHash
    }
}

public struct EdgeRegisterReply: Decodable, Sendable, Equatable {
    public let provider: EdgeRegisteredProvider
}

public struct EdgeHeartbeatBody: Encodable, Sendable {
    public let pairingEpoch: String
    public let connectionEpoch: String
    public let canAcceptNewJob: Bool
    public let activeJobs: [EdgeActiveJobSummary]
    public let networkEpoch: String?

    public init(
        pairingEpoch: String,
        connectionEpoch: String,
        canAcceptNewJob: Bool,
        activeJobs: [EdgeActiveJobSummary] = [],
        networkEpoch: String? = nil
    ) {
        self.pairingEpoch = pairingEpoch
        self.connectionEpoch = connectionEpoch
        self.canAcceptNewJob = canAcceptNewJob
        self.activeJobs = activeJobs
        self.networkEpoch = networkEpoch
    }

    private enum CodingKeys: String, CodingKey {
        case pairingEpoch, connectionEpoch, canAcceptNewJob, activeJobs, networkEpoch
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pairingEpoch, forKey: .pairingEpoch)
        try c.encode(connectionEpoch, forKey: .connectionEpoch)
        try c.encode(canAcceptNewJob, forKey: .canAcceptNewJob)
        try c.encode(activeJobs, forKey: .activeJobs)
        try c.encode(networkEpoch, forKey: .networkEpoch)
    }
}

public struct EdgeHeartbeatReply: Decodable, Sendable, Equatable {
    public let ok: Bool
}

public struct EdgeNoticeAckReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let jobId: String
    public let deliveryState: EdgeDeliveryState
}

public struct EdgeApprovalBody: Encodable, Sendable {
    public let decision: String // "approve" | "deny"
    public let grantTtlSec: Int?
    public let snapshot: EdgeApprovalSnapshot?
    public let errorCode: String?

    public init(
        decision: String,
        grantTtlSec: Int? = nil,
        snapshot: EdgeApprovalSnapshot? = nil,
        errorCode: String? = nil
    ) {
        self.decision = decision
        self.grantTtlSec = grantTtlSec
        self.snapshot = snapshot
        self.errorCode = errorCode
    }
}

public struct EdgeApprovalReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let jobId: String
    public let executionState: EdgeExecutionState
    public let dispatchEpoch: Int
    public let lease: EdgeExecLease?
    public let grantId: String?
    public let grantExpiresAt: Int64?

    public init(
        ok: Bool,
        jobId: String,
        executionState: EdgeExecutionState,
        dispatchEpoch: Int,
        lease: EdgeExecLease? = nil,
        grantId: String? = nil,
        grantExpiresAt: Int64? = nil
    ) {
        self.ok = ok
        self.jobId = jobId
        self.executionState = executionState
        self.dispatchEpoch = dispatchEpoch
        self.lease = lease
        self.grantId = grantId
        self.grantExpiresAt = grantExpiresAt
    }
}

public struct EdgeClaimBody: Encodable, Sendable {
    public let dispatchEpoch: Int
    public let networkEpoch: String?

    public init(dispatchEpoch: Int, networkEpoch: String? = nil) {
        self.dispatchEpoch = dispatchEpoch
        self.networkEpoch = networkEpoch
    }
}

public struct EdgeClaimReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let jobId: String
    public let executionState: EdgeExecutionState
    public let lease: EdgeExecLease
    public let grantId: String?

    public init(
        ok: Bool,
        jobId: String,
        executionState: EdgeExecutionState,
        lease: EdgeExecLease,
        grantId: String? = nil
    ) {
        self.ok = ok
        self.jobId = jobId
        self.executionState = executionState
        self.lease = lease
        self.grantId = grantId
    }
}

public struct EdgeProgressBody: Encodable, Sendable {
    public let dispatchEpoch: Int
    public let step: EdgeProgressStep
    public init(dispatchEpoch: Int, step: EdgeProgressStep) {
        self.dispatchEpoch = dispatchEpoch
        self.step = step
    }
}

public struct EdgeProgressReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let jobId: String
    public let executionState: EdgeExecutionState
    public let lastCompletedStep: String?
}

public struct EdgeResultBody: Encodable, Sendable {
    public let dispatchEpoch: Int
    public let state: EdgeExecutionState
    public let result: [String: EdgeJSONValue]?
    public let errorCode: EdgeErrorCode?
    public let targetReachable: EdgeTargetReachableReport?

    public init(
        dispatchEpoch: Int,
        state: EdgeExecutionState,
        result: [String: EdgeJSONValue]? = nil,
        errorCode: EdgeErrorCode? = nil,
        targetReachable: EdgeTargetReachableReport? = nil
    ) {
        self.dispatchEpoch = dispatchEpoch
        self.state = state
        self.result = result
        self.errorCode = errorCode
        self.targetReachable = targetReachable
    }
}

public struct EdgeResultReply: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let deliveryAcked: Bool
    public let alreadyTerminal: Bool
    public let jobId: String
    public let executionState: EdgeExecutionState

    public init(ok: Bool, deliveryAcked: Bool, alreadyTerminal: Bool, jobId: String, executionState: EdgeExecutionState) {
        self.ok = ok
        self.deliveryAcked = deliveryAcked
        self.alreadyTerminal = alreadyTerminal
        self.jobId = jobId
        self.executionState = executionState
    }
}

/// Abstract client protocol for Edge backhaul routes so `EdgeRuntime` is 100% unit-testable without real sockets.
public protocol EdgeBackhaulAPI: Sendable {
    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider
    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply
    func edgePendingJobs() async throws -> EdgePendingResponse
    func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
    func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply
    func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply
    func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply
    func edgeClaimJob(jobId: String, dispatchEpoch: Int, networkEpoch: String?) async throws -> EdgeClaimReply
    func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply
    func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply
}

public extension EdgeBackhaulAPI {
    func edgeClaimJob(jobId: String, dispatchEpoch: Int, networkEpoch: String?) async throws -> EdgeClaimReply {
        try await edgeClaimJob(jobId: jobId, dispatchEpoch: dispatchEpoch)
    }
}

extension AgentSwitchAPI: EdgeBackhaulAPI {
    public func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        let reply: EdgeRegisterReply = try await post(["edge", "providers", "register"], body: body)
        return reply.provider
    }

    public func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply {
        try await post(["edge", "heartbeat"], body: body)
    }

    public func edgePendingJobs() async throws -> EdgePendingResponse {
        try await get(["edge", "jobs", "pending"], alone: true)
    }

    public func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let lease = try await endpoints.lease()
        let req = request(
            "GET",
            lease.endpoint,
            ["edge", "stream"],
            query: [URLQueryItem(name: "after", value: String(max(0, cursor)))],
            body: nil,
            accept: "text/event-stream",
            timeout: 300
        )
        let (response, stream): (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
        do {
            (response, stream) = try await transport.stream(req)
        } catch {
            await endpoints.reportFailure(lease)
            throw error
        }
        guard (200..<300).contains(response.statusCode) else {
            var errData = Data()
            do {
                for try await chunk in stream {
                    errData.append(chunk)
                    if errData.count >= 4096 { break }
                }
            } catch {}
            var codeMsg = "edge_stream_http_\(response.statusCode)"
            if let obj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any],
               let errStr = obj["error"] as? String, !errStr.isEmpty {
                codeMsg = errStr
            }
            throw APIError.http(status: response.statusCode, message: codeMsg)
        }
        return (response, stream)
    }

    public func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply {
        try await perform("POST", ["edge", "jobs", jobId, "notice-ack"], query: [], body: Data("{}".utf8))
    }

    public func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply {
        try await post(["edge", "jobs", jobId, "approval"], body: body)
    }

    public func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply {
        try await edgeClaimJob(jobId: jobId, dispatchEpoch: dispatchEpoch, networkEpoch: nil)
    }

    public func edgeClaimJob(jobId: String, dispatchEpoch: Int, networkEpoch: String?) async throws -> EdgeClaimReply {
        try await post(["edge", "jobs", jobId, "claim"], body: EdgeClaimBody(dispatchEpoch: dispatchEpoch, networkEpoch: networkEpoch))
    }

    public func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply {
        try await post(["edge", "jobs", jobId, "progress"], body: EdgeProgressBody(dispatchEpoch: dispatchEpoch, step: step))
    }

    public func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply {
        try await post(["edge", "jobs", jobId, "result"], body: body)
    }
}

public extension APIError {
    /// Extracts a fixed `EdgeErrorCode` if Daemon returned one in `HTTP` error body.
    var edgeErrorCode: EdgeErrorCode? {
        if case .http(_, let message) = self {
            return EdgeErrorCode(rawValue: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}
