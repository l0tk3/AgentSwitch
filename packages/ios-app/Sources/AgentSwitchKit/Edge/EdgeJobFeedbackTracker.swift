import Foundation

/// Strictly privacy-minimized, in-memory lifecycle event emitted by `EdgeRuntime` for foreground UI feedback (`#8337`, `#8342`).
/// Contains ONLY internal `jobId`, safe fixed `capabilityId`, outcome `phase`, `durationMs`, and fixed `EdgeErrorCode`.
/// Never carries URLs, query parameters, IP addresses, credentials, or response payloads.
public struct EdgeJobActivityEvent: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case started
        case succeeded
        case blocked
        case failed
        case canceled
    }

    public let jobId: String
    public let capabilityId: String
    public let phase: Phase
    public let durationMs: Int64?
    public let reasonCode: EdgeErrorCode?
    public let timestampMs: Int64
    public let isPreProbeRejection: Bool
    /// Strictly allowlisted, structured, redacted brief command summary (e.g. `GET https://1.1.1.1/cdn-cgi/trace`,
    /// `DNS A example.com @ 223.5.5.5`, `TCP 192.168.31.10:22`, `PATH`). Never carries query params, fragments,
    /// userinfo, headers, bodies, or credentials (`#8474`).
    public let commandSummary: String?

    public init(
        jobId: String,
        capabilityId: String,
        phase: Phase,
        durationMs: Int64? = nil,
        reasonCode: EdgeErrorCode? = nil,
        timestampMs: Int64,
        isPreProbeRejection: Bool = false,
        commandSummary: String? = nil
    ) {
        self.jobId = jobId
        self.capabilityId = capabilityId
        self.phase = phase
        self.durationMs = durationMs.map { max(0, min($0, 3_600_000)) }
        self.reasonCode = reasonCode
        self.timestampMs = timestampMs
        self.isPreProbeRejection = isPreProbeRejection
        if isPreProbeRejection {
            // Unverified pre-probe rejections always fall back to fixed short capability label (#8477 ①).
            self.commandSummary = Self.defaultCommandSummary(for: capabilityId)
        } else {
            self.commandSummary = commandSummary.map { Self.sanitizeCommandSummary($0, capabilityId: capabilityId) }
        }
    }

    /// Classifies an `EdgeErrorCode` into `.blocked` (security/policy/permission refusal) vs `.failed`.
    public static func classifyError(_ code: EdgeErrorCode?) -> Phase {
        switch code {
        case .edgeSSRFBlocked, .edgeRedirectBlocked, .edgeDenied, .edgeForbidden,
             .edgePermissionDenied, .edgeWithheld, .edgeVpnLockdown, .edgeWifiUnavailable,
             .edgeDisabled:
            return .blocked
        default:
            return .failed
        }
    }

    /// Fixed short display tag derived strictly from `EdgeErrorCode` (never arbitrary free-form error text).
    public static func shortReasonTag(_ code: EdgeErrorCode?) -> String? {
        switch code {
        case .edgeSSRFBlocked: return "SSRF"
        case .edgeRedirectBlocked: return "Redirect"
        case .edgePermissionDenied: return "权限未开"
        case .edgeDenied, .edgeForbidden: return "策略拦截"
        case .edgeWithheld: return "结果超限"
        case .edgeVpnLockdown: return "VPN 限制"
        case .edgeWifiUnavailable: return "无 Wi-Fi"
        case .edgeDisabled: return "已停用"
        case .edgeExpired: return "超时"
        default: return nil
        }
    }

    /// Fixed human-readable explanation derived strictly from `EdgeErrorCode` (never arbitrary error text).
    public static func reasonDetail(_ code: EdgeErrorCode?) -> String? {
        switch code {
        case .edgeSSRFBlocked: return "目标地址命中安全拦截策略（回环/私网/云元数据或禁止端口）"
        case .edgeRedirectBlocked: return "跨源或非安全重定向已被拦截"
        case .edgePermissionDenied: return "本机本地网络权限未开启或已被拒绝"
        case .edgeDenied, .edgeForbidden: return "请求未通过端侧安全策略或已被拒绝"
        case .edgeWithheld: return "返回结果超出端侧安全限额，已中止回传"
        case .edgeVpnLockdown: return "当前 VPN 策略限制局域网直连访问"
        case .edgeWifiUnavailable: return "当前无可用 Wi-Fi 局域网连接"
        case .edgeDisabled: return "该节点的 Edge Tools 已停用"
        case .edgeExpired: return "任务执行或审批超时"
        default: return nil
        }
    }

    private static let knownCapabilities: [String: (id: String, label: String, title: String)] = [
        EdgeMobileCapabilities.pathId: (EdgeMobileCapabilities.pathId, "path", "Network Path Snapshot"),
        EdgeMobileCapabilities.tcpBatchId: (EdgeMobileCapabilities.tcpBatchId, "tcp_batch", "TCP Batch Probe"),
        EdgeMobileCapabilities.tcpId: (EdgeMobileCapabilities.tcpId, "tcp", "TCP Connect Probe"),
        EdgeMobileCapabilities.dnsId: (EdgeMobileCapabilities.dnsId, "dns", "DNS Resolve"),
        EdgeMobileCapabilities.udpId: (EdgeMobileCapabilities.udpId, "udp", "UDP Probe"),
        EdgeMobileCapabilities.diagId: (EdgeMobileCapabilities.diagId, "diag", "Network Diagnostic"),
        EdgeMobileCapabilities.httpId: (EdgeMobileCapabilities.httpId, "http", "HTTP/HTTPS Request"),
    ]

    /// Maps strictly against the 7 fixed `EdgeMobileCapabilities` identifiers; any unknown or malformed string
    /// (including query parameters or arbitrary suffixes) falls back to `"edge"` without echoing untrusted text.
    public static func sanitizeCapabilityId(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return knownCapabilities[key]?.id ?? "edge"
    }

    /// Compact fixed display label for the floating pill (strictly allowlisted; unknown falls back to `"edge"`).
    public static func shortCapabilityLabel(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return knownCapabilities[key]?.label ?? "edge"
    }

    /// Fixed human-readable capability title for the Plan C audit detail view (strictly allowlisted; unknown falls back to `"Edge Tool"`).
    public static func capabilityTitle(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return knownCapabilities[key]?.title ?? "Edge Tool"
    }

    /// Sanitizes a node display name for single-line pill rendering (strips control chars, caps length).
    public static func sanitizeNodeName(_ raw: String?) -> String {
        guard let raw else { return "Mac" }
        let scalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Mac" }
        if trimmed.count <= 20 { return trimmed }
        return String(trimmed.prefix(19)) + "…"
    }

    // MARK: - Strictly Allowlisted Structured Command Summary (#8474)

    private static let allowedHttpMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]
    private static let allowedDnsRecordTypes: Set<String> = ["A", "AAAA", "PTR", "SRV", "TXT", "CNAME"]

    /// Safe canonical fallback command label for each of the 7 allowlisted capabilities (unknown -> `"edge"`).
    public static func defaultCommandSummary(for capabilityId: String) -> String {
        switch sanitizeCapabilityId(capabilityId) {
        case EdgeMobileCapabilities.pathId: return "PATH"
        case EdgeMobileCapabilities.tcpBatchId: return "TCP BATCH"
        case EdgeMobileCapabilities.tcpId: return "TCP"
        case EdgeMobileCapabilities.dnsId: return "DNS"
        case EdgeMobileCapabilities.udpId: return "UDP"
        case EdgeMobileCapabilities.diagId: return "DIAG"
        case EdgeMobileCapabilities.httpId: return "HTTP"
        default: return "edge"
        }
    }

    /// Builds a strictly structured, redacted brief command summary from verified job metadata/params (`#8474`).
    /// Strictly enforces the 7-item `EdgeMobileCapabilities` allowlist; strips query params, fragments, userinfo,
    /// headers, request bodies, base64 payloads, and credentials; unknown capabilities always return `"edge"`.
    public static func buildCommandSummary(
        capabilityId: String,
        targetOrigin: String? = nil,
        method: String? = nil,
        canonicalActionPath: String? = nil,
        params: [String: EdgeJSONValue]? = nil
    ) -> String {
        let safeCap = sanitizeCapabilityId(capabilityId)
        guard safeCap != "edge" else { return "edge" }

        switch safeCap {
        case EdgeMobileCapabilities.pathId:
            return "PATH"

        case EdgeMobileCapabilities.httpId:
            guard let rawOrigin = targetOrigin,
                  !rawOrigin.isEmpty,
                  let parsedTarget = try? EdgeSSRF.parseStructuredTarget(origin: rawOrigin, relativePath: "/", allowHttp: true) else {
                return "HTTP"
            }
            let resolvedMethod: String
            if let params {
                if let methodVal = params["method"] {
                    guard let mStr = methodVal.stringValue, let m = strictHttpMethod(mStr) else {
                        return "HTTP"
                    }
                    resolvedMethod = m
                } else {
                    // Exact alignment with `DefaultEdgeCapabilityExecutor.executeHTTP`: omitted `params["method"]` defaults strictly to `"GET"`, never `job.method` (#8514 ②).
                    resolvedMethod = "GET"
                }
            } else if let rawMethod = method {
                guard let m = strictHttpMethod(rawMethod) else { return "HTTP" }
                resolvedMethod = m
            } else {
                resolvedMethod = "GET"
            }
            let cleanPath: String
            if let pathVal = params?["path"] {
                guard let rawPath = pathVal.stringValue,
                      (try? EdgeSSRF.assertSafeRelativePath(rawPath)) != nil,
                      let parsedPath = safeHttpPath(from: rawPath) else {
                    return "HTTP"
                }
                cleanPath = parsedPath
            } else {
                // Exact alignment with `DefaultEdgeCapabilityExecutor.executeHTTP`: omitted `params["path"]` defaults to `"/"` (#8488 ①, #8490 ①).
                cleanPath = "/"
            }
            return "\(resolvedMethod) \(formatCanonicalOrigin(parsedTarget))\(cleanPath)"

        case EdgeMobileCapabilities.diagId:
            guard let rawOrigin = targetOrigin,
                  !rawOrigin.isEmpty,
                  let parsedTarget = try? EdgeSSRF.parseStructuredTarget(origin: rawOrigin, relativePath: "/", allowHttp: true) else {
                return "DIAG"
            }
            if let timeoutVal = params?["timeoutSec"] {
                guard let sec = timeoutVal.doubleValue, sec.isFinite, sec >= 1, sec <= 30 else {
                    return "DIAG"
                }
            }
            return "DIAG \(formatCanonicalOrigin(parsedTarget))"

        case EdgeMobileCapabilities.dnsId:
            guard let nameVal = params?["name"],
                  let rawName = nameVal.stringValue,
                  let name = safeDnsName(from: rawName) else {
                return "DNS"
            }
            var types: [String] = []
            if let typesVal = params?["recordTypes"] {
                guard let rawTypes = typesVal.arrayValue,
                      !rawTypes.isEmpty,
                      rawTypes.count <= 6 else {
                    return "DNS"
                }
                for item in rawTypes {
                    guard let s = item.stringValue, allowedDnsRecordTypes.contains(s) else {
                        // Strict alignment with `executeDns`: any unsupported/malformed recordType rejects the whole summary (#8489 ①, #8490 ②).
                        return "DNS"
                    }
                    if !types.contains(s) {
                        types.append(s)
                    }
                }
            } else {
                // Default matches `DefaultEdgeCapabilityExecutor.executeDns` (`[.A, .AAAA]`).
                types = ["A", "AAAA"]
            }
            if let transportVal = params?["transport"] {
                guard let t = transportVal.stringValue?.lowercased(), t == "udp" || t == "tcp" else {
                    return "DNS"
                }
            }
            let serverSuffix: String
            if let serverVal = params?["server"] {
                guard let rawServer = serverVal.stringValue,
                      let serverIp = safeLiteralIp(from: rawServer) else {
                    return "DNS"
                }
                serverSuffix = " @ \(serverIp)"
            } else {
                serverSuffix = ""
            }
            let typeToken = formatDnsRecordTypes(types)
            return "DNS \(typeToken) \(name)\(serverSuffix)"

        case EdgeMobileCapabilities.tcpId:
            guard let hp = safeHostPort(from: targetOrigin) else { return "TCP" }
            let useTLS: Bool
            if let tlsVal = params?["tls"] {
                guard let b = tlsVal.boolValue else { return "TCP" }
                useTLS = b
            } else {
                useTLS = false
            }
            if let sniVal = params?["sni"] {
                guard let s = sniVal.stringValue, s.count <= 253 else { return "TCP" }
            }
            if let expectedTlsVal = params?["expectedTlsIdentity"] {
                guard let s = expectedTlsVal.stringValue, s.count <= 128 else { return "TCP" }
            }
            if let exVal = params?["exchanges"] {
                guard let arr = exVal.arrayValue, arr.count <= 4 else { return "TCP" }
            }
            return useTLS ? "TCP \(hp) (TLS)" : "TCP \(hp)"

        case EdgeMobileCapabilities.udpId:
            guard let hp = safeHostPort(from: targetOrigin) else { return "UDP" }
            if let params {
                guard let payloadB64 = params["payloadBase64"]?.stringValue,
                      !payloadB64.isEmpty,
                      payloadB64.count <= 2048,
                      let decoded = Data(base64Encoded: payloadB64),
                      (1...1400).contains(decoded.count) else {
                    return "UDP"
                }
            }
            return "UDP \(hp)"

        case EdgeMobileCapabilities.tcpBatchId:
            guard let targetsVal = params?["targets"],
                  let rawTargets = targetsVal.arrayValue,
                  !rawTargets.isEmpty,
                  rawTargets.count <= 256 else {
                return "TCP BATCH"
            }
            var firstFormatted: String?
            for item in rawTargets {
                guard let obj = item.objectValue,
                      let rawIp = obj["ip"]?.stringValue,
                      let ip = safeLiteralIp(from: rawIp),
                      let port = obj["port"]?.intValue,
                      (1...65_535).contains(port) else {
                    // Strict alignment with `executeTcpBatch`: ANY malformed target rejects the entire batch summary (#8489 ②, #8490 ③).
                    return "TCP BATCH"
                }
                if firstFormatted == nil {
                    firstFormatted = ip.contains(":") ? "[\(ip)]:\(port)" : "\(ip):\(port)"
                }
            }
            guard let first = firstFormatted else { return "TCP BATCH" }
            if rawTargets.count == 1 {
                return "TCP BATCH \(first)"
            }
            return "TCP BATCH \(first) (+\(rawTargets.count - 1))"

        default:
            return "edge"
        }
    }

    /// Re-validates and reconstructs a `commandSummary` strictly against the per-capability structured grammar (`#8474`).
    /// Guarantees that even synthetic or tainted input strings can never echo query params, fragments, userinfo,
    /// credentials, control characters, or free-form untrusted text.
    public static func sanitizeCommandSummary(_ raw: String?, capabilityId: String) -> String {
        let safeCap = sanitizeCapabilityId(capabilityId)
        guard safeCap != "edge" else { return "edge" }
        let fallback = defaultCommandSummary(for: safeCap)
        guard let raw else { return fallback }
        // Reject any control chars outright before parsing.
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return fallback
        }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return fallback }
        let tokens = trimmed.split(whereSeparator: { $0 == " " }).map(String.init)

        switch safeCap {
        case EdgeMobileCapabilities.pathId:
            return "PATH"

        case EdgeMobileCapabilities.httpId:
            guard tokens.count == 2 else { return fallback }
            let verb = tokens[0].uppercased()
            guard verb == "HTTP" || allowedHttpMethods.contains(verb) else { return fallback }
            guard let parsed = safeHttpUrl(from: tokens[1]) else { return fallback }
            return "\(verb) \(parsed.origin)\(parsed.path ?? "")"

        case EdgeMobileCapabilities.diagId:
            guard tokens.count == 2, tokens[0].uppercased() == "DIAG" else { return fallback }
            guard let origin = safeOrigin(from: tokens[1]) else { return fallback }
            return "DIAG \(origin)"

        case EdgeMobileCapabilities.dnsId:
            guard tokens.count >= 2, tokens[0].uppercased() == "DNS" else { return fallback }
            var idx = 1
            var typeToken: String?
            if idx < tokens.count, let validatedTypes = sanitizeDnsTypesToken(tokens[idx]) {
                typeToken = validatedTypes
                idx += 1
            }
            guard idx < tokens.count, let name = safeDnsName(from: tokens[idx]) else {
                return fallback
            }
            idx += 1
            var serverSuffix = ""
            if idx < tokens.count {
                guard idx + 1 == tokens.count - 1,
                      tokens[idx] == "@",
                      let ip = safeLiteralIp(from: tokens[idx + 1]) else {
                    return fallback
                }
                serverSuffix = " @ \(ip)"
            }
            if let typeToken {
                return "DNS \(typeToken) \(name)\(serverSuffix)"
            }
            return "DNS \(name)\(serverSuffix)"

        case EdgeMobileCapabilities.tcpId:
            guard tokens.count == 2 || tokens.count == 3, tokens[0].uppercased() == "TCP" else {
                return fallback
            }
            guard let hp = safeHostPort(from: tokens[1]) else { return fallback }
            if tokens.count == 3 {
                guard tokens[2].uppercased() == "(TLS)" else { return fallback }
                return "TCP \(hp) (TLS)"
            }
            return "TCP \(hp)"

        case EdgeMobileCapabilities.udpId:
            guard tokens.count == 2, tokens[0].uppercased() == "UDP" else { return fallback }
            guard let hp = safeHostPort(from: tokens[1]) else { return fallback }
            return "UDP \(hp)"

        case EdgeMobileCapabilities.tcpBatchId:
            guard tokens.count == 3 || tokens.count == 4,
                  tokens[0].uppercased() == "TCP",
                  tokens[1].uppercased() == "BATCH" else {
                return fallback
            }
            guard let ipPort = safeLiteralIpPort(from: tokens[2]) else { return fallback }
            if tokens.count == 4 {
                guard let extra = parseExtraCountToken(tokens[3]) else { return fallback }
                return "TCP BATCH \(ipPort) (+\(extra))"
            }
            return "TCP BATCH \(ipPort)"

        default:
            return "edge"
        }
    }

    /// Merges an incoming optional summary with a previously captured summary for the same job,
    /// preferring the richer non-default summary without losing detail on terminal events.
    static func preferCommandSummary(incoming: String?, existing: String?, capabilityId: String) -> String {
        let safeCap = sanitizeCapabilityId(capabilityId)
        guard safeCap != "edge" else { return "edge" }
        let fallback = defaultCommandSummary(for: safeCap)
        let cleanIncoming = incoming.map { sanitizeCommandSummary($0, capabilityId: safeCap) }
        let cleanExisting = existing.map { sanitizeCommandSummary($0, capabilityId: safeCap) }
        if let inc = cleanIncoming, inc != fallback {
            return inc
        }
        if let ext = cleanExisting, ext != fallback {
            return ext
        }
        return cleanIncoming ?? cleanExisting ?? fallback
    }

    // MARK: - Private Structured Parsers (Zero Free-Form Echo)

    private static func formatCanonicalOrigin(_ target: EdgeParsedTarget) -> String {
        let host = target.hostname.contains(":") ? "[\(target.hostname)]" : target.hostname
        let defaultPort = (target.scheme == "https") ? 443 : 80
        if target.port != defaultPort {
            return "\(target.scheme)://\(host):\(target.port)"
        }
        return "\(target.scheme)://\(host)"
    }

    /// Strict un-trimmed HTTP method validation matching `DefaultEdgeCapabilityExecutor.executeHTTP` (#8514 ②).
    private static func strictHttpMethod(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let upper = raw.uppercased()
        return allowedHttpMethods.contains(upper) ? upper : nil
    }

    private static func safeHttpUrl(from raw: String) -> (origin: String, path: String?)? {
        guard !raw.isEmpty,
              !raw.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value >= 0x7F }) else {
            return nil
        }
        let lower = raw.lowercased()
        let schemeLen: Int
        if lower.hasPrefix("https://") {
            schemeLen = 8
        } else if lower.hasPrefix("http://") {
            schemeLen = 7
        } else {
            return nil
        }
        let afterSchemeIdx = raw.index(raw.startIndex, offsetBy: schemeLen)
        let afterScheme = raw[afterSchemeIdx...]
        let pathStart = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0 == ";" })
        let originSlice = pathStart.map { raw[..<$0] } ?? raw[...]
        guard let origin = safeOrigin(from: String(originSlice)) else { return nil }
        guard let pathStart, raw[pathStart] == "/" else {
            return (origin, nil)
        }
        let pathStr = String(raw[pathStart...])
        guard let cleanPath = safeHttpPath(from: pathStr) else { return nil }
        return (origin, cleanPath)
    }

    /// Parses a strict `http://` or `https://` origin, stripping any `userinfo@`, path, query, or fragment,
    /// validating host (IPv4 / canonical IPv6 / ASCII hostname) and port `1...65535`, and omitting default ports.
    private static func safeOrigin(from raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value >= 0x7F }) else {
            return nil
        }
        let lower = trimmed.lowercased()
        let scheme: String
        let rest: Substring
        if lower.hasPrefix("https://") {
            scheme = "https"
            rest = trimmed.dropFirst(8)
        } else if lower.hasPrefix("http://") {
            scheme = "http"
            rest = trimmed.dropFirst(7)
        } else {
            return nil
        }
        // Cut off any path, query, fragment, or matrix segment before authority parsing.
        let cutIdx = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" || $0 == ";" || $0 == "\\" })
        var authority = cutIdx.map { rest[..<$0] } ?? rest
        // Strictly discard any userinfo (`user:pass@`) so credentials never appear in UI summaries.
        if let atIdx = authority.lastIndex(of: "@") {
            authority = authority[authority.index(after: atIdx)...]
        }
        guard !authority.isEmpty else { return nil }
        let authStr = String(authority)

        let hostStr: String
        let explicitPort: Int?
        if authStr.hasPrefix("[") {
            guard let closeIdx = authStr.firstIndex(of: "]") else { return nil }
            let inner = String(authStr[authStr.index(after: authStr.startIndex)..<closeIdx])
            let afterClose = authStr.index(after: closeIdx)
            if afterClose < authStr.endIndex {
                guard authStr[afterClose] == ":" else { return nil }
                let portSlice = String(authStr[authStr.index(after: afterClose)...])
                guard let port = parseStrictPort(portSlice) else { return nil }
                explicitPort = port
            } else {
                explicitPort = nil
            }
            guard !inner.contains("%"),
                  let norm = EdgeSSRF.normalizeIp(inner),
                  norm.family == 6 else {
                return nil
            }
            hostStr = "[\(norm.ip)]"
        } else {
            guard !authStr.contains("["), !authStr.contains("]") else { return nil }
            let rawHost: String
            if let colonIdx = authStr.lastIndex(of: ":") {
                rawHost = String(authStr[..<colonIdx])
                let portSlice = String(authStr[authStr.index(after: colonIdx)...])
                guard !rawHost.contains(":"), let port = parseStrictPort(portSlice) else { return nil }
                explicitPort = port
            } else {
                rawHost = authStr
                explicitPort = nil
            }
            guard !rawHost.isEmpty, !rawHost.contains("%"), !EdgeSSRF.hasAmbiguousIpSpelling(rawHost) else {
                return nil
            }
            if let norm = EdgeSSRF.normalizeIp(rawHost), norm.family == 4 {
                hostStr = norm.ip
            } else if let cleanHost = safeAsciiHostname(rawHost, allowUnderscore: false) {
                hostStr = cleanHost
            } else {
                return nil
            }
        }

        let defaultPort = (scheme == "https") ? 443 : 80
        if let port = explicitPort, port != defaultPort {
            return "\(scheme)://\(hostStr):\(port)"
        }
        return "\(scheme)://\(hostStr)"
    }

    /// Sanitizes an HTTP relative path without trimming leading/trailing whitespace (exact executor parity, `#8514` ②):
    /// strips query (`?`), fragment (`#`), matrix params (`;`), rejects whitespace, control chars, traversal (`..`),
    /// and percent-encoded delimiters (`%3F`/`%23`/`%40`/`%2F`/`%5C`/`%00`/`%0A`/`%0D` or any `%`), redacts unsafe/opaque
    /// segments (`=`/`:`/`@` or >24 chars) to `*`, and caps total length at 48 chars (`#8474`, `#8477`).
    private static func safeHttpPath(from raw: String) -> String? {
        guard raw.hasPrefix("/"), !raw.hasPrefix("//") else { return nil }
        guard !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.value == 0x20 }) else {
            return nil
        }
        // Strip query, fragment, and matrix params.
        let endIdx = raw.firstIndex(where: { $0 == "?" || $0 == "#" || $0 == ";" || $0 == "\\" })
        let basePath = String(endIdx.map { raw[..<$0] } ?? raw[...])
        // Reject percent-encoded delimiters/sequences (`%3F`, `%23`, `%40`, `%2F`, `%5C`, `%0A`, etc.) outright -> fallback to fixed label.
        guard !basePath.contains("%") else { return nil }
        if basePath == "/" { return "/" }

        let rawSegments = basePath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        var outSegments: [String] = []
        var totalLen = 0
        for segSub in rawSegments {
            let seg = String(segSub)
            if seg.isEmpty { continue }
            if seg == "." || seg == ".." { return nil }
            let isSafeChars = seg.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                    || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                    || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                    || scalar.value == 0x2D // -
                    || scalar.value == 0x2E // .
                    || scalar.value == 0x5F // _
                    || scalar.value == 0x7E // ~
            }
            let safeSeg = (isSafeChars && seg.count <= 24) ? seg : "*"
            let nextLen = totalLen + 1 + safeSeg.count
            if nextLen > 48 {
                if outSegments.isEmpty {
                    outSegments.append("*")
                } else if totalLen + 2 <= 48 {
                    outSegments.append("*")
                }
                break
            }
            outSegments.append(safeSeg)
            totalLen = nextLen
        }
        if outSegments.isEmpty { return "/" }
        return "/" + outSegments.joined(separator: "/")
    }

    private static func safeHostPort(from raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        // Exact executor parity (#8514 ②): never trim before `EdgeSSRF.parseHostPort`.
        guard let parsed = try? EdgeSSRF.parseHostPort(raw) else { return nil }
        return parsed.canonical
    }

    private static func safeLiteralIp(from raw: String?) -> String? {
        guard let raw else { return nil }
        // Exact executor parity (#8514 ②): enforce raw un-trimmed length `3...64` and reject whitespace/control/non-ASCII.
        guard raw.count >= 3, raw.count <= 64,
              !raw.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value >= 0x7F }),
              !raw.contains("%"),
              !EdgeSSRF.hasAmbiguousIpSpelling(raw),
              let norm = EdgeSSRF.normalizeIp(raw) else {
            return nil
        }
        return norm.ip
    }

    private static func safeLiteralIpPort(from raw: String) -> String? {
        guard let parsed = try? EdgeSSRF.parseHostPort(raw), parsed.isIpLiteral else { return nil }
        return parsed.canonical
    }

    private static func safeDnsName(from raw: String?) -> String? {
        guard let raw else { return nil }
        // Exact executor parity (#8514 ②): enforce raw un-trimmed length `1...253` and reject whitespace/control chars.
        guard !raw.isEmpty, raw.count <= 253,
              !raw.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value >= 0x7F }) else {
            return nil
        }
        var candidate = raw
        if candidate.hasSuffix(".") {
            candidate.removeLast()
        }
        return safeAsciiHostname(candidate, allowUnderscore: true)
    }

    private static func safeAsciiHostname(_ raw: String, allowUnderscore: Bool) -> String? {
        guard !raw.isEmpty, raw.count <= 253 else { return nil }
        let lower = raw.lowercased()
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return nil }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return nil }
            guard label.first != "-", label.last != "-" else { return nil }
            for scalar in label.unicodeScalars {
                let ok = (scalar.value >= 0x30 && scalar.value <= 0x39)
                    || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                    || scalar.value == 0x2D
                    || (allowUnderscore && scalar.value == 0x5F)
                if !ok { return nil }
            }
        }
        return lower
    }

    private static func parseStrictPort(_ s: String) -> Int? {
        guard !s.isEmpty, s.count <= 5, s.first != "0",
              s.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(s),
              (1...65_535).contains(port) else {
            return nil
        }
        return port
    }

    private static func formatDnsRecordTypes(_ types: [String]) -> String {
        if types.count <= 2 {
            return types.joined(separator: "/")
        }
        let head = types.prefix(2).joined(separator: "/")
        return "\(head)+\(types.count - 2)"
    }

    private static func sanitizeDnsTypesToken(_ raw: String) -> String? {
        let upper = raw.uppercased()
        let parts = upper.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let typeNames = parts[0].split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !typeNames.isEmpty, typeNames.count <= 6,
              typeNames.allSatisfy({ allowedDnsRecordTypes.contains($0) }) else {
            return nil
        }
        var dedup: [String] = []
        for t in typeNames where !dedup.contains(t) {
            dedup.append(t)
        }
        if parts.count == 2 {
            guard let extra = Int(parts[1]), (1...6).contains(extra), parts[1].allSatisfy(\.isNumber) else {
                return nil
            }
            return "\(dedup.joined(separator: "/"))+\(extra)"
        }
        return dedup.joined(separator: "/")
    }

    private static func parseExtraCountToken(_ token: String) -> Int? {
        guard token.hasPrefix("(+"), token.hasSuffix(")") else { return nil }
        let digits = token.dropFirst(2).dropLast()
        guard !digits.isEmpty, digits.count <= 3, digits.first != "0",
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(digits), (1...255).contains(n) else {
            return nil
        }
        return n
    }
}

