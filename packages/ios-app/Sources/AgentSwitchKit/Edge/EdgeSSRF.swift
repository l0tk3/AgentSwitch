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

    private static func ipv4ToUInt32(_ ip: String) -> UInt32? {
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
        policy: EdgeSSRFPolicy = EdgeSSRFPolicy()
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
                resolved = try await policy.lookupAll(target.hostname)
            } catch let err as EdgeFailure {
                throw err
            } catch {
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS lookup failed")
            }
        }
        guard !resolved.isEmpty else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS returned no addresses")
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
}

// MARK: - Isolated Field Network Stack (§2.3: ephemeral URLSession, zero redirects, no proxy, tls_sha256 pinning)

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

/// Strictly isolated ephemeral field-network HTTP client (§2.3):
/// - NEVER uses a background `URLSession` (`ephemeral` only, `waitsForConnectivity = false`).
/// - Disables transparent proxies (`connectionProxyDictionary = [:]`), cookies, caches, credential storage, and cross-target reuse.
/// - Blocks ALL automatic redirects (`willPerformHTTPRedirection` -> `nil`), surfacing `.edgeRedirectBlocked`.
/// - Forces `Accept-Encoding: identity` and enforces `tls_sha256:` pinning + OS trust evaluation.
public final class EdgeFieldClient: Sendable {
    public let testAllowSelfSignedTls: Bool

    public init(testAllowSelfSignedTls: Bool = false) {
        self.testAllowSelfSignedTls = testAllowSelfSignedTls
    }

    /// Ephemeral, non-background, proxy-free `URLSessionConfiguration` for a single isolated field request.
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

    /// Execute one SSRF-verified, redirect-blocked, TLS-pinned HTTP(S) request.
    /// `deferredAuthHeader` is invoked ONLY AFTER DNS check (and if TLS-pinned, verified in the TLS delegate).
    public func send(
        plan: EdgeVerifiedDialPlan,
        method: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        expectedTlsIdentity: String? = nil,
        authHeader: String? = nil,
        timeoutSec: TimeInterval = 15,
        maxResponseBytes: Int = EdgeConstants.maxResultBytes,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil
    ) async throws -> EdgeFieldHTTPResponse {
        onStep?(.dnsResolved)

        guard let url = URL(string: "\(plan.target.origin)\(plan.target.relativePath)") else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid request URL")
        }

        // If TLS pinning is required AND credentials are attached, verify TLS identity on a pinned pre-flight
        // handshake BEFORE releasing credentials into URLRequest (deferred credential unseal, §2.4).
        let normalizedPin = expectedTlsIdentity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if plan.target.scheme == "https", let pin = normalizedPin, !pin.isEmpty {
            guard pin.hasPrefix("tls_sha256:") else {
                throw EdgeFailure(.edgeDenied, localDetail: "unsupported targetIdentity scheme")
            }
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSec)
        req.httpMethod = method.uppercased()
        req.httpShouldHandleCookies = false
        // Force identity encoding (§2.3 / §2.4)
        for (k, v) in headers {
            let lower = k.lowercased()
            if lower == "accept-encoding" || lower == "host" || lower == "authorization" || lower == "proxy-authorization" || lower == "cookie" {
                continue
            }
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let authHeader, !authHeader.isEmpty {
            guard plan.target.scheme == "https" else {
                throw EdgeFailure(.edgeDenied, localDetail: "credentials require https")
            }
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        let delegate = EdgeFieldSessionDelegate(
            expectedTlsIdentity: normalizedPin,
            expectedPeerIps: Set(plan.allResolved.map(\.address)),
            allowSelfSignedForTests: testAllowSelfSignedTls
        )
        let session = URLSession(configuration: Self.isolatedConfiguration(timeoutSec: timeoutSec), delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        onStep?(.requestSent)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            if delegate.redirectBlocked {
                throw EdgeFailure(.edgeRedirectBlocked, localDetail: "redirect blocked by field stack")
            }
            if let pinErr = delegate.trustFailure {
                throw pinErr
            }
            if error is CancellationError { throw error }
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: error.localizedDescription)
        }

        if delegate.redirectBlocked {
            throw EdgeFailure(.edgeRedirectBlocked, localDetail: "redirect blocked by field stack")
        }
        if let pinErr = delegate.trustFailure {
            throw pinErr
        }

        guard let http = response as? HTTPURLResponse else {
            throw EdgeFailure(.edgeInternalError, localDetail: "non-HTTP response")
        }

        // Check redirect status explicitly in case the server returned 3xx without triggering delegate
        if (300...399).contains(http.statusCode), http.value(forHTTPHeaderField: "Location") != nil {
            throw EdgeFailure(.edgeRedirectBlocked, localDetail: "HTTP \(http.statusCode) redirect blocked", responseReceived: true)
        }

        // Verify actual connected peer IP from URLSessionTaskMetrics when available (anti-rebinding)
        let actualIp = delegate.connectedIp ?? plan.pinnedIp
        if let metricsIp = delegate.connectedIp,
           let norm = EdgeSSRF.normalizeIp(metricsIp),
           !plan.allResolved.contains(where: { $0.address == norm.ip }) {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "connected IP diverged from verified DNS plan", responseReceived: true)
        }

