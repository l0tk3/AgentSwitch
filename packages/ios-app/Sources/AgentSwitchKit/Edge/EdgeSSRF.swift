import AgentSwitchResolv
import CryptoKit
import Darwin
import Foundation
import Network
import Security

// MARK: - SSRF Policy, IP Classification & Structured Target Validation (§2.3, mirrors packages/daemon/src/edge/ssrf.ts)

public enum EdgeIpClassification: String, Sendable, Equatable {
    case forbidden
    case privateLAN = "private_lan"
    case `public`
}

public struct EdgeResolvedAddress: Sendable, Equatable, Hashable {
    public let address: String
    public let family: Int // 4 or 6

    public init(address: String, family: Int) {
        self.address = address
        self.family = family
    }
}

public struct EdgeParsedTarget: Sendable, Equatable {
    public let scheme: String // "http" | "https"
    public let hostname: String
    public let port: Int
    public let origin: String
    public let relativePath: String

    public init(scheme: String, hostname: String, port: Int, origin: String, relativePath: String) {
        self.scheme = scheme
        self.hostname = hostname
        self.port = port
        self.origin = origin
        self.relativePath = relativePath
    }

    public var hostHeaderValue: String {
        let formatted = hostname.contains(":") ? "[\(hostname)]" : hostname
        let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return isDefault ? formatted : "\(formatted):\(port)"
    }
}

public struct EdgeVerifiedDialPlan: Sendable, Equatable {
    public let target: EdgeParsedTarget
    public let pinnedIp: String
    public let family: Int
    public let allResolved: [EdgeResolvedAddress]

    public init(target: EdgeParsedTarget, pinnedIp: String, family: Int, allResolved: [EdgeResolvedAddress]) {
        self.target = target
        self.pinnedIp = pinnedIp
        self.family = family
        self.allResolved = allResolved
    }
}

/// Strictly non-PII active Wi-Fi interface summary (§2.1, NEVER collects SSID/BSSID/MAC/Location).
public struct EdgeWifiInterfaceInfo: Sendable, Equatable {
    public let available: Bool
    public let interfaceName: String
    public let ipv4: String?
    public let prefixLength: Int?
    public let cidr: String?
    public let ipv6: [String]
    public let gateway: String?
    public let dnsServers: [String]
    public let vpnActive: Bool
    public let vpnLockdown: Bool

    public init(
        available: Bool,
        interfaceName: String,
        ipv4: String?,
        prefixLength: Int?,
        cidr: String?,
        ipv6: [String] = [],
        gateway: String? = nil,
        dnsServers: [String] = [],
        vpnActive: Bool = false,
        vpnLockdown: Bool = false
    ) {
        self.available = available
        self.interfaceName = interfaceName
        self.ipv4 = ipv4
        self.prefixLength = prefixLength
        self.cidr = cidr
        self.ipv6 = ipv6
        self.gateway = gateway
        self.dnsServers = dnsServers
        self.vpnActive = vpnActive
        self.vpnLockdown = vpnLockdown
    }

    public var jsonValue: EdgeJSONValue {
        .object([
            "available": .bool(available),
            "interfaceName": .string(interfaceName),
            "ipv4": ipv4.map { .string($0) } ?? .null,
            "prefixLength": prefixLength.map { .int(Int64($0)) } ?? .null,
            "cidr": cidr.map { .string($0) } ?? .null,
            "ipv6": .array(ipv6.map { .string($0) }),
            "gateway": gateway.map { .string($0) } ?? .null,
            "dnsServers": .array(dnsServers.map { .string($0) }),
            "vpnActive": .bool(vpnActive),
            "vpnLockdown": .bool(vpnLockdown),
        ])
    }
}

/// Strictly non-PII active personal hotspot / tethering interface summary (`#8485`, `#8533`).
/// NEVER collects SSID, BSSID, MAC addresses, client lists, or Location permission.
public struct EdgeHotspotInterfaceInfo: Sendable, Equatable {
    public let available: Bool
    public let interfaceName: String
    public let ipv4: String?
    public let prefixLength: Int?
    public let cidr: String?
    public let ipv6: [String]

    public init(
        available: Bool,
        interfaceName: String,
        ipv4: String?,
        prefixLength: Int?,
        cidr: String?,
        ipv6: [String] = []
    ) {
        self.available = available
        self.interfaceName = interfaceName
        self.ipv4 = ipv4
        self.prefixLength = prefixLength
        self.cidr = cidr
        self.ipv6 = ipv6
    }

    public var jsonValue: EdgeJSONValue {
        .object([
            "available": .bool(available),
            "interfaceName": .string(interfaceName),
            "ipv4": ipv4.map { .string($0) } ?? .null,
            "prefixLength": prefixLength.map { .int(Int64($0)) } ?? .null,
            "cidr": cidr.map { .string($0) } ?? .null,
            "ipv6": .array(ipv6.map { .string($0) }),
        ])
    }
}

/// Physical local network kind selected for a private RFC-1918 / IPv6 ULA destination (`#8485`, `#8533`).
public enum EdgePrivateLanKind: String, Sendable, Equatable {
    case wifi
    case hotspot
}

/// Epoch-versioned snapshot of the Layer-1 public/cellular egress master switch (`#8081 ①`, `#8536 ①`, `#8538 ①`).
public struct EdgePublicEgressSnapshot: Sendable, Equatable {
    public let enabled: Bool
    public let epoch: Int

    public init(enabled: Bool, epoch: Int = 0) {
        self.enabled = enabled
        self.epoch = epoch
    }
}

/// Thread-safe, epoch-versioned Layer-1 public/cellular egress controller shared by `EdgeCoordinator`,
/// `DefaultEdgeCapabilityExecutor` (`mobile.net.tcp_batch`), and `EdgeTunnelManager` (`#8536 ①`, `#8537 ③`, `#8538 ①`).
/// Turning `true -> false` atomically increments `epoch` and invokes all active public-probe cancel handlers
/// outside the lock; a subsequent `false -> true` leaves `epoch` bumped so prior batches NEVER revive, while
/// private Wi-Fi/hotspot LAN probes remain completely unaffected.
public final class EdgePublicEgressController: Sendable {
    private struct State {
        var enabled: Bool
        var epoch: Int
        var nextHandleId: UInt64 = 1
        var cancelers: [UInt64: @Sendable () -> Void] = [:]
    }

    private let box: LockedBox<State>

    public init(enabled: Bool = false, initialEpoch: Int = 0) {
        self.box = LockedBox(State(enabled: enabled, epoch: initialEpoch))
    }

    public var snapshot: EdgePublicEgressSnapshot {
        box.withLock { EdgePublicEgressSnapshot(enabled: $0.enabled, epoch: $0.epoch) }
    }

    @discardableResult
    public func setEnabled(_ next: Bool) -> EdgePublicEgressSnapshot {
        let (snap, toCancel): (EdgePublicEgressSnapshot, [@Sendable () -> Void]) = box.withLock { s in
            let wasEnabled = s.enabled
            s.enabled = next
            if wasEnabled && !next {
                s.epoch += 1
                let callbacks = Array(s.cancelers.values)
                s.cancelers.removeAll()
                return (EdgePublicEgressSnapshot(enabled: s.enabled, epoch: s.epoch), callbacks)
            }
            return (EdgePublicEgressSnapshot(enabled: s.enabled, epoch: s.epoch), [])
        }
        for cancel in toCancel {
            cancel()
        }
        return snap
    }

    /// Registers a cancel handler bound strictly to `expectedEpoch`.
    /// If public egress is already OFF or `epoch != expectedEpoch`, fires `onRevoke` immediately and returns a no-op.
    public func registerPublicCancelHandler(
        expectedEpoch: Int,
        onRevoke: @escaping @Sendable () -> Void
    ) -> @Sendable () -> Void {
        let (id, alreadyRevoked): (UInt64?, Bool) = box.withLock { s in
            guard s.enabled && s.epoch == expectedEpoch else {
                return (nil, true)
            }
            let myId = s.nextHandleId
            s.nextHandleId &+= 1
            s.cancelers[myId] = onRevoke
            return (myId, false)
        }
        if alreadyRevoked {
            onRevoke()
            return {}
        }
        guard let id else { return {} }
        return { [weak self] in
            self?.box.withLock { _ = $0.cancelers.removeValue(forKey: id) }
        }
    }
}

/// Pure, testable network topology & `networkEpoch` transition tracker (`#6725 ③`, `#8517 ①`, `#8537 ⑤`, `#8538 ②`):
/// Detects hotspot enable/disable/subnet drift and offline `en0` attach/detach even when iOS delivers zero
/// `NWPathMonitor` callbacks or broadcasts, with zero stale-cache throttling on drops.
public struct EdgeNetworkTopologyTracker: Sendable {
    public private(set) var lastStatus: String = "unsatisfied"
    public private(set) var lastRawTypes: [String] = []
    public private(set) var lastHasWifiPath: Bool = false
    public private(set) var lastHasOtherPath: Bool = false
    public private(set) var lastIsExpensive: Bool = false
    public private(set) var lastIsConstrained: Bool = false
    public private(set) var lastSupportsIPv4: Bool = false
    public private(set) var lastSupportsIPv6: Bool = false
    public private(set) var lastTopologySignature: String = ""
    public private(set) var currentEpoch: String? = nil

    public init() {}

    /// Synchronizes `currentEpoch` when an external foreground recovery rotates the epoch directly (`#8583 ③`).
    public mutating func syncCurrentEpoch(_ epoch: String?) {
        currentEpoch = epoch
    }

    public mutating func applyPathTransition(
        status: String,
        rawTypes: [String],
        hasWifiPath: Bool,
        hasOtherPath: Bool,
        isExpensive: Bool,
        isConstrained: Bool,
        supportsIPv4: Bool,
        supportsIPv6: Bool,
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?,
        backhaulReady: EdgeBackhaulState,
        localNetworkPermission: EdgeLocalNetworkAvailability,
        vpnLockdown: Bool = false,
        nowMs: Int64,
        makeEpoch: () -> String
    ) -> EdgeNetworkPathSnapshot {
        lastStatus = status
        lastRawTypes = rawTypes
        lastHasWifiPath = hasWifiPath
        lastHasOtherPath = hasOtherPath
        lastIsExpensive = isExpensive
        lastIsConstrained = isConstrained
        lastSupportsIPv4 = supportsIPv4
        lastSupportsIPv6 = supportsIPv6
        return reconcile(
            wifi: wifi,
            hotspot: hotspot,
            backhaulReady: backhaulReady,
            localNetworkPermission: localNetworkPermission,
            vpnLockdown: vpnLockdown,
            nowMs: nowMs,
            alwaysReturnSnapshot: true,
            makeEpoch: makeEpoch
        )!
    }

    /// Re-evaluates local `wifi` and `hotspot` interfaces without requiring an `NWPathMonitor` callback.
    /// Returns a new snapshot with a freshly rolled `networkEpoch` ONLY when the topology signature changed.
    public mutating func pollLocalInterfaces(
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?,
        backhaulReady: EdgeBackhaulState,
        localNetworkPermission: EdgeLocalNetworkAvailability,
        vpnLockdown: Bool = false,
        nowMs: Int64,
        makeEpoch: () -> String
    ) -> EdgeNetworkPathSnapshot? {
        reconcile(
            wifi: wifi,
            hotspot: hotspot,
            backhaulReady: backhaulReady,
            localNetworkPermission: localNetworkPermission,
            vpnLockdown: vpnLockdown,
            nowMs: nowMs,
            alwaysReturnSnapshot: false,
            makeEpoch: makeEpoch
        )
    }

    private mutating func reconcile(
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?,
        backhaulReady: EdgeBackhaulState,
        localNetworkPermission: EdgeLocalNetworkAvailability,
        vpnLockdown: Bool,
        nowMs: Int64,
        alwaysReturnSnapshot: Bool,
        makeEpoch: () -> String
    ) -> EdgeNetworkPathSnapshot? {
        var types = lastRawTypes
        if wifi?.available == true && !types.contains("wifi") {
            types.append("wifi")
        }
        if hotspot?.available == true && !types.contains("hotspot") {
            types.append("hotspot")
        }
        let rawUpstreamSig = lastRawTypes.sorted().joined(separator: ",")
        let signature = EdgeSSRF.networkTopologySignature(
            status: lastStatus,
            interfaceTypes: types,
            wifi: wifi,
            hotspot: hotspot
        ) + "#up=\(rawUpstreamSig)#lock=\(vpnLockdown ? 1 : 0)"
        let hasSatisfiedOrLan = (lastStatus == "satisfied")
            || (wifi?.available == true)
            || (hotspot?.available == true)
        let sameSignature = (signature == lastTopologySignature)
        let newEpoch: String?
        if hasSatisfiedOrLan {
            if sameSignature, let existing = currentEpoch {
                // Identical topology & non-nil epoch: preserve existing `networkEpoch` so metadata-only
                // `NWPathMonitor` callbacks do not cancel in-flight probes or jump tunnels (`#8583 ③`).
                guard alwaysReturnSnapshot else {
                    return nil
                }
                newEpoch = existing
            } else {
                lastTopologySignature = signature
                let rolled = makeEpoch()
                currentEpoch = rolled
                newEpoch = rolled
            }
        } else {
            if sameSignature && currentEpoch == nil {
                guard alwaysReturnSnapshot else {
                    return nil
                }
                newEpoch = nil
            } else {
                lastTopologySignature = signature
                currentEpoch = nil
                newEpoch = nil
            }
        }
        return EdgeNetworkPathSnapshot(
            status: lastStatus,
            interfaceTypes: types,
            upstreamInterfaceTypes: lastRawTypes,
            isExpensive: lastIsExpensive,
            isConstrained: lastIsConstrained,
            supportsIPv4: lastSupportsIPv4 || wifi?.ipv4 != nil || hotspot?.ipv4 != nil,
            supportsIPv6: lastSupportsIPv6 || !(wifi?.ipv6.isEmpty ?? true) || !(hotspot?.ipv6.isEmpty ?? true),
            networkEpoch: newEpoch,
            observedAtMs: nowMs,
            backhaulReady: backhaulReady,
            localNetworkPermission: localNetworkPermission,
            wifi: wifi,
            hotspot: hotspot,
            vpnLockdown: vpnLockdown
        )
    }
}

