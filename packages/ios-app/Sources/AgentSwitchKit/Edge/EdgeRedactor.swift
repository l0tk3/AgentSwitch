import Foundation

/// Execution-side fail-closed redactor & schema projector (§2.4, mirrors `packages/daemon/src/edge/redact.ts`).
///
/// - Derives multi-encoding rules (raw, percent-encoded, form-encoded, hex, Base64 std/nopad/url + shifted alignment cores,
///   `account:password`, Base64 token decode scan, and 4-char value fragments) ONLY from the current job's injected secret.
/// - Single-pass span collection + overlap merge on the original string (never re-scans generated `[REDACTED:...]` placeholders).
/// - Unified code-point case folding (`lowercase` + Greek final sigma `ς` → `σ`) preserving exact original offsets.
/// - Rejects non-identity `Content-Encoding`, invalid UTF-8 bytes, or oversize payloads fail-closed with `.edgeWithheld`.
public struct EdgeInjectedSecret: Sendable, Equatable {
    public let label: String
    public let value: String
    public let account: String?

    public init(label: String, value: String, account: String? = nil) {
        self.label = label
        self.value = value
        self.account = account
    }
}

public enum EdgeRedactOutcome<T: Sendable>: Sendable {
    case ok(T, redactedCount: Int)
    case withheld(EdgeErrorCode)
}

public struct EdgeRedactor: Sendable {
    private struct LiteralRule: Sendable {
        let needleFolded: [Character]
        let replacement: String
    }

    private struct Span: Sendable {
        let start: Int
        let end: Int
        let replacement: String
    }

    private static let minFragmentLen = 4
    private static let base64TokenRegex = try! NSRegularExpression(pattern: "[A-Za-z0-9+/_-]{8,}={0,2}")

    private let valueLiterals: [LiteralRule]
    private let keyLiterals: [LiteralRule]
    private let rawFoldedSecrets: [(folded: String, replacement: String)]
    private let maxBytes: Int
    public let hasInjectedSecrets: Bool