/// Strictly redacted, pure in-memory per-invocation row shown inside the expanded Plan A card (`#8474`).
/// Never exposes raw `jobId`, query params, fragments, userinfo, headers, bodies, or credentials.
public struct EdgeJobFeedbackItem: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case running
        case succeeded
        case blocked
        case failed
        case canceled
    }

    public let id: UInt64
    public let capabilityId: String
    public let capabilityLabel: String
    public let commandSummary: String
    public let status: Status
    public let durationMs: Int64?
    public let reasonTag: String?

    public init(
        id: UInt64,
        capabilityId: String,
        capabilityLabel: String,
        commandSummary: String,
        status: Status,
        durationMs: Int64? = nil,
        reasonTag: String? = nil
    ) {
        self.id = id
        self.capabilityId = capabilityId
        self.capabilityLabel = capabilityLabel
        self.commandSummary = commandSummary
        self.status = status
        self.durationMs = durationMs.map { max(0, min($0, 3_600_000)) }
        self.reasonTag = reasonTag
    }
}

/// Strictly redacted, pure in-memory view model for the Plan A floating Edge feedback pill & expanded compact card (`#8337`, `#8342`, `#8474`).
public struct EdgeJobFeedbackPillState: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case running
        case done
        case blocked
        case failed
    }

    public let kind: Kind
    public let nodeName: String
    public let capabilityId: String
    public let capabilityLabel: String
    public let commandSummary: String
    public let activeCount: Int
    public let batchCount: Int
    public let startedAtMs: Int64
    public let durationMs: Int64?
    public let reasonTag: String?
    public let items: [EdgeJobFeedbackItem]
    public let isExpanded: Bool

    public init(
        kind: Kind,
        nodeName: String,
        capabilityId: String,
        capabilityLabel: String,
        commandSummary: String? = nil,
        activeCount: Int,
        batchCount: Int,
        startedAtMs: Int64,
        durationMs: Int64? = nil,
        reasonTag: String? = nil,
        items: [EdgeJobFeedbackItem] = [],
        isExpanded: Bool = false
    ) {
        self.kind = kind
        self.nodeName = nodeName
        self.capabilityId = capabilityId
        self.capabilityLabel = capabilityLabel
        self.commandSummary = EdgeJobActivityEvent.sanitizeCommandSummary(commandSummary, capabilityId: capabilityId)
        self.activeCount = activeCount
        self.batchCount = batchCount
        self.startedAtMs = startedAtMs
        self.durationMs = durationMs
        self.reasonTag = reasonTag
        self.items = items
        self.isExpanded = isExpanded
    }

    /// Formats a clamped elapsed duration cleanly (`14ms`, `380ms`, `1.4s`).
    public static func formatDuration(ms: Int64) -> String {
        let clamped = max(0, ms)
        if clamped < 1_000 {
            return "\(clamped)ms"
        }
        let tenths = (clamped + 50) / 100
        let whole = tenths / 10
        let frac = tenths % 10
        return "\(whole).\(frac)s"
    }
}

