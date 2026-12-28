import Foundation

// External-program lock/ownership status and AS -> ChatGPT handoff helpers (`#6312`).

/// External process currently holding a session's writer lock (e.g. `ChatGPT`, `iTerm2`, `Visual Studio Code`).
public struct SessionElsewherePlace: Decodable, Equatable, Sendable {
    public let pid: Int?
    public let app: String?

    public init(pid: Int? = nil, app: String? = nil) {
        self.pid = pid
        let trimmed = app?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.app = (trimmed?.isEmpty == true) ? nil : trimmed
    }

    private enum CodingKeys: String, CodingKey { case pid, app }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        let rawApp = try c.decodeIfPresent(String.self, forKey: .app)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(pid: pid, app: rawApp)
    }
}

/// `GET /sessions/:harness/:id/elsewhere` (`#6312`).
public struct SessionElsewhereStatus: Decodable, Equatable, Sendable {
    public let elsewhere: SessionElsewherePlace?
    public let openTerminalId: String?
    public let forkable: Bool
    public let checked: Bool

    public init(elsewhere: SessionElsewherePlace? = nil, openTerminalId: String? = nil, forkable: Bool, checked: Bool) {
        self.elsewhere = elsewhere
        let trimmed = openTerminalId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.openTerminalId = (trimmed?.isEmpty == true) ? nil : trimmed
        self.forkable = forkable
        self.checked = checked
    }

    private enum CodingKeys: String, CodingKey { case elsewhere, openTerminalId, forkable, checked }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let elsewhere = try c.decodeIfPresent(SessionElsewherePlace.self, forKey: .elsewhere)
        let openTerminalId = try c.decodeIfPresent(String.self, forKey: .openTerminalId)
        let forkable = try c.decodeIfPresent(Bool.self, forKey: .forkable) ?? false
        let checked = try c.decodeIfPresent(Bool.self, forKey: .checked) ?? false
        self.init(elsewhere: elsewhere, openTerminalId: openTerminalId, forkable: forkable, checked: checked)
    }

    /// Fallback `forkable` rule when an older daemon omits the field (`claude-code`, `codex`, `pi`, `grok` are forkable; `agy`, `opencode` are not).
    public static func defaultForkable(for harness: String) -> Bool {
        !["agy", "opencode"].contains(harness)
    }
}

/// State machine for the read-only live view bottom bar (`#6312`).
public enum ReadOnlyElsewhereState: Equatable, Sendable {
    /// Held by an external program (`unsupported == true` when older daemon returned 404 for `/elsewhere` or lock cannot be checked).
    case locked(app: String?, pid: Int?, forkable: Bool, unsupported: Bool = false)
    /// External lock confirmed released (`elsewhere == nil && openTerminalId == nil && checked == true`).
    case available(forkable: Bool)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    public var isUnsupported: Bool {
        if case .locked(_, _, _, let unsupported) = self { return unsupported }
        return false
    }

    public var appName: String? {
        if case .locked(let app, _, _, _) = self { return app }
        return nil
    }

    public var canFork: Bool {
        switch self {
        case .locked(_, _, let forkable, _): forkable
        case .available(let forkable): forkable
        }
    }

    public var canTakeOver: Bool {
        switch self {
        case .available: true
        case .locked(_, _, _, let unsupported): unsupported
        }
    }

    public var statusText: String {
        switch self {
        case .locked(let app, _, _, _):
            "Running in \(app ?? "another app") · Read-only"
        case .available:
            "Available to take over"
        }
    }

    public var takeOverLabel: String {
        switch self {
        case .available: "Take Over"
        case .locked: "Try Take Over"
        }
    }

    /// Transitions the current read-only state given a `/elsewhere` poll answer (`nil` when older daemon returns 404).
    public func applying(_ poll: SessionElsewhereStatus?) -> ReadOnlyElsewhereState {
        guard let poll else {
            switch self {
            case .locked(let app, let pid, let forkable, _):
                return .locked(app: app, pid: pid, forkable: forkable, unsupported: true)
            case .available(let forkable):
                return .locked(app: nil, pid: nil, forkable: forkable, unsupported: true)
            }
        }
        if let place = poll.elsewhere {
            return .locked(app: place.app, pid: place.pid, forkable: poll.forkable, unsupported: false)
        }
        if poll.checked {
            return .available(forkable: poll.forkable)
        }
        // Unchecked harness (e.g. opencode/pi): keep read-only with manual Try Take Over rather than falsely claiming lock release.
        return .locked(app: appName, pid: nil, forkable: poll.forkable, unsupported: true)
    }
}

/// Pure eligibility & deep-link logic for one-click "Hand off to ChatGPT" on Mac (`#6312`).
public enum ChatGPTHandoff {
    public static let probeURL = URL(string: "codex://")!

    /// Eligible only for local Mac (`!isRemote`), default-profile `codex` terminals with a non-empty `agentSessionId`
    /// when a handler for `codex://` (ChatGPT / Codex app) is installed on this Mac.
    public static func isEligible(
        terminal: TerminalInfo,
        isRemote: Bool,
        isAppInstalled: () -> Bool
    ) -> Bool {
        guard !isRemote else { return false }
        guard terminal.harness == "codex" else { return false }
        guard url(sessionId: terminal.agentSessionId) != nil else { return false }
        guard terminal.profileId == nil || terminal.profileId == "default" else { return false }
        return isAppInstalled()
    }

    /// Builds `codex://threads/<percentEncodedSessionId>`, returning `nil` if empty or containing unsafe path characters.
    public static func url(sessionId: String?) -> URL? {
        guard let raw = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard !raw.contains(".."), !raw.contains("/"), !raw.contains("\\") else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else { return nil }
        return URL(string: "codex://threads/\(encoded)")
    }

    /// Active turns (`working` / `waiting`) prompt for confirmation before stopping; `idle` and `exited` run immediately.
    public static func needsConfirmation(status: String) -> Bool {
        status == "working" || status == "waiting"
    }
}

extension DaemonClient {
    /// Conditional `GET /sessions/:h/:id/record` with ETag / `If-None-Match` (`304 Not Modified` returns `nil`, `#6312`).
    public func sessionRecord(harness: String, id: String, limit: Int = 60, before: Int64? = nil, unless version: String?) async throws -> Versioned<SessionRecord>? {
        let query = "?limit=\(limit)" + (before.map { "&before=\($0)" } ?? "")
        guard let answer = try await callUnlessUnchanged("/sessions/\(Self.segment(harness))/\(Self.segment(id))/record\(query)", version: version) else {
            return nil
        }
        do { return Versioned(value: try JSONDecoder().decode(SessionRecord.self, from: answer.value), version: answer.version) }
        catch { throw DaemonError.unreachable("会话记录的格式不符：\(error)") }
    }
}
