import Foundation

/// Sanitized local network path observation (`mobile.net.path`, §3.2):
/// NEVER exposes SSID, BSSID, MAC addresses, or raw local IPs, and NEVER performs implicit external probing.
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

    public init(
        status: String,
        interfaceTypes: [String],
        isExpensive: Bool,
        isConstrained: Bool,
        supportsIPv4: Bool,
        supportsIPv6: Bool,
        networkEpoch: String?,
        observedAtMs: Int64,
        backhaulReady: EdgeBackhaulState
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
    }
}

/// Three-state local network availability per Apple TN3179 (§1.2, §3.2).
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
                reason: "local_network_or_target_approval_required"
            )
        case .denied:
            return EdgeCapabilityRuntimeAvailability(
                status: .unavailable,
                reason: "permission_denied"
            )
        }
    }
}

/// Static Phase 1 mobile capability catalog (`mobile.net.path`, `mobile.net.diag`, `mobile.net.http`).
/// Static contract fields are immutable; only `runtimeAvailability` varies dynamically (excluded from `manifestHash`).
public enum EdgeMobileCapabilities {
    public static let pathId = "mobile.net.path"
    public static let diagId = "mobile.net.diag"
    public static let httpId = "mobile.net.http"

    public static func manifests(localNetwork: EdgeLocalNetworkAvailability) -> [EdgeCapabilityManifest] {
        let netAvailability = localNetwork.runtimeAvailability
        return [
            EdgeCapabilityManifest(
                id: pathId,
                version: "1",
                title: "Mobile Network Path",
                summary: "Report already-observed network interface types, path status, and backhaul health without probing.",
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
                    ]),
                ],
                approvalTemplate: EdgeApprovalTemplate(
                    action: "Inspect observed mobile network path summary",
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

    public init(result: [String: EdgeJSONValue], targetReachable: EdgeTargetReachableReport? = nil) {
        self.result = result
        self.targetReachable = targetReachable
    }
}

public protocol EdgeCapabilityExecuting: Sendable {
    func execute(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput
}

/// Default iOS executor for `mobile.net.path`, `mobile.net.diag`, and `mobile.net.http`.
/// Enforces pre-DNS networkEpoch verification (#6728 ①) and deferred credential unseal ONLY AFTER peer IP + TLS verification (#6725 ②).
public final class DefaultEdgeCapabilityExecutor: EdgeCapabilityExecuting {
    private let pathProvider: @Sendable () -> EdgeNetworkPathSnapshot
    private let fieldClient: EdgeFieldClient
    private let credentialVault: any EdgeCredentialVault
    private let forbiddenPorts: @Sendable () -> Set<Int>
    private let lookupAll: EdgeSSRFPolicy.LookupAllFn
    private let localInterfaceIps: EdgeSSRFPolicy.LocalIpsFn
    private let testAllowLoopbackHosts: Set<String>

    public init(
        pathProvider: @escaping @Sendable () -> EdgeNetworkPathSnapshot,
        fieldClient: EdgeFieldClient = EdgeFieldClient(),
        credentialVault: any EdgeCredentialVault = KeychainEdgeCredentialVault(),
        forbiddenPorts: @escaping @Sendable () -> Set<Int> = { [4714] },
        lookupAll: @escaping EdgeSSRFPolicy.LookupAllFn = EdgeSSRF.systemLookupAll,
        localInterfaceIps: @escaping EdgeSSRFPolicy.LocalIpsFn = EdgeSSRF.collectLocalInterfaceIps,
        testAllowLoopbackHosts: Set<String> = []
    ) {
        self.pathProvider = pathProvider
        self.fieldClient = fieldClient
        self.credentialVault = credentialVault
        self.forbiddenPorts = forbiddenPorts
        self.lookupAll = lookupAll
        self.localInterfaceIps = localInterfaceIps
        self.testAllowLoopbackHosts = testAllowLoopbackHosts
    }

    public func execute(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        switch ctx.capabilityId {
        case EdgeMobileCapabilities.pathId:
            return executePath(onStep: onStep)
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
        ]
        return EdgeExecutionOutput(result: out, targetReachable: nil)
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
