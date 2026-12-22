import Foundation

/// `GET|PUT /settings/trusted-folders` → `{folders}`: folders trusted once in AgentSwitch. An agent it starts in one,
/// or below one, finds the folder already trusted in its own configuration and does not ask (Claude Code, Codex).
/// The service refuses the home folder, a folder above it, `/` and a relative path; a 400 says which.
public struct TrustedFolders: Codable, Equatable, Sendable {
    /// Trusted with everything below them.
    public let folders: [String]
    /// Trusted by themselves: a folder below one is asked about again (user #463).
    public let only: [String]

    public init(folders: [String], only: [String] = []) {
        self.folders = folders
        self.only = only
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folders = (try? c.decodeIfPresent([String].self, forKey: .folders)) ?? []
        only = (try? c.decodeIfPresent([String].self, forKey: .only)) ?? []
    }

    /// The list with `path` and all below it trusted (once; a trailing `/` dropped).
    public func adding(_ path: String) -> TrustedFolders {
        let p = Self.trimmed(path)
        return folders.contains { Self.trimmed($0) == p } ? self : TrustedFolders(folders: folders + [p], only: only.filter { Self.trimmed($0) != p })
    }

    /// The list with `path` trusted by itself, unless it is trusted already.
    public func addingOnly(_ path: String) -> TrustedFolders {
        let p = Self.trimmed(path)
        return covers(p) ? self : TrustedFolders(folders: folders, only: only + [p])
    }

    public func removing(_ path: String) -> TrustedFolders {
        let p = Self.trimmed(path)
        return TrustedFolders(folders: folders.filter { Self.trimmed($0) != p }, only: only.filter { Self.trimmed($0) != p })
    }

    /// `path` is a trusted folder, inside one trusted with all below it, or one trusted by itself.
    public func covers(_ path: String) -> Bool {
        let p = Self.trimmed(path)
        return only.contains { Self.trimmed($0) == p }
            || folders.contains { f in let f = Self.trimmed(f); return p == f || p.hasPrefix(f == "/" ? f : f + "/") }
    }

    static func trimmed(_ s: String) -> String { s.count > 1 && s.hasSuffix("/") ? String(s.dropLast()) : s }
}

public extension DaemonClient {
    /// `GET /settings/trusted-folders` (local only).
    func trustedFolders() async throws -> TrustedFolders {
        try decode(TrustedFolders.self, try await call("GET", "/settings/trusted-folders"))
    }

    /// `PUT /settings/trusted-folders {folders}` (local only): the whole list; the answer is what was kept.
    @discardableResult
    func saveTrustedFolders(_ list: TrustedFolders) async throws -> TrustedFolders {
        try decode(TrustedFolders.self, try await call("PUT", "/settings/trusted-folders", body: try JSONEncoder().encode(list)))
    }

    /// One more folder on the list (read, added, saved): with all below it, or by itself.
    @discardableResult
    func trustFolder(_ path: String, alone: Bool = false) async throws -> TrustedFolders {
        let list = try await trustedFolders()
        return try await saveTrustedFolders(alone ? list.addingOnly(path) : list.adding(path))
    }

    /// `GET /settings/trusted-folders/check?cwd=&harness=` (local only): is the folder trusted already, and may it be;
    /// with the agent, whether it was trusted in that agent's own records too (`listed`).
    func trustCheck(_ cwd: String, harness: String? = nil) async throws -> TrustCheck {
        // Not URLComponents: it leaves a `+` as it is, which the service reads as a space (review #4220: C++ was asked as C).
        let agent = harness.map { "&harness=\(Self.query($0))" } ?? ""
        return try decode(TrustCheck.self, try await call("GET", "/settings/trusted-folders/check?cwd=\(Self.query(cwd))\(agent)"))
    }
}

public struct TrustCheck: Codable, Equatable, Sendable {
    public let trusted: Bool
    public let allowed: Bool
    /// Trusted by the user's word already, not only by being opened here; nil from a service before it said so.
    public let listed: Bool?

    public init(trusted: Bool, allowed: Bool, listed: Bool? = nil) {
        self.trusted = trusted
        self.allowed = allowed
        self.listed = listed
    }
}

/// The `Trust This Folder` box under a new session's folder (user #4186, lead #4188): ticked unless the user took
/// the tick off; greyed where there is nothing to choose. The folder opened is trusted by the service unless the
/// request says `trust: false` — which a service from before it ignores, trusting the folder all the same: only one
/// that says `listed: false` lets the tick be taken off (review #4200).
public enum NewSessionTrust {
    public enum Box: Equatable, Sendable {
        /// Not shown: another node's folder, an agent that does not ask, or no folder.
        case hidden
        /// Asked of the service, not answered yet.
        case checking
        /// The user's to tick.
        case open
        /// Ticked and greyed: trusted by the user's word already.
        case listed
        /// Unticked and greyed: not to be trusted as a whole.
        case refused
        /// The service cannot leave the folder untrusted, or did not answer.
        case unsure
    }

    public static func box(remote: Bool, agent: String, folder: String, answered: Bool, check: TrustCheck?) -> Box {
        guard !remote, TrustChoice.asks(agent), !folder.isEmpty else { return .hidden }
        guard answered else { return .checking }
        guard let check else { return .unsure }
        if !check.allowed { return .refused }
        return switch check.listed { case true?: .listed; case false?: .open; case nil: .unsure }
    }

    /// What is said beside the box.
    public static func note(_ box: Box) -> String? {
        switch box {
        case .refused: "This folder can't be trusted as a whole."
        case .unsure: "Update the service on this Mac to change this."
        case .hidden, .checking, .open, .listed: nil
        }
    }

    public static func shownTicked(_ box: Box, ticked: Bool) -> Bool {
        switch box {
        case .listed: true
        case .refused: false
        case .hidden, .checking, .open, .unsure: ticked
        }
    }

    /// Taken off for an earlier folder, and not known to hold for this one: nothing is started, or it would be trusted.
    public static func blocks(_ box: Box, ticked: Bool) -> Bool { !ticked && (box == .checking || box == .unsure) }

    /// The tick is taken off only where that holds; put back, always.
    public static func mayToggle(_ box: Box, ticked: Bool) -> Bool { box == .open || blocks(box, ticked: ticked) }

    /// What the start request carries: `false` only where the box could be unticked and was; nil otherwise.
    public static func request(_ box: Box, ticked: Bool) -> Bool? { box == .open && !ticked ? false : nil }
}

/// What a new session's folder is asked about before the agent starts (user #463), in the order shown.
public enum TrustChoice: Int, CaseIterable, Sendable {
    case no, folder, below

    public var title: String {
        switch self {
        case .no: "Don't Trust"
        case .folder: "Trust This Folder"
        case .below: "Trust This Folder and All Subfolders"
        }
    }

    /// The agents that ask about a folder themselves; the others are started without the question.
    /// (Antigravity asks too, and its own list is written for it: 2026-11-26. pi asks since 1.10, about a folder with
    /// settings of its own, and the service's extension answers it: lead #4254.)
    public static func asks(_ harness: String) -> Bool { ["claude-code", "codex", "grok", "agy", "pi"].contains(harness) }
}
