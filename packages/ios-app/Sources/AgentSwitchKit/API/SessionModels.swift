import Foundation

/// A coding session on the Mac, outside AgentSwitch (control-v0 §3): Claude Code, Codex or OpenCode, read from their own
/// local records by the daemon. Every field but the harness and id is optional on the wire, so one odd record never
/// empties the list.
public struct SessionSummary: Decodable, Sendable, Hashable, Identifiable {
    public let harness: String
    public let sessionId: String
    public let cwd: String
    public let title: String
    public let lastText: String
    public let updatedAt: Int64
    /// When it began (its record was made; an older Mac does not say): the tree's fixed order.
    public let startedAt: Int64?
    /// Updated within the last 90 seconds (the daemon decides).
    public let active: Bool
    /// Codex's originator: desktop, command line, editor.
    public let origin: String?
    public let branch: String?
    public let model: String?
    /// How it last asked before acting (manual · auto · bypass), when the record says: resuming keeps it.
    public let mode: String?
    /// The session this one was forked from.
    public let forkedFrom: String?
    /// The profile it last ran under, by its id, when that is not the Mac's own (docs/profiles-v0.md §3.3): where it
    /// goes on unless another is chosen.
    public let profile: String?

    public init(harness: String, id: String, cwd: String, title: String, lastText: String = "", updatedAt: Int64, startedAt: Int64? = nil,
                active: Bool = false, origin: String? = nil, branch: String? = nil, model: String? = nil, mode: String? = nil, forkedFrom: String? = nil,
                profile: String? = nil) {
        self.profile = profile
        self.harness = harness
        self.sessionId = id
        self.cwd = cwd
        self.title = title
        self.lastText = lastText
        self.updatedAt = updatedAt
        self.startedAt = startedAt
        self.active = active
        self.origin = origin
        self.branch = branch
        self.model = model
        self.mode = mode
        self.forkedFrom = forkedFrom
    }

    /// Unique across harnesses (two tools could reuse an id).
    public var id: String { "\(harness)/\(sessionId)" }
    /// One record of the list: a Codex session's id can stand for several records, each with its own title and times
    /// (the Mac lists them all), so a row is told from its twins by when it began and was last written (2026-10-05:
    /// the Mac's native list drew such rows empty).
    public var recordID: String { "\(id)@\(startedAt ?? 0)-\(updatedAt)" }
    public var updated: Date { Date(milliseconds: updatedAt) }
    public var harnessName: String { ModelName.harness(harness) }
    /// The title, else the start of the last text, else a plain placeholder.
    public var displayTitle: String {
        let firstLine = { (s: String) in s.split(separator: "\n").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? "" }
        let title = firstLine(self.title)
        if !title.isEmpty { return title }
        let last = firstLine(lastText)
        return last.isEmpty ? "未命名会话" : last
    }

    private enum CodingKeys: String, CodingKey { case harness, id, cwd, title, lastText, updatedAt, startedAt, active, origin, branch, model, mode, forkedFrom, profile }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        harness = try c.decode(String.self, forKey: .harness)
        sessionId = try c.decode(String.self, forKey: .id)
        cwd = (try? c.decodeIfPresent(String.self, forKey: .cwd)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        lastText = (try? c.decodeIfPresent(String.self, forKey: .lastText)) ?? ""
        // A file's mtime in milliseconds may carry a fraction (older Macs send it as is).
        updatedAt = (try? c.decodeIfPresent(Int64.self, forKey: .updatedAt)) ?? (try? c.decodeIfPresent(Double.self, forKey: .updatedAt)).map { Int64($0.rounded()) } ?? 0
        startedAt = (try? c.decodeIfPresent(Int64.self, forKey: .startedAt)) ?? nil
        active = (try? c.decodeIfPresent(Bool.self, forKey: .active)) ?? false
        origin = try? c.decodeIfPresent(String.self, forKey: .origin)
        branch = try? c.decodeIfPresent(String.self, forKey: .branch)
        model = try? c.decodeIfPresent(String.self, forKey: .model)
        mode = try? c.decodeIfPresent(String.self, forKey: .mode)
        forkedFrom = try? c.decodeIfPresent(String.self, forKey: .forkedFrom)
        profile = (try? c.decodeIfPresent(String.self, forKey: .profile)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// One message of a session's transcript.
public struct SessionMessage: Decodable, Sendable, Hashable {
    public enum Role: String, Sendable {
        case user, assistant, tool, other
    }

    public let role: Role
    public let text: String
    public let ts: Int64
    /// The tool's name, for `tool` messages.
    public let tool: String?

    public init(role: Role, text: String, ts: Int64, tool: String? = nil) {
        self.role = role
        self.text = text
        self.ts = ts
        self.tool = tool
    }

    public var date: Date { Date(milliseconds: ts) }

    private enum CodingKeys: String, CodingKey { case role, text, ts, tool }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = Role(rawValue: (try? c.decodeIfPresent(String.self, forKey: .role)) ?? "") ?? .other
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        ts = (try? c.decodeIfPresent(Int64.self, forKey: .ts)) ?? 0
        tool = try? c.decodeIfPresent(String.self, forKey: .tool)
    }
}

/// `GET /sessions/:harness/:id`: the session and its latest messages, oldest first.
public struct SessionDetail: Decodable, Sendable, Hashable {
    public let session: SessionSummary
    public let messages: [SessionMessage]

    public init(session: SessionSummary, messages: [SessionMessage]) {
        self.session = session
        self.messages = messages
    }

    private enum CodingKeys: String, CodingKey { case session, messages }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decode(SessionSummary.self, forKey: .session)
        messages = ((try? c.decodeIfPresent([SessionMessage].self, forKey: .messages)) ?? []).sorted { $0.ts < $1.ts }
    }
}

struct SessionList: Decodable {
    let sessions: [SessionSummary]
}

/// The sessions screen's order: one group per folder, the folder with the latest activity first, each group newest
/// first.
public enum SessionGroups {
    public struct Group: Sendable, Hashable, Identifiable {
        public let folder: String
        public let sessions: [SessionSummary]
        public var id: String { folder }
    }

