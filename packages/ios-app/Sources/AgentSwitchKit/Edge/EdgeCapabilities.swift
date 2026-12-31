import Foundation

/// Sanitized local network path observation (`mobile.net.path`, §2.1, §3.2):
/// NEVER exposes SSID, BSSID, MAC addresses, or requests Location permission, and NEVER performs implicit external probing.
public struct EdgeNetworkPathSnapshot: Sendable, Equatable {
    public let status: String // "satisfied" | "unsatisfied" | "requires_connection"
    public let interfaceTypes: [String] // e.g. ["wifi"], ["cellular"], ["wired"]
    public let isExpensive: Bool
    public let isConstrained: Bool
    public let supportsIPv4: Bool
    public let supportsIPv6: Bool
    public let networkEpoch: String?
    public let observedAtMs: Int64
    public let backhaulReady: EdgeBackhaulState
    public let localNetworkPermission: EdgeLocalNetworkAvailability
    public let wifi: EdgeWifiInterfaceInfo?

    public init(
        status: String,
        interfaceTypes: [String],
        isExpensive: Bool,
        isConstrained: Bool,
        supportsIPv4: Bool,
        supportsIPv6: Bool,
        networkEpoch: String?,
        observedAtMs: Int64,
        backhaulReady: EdgeBackhaulState,
        localNetworkPermission: EdgeLocalNetworkAvailability = .undetermined,
        wifi: EdgeWifiInterfaceInfo? = nil
    ) {
        self.status = status
        self.interfaceTypes = interfaceTypes
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
        self.networkEpoch = networkEpoch
        self.observedAtMs = observedAtMs
        self.backhaulReady = backhaulReady
        self.localNetworkPermission = localNetworkPermission
        self.wifi = wifi
    }
}

/// Three-state local network availability per Apple TN3179 (§1.2, §1.4, §3.2).
public enum EdgeLocalNetworkAvailability: String, Sendable, Equatable {
    case undetermined
    case granted
    case denied

    public var runtimeAvailability: EdgeCapabilityRuntimeAvailability {
        switch self {
        case .granted:
            return EdgeCapabilityRuntimeAvailability(status: .available)
        case .undetermined:
            return EdgeCapabilityRuntimeAvailability(
                status: .needsUserAction,
                reason: "ios_local_network_permission_undetermined"
            )
        case .denied:
            return EdgeCapabilityRuntimeAvailability(
                status: .unavailable,
                reason: "permission_denied"
            )
        }
    }
}

/// Static mobile capability catalog (`mobile.net.path`, `mobile.net.tcp_batch`, `mobile.net.tcp`, `mobile.net.dns`,
/// `mobile.net.udp`, `mobile.net.diag`, `mobile.net.http`).
/// Static contract fields are immutable; only `runtimeAvailability` varies dynamically (excluded from `manifestHash`).
public enum EdgeMobileCapabilities {
    public static let pathId = "mobile.net.path"
    public static let tcpBatchId = "mobile.net.tcp_batch"
    public static let tcpId = "mobile.net.tcp"
    public static let dnsId = "mobile.net.dns"
    public static let udpId = "mobile.net.udp"
    public static let diagId = "mobile.net.diag"
    public static let httpId = "mobile.net.http"

    /// Capabilities strictly limited to `authModes: ["none"]` with no persistent TTL grants (§1.3).
    public static func isRawL4NoCredentialOnly(_ capabilityId: String) -> Bool {
        switch capabilityId {
        case tcpBatchId, tcpId, dnsId, udpId: true
        default: false
        }
    }

    /// Capabilities that actively dial the phone's network and must cancel on network switch / local network denial.
    public static func isNetworkProbeCapability(_ capabilityId: String) -> Bool {
        switch capabilityId {
        case tcpBatchId, tcpId, dnsId, udpId, diagId, httpId: true
        default: false
        }
    }

    /// True whenever a capability requires Local Network permission check + non-empty `networkEpoch` binding
    /// across approval submission, saved snapshot, network-switch invalidation, claim, and pre-exec verification (#7864).
    public static func requiresNetworkBinding(capabilityId: String, targetOrigin: String?) -> Bool {
        (targetOrigin?.isEmpty == false) || isNetworkProbeCapability(capabilityId)
    }

