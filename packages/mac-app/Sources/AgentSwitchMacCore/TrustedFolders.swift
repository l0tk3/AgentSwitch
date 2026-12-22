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
        var q = URLComponents()
        q.queryItems = [URLQueryItem(name: "cwd", value: cwd)] + (harness.map { [URLQueryItem(name: "harness", value: $0)] } ?? [])
        return try decode(TrustCheck.self, try await call("GET", "/settings/trusted-folders/check?\(q.percentEncodedQuery ?? "")"))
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
/// request says `trust: false`.
public enum NewSessionTrust {
    public enum Box: Equatable, Sendable {
        /// Not shown: another node's folder, an agent that does not ask, or no folder.
        case hidden
        /// The user's to tick; also while the service has not said yet, so an untick is never lost to a slow answer.
        case open
        /// Ticked and greyed: on the list already.
        case listed
        /// Unticked and greyed, with why.
        case refused(String)
    }

    public static let refusedText = "The home folder can't be trusted as a whole."

    public static func box(remote: Bool, agent: String, folder: String, check: TrustCheck?) -> Box {
        guard !remote, TrustChoice.asks(agent), !folder.isEmpty else { return .hidden }
        guard let check else { return .open }
        if !check.allowed { return .refused(refusedText) }
        if check.listed == true { return .listed }
        return .open
    }

    /// What the start request carries: `false` only where the box could be unticked and was; nil otherwise.
    public static func request(_ box: Box, ticked: Bool) -> Bool? {
        box == .open && !ticked ? false : nil
    }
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
    /// (Antigravity asks too, and its own list is written for it: 2026-11-26.)
    public static func asks(_ harness: String) -> Bool { harness == "claude-code" || harness == "codex" || harness == "grok" || harness == "agy" }
}