    public init(
        secrets: [EdgeInjectedSecret] = [],
        extraWords: [(word: String, replacement: String)] = [],
        maxBytes: Int = EdgeConstants.maxResultBytes
    ) {
        self.hasInjectedSecrets = secrets.contains { !$0.value.isEmpty }
        self.maxBytes = min(max(1, maxBytes), EdgeConstants.hardRedactCapBytes)

        var wholeMap: [String: String] = [:]
        var fragMap: [String: String] = [:]
        var rawList: [(String, String)] = []

        func addWhole(_ needle: String, _ replacement: String) {
            guard !needle.isEmpty else { return }
            let folded = Self.foldString(needle)
            if wholeMap[folded] == nil { wholeMap[folded] = replacement }
        }

        for s in secrets where !s.value.isEmpty {
            let tag = "[REDACTED:\(s.label)]"
            let foldedVal = Self.foldString(s.value)
            rawList.append((foldedVal, tag))
            addWhole(s.value, tag)

            // Percent-encoded and form-encoded variants
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
            if let pct = s.value.addingPercentEncoding(withAllowedCharacters: allowed), pct != s.value {
                addWhole(pct, tag)
                let form = pct.replacingOccurrences(of: "%20", with: "+")
                if form != pct && form != s.value { addWhole(form, tag) }
            }

            // Hex variant
            let rawBytes = Data(s.value.utf8)
            let hex = rawBytes.map { String(format: "%02x", $0) }.joined()
            if hex.count >= 6 { addWhole(hex, tag) }

            // Base64 standard, unpadded, url-safe, and shifted alignment cores (value & account:value)
            var b64Inputs = [s.value]
            if let account = s.account, !account.isEmpty {
                b64Inputs.append("\(account):\(s.value)")
            }
            for raw in b64Inputs {
                let std = Data(raw.utf8).base64EncodedString()
                let nopad = std.replacingOccurrences(of: "=", with: "")
                let url = nopad.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                addWhole(std, tag)
                addWhole(nopad, tag)
                addWhole(url, tag)
                if raw.utf8.count >= 6 {
                    for prefix in ["A", "AA"] {
                        let shifted = Data((prefix + raw).utf8).base64EncodedString()
                        if shifted.count > 8 {
                            let start = shifted.index(shifted.startIndex, offsetBy: 4)
                            let end = shifted.index(shifted.endIndex, offsetBy: -4)
                            let core = String(shifted[start..<end])
                            if core.count >= 6 {
                                addWhole(core, tag)
                                addWhole(core.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_"), tag)
                            }
                        }
                    }
                }
            }

            // 4-char fragments for value redaction (NOT added to keyLiterals to preserve JSON key structure)
            let chars = Array(foldedVal)
            if chars.count >= 6 {
                for i in 0...(chars.count - Self.minFragmentLen) {
                    let frag = String(chars[i..<(i + Self.minFragmentLen)])
                    if wholeMap[frag] == nil && fragMap[frag] == nil {
                        fragMap[frag] = tag
                    }
                }
            }
        }

        for item in extraWords where !item.word.isEmpty {
            addWhole(item.word, item.replacement)
        }

        var allMap = wholeMap
        for (k, v) in fragMap where allMap[k] == nil {
            allMap[k] = v
        }

        self.rawFoldedSecrets = rawList
        self.keyLiterals = wholeMap
            .sorted { $0.key.count > $1.key.count }
            .map { LiteralRule(needleFolded: Array($0.key), replacement: $0.value) }
        self.valueLiterals = allMap
            .sorted { $0.key.count > $1.key.count }
            .map { LiteralRule(needleFolded: Array($0.key), replacement: $0.value) }
    }

    /// Strict UTF-8 decoding + non-identity `Content-Encoding`, non-text `Content-Type`, and unconditional NUL byte fail-closed rejection (aligned with Daemon `redact.ts:294-322`, #6735 B3).
    public func redactBodyBytes(_ data: Data, contentEncoding: String?, contentType: String? = nil) -> EdgeRedactOutcome<String> {
        if let ce = contentEncoding?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !ce.isEmpty, ce != "identity" {
            return .withheld(.edgeWithheld)
        }
        guard data.count <= maxBytes else {
            return .withheld(.edgeWithheld)
        }
        let ct = (contentType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isInspectableText =
            ct.isEmpty ||
            ct.hasPrefix("text/") ||
            ct.contains("json") ||
            ct.contains("xml") ||
            ct.contains("yaml") ||
            ct.contains("javascript") ||
            ct.contains("x-www-form-urlencoded")
        if !isInspectableText || data.contains(0) {
            return .withheld(.edgeWithheld)
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            // Non-UTF-8 / binary payload fail-closed -> withheld
            return .withheld(.edgeWithheld)
        }
        return redactText(text)
    }

    public func redactText(_ input: String) -> EdgeRedactOutcome<String> {
        redactWithRules(input, rules: valueLiterals)
    }

    public func redactKey(_ input: String) -> EdgeRedactOutcome<String> {
        redactWithRules(input, rules: keyLiterals)
    }

    public func redactJSON(_ value: EdgeJSONValue) -> EdgeRedactOutcome<EdgeJSONValue> {
        switch value {
        case .null, .bool, .int, .double:
            return .ok(value, redactedCount: 0)
        case .string(let s):
            switch redactText(s) {
            case .ok(let out, let n): return .ok(.string(out), redactedCount: n)
            case .withheld(let code): return .withheld(code)
            }
        case .array(let arr):
            var result: [EdgeJSONValue] = []
            var total = 0
            result.reserveCapacity(arr.count)
            for item in arr {
                switch redactJSON(item) {
                case .ok(let out, let n):
                    result.append(out)
                    total += n
                case .withheld(let code):
                    return .withheld(code)
                }
            }
            return .ok(.array(result), redactedCount: total)
        case .object(let dict):
            var result: [String: EdgeJSONValue] = [:]
            var total = 0
            for (k, v) in dict {
                let cleanKey: String
                switch redactWithRules(k, rules: keyLiterals) {
                case .ok(let rk, let kn):
                    cleanKey = rk
                    total += kn
                case .withheld(let code):
                    return .withheld(code)
                }
                switch redactJSON(v) {
                case .ok(let rv, let vn):
                    // Fail-closed on key collision after redaction (#6735 B3)
                    if result[cleanKey] != nil {
                        return .withheld(.edgeWithheld)
                    }
                    result[cleanKey] = rv
                    total += vn
                case .withheld(let code):
                    return .withheld(code)
                }
            }
            return .ok(.object(result), redactedCount: total)
        }
    }

    // MARK: - Core single-pass span engine

    private static func foldScalar(_ scalar: UnicodeScalar) -> String {
        let lower = String(scalar).lowercased()
        return lower.replacingOccurrences(of: "ς", with: "σ")
    }

    private static func foldString(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            out += foldScalar(scalar)
        }
        return out
    }

    private static func foldForMatch(_ s: String) -> (folded: [Character], mapStart: [Int], mapEnd: [Int], scalars: [UnicodeScalar]) {
        let scalars = Array(s.unicodeScalars)
        var folded: [Character] = []
        var mapStart: [Int] = []
        var mapEnd: [Int] = []
        folded.reserveCapacity(scalars.count)
        mapStart.reserveCapacity(scalars.count)
        mapEnd.reserveCapacity(scalars.count)

        for (idx, sc) in scalars.enumerated() {
            let f = foldScalar(sc)
            for ch in f {
                folded.append(ch)
                mapStart.append(idx)
                mapEnd.append(idx + 1)
            }
        }
        return (folded, mapStart, mapEnd, scalars)
    }

    private func redactWithRules(_ input: String, rules: [LiteralRule]) -> EdgeRedactOutcome<String> {
        guard input.utf8.count <= maxBytes else { return .withheld(.edgeWithheld) }
        if input.isEmpty { return .ok("", redactedCount: 0) }

        let (folded, mapStart, mapEnd, scalars) = Self.foldForMatch(input)
        var spans: [Span] = []

        // 1) Base64 token decode scan when secrets are injected
        if !rawFoldedSecrets.isEmpty {
            let ns = input as NSString
            let matches = Self.base64TokenRegex.matches(in: input, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                guard let swiftRange = Range(m.range, in: input) else { continue }
                let token = String(input[swiftRange])
                if let decoded = Self.tryDecodeBase64(token) {
                    let decFolded = Self.foldString(decoded)
                    for sec in rawFoldedSecrets where decFolded.contains(sec.folded) {
                        let startScalar = input[..<swiftRange.lowerBound].unicodeScalars.count
                        let endScalar = input[..<swiftRange.upperBound].unicodeScalars.count
                        spans.append(Span(start: startScalar, end: endScalar, replacement: sec.replacement))
                        break
                    }
                }
            }
        }

        // 2) Case-folded literal matches mapped back to exact original scalar indices
        if !rules.isEmpty && !folded.isEmpty {
            for rule in rules {
                let needle = rule.needleFolded
                let nLen = needle.count
                guard nLen > 0, nLen <= folded.count else { continue }
                var i = 0
                let limit = folded.count - nLen
                while i <= limit {
                    var matched = true
                    for j in 0..<nLen {
                        if folded[i + j] != needle[j] {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        let origStart = mapStart[i]
                        let origEnd = mapEnd[i + nLen - 1]
                        if origStart <= origEnd && origEnd <= scalars.count {
                            spans.append(Span(start: origStart, end: origEnd, replacement: rule.replacement))
                        }
                        i += nLen
                    } else {
                        i += 1
                    }
                }
            }
        }

        if spans.isEmpty {
            return .ok(input, redactedCount: 0)
        }

        // Sort by start ascending, then longer span first; merge overlaps in a single pass
        spans.sort { a, b in
            if a.start != b.start { return a.start < b.start }
            return a.end > b.end
        }

        var merged: [Span] = []
        for sp in spans {
            if let last = merged.last, sp.start < last.end {
                if sp.end > last.end {
                    merged[merged.count - 1] = Span(start: last.start, end: sp.end, replacement: last.replacement)
                }
            } else {
                merged.append(sp)
            }
        }

        var out = ""
        out.reserveCapacity(input.count)
        var cursor = 0
        for sp in merged {
            if sp.start > cursor {
                for idx in cursor..<sp.start {
                    out.unicodeScalars.append(scalars[idx])
                }
            }
            out += sp.replacement
            cursor = sp.end
        }
        if cursor < scalars.count {
            for idx in cursor..<scalars.count {
                out.unicodeScalars.append(scalars[idx])
            }
        }
        guard out.utf8.count <= maxBytes else { return .withheld(.edgeWithheld) }
        return .ok(out, redactedCount: merged.count)
    }

    private static func tryDecodeBase64(_ token: String) -> String? {
        var norm = token.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = norm.count % 4
        if rem != 0 { norm += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: norm), !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Projects and scrubs HTTP response headers for `mobile.net.http`, dropping sensitive auth/cookie headers unconditionally.
public enum EdgeHeaderProjector {
    private static let droppedHeaders: Set<String> = [
        "set-cookie", "authorization", "proxy-authorization", "www-authenticate", "proxy-authenticate", "cookie",
    ]

    public static func project(_ rawHeaders: [String: String], redactor: EdgeRedactor) -> EdgeRedactOutcome<[String: EdgeJSONValue]> {
        var out: [String: EdgeJSONValue] = [:]
        var count = 0
        for (k, v) in rawHeaders {
            let lower = k.lowercased()
            if droppedHeaders.contains(lower) { continue }
            // Drop any header whose name itself contains an injected secret (aligned with Daemon `redact.ts:330`, #6735 B3)
            switch redactor.redactKey(lower) {
            case .ok(_, let kn):
                if kn > 0 {
                    count += kn
                    continue
                }
            case .withheld(let code):
                return .withheld(code)
            }
            switch redactor.redactText(v) {
            case .ok(let clean, let n):
                if out[lower] != nil {
                    return .withheld(.edgeWithheld)
                }
                out[lower] = .string(clean)
                count += n
            case .withheld(let code):
                return .withheld(code)
            }
        }
        return .ok(out, redactedCount: count)
    }
}