/// Explicit field-network interface binding for `NWParameters` (`#7589`, `#7846 §2.6`, `#8485`, `#8533`):
/// - `.defaultRoute`: default route (`preferNoProxies = true`, `includePeerToPeer = false`) for public targets & test loopback.
/// - `.wifi(localIp:)`: physical Wi-Fi LAN (`requiredInterfaceType = .wifi`, `prohibitedInterfaceTypes = [.cellular]`,
///   and optional `requiredLocalEndpoint` pinned to `en0`'s IP so offline field Wi-Fi works even under 5G default route).
/// - `.hotspot(localIp:)`: personal hotspot LAN (`requiredLocalEndpoint` pinned to `bridge*`'s own local IP AND
///   `prohibitedInterfaceTypes = [.cellular]`, NEVER forcing `.wifi` and NEVER falling back to `.cellular`).
public enum EdgeFieldDialBinding: Sendable, Equatable {
    case defaultRoute
    case wifi(localIp: String? = nil)
    case hotspot(localIp: String)

    public var isPrivateLan: Bool {
        switch self {
        case .defaultRoute: false
        case .wifi, .hotspot: true
        }
    }
}

/// Internal testable representation of a `getifaddrs` entry (no private APIs, no MAC/SSID).
internal struct EdgeRawInterfaceRecord: Sendable, Equatable {
    let name: String
    let isUp: Bool
    let isRunning: Bool
    let isLoopback: Bool
    let isPointToPoint: Bool
    let family: Int // 4 or 6
    let address: String
    let prefixLength: Int?

    init(
        name: String,
        isUp: Bool,
        isRunning: Bool,
        isLoopback: Bool,
        isPointToPoint: Bool = false,
        family: Int,
        address: String,
        prefixLength: Int?
    ) {
        self.name = name
        self.isUp = isUp
        self.isRunning = isRunning
        self.isLoopback = isLoopback
        self.isPointToPoint = isPointToPoint
        self.family = family
        self.address = address
        self.prefixLength = prefixLength
    }
}

/// Canonical parsed `host_port` target (§1.2: `192.168.31.10:22`, `[fd00::10]:22`, `printer.local:9100`).
public struct EdgeParsedHostPort: Sendable, Equatable {
    public let host: String
    public let port: Int
    public let isIpLiteral: Bool
    public let ipFamily: Int? // 4 or 6 when `isIpLiteral == true`
    public let canonical: String

    public init(host: String, port: Int, isIpLiteral: Bool, ipFamily: Int?, canonical: String) {
        self.host = host
        self.port = port
        self.isIpLiteral = isIpLiteral
        self.ipFamily = ipFamily
        self.canonical = canonical
    }
}

public struct EdgeVerifiedHostPortPlan: Sendable, Equatable {
    public let target: EdgeParsedHostPort
    public let pinnedIp: String
    public let family: Int
    public let allResolved: [EdgeResolvedAddress]

    public init(target: EdgeParsedHostPort, pinnedIp: String, family: Int, allResolved: [EdgeResolvedAddress]) {
        self.target = target
        self.pinnedIp = pinnedIp
        self.family = family
        self.allResolved = allResolved
    }
}

public struct EdgeSSRFPolicy: Sendable {
    public typealias LookupAllFn = @Sendable (String) async throws -> [EdgeResolvedAddress]
    public typealias LocalIpsFn = @Sendable () -> Set<String>
    public typealias ForbiddenPortsFn = @Sendable () -> Set<Int>

    public let forbiddenPorts: ForbiddenPortsFn
    public let allowApprovedPrivate: Bool
    public let allowHttp: Bool
    public let lookupAll: LookupAllFn
    public let localInterfaceIps: LocalIpsFn
    /// Tests only: explicit `ip:port` allowlist for mock loopback servers.
    public let testAllowLoopbackHosts: Set<String>

    public init(
        forbiddenPorts: @escaping ForbiddenPortsFn = { [4714] },
        allowApprovedPrivate: Bool = false,
        allowHttp: Bool = false,
        lookupAll: @escaping LookupAllFn = EdgeSSRF.systemLookupAll,
        localInterfaceIps: @escaping LocalIpsFn = EdgeSSRF.collectLocalInterfaceIps,
        testAllowLoopbackHosts: Set<String> = []
    ) {
        self.forbiddenPorts = forbiddenPorts
        self.allowApprovedPrivate = allowApprovedPrivate
        self.allowHttp = allowHttp
        self.lookupAll = lookupAll
        self.localInterfaceIps = localInterfaceIps
        self.testAllowLoopbackHosts = testAllowLoopbackHosts
    }
}

/// Single-lock one-shot continuation bridge eliminating any `(done, cont)` race between `onCancel`,
/// deadline timers, and `NWConnection`/DNS callbacks (#6880 ②③).
internal final class SingleShotContinuation<T: Sendable>: @unchecked Sendable {
    private struct State {
        var done = false
        var earlyResult: Result<T, Error>?
        var cont: CheckedContinuation<T, Error>?
    }
    private let box = LockedBox(State())

    func install(_ cont: CheckedContinuation<T, Error>) {
        let early: Result<T, Error>? = box.withLock { s in
            if s.done {
                let res = s.earlyResult
                s.earlyResult = nil
                return res
            }
            s.cont = cont
            return nil
        }
        if let early {
            cont.resume(with: early)
        }
    }

    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        let (won, cont): (Bool, CheckedContinuation<T, Error>?) = box.withLock { s in
            guard !s.done else { return (false, nil) }
            s.done = true
            if let c = s.cont {
                s.cont = nil
                return (true, c)
            }
            s.earlyResult = result
            return (true, nil)
        }
        cont?.resume(with: result)
        return won
    }
}