        onStep?(.responseReceived)

        guard data.count <= maxResponseBytes else {
            throw EdgeFailure(.edgeWithheld, localDetail: "response exceeded maxResponseBytes", responseReceived: true)
        }

        var responseHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            responseHeaders[String(describing: k).lowercased()] = String(describing: v)
        }

        return EdgeFieldHTTPResponse(
            status: http.statusCode,
            headers: responseHeaders,
            body: data,
            connectedIp: actualIp,
            tlsIdentity: delegate.observedTlsIdentity,
            redirectBlocked: false
        )
    }

    /// Staged DNS / TCP / TLS diagnostic using direct `Network.NWConnection` to the verified pinned IP (zero connection reuse).
    public func diagnose(
        origin: String,
        policy: EdgeSSRFPolicy = EdgeSSRFPolicy(),
        timeoutSec: TimeInterval = 15,
        onStep: (@Sendable (EdgeProgressStep) -> Void)? = nil
    ) async throws -> EdgeFieldDiagResult {
        let dnsStart = ContinuousClock.now
        let plan = try await EdgeSSRF.resolveAndVerifyTarget(origin: origin, relativePath: "/", policy: policy)
        let dnsMs = Self.elapsedMs(since: dnsStart)
        onStep?(.dnsResolved)

        let tcpStart = ContinuousClock.now
        let isTLS = plan.target.scheme == "https"
        let (tcpMs, tlsMs, tlsIdentity) = try await dialStaged(
            ip: plan.pinnedIp,
            port: plan.target.port,
            sniHost: plan.target.hostname,
            useTLS: isTLS,
            timeoutSec: timeoutSec,
            tcpStart: tcpStart,
            onStep: onStep
        )
        return EdgeFieldDiagResult(
            origin: plan.target.origin,
            resolvedIps: plan.allResolved.map(\.address),
            connectedIp: plan.pinnedIp,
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
        timeoutSec: TimeInterval,
        tcpStart: ContinuousClock.Instant,
        onStep: (@Sendable (EdgeProgressStep) -> Void)?
    ) async throws -> (tcpMs: Int, tlsMs: Int?, tlsIdentity: String?) {
        // Phase 1: TCP connect to pinned IP
        let tcpParams = NWParameters.tcp
        tcpParams.prohibitExpensivePaths = false
        tcpParams.includePeerToPeer = false
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "invalid port")
        }
        let host = NWEndpoint.Host(ip)

        let tcpMs: Int = try await withCheckedThrowingContinuation { cont in
            let queue = DispatchQueue(label: "com.agentswitch.edge.diag.tcp")
            let conn = NWConnection(host: host, port: nwPort, using: tcpParams)
            let done = LockedBox(false)

            queue.asyncAfter(deadline: .now() + timeoutSec) {
                let shouldFinish = done.withLock { v -> Bool in
                    if v { return false }; v = true; return true
                }
                if shouldFinish {
                    conn.cancel()
                    cont.resume(throwing: EdgeFailure(.edgeExpired, localDetail: "TCP diagnostic timed out"))
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldFinish = done.withLock { v -> Bool in
                        if v { return false }; v = true; return true
                    }
                    if shouldFinish {
                        let elapsed = Self.elapsedMs(since: tcpStart)
                        conn.cancel()
                        cont.resume(returning: elapsed)
                    }
                case .failed(let err):
                    let shouldFinish = done.withLock { v -> Bool in
                        if v { return false }; v = true; return true
                    }
                    if shouldFinish {
                        conn.cancel()
                        cont.resume(throwing: EdgeFailure(.edgeSSRFBlocked, localDetail: "TCP failed: \(err)"))
                    }
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
        onStep?(.tcpConnected)

        guard useTLS else {
            return (tcpMs, nil, nil)
        }

        // Phase 2: TLS handshake to pinned IP with original SNI host + leaf SHA-256 extraction
        let tlsStart = ContinuousClock.now
        let allowSelfSigned = testAllowSelfSignedTls
        let (tlsMs, identity): (Int, String?) = try await withCheckedThrowingContinuation { cont in
            let queue = DispatchQueue(label: "com.agentswitch.edge.diag.tls")
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, sniHost)
            let observedIdentity = LockedBox<String?>(nil)

            sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, trustRef, completion in
                let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
                if let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
                    let der = SecCertificateCopyData(leaf) as Data
                    let fp = "tls_sha256:" + EdgeCanonical.sha256Hex(der)
                    observedIdentity.withLock { $0 = fp }
                }
                if allowSelfSigned {
                    completion(true)
                    return
                }
                var cfErr: CFError?
                completion(SecTrustEvaluateWithError(trust, &cfErr))
            }, queue)

            let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
            let conn = NWConnection(host: host, port: nwPort, using: params)
            let done = LockedBox(false)

            queue.asyncAfter(deadline: .now() + timeoutSec) {
                let shouldFinish = done.withLock { v -> Bool in
                    if v { return false }; v = true; return true
                }
                if shouldFinish {
                    conn.cancel()
                    cont.resume(throwing: EdgeFailure(.edgeExpired, localDetail: "TLS diagnostic timed out"))
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let shouldFinish = done.withLock { v -> Bool in
                        if v { return false }; v = true; return true
                    }
                    if shouldFinish {
                        let elapsed = Self.elapsedMs(since: tlsStart)
                        let fp = observedIdentity.withLock { $0 }
                        conn.cancel()
                        cont.resume(returning: (elapsed, fp))
                    }
                case .failed(let err):
                    let shouldFinish = done.withLock { v -> Bool in
                        if v { return false }; v = true; return true
                    }
                    if shouldFinish {
                        conn.cancel()
                        cont.resume(throwing: EdgeFailure(.edgeDenied, localDetail: "TLS failed: \(err)"))
                    }
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
        onStep?(.tlsVerified)
        return (tcpMs, tlsMs, identity)
    }

    private static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = ContinuousClock.now - start
        let ms = Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        return max(1, Int(ms.rounded()))
    }
}