/// Pure in-memory, deterministic state machine driving the Plan A floating Edge activity pill & expanded card (`#8337`, `#8342`, `#8474`).
///
/// Invariants:
/// - **Zero disk persistence**: holds only volatile redacted metadata for the currently visible burst.
/// - **1.2s minimum running dwell**: ultra-fast jobs (`mobile.net.path` / `dns`) keep `.running` visible for at least
///   `minRunningDisplayMs` (1200ms) before transitioning to `.done`, preventing unreadable flicker.
/// - **Burst / concurrent merging (`×n`)**: overlapping or rapid sequential jobs merge smoothly into one pill without
///   re-animating layout or flashing between jobs.
/// - **In-place expansion pause**: tapping the pill expands a compact card showing redacted per-job command summaries
///   and pauses auto-dismiss until collapsed; collapsing resumes remaining linger without blocking the underlying screen.
/// - **Terminal linger**: `.done` holds for `doneLingerMs` (2000ms) then auto-dismisses; `.blocked` / `.failed` surfaces
///   immediately with severity precedence (`blocked > failed > done`) and holds for `alertLingerMs` (3500ms).
/// - **Clean isolation**: `reset()` immediately wipes all state (including expansion) on Mac switch, disable, lock, or runtime teardown.
public struct EdgeJobFeedbackTracker: Sendable, Equatable {
    public static let defaultMinRunningDisplayMs: Int64 = 1_200
    public static let defaultDoneLingerMs: Int64 = 2_000
    public static let defaultAlertLingerMs: Int64 = 3_500
    public static let maxDisplayedBurstItems = 8