public enum EdgeSSRF {
    /// Detect ambiguous IPv4 spellings (`0177.0.0.1`, `0x7f.0.0.1`, `127.1`, `2130706433`).
    public static func hasAmbiguousIpSpelling(_ rawHost: String) -> Bool {
        let h = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if h.isEmpty { return true }
        if h.hasPrefix("[") && h.hasSuffix("]") { return false }
        if isNumericToken(h) { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        if parts.count >= 2 && parts.count <= 4 && parts.allSatisfy(isNumericToken) {
            if parts.count != 4 { return true }
            if parts.contains(where: { $0.hasPrefix("0x") || ($0.count > 1 && $0.hasPrefix("0")) }) {
                return true
            }
        }
        return false
    }

    private static func isNumericToken(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        if s.hasPrefix("0x") {
            let hex = s.dropFirst(2)
            return !hex.isEmpty && hex.allSatisfy { $0.isHexDigit }
        }
        return s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Reject path traversal segments (`.`, `..`, `%2e`, `%5c`, `%00`, backslashes, fragments, scheme-relative `//`).
    public static func assertSafeRelativePath(_ relativePath: String) throws -> String {
        let rel = relativePath.isEmpty ? "/" : relativePath
        guard rel.hasPrefix("/"), !rel.hasPrefix("//") else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "path must start with single /")
        }
        if rel.contains("\r") || rel.contains("\n") || rel.contains("\0") || rel.contains("\\") {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "illegal control or backslash character in path")
        }
        if rel.contains("#") {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "fragment is forbidden in relative path")
        }
        let pathname: String
        if let qIdx = rel.firstIndex(of: "?") {
            pathname = String(rel[..<qIdx])
        } else {
            pathname = rel
        }
        let lowerPath = pathname.lowercased()
        if lowerPath.contains("%2e") || lowerPath.contains("%5c") || lowerPath.contains("%00") {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "encoded traversal or NUL in path")
        }
        for seg in pathname.split(separator: "/", omittingEmptySubsequences: false).map(String.init) {
            if seg == "." || seg == ".." {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "dot-segment traversal forbidden")
            }
            guard let decoded = seg.removingPercentEncoding else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "malformed percent encoding")
            }
            if decoded == "." || decoded == ".." || decoded.contains("/") || decoded.contains("\\") {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "decoded path traversal forbidden")
            }
        }
        return rel
    }

    /// Returns true when `host` is a literal IPv4 or IPv6 address (with or without `[...]` brackets or `%zone`).
    /// Used to omit RFC 6066 TLS SNI for IP literals while keeping `SecPolicyCreateSSL` SAN/pin verification intact (#8010 §2.4).
    public static func isIpLiteral(_ host: String) -> Bool {
        var s = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        guard !s.isEmpty else { return false }
        var addr4 = in_addr()
        if inet_pton(AF_INET, s, &addr4) == 1 { return true }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, s, &addr6) == 1 { return true }
        return false
    }

    /// Normalize IPv4 or IPv6 (expanding IPv4-mapped IPv6 `::ffff:127.0.0.1` / `::ffff:7f00:1` to normalized IPv4).
    public static func normalizeIp(_ raw: String) -> (ip: String, family: Int)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        guard !s.isEmpty else { return nil }

        // Strict dotted-quad IPv4
        var addr4 = in_addr()
        if !hasAmbiguousIpSpelling(s), inet_pton(AF_INET, s, &addr4) == 1 {
            let bytes = withUnsafeBytes(of: addr4.s_addr) { Array($0) }
            return ("\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])", 4)
        }

        // IPv6
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, s, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: addr6) { Array($0) }
            var groups: [UInt16] = []
            groups.reserveCapacity(8)
            for i in stride(from: 0, to: 16, by: 2) {
                groups.append((UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1]))
            }
            // Expand ::ffff:a.b.c.d (IPv4-mapped IPv6) to IPv4
            if groups[0] == 0 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 && groups[4] == 0 && groups[5] == 0xffff {
                let a = (groups[6] >> 8) & 0xff
                let b = groups[6] & 0xff
                let c = (groups[7] >> 8) & 0xff
                let d = groups[7] & 0xff
                return ("\(a).\(b).\(c).\(d)", 4)
            }
            let full = groups.map { String(format: "%04x", $0) }.joined(separator: ":")
            return (full, 6)
        }
        return nil
    }

    public static func collectLocalInterfaceIps() -> Set<String> {
        var result = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return result }
        defer { freeifaddrs(first) }
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = cur {
            if let sa = iface.pointee.ifa_addr {
                let family = Int32(sa.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let len = socklen_t(sa.pointee.sa_len)
                    if getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let raw = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if let norm = normalizeIp(raw) {
                            result.insert(norm.ip)
                        }
                    }
                }
            }
            cur = iface.pointee.ifa_next
        }
        return result
    }

    /// Classify a normalized IP against all §2.3 SSRF rules (1:1 parity with `packages/daemon/src/edge/ssrf.ts`).
    public static func classifyIp(_ rawIp: String, localIps: Set<String> = []) -> EdgeIpClassification {
        guard let norm = normalizeIp(rawIp) else { return .forbidden }
        if localIps.contains(norm.ip) { return .forbidden }

        if norm.family == 4 {
            guard let n = ipv4ToUInt32(norm.ip) else { return .forbidden }
            if inCidr4(n, "0.0.0.0", 8) ||
                inCidr4(n, "127.0.0.0", 8) ||
                inCidr4(n, "169.254.0.0", 16) ||
                norm.ip == "100.100.100.200" ||
                inCidr4(n, "192.0.0.0", 24) ||
                inCidr4(n, "192.0.2.0", 24) ||
                inCidr4(n, "198.18.0.0", 15) ||
                inCidr4(n, "198.51.100.0", 24) ||
                inCidr4(n, "203.0.113.0", 24) ||
                inCidr4(n, "224.0.0.0", 4) ||
                inCidr4(n, "240.0.0.0", 4) {
                return .forbidden
            }
            if inCidr4(n, "10.0.0.0", 8) ||
                inCidr4(n, "172.16.0.0", 12) ||
                inCidr4(n, "192.168.0.0", 16) ||
                inCidr4(n, "100.64.0.0", 10) {
                return .privateLAN
            }
            return .public
        }

        let groups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
        guard groups.count == 8 else { return .forbidden }
        let isAllZero = groups.allSatisfy { $0 == 0 }
        let isLoopback = groups[0..<7].allSatisfy { $0 == 0 } && groups[7] == 1
        let isMulticast = (groups[0] & 0xff00) == 0xff00
        let isLinkLocal = (groups[0] & 0xffc0) == 0xfe80
        let isSiteLocalDeprecated = (groups[0] & 0xffc0) == 0xfec0
        let isAwsImds6 = groups == [0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254]
        let isNat64 = groups[0] == 0x0064 && groups[1] == 0xff9b &&
            ((groups[2] == 0 && groups[3] == 0 && groups[4] == 0 && groups[5] == 0) || groups[2] == 0x0001)
        let is6to4 = groups[0] == 0x2002
        let isTeredo = groups[0] == 0x2001 && groups[1] == 0x0000
        let isIpv4Translated = groups[0] == 0 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 && groups[4] == 0xffff && groups[5] == 0
        let isIpv4Compat = groups[0] == 0 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0 && groups[4] == 0 && groups[5] == 0
        let isDiscard = groups[0] == 0x0100 && groups[1] == 0 && groups[2] == 0 && groups[3] == 0
        let isDoc6 = groups[0] == 0x2001 && groups[1] == 0x0db8

        if isAllZero || isLoopback || isMulticast || isLinkLocal || isSiteLocalDeprecated || isAwsImds6 ||
            isNat64 || is6to4 || isTeredo || isIpv4Translated || isIpv4Compat || isDiscard || isDoc6 {
            return .forbidden
        }
        if (groups[0] & 0xfe00) == 0xfc00 {
            return .privateLAN
        }
        return .public
    }

    internal static func ipv4ToUInt32(_ ip: String) -> UInt32? {
        let parts = ip.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 <= 255 }) else { return nil }
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }

    private static func inCidr4(_ ipInt: UInt32, _ base: String, _ bits: Int) -> Bool {
        guard let baseInt = ipv4ToUInt32(base) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : (UInt32.max << UInt32(32 - bits))
        return (ipInt & mask) == (baseInt & mask)
    }

    /// Parse and strictly validate structured `origin` (`scheme://host[:port]`) + relative `path`.
    public static func parseStructuredTarget(origin: String, relativePath: String = "/", allowHttp: Bool = false) throws -> EdgeParsedTarget {
        let rawOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawOrigin.isEmpty,
              !rawOrigin.contains(where: { $0.isWhitespace || $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid target origin")
        }
        let lowerOrigin = rawOrigin.lowercased()
        let scheme: String
        let rest: String
        if lowerOrigin.hasPrefix("https://") {
            scheme = "https"
            rest = String(rawOrigin.dropFirst("https://".count))
        } else if lowerOrigin.hasPrefix("http://") {
            guard allowHttp else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "plaintext http is forbidden for this request")
            }
            scheme = "http"
            rest = String(rawOrigin.dropFirst("http://".count))
        } else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "origin scheme must be https or http")
        }
        guard !rest.isEmpty, !rest.contains("/"), !rest.contains("?"), !rest.contains("#") else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "origin must not contain path, query, or fragment")
        }
        guard !rest.contains("@") else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "userinfo in origin is forbidden")
        }

        let hostPart: String
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "malformed IPv6 host")
            }
            hostPart = String(rest[...close])
        } else {
            hostPart = String(rest.split(separator: ":", maxSplits: 1).first ?? "")
        }
        if hasAmbiguousIpSpelling(hostPart) {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "ambiguous IP spelling forbidden")
        }

        guard let components = URLComponents(string: rawOrigin),
              let rawHost = components.host, !rawHost.isEmpty,
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "malformed origin URL")
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = components.port ?? defaultPort
        guard (1...65535).contains(port) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port")
        }
        let rel = try assertSafeRelativePath(relativePath)
        let cleanHost = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let formattedHost = cleanHost.contains(":") ? "[\(cleanHost)]" : cleanHost
        let normOrigin = components.port != nil ? "\(scheme)://\(formattedHost):\(port)" : "\(scheme)://\(formattedHost)"
        return EdgeParsedTarget(scheme: scheme, hostname: cleanHost, port: port, origin: normOrigin, relativePath: rel)
    }

    /// System A+AAAA DNS lookup using POSIX `getaddrinfo` (runs off the main actor).
    public static func systemLookupAll(_ hostname: String) async throws -> [EdgeResolvedAddress] {
        try await Task.detached(priority: .userInitiated) {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            hints.ai_family = AF_UNSPEC
            var res: UnsafeMutablePointer<addrinfo>?
            let rc = getaddrinfo(hostname, nil, &hints, &res)
            guard rc == 0, let first = res else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS lookup failed")
            }
            defer { freeaddrinfo(first) }
            var out: [EdgeResolvedAddress] = []
            var seen = Set<String>()
            var cur: UnsafeMutablePointer<addrinfo>? = first
            while let ai = cur {
                let family = ai.pointee.ai_family
                if (family == AF_INET || family == AF_INET6), let sa = ai.pointee.ai_addr {
                    var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, ai.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let raw = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if let norm = normalizeIp(raw), seen.insert(norm.ip).inserted {
                            out.append(EdgeResolvedAddress(address: norm.ip, family: norm.family))
                        }
                    }
                }
                cur = ai.pointee.ai_next
            }
            return out
        }.value
    }

    /// Full A/AAAA DNS check: ANY forbidden address in the resolved set rejects the ENTIRE request (§2.3).
    public static func resolveAndVerifyTarget(
        origin: String,
        relativePath: String = "/",
        policy: EdgeSSRFPolicy = EdgeSSRFPolicy(),
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> EdgeVerifiedDialPlan {
        let target = try parseStructuredTarget(origin: origin, relativePath: relativePath, allowHttp: policy.allowHttp)
        let blockedPorts = policy.forbiddenPorts()
        if blockedPorts.contains(target.port) {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "target port \(target.port) is a protected control port")
        }

        let localIps = policy.localInterfaceIps()
        let resolved: [EdgeResolvedAddress]
        if let literal = normalizeIp(target.hostname) {
            resolved = [EdgeResolvedAddress(address: literal.ip, family: literal.family)]
        } else {
            do {
                resolved = try await lookupWithDeadline(hostname: target.hostname, lookupAll: policy.lookupAll, deadline: deadline)
            } catch is CancellationError {
                // Propagate Swift Task cancellation untouched (NEVER rewrite into edgeSSRFBlocked / unreachable, #6837 ③)
                throw CancellationError()
            } catch let err as EdgeFailure {
                throw err
            } catch {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS lookup failed", targetUnreachable: true)
            }
        }
        guard !resolved.isEmpty else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS returned no addresses", targetUnreachable: true)
        }

        var normalizedList: [EdgeResolvedAddress] = []
        for row in resolved {
            guard let norm = normalizeIp(row.address) else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid resolved IP")
            }
            let allowTest = policy.testAllowLoopbackHosts.contains("\(norm.ip):\(target.port)")
            if !allowTest {
                let cls = classifyIp(norm.ip, localIps: localIps)
                switch cls {
                case .forbidden:
                    throw EdgeFailure(.edgeSSRFBlocked, localDetail: "resolved address includes a forbidden destination")
                case .privateLAN:
                    guard policy.allowApprovedPrivate else {
                        throw EdgeFailure(.edgeSSRFBlocked, localDetail: "private LAN destination requires explicit approval")
                    }
                case .public:
                    break
                }
            }
            normalizedList.append(EdgeResolvedAddress(address: norm.ip, family: norm.family))
        }
        let chosen = normalizedList[0]
        return EdgeVerifiedDialPlan(target: target, pinnedIp: chosen.address, family: chosen.family, allResolved: normalizedList)
    }

    /// Bounds DNS resolution by an optional absolute deadline while preserving immediate Swift `CancellationError` (#6837 ③, #6880 ③).
    private static func lookupWithDeadline(
        hostname: String,
        lookupAll: @escaping EdgeSSRFPolicy.LookupAllFn,
        deadline: ContinuousClock.Instant?
    ) async throws -> [EdgeResolvedAddress] {
        guard let deadline else {
            return try await lookupAll(hostname)
        }
        if Task.isCancelled { throw CancellationError() }
        let d = deadline - ContinuousClock.now
        let rem = max(0, Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
        guard rem > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "DNS deadline expired", targetUnreachable: true)
        }
        let shot = SingleShotContinuation<[EdgeResolvedAddress]>()
        let taskBox = LockedBox<Task<Void, Never>?>(nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[EdgeResolvedAddress], Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    taskBox.withLock { $0?.cancel() }
                    return
                }

                let timerQueue = DispatchQueue(label: "com.agentswitch.edge.dns.deadline")
                timerQueue.asyncAfter(deadline: .now() + rem) {
                    if shot.finish(.failure(EdgeFailure(.edgeExpired, localDetail: "DNS lookup timed out", targetUnreachable: true))) {
                        taskBox.withLock { $0?.cancel() }
                    }
                }

                let lookupTask = Task {
                    do {
                        let addrs = try await lookupAll(hostname)
                        shot.finish(.success(addrs))
                    } catch {
                        shot.finish(.failure(error))
                    }
                }
                taskBox.withLock { $0 = lookupTask }
            }
        } onCancel: {
            // Immediately settle CancellationError even if underlying `getaddrinfo` is still blocked (#6880 ③, #6885)
            if shot.finish(.failure(CancellationError())) {
                taskBox.withLock { $0?.cancel() }
            }
        }
    }

    /// Verify actual connected `NWConnection.currentPath?.remoteEndpoint` against expected `(pinnedIp, port)` BEFORE any write (#6725 ①).
    static func verifyConnectedPeer(connection: NWConnection, expectedIp: String, expectedPort: Int) throws -> String {
        guard let remote = connection.currentPath?.remoteEndpoint,
              case .hostPort(let rHost, let rPort) = remote else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "connected peer endpoint evidence unavailable")
        }
        guard Int(rPort.rawValue) == expectedPort else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "connected peer port mismatch")
        }
        let rawHost: String
        switch rHost {
        case .ipv4(let addr): rawHost = addr.debugDescription
        case .ipv6(let addr): rawHost = addr.debugDescription
        case .name(let name, _): rawHost = name
        @unknown default:
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "unknown connected peer host type")
        }
        guard let norm = normalizeIp(rawHost), norm.ip == expectedIp else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "connected peer IP diverged from verified pinned IP")
        }
        return norm.ip
    }

    internal static func extractRemoteEndpoint(connection: NWConnection) -> (ip: String, port: Int)? {
        guard let remote = connection.currentPath?.remoteEndpoint,
              case .hostPort(let rHost, let rPort) = remote else {
            return nil
        }
        let rawHost: String
        switch rHost {
        case .ipv4(let addr): rawHost = addr.debugDescription
        case .ipv6(let addr): rawHost = addr.debugDescription
        case .name(let name, _): rawHost = name
        @unknown default: return nil
        }
        guard let norm = normalizeIp(rawHost) else { return nil }
        return (norm.ip, Int(rPort.rawValue))
    }

    // MARK: - Edge v1a Non-PII Wi-Fi Observation, `host_port`, & Hard LAN ACLs (#7846)

    /// Returns true if `rawIp` falls inside Fake-IP / benchmark range `198.18.0.0/15`.
    public static func isFakeIp(_ rawIp: String) -> Bool {
        guard let norm = normalizeIp(rawIp), norm.family == 4, let n = ipv4ToUInt32(norm.ip) else {
            return false
        }
        return inCidr4(n, "198.18.0.0", 15)
    }

    /// Returns true if `rawIp` falls inside Carrier-Grade NAT (`100.64.0.0/10`, RFC 6598).
    public static func isCgnat(_ rawIp: String) -> Bool {
        guard let norm = normalizeIp(rawIp), norm.family == 4, let n = ipv4ToUInt32(norm.ip) else {
            return false
        }
        return inCidr4(n, "100.64.0.0", 10)
    }

    /// Returns true strictly for RFC-1918 IPv4 (`10/8`, `172.16/12`, `192.168/16`) or IPv6 ULA (`fc00::/7`) LAN addresses
    /// that must bind physical Wi-Fi or personal hotspot to bypass VPN/Fake-IP/cellular (§2.2, §2.3, §2.6, #8485).
    public static func isPrivateRfc1918OrUlaIp(_ rawIp: String) -> Bool {
        guard let norm = normalizeIp(rawIp) else { return false }
        if norm.family == 4 {
            guard let n = ipv4ToUInt32(norm.ip) else { return false }
            return inCidr4(n, "10.0.0.0", 8)
                || inCidr4(n, "172.16.0.0", 12)
                || inCidr4(n, "192.168.0.0", 16)
        }
        let groups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
        guard groups.count == 8 else { return false }
        let isAwsImds6 = groups == [0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254]
        return !isAwsImds6 && (groups[0] & 0xfe00) == 0xfc00
    }

    /// Shared public POSIX `getifaddrs()` snapshotter (zero private APIs, zero MAC/SSID/Location).
    internal static func collectRawInterfaceRecords() -> [EdgeRawInterfaceRecord] {
        var records: [EdgeRawInterfaceRecord] = []
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return records }
        defer { freeifaddrs(first) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = cur {
            let flags = Int32(iface.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let isPointToPoint = (flags & IFF_POINTOPOINT) != 0
            let name = String(cString: iface.pointee.ifa_name)
            if let sa = iface.pointee.ifa_addr {
                let family = Int32(sa.pointee.sa_family)
                if family == AF_INET || family == AF_INET6 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let len = socklen_t(sa.pointee.sa_len)
                    if getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        let rawAddr = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        let prefixLen: Int?
                        if let nm = iface.pointee.ifa_netmask {
                            prefixLen = netmaskPrefixLength(nm, family: family)
                        } else {
                            prefixLen = nil
                        }
                        records.append(EdgeRawInterfaceRecord(
                            name: name,
                            isUp: isUp,
                            isRunning: isRunning,
                            isLoopback: isLoopback,
                            isPointToPoint: isPointToPoint,
                            family: family == AF_INET ? 4 : 6,
                            address: rawAddr,
                            prefixLength: prefixLen
                        ))
                    }
                }
            }
            cur = iface.pointee.ifa_next
        }
        return records
    }

    /// Public POSIX `getifaddrs()` reader for active Wi-Fi (`en0`) subnet & VPN tunnel presence (§2.1, `#8485`, `#8583`).
    /// Preserves active `en0` private RFC-1918/ULA LAN when `hasWifiPath == false` ONLY if `allowCoexistingEn0` is true
    /// and no Personal Hotspot (`bridge*`) is active. Zero private APIs; NEVER reads SSID, BSSID, MAC addresses, or Location.
    public static func collectWifiInterfaceInfo(
        hasWifiPath: Bool,
        hasOtherInterface: Bool,
        allowCoexistingEn0: Bool = true
    ) -> EdgeWifiInterfaceInfo? {
        let records = collectRawInterfaceRecords()
        return extractWifiInterfaceInfo(
            from: records,
            hasWifiPath: hasWifiPath,
            hasOtherInterface: hasOtherInterface,
            allowCoexistingEn0: allowCoexistingEn0
        )
    }

    /// Public POSIX `getifaddrs()` reader for active iOS Personal Hotspot (`bridge*`, e.g. `bridge100`) (`#8485`, `#8533`).
    /// Excludes VPN/tun/wg/ppp/loopback/point-to-point/cellular interfaces and requires a valid private RFC-1918 (`1...30`)
    /// or IPv6 ULA prefix. Zero PII (never SSID/BSSID/MAC/client list).
    public static func collectHotspotInterfaceInfo() -> EdgeHotspotInterfaceInfo? {
        let records = collectRawInterfaceRecords()
        return extractHotspotInterfaceInfo(from: records)
    }

    /// Pure testable extraction of both Wi-Fi (`en0`) and Personal Hotspot (`bridge*`) from one `getifaddrs()` snapshot (`#8485`, `#8533`, `#8583`).
    /// When `hasWifiPath == false` and a `bridge*` hotspot is active, stale `en0` entries are suppressed so Personal Hotspot
    /// over 5G never misreports an old Wi-Fi subnet or hijacks `edge_tunnel`.
    internal static func extractLocalInterfaces(
        from records: [EdgeRawInterfaceRecord],
        hasWifiPath: Bool,
        hasOtherInterface: Bool,
        allowCoexistingEn0: Bool = true
    ) -> (wifi: EdgeWifiInterfaceInfo?, hotspot: EdgeHotspotInterfaceInfo?) {
        let hotspot = extractHotspotInterfaceInfo(from: records)
        let wifi = extractWifiInterfaceInfo(
            from: records,
            hasWifiPath: hasWifiPath,
            hasOtherInterface: hasOtherInterface,
            allowCoexistingEn0: allowCoexistingEn0 && (hotspot?.available != true)
        )
        return (wifi, hotspot)
    }

    /// Reads both Wi-Fi (`en0`) and Personal Hotspot (`bridge*`) from a single atomic `getifaddrs()` snapshot (`#8485`, `#8533`, `#8583`).
    public static func collectLocalInterfaces(
        hasWifiPath: Bool,
        hasOtherInterface: Bool,
        allowCoexistingEn0: Bool = true
    ) -> (wifi: EdgeWifiInterfaceInfo?, hotspot: EdgeHotspotInterfaceInfo?) {
        let records = collectRawInterfaceRecords()
        return extractLocalInterfaces(
            from: records,
            hasWifiPath: hasWifiPath,
            hasOtherInterface: hasOtherInterface,
            allowCoexistingEn0: allowCoexistingEn0
        )
    }

    private static func netmaskPrefixLength(_ sa: UnsafePointer<sockaddr>, family: Int32) -> Int? {
        if family == AF_INET {
            let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let mask = UInt32(bigEndian: sin.sin_addr.s_addr)
            return contiguousPrefixLength32(mask)
        }
        if family == AF_INET6 {
            let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
            var count = 0
            var seenZero = false
            for b in bytes {
                for bit in (0..<8).reversed() {
                    let isOne = ((b >> bit) & 1) == 1
                    if isOne {
                        if seenZero { return nil }
                        count += 1
                    } else {
                        seenZero = true
                    }
                }
            }
            return count
        }
        return nil
    }

    private static func contiguousPrefixLength32(_ mask: UInt32) -> Int? {
        var count = 0
        var seenZero = false
        for bit in (0..<32).reversed() {
            let isOne = ((mask >> bit) & 1) == 1
            if isOne {
                if seenZero { return nil }
                count += 1
            } else {
                seenZero = true
            }
        }
        return count
    }

    internal static func uint32ToIpv4(_ value: UInt32) -> String {
        "\((value >> 24) & 0xff).\((value >> 16) & 0xff).\((value >> 8) & 0xff).\(value & 0xff)"
    }

    internal static func ipv4SubnetRange(ip: String, prefixLength: Int) -> (network: UInt32, broadcast: UInt32)? {
        guard prefixLength >= 0 && prefixLength <= 32, let n = ipv4ToUInt32(ip) else { return nil }
        let mask: UInt32 = prefixLength == 0 ? 0 : (UInt32.max << UInt32(32 - prefixLength))
        let network = n & mask
        let broadcast = network | ~mask
        return (network, broadcast)
    }

    internal static func extractWifiInterfaceInfo(
        from records: [EdgeRawInterfaceRecord],
        hasWifiPath: Bool,
        hasOtherInterface: Bool,
        gateway: String? = nil,
        dnsServers: [String] = [],
        allowCoexistingEn0: Bool = true
    ) -> EdgeWifiInterfaceInfo? {
        let active = records.filter { $0.isUp && $0.isRunning && !$0.isLoopback }
        let nonP2PActive = active.filter { !$0.isPointToPoint }

        // Detect VPN tunnel interfaces (`utun*`, `ipsec*`, `ppp*`, `tun*`, `wg*`) with non-link-local / non-loopback address
        var vpnDetected = hasOtherInterface
        if !vpnDetected {
            for r in active {
                let lower = r.name.lowercased()
                guard lower.hasPrefix("utun") || lower.hasPrefix("ipsec") || lower.hasPrefix("ppp")
                    || lower.hasPrefix("tun") || lower.hasPrefix("wg") else { continue }
                guard let norm = normalizeIp(r.address) else { continue }
                if norm.family == 4 {
                    if let n = ipv4ToUInt32(norm.ip), !inCidr4(n, "127.0.0.0", 8), !inCidr4(n, "169.254.0.0", 16) {
                        vpnDetected = true
                        break
                    }
                } else {
                    let groups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
                    if groups.count == 8 {
                        let isLoopback = groups[0..<7].allSatisfy { $0 == 0 } && groups[7] == 1
                        let isLinkLocal = (groups[0] & 0xffc0) == 0xfe80
                        if !isLoopback && !isLinkLocal && !groups.allSatisfy({ $0 == 0 }) {
                            vpnDetected = true
                            break
                        }
                    }
                }
            }
        }

        // Prefer `en0` (iOS physical Wi-Fi).
        // When `hasWifiPath == false` (e.g. 5G cellular default route coexisting with a no-internet field Wi-Fi router, #8485, #8533),
        // ONLY inspect active non-P2P `en0` and require a strictly private RFC-1918 IPv4 (`1...30`) or IPv6 ULA address.
        let en0Records = nonP2PActive.filter { $0.name == "en0" }
        let candidateIfaceName: String
        let wifiRecords: [EdgeRawInterfaceRecord]
        let requirePrivateLanOnly: Bool
        if hasWifiPath {
            if !en0Records.isEmpty {
                candidateIfaceName = "en0"
                wifiRecords = en0Records
            } else if let fallback = nonP2PActive.first(where: { $0.name.hasPrefix("en") }) {
                candidateIfaceName = fallback.name
                wifiRecords = nonP2PActive.filter { $0.name == fallback.name }
            } else {
                return nil
            }
            requirePrivateLanOnly = false
        } else {
            // Suppress stale `en0` when `wifiMonitor` reports Wi-Fi unavailable (`allowCoexistingEn0 == false`)
            // OR when an active `bridge*` Personal Hotspot is running under a non-Wi-Fi default route (`#8583 ①`).
            let hotspotActive = extractHotspotInterfaceInfo(from: records)?.available == true
            guard allowCoexistingEn0, !hotspotActive, !en0Records.isEmpty else { return nil }
            candidateIfaceName = "en0"
            wifiRecords = en0Records
            requirePrivateLanOnly = true
        }

        var chosenIpv4: String?
        var chosenPrefix: Int?
        var chosenCidr: String?
        var ipv6List: [String] = []
        var seenV6 = Set<String>()

        for r in wifiRecords {
            guard let norm = normalizeIp(r.address) else { continue }
            if norm.family == 4 {
                guard let n = ipv4ToUInt32(norm.ip) else { continue }
                // Exclude loopback, link-local, Fake-IP 198.18.0.0/15, and CGNAT 100.64.0.0/10 (§2.1, #8485)
                if inCidr4(n, "127.0.0.0", 8) || inCidr4(n, "169.254.0.0", 16)
                    || inCidr4(n, "198.18.0.0", 15) || inCidr4(n, "100.64.0.0", 10) {
                    continue
                }
                if requirePrivateLanOnly {
                    guard isPrivateRfc1918OrUlaIp(norm.ip),
                          let pfx = r.prefixLength, (1...30).contains(pfx) else {
                        continue
                    }
                }
                if chosenIpv4 == nil {
                    chosenIpv4 = norm.ip
                    if let pfx = r.prefixLength, pfx >= 1 && pfx <= 32,
                       let range = ipv4SubnetRange(ip: norm.ip, prefixLength: pfx) {
                        chosenPrefix = pfx
                        chosenCidr = "\(uint32ToIpv4(range.network))/\(pfx)"
                    }
                }
            } else {
                let groups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
                guard groups.count == 8 else { continue }
                let isAllZero = groups.allSatisfy { $0 == 0 }
                let isLoopback = groups[0..<7].allSatisfy { $0 == 0 } && groups[7] == 1
                let isLinkLocal = (groups[0] & 0xffc0) == 0xfe80
                let isMulticast = (groups[0] & 0xff00) == 0xff00
                if isAllZero || isLoopback || isLinkLocal || isMulticast { continue }
                if requirePrivateLanOnly && !isPrivateRfc1918OrUlaIp(norm.ip) { continue }
                if seenV6.insert(norm.ip).inserted {
                    ipv6List.append(norm.ip)
                }
            }
        }

        // Filter Fake-IP and CGNAT from DNS servers and gateway (§2.1, #8485)
        let cleanDns = dnsServers.compactMap { raw -> String? in
            guard let norm = normalizeIp(raw), !isFakeIp(norm.ip), !isCgnat(norm.ip) else { return nil }
            return norm.ip
        }
        let cleanGateway: String? = gateway.flatMap { raw in
            guard let norm = normalizeIp(raw), !isFakeIp(norm.ip), !isCgnat(norm.ip) else { return nil }
            return norm.ip
        }

        guard chosenIpv4 != nil || !ipv6List.isEmpty else { return nil }
        return EdgeWifiInterfaceInfo(
            available: true,
            interfaceName: candidateIfaceName,
            ipv4: chosenIpv4,
            prefixLength: chosenPrefix,
            cidr: chosenCidr,
            ipv6: ipv6List.sorted(),
            gateway: cleanGateway,
            dnsServers: cleanDns,
            vpnActive: vpnDetected,
            vpnLockdown: false
        )
    }

    /// Pure non-PII iOS Personal Hotspot (`bridge*`, e.g. `bridge100`) extractor (`#8485`, `#8517 ①`, `#8533 ①`):
    /// - Strictly whitelists active non-loopback, non-point-to-point `bridge*` interfaces (excludes `utun*`, `tun*`,
    ///   `wg*`, `ppp*`, `ipsec*`, `lo*`, `en*`, `pdp_ip*`, `awdl*`, `llw*`).
    /// - Requires at least one valid private RFC-1918 IPv4 with `prefixLength in 1...30` (rejecting Fake-IP, CGNAT,
    ///   loopback, link-local, public, and `/31`+`/32`) OR a valid IPv6 ULA (`fc00::/7`, excluding AWS IMDS).
    /// - Prefers `bridge100`, then lexicographical `bridge*` order. ZERO PII.
    internal static func extractHotspotInterfaceInfo(
        from records: [EdgeRawInterfaceRecord]
    ) -> EdgeHotspotInterfaceInfo? {
        let activeBridge = records.filter { r in
            guard r.isUp && r.isRunning && !r.isLoopback && !r.isPointToPoint else { return false }
            let lower = r.name.lowercased()
            return lower.hasPrefix("bridge")
        }
        guard !activeBridge.isEmpty else { return nil }

        let grouped = Dictionary(grouping: activeBridge, by: \.name)
        let orderedNames = grouped.keys.sorted { lhs, rhs in
            if lhs == "bridge100" && rhs != "bridge100" { return true }
            if rhs == "bridge100" && lhs != "bridge100" { return false }
            return lhs < rhs
        }

        for ifaceName in orderedNames {
            guard let ifaceRecords = grouped[ifaceName] else { continue }
            var chosenIpv4: String?
            var chosenPrefix: Int?
            var chosenCidr: String?
            var ipv6List: [String] = []
            var seenV6 = Set<String>()

            for r in ifaceRecords {
                guard let norm = normalizeIp(r.address) else { continue }
                if norm.family == 4 {
                    guard isPrivateRfc1918OrUlaIp(norm.ip),
                          !isFakeIp(norm.ip),
                          !isCgnat(norm.ip),
                          let pfx = r.prefixLength,
                          (1...30).contains(pfx),
                          let range = ipv4SubnetRange(ip: norm.ip, prefixLength: pfx) else {
                        continue
                    }
                    if chosenIpv4 == nil {
                        chosenIpv4 = norm.ip
                        chosenPrefix = pfx
                        chosenCidr = "\(uint32ToIpv4(range.network))/\(pfx)"
                    }
                } else {
                    guard isPrivateRfc1918OrUlaIp(norm.ip) else { continue }
                    if seenV6.insert(norm.ip).inserted {
                        ipv6List.append(norm.ip)
                    }
                }
            }

            if chosenIpv4 != nil || !ipv6List.isEmpty {
                return EdgeHotspotInterfaceInfo(
                    available: true,
                    interfaceName: ifaceName,
                    ipv4: chosenIpv4,
                    prefixLength: chosenPrefix,
                    cidr: chosenCidr,
                    ipv6: ipv6List.sorted()
                )
            }
        }
        return nil
    }

    /// Deterministic non-PII topology signature covering path status, interfaces, Wi-Fi subnet, and Hotspot subnet.
    /// Any change (hotspot ON/OFF/subnet change, offline `en0` attach/detach/IP change, path transition) MUST rotate `networkEpoch` (`#8517 ①`, `#8533 ①`).
    public static func networkTopologySignature(
        status: String,
        interfaceTypes: [String],
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?
    ) -> String {
        let typesStr = interfaceTypes.sorted().joined(separator: ",")
        let wifiStr: String
        if let wifi, wifi.available {
            wifiStr = "\(wifi.interfaceName)|\(wifi.ipv4 ?? "")/\(wifi.prefixLength.map(String.init) ?? "")|\(wifi.ipv6.sorted().joined(separator: ","))|\(wifi.vpnActive ? 1 : 0)|\(wifi.vpnLockdown ? 1 : 0)"
        } else {
            wifiStr = "none"
        }
        let hsStr: String
        if let hotspot, hotspot.available {
            hsStr = "\(hotspot.interfaceName)|\(hotspot.ipv4 ?? "")/\(hotspot.prefixLength.map(String.init) ?? "")|\(hotspot.ipv6.sorted().joined(separator: ","))"
        } else {
            hsStr = "none"
        }
        return "\(status)#\(typesStr)#wifi=\(wifiStr)#hs=\(hsStr)"
    }

    /// Strict canonical `host_port` parser (§1.2):
    /// - IPv4: `192.168.31.10:22` (rejects ambiguous IPv4 spellings)
    /// - IPv6: `[fd00::10]:22` (brackets required; zone ID `%en0` rejected)
    /// - Hostname: `printer.local:9100` (ASCII DNS 1..253 chars, no scheme/path/query/fragment/userinfo/whitespace/control)
    /// - Port: `1..65535` (no leading `+`, no leading zeroes)
    public static func parseHostPort(_ raw: String) throws -> EdgeParsedHostPort {
        guard !raw.isEmpty, raw.count <= 265 else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "host_port target is empty or exceeds max length")
        }
        // Reject whitespace, control chars, scheme, path, query, fragment, userinfo, backslash
        for scalar in raw.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value >= 0x7F {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "host_port contains whitespace, control, or non-ASCII characters")
            }
        }
        if raw.contains("://") || raw.contains("/") || raw.contains("?") || raw.contains("#") || raw.contains("@") || raw.contains("\\") {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "host_port must not contain scheme, path, query, fragment, or userinfo")
        }

        let hostPart: String
        let portStr: String
        let bracketedIPv6: Bool

        if raw.hasPrefix("[") {
            guard let closeIdx = raw.firstIndex(of: "]") else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "unclosed IPv6 bracket in host_port")
            }
            let afterClose = raw.index(after: closeIdx)
            guard afterClose < raw.endIndex, raw[afterClose] == ":" else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "IPv6 host_port requires :port after ]")
            }
            hostPart = String(raw[raw.index(after: raw.startIndex)..<closeIdx])
            portStr = String(raw[raw.index(after: afterClose)...])
            bracketedIPv6 = true
            // Zone ID `%en0` strictly rejected (§1.2)
            guard !hostPart.isEmpty, !hostPart.contains("%"), !hostPart.contains("["), !hostPart.contains("]") else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid IPv6 literal or forbidden zone ID in host_port")
            }
        } else {
            guard !raw.contains("["), !raw.contains("]") else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "malformed brackets in host_port")
            }
            guard let colonIdx = raw.lastIndex(of: ":") else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "host_port requires :port")
            }
            hostPart = String(raw[..<colonIdx])
            portStr = String(raw[raw.index(after: colonIdx)...])
            // Unbracketed IPv6 has multiple colons & '%' zone IDs are strictly forbidden (§1.2)
            guard !hostPart.contains(":"), !hostPart.contains("%") else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "IPv6 host_port must enclose address in brackets and omit zone IDs")
            }
            bracketedIPv6 = false
        }

        // Strict port: digits only, 1..65535, no leading '+', no leading zero
        guard !portStr.isEmpty,
              portStr.count <= 5,
              portStr.first != "0",
              portStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(portStr),
              (1...65535).contains(port) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port in host_port")
        }

        let lowerHost = hostPart.lowercased()
        if bracketedIPv6 {
            var addr6 = in6_addr()
            guard inet_pton(AF_INET6, lowerHost, &addr6) == 1, let norm = normalizeIp(lowerHost) else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid IPv6 literal in host_port")
            }
            // Reject IPv4-mapped IPv6 literals (`[::ffff:192.168.1.1]:22`, `[::ffff:7f00:1]:22`) to match Daemon `ssrf.ts:288` (#7874 I3)
            guard norm.family == 6 else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "IPv4-mapped IPv6 literals must use canonical IPv4 host:port")
            }
            // Emit shortest canonical RFC 5952 IPv6 via inet_ntop without String(cString:) warning
            var outBuf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let canonicalV6: String
            if inet_ntop(AF_INET6, &addr6, &outBuf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                canonicalV6 = String(decoding: outBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
            } else {
                canonicalV6 = norm.ip
            }
            return EdgeParsedHostPort(host: norm.ip, port: port, isIpLiteral: true, ipFamily: 6, canonical: "[\(canonicalV6)]:\(port)")
        }

        // Reject ambiguous IPv4 spellings (`0177.0.0.1`, `127.1`, `0x7f000001`, decimal integers)
        if hasAmbiguousIpSpelling(lowerHost) {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "ambiguous IP spelling forbidden in host_port")
        }

        // Strict dotted-quad IPv4
        var addr4 = in_addr()
        if inet_pton(AF_INET, lowerHost, &addr4) == 1, let norm = normalizeIp(lowerHost), norm.family == 4 {
            return EdgeParsedHostPort(host: norm.ip, port: port, isIpLiteral: true, ipFamily: 4, canonical: "\(norm.ip):\(port)")
        }

        // Strict ASCII DNS hostname (1..253 chars, labels 1..63 chars, [a-z0-9-], no leading/trailing '-', no empty labels,
        // and final label must NOT be all-numeric so `192.168.1.999` / `foo.123` never fall through, matching Daemon `ssrf.ts:320`, #7874 I3)
        guard !lowerHost.isEmpty, lowerHost.count <= 253, !lowerHost.hasPrefix("."), !lowerHost.hasSuffix(".") else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid hostname in host_port")
        }
        let labels = lowerHost.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard !label.isEmpty, label.count <= 63, label.first != "-", label.last != "-" else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid hostname label in host_port")
            }
            guard label.allSatisfy({ ch in
                (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") || ch == "-"
            }) else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "illegal character in host_port hostname")
            }
        }
        if let lastLabel = labels.last, lastLabel.allSatisfy({ $0 >= "0" && $0 <= "9" }) {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "hostname final label cannot be all-numeric")
        }
        return EdgeParsedHostPort(host: lowerHost, port: port, isIpLiteral: false, ipFamily: nil, canonical: "\(lowerHost):\(port)")
    }

    /// Resolve and SSRF-verify a `host_port` target (blocks loopback, own IPs, metadata, link-local, multicast,
    /// `198.18.0.0/15`, IPv6 transition/reserved, forbidden control ports, and mixed-record DNS responses).
    public static func resolveAndVerifyHostPort(
        _ raw: String,
        policy: EdgeSSRFPolicy,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> EdgeVerifiedHostPortPlan {
        let parsed = try parseHostPort(raw)
        if policy.forbiddenPorts().contains(parsed.port) {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "target port \(parsed.port) is a protected control port")
        }
        let localIps = policy.localInterfaceIps()
        let rawResolved: [EdgeResolvedAddress]
        if parsed.isIpLiteral, let fam = parsed.ipFamily {
            rawResolved = [EdgeResolvedAddress(address: parsed.host, family: fam)]
        } else {
            do {
                if let deadline {
                    rawResolved = try await lookupWithDeadline(hostname: parsed.host, lookupAll: policy.lookupAll, deadline: deadline)
                } else {
                    rawResolved = try await policy.lookupAll(parsed.host)
                }
            } catch let err as EdgeFailure {
                throw err
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS lookup failed", targetUnreachable: true)
            }
        }
        guard !rawResolved.isEmpty else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS returned no addresses", targetUnreachable: true)
        }
        var verified: [EdgeResolvedAddress] = []
        for entry in rawResolved {
            guard let norm = normalizeIp(entry.address) else {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid resolved IP")
            }
            let hostPortKey = "\(norm.ip):\(parsed.port)"
            if !policy.testAllowLoopbackHosts.contains(hostPortKey) {
                let cls = classifyIp(norm.ip, localIps: localIps)
                if cls == .forbidden {
                    throw EdgeFailure(.edgeSSRFBlocked, localDetail: "resolved address includes a forbidden destination")
                }
                if cls == .privateLAN && !policy.allowApprovedPrivate {
                    throw EdgeFailure(.edgeSSRFBlocked, localDetail: "private LAN destination requires explicit approval")
                }
            }
            verified.append(EdgeResolvedAddress(address: norm.ip, family: norm.family))
        }
        let pinned = verified[0]
        return EdgeVerifiedHostPortPlan(target: parsed, pinnedIp: pinned.address, family: pinned.family, allResolved: verified)
    }

    /// Merges OS local interface IPs with Wi-Fi and Personal Hotspot local gateway IPs so self-connection is impossible (`#8485`, `#8533`).
    public static func collectAllLocalIps(
        base: Set<String>,
        wifi: EdgeWifiInterfaceInfo? = nil,
        hotspot: EdgeHotspotInterfaceInfo? = nil
    ) -> Set<String> {
        var out = base
        if let wifi {
            if let v4 = wifi.ipv4, let n4 = normalizeIp(v4) { out.insert(n4.ip) }
            for v6 in wifi.ipv6 {
                if let n6 = normalizeIp(v6) { out.insert(n6.ip) }
            }
        }
        if let hotspot {
            if let v4 = hotspot.ipv4, let n4 = normalizeIp(v4) { out.insert(n4.ip) }
            for v6 in hotspot.ipv6 {
                if let n6 = normalizeIp(v6) { out.insert(n6.ip) }
            }
        }
        return out
    }

    public static func hasValidPrivateWifi(_ wifi: EdgeWifiInterfaceInfo?) -> Bool {
        guard let wifi, wifi.available else { return false }
        let hasV4 = wifi.ipv4.flatMap { ip in
            guard let pfx = wifi.prefixLength, (1...30).contains(pfx),
                  isPrivateRfc1918OrUlaIp(ip), !isFakeIp(ip), !isCgnat(ip) else { return false }
            return true
        } ?? false
        let hasV6 = wifi.ipv6.contains(where: isPrivateRfc1918OrUlaIp)
        return hasV4 || hasV6
    }

    public static func hasValidPrivateHotspot(_ hotspot: EdgeHotspotInterfaceInfo?) -> Bool {
        guard let hotspot, hotspot.available else { return false }
        let hasV4 = hotspot.ipv4.flatMap { ip in
            guard let pfx = hotspot.prefixLength, (1...30).contains(pfx),
                  isPrivateRfc1918OrUlaIp(ip), !isFakeIp(ip), !isCgnat(ip) else { return false }
            return true
        } ?? false
        let hasV6 = hotspot.ipv6.contains(where: isPrivateRfc1918OrUlaIp)
        return hasV4 || hasV6
    }

    /// True if `rawIp` is `0.0.0.0`, `255.255.255.255`, or the network/directed-broadcast address of active Wi-Fi or Hotspot IPv4 subnet (`#8485`, `#8533`).
    public static func isDirectedBroadcastOrNetworkOnAnyLan(
        _ rawIp: String,
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?
    ) -> Bool {
        guard let norm = normalizeIp(rawIp), norm.family == 4, let targetU32 = ipv4ToUInt32(norm.ip) else {
            return false
        }
        if targetU32 == UInt32.max || targetU32 == 0 { return true }
        if let wifi, let v4 = wifi.ipv4, let pfx = wifi.prefixLength, (1...30).contains(pfx),
           let range = ipv4SubnetRange(ip: v4, prefixLength: pfx),
           (targetU32 == range.network || targetU32 == range.broadcast) {
            return true
        }
        if let hotspot, let v4 = hotspot.ipv4, let pfx = hotspot.prefixLength, (1...30).contains(pfx),
           let range = ipv4SubnetRange(ip: v4, prefixLength: pfx),
           (targetU32 == range.network || targetU32 == range.broadcast) {
            return true
        }
        return false
    }

    /// True when `rawIp` lies strictly inside the actual private IPv4 subnet (`prefixLength in 1...30`) or IPv6 ULA `/64`,
    /// excluding own IP, network address, directed broadcast, subnet-router anycast, Fake-IP, and CGNAT (`#8485`).
    public static func isInActualPrivateSubnet(
        _ rawIp: String,
        lanIpv4: String?,
        lanPrefixLength: Int?,
        lanIpv6s: [String]
    ) -> Bool {
        guard let norm = normalizeIp(rawIp),
              isPrivateRfc1918OrUlaIp(norm.ip),
              !isFakeIp(norm.ip),
              !isCgnat(norm.ip) else {
            return false
        }
        if norm.family == 4 {
            guard let lanV4 = lanIpv4,
                  let pfx = lanPrefixLength,
                  (1...30).contains(pfx),
                  let lanNorm = normalizeIp(lanV4),
                  lanNorm.family == 4,
                  isPrivateRfc1918OrUlaIp(lanNorm.ip),
                  !isFakeIp(lanNorm.ip),
                  !isCgnat(lanNorm.ip),
                  let targetU32 = ipv4ToUInt32(norm.ip),
                  let lanU32 = ipv4ToUInt32(lanNorm.ip),
                  targetU32 != lanU32,
                  let range = ipv4SubnetRange(ip: lanNorm.ip, prefixLength: pfx) else {
                return false
            }
            return targetU32 > range.network && targetU32 < range.broadcast
        } else {
            let targetGroups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
            guard targetGroups.count == 8, !targetGroups[4..<8].allSatisfy({ $0 == 0 }) else { return false }
            for v6 in lanIpv6s where isPrivateRfc1918OrUlaIp(v6) {
                guard let v6Norm = normalizeIp(v6), v6Norm.family == 6, v6Norm.ip != norm.ip else { continue }
                let lanGroups = v6Norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
                if lanGroups.count == 8 && targetGroups[0..<4] == lanGroups[0..<4] {
                    return true
                }
            }
            return false
        }
    }

    /// True when `rawIp` is allowed in the clamped private scan subnet (`/24` around phone IPv4 when prefix `< 24`,
    /// or actual `/24../30` such as hotspot `/28`, or IPv6 ULA `/64`), excluding own IP, network, directed broadcast,
    /// CGNAT, Fake-IP, and any forbidden address (`#8485`, `#8533`).
    public static func isAllowedTcpBatchLanIp(
        _ rawIp: String,
        lanIpv4: String?,
        lanPrefixLength: Int?,
        lanIpv6s: [String],
        localIps: Set<String>
    ) -> Bool {
        guard !rawIp.contains("%"), !hasAmbiguousIpSpelling(rawIp), let norm = normalizeIp(rawIp) else {
            return false
        }
        if localIps.contains(norm.ip) || isFakeIp(norm.ip) || isCgnat(norm.ip)
            || !isPrivateRfc1918OrUlaIp(norm.ip) || classifyIp(norm.ip, localIps: localIps) != .privateLAN {
            return false
        }
        if norm.family == 4 {
            guard let lanV4 = lanIpv4,
                  let pfx = lanPrefixLength,
                  (8...30).contains(pfx),
                  isPrivateRfc1918OrUlaIp(lanV4),
                  !isFakeIp(lanV4),
                  !isCgnat(lanV4),
                  let lanNorm = normalizeIp(lanV4),
                  let targetU32 = ipv4ToUInt32(norm.ip),
                  let lanU32 = ipv4ToUInt32(lanNorm.ip),
                  targetU32 != lanU32,
                  let fullRange = ipv4SubnetRange(ip: lanNorm.ip, prefixLength: pfx),
                  targetU32 > fullRange.network && targetU32 < fullRange.broadcast else {
                return false
            }
            let effectivePrefix = max(pfx, 24)
            guard let effRange = ipv4SubnetRange(ip: lanNorm.ip, prefixLength: effectivePrefix) else { return false }
            return targetU32 > effRange.network && targetU32 < effRange.broadcast
        } else {
            return isInActualPrivateSubnet(norm.ip, lanIpv4: nil, lanPrefixLength: nil, lanIpv6s: lanIpv6s)
        }
    }

    /// Strict per-target hard ACL for `mobile.net.tcp_batch` on Wi-Fi (§2.2).
    public static func isAllowedTcpBatchTarget(
        ip rawIp: String,
        port: Int,
        wifi: EdgeWifiInterfaceInfo,
        localIps: Set<String>,
        forbiddenPorts: Set<Int>
    ) -> Bool {
        guard wifi.available, (1...65535).contains(port), !forbiddenPorts.contains(port) else {
            return false
        }
        let allLocal = collectAllLocalIps(base: localIps, wifi: wifi, hotspot: nil)
        return isAllowedTcpBatchLanIp(
            rawIp,
            lanIpv4: wifi.ipv4,
            lanPrefixLength: wifi.prefixLength,
            lanIpv6s: wifi.ipv6,
            localIps: allLocal
        )
    }

    /// Strict per-target hard ACL for `mobile.net.tcp_batch` on Personal Hotspot (`#8485`, `#8533`).
    public static func isAllowedTcpBatchHotspotTarget(
        ip rawIp: String,
        port: Int,
        hotspot: EdgeHotspotInterfaceInfo,
        localIps: Set<String>,
        forbiddenPorts: Set<Int>
    ) -> Bool {
        guard hotspot.available, (1...65535).contains(port), !forbiddenPorts.contains(port) else {
            return false
        }
        let allLocal = collectAllLocalIps(base: localIps, wifi: nil, hotspot: hotspot)
        return isAllowedTcpBatchLanIp(
            rawIp,
            lanIpv4: hotspot.ipv4,
            lanPrefixLength: hotspot.prefixLength,
            lanIpv6s: hotspot.ipv6,
            localIps: allLocal
        )
    }

    /// Strict unicast-only check for `mobile.net.udp` (§2.5, `#8485`): blocks broadcast (`255.255.255.255`),
    /// active Wi-Fi & Hotspot IPv4 directed broadcast & network address, multicast, loopback, own/gateway IP,
    /// link-local/metadata, `198.18.0.0/15`.
    public static func isBroadcastOrDisallowedUdpIp(
        _ rawIp: String,
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo? = nil,
        localIps: Set<String>
    ) -> Bool {
        guard let norm = normalizeIp(rawIp) else { return true }
        let allLocal = collectAllLocalIps(base: localIps, wifi: wifi, hotspot: hotspot)
        if classifyIp(norm.ip, localIps: allLocal) == .forbidden { return true }
        if isDirectedBroadcastOrNetworkOnAnyLan(norm.ip, wifi: wifi, hotspot: hotspot) {
            return true
        }
        return false
    }

    /// Builds a strict literal-IP `NWEndpoint` (`port: .any`) for `NWParameters.requiredLocalEndpoint`.
    /// Rejects hostnames, zone IDs, ambiguous IPv4 spellings, and IPv4-mapped IPv6.
    internal static func makeLocalEndpoint(ip rawIp: String, expectedFamily: Int? = nil) -> NWEndpoint? {
        let trimmed = rawIp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("%"), !trimmed.contains("["), !hasAmbiguousIpSpelling(trimmed),
              let norm = normalizeIp(trimmed) else {
            return nil
        }
        if trimmed.contains(":") && norm.family != 6 { return nil }
        if let expectedFamily, norm.family != expectedFamily { return nil }
        if norm.family == 4 {
            guard let v4 = IPv4Address(norm.ip) else { return nil }
            return .hostPort(host: .ipv4(v4), port: .any)
        } else {
            guard let v6 = IPv6Address(norm.ip) else { return nil }
            return .hostPort(host: .ipv6(v6), port: .any)
        }
    }

    /// Picks the matching-family local source IP on a Wi-Fi or Hotspot interface for explicit `requiredLocalEndpoint` binding.
    internal static func matchingLocalIp(
        targetIp: String?,
        family: Int,
        lanIpv4: String?,
        lanIpv6s: [String]
    ) -> String? {
        if family == 4 {
            guard let v4 = lanIpv4, let norm = normalizeIp(v4), norm.family == 4 else { return nil }
            return norm.ip
        }
        let targetGroups = targetIp.flatMap { normalizeIp($0)?.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) } }
        var firstUla: String?
        for rawV6 in lanIpv6s where isPrivateRfc1918OrUlaIp(rawV6) {
            guard let norm = normalizeIp(rawV6), norm.family == 6 else { continue }
            if firstUla == nil { firstUla = norm.ip }
            if let tg = targetGroups, tg.count == 8 {
                let lg = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
                if lg.count == 8 && lg[0..<4] == tg[0..<4] {
                    return norm.ip
                }
            }
        }
        return firstUla
    }

    /// Selects the exact physical LAN binding (`.wifi` vs `.hotspot`) for a private RFC-1918 / IPv6 ULA target (`#8485`, `#8533`):
    /// 1. Matches target against physical Wi-Fi's actual private subnet FIRST (supports dual STA+AP and 5G + offline `en0`).
    /// 2. Matches target against active Personal Hotspot's actual private subnet NEXT (binds `requiredLocalEndpoint` + prohibits `.cellular`).
    /// 3. Falls back to routed Wi-Fi ONLY if `allowWifiGatewayRoute == true` and physical Wi-Fi is active.
    /// 4. Fails closed with `.edgeWifiUnavailable` (NEVER silently falls back to `.cellular` or `.defaultRoute`).
    public static func selectPrivateLanBinding(
        targetIp rawIp: String,
        family: Int,
        wifi: EdgeWifiInterfaceInfo?,
        hotspot: EdgeHotspotInterfaceInfo?,
        allowWifiGatewayRoute: Bool = true
    ) throws -> (kind: EdgePrivateLanKind, binding: EdgeFieldDialBinding) {
        let activeWifi = wifi?.available == true ? wifi : nil
        let activeHotspot = hotspot?.available == true ? hotspot : nil

        if let activeWifi,
           isInActualPrivateSubnet(rawIp, lanIpv4: activeWifi.ipv4, lanPrefixLength: activeWifi.prefixLength, lanIpv6s: activeWifi.ipv6) {
            if activeWifi.vpnLockdown {
                throw EdgeFailure(.edgeVpnLockdown, localDetail: "VPN lockdown blocks physical Wi-Fi binding")
            }
            let localIp = matchingLocalIp(targetIp: rawIp, family: family, lanIpv4: activeWifi.ipv4, lanIpv6s: activeWifi.ipv6)
            return (.wifi, .wifi(localIp: localIp))
        }

        if let activeHotspot,
           isInActualPrivateSubnet(rawIp, lanIpv4: activeHotspot.ipv4, lanPrefixLength: activeHotspot.prefixLength, lanIpv6s: activeHotspot.ipv6) {
            guard let localIp = matchingLocalIp(targetIp: rawIp, family: family, lanIpv4: activeHotspot.ipv4, lanIpv6s: activeHotspot.ipv6) else {
                throw EdgeFailure(.edgeWifiUnavailable, localDetail: "hotspot interface lacks matching IP family local address")
            }
            return (.hotspot, .hotspot(localIp: localIp))
        }

        if allowWifiGatewayRoute, let activeWifi {
            if activeWifi.vpnLockdown {
                throw EdgeFailure(.edgeVpnLockdown, localDetail: "VPN lockdown blocks physical Wi-Fi binding")
            }
            let localIp = matchingLocalIp(targetIp: rawIp, family: family, lanIpv4: activeWifi.ipv4, lanIpv6s: activeWifi.ipv6)
            return (.wifi, .wifi(localIp: localIp))
        }

        throw EdgeFailure(.edgeWifiUnavailable, localDetail: "active Wi-Fi or personal hotspot LAN required for private destination")
    }

    /// Reads OS resolver DNS servers via public `<resolv.h>` (`res_ninit` / `res_getservers`), returning raw literal IP strings.
    /// Callers MUST filter via `filterSystemDnsServers` before use (`#8485`, `#8517 ③`, `#8533 ②`).
    public static func collectSystemDnsServers() -> [String] {
        var buf = [CChar](repeating: 0, count: 2048)
        let count = as_copy_system_dns_servers(&buf, buf.count)
        guard count > 0 else { return [] }
        let raw = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return raw.split(separator: "\n").map(String.init)
    }

    /// Strictly filters system DNS server candidates (`#8485`, `#8517 ③`, `#8533 ②`):
    /// Rejects loopback (`127/8`, `::1`), unspecified (`0/8`, `::`), link-local (`169.254/16`, `fe80::/10`),
    /// cloud metadata (`169.254.169.254`, `100.100.100.200`, `fd00:ec2::254`), CGNAT (`100.64.0.0/10`),
    /// Fake-IP (`198.18.0.0/15`), multicast/reserved/transition, own local/Wi-Fi/hotspot IPs, and directed broadcasts.
    public static func filterSystemDnsServers(
        _ rawServers: [String],
        localIps: Set<String>,
        wifi: EdgeWifiInterfaceInfo? = nil,
        hotspot: EdgeHotspotInterfaceInfo? = nil
    ) -> [String] {
        let allLocal = collectAllLocalIps(base: localIps, wifi: wifi, hotspot: hotspot)
        var out: [String] = []
        var seen = Set<String>()
        for raw in rawServers {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.count >= 3 && trimmed.count <= 64,
                  !trimmed.contains("%"),
                  !trimmed.contains("["),
                  !hasAmbiguousIpSpelling(trimmed),
                  let norm = normalizeIp(trimmed) else {
                continue
            }
            if trimmed.contains(":") && norm.family != 6 { continue }
            if allLocal.contains(norm.ip) { continue }
            if isFakeIp(norm.ip) || isCgnat(norm.ip) { continue }
            if isDirectedBroadcastOrNetworkOnAnyLan(norm.ip, wifi: wifi, hotspot: hotspot) { continue }
            let cls = classifyIp(norm.ip, localIps: allLocal)
            guard cls != .forbidden else { continue }
            if seen.insert(norm.ip).inserted {
                out.append(norm.ip)
            }
        }
        return out
    }
}

