import Foundation

/// Semantic tone for a Simple View turn error notice (`#5617`): `.failed` (red) or `.waiting` (amber, for rate limit / overloaded).
public enum RecordErrorTone: String, Equatable, Hashable, Sendable {
    case failed
    case waiting
}

/// High-level category for a Simple View turn error (`#5617`).
public enum RecordErrorCategory: String, Equatable, Hashable, Sendable {
    case auth
    case contextLimit
    case rateLimit
    case network
    case generic
}

/// Structured classification of a `RecordItem.kind == .note` turn error (`#5617`).
public struct RecordErrorInfo: Equatable, Hashable, Sendable {
    public let category: RecordErrorCategory
    public let tone: RecordErrorTone
    public let title: String
    public let summary: String
    public let code: String?
    public let resetHint: String?
    /// Verbatim trimmed raw note text kept intact for `Details` & `Copy`.
    public let raw: String
    public let retryable: Bool

    public init(
        category: RecordErrorCategory,
        tone: RecordErrorTone,
        title: String,
        summary: String,
        code: String? = nil,
        resetHint: String? = nil,
        raw: String,
        retryable: Bool
    ) {
        self.category = category
        self.tone = tone
        self.title = title
        self.summary = summary
        self.code = code
        self.resetHint = resetHint
        self.raw = raw
        self.retryable = retryable
    }
}

/// Non-error lifecycle note kind (`Compacted · ...`, `Interrupted`, or generic notice).
public enum RecordLifecycleKind: String, Equatable, Hashable, Sendable {
    case compacted
    case interrupted
    case notice
}

/// Classified presentation of a `RecordItem.kind == .note` item (`#5617`).
public enum RecordNoteDisplay: Equatable, Hashable, Sendable {
    case error(RecordErrorInfo)
    case lifecycle(kind: RecordLifecycleKind, text: String)

    public var isError: Bool {
        if case .error = self { return true }
        return false
    }
}

