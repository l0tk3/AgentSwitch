import Foundation

/// `GET /settings/trusted-folders/check?cwd=&harness=`: is the folder trusted already, may it be, and was it by the
/// user's word (`listed`; nil from a service before it said so). A phone may ask this one thing only (lead #4551): the
/// list itself is the Mac's. `allowed` is what the rules say of the folder, not that there is one.
public struct TrustCheck: Decodable, Sendable, Equatable {
    public let trusted: Bool
    public let allowed: Bool
    public let listed: Bool?

    private enum CodingKeys: String, CodingKey { case trusted, allowed, listed }

    public init(trusted: Bool = false, allowed: Bool, listed: Bool? = nil) {
        self.trusted = trusted
        self.allowed = allowed
        self.listed = listed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trusted = try c.decodeIfPresent(Bool.self, forKey: .trusted) ?? false
        allowed = try c.decode(Bool.self, forKey: .allowed)
        listed = try c.decodeIfPresent(Bool.self, forKey: .listed)
    }
}

public extension AgentSwitchAPI {
    func trustCheck(cwd: String, harness: String) async throws -> TrustCheck {
        try await get(["settings", "trusted-folders", "check"], query: [URLQueryItem(name: "cwd", value: cwd), URLQueryItem(name: "harness", value: harness)])
    }
}

/// The `Trust This Folder` box under a new session's folder (user #4186; the Mac's `NewSessionTrust`, Android's):
/// ticked unless the user took the tick off, greyed where there is nothing to choose. The service trusts the folder
/// opened unless the request says `trust: false` — which one from before it ignores, trusting the folder all the same:
/// only one that says `listed: false` lets the tick be taken off.
public enum NewSessionTrust {
    public enum Box: Sendable, Equatable, CaseIterable {
        /// Not shown: an agent that does not ask, or no folder.
        case hidden
        /// Asked of the service, not answered yet.
        case checking
        /// The user's to tick.
        case open
        /// Ticked and greyed: trusted by the user's word already.
        case listed
        /// Unticked and greyed: not to be trusted as a whole.
        case refused
        /// The service cannot leave the folder untrusted, does not let a phone ask, or did not answer.
        case unsure
    }

    public static let title = "Trust This Folder"

    /// The agents that ask about a folder themselves; the others start without the question.
    public static func asks(_ harness: String) -> Bool { ["claude-code", "codex", "grok", "agy", "pi"].contains(harness) }

    public static func box(agent: String, folder: String, answered: Bool, check: TrustCheck?) -> Box {
        guard asks(agent), !folder.isEmpty else { return .hidden }
        guard answered else { return .checking }
        guard let check else { return .unsure }
        guard check.allowed else { return .refused }
        guard let listed = check.listed else { return .unsure }
        return listed ? .listed : .open
    }

    /// What is said beside the box.
    public static func note(_ box: Box) -> String? {
        switch box {
        case .refused: "This folder can't be trusted as a whole."
        case .unsure: "Update the service on this Mac to change this."
        default: nil
        }
    }

    public static func shownTicked(_ box: Box, ticked: Bool) -> Bool {
        switch box {
        case .listed: true
        case .refused: false
        default: ticked
        }
    }

    /// Taken off for an earlier folder, and not known to hold for this one: nothing is started, or it would be trusted.
    public static func blocks(_ box: Box, ticked: Bool) -> Bool { !ticked && (box == .checking || box == .unsure) }

    /// The tick is taken off only where that holds; put back, always.
    public static func mayToggle(_ box: Box, ticked: Bool) -> Bool { box == .open || blocks(box, ticked: ticked) }

    /// What the start request carries: `false` only where the box could be unticked and was; nil otherwise.
    public static func request(_ box: Box, ticked: Bool) -> Bool? { box == .open && !ticked ? false : nil }
}

/// The box of one new session's sheet: its tick, and what the Mac last said, of which agent and folder.
public struct FolderTrust: Sendable, Equatable {
    /// Which agent in which folder, as asked.
    public struct Asked: Sendable, Hashable {
        public let agent: String
        public let folder: String
        public init(agent: String, folder: String) {
            self.agent = agent
            self.folder = folder.trimmingCharacters(in: .whitespaces)
        }
    }

    /// Ticked each time the sheet is opened.
    public var ticked = true
    private var asked: Asked?
    private var check: TrustCheck?

    public init() {}

    /// For the agent and the folder in the fields: an answer about others is none for these.
    public func box(_ now: Asked) -> NewSessionTrust.Box {
        let answered = asked == now
        return NewSessionTrust.box(agent: now.agent, folder: now.folder, answered: answered, check: answered ? check : nil)
    }

    /// The Mac's answer; nil: a refusal, or none.
    public mutating func took(_ check: TrustCheck?, of asked: Asked) {
        self.asked = asked
        self.check = check
    }

    public func blocks(_ now: Asked) -> Bool { NewSessionTrust.blocks(box(now), ticked: ticked) }
    public func request(_ now: Asked) -> Bool? { NewSessionTrust.request(box(now), ticked: ticked) }
}