// MARK: - Isolated Pinned-IP Field Network Stack (§2.3, #6725 ①: direct NWConnection, ZERO second DNS lookup)

public struct EdgeFieldHTTPResponse: Sendable, Equatable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data
    public let connectedIp: String
    public let tlsIdentity: String?
    public let redirectBlocked: Bool
}

public struct EdgeFieldDiagResult: Sendable, Equatable {
    public let origin: String
    public let resolvedIps: [String]
    public let connectedIp: String
    public let port: Int
    public let dnsMs: Int
    public let tcpMs: Int
    public let tlsMs: Int?
    public let tlsIdentity: String?
}

/// Strictly isolated pinned-IP field-network HTTP/1.1 + TLS client (§2.3, #6725 ①):
/// - Dials ONLY the verified `plan.pinnedIp` via `Network.NWConnection` (ZERO second DNS lookup, anti-rebinding).
/// - NEVER uses a background `URLSession`, NEVER uses transparent proxies, NEVER reuses connections across targets.
/// - Sets TLS SNI + `SecPolicyCreateSSL(true, sniHost)` + exact `tls_sha256:` leaf pin match BEFORE `.ready`.
/// - Verifies actual `conn.currentPath?.remoteEndpoint` == `(plan.pinnedIp, plan.target.port)` BEFORE calling `beforeWrite` or writing 1 byte.
/// - Invokes deferred `beforeWrite` ONLY AFTER peer IP/port + TLS verification succeed (deferred credential unseal, #6725 ②).
/// - Blocks ALL 3xx redirects (`edge_redirect_blocked`), forces `Accept-Encoding: identity`, rejects non-identity `Content-Encoding` (`edge_withheld`), and enforces `maxResponseBytes` incrementally.
public final class EdgeFieldClient: Sendable {
    public typealias TcpBatchProbeOverride = @Sendable (
        _ target: EdgeTcpBatchTarget,
        _ binding: EdgeFieldDialBinding,
        _ deadline: ContinuousClock.Instant
    ) async throws -> EdgeTcpBatchItemResult