    public let minRunningDisplayMs: Int64
    public let doneLingerMs: Int64
    public let alertLingerMs: Int64

    private enum WorstOutcome: Equatable, Sendable {
        case done(capabilityId: String, commandSummary: String, durationMs: Int64?)
        case failed(capabilityId: String, commandSummary: String, code: EdgeErrorCode?, durationMs: Int64?)
        case blocked(capabilityId: String, commandSummary: String, code: EdgeErrorCode?, durationMs: Int64?)

        var severity: Int {
            switch self {
            case .done: 1
            case .failed: 2
            case .blocked: 3
            }
        }
    }

    private static let recentFinishedCapacity = 128
    private static let burstItemCapacity = 64

    private var nextItemId: UInt64 = 1
    private var activeJobOrder: [String] = []
    private var activeCapabilities: [String: String] = [:]
    private var activeCommandSummaries: [String: String] = [:]
    private var burstJobIds: Set<String> = []
    private var burstItemOrder: [String] = []
    private var burstItemsByJobId: [String: EdgeJobFeedbackItem] = [:]
    private var finishedJobIds: Set<String> = []
    private var recentFinishedOrder: [String] = []
    private var recentFinishedSet: Set<String> = []
    private var dismissedActiveJobIds: Set<String> = []
    private var burstNodeName: String = "Mac"
    private var burstStartedAtMs: Int64?
    private var runningPhaseStartedAtMs: Int64?
    private var runningCapabilityId: String = "edge"
    private var runningCommandSummary: String = "edge"
    private var worstOutcome: WorstOutcome?
    private var worstOutcomeJobId: String?
    private var completedCount: Int = 0
    private var pendingTerminalAtMs: Int64?
    private var dismissAtMs: Int64?
    private var pausedDismissRemainingMs: Int64?
    private var isExpanded: Bool = false

