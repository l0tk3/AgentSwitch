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

/// Internal testable representation of a `getifaddrs` entry (no private APIs, no MAC/SSID).
internal struct EdgeRawInterfaceRecord: Sendable, Equatable {
    let name: String
    let isUp: Bool
    let isRunning: Bool
    let isLoopback: Bool
    let family: Int // 4 or 6
    let address: String
    let prefixLength: Int?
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

    /// Returns true strictly for RFC-1918 IPv4 (`10/8`, `172.16/12`, `192.168/16`) or IPv6 ULA (`fc00::/7`) LAN addresses
    /// that must bind physical Wi-Fi to bypass VPN/Fake-IP (§2.2, §2.3, §2.6).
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

    /// Public POSIX `getifaddrs()` reader for active Wi-Fi (`en0`) subnet & VPN tunnel presence (§2.1).
    /// Zero private APIs; NEVER reads SSID, BSSID, MAC addresses, or Location.
    public static func collectWifiInterfaceInfo(hasWifiPath: Bool, hasOtherInterface: Bool) -> EdgeWifiInterfaceInfo? {
        guard hasWifiPath else { return nil }
        var records: [EdgeRawInterfaceRecord] = []
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return nil }
        defer { freeifaddrs(first) }

        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let iface = cur {
            let flags = Int32(iface.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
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
                            family: family == AF_INET ? 4 : 6,
                            address: rawAddr,
                            prefixLength: prefixLen
                        ))
                    }
                }
            }
            cur = iface.pointee.ifa_next
        }
        return extractWifiInterfaceInfo(from: records, hasWifiPath: hasWifiPath, hasOtherInterface: hasOtherInterface)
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
        dnsServers: [String] = []
    ) -> EdgeWifiInterfaceInfo? {
        guard hasWifiPath else { return nil }
        let active = records.filter { $0.isUp && $0.isRunning && !$0.isLoopback }

        // Detect VPN tunnel interfaces (`utun*`, `ipsec*`, `ppp*`) with non-link-local / non-loopback address
        var vpnDetected = hasOtherInterface
        if !vpnDetected {
            for r in active {
                let lower = r.name.lowercased()
                guard lower.hasPrefix("utun") || lower.hasPrefix("ipsec") || lower.hasPrefix("ppp") else { continue }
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

        // Prefer `en0` (iOS physical Wi-Fi); allow other `en*` only if `en0` has no valid non-Fake-IP addresses
        let en0Records = active.filter { $0.name == "en0" }
        let candidateIfaceName: String
        let wifiRecords: [EdgeRawInterfaceRecord]
        if !en0Records.isEmpty {
            candidateIfaceName = "en0"
            wifiRecords = en0Records
        } else if let fallback = active.first(where: { $0.name.hasPrefix("en") }) {
            candidateIfaceName = fallback.name
            wifiRecords = active.filter { $0.name == fallback.name }
        } else {
            return nil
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
                // Exclude loopback, link-local, and Fake-IP 198.18.0.0/15 (§2.1)
                if inCidr4(n, "127.0.0.0", 8) || inCidr4(n, "169.254.0.0", 16) || inCidr4(n, "198.18.0.0", 15) {
                    continue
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
                if seenV6.insert(norm.ip).inserted {
                    ipv6List.append(norm.ip)
                }
            }
        }

        // Filter Fake-IP from DNS servers and gateway (§2.1)
        let cleanDns = dnsServers.compactMap { raw -> String? in
            guard let norm = normalizeIp(raw), !isFakeIp(norm.ip) else { return nil }
            return norm.ip
        }
        let cleanGateway: String? = gateway.flatMap { raw in
            guard let norm = normalizeIp(raw), !isFakeIp(norm.ip) else { return nil }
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

    /// Strict per-target hard ACL for `mobile.net.tcp_batch` (§2.2):
    /// - Literal IP ONLY (no DNS).
    /// - Must lie inside phone's active Wi-Fi private RFC-1918 subnet (clamped to `/24` around phone's IPv4 if prefix `< 24`)
    ///   or IPv6 ULA `/64` prefix.
    /// - Rejects own IPs, IPv4 network & directed broadcast, loopback, link-local/metadata, multicast, `198.18.0.0/15`,
    ///   public IPs, and forbidden AgentSwitch control ports.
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
        guard !rawIp.contains("%"), !hasAmbiguousIpSpelling(rawIp), let norm = normalizeIp(rawIp) else {
            return false
        }
        // Reject any local interface IP or non-private/forbidden IP
        if localIps.contains(norm.ip) || !isPrivateRfc1918OrUlaIp(norm.ip) || classifyIp(norm.ip, localIps: localIps) != .privateLAN {
            return false
        }
        if norm.family == 4 {
            guard let wifiV4 = wifi.ipv4,
                  let wifiPrefix = wifi.prefixLength,
                  wifiPrefix >= 8 && wifiPrefix <= 30,
                  isPrivateRfc1918OrUlaIp(wifiV4),
                  let wifiNorm = normalizeIp(wifiV4),
                  let targetU32 = ipv4ToUInt32(norm.ip),
                  let wifiU32 = ipv4ToUInt32(wifiNorm.ip) else {
                return false
            }
            if targetU32 == wifiU32 { return false }
            // Check against full Wi-Fi subnet network & directed broadcast
            guard let fullRange = ipv4SubnetRange(ip: wifiNorm.ip, prefixLength: wifiPrefix) else { return false }
            if targetU32 == fullRange.network || targetU32 == fullRange.broadcast { return false }
            // If Wi-Fi prefix < 24, restrict strictly to the /24 containing phone's own IPv4 (§2.2)
            let effectivePrefix = max(wifiPrefix, 24)
            guard let effRange = ipv4SubnetRange(ip: wifiNorm.ip, prefixLength: effectivePrefix) else { return false }
            guard targetU32 > effRange.network && targetU32 < effRange.broadcast else { return false }
            return true
        } else {
            // IPv6 ULA: must match /64 prefix of one of phone's active Wi-Fi ULA IPv6 addresses and not equal phone's own IPv6
            let targetGroups = norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
            guard targetGroups.count == 8 else { return false }
            for v6 in wifi.ipv6 where isPrivateRfc1918OrUlaIp(v6) {
                guard let v6Norm = normalizeIp(v6), v6Norm.family == 6 else { continue }
                if v6Norm.ip == norm.ip { return false }
                let wifiGroups = v6Norm.ip.split(separator: ":").compactMap { UInt16($0, radix: 16) }
                guard wifiGroups.count == 8 else { continue }
                if targetGroups[0..<4] == wifiGroups[0..<4] {
                    // Reject subnet-router anycast (all-zero interface ID)
                    if targetGroups[4..<8].allSatisfy({ $0 == 0 }) { return false }
                    return true
                }
            }
            return false
        }
    }

    /// Strict unicast-only check for `mobile.net.udp` (§2.5): blocks broadcast (`255.255.255.255`),
    /// active Wi-Fi IPv4 directed broadcast & network address, multicast, loopback, own IP, link-local/metadata, `198.18.0.0/15`.
    public static func isBroadcastOrDisallowedUdpIp(
        _ rawIp: String,
        wifi: EdgeWifiInterfaceInfo?,
        localIps: Set<String>
    ) -> Bool {
        guard let norm = normalizeIp(rawIp) else { return true }
        if classifyIp(norm.ip, localIps: localIps) == .forbidden { return true }
        if norm.family == 4 {
            guard let targetU32 = ipv4ToUInt32(norm.ip) else { return true }
            if targetU32 == UInt32.max || targetU32 == 0 { return true }
            if let wifi, let wifiV4 = wifi.ipv4, let wifiPrefix = wifi.prefixLength,
               wifiPrefix >= 8 && wifiPrefix <= 30,
               let range = ipv4SubnetRange(ip: wifiV4, prefixLength: wifiPrefix) {
                if targetU32 == range.broadcast || targetU32 == range.network {
                    return true
                }
            }
        }
        return false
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
    public let testAllowSelfSignedTls: Bool

    public init(testAllowSelfSignedTls: Bool = false) {
        self.testAllowSelfSignedTls = testAllowSelfSignedTls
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

        let requireWifi = EdgeSSRF.isPrivateRfc1918OrUlaIp(plan.pinnedIp)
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
            params = Self.makeFieldTLSParameters(tlsOptions: tlsOptions, requireWifi: requireWifi)
        } else {
            params = Self.makeFieldTCPParameters(requireWifi: requireWifi)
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
        timeoutSec: TimeInterval = 15,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil
    ) async throws -> EdgeFieldDiagResult {
        // Shared absolute deadline covering DNS + TCP + TLS (#6800 ⑤, #6837 ③)
        let deadline = ContinuousClock.now + .milliseconds(max(1, Int((timeoutSec * 1000).rounded())))
        let dnsStart = ContinuousClock.now
        let plan = try await EdgeSSRF.resolveAndVerifyTarget(origin: origin, relativePath: "/", policy: policy, deadline: deadline)
        guard ContinuousClock.now < deadline else {
            throw EdgeFailure(.edgeExpired, localDetail: "diagnostic deadline expired during DNS", targetUnreachable: true)
        }
        let dnsMs = Self.elapsedMs(since: dnsStart)
        onStep?(.dnsResolved)

        let tcpStart = ContinuousClock.now
        let isTLS = plan.target.scheme == "https"
        let normalizedPin = expectedTlsIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let (connectedIp, tcpMs, tlsMs, tlsIdentity) = try await dialStaged(
            ip: plan.pinnedIp,
            port: plan.target.port,
            sniHost: plan.target.hostname,
            useTLS: isTLS,
            expectedPin: normalizedPin,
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
        deadline: ContinuousClock.Instant,
        tcpStart: ContinuousClock.Instant,
        onStep: (@Sendable (EdgeProgressStep) -> Void)?
    ) async throws -> (connectedIp: String, tcpMs: Int, tlsMs: Int?, tlsIdentity: String?) {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port")
        }
        let host = NWEndpoint.Host(ip)

        let requireWifi = EdgeSSRF.isPrivateRfc1918OrUlaIp(ip)

        // Phase 1: TCP connect to pinned IP + verify peer endpoint
        let tcpParams = Self.makeFieldTCPParameters(requireWifi: requireWifi)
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
        let tlsParams = Self.makeFieldTLSParameters(tlsOptions: tlsOptions, requireWifi: requireWifi)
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

    /// Direct field-network TCP parameters: bypass system HTTP/SOCKS proxies, disable peer-to-peer,
    /// and optionally bind physical Wi-Fi for private LAN targets (#7589, #7846 §2.6).
    internal static func makeFieldTCPParameters(requireWifi: Bool = false) -> NWParameters {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        params.preferNoProxies = true
        if requireWifi {
            params.requiredInterfaceType = .wifi
        }
        return params
    }

    /// Direct field-network TLS parameters: bypass system HTTP/SOCKS proxies, disable peer-to-peer,
    /// and optionally bind physical Wi-Fi for private LAN targets (#7589, #7846 §2.6).
    internal static func makeFieldTLSParameters(tlsOptions: NWProtocolTLS.Options, requireWifi: Bool = false) -> NWParameters {
        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.includePeerToPeer = false
        params.preferNoProxies = true
        if requireWifi {
            params.requiredInterfaceType = .wifi
        }
        return params
    }

    /// Direct field-network UDP parameters: bypass system HTTP/SOCKS proxies, disable peer-to-peer,
    /// and optionally bind physical Wi-Fi for private LAN targets (#7846 §2.4, §2.5).
    internal static func makeFieldUDPParameters(requireWifi: Bool = false) -> NWParameters {
        let params = NWParameters.udp
        params.includePeerToPeer = false
        params.preferNoProxies = true
        if requireWifi {
            params.requiredInterfaceType = .wifi
        }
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