    public static func manifests(localNetwork: EdgeLocalNetworkAvailability) -> [EdgeCapabilityManifest] {
        let netAvailability = localNetwork.runtimeAvailability
        return [
            EdgeCapabilityManifest(
                id: pathId,
                version: "1",
                title: "Mobile Network Path",
                summary: "Report already-observed network interface types, non-PII Wi-Fi subnet/VPN metadata, OS local network permission, and backhaul health without probing.",
                riskFloor: .observe,
                modes: ["oneshot"],
                cancelable: false,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(required: false, kind: "none"),
                authModes: ["none"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 5, maxRequestBytes: 1024, maxResponseBytes: 16_384),
                runtimeAvailability: EdgeCapabilityRuntimeAvailability(status: .available),
                paramsSchema: [
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "status": .object(["type": .string("string")]),
                        "interfaceTypes": .object(["type": .string("array")]),
                        "isExpensive": .object(["type": .string("boolean")]),
                        "isConstrained": .object(["type": .string("boolean")]),
                        "supportsIPv4": .object(["type": .string("boolean")]),
                        "supportsIPv6": .object(["type": .string("boolean")]),
                        "networkEpoch": .object(["type": .array([.string("string"), .string("null")])]),
                        "observedAt": .object(["type": .string("number")]),
                        "backhaulReady": .object(["type": .string("string")]),
                        "localNetworkPermission": .object(["type": .string("string")]),
                        "wifi": .object(["type": .array([.string("object"), .string("null")])]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Inspect observed mobile network path summary",
                    extraFields: ["impactSummary"]
                )
            ),
            EdgeCapabilityManifest(
                id: tcpBatchId,
                version: "1",
                title: "Mobile LAN TCP Batch Probe",
                summary: "Probe up to 256 literal IP:port targets inside the phone's active private Wi-Fi subnet with hard ACLs, bounded concurrency, optional banner grab, and optional TLS leaf SHA-256 fingerprint.",
                riskFloor: .scopedRead,
                modes: ["oneshot"],
                cancelable: true,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(required: false, kind: "none"),
                authModes: ["none"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 20, maxRequestBytes: 32_768, maxResponseBytes: 262_144),
                runtimeAvailability: netAvailability,
                paramsSchema: [
                    "type": .string("object"),
                    "required": .array([.string("targets")]),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "targets": .object([
                            "type": .string("array"),
                            "minItems": .int(1),
                            "maxItems": .int(256),
                            "items": .object([
                                "type": .string("object"),
                                "required": .array([.string("ip"), .string("port")]),
                                "additionalProperties": .bool(false),
                                "properties": .object([
                                    "ip": .object(["type": .string("string"), "minLength": .int(3), "maxLength": .int(64)]),
                                    "port": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(65_535)]),
                                ]),
                            ]),
                        ]),
                        "timeoutMs": .object(["type": .string("integer"), "minimum": .int(150), "maximum": .int(2000)]),
                        "concurrency": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(32)]),
                        "grabBannerBytes": .object(["type": .string("integer"), "minimum": .int(0), "maximum": .int(512)]),
                        "probeTls": .object(["type": .string("boolean")]),
                    ]),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "networkEpoch": .object(["type": .array([.string("string"), .string("null")])]),
                        "wifiCidr": .object(["type": .array([.string("string"), .string("null")])]),
                        "durationMs": .object(["type": .string("number")]),
                        "completedCount": .object(["type": .string("number")]),
                        "totalCount": .object(["type": .string("number")]),
                        "truncated": .object(["type": .string("boolean")]),
                        "truncationReason": .object(["type": .string("string")]),
                        "results": .object(["type": .string("array")]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Probe LAN TCP targets on active Wi-Fi subnet",
                    extraFields: ["impactSummary"]
                )
            ),
            EdgeCapabilityManifest(
                id: tcpId,
                version: "1",
                title: "Mobile Scoped TCP/TLS Exchange",
                summary: "Open one SSRF-guarded TCP or TLS connection to a host:port target (binding physical Wi-Fi for private LAN destinations) and run up to 4 bounded request/response exchanges.",
                riskFloor: .scopedRead,
                modes: ["oneshot"],
                cancelable: true,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(
                    required: true,
                    kind: "host_port",
                    identityPinning: ["tls_sha256"]
                ),
                authModes: ["none"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 15, maxRequestBytes: 65_536, maxResponseBytes: 65_536),
                runtimeAvailability: netAvailability,
                paramsSchema: [
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "tls": .object(["type": .string("boolean")]),
                        "sni": .object(["type": .string("string"), "maxLength": .int(253)]),
                        "expectedTlsIdentity": .object(["type": .string("string"), "maxLength": .int(128)]),
                        "connectTimeoutMs": .object(["type": .string("integer"), "minimum": .int(150), "maximum": .int(10_000)]),
                        "exchanges": .object([
                            "type": .string("array"),
                            "maxItems": .int(4),
                            "items": .object([
                                "type": .string("object"),
                                "additionalProperties": .bool(false),
                                "properties": .object([
                                    "sendBase64": .object(["type": .string("string"), "maxLength": .int(87_384)]),
                                    "readMaxBytes": .object(["type": .string("integer"), "minimum": .int(0), "maximum": .int(65_536)]),
                                    "readTimeoutMs": .object(["type": .string("integer"), "minimum": .int(50), "maximum": .int(10_000)]),
                                    "delimiterBase64": .object(["type": .string("string"), "maxLength": .int(128)]),
                                    "idleMs": .object(["type": .string("integer"), "minimum": .int(20), "maximum": .int(3000)]),
                                ]),
                            ]),
                        ]),
                    ]),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "connected": .object(["type": .string("boolean")]),
                        "status": .object(["type": .string("string")]),
                        "connectedIp": .object(["type": .string("string")]),
                        "port": .object(["type": .string("number")]),
                        "connectMs": .object(["type": .string("number")]),
                        "tlsMs": .object(["type": .array([.string("number"), .string("null")])]),
                        "tlsIdentity": .object(["type": .array([.string("string"), .string("null")])]),
                        "exchanges": .object(["type": .string("array")]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Run scoped TCP/TLS exchange with {{target.origin}}",
                    extraFields: ["impactSummary"]
                )
            ),
            EdgeCapabilityManifest(
                id: dnsId,
                version: "1",
                title: "Mobile Unicast DNS Query",
                summary: "Send unicast RFC 1035 DNS queries (A, AAAA, PTR, SRV, TXT, CNAME) over UDP/TCP with automatic TC=1 fallback and physical Wi-Fi binding for private resolvers.",
                riskFloor: .scopedRead,
                modes: ["oneshot"],
                cancelable: true,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(required: false, kind: "none"),
                authModes: ["none"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 10, maxRequestBytes: 4096, maxResponseBytes: 32_768),
                runtimeAvailability: netAvailability,
                paramsSchema: [
                    "type": .string("object"),
                    "required": .array([.string("name")]),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "name": .object(["type": .string("string"), "minLength": .int(1), "maxLength": .int(253)]),
                        "recordTypes": .object([
                            "type": .string("array"),
                            "minItems": .int(1),
                            "maxItems": .int(6),
                            "items": .object([
                                "type": .string("string"),
                                "enum": .array([.string("A"), .string("AAAA"), .string("PTR"), .string("SRV"), .string("TXT"), .string("CNAME")]),
                            ]),
                        ]),
                        "server": .object(["type": .string("string"), "minLength": .int(3), "maxLength": .int(64)]),
                        "transport": .object(["type": .string("string"), "enum": .array([.string("udp"), .string("tcp")])]),
                        "timeoutMs": .object(["type": .string("integer"), "minimum": .int(200), "maximum": .int(5000)]),
                    ]),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "server": .object(["type": .string("string")]),
                        "transport": .object(["type": .string("string")]),
                        "name": .object(["type": .string("string")]),
                        "durationMs": .object(["type": .string("number")]),
                        "queries": .object(["type": .string("array")]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Run unicast DNS query from phone network",
                    extraFields: ["impactSummary"]
                )
            ),
            EdgeCapabilityManifest(
                id: udpId,
                version: "1",
                title: "Mobile Unicast UDP Probe",
                summary: "Send one unicast UDP datagram (1..1400 bytes) to a host:port target (blocking multicast/broadcast, binding physical Wi-Fi for private destinations) and optionally read one response.",
                riskFloor: .scopedRead,
                modes: ["oneshot"],
                cancelable: true,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(required: true, kind: "host_port"),
                authModes: ["none"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 10, maxRequestBytes: 4096, maxResponseBytes: 16_384),
                runtimeAvailability: netAvailability,
                paramsSchema: [
                    "type": .string("object"),
                    "required": .array([.string("payloadBase64")]),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "payloadBase64": .object(["type": .string("string"), "minLength": .int(1), "maxLength": .int(2048)]),
                        "readTimeoutMs": .object(["type": .string("integer"), "minimum": .int(100), "maximum": .int(5000)]),
                        "maxResponseBytes": .object(["type": .string("integer"), "minimum": .int(0), "maximum": .int(8192)]),
                    ]),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "status": .object(["type": .string("string")]),
                        "connectedIp": .object(["type": .string("string")]),
                        "port": .object(["type": .string("number")]),
                        "rttMs": .object(["type": .string("number")]),
                        "receivedBase64": .object(["type": .array([.string("string"), .string("null")])]),
                        "peerIp": .object(["type": .array([.string("string"), .string("null")])]),
                        "peerPort": .object(["type": .array([.string("number"), .string("null")])]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Send unicast UDP datagram to {{target.origin}}",
                    extraFields: ["impactSummary"]
                )
            ),
            EdgeCapabilityManifest(
                id: diagId,
                version: "1",
                title: "Mobile Network Diagnostic",
                summary: "Perform SSRF-guarded DNS, TCP, and TLS certificate SHA-256 diagnostic from the phone's current network.",
                riskFloor: .scopedRead,
                modes: ["oneshot"],
                cancelable: true,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(
                    required: true,
                    kind: "origin",
                    schemes: ["https", "http"],
                    identityPinning: ["tls_sha256"]
                ),
                authModes: ["none"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 30, maxRequestBytes: 4096, maxResponseBytes: 65_536),
                runtimeAvailability: netAvailability,
                paramsSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "timeoutSec": .object([
                            "type": .string("number"),
                            "minimum": .int(1),
                            "maximum": .int(30),
                        ]),
                    ]),
                    "additionalProperties": .bool(false),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "origin": .object(["type": .string("string")]),
                        "resolvedIps": .object(["type": .string("array")]),
                        "connectedIp": .object(["type": .string("string")]),
                        "port": .object(["type": .string("number")]),
                        "dnsMs": .object(["type": .string("number")]),
                        "tcpMs": .object(["type": .string("number")]),
                        "tlsMs": .object(["type": .array([.string("number"), .string("null")])]),
                        "tlsIdentity": .object(["type": .array([.string("string"), .string("null")])]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Diagnose DNS/TCP/TLS connectivity to {{target.origin}}",
                    extraFields: ["impactSummary"]
                )
            ),
            EdgeCapabilityManifest(
                id: httpId,
                version: "1",
                title: "Mobile Scoped HTTPS Request",
                summary: "Send one authorized HTTPS request on the phone's field network with zero redirects and local redaction.",
                riskFloor: .scopedRead,
                modes: ["oneshot"],
                cancelable: true,
                supportsStream: false,
                targetSpec: EdgeTargetSpec(
                    required: true,
                    kind: "origin",
                    schemes: ["https", "http"],
                    identityPinning: ["tls_sha256"]
                ),
                authModes: ["none", "local_device_secret"],
                limits: EdgeCapabilityLimits(maxTimeoutSec: 30, maxRequestBytes: 65_536, maxResponseBytes: EdgeConstants.maxResultBytes),
                runtimeAvailability: netAvailability,
                paramsSchema: [
                    "type": .string("object"),
                    "required": .array([.string("method"), .string("path")]),
                    "properties": .object([
                        "method": .object(["type": .string("string"), "enum": .array([.string("GET"), .string("HEAD"), .string("POST"), .string("PUT"), .string("PATCH"), .string("DELETE")])]),
                        "path": .object(["type": .string("string"), "minLength": .int(1), "maxLength": .int(2048)]),
                        "headers": .object(["type": .string("object")]),
                        "body": .object(["type": .string("string"), "maxLength": .int(65_536)]),
                        "expectedTlsIdentity": .object(["type": .string("string")]),
                        "credentialRef": .object(["type": .string("string")]),
                        "authScheme": .object(["type": .string("string"), "enum": .array([.string("bearer"), .string("basic")])]),
                    ]),
                    "additionalProperties": .bool(false),
                ],
                resultSchema: [
                    "type": .string("object"),
                    "properties": .object([
                        "status": .object(["type": .string("number")]),
                        "headers": .object(["type": .string("object")]),
                        "body": .object(["type": .string("string")]),
                        "connectedIp": .object(["type": .string("string")]),
                        "tlsIdentity": .object(["type": .array([.string("string"), .string("null")])]),
                        "redirectBlocked": .object(["type": .string("boolean")]),
                        "redactedCount": .object(["type": .string("number")]),
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Send {{method}} request to {{target.origin}}{{path}}",
                    extraFields: ["impactSummary"]
                )
            ),
        ]
    }
}