    public let testAllowSelfSignedTls: Bool
    internal let testTcpBatchProbeOverride: TcpBatchProbeOverride?

    public init(
        testAllowSelfSignedTls: Bool = false,
        testTcpBatchProbeOverride: TcpBatchProbeOverride? = nil
    ) {
        self.testAllowSelfSignedTls = testAllowSelfSignedTls
        self.testTcpBatchProbeOverride = testTcpBatchProbeOverride
    }

    /// Ephemeral, non-background, proxy-free configuration spec (kept for policy assertions).
    public static func isolatedConfiguration(timeoutSec: TimeInterval) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutSec
        config.timeoutIntervalForResource = timeoutSec
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.httpMaximumConnectionsPerHost = 1
        config.connectionProxyDictionary = [:]
        return config
    }

    /// Execute one pinned-IP, redirect-blocked, TLS-verified HTTP/1.1 request over `NWConnection`.
    /// `beforeWrite` runs ONLY AFTER `.ready` + peer IP/port check + TLS verification succeed, returning an optional `Authorization` header.
    public func send(
        plan: EdgeVerifiedDialPlan,
        method: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        expectedTlsIdentity: String? = nil,
        binding: EdgeFieldDialBinding? = nil,
        beforeWrite: (@Sendable () async throws -> String?)? = nil,
        onBeforeSend: (@Sendable () async throws -> Void)? = nil,
        timeoutSec: TimeInterval = 15,
        maxResponseBytes: Int = EdgeConstants.maxResultBytes,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil
    ) async throws -> EdgeFieldHTTPResponse {
        onStep?(.dnsResolved)
        let deadline = ContinuousClock.now + .milliseconds(max(1, Int((timeoutSec * 1000).rounded())))

        let isTLS = plan.target.scheme == "https"
        let normalizedPin = expectedTlsIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if isTLS, let pin = normalizedPin, !pin.isEmpty {
            guard pin.hasPrefix("tls_sha256:") else {
                throw EdgeFailure(.edgeDenied, localDetail: "unsupported targetIdentity scheme")
            }
        }
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(plan.target.port)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port")
        }

        let queue = DispatchQueue(label: "com.agentswitch.edge.field.http")
        let observedIdentity = LockedBox<String?>(nil)
        let trustFailure = LockedBox<EdgeFailure?>(nil)

        let effectiveBinding: EdgeFieldDialBinding = binding ?? (EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp) ? .wifi() : .defaultRoute)
        let params: NWParameters
        if isTLS {
            let tlsOptions = Self.makeTLSOptions(
                sniHost: plan.target.hostname,
                expectedPin: normalizedPin,
                allowSelfSignedForTests: testAllowSelfSignedTls,
                observedIdentity: observedIdentity,
                trustFailure: trustFailure,
                verifyQueue: queue
            )
            params = try Self.makeFieldTLSParameters(tlsOptions: tlsOptions, binding: effectiveBinding)
        } else {
            params = try Self.makeFieldTCPParameters(binding: effectiveBinding)
        }

        // Dial strictly the verified pinned IP (ZERO second DNS lookup!)
        let conn = NWConnection(host: NWEndpoint.Host(plan.pinnedIp), port: nwPort, using: params)
        defer { conn.cancel() }

        try await Self.waitForReady(
            conn: conn,
            queue: queue,
            deadline: deadline,
            trustFailure: trustFailure
        )
        onStep?(isTLS ? .tlsVerified : .tcpConnected)

        // Pre-write peer IP & port verification (#6725 ①): refuse to write if evidence is missing or mismatched!
        let verifiedPeerIp = try EdgeSSRF.verifyConnectedPeer(
            connection: conn,
            expectedIp: plan.pinnedIp,
            expectedPort: plan.target.port
        )
        if let err = trustFailure.withLock({ $0 }) {
            throw err
        }
        let observedTls = observedIdentity.withLock { $0 }
        if isTLS, let pin = normalizedPin, !pin.isEmpty, observedTls != pin {
            throw EdgeFailure(.edgeDenied, localDetail: "TLS certificate pin mismatch")
        }

        // Initial deadline check before reporting `.requestSent`
        guard ContinuousClock.now < deadline else {
            throw EdgeFailure(.edgeExpired, localDetail: "request deadline exceeded before write")
        }

        // Synchronous pre-send progress & durable persistence hook BEFORE credential unseal & first socket byte (#6789 P0-2, #6849 ①, #6976 ②)
        try await onBeforeSend?()
        // Re-check deadline AFTER `onBeforeSend` returns so an expired pre-write hook NEVER unseals credentials or writes bytes!
        guard ContinuousClock.now < deadline else {
            throw EdgeFailure(.edgeExpired, localDetail: "deadline expired before socket send", requestSent: false)
        }

        // Deferred pre-write recheck & credential unseal AFTER the last network await so mid-flight credential rotation/deletion
        // or network change is caught with zero awaits remaining before socket write (#6725 ②, #6976 ②)
        let authHeader = try await beforeWrite?()
        if let authHeader, !authHeader.isEmpty, !isTLS {
            throw EdgeFailure(.edgeDenied, localDetail: "credentials require https")
        }

        // Build HTTP/1.1 request with original Host header, forced identity encoding, Connection: close
        let reqBytes = Self.buildHTTP11Request(
            method: method.uppercased(),
            path: plan.target.relativePath,
            hostHeader: plan.target.hostHeaderValue,
            headers: headers,
            authHeader: authHeader,
            body: body
        )

        onStep?(.requestSent)
        try await Self.sendAll(conn: conn, data: reqBytes, deadline: deadline)

        let parsed = try await Self.readHTTP11Response(
            conn: conn,
            method: method.uppercased(),
            maxResponseBytes: maxResponseBytes,
            deadline: deadline,
            onHeaders: { onStep?(.responseReceived) }
        )

        // Block ALL 3xx redirects with a non-empty Location header (same-origin and cross-origin, §2.3; 304 without Location passes per Daemon ssrf.ts:615)
        if (300...399).contains(parsed.status),
           let loc = parsed.headers["location"],
           !loc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EdgeFailure(.edgeRedirectBlocked, localDetail: "HTTP \(parsed.status) redirect blocked", responseReceived: true, requestSent: true)
        }

        return EdgeFieldHTTPResponse(
            status: parsed.status,
            headers: parsed.headers,
            body: parsed.body,
            connectedIp: verifiedPeerIp,
            tlsIdentity: observedTls,
            redirectBlocked: false
        )
    }

    /// Staged DNS / TCP / TLS diagnostic using direct pinned-IP `NWConnection` + peer endpoint + `SecPolicyCreateSSL` verification.
    public func diagnose(
        origin: String,
        expectedTlsIdentity: String? = nil,
        policy: EdgeSSRFPolicy = EdgeSSRFPolicy(),
        wifi: EdgeWifiInterfaceInfo? = nil,
        hotspot: EdgeHotspotInterfaceInfo? = nil,
        binding: EdgeFieldDialBinding? = nil,
        enforceExplicitLanPresence: Bool = false,
        vpnLockdown: Bool = false,
        isVpnOnlyUpstream: Bool = false,
        hasVerifiedNonVpnUpstream: Bool = true,
        timeoutSec: TimeInterval = 15,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil
    ) async throws -> EdgeFieldDiagResult {
        // Shared absolute deadline covering DNS + TCP + TLS (#6800 ⑤, #6837 ③)
        let deadline = ContinuousClock.now + .milliseconds(max(1, Int((timeoutSec * 1000).rounded())))
        let dnsStart = ContinuousClock.now
        let baseLocalIpsFn = policy.localInterfaceIps
        let effectivePolicy = EdgeSSRFPolicy(
            forbiddenPorts: policy.forbiddenPorts,
            allowApprovedPrivate: policy.allowApprovedPrivate,
            allowHttp: policy.allowHttp,
            lookupAll: policy.lookupAll,
            localInterfaceIps: { EdgeSSRF.collectAllLocalIps(base: baseLocalIpsFn(), wifi: wifi, hotspot: hotspot) },
            testAllowLoopbackHosts: policy.testAllowLoopbackHosts
        )
        let plan = try await EdgeSSRF.resolveAndVerifyTarget(origin: origin, relativePath: "/", policy: effectivePolicy, deadline: deadline)
        for addr in plan.allResolved {
            if !effectivePolicy.testAllowLoopbackHosts.contains("\(addr.address):\(plan.target.port)"),
               EdgeSSRF.isDirectedBroadcastOrNetworkOnAnyLan(addr.address, wifi: wifi, hotspot: hotspot) {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "broadcast or network destination is forbidden")
            }
        }
        guard ContinuousClock.now < deadline else {
            throw EdgeFailure(.edgeExpired, localDetail: "diagnostic deadline expired during DNS", targetUnreachable: true)
        }
        let dnsMs = Self.elapsedMs(since: dnsStart)
        onStep?(.dnsResolved)

        let effectiveBinding: EdgeFieldDialBinding
        if let binding {
            effectiveBinding = binding
        } else if EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp)
                    && !effectivePolicy.testAllowLoopbackHosts.contains("\(plan.pinnedIp):\(plan.target.port)") {
            if enforceExplicitLanPresence || wifi != nil || hotspot != nil {
                effectiveBinding = try EdgeSSRF.selectPrivateLanBinding(
                    targetIp: plan.pinnedIp,
                    family: plan.family,
                    wifi: wifi,
                    hotspot: hotspot,
                    allowWifiGatewayRoute: true
                ).binding
            } else {
                effectiveBinding = .wifi()
            }
        } else {
            if !effectivePolicy.testAllowLoopbackHosts.contains("\(plan.pinnedIp):\(plan.target.port)") {
                if vpnLockdown || wifi?.vpnLockdown == true || isVpnOnlyUpstream {
                    throw EdgeFailure(.edgeVpnLockdown, localDetail: "VPN lockdown or VPN-only upstream blocks public diagnostic destination")
                }
                if !hasVerifiedNonVpnUpstream {
                    throw EdgeFailure(.edgeWifiUnavailable, localDetail: "no verified non-VPN upstream available for public diagnostic destination")
                }
            }
            effectiveBinding = .defaultRoute
        }

        let tcpStart = ContinuousClock.now
        let isTLS = plan.target.scheme == "https"
        let normalizedPin = expectedTlsIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let (connectedIp, tcpMs, tlsMs, tlsIdentity) = try await dialStaged(
            ip: plan.pinnedIp,
            port: plan.target.port,
            sniHost: plan.target.hostname,
            useTLS: isTLS,
            expectedPin: normalizedPin,
            binding: effectiveBinding,
            deadline: deadline,
            tcpStart: tcpStart,
            onStep: onStep
        )
        return EdgeFieldDiagResult(
            origin: plan.target.origin,
            resolvedIps: plan.allResolved.map(\.address),
            connectedIp: connectedIp,
            port: plan.target.port,
            dnsMs: dnsMs,
            tcpMs: tcpMs,
            tlsMs: tlsMs,
            tlsIdentity: tlsIdentity
        )
    }

    private func dialStaged(
        ip: String,
        port: Int,
        sniHost: String,
        useTLS: Bool,
        expectedPin: String?,
        binding: EdgeFieldDialBinding,
        deadline: ContinuousClock.Instant,
        tcpStart: ContinuousClock.Instant,
        onStep: (@Sendable (EdgeProgressStep) -> Void)?
    ) async throws -> (connectedIp: String, tcpMs: Int, tlsMs: Int?, tlsIdentity: String?) {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port")
        }
        let host = NWEndpoint.Host(ip)

        // Phase 1: TCP connect to pinned IP + verify peer endpoint
        let tcpParams = try Self.makeFieldTCPParameters(binding: binding)
        let tcpQueue = DispatchQueue(label: "com.agentswitch.edge.diag.tcp")
        let tcpConn = NWConnection(host: host, port: nwPort, using: tcpParams)
        let tcpTrustErr = LockedBox<EdgeFailure?>(nil)
        try await Self.waitForReady(conn: tcpConn, queue: tcpQueue, deadline: deadline, trustFailure: tcpTrustErr)
        let verifiedTcpIp = try EdgeSSRF.verifyConnectedPeer(connection: tcpConn, expectedIp: ip, expectedPort: port)
        let tcpMs = Self.elapsedMs(since: tcpStart)
        tcpConn.cancel()
        onStep?(.tcpConnected)

        guard useTLS else {
            return (verifiedTcpIp, tcpMs, nil, nil)
        }

        // Phase 2: TLS handshake to pinned IP with SNI + SecPolicyCreateSSL + leaf SHA-256 verification
        let tlsStart = ContinuousClock.now
        let tlsQueue = DispatchQueue(label: "com.agentswitch.edge.diag.tls")
        let observedIdentity = LockedBox<String?>(nil)
        let tlsTrustErr = LockedBox<EdgeFailure?>(nil)
        let tlsOptions = Self.makeTLSOptions(
            sniHost: sniHost,
            expectedPin: expectedPin,
            allowSelfSignedForTests: testAllowSelfSignedTls,
            observedIdentity: observedIdentity,
            trustFailure: tlsTrustErr,
            verifyQueue: tlsQueue
        )
        let tlsParams = try Self.makeFieldTLSParameters(tlsOptions: tlsOptions, binding: binding)
        let tlsConn = NWConnection(host: host, port: nwPort, using: tlsParams)
        defer { tlsConn.cancel() }

        try await Self.waitForReady(conn: tlsConn, queue: tlsQueue, deadline: deadline, trustFailure: tlsTrustErr)
        let verifiedTlsIp = try EdgeSSRF.verifyConnectedPeer(connection: tlsConn, expectedIp: ip, expectedPort: port)
        let tlsMs = Self.elapsedMs(since: tlsStart)
        let fp = observedIdentity.withLock { $0 }
        if let expectedPin, !expectedPin.isEmpty, fp != expectedPin {
            throw EdgeFailure(.edgeDenied, localDetail: "TLS certificate pin mismatch")
        }
        onStep?(.tlsVerified)
        return (verifiedTlsIp, tcpMs, tlsMs, fp)
    }

    // MARK: - Field Connection Parameters & TLS Verification / Raw HTTP/1.1 Framing

    private static func applyFieldBinding(_ binding: EdgeFieldDialBinding, to params: NWParameters) throws {
        params.includePeerToPeer = false
        params.preferNoProxies = true
        switch binding {
        case .defaultRoute:
            break
        case .wifi(let localIp):
            params.requiredInterfaceType = .wifi
            params.prohibitedInterfaceTypes = [.cellular]
            if let localIp {
                guard let endpoint = EdgeSSRF.makeLocalEndpoint(ip: localIp) else {
                    throw EdgeFailure(.edgeWifiUnavailable, localDetail: "invalid Wi-Fi local endpoint")
                }
                params.requiredLocalEndpoint = endpoint
            }
        case .hotspot(let localIp):
            // Personal hotspot (`bridge*`) MUST bind its own local endpoint + prohibit `.cellular`,
            // NEVER force `.wifi` (since `bridge100` is NOT `.wifi`) and NEVER fall back to default/cellular (#8485, #8533).
            guard let endpoint = EdgeSSRF.makeLocalEndpoint(ip: localIp) else {
                throw EdgeFailure(.edgeWifiUnavailable, localDetail: "hotspot interface lacks valid local endpoint")
            }
            params.requiredLocalEndpoint = endpoint
            params.prohibitedInterfaceTypes = [.cellular]
        }
    }

    /// Direct field-network TCP parameters with explicit route binding (`.defaultRoute` / `.wifi` / `.hotspot`) (#7589, #7846 §2.6, #8485, #8533).
    public static func makeFieldTCPParameters(binding: EdgeFieldDialBinding) throws -> NWParameters {
        let params = NWParameters.tcp
        try applyFieldBinding(binding, to: params)
        return params
    }

    /// Direct field-network TLS parameters with explicit route binding (`.defaultRoute` / `.wifi` / `.hotspot`) (#7589, #7846 §2.6, #8485, #8533).
    public static func makeFieldTLSParameters(tlsOptions: NWProtocolTLS.Options, binding: EdgeFieldDialBinding) throws -> NWParameters {
        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        try applyFieldBinding(binding, to: params)
        return params
    }

    /// Direct field-network UDP parameters with explicit route binding (`.defaultRoute` / `.wifi` / `.hotspot`) (#7846 §2.4, §2.5, #8485, #8533).
    public static func makeFieldUDPParameters(binding: EdgeFieldDialBinding) throws -> NWParameters {
        let params = NWParameters.udp
        try applyFieldBinding(binding, to: params)
        return params
    }

    /// Backward-compatible wrapper delegating to `makeFieldTCPParameters(binding:)`.
    internal static func makeFieldTCPParameters(requireWifi: Bool = false) -> NWParameters {
        let params = NWParameters.tcp
        try? applyFieldBinding(requireWifi ? .wifi() : .defaultRoute, to: params)
        return params
    }

    /// Backward-compatible wrapper delegating to `makeFieldTLSParameters(tlsOptions:binding:)`.
    internal static func makeFieldTLSParameters(tlsOptions: NWProtocolTLS.Options, requireWifi: Bool = false) -> NWParameters {
        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        try? applyFieldBinding(requireWifi ? .wifi() : .defaultRoute, to: params)
        return params
    }

    /// Backward-compatible wrapper delegating to `makeFieldUDPParameters(binding:)`.
    internal static func makeFieldUDPParameters(requireWifi: Bool = false) -> NWParameters {
        let params = NWParameters.udp
        try? applyFieldBinding(requireWifi ? .wifi() : .defaultRoute, to: params)
        return params
    }

    internal static func makeTLSOptions(
        sniHost: String,
        expectedPin: String?,
        allowSelfSignedForTests: Bool,
        observedIdentity: LockedBox<String?>,
        trustFailure: LockedBox<EdgeFailure?>,
        verifyQueue: DispatchQueue
    ) -> NWProtocolTLS.Options {
        let tlsOptions = NWProtocolTLS.Options()
        // RFC 6066 §3: literal IPv4/IPv6 addresses MUST NOT be sent in TLS SNI (`server_name` is HostName only);
        // `SecPolicyCreateSSL(true, sniHost)` still verifies SAN/IP & exact leaf `tls_sha256` pin below (#8010 §2.4).
        if !EdgeSSRF.isIpLiteral(sniHost) {
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, sniHost)
        }
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, trustRef, completion in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            let policy = SecPolicyCreateSSL(true, sniHost as CFString)
            SecTrustSetPolicies(trust, policy)

            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                trustFailure.withLock { $0 = EdgeFailure(.edgeDenied, localDetail: "missing server certificate") }
                completion(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let fp = "tls_sha256:" + EdgeCanonical.sha256Hex(der)
            observedIdentity.withLock { $0 = fp }

            // Enforce CA/hostname trust via SecPolicyCreateSSL(sniHost) unless explicit test flag is set (aligned with Daemon ssrf.ts:382-395, #6735 B1)
            if !allowSelfSignedForTests {
                var cfErr: CFError?
                guard SecTrustEvaluateWithError(trust, &cfErr) else {
                    trustFailure.withLock { $0 = EdgeFailure(.edgeDenied, localDetail: "TLS server identity/trust verification failed") }
                    completion(false)
                    return
                }
            }

            if let expectedPin, !expectedPin.isEmpty {
                if fp != expectedPin {
                    trustFailure.withLock { $0 = EdgeFailure(.edgeDenied, localDetail: "TLS certificate pin mismatch") }
                    completion(false)
                    return
                }
            }
            completion(true)
        }, verifyQueue)
        return tlsOptions
    }

    internal static func isPolicyDenied(_ err: NWError) -> Bool {
        if case .dns(let code) = err, code == -65570 { return true }
        return err.localizedDescription.contains("-65570")
    }

    internal static func waitForReady(
        conn: NWConnection,
        queue: DispatchQueue,
        deadline: ContinuousClock.Instant,
        trustFailure: LockedBox<EdgeFailure?>
    ) async throws {
        let rem = remainingSeconds(until: deadline)
        guard rem > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "deadline expired before connect")
        }
        let shot = SingleShotContinuation<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    conn.cancel()
                    return
                }

                queue.asyncAfter(deadline: .now() + rem) {
                    // Only the winning timeout cancels the socket (late timers must never abort a healthy connection, #6885)
                    if shot.finish(.failure(EdgeFailure(.edgeExpired, localDetail: "connection timed out", targetUnreachable: true))) {
                        conn.cancel()
                    }
                }

                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        shot.finish(.success(()))
                    case .waiting(let err):
                        if isPolicyDenied(err) {
                            shot.finish(.failure(EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied (-65570)", localNetworkPolicyDenied: true)))
                            conn.cancel()
                        }
                    case .failed(let err):
                        if let tf = trustFailure.withLock({ $0 }) {
                            shot.finish(.failure(tf))
                        } else if isPolicyDenied(err) {
                            shot.finish(.failure(EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied (-65570)", localNetworkPolicyDenied: true)))
                        } else {
                            shot.finish(.failure(EdgeFailure(.edgeInternalError, localDetail: "connect failed: \(err)", targetUnreachable: true)))
                        }
                    case .cancelled:
                        shot.finish(.failure(CancellationError()))
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    private static func buildHTTP11Request(
        method: String,
        path: String,
        hostHeader: String,
        headers: [String: String],
        authHeader: String?,
        body: Data?
    ) -> Data {
        var lines: [String] = [
            "\(method) \(path) HTTP/1.1",
            "Host: \(hostHeader)",
            "Accept-Encoding: identity",
            "Connection: close",
        ]
        let forbidden: Set<String> = ["host", "accept-encoding", "connection", "content-length", "transfer-encoding", "authorization", "proxy-authorization", "cookie"]
        for (k, v) in headers {
            let cleanK = k.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanV = v.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            if cleanK.isEmpty || cleanK.contains("\r") || cleanK.contains("\n") || cleanK.contains(":") { continue }
            if forbidden.contains(cleanK.lowercased()) { continue }
            lines.append("\(cleanK): \(cleanV)")
        }
        if let authHeader, !authHeader.isEmpty {
            let cleanAuth = authHeader.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            lines.append("Authorization: \(cleanAuth)")
        }
        if let body, !body.isEmpty {
            lines.append("Content-Length: \(body.count)")
        } else if method == "POST" || method == "PUT" || method == "PATCH" {
            // Explicit Content-Length: 0 for empty write bodies to avoid HTTP 411 (#6789 P0-1)
            lines.append("Content-Length: 0")
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let body, !body.isEmpty {
            data.append(body)
        }
        return data
    }

    internal static func sendAll(conn: NWConnection, data: Data, deadline: ContinuousClock.Instant) async throws {
        let rem = remainingSeconds(until: deadline)
        guard rem > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "deadline expired before send", requestSent: false)
        }
        let shot = SingleShotContinuation<Void>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    conn.cancel()
                    return
                }
                let queue = DispatchQueue(label: "com.agentswitch.edge.field.send")
                queue.asyncAfter(deadline: .now() + rem) {
                    if shot.finish(.failure(EdgeFailure(.edgeExpired, localDetail: "socket send timed out", requestSent: true))) {
                        conn.cancel()
                    }
                }
                conn.send(content: data, completion: .contentProcessed { err in
                    if let err {
                        shot.finish(.failure(EdgeFailure(.edgeInternalError, localDetail: "socket send failed: \(err)", requestSent: true)))
                    } else {
                        shot.finish(.success(()))
                    }
                })
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    private static func readHTTP11Response(
        conn: NWConnection,
        method: String,
        maxResponseBytes: Int,
        deadline: ContinuousClock.Instant,
        onHeaders: @Sendable () -> Void
    ) async throws -> (status: Int, headers: [String: String], body: Data) {
        let maxHeaderBytes = 64 * 1024
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)

        // 1) Read until header end `\r\n\r\n` (`responseReceived: false` until headers are parsed, #6849 ②)
        var headerRange: Range<Data.Index>?
        while headerRange == nil {
            let (chunk, isEOF) = try await receiveChunk(conn: conn, deadline: deadline, responseReceived: false)
            if let chunk { buffer.append(chunk) }
            headerRange = buffer.range(of: delimiter)
            if headerRange == nil {
                if buffer.count > maxHeaderBytes {
                    throw EdgeFailure(.edgeWithheld, localDetail: "response headers exceeded 64 KiB", responseReceived: true)
                }
                if isEOF {
                    throw EdgeFailure(.edgeInternalError, localDetail: "connection closed before HTTP response headers", requestSent: true)
                }
            }
        }

        let range = headerRange!
        guard let headText = String(data: buffer[..<range.lowerBound], encoding: .utf8) else {
            throw EdgeFailure(.edgeWithheld, localDetail: "non-UTF8 HTTP response headers", responseReceived: true, requestSent: true)
        }
        let headerLines = headText.components(separatedBy: "\r\n")
        guard let statusLine = headerLines.first, statusLine.hasPrefix("HTTP/1.") else {
            throw EdgeFailure(.edgeInternalError, localDetail: "malformed HTTP/1.1 status line", requestSent: true)
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else {
            throw EdgeFailure(.edgeInternalError, localDetail: "malformed HTTP status code", requestSent: true)
        }
        var headers: [String: String] = [:]
        for line in headerLines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if let existing = headers[key] {
                    headers[key] = "\(existing), \(val)"
                } else {
                    headers[key] = val
                }
            }
        }
        onHeaders()

        // Early abort on 3xx redirects before reading body
        if (300...399).contains(status), headers["location"] != nil {
            return (status, headers, Data())
        }
        // Early fail-closed on non-identity Content-Encoding
        if let ce = headers["content-encoding"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !ce.isEmpty, ce != "identity" {
            throw EdgeFailure(.edgeWithheld, localDetail: "non-identity Content-Encoding rejected", responseReceived: true)
        }

        var bodyBuf = Data(buffer[range.upperBound...])
        if method == "HEAD" || status == 204 || status == 304 {
            return (status, headers, Data())
        }

        let isChunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
        if isChunked {
            let decoded = try await readChunkedBody(conn: conn, initial: bodyBuf, maxBytes: maxResponseBytes, deadline: deadline)
            return (status, headers, decoded)
        }

        if let clStr = headers["content-length"], let expectedLen = Int(clStr.trimmingCharacters(in: .whitespaces)) {
            guard expectedLen >= 0 && expectedLen <= maxResponseBytes else {
                throw EdgeFailure(.edgeWithheld, localDetail: "Content-Length exceeds maxResponseBytes", responseReceived: true)
            }
            while bodyBuf.count < expectedLen {
                let (chunk, isEOF) = try await receiveChunk(conn: conn, deadline: deadline)
                if let chunk { bodyBuf.append(chunk) }
                if bodyBuf.count > maxResponseBytes {
                    throw EdgeFailure(.edgeWithheld, localDetail: "response exceeded maxResponseBytes", responseReceived: true)
                }
                if isEOF { break }
            }
            // Reject truncated body before Content-Length instead of returning partial 200 (#6789 P0-1)
            guard bodyBuf.count >= expectedLen else {
                throw EdgeFailure(.edgeInternalError, localDetail: "truncated HTTP response body before Content-Length", responseReceived: true, requestSent: true)
            }
            if bodyBuf.count > expectedLen {
                bodyBuf = bodyBuf.prefix(expectedLen)
            }
            return (status, headers, bodyBuf)
        }

        // EOF-delimited body
        if bodyBuf.count > maxResponseBytes {
            throw EdgeFailure(.edgeWithheld, localDetail: "response exceeded maxResponseBytes", responseReceived: true)
        }
        while true {
            let (chunk, isEOF) = try await receiveChunk(conn: conn, deadline: deadline)
            if let chunk { bodyBuf.append(chunk) }
            if bodyBuf.count > maxResponseBytes {
                throw EdgeFailure(.edgeWithheld, localDetail: "response exceeded maxResponseBytes", responseReceived: true)
            }
            if isEOF { break }
        }
        return (status, headers, bodyBuf)
    }

    private static func readChunkedBody(
        conn: NWConnection,
        initial: Data,
        maxBytes: Int,
        deadline: ContinuousClock.Instant
    ) async throws -> Data {
        var raw = initial
        var out = Data()
        let crlf = Data("\r\n".utf8)

        func ensure(_ minCount: Int) async throws -> Bool {
            while raw.count < minCount {
                let (chunk, isEOF) = try await receiveChunk(conn: conn, deadline: deadline)
                if let chunk { raw.append(chunk) }
                if raw.count > maxBytes + 65_536 {
                    throw EdgeFailure(.edgeWithheld, localDetail: "chunked stream exceeded cap", responseReceived: true)
                }
                if isEOF { return raw.count >= minCount }
            }
            return true
        }

        let maxChunkHeaderLineBytes = 4096
        while true {
            var crlfRange = raw.range(of: crlf)
            while crlfRange == nil {
                if raw.count > maxChunkHeaderLineBytes {
                    throw EdgeFailure(.edgeWithheld, localDetail: "chunked size line exceeded cap", responseReceived: true, requestSent: true)
                }
                let (chunk, isEOF) = try await receiveChunk(conn: conn, deadline: deadline)
                if let chunk { raw.append(chunk) }
                crlfRange = raw.range(of: crlf)
                if crlfRange == nil {
                    if raw.count > maxChunkHeaderLineBytes {
                        throw EdgeFailure(.edgeWithheld, localDetail: "chunked size line exceeded cap", responseReceived: true, requestSent: true)
                    }
                    if isEOF {
                        throw EdgeFailure(.edgeWithheld, localDetail: "truncated chunked response", responseReceived: true, requestSent: true)
                    }
                }
            }
            let r = crlfRange!
            let sizeLine = String(data: raw[..<r.lowerBound], encoding: .utf8)?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeLine, radix: 16), chunkSize >= 0 else {
                throw EdgeFailure(.edgeWithheld, localDetail: "malformed chunk size", responseReceived: true)
            }
            raw.removeSubrange(..<r.upperBound)
            if chunkSize == 0 {
                return out
            }
            guard out.count + chunkSize <= maxBytes else {
                throw EdgeFailure(.edgeWithheld, localDetail: "chunked body exceeded maxResponseBytes", responseReceived: true)
            }
            guard try await ensure(chunkSize + 2) else {
                throw EdgeFailure(.edgeWithheld, localDetail: "truncated chunk data", responseReceived: true)
            }
            out.append(raw.prefix(chunkSize))
            raw.removeFirst(chunkSize + 2)
        }
    }

    private static func receiveChunk(
        conn: NWConnection,
        deadline: ContinuousClock.Instant,
        responseReceived: Bool = true
    ) async throws -> (Data?, Bool) {
        let rem = remainingSeconds(until: deadline)
        guard rem > 0 else {
            throw EdgeFailure(.edgeExpired, localDetail: "response read timed out", responseReceived: responseReceived, requestSent: true)
        }
        let shot = SingleShotContinuation<(Data?, Bool)>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    conn.cancel()
                    return
                }
                let queue = DispatchQueue(label: "com.agentswitch.edge.field.recv")
                queue.asyncAfter(deadline: .now() + rem) {
                    // Only the winning timeout cancels the socket (#6849 ②③, #6880 ②, #6885)
                    if shot.finish(.failure(EdgeFailure(.edgeExpired, localDetail: "response read timed out", responseReceived: responseReceived, requestSent: true))) {
                        conn.cancel()
                    }
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { data, _, isComplete, err in
                    if let err {
                        shot.finish(.failure(EdgeFailure(.edgeInternalError, localDetail: "receive failed: \(err)", responseReceived: responseReceived, requestSent: true)))
                    } else {
                        shot.finish(.success((data, isComplete)))
                    }
                }
            }
        } onCancel: {
            // Decide CancellationError BEFORE cancelling socket so NWConnection ECANCELED never overwrites cancel (#6849 ③, #6880 ②, #6885)
            if shot.finish(.failure(CancellationError())) {
                conn.cancel()
            }
        }
    }

    internal static func remainingSeconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let d = deadline - ContinuousClock.now
        let secs = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return max(0, secs)
    }

    internal static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        return max(1, Int(ms.rounded()))
    }
}

/// Session delegate retained for redirect-blocking policy unit tests.
public final class EdgeFieldSessionDelegate: NSObject, URLSessionTaskDelegate, URLSessionDelegate, @unchecked Sendable {
    private let state = LockedBox<Bool>(false)
    public override init() { super.init() }
    public var redirectBlocked: Bool { state.withLock { $0 } }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        state.withLock { $0 = true }
        completionHandler(nil)
    }
}