    public static func grouped(_ sessions: [SessionSummary]) -> [Group] {
        let newestFirst = sessions.sorted { ($0.updatedAt, $0.id) > ($1.updatedAt, $1.id) }
        var order: [String] = []
        var byFolder: [String: [SessionSummary]] = [:]
        for session in newestFirst {
            if byFolder[session.cwd] == nil { order.append(session.cwd) }
            byFolder[session.cwd, default: []].append(session)
        }
        return order.map { Group(folder: $0, sessions: byFolder[$0] ?? []) }
    }
}

/// External-program lock/ownership status returned by `GET /sessions/:harness/:id/elsewhere` (`#6312`).
public struct SessionElsewhereStatus: Decodable, Sendable, Hashable {
    public struct Place: Decodable, Sendable, Hashable {
        public let pid: Int?
        public let app: String?

        public init(pid: Int? = nil, app: String? = nil) {
            self.pid = pid
            self.app = app
        }
    }

    public let elsewhere: Place?
    public let openTerminalId: String?
    public let forkable: Bool
    public let checked: Bool

    private enum CodingKeys: String, CodingKey { case elsewhere, openTerminalId, forkable, checked }

    public init(elsewhere: Place? = nil, openTerminalId: String? = nil, forkable: Bool = true, checked: Bool = true) {
        self.elsewhere = elsewhere
        self.openTerminalId = openTerminalId
        self.forkable = forkable
        self.checked = checked
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        elsewhere = (try? c.decodeIfPresent(Place.self, forKey: .elsewhere)).flatMap { $0 }
        openTerminalId = (try? c.decodeIfPresent(String.self, forKey: .openTerminalId)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
        forkable = (try? c.decodeIfPresent(Bool.self, forKey: .forkable)) ?? false
        checked = (try? c.decodeIfPresent(Bool.self, forKey: .checked)) ?? false
    }
}

/// Pure state machine for the externally-occupied read-only live view bottom bar (`#6312`).
public enum SessionElsewhereState: Sendable, Hashable {
    /// State A — Locked by an external program (`unsupported == true` when older daemon returned 404 on `/elsewhere`).
    case locked(app: String?, forkable: Bool, unsupported: Bool)
    /// State B — External lock released (`elsewhere == nil && openTerminalId == nil && checked == true`).
    case available(forkable: Bool)
    /// State C — Already opened as a live AgentSwitch terminal (`openTerminalId != nil`).
    case openedInApp(terminalId: String)

    /// Display app name with fallback (`"another app"`).
    public var displayApp: String {
        if case .locked(let app, _, _) = self, let app, !app.trimmingCharacters(in: .whitespaces).isEmpty {
            return app
        }
        return "another app"
    }

    public var forkable: Bool {
        switch self {
        case .locked(_, let f, _), .available(let f): return f
        case .openedInApp: return false
        }
    }

    /// Initial locked state constructed from a `409 elsewhere` response (falling back to `TerminalModelMenu.canFork` on older daemons).
    public static func fromConflict(app: String?, forkable: Bool?, harness: String) -> SessionElsewhereState {
        .locked(app: app, forkable: forkable ?? TerminalModelMenu.canFork(harness), unsupported: false)
    }

    /// Transitions state after polling `GET /sessions/:harness/:id/elsewhere` (`nil` means older daemon returned HTTP 404).
    public func applying(_ status: SessionElsewhereStatus?, harness: String) -> SessionElsewhereState {
        guard let status else {
            let currentApp: String?
            let currentForkable: Bool
            switch self {
            case .locked(let app, let f, _): currentApp = app; currentForkable = f
            case .available(let f): currentApp = nil; currentForkable = f
            case .openedInApp: currentApp = nil; currentForkable = TerminalModelMenu.canFork(harness)
            }
            return .locked(app: currentApp, forkable: currentForkable, unsupported: true)
        }
        if let tid = status.openTerminalId, !tid.isEmpty {
            return .openedInApp(terminalId: tid)
        }
        if let place = status.elsewhere {
            return .locked(app: place.app, forkable: status.forkable, unsupported: false)
        }
        if status.checked {
            return .available(forkable: status.forkable)
        }
        let currentApp: String?
        if case .locked(let app, _, _) = self { currentApp = app } else { currentApp = nil }
        return .locked(app: currentApp, forkable: status.forkable, unsupported: true)
    }
}