/// Execution context passed to `EdgeCapabilityExecutor` after `ExecLease` single-source verification succeeds.
public struct EdgeExecutionContext: Sendable {
    public let jobId: String
    public let capabilityId: String
    public let targetOrigin: String?
    public let targetIdentity: String?
    public let credentialRef: String
    public let credentialVersion: String
    public let allowApprovedPrivate: Bool
    public let params: [String: EdgeJSONValue]
    public let timeoutSec: TimeInterval
    public let networkEpoch: String?
    public let preWriteCheck: (@Sendable () async throws -> Void)?
    public let onBeforeSend: (@Sendable () async throws -> Void)?

    public init(
        jobId: String,
        capabilityId: String,
        targetOrigin: String?,
        targetIdentity: String?,
        credentialRef: String,
        credentialVersion: String,
        allowApprovedPrivate: Bool,
        params: [String: EdgeJSONValue],
        timeoutSec: TimeInterval = 20,
        networkEpoch: String?,
        preWriteCheck: (@Sendable () async throws -> Void)? = nil,
        onBeforeSend: (@Sendable () async throws -> Void)? = nil
    ) {
        self.jobId = jobId
        self.capabilityId = capabilityId
        self.targetOrigin = targetOrigin
        self.targetIdentity = targetIdentity
        self.credentialRef = credentialRef
        self.credentialVersion = credentialVersion
        self.allowApprovedPrivate = allowApprovedPrivate
        self.params = params
        self.timeoutSec = timeoutSec
        self.networkEpoch = networkEpoch
        self.preWriteCheck = preWriteCheck
        self.onBeforeSend = onBeforeSend
    }
}