    public private(set) var pill: EdgeJobFeedbackPillState?

    public init(
        minRunningDisplayMs: Int64 = defaultMinRunningDisplayMs,
        doneLingerMs: Int64 = defaultDoneLingerMs,
        alertLingerMs: Int64 = defaultAlertLingerMs
    ) {
        self.minRunningDisplayMs = max(0, minRunningDisplayMs)
        self.doneLingerMs = max(0, doneLingerMs)
        self.alertLingerMs = max(0, alertLingerMs)
    }

    /// Next monotonic wall-clock deadline (`ms`) when `tick(nowMs:)` should be called, or `nil` when idle/paused.
    public var nextDeadlineMs: Int64? {
        if let pending = pendingTerminalAtMs { return pending }
        return isExpanded ? nil : dismissAtMs
    }

    /// Expands or collapses the floating pill in place (`#8474`).
    /// Expanding pauses auto-dismiss while preserving live running->terminal updates; collapsing resumes remaining linger.
    @discardableResult
    public mutating func setExpanded(_ expanded: Bool, nowMs: Int64) -> EdgeJobFeedbackPillState? {
        guard let current = pill else {
            isExpanded = false
            pausedDismissRemainingMs = nil
            return nil
        }
        if expanded == isExpanded {
            return pill
        }
        if expanded {
            isExpanded = true
            if let pendingAt = pendingTerminalAtMs, nowMs >= pendingAt {
                pendingTerminalAtMs = nil
                if activeJobOrder.isEmpty, let outcome = worstOutcome {
                    publishTerminalPill(outcome: outcome, nowMs: pendingAt)
                    return pill
                }
            }
            if let dl = dismissAtMs {
                pausedDismissRemainingMs = max(0, dl - nowMs)
                dismissAtMs = nil
            }
            republishCurrentExpandedState()
            return pill
        } else {
            isExpanded = false
            if current.kind == .running {
                pausedDismissRemainingMs = nil
                republishCurrentExpandedState()
                if let pendingAt = pendingTerminalAtMs, nowMs >= pendingAt {
                    return tick(nowMs: nowMs)
                }
                return pill
            }
            let remaining = pausedDismissRemainingMs ?? (current.kind == .done ? doneLingerMs : alertLingerMs)
            pausedDismissRemainingMs = nil
            if remaining <= 0 {
                resetBurstFields()
                pill = nil
                return nil
            }
            dismissAtMs = nowMs + remaining
            republishCurrentExpandedState()
            return pill
        }
    }

    /// Ingests a redacted lifecycle event from `EdgeRuntime`.
    @discardableResult
    public mutating func ingest(_ event: EdgeJobActivityEvent, nodeName: String?) -> EdgeJobFeedbackPillState? {
        let now = event.timestampMs
        // First advance any expired state before ingesting a new event so an already-faded burst doesn't inflate `batchCount`.
        if let deadline = nextDeadlineMs, now >= deadline {
            _ = tick(nowMs: now)
        }

        let safeNode = EdgeJobFeedbackTracker.resolvedNodeName(nodeName)
        let safeCap = EdgeJobActivityEvent.sanitizeCapabilityId(event.capabilityId)
        let safeCmd = EdgeJobActivityEvent.sanitizeCommandSummary(event.commandSummary, capabilityId: safeCap)

        switch event.phase {
        case .started:
            // Out-of-order guard (#8367 ①): a late `.started` for a job that already reached any terminal phase
            // must NEVER resurrect `.running` (prevents stuck `activeCount = 1, nextDeadlineMs = nil`).
            if finishedJobIds.contains(event.jobId) || recentFinishedSet.contains(event.jobId) {
                return pill
            }
            dismissedActiveJobIds.remove(event.jobId)
            // Idempotent for duplicate `.started` on the same active jobId.
            if activeCapabilities[event.jobId] != nil {
                return pill
            }
            // If the visible pill is lingering on a terminal error/block (`.blocked`/`.failed`), start a fresh burst
            // so a new healthy job is never contaminated by the earlier block/failure outcome (#8367 ②).
            let shouldStartFresh = pill == nil || pill?.kind == .blocked || pill?.kind == .failed
            if shouldStartFresh {
                resetBurstFields()
                burstNodeName = safeNode
                burstStartedAtMs = now
                runningPhaseStartedAtMs = now
            } else {
                burstNodeName = safeNode
                if pill?.kind != .running || runningPhaseStartedAtMs == nil {
                    // Re-entering `.running` from `.done` linger seamlessly merges into the burst.
                    runningPhaseStartedAtMs = now
                }
            }
            pendingTerminalAtMs = nil
            dismissAtMs = nil
            pausedDismissRemainingMs = nil
            activeJobOrder.append(event.jobId)
            activeCapabilities[event.jobId] = safeCap
            activeCommandSummaries[event.jobId] = safeCmd
            burstJobIds.insert(event.jobId)
            upsertBurstItem(
                jobId: event.jobId,
                capabilityId: safeCap,
                commandSummary: safeCmd,
                status: .running,
                durationMs: nil,
                reasonTag: nil
            )
            runningCapabilityId = safeCap
            runningCommandSummary = safeCmd
            publishRunningPill()
            return pill

        case .succeeded, .blocked, .failed:
            // Suppress ALL late terminal phases for a job the user already dismissed while active (#8508 ①).
            if dismissedActiveJobIds.remove(event.jobId) != nil && activeCapabilities[event.jobId] == nil {
                rememberFinished(event.jobId)
                return pill
            }
            // Ignore duplicate terminal events for a job already finalized.
            if (finishedJobIds.contains(event.jobId) || recentFinishedSet.contains(event.jobId)) && activeCapabilities[event.jobId] == nil {
                return pill
            }
            let prevActiveCap = activeCapabilities.removeValue(forKey: event.jobId)
            let prevActiveCmd = activeCommandSummaries.removeValue(forKey: event.jobId)
            if prevActiveCap != nil {
                activeJobOrder.removeAll { $0 == event.jobId }
            }

            // Align with `EdgeJobActivityLog` (#8508 ②): only tracked active jobs or explicit/startless pre-probe
            // rejections may enter the pill; untracked ordinary terminals arriving after `reset()` are dropped.
            let isDirectPreProbe = event.isPreProbeRejection
                || (event.phase == .blocked && event.durationMs == nil && event.reasonCode != nil)
            guard prevActiveCap != nil || isDirectPreProbe else {
                rememberFinished(event.jobId)
                return pill
            }

            if pill == nil {
                // Direct terminal event (e.g. pre-probe SSRF rejection without `.started`).
                resetBurstFields()
                burstNodeName = safeNode
                burstStartedAtMs = now
                runningPhaseStartedAtMs = nil
            } else {
                burstNodeName = safeNode
            }

            let resolvedCap = (safeCap == "edge" ? prevActiveCap : nil) ?? safeCap
            let resolvedCmd = EdgeJobActivityEvent.preferCommandSummary(
                incoming: event.commandSummary,
                existing: prevActiveCmd ?? burstItemsByJobId[event.jobId]?.commandSummary,
                capabilityId: resolvedCap
            )

            burstJobIds.insert(event.jobId)
            finishedJobIds.insert(event.jobId)
            rememberFinished(event.jobId)
            completedCount += 1

            let candidate: WorstOutcome
            let itemStatus: EdgeJobFeedbackItem.Status
            let itemReasonTag: String?
            switch event.phase {
            case .succeeded:
                candidate = .done(capabilityId: resolvedCap, commandSummary: resolvedCmd, durationMs: event.durationMs)
                itemStatus = .succeeded
                itemReasonTag = nil
            case .failed:
                candidate = .failed(capabilityId: resolvedCap, commandSummary: resolvedCmd, code: event.reasonCode, durationMs: event.durationMs)
                itemStatus = .failed
                itemReasonTag = EdgeJobActivityEvent.shortReasonTag(event.reasonCode)
            case .blocked:
                candidate = .blocked(capabilityId: resolvedCap, commandSummary: resolvedCmd, code: event.reasonCode, durationMs: event.durationMs)
                itemStatus = .blocked
                itemReasonTag = EdgeJobActivityEvent.shortReasonTag(event.reasonCode) ?? "策略拦截"
            default:
                candidate = .done(capabilityId: resolvedCap, commandSummary: resolvedCmd, durationMs: event.durationMs)
                itemStatus = .succeeded
                itemReasonTag = nil
            }

            upsertBurstItem(
                jobId: event.jobId,
                capabilityId: resolvedCap,
                commandSummary: resolvedCmd,
                status: itemStatus,
                durationMs: event.durationMs,
                reasonTag: itemReasonTag
            )

            if let existing = worstOutcome {
                if candidate.severity >= existing.severity {
                    worstOutcome = candidate
                    worstOutcomeJobId = event.jobId
                }
            } else {
                worstOutcome = candidate
                worstOutcomeJobId = event.jobId
            }

            if !activeJobOrder.isEmpty {
                // Other jobs are still actively executing in this burst: keep `.running` showing an active job's
                // capability without overwriting `worstOutcome`'s own attributed capability & duration.
                if let currentId = activeJobOrder.last, let currentCap = activeCapabilities[currentId] {
                    runningCapabilityId = currentCap
                    runningCommandSummary = activeCommandSummaries[currentId] ?? EdgeJobActivityEvent.defaultCommandSummary(for: currentCap)
                }
                publishRunningPill()
                return pill
            }

            // All active jobs finished: determine whether to surface immediately or honor 1.2s minimum running floor.
            if let outcome = worstOutcome, outcome.severity >= 2 {
                // Security blocks / failures surface immediately with full 3.5s alert linger.
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: outcome, nowMs: now)
                return pill
            }

            // Successful completion: honor `minRunningDisplayMs` (1.2s) if we showed `.running` for < 1.2s.
            if let runStart = runningPhaseStartedAtMs, now < runStart + minRunningDisplayMs {
                pendingTerminalAtMs = runStart + minRunningDisplayMs
                dismissAtMs = nil
                publishRunningPill()
            } else {
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: worstOutcome ?? .done(capabilityId: resolvedCap, commandSummary: resolvedCmd, durationMs: event.durationMs), nowMs: now)
            }
            return pill

