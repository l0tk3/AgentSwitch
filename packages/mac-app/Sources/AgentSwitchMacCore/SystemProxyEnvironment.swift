import CFNetwork
import Foundation

/// Reads macOS system proxy settings (`CFNetworkCopySystemProxySettings`) and formats standard proxy environment
/// variables (`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY` + lowercase twins) for vendor CLI installer and
/// updater subprocesses (`#5860`, `#5862`). Kept out of `ChildEnvironment.base` so the supervised daemon and user
/// terminals are never polluted.
public enum SystemProxyEnvironment {
    /// Reads the current macOS system proxy settings and returns proxy env vars (empty when no proxy is enabled).
    public static func current() -> [String: String] {
        guard let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
            return [:]
        }
        return variables(from: raw)
    }

    /// Merges the current macOS system proxy variables into `base` (leaving `base` unchanged when no proxy is active).
    public static func merging(into base: [String: String], settings: [String: Any]? = nil) -> [String: String] {
        let proxy = settings.map(variables(from:)) ?? current()
        guard !proxy.isEmpty else { return base }
        return base.merging(proxy) { _, new in new }
    }

    /// Pure mapping from a `CFNetworkCopySystemProxySettings` dictionary to subprocess proxy environment variables.
    public static func variables(from settings: [String: Any]) -> [String: String] {
        var env: [String: String] = [:]

        if let http = endpoint(in: settings,
                               enableKey: kCFNetworkProxiesHTTPEnable as String,
                               hostKey: kCFNetworkProxiesHTTPProxy as String,
                               portKey: kCFNetworkProxiesHTTPPort as String,
                               scheme: "http") {
            env["HTTP_PROXY"] = http
            env["http_proxy"] = http
        }

        if let https = endpoint(in: settings,
                                enableKey: kCFNetworkProxiesHTTPSEnable as String,
                                hostKey: kCFNetworkProxiesHTTPSProxy as String,
                                portKey: kCFNetworkProxiesHTTPSPort as String,
                                scheme: "http") {
            env["HTTPS_PROXY"] = https
            env["https_proxy"] = https
        }

        if let socks = endpoint(in: settings,
                                enableKey: kCFNetworkProxiesSOCKSEnable as String,
                                hostKey: kCFNetworkProxiesSOCKSProxy as String,
                                portKey: kCFNetworkProxiesSOCKSPort as String,
                                scheme: "socks5") {
            env["ALL_PROXY"] = socks
            env["all_proxy"] = socks
        }

        guard !env.isEmpty else { return [:] }

        let bypass = noProxyList(from: settings[kCFNetworkProxiesExceptionsList as String] as? [String] ?? [])
        env["NO_PROXY"] = bypass
        env["no_proxy"] = bypass
        return env
    }

    private static func endpoint(in settings: [String: Any], enableKey: String, hostKey: String, portKey: String, scheme: String) -> String? {
        guard isEnabled(settings[enableKey]) else { return nil }
        guard let rawHost = settings[hostKey] as? String,
              let host = sanitizedHost(rawHost),
              let port = validPort(settings[portKey]) else { return nil }
        return "\(scheme)://\(host):\(port)"
    }

    private static func isEnabled(_ value: Any?) -> Bool {
        switch value {
        case let flag as Bool: return flag
        case let number as NSNumber: return number.intValue != 0
        default: return false
        }
    }

    private static func validPort(_ value: Any?) -> Int? {
        let port: Int?
        switch value {
        case let int as Int: port = int
        case let number as NSNumber: port = number.intValue
        case let text as String: port = Int(text.trimmingCharacters(in: .whitespaces))
        default: port = nil
        }
        guard let port, (1...65535).contains(port) else { return nil }
        return port
    }

    private static func sanitizedHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:[]")
        guard trimmed.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        if trimmed.contains("[") || trimmed.contains("]") {
            guard trimmed.hasPrefix("["), trimmed.hasSuffix("]"), trimmed.contains(":") else { return nil }
            return trimmed
        }
        if trimmed.contains(":") {
            return "[\(trimmed)]"
        }
        return trimmed
    }

    private static func noProxyList(from exceptions: [String]) -> String {
        var result: [String] = ["127.0.0.1", "localhost"]
        var seen: Set<String> = Set(result)
        for entry in exceptions {
            let cleaned = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, !cleaned.contains(where: { $0.isWhitespace || $0 == "," }) else { continue }
            let key = cleaned.lowercased()
            if seen.insert(key).inserted {
                result.append(cleaned)
            }
        }
        return result.joined(separator: ",")
    }
}