public struct EdgeExecutionOutput: Sendable, Equatable {
    public let result: [String: EdgeJSONValue]
    public let targetReachable: EdgeTargetReachableReport?
    public let localNetworkPolicyDenied: Bool

    public init(
        result: [String: EdgeJSONValue],
        targetReachable: EdgeTargetReachableReport? = nil,
        localNetworkPolicyDenied: Bool = false
    ) {
        self.result = result
        self.targetReachable = targetReachable
        self.localNetworkPolicyDenied = localNetworkPolicyDenied
    }
}

public protocol EdgeCapabilityExecuting: Sendable {
    func execute(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput
}

/// Default iOS executor for `mobile.net.path`, `mobile.net.tcp_batch`, `mobile.net.tcp`, `mobile.net.dns`,
/// `mobile.net.udp`, `mobile.net.diag`, and `mobile.net.http`.
/// Enforces pre-DNS networkEpoch verification (#6728 ①) and deferred credential unseal ONLY AFTER peer IP + TLS verification (#6725 ②).
public final class DefaultEdgeCapabilityExecutor: EdgeCapabilityExecuting {
    private let pathProvider: @Sendable () -> EdgeNetworkPathSnapshot
    private let fieldClient: EdgeFieldClient
    private let credentialVault: any EdgeCredentialVault
    private let forbiddenPorts: @Sendable () -> Set<Int>
    private let lookupAll: EdgeSSRFPolicy.LookupAllFn
    private let localInterfaceIps: EdgeSSRFPolicy.LocalIpsFn
    private let testAllowLoopbackHosts: Set<String>
    private let testDnsPort: Int

    public init(
        pathProvider: @escaping @Sendable () -> EdgeNetworkPathSnapshot,
        fieldClient: EdgeFieldClient = EdgeFieldClient(),
        credentialVault: any EdgeCredentialVault = KeychainEdgeCredentialVault(),
        forbiddenPorts: @escaping @Sendable () -> Set<Int> = { [4714] },
        lookupAll: @escaping EdgeSSRFPolicy.LookupAllFn = EdgeSSRF.systemLookupAll,
        localInterfaceIps: @escaping EdgeSSRFPolicy.LocalIpsFn = EdgeSSRF.collectLocalInterfaceIps,
        testAllowLoopbackHosts: Set<String> = [],
        testDnsPort: Int = 53
    ) {
        self.pathProvider = pathProvider
        self.fieldClient = fieldClient
        self.credentialVault = credentialVault
        self.forbiddenPorts = forbiddenPorts
        self.lookupAll = lookupAll
        self.localInterfaceIps = localInterfaceIps
        self.testAllowLoopbackHosts = testAllowLoopbackHosts
        self.testDnsPort = testDnsPort
    }

    public func execute(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        switch ctx.capabilityId {
        case EdgeMobileCapabilities.pathId:
            return executePath(onStep: onStep)
        case EdgeMobileCapabilities.tcpBatchId:
            return try await executeTcpBatch(ctx, onStep: onStep)
        case EdgeMobileCapabilities.tcpId:
            return try await executeTcp(ctx, onStep: onStep)
        case EdgeMobileCapabilities.dnsId:
            return try await executeDns(ctx, onStep: onStep)
        case EdgeMobileCapabilities.udpId:
            return try await executeUdp(ctx, onStep: onStep)
        case EdgeMobileCapabilities.diagId:
            return try await executeDiag(ctx, onStep: onStep)
        case EdgeMobileCapabilities.httpId:
            return try await executeHTTP(ctx, onStep: onStep)
        default:
            throw EdgeFailure(.edgeCapabilityUnavailable, localDetail: "unknown capability \(ctx.capabilityId)")
        }
    }

