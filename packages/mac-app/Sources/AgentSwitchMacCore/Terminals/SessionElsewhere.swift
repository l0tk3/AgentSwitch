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

/// Result of `POST /sessions/codex/:id/handoff-chatgpt` (`#7204`, `#7228`).
public struct CodexHandoffResult: Decodable, Equatable, Sendable {
    public let ok: Bool
    public let threadId: String
    public let status: String
    public let permissionChanged: Bool
    public let profile: String?
    public let approvalPolicy: String?

    public init(
        ok: Bool,
        threadId: String,
        status: String,
        permissionChanged: Bool,
        profile: String? = nil,
        approvalPolicy: String? = nil
    ) {
        self.ok = ok
        self.threadId = threadId
        self.status = status
        self.permissionChanged = permissionChanged
        self.profile = profile
        self.approvalPolicy = approvalPolicy
    }
}

/// Structured error payload returned by `POST /sessions/codex/:id/handoff-chatgpt` (`#7204`, `#7228`).
public struct CodexHandoffErrorBody: Decodable, Equatable, Sendable {
    public let error: String
    public let code: String?
    public let permissionChanged: Bool?

    public init(error: String, code: String? = nil, permissionChanged: Bool? = nil) {
        self.error = error
        self.code = code
        self.permissionChanged = permissionChanged
    }
}

/// Typed failure for `DaemonClient.prepareCodexChatGPTHandoff(sessionId:)` preserving `code` and tri-state
/// `permissionChanged` (`true` = changed, `false` = explicitly unchanged, `nil` = unknown/malformed; `#7228`, `#7315`, `#7336`).
public enum CodexHandoffError: Error, Equatable, Sendable {
    case remoteNotAllowed
    case unsupportedDaemon
    case invalidResponse
    case rejected(status: Int, message: String, code: String?, permissionChanged: Bool?)
}

/// Pure eligibility, confirmation copy, error messaging, & deep-link logic for "Hand off to ChatGPT" on Mac (`#6312`, `#7228`).
public enum ChatGPTHandoff {
    public static let probeURL = URL(string: "codex://")!

    /// Trims whitespace and rejects empty or path-traversal / slash-bearing session IDs.
    public static func normalizedSessionId(_ sessionId: String?) -> String? {
        guard let raw = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard !raw.contains(".."), !raw.contains("/"), !raw.contains("\\") else { return nil }
        return raw
    }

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
        guard terminal.profileKeyed != true else { return false }
        return isAppInstalled()
    }

    /// Eligible only for local Mac (`!isRemote`), default-profile `codex` history sessions with a valid `sessionId`
    /// when a handler for `codex://` (ChatGPT / Codex app) is installed on this Mac (`#7228`).
    public static func isEligible(
        session: SessionSummary,
        isRemote: Bool,
        isAppInstalled: () -> Bool
    ) -> Bool {
        guard !isRemote else { return false }
        guard session.harness == "codex" else { return false }
        guard url(sessionId: session.sessionId) != nil else { return false }
        guard session.profile == nil || session.profile == "default" else { return false }
        return isAppInstalled()
    }

    /// Builds `codex://threads/<percentEncodedSessionId>`, returning `nil` if empty or containing unsafe path characters.
    public static func url(sessionId: String?) -> URL? {
        guard let raw = normalizedSessionId(sessionId) else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
        guard let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else { return nil }
        return URL(string: "codex://threads/\(encoded)")
    }

    /// Whether the terminal currently has an active turn (`working` / `waiting`) that will be stopped first.
    public static func isActiveTurn(status: String) -> Bool {
        status == "working" || status == "waiting"
    }

    /// Explicit confirmation body explaining conditional per-session read-only conversion and external permission differences (`#7228`, `#7315`).
    public static func confirmationBody(activeTurn: Bool) -> String {
        let prefix = activeTurn ? "This will stop the active turn in AgentSwitch. " : ""
        return "\(prefix)Only if the AgentSwitch permission profile is unavailable outside AgentSwitch, this switches the session to ChatGPT's read-only (:read-only, on-request) profile (existing compatible profiles stay unchanged) and opens it in ChatGPT. AgentSwitch's room-write and protected-path rules do not apply outside AgentSwitch."
    }

    /// Notice shown when `prepareCodexChatGPTHandoff` succeeded but launching `codex://` failed (`#7343`, `#7348`).
    public static func openFailureNotice(permissionChanged: Bool) -> String {
        if permissionChanged {
            return "Could not open ChatGPT. Session is now :read-only; retry from session history."
        }
        return "Could not open ChatGPT. Your session record is preserved in history."
    }

    /// User-facing retryable notice when preparing handoff fails or ends in an unknown transport/response state (`#7228`, `#7315`, `#7348`).
    /// Keeps `:read-only` status and history retry guidance ahead of error details so 2-line `PageNotice` never truncates them.
    public static func failureNotice(for error: Error, fallbackReason: String, afterClosingTerminal: Bool) -> String {
        switch error {
        case CodexHandoffError.remoteNotAllowed:
            return "Hand off to ChatGPT is only available for local Mac sessions."
        case CodexHandoffError.unsupportedDaemon:
            if afterClosingTerminal {
                return "Hand off failed: update or restart the local AgentSwitch daemon; retry from session history."
            }
            return "Hand off failed: update or restart the local AgentSwitch daemon to support per-session ChatGPT handoff."
        case CodexHandoffError.invalidResponse:
            return "Hand off status unknown: session may now be :read-only; retry from session history. (Unexpected daemon response.)"
        case CodexHandoffError.rejected(_, let message, _, let permissionChanged):
            if permissionChanged == true {
                return "Hand off failed: session may now be :read-only; retry from session history. (\(message))"
            }
            if permissionChanged == nil {
                return "Hand off status unknown: session may now be :read-only; retry from session history. (\(message))"
            }
            if afterClosingTerminal {
                return "Hand off failed: retry from session history. (\(message))"
            }
            return "Hand off failed: \(message)"
        default:
            // Timeout, disconnect, or malformed payload: treat state as unknown, never auto-retry, and preserve history for manual retry (#7315).
            return "Hand off status unknown: session may now be :read-only; retry from session history. (\(fallbackReason))"
        }
    }
}