        case .canceled:
            if dismissedActiveJobIds.remove(event.jobId) != nil && activeCapabilities[event.jobId] == nil {
                rememberFinished(event.jobId)
                return pill
            }
            let prevActiveCap = activeCapabilities.removeValue(forKey: event.jobId)
            let prevActiveCmd = activeCommandSummaries.removeValue(forKey: event.jobId)
            if prevActiveCap != nil {
                activeJobOrder.removeAll { $0 == event.jobId }
            }
            guard prevActiveCap != nil else {
                rememberFinished(event.jobId)
                return pill
            }
            finishedJobIds.insert(event.jobId)
            rememberFinished(event.jobId)

            let resolvedCap = (safeCap == "edge" ? prevActiveCap : nil) ?? safeCap
            let resolvedCmd = EdgeJobActivityEvent.preferCommandSummary(
                incoming: event.commandSummary,
                existing: prevActiveCmd ?? burstItemsByJobId[event.jobId]?.commandSummary,
                capabilityId: resolvedCap
            )
            if burstItemsByJobId[event.jobId] != nil {
                upsertBurstItem(
                    jobId: event.jobId,
                    capabilityId: resolvedCap,
                    commandSummary: resolvedCmd,
                    status: .canceled,
                    durationMs: event.durationMs,
                    reasonTag: nil
                )
            }

            if !activeJobOrder.isEmpty {
                if let currentId = activeJobOrder.last, let currentCap = activeCapabilities[currentId] {
                    runningCapabilityId = currentCap
                    runningCommandSummary = activeCommandSummaries[currentId] ?? EdgeJobActivityEvent.defaultCommandSummary(for: currentCap)
                }
                publishRunningPill()
                return pill
            }

            // If no job completed/failed/blocked in this burst, dismiss silently (no false green/red toast on cancel).
            if completedCount == 0 {
                isExpanded = false
                resetBurstFields()
                pill = nil
                return nil
            }

            // Earlier jobs in this burst completed: transition cleanly to their outcome.
            if let outcome = worstOutcome, outcome.severity >= 2 {
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: outcome, nowMs: now)
            } else if let runStart = runningPhaseStartedAtMs, now < runStart + minRunningDisplayMs {
                pendingTerminalAtMs = runStart + minRunningDisplayMs
                dismissAtMs = nil
                publishRunningPill()
            } else {
                pendingTerminalAtMs = nil
                publishTerminalPill(outcome: worstOutcome ?? .done(capabilityId: resolvedCap, commandSummary: resolvedCmd, durationMs: nil), nowMs: now)
            }
            return pill
        }
    }

    /// Advances scheduled transitions (1.2s running floor -> terminal, or terminal linger -> dismiss when collapsed).
    @discardableResult
    public mutating func tick(nowMs: Int64) -> EdgeJobFeedbackPillState? {
        if let pendingAt = pendingTerminalAtMs, nowMs >= pendingAt {
            pendingTerminalAtMs = nil
            if activeJobOrder.isEmpty {
                if let outcome = worstOutcome {
                    publishTerminalPill(outcome: outcome, nowMs: pendingAt)
                } else {
                    isExpanded = false
                    resetBurstFields()
                    pill = nil
                    return nil
                }
            }
        }
        if !isExpanded, let dismissAt = dismissAtMs, nowMs >= dismissAt {
            isExpanded = false
            resetBurstFields()
            pill = nil
            return nil
        }
        return pill
    }

    /// User manually swiped the pill/card away or jumped to full records.
    public mutating func dismiss() {
        dismissedActiveJobIds.formUnion(activeJobOrder)
        isExpanded = false
        resetBurstFields()
        pill = nil
    }

    /// Hard wipe on Mac switch, Edge disable, lock, or runtime teardown (prevents cross-node bleed).
    public mutating func reset() {
        dismissedActiveJobIds.removeAll()
        recentFinishedOrder.removeAll()
        recentFinishedSet.removeAll()
        isExpanded = false
        resetBurstFields()
        pill = nil
    }

    private mutating func allocateItemId() -> UInt64 {
        let id = nextItemId
        nextItemId &+= 1
        if nextItemId == 0 { nextItemId = 1 }
        return id
    }

    private mutating func upsertBurstItem(
        jobId: String,
        capabilityId: String,
        commandSummary: String,
        status: EdgeJobFeedbackItem.Status,
        durationMs: Int64?,
        reasonTag: String?
    ) {
        let existing = burstItemsByJobId[jobId]
        let itemId = existing?.id ?? allocateItemId()
        if existing == nil {
            burstItemOrder.append(jobId)
        } else if status != .running {
            // If an earlier slow job was pushed outside the visible 8-row window (or finishes with an alert),
            // promote it to the top of the burst order so it is never hidden behind newer green rows (#8488 ③).
            let visibleFloor = max(0, burstItemOrder.count - Self.maxDisplayedBurstItems)
            let currentIdx = burstItemOrder.firstIndex(of: jobId)
            let outsideVisibleWindow = currentIdx.map { $0 < visibleFloor } ?? true
            if outsideVisibleWindow || status == .blocked || status == .failed {
                burstItemOrder.removeAll { $0 == jobId }
                burstItemOrder.append(jobId)
            }
        }
        let mergedSummary = EdgeJobActivityEvent.preferCommandSummary(
            incoming: commandSummary,
            existing: existing?.commandSummary,
            capabilityId: capabilityId
        )
        burstItemsByJobId[jobId] = EdgeJobFeedbackItem(
            id: itemId,
            capabilityId: capabilityId,
            capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capabilityId),
            commandSummary: mergedSummary,
            status: status,
            durationMs: durationMs,
            reasonTag: reasonTag
        )
        if burstItemOrder.count > Self.burstItemCapacity {
            if let evictIdx = burstItemOrder.firstIndex(where: { activeCapabilities[$0] == nil && $0 != worstOutcomeJobId }) {
                let evicted = burstItemOrder.remove(at: evictIdx)
                burstItemsByJobId.removeValue(forKey: evicted)
            } else if let evictIdx = burstItemOrder.firstIndex(where: { $0 != worstOutcomeJobId }) {
                let evicted = burstItemOrder.remove(at: evictIdx)
                burstItemsByJobId.removeValue(forKey: evicted)
            } else {
                let evicted = burstItemOrder.removeFirst()
                burstItemsByJobId.removeValue(forKey: evicted)
            }
        }
    }

    private func displayedBurstItems() -> [EdgeJobFeedbackItem] {
        var out: [EdgeJobFeedbackItem] = []
        out.reserveCapacity(min(burstItemOrder.count, Self.maxDisplayedBurstItems))
        for jobId in burstItemOrder.reversed() {
            if let item = burstItemsByJobId[jobId] {
                out.append(item)
                if out.count >= Self.maxDisplayedBurstItems { break }
            }
        }
        // Invariant (#8488 ③): if the burst header is red (`.blocked`/`.failed`), ensure the triggering item
        // is ALWAYS pinned at index 0 of the visible expanded rows even after 8+ subsequent green jobs.
        if let outcome = worstOutcome, outcome.severity >= 2,
           let worstId = worstOutcomeJobId,
           let worstItem = burstItemsByJobId[worstId],
           !out.contains(where: { $0.id == worstItem.id }) {
            if out.count >= Self.maxDisplayedBurstItems {
                out.removeLast()
            }
            out.insert(worstItem, at: 0)
        }
        return out
    }

    private mutating func rememberFinished(_ jobId: String) {
        guard recentFinishedSet.insert(jobId).inserted else { return }
        recentFinishedOrder.append(jobId)
        if recentFinishedOrder.count > Self.recentFinishedCapacity {
            let evicted = recentFinishedOrder.removeFirst()
            recentFinishedSet.remove(evicted)
        }
    }

    private mutating func resetBurstFields() {
        activeJobOrder.removeAll()
        activeCapabilities.removeAll()
        activeCommandSummaries.removeAll()
        burstJobIds.removeAll()
        burstItemOrder.removeAll()
        burstItemsByJobId.removeAll()
        finishedJobIds.removeAll()
        burstStartedAtMs = nil
        runningPhaseStartedAtMs = nil
        runningCapabilityId = "edge"
        runningCommandSummary = "edge"
        worstOutcome = nil
        worstOutcomeJobId = nil
        completedCount = 0
        pendingTerminalAtMs = nil
        dismissAtMs = nil
        pausedDismissRemainingMs = nil
    }

    private mutating func republishCurrentExpandedState() {
        guard let current = pill else { return }
        pill = EdgeJobFeedbackPillState(
            kind: current.kind,
            nodeName: current.nodeName,
            capabilityId: current.capabilityId,
            capabilityLabel: current.capabilityLabel,
            commandSummary: current.commandSummary,
            activeCount: current.activeCount,
            batchCount: current.batchCount,
            startedAtMs: current.startedAtMs,
            durationMs: current.durationMs,
            reasonTag: current.reasonTag,
            items: current.items,
            isExpanded: isExpanded
        )
    }

    private mutating func publishRunningPill() {
        let count = max(1, burstJobIds.count)
        let capId = runningCapabilityId.isEmpty ? "edge" : runningCapabilityId
        let cmd = EdgeJobActivityEvent.sanitizeCommandSummary(runningCommandSummary, capabilityId: capId)
        pill = EdgeJobFeedbackPillState(
            kind: .running,
            nodeName: burstNodeName,
            capabilityId: capId,
            capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
            commandSummary: cmd,
            activeCount: activeJobOrder.count,
            batchCount: count,
            startedAtMs: runningPhaseStartedAtMs ?? burstStartedAtMs ?? 0,
            durationMs: nil,
            reasonTag: nil,
            items: displayedBurstItems(),
            isExpanded: isExpanded
        )
    }

    private mutating func publishTerminalPill(outcome: WorstOutcome, nowMs: Int64) {
        let count = max(1, burstJobIds.count)
        let lingerMs: Int64
        switch outcome {
        case .done(let capId, let cmd, let durationMs):
            pill = EdgeJobFeedbackPillState(
                kind: .done,
                nodeName: burstNodeName,
                capabilityId: capId,
                capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
                commandSummary: cmd,
                activeCount: 0,
                batchCount: count,
                startedAtMs: burstStartedAtMs ?? nowMs,
                durationMs: durationMs,
                reasonTag: nil,
                items: displayedBurstItems(),
                isExpanded: isExpanded
            )
            lingerMs = doneLingerMs

        case .failed(let capId, let cmd, let code, let durationMs):
            pill = EdgeJobFeedbackPillState(
                kind: .failed,
                nodeName: burstNodeName,
                capabilityId: capId,
                capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
                commandSummary: cmd,
                activeCount: 0,
                batchCount: count,
                startedAtMs: burstStartedAtMs ?? nowMs,
                durationMs: durationMs,
                reasonTag: EdgeJobActivityEvent.shortReasonTag(code),
                items: displayedBurstItems(),
                isExpanded: isExpanded
            )
            lingerMs = alertLingerMs

        case .blocked(let capId, let cmd, let code, let durationMs):
            pill = EdgeJobFeedbackPillState(
                kind: .blocked,
                nodeName: burstNodeName,
                capabilityId: capId,
                capabilityLabel: EdgeJobActivityEvent.shortCapabilityLabel(capId),
                commandSummary: cmd,
                activeCount: 0,
                batchCount: count,
                startedAtMs: burstStartedAtMs ?? nowMs,
                durationMs: durationMs,
                reasonTag: EdgeJobActivityEvent.shortReasonTag(code) ?? "策略拦截",
                items: displayedBurstItems(),
                isExpanded: isExpanded
            )
            lingerMs = alertLingerMs
        }

        if isExpanded {
            dismissAtMs = nil
            pausedDismissRemainingMs = lingerMs
        } else {
            dismissAtMs = nowMs + lingerMs
            pausedDismissRemainingMs = nil
        }
    }

    private static func resolvedNodeName(_ raw: String?) -> String {
        EdgeJobActivityEvent.sanitizeNodeName(raw)
    }
}