    private func verifyCurrentNetworkEpoch(_ expected: String?) throws {
        guard let expected, !expected.isEmpty else { return }
        let current = pathProvider().networkEpoch
        guard let current, current == expected else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "device networkEpoch changed since approval")
        }
    }

    private func executePath(onStep: @escaping @Sendable (EdgeProgressStep) -> Void) -> EdgeExecutionOutput {
        onStep(.executing)
        let snap = pathProvider()
        let out: [String: EdgeJSONValue] = [
            "status": .string(snap.status),
            "interfaceTypes": .array(snap.interfaceTypes.map { .string($0) }),
            "isExpensive": .bool(snap.isExpensive),
            "isConstrained": .bool(snap.isConstrained),
            "supportsIPv4": .bool(snap.supportsIPv4),
            "supportsIPv6": .bool(snap.supportsIPv6),
            "networkEpoch": snap.networkEpoch.map { .string($0) } ?? .null,
            "observedAt": .int(snap.observedAtMs),
            "backhaulReady": .string(snap.backhaulReady.rawValue),
            "localNetworkPermission": .string(snap.localNetworkPermission.rawValue),
            "wifi": snap.wifi?.jsonValue ?? .null,
        ]
        return EdgeExecutionOutput(result: out, targetReachable: nil)
    }

    private func executeTcpBatch(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        guard ctx.credentialRef == "none" else {
            throw EdgeFailure(.edgeDenied, localDetail: "credentials are forbidden for mobile.net.tcp_batch")
        }
        try verifyCurrentNetworkEpoch(ctx.networkEpoch)
        try await ctx.preWriteCheck?()
        guard ctx.timeoutSec > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "tcp_batch lease expired")
        }
        guard let rawTargets = ctx.params["targets"]?.arrayValue,
              !rawTargets.isEmpty,
              rawTargets.count <= 256 else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "targets must contain 1..256 entries")
        }
        var targets: [EdgeTcpBatchTarget] = []
        targets.reserveCapacity(rawTargets.count)
        for item in rawTargets {
            guard let obj = item.objectValue,
                  let ip = obj["ip"]?.stringValue,
                  ip.count >= 3 && ip.count <= 64,
                  let port = obj["port"]?.intValue,
                  (1...65_535).contains(port) else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "invalid tcp_batch target entry")
            }
            targets.append(EdgeTcpBatchTarget(ip: ip, port: port))
        }

        let snap = pathProvider()
        guard let wifi = snap.wifi, wifi.available else {
            throw EdgeFailure(.edgeWifiUnavailable, localDetail: "active Wi-Fi interface required for mobile.net.tcp_batch")
        }
        let hasPrivateSubnet = (wifi.ipv4.map(EdgeSSRF.isPrivateRfc1918OrUlaIp) == true && (wifi.prefixLength ?? 0) >= 8)
            || wifi.ipv6.contains(where: EdgeSSRF.isPrivateRfc1918OrUlaIp)
        guard hasPrivateSubnet || !testAllowLoopbackHosts.isEmpty else {
            throw EdgeFailure(.edgeWifiUnavailable, localDetail: "active Wi-Fi private RFC-1918 or IPv6 ULA subnet required")
        }

        let timeoutMs = ctx.params["timeoutMs"]?.intValue ?? 800
        let concurrency = ctx.params["concurrency"]?.intValue ?? 16
        let grabBannerBytes = ctx.params["grabBannerBytes"]?.intValue ?? 0
        let probeTls = ctx.params["probeTls"]?.boolValue ?? false

        onStep(.executing)
        let policyDeniedBox = LockedBox<Bool>(false)
        let out = try await fieldClient.tcpBatch(
            targets: targets,
            wifi: wifi,
            networkEpoch: snap.networkEpoch ?? ctx.networkEpoch,
            localIps: localInterfaceIps(),
            forbiddenPorts: forbiddenPorts(),
            timeoutMs: timeoutMs,
            concurrency: concurrency,
            grabBannerBytes: grabBannerBytes,
            probeTls: probeTls,
            totalBudgetSec: min(ctx.timeoutSec, 20.0),
            testAllowLoopbackHosts: testAllowLoopbackHosts,
            onPolicyDenied: { policyDeniedBox.withLock { $0 = true } }
        )
        return EdgeExecutionOutput(result: out, targetReachable: nil, localNetworkPolicyDenied: policyDeniedBox.withLock { $0 })
    }

    private func executeTcp(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        guard ctx.credentialRef == "none" else {
            throw EdgeFailure(.edgeDenied, localDetail: "credentials are forbidden for mobile.net.tcp")
        }
        guard let rawTarget = ctx.targetOrigin, !rawTarget.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "mobile.net.tcp requires host_port target")
        }
        try verifyCurrentNetworkEpoch(ctx.networkEpoch)
        guard ctx.timeoutSec > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "tcp lease expired")
        }

        let useTLS = ctx.params["tls"]?.boolValue ?? false
        let sni = ctx.params["sni"]?.stringValue
        if let sni, sni.count > 253 {
            throw EdgeFailure(.edgeBadRequest, localDetail: "sni exceeds 253 chars")
        }
        let expectedTls = ctx.params["expectedTlsIdentity"]?.stringValue ?? ctx.targetIdentity
        if let expectedTls, expectedTls.count > 128 {
            throw EdgeFailure(.edgeBadRequest, localDetail: "expectedTlsIdentity exceeds 128 chars")
        }
        let connectTimeoutMs = ctx.params["connectTimeoutMs"]?.intValue ?? 5000

        var steps: [EdgeTcpExchangeStep] = []
        if let rawExchanges = ctx.params["exchanges"]?.arrayValue {
            guard rawExchanges.count <= 4 else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "exchanges exceeds max 4 steps")
            }
            var totalSendBytes = 0
            for item in rawExchanges {
                guard let obj = item.objectValue else {
                    throw EdgeFailure(.edgeBadRequest, localDetail: "invalid tcp exchange step")
                }
                let sendData: Data
                if let sendB64 = obj["sendBase64"]?.stringValue, !sendB64.isEmpty {
                    guard sendB64.count <= 87_384, let decoded = Data(base64Encoded: sendB64) else {
                        throw EdgeFailure(.edgeBadRequest, localDetail: "invalid sendBase64 in tcp exchange")
                    }
                    sendData = decoded
                } else {
                    sendData = Data()
                }
                totalSendBytes += sendData.count
                guard totalSendBytes <= 65_536 else {
                    throw EdgeFailure(.edgeBadRequest, localDetail: "total send bytes exceed 65536 limit")
                }
                let readMaxBytes = min(max(obj["readMaxBytes"]?.intValue ?? 0, 0), 65_536)
                let readTimeoutMs = min(max(obj["readTimeoutMs"]?.intValue ?? 2000, 50), 10_000)
                let delimiter: Data?
                if let delimB64 = obj["delimiterBase64"]?.stringValue, !delimB64.isEmpty {
                    guard delimB64.count <= 128, let decoded = Data(base64Encoded: delimB64) else {
                        throw EdgeFailure(.edgeBadRequest, localDetail: "invalid delimiterBase64 in tcp exchange")
                    }
                    delimiter = decoded
                } else {
                    delimiter = nil
                }
                let idleMs = min(max(obj["idleMs"]?.intValue ?? 250, 20), 3000)
                steps.append(EdgeTcpExchangeStep(
                    sendData: sendData,
                    readMaxBytes: readMaxBytes,
                    readTimeoutMs: readTimeoutMs,
                    delimiter: delimiter,
                    idleMs: idleMs
                ))
            }
        }

        let overallDeadline = ContinuousClock.now + .milliseconds(max(1, Int((min(ctx.timeoutSec, 15.0) * 1000).rounded())))
        let policy = EdgeSSRFPolicy(
            forbiddenPorts: forbiddenPorts,
            allowApprovedPrivate: ctx.allowApprovedPrivate,
            allowHttp: true,
            lookupAll: lookupAll,
            localInterfaceIps: localInterfaceIps,
            testAllowLoopbackHosts: testAllowLoopbackHosts
        )
        let plan = try await EdgeSSRF.resolveAndVerifyHostPort(rawTarget, policy: policy, deadline: overallDeadline)
        onStep(.dnsResolved)

        if EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp) {
            guard pathProvider().wifi?.available == true else {
                throw EdgeFailure(.edgeWifiUnavailable, localDetail: "active Wi-Fi interface required for private LAN TCP target")
            }
        }

        let rem = EdgeFieldClient.remainingSeconds(until: overallDeadline)
        guard rem > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "tcp deadline expired during DNS", targetUnreachable: true)
        }
        let pathFn = pathProvider
        let preWrite: @Sendable () async throws -> Void = {
            if let expectedNet = ctx.networkEpoch {
                guard let cur = pathFn().networkEpoch, cur == expectedNet else {
                    throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch changed before tcp write")
                }
            }
            try await ctx.preWriteCheck?()
        }
        let policyDeniedBox = LockedBox<Bool>(false)
        let out = try await fieldClient.tcpExchange(
            plan: plan,
            useTLS: useTLS,
            sni: sni,
            expectedTlsIdentity: expectedTls,
            connectTimeoutMs: connectTimeoutMs,
            exchanges: steps,
            totalBudgetSec: rem,
            preWriteCheck: preWrite,
            onStep: onStep,
            onPolicyDenied: { policyDeniedBox.withLock { $0 = true } }
        )
        return EdgeExecutionOutput(result: out, targetReachable: nil, localNetworkPolicyDenied: policyDeniedBox.withLock { $0 })
    }

    private func executeDns(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        guard ctx.credentialRef == "none" else {
            throw EdgeFailure(.edgeDenied, localDetail: "credentials are forbidden for mobile.net.dns")
        }
        try verifyCurrentNetworkEpoch(ctx.networkEpoch)
        try await ctx.preWriteCheck?()
        guard ctx.timeoutSec > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "dns lease expired")
        }

        guard let rawName = ctx.params["name"]?.stringValue,
              !rawName.isEmpty,
              rawName.count <= 253 else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "mobile.net.dns requires name (1..253 chars)")
        }
        let recordTypes: [EdgeDNSRecordType]
        if let rawTypes = ctx.params["recordTypes"]?.arrayValue {
            guard !rawTypes.isEmpty && rawTypes.count <= 6 else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "recordTypes must have 1..6 items")
            }
            var parsed: [EdgeDNSRecordType] = []
            for item in rawTypes {
                guard let s = item.stringValue, let t = EdgeDNSRecordType(rawValue: s) else {
                    throw EdgeFailure(.edgeBadRequest, localDetail: "unsupported DNS recordType")
                }
                parsed.append(t)
            }
            recordTypes = parsed
        } else {
            recordTypes = [.A, .AAAA]
        }

        let transport = (ctx.params["transport"]?.stringValue ?? "udp").lowercased()
        guard transport == "udp" || transport == "tcp" else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "transport must be udp or tcp")
        }
        let timeoutMs = ctx.params["timeoutMs"]?.intValue ?? 2000

        let snap = pathProvider()
        let localIps = localInterfaceIps()
        let blockedPorts = forbiddenPorts()
        guard !blockedPorts.contains(testDnsPort) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS port is forbidden")
        }

        let serverIp: String
        if let rawServer = ctx.params["server"]?.stringValue {
            guard rawServer.count >= 3 && rawServer.count <= 64,
                  !rawServer.contains("%"),
                  !EdgeSSRF.hasAmbiguousIpSpelling(rawServer),
                  let norm = EdgeSSRF.normalizeIp(rawServer) else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS server must be a literal IP address")
            }
            let loopbackKey = "\(norm.ip):\(testDnsPort)"
            if !testAllowLoopbackHosts.contains(loopbackKey) {
                let cls = EdgeSSRF.classifyIp(norm.ip, localIps: localIps)
                guard cls != .forbidden else {
                    throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS server IP is forbidden")
                }
                if cls == .privateLAN && !ctx.allowApprovedPrivate {
                    throw EdgeFailure(.edgeSSRFBlocked, localDetail: "private DNS server requires private LAN permission")
                }
            }
            serverIp = norm.ip
        } else {
            // Default to active physical Wi-Fi non-Fake-IP DNS server (§2.4)
            guard let wifi = snap.wifi, wifi.available,
                  let candidate = wifi.dnsServers.first(where: { ip in
                      guard let norm = EdgeSSRF.normalizeIp(ip), !EdgeSSRF.isFakeIp(norm.ip) else { return false }
                      return EdgeSSRF.classifyIp(norm.ip, localIps: localIps) != .forbidden
                  }),
                  let norm = EdgeSSRF.normalizeIp(candidate) else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "no physical Wi-Fi DNS server available; pass server explicitly from mobile.net.path")
            }
            serverIp = norm.ip
        }

        if EdgeSSRF.isPrivateRfc1918OrUlaIp(serverIp) {
            guard snap.wifi?.available == true else {
                throw EdgeFailure(.edgeWifiUnavailable, localDetail: "active Wi-Fi interface required for private DNS server")
            }
        }

        onStep(.executing)
        let out = try await fieldClient.dnsQuery(
            name: rawName,
            recordTypes: recordTypes,
            serverIp: serverIp,
            serverPort: testDnsPort,
            transport: transport,
            perQueryTimeoutMs: timeoutMs,
            totalBudgetSec: min(ctx.timeoutSec, 10.0)
        )
        return EdgeExecutionOutput(result: out, targetReachable: nil)
    }

    private func executeUdp(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        guard ctx.credentialRef == "none" else {
            throw EdgeFailure(.edgeDenied, localDetail: "credentials are forbidden for mobile.net.udp")
        }
        guard let rawTarget = ctx.targetOrigin, !rawTarget.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "mobile.net.udp requires host_port target")
        }
        try verifyCurrentNetworkEpoch(ctx.networkEpoch)
        guard ctx.timeoutSec > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "udp lease expired")
        }
        guard let payloadB64 = ctx.params["payloadBase64"]?.stringValue,
              !payloadB64.isEmpty,
              payloadB64.count <= 2048,
              let payload = Data(base64Encoded: payloadB64),
              payload.count >= 1 && payload.count <= 1400 else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "payloadBase64 must decode to 1..1400 bytes")
        }
        let readTimeoutMs = ctx.params["readTimeoutMs"]?.intValue ?? 1500
        let maxResponseBytes = ctx.params["maxResponseBytes"]?.intValue ?? 4096

        let overallDeadline = ContinuousClock.now + .milliseconds(max(1, Int((min(ctx.timeoutSec, 10.0) * 1000).rounded())))
        let policy = EdgeSSRFPolicy(
            forbiddenPorts: forbiddenPorts,
            allowApprovedPrivate: ctx.allowApprovedPrivate,
            allowHttp: true,
            lookupAll: lookupAll,
            localInterfaceIps: localInterfaceIps,
            testAllowLoopbackHosts: testAllowLoopbackHosts
        )
        let plan = try await EdgeSSRF.resolveAndVerifyHostPort(rawTarget, policy: policy, deadline: overallDeadline)
        onStep(.dnsResolved)

        let snap = pathProvider()
        let localIps = localInterfaceIps()
        for addr in plan.allResolved {
            let loopbackKey = "\(addr.address):\(plan.target.port)"
            if !testAllowLoopbackHosts.contains(loopbackKey) {
                if EdgeSSRF.isBroadcastOrDisallowedUdpIp(addr.address, wifi: snap.wifi, localIps: localIps) {
                    throw EdgeFailure(.edgeSSRFBlocked, localDetail: "UDP broadcast, multicast, or disallowed destination blocked")
                }
            }
        }
        if EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp) {
            guard snap.wifi?.available == true else {
                throw EdgeFailure(.edgeWifiUnavailable, localDetail: "active Wi-Fi interface required for private LAN UDP target")
            }
        }

        let rem = EdgeFieldClient.remainingSeconds(until: overallDeadline)
        guard rem > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "udp deadline expired during DNS", targetUnreachable: true)
        }
        let pathFn = pathProvider
        let preWrite: @Sendable () async throws -> Void = {
            if let expectedNet = ctx.networkEpoch {
                guard let cur = pathFn().networkEpoch, cur == expectedNet else {
                    throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch changed before udp send")
                }
            }
            try await ctx.preWriteCheck?()
        }
        let policyDeniedBox = LockedBox<Bool>(false)
        let out = try await fieldClient.udpExchange(
            plan: plan,
            payload: payload,
            readTimeoutMs: readTimeoutMs,
            maxResponseBytes: maxResponseBytes,
            totalBudgetSec: rem,
            preWriteCheck: preWrite,
            onStep: onStep,
            onPolicyDenied: { policyDeniedBox.withLock { $0 = true } }
        )
        return EdgeExecutionOutput(result: out, targetReachable: nil, localNetworkPolicyDenied: policyDeniedBox.withLock { $0 })
    }

    private func executeDiag(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        guard let origin = ctx.targetOrigin, !origin.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "mobile.net.diag requires targetOrigin")
        }
        // Check networkEpoch BEFORE DNS lookup (#6728 ①)
        try verifyCurrentNetworkEpoch(ctx.networkEpoch)
        try await ctx.preWriteCheck?()

        guard ctx.timeoutSec > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "diag lease expired")
        }
        let requestedTimeout = ctx.params["timeoutSec"]?.doubleValue ?? ctx.timeoutSec
        let timeout = min(requestedTimeout, ctx.timeoutSec, 30)
        guard timeout > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "diag timeout exhausted")
        }
        let policy = EdgeSSRFPolicy(
            forbiddenPorts: forbiddenPorts,
            allowApprovedPrivate: ctx.allowApprovedPrivate,
            allowHttp: true,
            lookupAll: lookupAll,
            localInterfaceIps: localInterfaceIps,
            testAllowLoopbackHosts: testAllowLoopbackHosts
        )
        let diag: EdgeFieldDiagResult
        do {
            diag = try await fieldClient.diagnose(
                origin: origin,
                expectedTlsIdentity: ctx.targetIdentity,
                policy: policy,
                timeoutSec: timeout,
                onStep: onStep
            )
        } catch let err as EdgeFailure where err.targetUnreachable {
            let online = pathProvider().status == "satisfied"
            throw EdgeFailure(err.code, localDetail: err.localDetail, responseReceived: err.responseReceived, targetUnreachable: online)
        }
        let out: [String: EdgeJSONValue] = [
            "origin": .string(diag.origin),
            "resolvedIps": .array(diag.resolvedIps.map { .string($0) }),
            "connectedIp": .string(diag.connectedIp),
            "port": .int(Int64(diag.port)),
            "dnsMs": .int(Int64(diag.dnsMs)),
            "tcpMs": .int(Int64(diag.tcpMs)),
            "tlsMs": diag.tlsMs.map { .int(Int64($0)) } ?? .null,
            "tlsIdentity": diag.tlsIdentity.map { .string($0) } ?? .null,
        ]
        let reach = EdgeTargetReachableReport(origin: diag.origin, status: "reachable", networkEpoch: ctx.networkEpoch)
        return EdgeExecutionOutput(result: out, targetReachable: reach)
    }

    private func executeHTTP(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        guard let origin = ctx.targetOrigin, !origin.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "mobile.net.http requires targetOrigin")
        }
        // Check networkEpoch BEFORE DNS lookup or credential access (#6725 ②, #6728 ①)
        try verifyCurrentNetworkEpoch(ctx.networkEpoch)

        let method = (ctx.params["method"]?.stringValue ?? "GET").uppercased()
        let allowedMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]
        guard allowedMethods.contains(method) else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "unsupported HTTP method")
        }
        let path = ctx.params["path"]?.stringValue ?? "/"

        // Static policy checks BEFORE DNS — ZERO Keychain plaintext access here! (#6725 ②)
        if ctx.credentialRef != "none" {
            guard origin.lowercased().hasPrefix("https://") else {
                throw EdgeFailure(.edgeDenied, localDetail: "credentials require https")
            }
            guard let pin = ctx.targetIdentity, pin.lowercased().hasPrefix("tls_sha256:") else {
                throw EdgeFailure(.edgeDenied, localDetail: "credentials require tls_sha256 targetIdentity")
            }
        }

        guard ctx.timeoutSec > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "http lease expired")
        }
        // Shared absolute deadline covering DNS + connect + TLS + send + read (#6800 ⑤)
        let overallDeadline = ContinuousClock.now + .milliseconds(max(1, Int((min(ctx.timeoutSec, 30) * 1000).rounded())))

        // Plaintext HTTP allowed ONLY for unauthenticated single-shot requests (§2.2)
        let allowHttp = ctx.credentialRef == "none"
        let policy = EdgeSSRFPolicy(
            forbiddenPorts: forbiddenPorts,
            allowApprovedPrivate: ctx.allowApprovedPrivate,
            allowHttp: allowHttp,
            lookupAll: lookupAll,
            localInterfaceIps: localInterfaceIps,
            testAllowLoopbackHosts: testAllowLoopbackHosts
        )
        let plan: EdgeVerifiedDialPlan
        do {
            plan = try await EdgeSSRF.resolveAndVerifyTarget(origin: origin, relativePath: path, policy: policy, deadline: overallDeadline)
        } catch let err as EdgeFailure where err.targetUnreachable {
            let online = pathProvider().status == "satisfied"
            throw EdgeFailure(err.code, localDetail: err.localDetail, responseReceived: err.responseReceived, targetUnreachable: online)
        }
        let remAfterDns = overallDeadline - ContinuousClock.now
        let remSecAfterDns = Double(remAfterDns.components.seconds) + Double(remAfterDns.components.attoseconds) / 1e18
        guard remSecAfterDns > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "http deadline expired during DNS", targetUnreachable: pathProvider().status == "satisfied")
        }

        var reqHeaders: [String: String] = [:]
        if let rawHeaders = ctx.params["headers"]?.objectValue {
            for (k, v) in rawHeaders {
                if let sv = v.stringValue { reqHeaders[k] = sv }
            }
        }
        var bodyData: Data? = nil
        if let bodyStr = ctx.params["body"]?.stringValue {
            let bytes = Data(bodyStr.utf8)
            guard bytes.count <= 65_536 else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "request body exceeds 64 KB limit")
            }
            bodyData = bytes
        }

        let expectedPin = ctx.targetIdentity ?? ctx.params["expectedTlsIdentity"]?.stringValue
        let injectedSecretsBox = LockedBox<[EdgeInjectedSecret]>([])
        let vault = credentialVault
        let pathFn = pathProvider

        // Non-sensitive pre-check of credential version metadata BEFORE `onBeforeSend` (zero plaintext Keychain unseal, #6976 ②)
        if ctx.credentialRef != "none" {
            guard let ver = try vault.version(ref: ctx.credentialRef) else {
                throw EdgeFailure(.edgeDenied, localDetail: "local device credential unavailable")
            }
            guard ver == ctx.credentialVersion else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "local credential version rotated before write")
            }
        }

        // Deferred pre-write verification & credential unseal (#6725 ②, #6976 ②):
        // Runs ONLY AFTER NWConnection `.ready`, peer IP/port match, TLS + `tls_sha256:` verification, AND `onBeforeSend` succeed!
        let beforeWrite: @Sendable () async throws -> String? = {
            if let expectedNet = ctx.networkEpoch {
                guard let cur = pathFn().networkEpoch, cur == expectedNet else {
                    throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch changed before write")
                }
            }
            try await ctx.preWriteCheck?()
            guard ctx.credentialRef != "none" else { return nil }
            guard let record = try vault.load(ref: ctx.credentialRef) else {
                throw EdgeFailure(.edgeDenied, localDetail: "local device credential unavailable")
            }
            guard record.version == ctx.credentialVersion else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "local credential version rotated before write")
            }
            let scheme = (ctx.params["authScheme"]?.stringValue ?? (record.account != nil ? "basic" : "bearer")).lowercased()
            let header: String
            if scheme == "basic", let account = record.account {
                let b64 = Data("\(account):\(record.value)".utf8).base64EncodedString()
                header = "Basic \(b64)"
            } else {
                header = "Bearer \(record.value)"
            }
            injectedSecretsBox.withLock {
                $0 = [EdgeInjectedSecret(label: ctx.credentialRef, value: record.value, account: record.account)]
            }
            return header
        }

        let resp: EdgeFieldHTTPResponse
        do {
            resp = try await fieldClient.send(
                plan: plan,
                method: method,
                headers: reqHeaders,
                body: bodyData,
                expectedTlsIdentity: expectedPin,
                beforeWrite: beforeWrite,
                onBeforeSend: ctx.onBeforeSend,
                timeoutSec: remSecAfterDns,
                maxResponseBytes: EdgeConstants.maxResultBytes,
                onStep: onStep
            )
        } catch let err as EdgeFailure where err.targetUnreachable {
            let online = pathProvider().status == "satisfied"
            throw EdgeFailure(err.code, localDetail: err.localDetail, responseReceived: err.responseReceived, targetUnreachable: online)
        }

        onStep(.redacting)
        let injectedSecrets = injectedSecretsBox.withLock { $0 }
        let redactor = EdgeRedactor(secrets: injectedSecrets, maxBytes: EdgeConstants.maxResultBytes)

        let bodyOutcome = redactor.redactBodyBytes(
            resp.body,
            contentEncoding: resp.headers["content-encoding"],
            contentType: resp.headers["content-type"]
        )
        let cleanBody: String
        let bodyRedactedCount: Int
        switch bodyOutcome {
        case .ok(let text, let count):
            cleanBody = text
            bodyRedactedCount = count
        case .withheld(let code):
            throw EdgeFailure(code, localDetail: "response body withheld by redactor", responseReceived: true)
        }

        let headerOutcome = EdgeHeaderProjector.project(resp.headers, redactor: redactor)
        let cleanHeaders: [String: EdgeJSONValue]
        let headerRedactedCount: Int
        switch headerOutcome {
        case .ok(let h, let count):
            cleanHeaders = h
            headerRedactedCount = count
        case .withheld(let code):
            throw EdgeFailure(code, localDetail: "response headers withheld by redactor", responseReceived: true)
        }

        let out: [String: EdgeJSONValue] = [
            "status": .int(Int64(resp.status)),
            "headers": .object(cleanHeaders),
            "body": .string(cleanBody),
            "connectedIp": .string(resp.connectedIp),
            "tlsIdentity": resp.tlsIdentity.map { .string($0) } ?? .null,
            "redirectBlocked": .bool(resp.redirectBlocked),
            "redactedCount": .int(Int64(bodyRedactedCount + headerRedactedCount)),
        ]
        let reach = EdgeTargetReachableReport(origin: plan.target.origin, status: "reachable", networkEpoch: ctx.networkEpoch)
        return EdgeExecutionOutput(result: out, targetReachable: reach)
    }
}