extension DaemonClient {
    /// Extended timeout for `POST /sessions/codex/:id/handoff-chatgpt` (two app-server spawns + 12s RPC waits; `#7315`).
    public static let codexHandoffTimeout: TimeInterval = 60

    /// Local-only `POST /sessions/codex/:id/handoff-chatgpt` (`#7204`, `#7228`, `#7315`).
    /// Converts the session to ChatGPT's built-in `:read-only` / `on-request` profile and verifies clean resume.
    /// Strictly refuses remote node-proxied clients (`isRemote == true`), validates `ok`, `threadId`, and `status`,
    /// and never auto-retries on timeout/disconnect.
    public func prepareCodexChatGPTHandoff(sessionId: String) async throws -> CodexHandoffResult {
        if isRemote {
            throw CodexHandoffError.remoteNotAllowed
        }
        guard let cleanId = ChatGPTHandoff.normalizedSessionId(sessionId) else {
            throw CodexHandoffError.rejected(
                status: 400,
                message: "Invalid Codex session id.",
                code: "invalid_session_id",
                permissionChanged: false
            )
        }
        let data = try await call(
            "POST",
            "/sessions/codex/\(Self.segment(cleanId))/handoff-chatgpt",
            timeout: Self.codexHandoffTimeout
        ) { status, data in
            guard !(200..<300).contains(status) else { return nil }
            if let body = try? JSONDecoder().decode(CodexHandoffErrorBody.self, from: data) {
                if status == 404, body.code == nil, body.error.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "not found" {
                    return CodexHandoffError.unsupportedDaemon
                }
                return CodexHandoffError.rejected(
                    status: status,
                    message: body.error,
                    code: body.code,
                    permissionChanged: body.permissionChanged
                )
            }
            if status == 404, DaemonClient.jsonError(data) == nil {
                return CodexHandoffError.unsupportedDaemon
            }
            return CodexHandoffError.rejected(
                status: status,
                message: DaemonClient.errorMessage(data),
                code: nil,
                permissionChanged: nil
            )
        }
        let result: CodexHandoffResult
        do {
            result = try JSONDecoder().decode(CodexHandoffResult.self, from: data)
        } catch {
            throw CodexHandoffError.invalidResponse
        }
        guard result.ok, result.threadId == cleanId else {
            throw CodexHandoffError.invalidResponse
        }
        switch result.status {
        case "converted":
            guard result.permissionChanged == true,
                  result.profile == ":read-only",
                  result.approvalPolicy == "on-request" else {
                throw CodexHandoffError.invalidResponse
            }
        case "already_compatible":
            guard result.permissionChanged == false else {
                throw CodexHandoffError.invalidResponse
            }
        default:
            throw CodexHandoffError.invalidResponse
        }
        return result
    }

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
