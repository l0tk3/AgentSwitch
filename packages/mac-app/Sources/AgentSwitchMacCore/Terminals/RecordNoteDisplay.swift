import Foundation

/// Semantic classification for Simple View `.note` items (`#5617`): separates structured agent turn errors
/// (`Error: ...` / `API Error: ...`) from quiet session lifecycle notes (`Compacted · ...`, `Interrupted`,
/// screen notices) without altering the daemon wire format.
public enum RecordNoteDisplay: Equatable, Sendable {
    public enum ErrorCategory: Equatable, Sendable {
        case auth
        case contextLimit
        case rateLimit
        case network
        case generic
    }

    public enum ErrorTone: Equatable, Sendable {
        case failed
        case waiting
    }

    public enum LifecycleKind: Equatable, Sendable {
        case compacted
        case interrupted
        case notice
    }

    public struct TurnError: Equatable, Sendable {
        public let category: ErrorCategory
        public let tone: ErrorTone
        public let title: String
        public let summary: String
        public let statusCode: String?
        public let resetHint: String?
        public let retryable: Bool
        public let raw: String

        public init(
            category: ErrorCategory,
            tone: ErrorTone,
            title: String,
            summary: String,
            statusCode: String? = nil,
            resetHint: String? = nil,
            retryable: Bool,
            raw: String
        ) {
            self.category = category
            self.tone = tone
            self.title = title
            self.summary = summary
            self.statusCode = statusCode
            self.resetHint = resetHint
            self.retryable = retryable
            self.raw = raw
        }
    }

    case error(TurnError)
    case lifecycle(kind: LifecycleKind, text: String)

    // MARK: - Compiled patterns

