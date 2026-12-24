import Foundation

/// Where Settings › Agents is: the six agents, one of them, one of its profiles, or its add-ons.
public enum AgentPlace: Hashable, Sendable {
    case list
    case agent(String)
    case profile(agent: String, id: String)
    case addons(String)

    public var agent: String? {
        switch self {
        case .list: nil
        case .agent(let id), .addons(let id), .profile(let id, _): id
        }
    }

    /// The page its back button goes to; nil on the first.
    public var parent: AgentPlace? {
        switch self {
        case .list: nil
        case .agent: .list
        case .profile(let agent, _), .addons(let agent): .agent(agent)
        }
    }

    /// The same place on another node: its profiles are others, and only this Mac's add-ons can be read.
    public var onAnotherNode: AgentPlace {
        switch self {
        case .list, .agent: self
        case .profile(let agent, _), .addons(let agent): .agent(agent)
        }
    }
}

/// An agent's row on the first page: what is installed, how many profiles it has, how it signs in, and its update.
public struct AgentOverview: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let level: StatusLevel
    /// `2.1.300 · 3 Profiles`, `Not Installed`.
    public let detail: String
    /// `Signed In`, `Signed Out`, `API Key`; nil: not known, or not installed.
    public let signIn: String?
    public let update: Update?

    /// What the row's button does.
    public struct Update: Equatable, Sendable {
        public let version: String
        public let action: AgentsAction
    }

    /// `signedIn`: what this Mac's own check found of an agent's own sign-in, by the agent's id; nothing for another node.
    public static func rows(_ order: [(id: String, title: String)], board: AgentsBoard, profiles: [String: AgentProfiles], signedIn: [String: Bool]) -> [AgentOverview] {
        order.map { row($0.id, title: $0.title, board: board, profiles: profiles[$0.id], signedIn: signedIn[$0.id]) }
    }

    static func row(_ id: String, title: String, board: AgentsBoard, profiles: AgentProfiles?, signedIn: Bool?) -> AgentOverview {
        let count = profiles.map { "\($0.profiles.count) \($0.profiles.count == 1 ? "Profile" : "Profiles")" }
        var installed: Bool?, version: String?, update: Update?, attention = false
        if let report = board.agents.first(where: { $0.agent.rawValue == id }) {
            let used = board.inUse(report)
            installed = !report.installs.isEmpty
            version = used?.version ?? report.installs.first?.version
            attention = board.pending.contains(report.agent) || board.job(report.agent)?.failed == true
            // The one in use first; then the vendor's own, then the beta. A pinned version is never updated.
            let own = [used, report.install(.stable), report.install(.beta)].compactMap { $0 }.filter { $0.source == .stable || $0.source == .beta }
            update = own.lazy.compactMap { install in
                board.newer(for: install).map { Update(version: $0, action: AgentsAction(.update, agent: report.agent, key: install.key, version: $0)) }
            }.first
        } else if let extra = board.extras?.first(where: { $0.id == id }) {
            installed = extra.installed
            version = extra.version
            attention = board.extraJobs?[id]?.failed == true
            update = extra.newer.map { Update(version: $0, action: AgentsAction(.update, extra: id)) }
        }
        guard let installed else { return AgentOverview(id: id, title: title, level: .off, detail: count ?? "Unknown", signIn: nil, update: nil) }
        guard installed else { return AgentOverview(id: id, title: title, level: .off, detail: "Not Installed", signIn: nil, update: nil) }
        // Overview rows show install & update status only; per-profile sign-in/API key lives inside each agent (#5201).
        return AgentOverview(id: id, title: title, level: attention || update != nil ? .warning : .ok,
                             detail: [version ?? "Installed", count].compactMap { $0 }.joined(separator: " · "), signIn: nil, update: update)
    }

    static let signedOut = "Signed Out"

    /// How a new terminal of it would sign in: by the profile it is offered first.
    static func signIn(_ profiles: AgentProfiles, signedIn: Bool?) -> String? {
        guard let offered = profiles.offered else { return nil }
        if offered.paysByKey { return "API Key" }
        if offered.account != nil { return "Signed In" }
        // Not every agent says who is signed in to `Default`: with nothing known, nothing is said.
        if offered.isDefault { return signedIn.map { $0 ? "Signed In" : signedOut } }
        return signedOut
    }
}