/// Pure, cross-platform aligned classifier for Simple View `.note` items (`#5617`).
public enum RecordErrorClassifier {
    private static let errorPrefixRegex = try! NSRegularExpression(pattern: #"^(?:API\s+)?Error\s*:\s*"#, options: [.caseInsensitive])
    private static let statusCodeRegex = try! NSRegularExpression(pattern: #"(?<![0-9A-Za-z])(400|401|402|403|404|408|413|422|429|500|502|503|504|529)(?![0-9A-Za-z])"#)
    private static let resetHintRegex = try! NSRegularExpression(pattern: #"(?:resets?\s+in|try\s+again\s+in)\s+([0-9]+[smhd](?:\s*[0-9]+[smhd])?)"#, options: [.caseInsensitive])
    private static let authRegex = try! NSRegularExpression(pattern: #"invalid_api_key|invalid x-api-key|unauthorized|unauthenticated|expired token|authentication|permission_denied"#, options: [.caseInsensitive])
    private static let contextRegex = try! NSRegularExpression(pattern: #"context_length_exceeded|maximum context|prompt is too long|token limit|too many tokens|context window|request too large"#, options: [.caseInsensitive])
    private static let rateLimitRegex = try! NSRegularExpression(pattern: #"rate[\s_-]?limit|resource_exhausted|quota|too many requests|overloaded"#, options: [.caseInsensitive])
    private static let overloadedRegex = try! NSRegularExpression(pattern: #"overloaded"#, options: [.caseInsensitive])
    private static let networkRegex = try! NSRegularExpression(pattern: #"bad gateway|service unavailable|gateway timeout|upstream|econnreset|etimedout|fetch failed|socket hang up|connection termination|tls handshake|dial tcp|(?<![a-z])eof(?![a-z])|unavailable"#, options: [.caseInsensitive])
    private static let badGatewayRegex = try! NSRegularExpression(pattern: #"bad gateway"#, options: [.caseInsensitive])
    private static let timeoutRegex = try! NSRegularExpression(pattern: #"timeout|etimedout"#, options: [.caseInsensitive])
    private static let serviceUnavailableRegex = try! NSRegularExpression(pattern: #"service unavailable"#, options: [.caseInsensitive])
    private static let rpcNoiseRegex = try! NSRegularExpression(pattern: #"^rpc error:\s*code\s*=\s*\w+\s*desc\s*=\s*"#, options: [.caseInsensitive])

    /// Classifies a `RecordItem` (intended for `item.kind == .note`).
    public static func classify(_ item: RecordItem) -> RecordNoteDisplay {
        classify(item.text)
    }

    /// Classifies raw note text into either a structured turn error or a quiet lifecycle note.
    public static func classify(_ text: String) -> RecordNoteDisplay {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prefixMatch = firstMatch(errorPrefixRegex, in: raw),
              let prefixRange = Range(prefixMatch.range, in: raw)
        else {
            if raw.hasPrefix("Compacted") {
                return .lifecycle(kind: .compacted, text: raw)
            }
            if raw == "Interrupted" {
                return .lifecycle(kind: .interrupted, text: raw)
            }
            return .lifecycle(kind: .notice, text: raw)
        }

        let body = String(raw[prefixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let code = firstCapture(statusCodeRegex, in: body)
        let resetHint = firstCapture(resetHintRegex, in: body).map { dur in
            let normalized = dur.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return "Resets in \(normalized)"
        }

        // 1. Auth
        if code == "401" || code == "403" || matches(authRegex, in: body) {
            return .error(RecordErrorInfo(
                category: .auth,
                tone: .failed,
                title: "Authentication Failed",
                summary: "API key or session credentials were rejected. Check your Profile or sign in again in Raw Terminal.",
                code: code,
                resetHint: nil,
                raw: raw,
                retryable: false
            ))
        }

        // 2. Context Limit
        if code == "413" || matches(contextRegex, in: body) {
            return .error(RecordErrorInfo(
                category: .contextLimit,
                tone: .failed,
                title: "Context Limit",
                summary: "Prompt exceeded the model's context window. Send /compact or start a new session.",
                code: code,
                resetHint: nil,
                raw: raw,
                retryable: false
            ))
        }

        // 3. Rate Limit / Overloaded
        if code == "429" || code == "529" || matches(rateLimitRegex, in: body) {
            let overloaded = code == "529" || matches(overloadedRegex, in: body)
            let summary: String
            if let resetHint {
                summary = "Quota temporarily exhausted. \(resetHint) or switch model."
            } else if overloaded {
                summary = "Model service is temporarily overloaded. Retry in a moment or switch model."
            } else {
                summary = "Quota temporarily exhausted. Wait a moment or switch model."
            }
            return .error(RecordErrorInfo(
                category: .rateLimit,
                tone: .waiting,
                title: overloaded ? "Model Overloaded" : "Rate Limit",
                summary: summary,
                code: code,
                resetHint: resetHint,
                raw: raw,
                retryable: true
            ))
        }

        // 4. Gateway / Network
        if ["502", "503", "504", "408"].contains(code ?? "") || matches(networkRegex, in: body) {
            let title: String
            if code == "502" || matches(badGatewayRegex, in: body) {
                title = "Bad Gateway"
            } else if code == "504" || code == "408" || matches(timeoutRegex, in: body) {
                title = "Gateway Timeout"
            } else if code == "503" || matches(serviceUnavailableRegex, in: body) {
                title = "Service Unavailable"
            } else {
                title = "Connection Error"
            }
            return .error(RecordErrorInfo(
                category: .network,
                tone: .failed,
                title: title,
                summary: "Upstream model server dropped the connection. Usually temporary.",
                code: code,
                resetHint: nil,
                raw: raw,
                retryable: true
            ))
        }

        // 5. Generic Turn Error
        let firstLine = body
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        var cleaned = firstLine
        if let noise = firstMatch(rpcNoiseRegex, in: cleaned), let range = Range(noise.range, in: cleaned) {
            cleaned = String(cleaned[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        let summary: String
        if cleaned.isEmpty || cleaned == "这一轮出错结束" {
            summary = "The turn ended with an unexpected error."
        } else if cleaned.count > 140 {
            summary = String(cleaned.prefix(139)).trimmingCharacters(in: .whitespaces) + "…"
        } else {
            summary = cleaned
        }
        return .error(RecordErrorInfo(
            category: .generic,
            tone: .failed,
            title: "Turn Failed",
            summary: summary,
            code: code,
            resetHint: nil,
            raw: raw,
            retryable: true
        ))
    }

    /// Returns the `id` of the latest unrecovered turn error in `items`, or `nil` if the user already sent a follow-up
    /// or the agent produced `.answer`/`.work` after the last error.
    public static func latestUnrecoveredErrorId(in items: [RecordItem]) -> String? {
        let lastProgressIdx = items.lastIndex { $0.kind == .user || $0.kind == .answer || $0.kind == .work } ?? -1
        guard lastProgressIdx + 1 < items.count else { return nil }
        for idx in stride(from: items.count - 1, through: lastProgressIdx + 1, by: -1) {
            let item = items[idx]
            if item.kind == .note, classify(item).isError {
                return item.id
            }
        }
        return nil
    }

    /// Timestamp guard (`#5617` §1.3): only modern epoch timestamps (`> 1_000_000_000_000` ms, post-2001) render a
    /// relative timestamp, avoiding bogus `"56y ago"` strings for `0` or missing timestamps.
    public static func validTimestamp(ms: Int64) -> Date? {
        guard ms > 1_000_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    // MARK: - Regex Helpers

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: nsRange)
    }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        firstMatch(regex, in: text) != nil
    }

    private static func firstCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        guard let match = firstMatch(regex, in: text),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