/// Strictly redacted, pure in-memory audit row for `Settings › Edge Tools › Recent Activity` (Plan C, `#8394`, `#8474`).
///
/// Privacy invariants:
/// - Never conforms to `Codable` and is never persisted to disk, `UserDefaults`, Keychain, or logs.
/// - Never exposes raw `jobId`, query parameters, fragments, userinfo, headers, bodies, credentials, or response payloads.
/// - Capability identity, label, title, and brief command summary are strictly mapped from the 7-item `EdgeMobileCapabilities` allowlist.
/// - Reason tag is derived strictly from the fixed `EdgeErrorCode` enum.
public struct EdgeJobActivityRecord: Identifiable, Equatable, Sendable {
    public enum Status: String, Equatable, Sendable {
        case running
        case succeeded
        case blocked
        case failed
        case canceled
    }

    public let id: UInt64
    public let nodeName: String
    public let capabilityId: String
    public let capabilityLabel: String
    public let capabilityTitle: String
    public let commandSummary: String
    public let status: Status
    public let durationMs: Int64?
    public let reasonCode: EdgeErrorCode?
    public let reasonTag: String?
    public let startedAtMs: Int64
    public let updatedAtMs: Int64

    public init(
        id: UInt64,
        nodeName: String,
        capabilityId: String,
        capabilityLabel: String,
        capabilityTitle: String,
        commandSummary: String? = nil,
        status: Status,
        durationMs: Int64? = nil,
        reasonCode: EdgeErrorCode? = nil,
        reasonTag: String? = nil,
        startedAtMs: Int64,
        updatedAtMs: Int64
    ) {
        self.id = id
        self.nodeName = nodeName
        self.capabilityId = capabilityId
        self.capabilityLabel = capabilityLabel
        self.capabilityTitle = capabilityTitle
        self.commandSummary = EdgeJobActivityEvent.sanitizeCommandSummary(commandSummary, capabilityId: capabilityId)
        self.status = status
        self.durationMs = durationMs.map { max(0, min($0, 3_600_000)) }
        self.reasonCode = reasonCode
        self.reasonTag = reasonTag
        self.startedAtMs = startedAtMs
        self.updatedAtMs = updatedAtMs
    }
}

/// Pure in-memory bounded ring log keeping the most recent 30 redacted Edge tool invocations (Plan C, `#8394`, `#8474`).
///
/// Invariants:
/// - **Zero disk persistence**: volatile in-memory state only; wiped on Mac switch, disable, lock, background, or teardown.
/// - **Bounded capacity**: retains at most `maxRecords` (default 30) newest-first entries and a bounded `terminalJobIds` ring set.
/// - **In-place lifecycle updates**: `.started` inserts a `.running` row; its terminal event updates that row in place without duplicating.
/// - **Order & duplicate safety**: late `.started` or duplicate terminal events for finalized jobs are ignored, including after manual `clear()`.
/// - **Strict redaction**: strips raw `jobId`, clamps `durationMs` (never fabricating `0ms` when absent), and allowlists capability, summary & error metadata.
public struct EdgeJobActivityLog: Sendable, Equatable {
    public static let defaultMaxRecords = 30
    private static let terminalJobCapacity = 256
    private static let activeJobCapacity = 256

    private struct ActiveJobMeta: Equatable, Sendable {
        let nodeName: String
        let capabilityId: String
        let capabilityLabel: String
        let capabilityTitle: String
        let commandSummary: String
        let startedAtMs: Int64
    }

    public let maxRecords: Int
    public private(set) var records: [EdgeJobActivityRecord] = []

    private var nextRecordId: UInt64 = 1
    /// Live in-flight jobs decoupled from the 30-row visible window so evicted running jobs still track completion & Clear suppression (#8425 ①).
    private var activeJobOrder: [String] = []
    private var activeJobMeta: [String: ActiveJobMeta] = [:]
    /// Mapping only for rows currently present inside `records`.
    private var visibleJobToRecordId: [String: UInt64] = [:]
    private var visibleRecordIdToJobId: [UInt64: String] = [:]
    private var terminalJobOrder: [String] = []
    private var terminalJobIds: Set<String> = []