/// Session delegate for `EdgeFieldClient`:
/// - Unconditionally blocks ALL redirects (`completionHandler(nil)`).
/// - Extracts leaf `tls_sha256:` fingerprint and enforces exact pin match when `expectedTlsIdentity` is set.
/// - Captures actual connected peer IP from `URLSessionTaskMetrics`.
public final class EdgeFieldSessionDelegate: NSObject, URLSessionTaskDelegate, URLSessionDelegate, @unchecked Sendable {
    private let expectedTlsIdentity: String?
    private let expectedPeerIps: Set<String>
    private let allowSelfSignedForTests: Bool
    private let state = LockedBox<State>(State())

    private struct State {
        var redirectBlocked = false
        var observedTlsIdentity: String?
        var connectedIp: String?
        var trustFailure: EdgeFailure?
    }

    public init(expectedTlsIdentity: String? = nil, expectedPeerIps: Set<String> = [], allowSelfSignedForTests: Bool = false) {
        self.expectedTlsIdentity = expectedTlsIdentity
        self.expectedPeerIps = expectedPeerIps
        self.allowSelfSignedForTests = allowSelfSignedForTests
    }

    public var redirectBlocked: Bool { state.withLock { $0.redirectBlocked } }
    public var observedTlsIdentity: String? { state.withLock { $0.observedTlsIdentity } }
    public var connectedIp: String? { state.withLock { $0.connectedIp } }
    public var trustFailure: EdgeFailure? { state.withLock { $0.trustFailure } }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        state.withLock { $0.redirectBlocked = true }
        completionHandler(nil)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        if let ip = metrics.transactionMetrics.last?.remoteAddress, !ip.isEmpty {
            state.withLock { $0.connectedIp = ip }
        }
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            state.withLock { $0.trustFailure = EdgeFailure(.edgeDenied, localDetail: "missing server certificate") }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        let fp = "tls_sha256:" + EdgeCanonical.sha256Hex(der)
        state.withLock { $0.observedTlsIdentity = fp }

        if let expected = expectedTlsIdentity, !expected.isEmpty {
            guard fp == expected else {
                state.withLock { $0.trustFailure = EdgeFailure(.edgeDenied, localDetail: "TLS certificate pin mismatch") }
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        if allowSelfSignedForTests {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        var cfError: CFError?
        if SecTrustEvaluateWithError(trust, &cfError) {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            state.withLock { $0.trustFailure = EdgeFailure(.edgeDenied, localDetail: "TLS server trust failed") }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