    private static let errorPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:API\s+)?Error\s*:\s*"#,
        options: [.caseInsensitive]
    )

    private static let statusCodeRegex = try! NSRegularExpression(
        pattern: #"(?<![0-9A-Za-z])(400|401|402|403|404|408|413|422|429|500|502|503|504|529)(?![0-9A-Za-z])"#
    )

    private static let resetHintRegex = try! NSRegularExpression(
        pattern: #"(?:resets?\s+in|try\s+again\s+in)\s+([0-9]+[smhd](?:\s*[0-9]+[smhd])?)"#,
        options: [.caseInsensitive]
    )

    private static let authRegex = try! NSRegularExpression(
        pattern: #"invalid_api_key|invalid x-api-key|unauthorized|unauthenticated|expired token|authentication|permission_denied"#,
        options: [.caseInsensitive]
    )

    private static let contextLimitRegex = try! NSRegularExpression(
        pattern: #"context_length_exceeded|maximum context|prompt is too long|token limit|too many tokens|context window|request too large"#,
        options: [.caseInsensitive]
    )

    private static let rateLimitRegex = try! NSRegularExpression(
        pattern: #"rate[\s_-]?limit|resource_exhausted|quota|too many requests|overloaded"#,
        options: [.caseInsensitive]
    )

    private static let overloadedRegex = try! NSRegularExpression(
        pattern: #"overloaded"#,
        options: [.caseInsensitive]
    )

    private static let networkRegex = try! NSRegularExpression(
        pattern: #"bad gateway|service unavailable|gateway timeout|upstream|econnreset|etimedout|fetch failed|socket hang up|connection termination|tls handshake|dial tcp|(?<![a-z])eof(?![a-z])|unavailable"#,
        options: [.caseInsensitive]
    )

    private static let badGatewayRegex = try! NSRegularExpression(
        pattern: #"bad gateway"#,
        options: [.caseInsensitive]
    )

    private static let timeoutRegex = try! NSRegularExpression(
        pattern: #"timeout|etimedout"#,
        options: [.caseInsensitive]
    )

    private static let serviceUnavailableRegex = try! NSRegularExpression(
        pattern: #"service unavailable"#,
        options: [.caseInsensitive]
    )

    private static let rpcNoisePrefixRegex = try! NSRegularExpression(
        pattern: #"^rpc\s+error\s*:\s*code\s*=\s*\w+\s+desc\s*=\s*"#,
        options: [.caseInsensitive]
    )

    // MARK: - Classification

    /// Classifies a `.note` item's text into either a structured `TurnError` or a quiet `LifecycleKind` notice.
    public static func classify(_ text: String) -> RecordNoteDisplay {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullRange = NSRange(raw.startIndex..., in: raw)

        guard let prefixMatch = errorPrefixRegex.firstMatch(in: raw, range: fullRange),
              let prefixRange = Range(prefixMatch.range, in: raw) else {
            let kind: LifecycleKind
            if raw.hasPrefix("Compacted") {
                kind = .compacted
            } else if raw == "Interrupted" {
                kind = .interrupted
            } else {
                kind = .notice
            }
            return .lifecycle(kind: kind, text: raw)
        }

        let body = String(raw[prefixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let statusCode = firstCapture(in: body, regex: statusCodeRegex)
        let resetDuration = firstCapture(in: body, regex: resetHintRegex)
        let resetHint = resetDuration.map { "Resets in \($0)" }

        // 1. Auth
        if statusCode == "401" || statusCode == "403" || matches(body, regex: authRegex) {
            return .error(TurnError(
                category: .auth,
                tone: .failed,
                title: "Authentication Failed",
                summary: "API key or session credentials were rejected. Check your Profile or sign in again in Raw Terminal.",
                statusCode: statusCode,
                resetHint: nil,
                retryable: false,
                raw: raw
            ))
        }

        // 2. Context Limit
        if statusCode == "413" || matches(body, regex: contextLimitRegex) {
            return .error(TurnError(
                category: .contextLimit,
                tone: .failed,
                title: "Context Limit",
                summary: "Prompt exceeded the model's context window. Send /compact or start a new session.",
                statusCode: statusCode,
                resetHint: nil,
                retryable: false,
                raw: raw
            ))
        }

        // 3. Rate Limit / Overloaded
        if statusCode == "429" || statusCode == "529" || matches(body, regex: rateLimitRegex) {
            let isOverloaded = statusCode == "529" || matches(body, regex: overloadedRegex)
            let title = isOverloaded ? "Model Overloaded" : "Rate Limit"
            let summary: String
            if let resetHint {
                summary = "Quota temporarily exhausted. \(resetHint) or switch model."
            } else if isOverloaded {
                summary = "Model service is temporarily overloaded. Retry in a moment or switch model."
            } else {
                summary = "Quota temporarily exhausted. Wait a moment or switch model."
            }
            return .error(TurnError(
                category: .rateLimit,
                tone: .waiting,
                title: title,
                summary: summary,
                statusCode: statusCode,
                resetHint: resetHint,
                retryable: true,
                raw: raw
            ))
        }

        // 4. Gateway / Network
        if statusCode == "502" || statusCode == "503" || statusCode == "504" || statusCode == "408"
            || matches(body, regex: networkRegex) {
            let title: String
            if statusCode == "502" || matches(body, regex: badGatewayRegex) {
                title = "Bad Gateway"
            } else if statusCode == "504" || statusCode == "408" || matches(body, regex: timeoutRegex) {
                title = "Gateway Timeout"
            } else if statusCode == "503" || matches(body, regex: serviceUnavailableRegex) {
                title = "Service Unavailable"
            } else {
                title = "Connection Error"
            }
            return .error(TurnError(
                category: .network,
                tone: .failed,
                title: title,
                summary: "Upstream model server dropped the connection. Usually temporary.",
                statusCode: statusCode,
                resetHint: nil,
                retryable: true,
                raw: raw
            ))
        }

        // 5. Generic Turn Error
        return .error(TurnError(
            category: .generic,
            tone: .failed,
            title: "Turn Failed",
            summary: genericSummary(from: body),
            statusCode: statusCode,
            resetHint: nil,
            retryable: true,
            raw: raw
        ))
    }

    /// Convenience classification for a `RecordItem` (non-`.note` items return `nil`).
    public static func classify(_ item: RecordItem) -> RecordNoteDisplay? {
        guard item.kind == .note else { return nil }
        return classify(item.text)
    }

    // MARK: - Recovery / Historical Detection

    /// Returns the `id` of the latest trailing turn error that has NOT been superseded by any subsequent
    /// `.user`, `.answer`, or `.work` item. Every other error note in `items` is historical (`isHistorical = true`).
    public static func latestUnrecoveredErrorId(in items: [RecordItem]) -> String? {
        let lastProgressIdx = items.lastIndex { item in
            switch item.kind {
            case .user, .answer, .work: true
            case .note: false
            }
        } ?? -1

        guard lastProgressIdx + 1 < items.count else { return nil }
        for index in stride(from: items.count - 1, through: lastProgressIdx + 1, by: -1) {
            let item = items[index]
            guard item.kind == .note else { continue }
            if case .error = classify(item.text) {
                return item.id
            }
        }
        return nil
    }

    // MARK: - Timestamp Guard

    /// Minimum valid modern epoch in milliseconds (post-2001) to prevent displaying `"56y ago"` for `0` / missing `ts`.
    public static let minimumValidEpochMs: Int64 = 1_000_000_000_000

    /// Formats a relative timestamp for a note item only when `ms` is a valid modern epoch (`> 1_000_000_000_000`).
    public static func timestampText(ms: Int64, now: Date = Date(), calendar: Calendar = .current, classic: Bool) -> String? {
        guard ms > minimumValidEpochMs else { return nil }
        let age = TerminalListText.age(since: ms, now: now, calendar: calendar, classic: classic)
        if age == "Now" { return classic ? "Just now" : "now" }
        return age
    }

    // MARK: - Helpers

    private static func matches(_ text: String, regex: NSRegularExpression) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func firstCapture(in text: String, regex: NSRegularExpression) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[captureRange])
    }

    private static func genericSummary(from body: String) -> String {
        let firstLine = body
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""

        let nsRange = NSRange(firstLine.startIndex..., in: firstLine)
        let stripped: String
        if let match = rpcNoisePrefixRegex.firstMatch(in: firstLine, range: nsRange),
           let r = Range(match.range, in: firstLine) {
            stripped = String(firstLine[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            stripped = firstLine
        }

        if stripped.isEmpty || stripped == "这一轮出错结束" {
            return "The turn ended with an unexpected error."
        }
        if stripped.count > 140 {
            return String(stripped.prefix(139)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return stripped
    }
}