    public init(maxRecords: Int = defaultMaxRecords) {
        self.maxRecords = max(1, maxRecords)
    }

    /// Ingests a redacted lifecycle event and returns the updated newest-first record list.
    @discardableResult
    public mutating func ingest(_ event: EdgeJobActivityEvent, nodeName: String?) -> [EdgeJobActivityRecord] {
        let safeNode = EdgeJobActivityEvent.sanitizeNodeName(nodeName)
        let safeCapId = EdgeJobActivityEvent.sanitizeCapabilityId(event.capabilityId)
        let safeCapLabel = EdgeJobActivityEvent.shortCapabilityLabel(event.capabilityId)
        let safeCapTitle = EdgeJobActivityEvent.capabilityTitle(event.capabilityId)
        let safeCmd = EdgeJobActivityEvent.sanitizeCommandSummary(event.commandSummary, capabilityId: safeCapId)
        let ts = max(0, event.timestampMs)

        switch event.phase {
        case .started:
            // Late `.started` for an already finalized/cleared job, or duplicate `.started` for an active job, is ignored.
            if terminalJobIds.contains(event.jobId) || activeJobMeta[event.jobId] != nil {
                return records
            }
            let meta = ActiveJobMeta(
                nodeName: safeNode,
                capabilityId: safeCapId,
                capabilityLabel: safeCapLabel,
                capabilityTitle: safeCapTitle,
                commandSummary: safeCmd,
                startedAtMs: ts
            )
            rememberActive(event.jobId, meta: meta)
            let recordId = allocateRecordId()
            let row = EdgeJobActivityRecord(
                id: recordId,
                nodeName: safeNode,
                capabilityId: safeCapId,
                capabilityLabel: safeCapLabel,
                capabilityTitle: safeCapTitle,
                commandSummary: safeCmd,
                status: .running,
                durationMs: nil,
                reasonCode: nil,
                reasonTag: nil,
                startedAtMs: ts,
                updatedAtMs: ts
            )
            records.insert(row, at: 0)
            visibleJobToRecordId[event.jobId] = recordId
            visibleRecordIdToJobId[recordId] = event.jobId
            trimToCapacity()
            return records

        case .succeeded, .blocked, .failed, .canceled:
            if terminalJobIds.contains(event.jobId) {
                return records
            }
            let trackedMeta = removeActive(event.jobId)
            let visibleId = visibleJobToRecordId.removeValue(forKey: event.jobId)
            if let visibleId {
                visibleRecordIdToJobId.removeValue(forKey: visibleId)
            }
            rememberTerminal(event.jobId)

            // Only allow startless terminal records for genuine pre-probe rejections (explicit flag, or direct
            // startless `.blocked` with `durationMs == nil` and a fixed `reasonCode`). Untracked normal completions
            // arriving after `reset()` (e.g., background->foreground late completion) are dropped (#8425 ②).
            let isDirectPreProbe = event.isPreProbeRejection
                || (event.phase == .blocked && event.durationMs == nil && event.reasonCode != nil)
            guard trackedMeta != nil || isDirectPreProbe else {
                return records
            }

            let status: EdgeJobActivityRecord.Status
            let reasonCode: EdgeErrorCode?
            let reasonTag: String?
            switch event.phase {
            case .succeeded:
                status = .succeeded
                reasonCode = nil
                reasonTag = nil
            case .blocked:
                status = .blocked
                reasonCode = event.reasonCode
                reasonTag = EdgeJobActivityEvent.shortReasonTag(event.reasonCode) ?? "策略拦截"
            case .failed:
                status = .failed
                reasonCode = event.reasonCode
                reasonTag = EdgeJobActivityEvent.shortReasonTag(event.reasonCode)
            case .canceled:
                status = .canceled
                reasonCode = nil
                reasonTag = nil
            case .started:
                return records
            }

            if let visibleId, let idx = records.firstIndex(where: { $0.id == visibleId }) {
                let prev = records[idx]
                let resolvedCapId = safeCapId == "edge" ? prev.capabilityId : safeCapId
                let resolvedCapLabel = safeCapId == "edge" ? prev.capabilityLabel : safeCapLabel
                let resolvedCapTitle = safeCapId == "edge" ? prev.capabilityTitle : safeCapTitle
                let resolvedCmd = EdgeJobActivityEvent.preferCommandSummary(
                    incoming: event.commandSummary,
                    existing: prev.commandSummary,
                    capabilityId: resolvedCapId
                )
                records[idx] = EdgeJobActivityRecord(
                    id: prev.id,
                    nodeName: prev.nodeName,
                    capabilityId: resolvedCapId,
                    capabilityLabel: resolvedCapLabel,
                    capabilityTitle: resolvedCapTitle,
                    commandSummary: resolvedCmd,
                    status: status,
                    durationMs: event.durationMs,
                    reasonCode: reasonCode,
                    reasonTag: reasonTag,
                    startedAtMs: prev.startedAtMs,
                    updatedAtMs: max(prev.startedAtMs, ts)
                )
            } else {
                let recordId = allocateRecordId()
                let resolvedNode = trackedMeta?.nodeName ?? safeNode
                let resolvedCapId = (safeCapId == "edge" ? trackedMeta?.capabilityId : nil) ?? safeCapId
                let resolvedCapLabel = (safeCapId == "edge" ? trackedMeta?.capabilityLabel : nil) ?? safeCapLabel
                let resolvedCapTitle = (safeCapId == "edge" ? trackedMeta?.capabilityTitle : nil) ?? safeCapTitle
                let resolvedCmd = EdgeJobActivityEvent.preferCommandSummary(
                    incoming: event.commandSummary,
                    existing: trackedMeta?.commandSummary,
                    capabilityId: resolvedCapId
                )
                let startedAt = trackedMeta?.startedAtMs ?? ts
                let row = EdgeJobActivityRecord(
                    id: recordId,
                    nodeName: resolvedNode,
                    capabilityId: resolvedCapId,
                    capabilityLabel: resolvedCapLabel,
                    capabilityTitle: resolvedCapTitle,
                    commandSummary: resolvedCmd,
                    status: status,
                    durationMs: event.durationMs,
                    reasonCode: reasonCode,
                    reasonTag: reasonTag,
                    startedAtMs: startedAt,
                    updatedAtMs: max(startedAt, ts)
                )
                records.insert(row, at: 0)
                trimToCapacity()
            }
            return records
        }
    }

    /// Manual user Clear ("清空"): empties visible records immediately and suppresses resurrection of ALL
    /// already-finished and currently in-flight jobs (including active jobs evicted past the 30-row window),
    /// while allowing brand-new jobs and new pre-probe rejections afterwards.
    public mutating func clear() {
        for jobId in activeJobOrder {
            rememberTerminal(jobId)
        }
        records.removeAll()
        activeJobOrder.removeAll()
        activeJobMeta.removeAll()
        visibleJobToRecordId.removeAll()
        visibleRecordIdToJobId.removeAll()
    }

    /// Hard wipe on Mac switch, Edge disable, pairingEpoch change, lock, background, or runtime teardown.
    public mutating func reset() {
        records.removeAll()
        activeJobOrder.removeAll()
        activeJobMeta.removeAll()
        visibleJobToRecordId.removeAll()
        visibleRecordIdToJobId.removeAll()
        terminalJobOrder.removeAll()
        terminalJobIds.removeAll()
    }

    private mutating func allocateRecordId() -> UInt64 {
        let id = nextRecordId
        nextRecordId &+= 1
        if nextRecordId == 0 { nextRecordId = 1 }
        return id
    }

    private mutating func trimToCapacity() {
        while records.count > maxRecords {
            let evicted = records.removeLast()
            if let jobId = visibleRecordIdToJobId.removeValue(forKey: evicted.id) {
                visibleJobToRecordId.removeValue(forKey: jobId)
            }
        }
    }

    private mutating func rememberActive(_ jobId: String, meta: ActiveJobMeta) {
        activeJobMeta[jobId] = meta
        activeJobOrder.append(jobId)
        if activeJobOrder.count > Self.activeJobCapacity {
            let evicted = activeJobOrder.removeFirst()
            activeJobMeta.removeValue(forKey: evicted)
        }
    }

    private mutating func removeActive(_ jobId: String) -> ActiveJobMeta? {
        guard let meta = activeJobMeta.removeValue(forKey: jobId) else { return nil }
        activeJobOrder.removeAll { $0 == jobId }
        return meta
    }

    private mutating func rememberTerminal(_ jobId: String) {
        guard terminalJobIds.insert(jobId).inserted else { return }
        terminalJobOrder.append(jobId)
        if terminalJobOrder.count > Self.terminalJobCapacity {
            let evicted = terminalJobOrder.removeFirst()
            terminalJobIds.remove(evicted)
        }
    }
}
