import Foundation

/// Managing the Mac's profiles from the phone (docs/profiles-v0.md; user #888: 在移动设备上管理配置): what Settings ›
/// Profiles and Settings › Add-Ons do on the Mac. Each change answers with every agent's profiles as they are now. A
/// key is sealed by the Mac under its own vault key (`vaultSeal`) before it is sent; it is never read back. Installing
/// an MCP server stays on the Mac (it names a program the Mac will run): there is no route for it here.
extension AgentSwitchAPI {
    private struct AgentsReply: Decodable { let agents: [String: ProfileChoices] }

    /// The one a new terminal of `agent` is offered first.
    public func setCurrentProfile(agent: String, id: String) async throws -> [String: ProfileChoices] {
        (try await send("POST", ["profiles", "current"], body: ["agent": agent, "id": id]) as AgentsReply).agents
    }

    /// A new profile: one that signs in with an account (`subscription`; the sign-in itself happens where a terminal
    /// is first opened under it), or one that pays by a key (`key`: the ciphertext `vaultSeal` gave).
    public func createProfile(agent: String, name: String, key: String? = nil, baseUrl: String? = nil, model: String? = nil, copyCodex: [String]? = nil) async throws -> [String: ProfileChoices] {
        struct Api: Encodable { let key: String; let baseUrl: String?; let model: String? }
        struct Body: Encodable { let agent: String; let name: String; let kind: String; let api: Api?; let copyCodex: [String]? }
        let api = key.map { Api(key: $0, baseUrl: baseUrl, model: model) }
        return (try await send("POST", ["profiles"], body: Body(agent: agent, name: name, kind: api == nil ? "subscription" : "api", api: api, copyCodex: copyCodex), timeout: 60) as AgentsReply).agents
    }

    public func renameProfile(agent: String, id: String, name: String) async throws -> [String: ProfileChoices] {
        (try await send("PUT", ["profiles", agent, id, "name"], body: ["name": name]) as AgentsReply).agents
    }

    public func setProfileColor(agent: String, id: String, color: ProfileColor) async throws -> [String: ProfileChoices] {
        (try await send("PUT", ["profiles", agent, id, "color"], body: ["color": color.rawValue]) as AgentsReply).agents
    }

    /// Where a key profile sends its key and the model it starts on; `key`: a new key's ciphertext, nil keeps the one
    /// it has (which opens only while the address stays on the same site).
    public func setProfileApi(agent: String, id: String, key: String?, baseUrl: String?, model: String?) async throws -> [String: ProfileChoices] {
        struct Body: Encodable { let key: String?; let baseUrl: String?; let model: String? }
        return (try await send("PUT", ["profiles", agent, id, "api"], body: Body(key: key, baseUrl: baseUrl, model: model), timeout: 60) as AgentsReply).agents
    }

    /// Switch `Default` from API Key back to account sign-in (`PUT /profiles/:agent/default/api`, `{"off": true}`, audit #16).
    public func clearDefaultApi(agent: String) async throws -> [String: ProfileChoices] {
        (try await send("PUT", ["profiles", agent, "default", "api"], body: ["off": true], timeout: 60) as AgentsReply).agents
    }

    /// The models to choose from for a key (`POST /profiles/models`, audit #16): `key` is a ciphertext just sealed via
    /// `vaultSeal`, or nil to ask using the key kept on profile `id`.
    public func profileModels(agent: String, id: String?, key: String?, baseUrl: String?) async throws -> ProfileModelsAnswer {
        struct Body: Encodable { let agent: String; let profile: String?; let key: String?; let baseUrl: String? }
        return try await send("POST", ["profiles", "models"], body: Body(agent: agent, profile: key == nil ? id : nil, key: key, baseUrl: baseUrl), timeout: 30)
    }

    public func deleteProfile(agent: String, id: String) async throws -> [String: ProfileChoices] {
        (try await perform("DELETE", ["profiles", agent, id], query: [], body: nil) as AgentsReply).agents
    }

    /// What of the Mac's own Codex a Codex profile can be given a copy of.
    public func codexCopyOptions() async throws -> [String] {
        struct Reply: Decodable { let items: [String] }
        return (try await get(["profiles", "codex", "copy-options"]) as Reply).items
    }

    /// A Codex profile made before profiles had folders of their own, given one: each link replaced by a copy of
    /// `carry`, its threads moved into its own sessions. `endTerminals`: those running under it ended first.
    public func isolateCodexProfile(id: String, carry: [String], endTerminals: Bool = false) async throws -> [String: ProfileChoices] {
        struct Body: Encodable { let carry: [String]; let endTerminals: Bool }
        return (try await send("POST", ["profiles", "codex", id, "isolate"], body: Body(carry: carry, endTerminals: endTerminals), timeout: 60) as AgentsReply).agents
    }

    /// How each profile was last found (`agent.id` → its health); empty from a Mac that does not say.
    public func profileHealth() async throws -> [String: ProfileHealth] {
        struct Reply: Decodable { let health: [String: ProfileHealth] }
        do { return (try await get(["profiles", "health"]) as Reply).health }
        catch APIError.http(status: 404, message: _) { return [:] }
    }

    /// A profile looked at now (its sign-in or its key, and what it has left).
    public func checkProfileHealth(agent: String, id: String) async throws -> ProfileHealth {
        try await send("POST", ["profiles", agent, id, "health"], body: [String: String](), timeout: 60)
    }

    // MARK: Add-Ons

    /// What each profile of `agent` has installed.
    public func profileAddons(agent: String) async throws -> ProfileAddons {
        try await get(["profiles", "addons"], query: [URLQueryItem(name: "agent", value: agent)])
    }

    public func switchAddonServer(agent: String, name: String, on: Bool, profiles: [String]) async throws -> [AddonResult] {
        struct Body: Encodable { let agent: String; let name: String; let on: Bool; let profiles: [String] }
        return (try await send("POST", ["profiles", "addons", "mcp", "switch"], body: Body(agent: agent, name: name, on: on, profiles: profiles), timeout: 120) as AddonReply).results
    }

    public func removeAddonServer(agent: String, name: String, profiles: [String]) async throws -> [AddonResult] {
        struct Body: Encodable { let agent: String; let name: String; let profiles: [String] }
        return (try await send("POST", ["profiles", "addons", "mcp", "remove"], body: Body(agent: agent, name: name, profiles: profiles), timeout: 120) as AddonReply).results
    }

    /// A skill, agent, command, prompt, rule, extension or workflow removed as the file it is.
    public func removeAddonFile(agent: String, kind: String, name: String, profiles: [String]) async throws -> [AddonResult] {
        struct Body: Encodable { let agent: String; let kind: String; let name: String; let profiles: [String] }
        return (try await send("POST", ["profiles", "addons", "remove"], body: Body(agent: agent, kind: kind, name: name, profiles: profiles)) as AddonReply).results
    }

    private struct AddonReply: Decodable { let results: [AddonResult] }
}

/// A profile as last looked at: healthy, a warning (little left), unhealthy (refused, signed out), or not known.
public struct ProfileHealth: Decodable, Sendable, Hashable {
    public let status: String
    public let checkedAt: Double
    public let message: String

    public init(status: String, checkedAt: Double = 0, message: String = "") { self.status = status; self.checkedAt = checkedAt; self.message = message }

    /// `Healthy`, `Warning`, `Unhealthy`, `Unknown`.
    public var word: String { status.prefix(1).uppercased() + status.dropFirst() }
}

/// One thing a profile has installed (the Mac's `ProfileAddon`): an MCP server with its command (what looks like a
/// credential struck out) and whether it is on, or a file kept in its folder (a skill …). `shared`: it is `Default`'s,
/// linked — changed there.
public struct ProfileAddon: Decodable, Sendable, Hashable, Identifiable {
    public let kind: String
    public let name: String
    public let about: String?
    public let shared: Bool
    public let enabled: Bool?
    public let transport: String?
    public let command: String?

    public init(kind: String, name: String, about: String? = nil, shared: Bool = false, enabled: Bool? = nil, transport: String? = nil, command: String? = nil) {
        self.kind = kind; self.name = name; self.about = about; self.shared = shared; self.enabled = enabled; self.transport = transport; self.command = command
    }

    public var id: String { "\(kind)/\(name)" }
    public var isOn: Bool { enabled != false }
    /// Removed as a file (a skill …), not by the agent's own command (an MCP server) nor by its own `/plugin`.
    public var isFile: Bool { !["mcp", "plugins"].contains(kind) }
}

/// Every profile of one agent, with what it has.
public struct ProfileAddons: Decodable, Sendable, Hashable {
    public struct Entry: Decodable, Sendable, Hashable {
        public let id: String
        public let items: [ProfileAddon]
        public init(id: String, items: [ProfileAddon]) { self.id = id; self.items = items }
    }
    public let agent: String
    public let kinds: [String]
    public let profiles: [Entry]

    public init(agent: String, kinds: [String], profiles: [Entry]) { self.agent = agent; self.kinds = kinds; self.profiles = profiles }

    public func items(of profile: String) -> [ProfileAddon] { profiles.first { $0.id == profile }?.items ?? [] }

    /// A kind's title: `MCP Servers`, `Skills` …
    public static func title(_ kind: String) -> String {
        ["mcp": "MCP Servers", "skills": "Skills", "plugins": "Plugins", "agents": "Agents", "commands": "Commands", "prompts": "Prompts",
         "rules": "Rules", "extensions": "Extensions", "workflows": "Workflows"][kind] ?? kind
    }
}

/// What `POST /profiles/models` said: the models to choose from, or why there are none (aligned with Mac `ProfileModelsAnswer`, audit #16).
public enum ProfileModelsAnswer: Decodable, Sendable, Hashable {
    /// `corrected`: the address the list came from when it differs from what was typed (e.g. `/v1` added).
    case models([String], corrected: String? = nil)
    case page
    case refused(Int)
    case unlisted
    case status(Int)
    case unreachable(String)

    private enum CodingKeys: String, CodingKey { case models, refused, unlisted, status, unreachable, page, baseUrl }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let list = try? c.decode([String].self, forKey: .models) {
            self = .models(list.filter { !$0.isEmpty }, corrected: try? c.decodeIfPresent(String.self, forKey: .baseUrl))
        } else if (try? c.decode(Bool.self, forKey: .page)) == true {
            self = .page
        } else if let code = try? c.decode(Int.self, forKey: .refused) {
            self = .refused(code)
        } else if (try? c.decode(Bool.self, forKey: .unlisted)) == true {
            self = .unlisted
        } else if let code = try? c.decode(Int.self, forKey: .status) {
            self = .status(code)
        } else {
            self = .unreachable((try? c.decode(String.self, forKey: .unreachable)) ?? "")
        }
    }

    public var models: [String]? { if case .models(let list, _) = self, !list.isEmpty { return list }; return nil }
    public var corrected: String? { if case .models(_, let to) = self { return to }; return nil }

    public var failed: Bool {
        switch self {
        case .models, .unlisted: false
        case .page, .refused, .status, .unreachable: true
        }
    }

    public var problem: String? {
        switch self {
        case .models(let list, _): list.isEmpty ? "This address lists no models. You can type one" : nil
        case .page: "This address answers with a web page, not an API. Check it (OpenAI-style addresses usually end in /v1)"
        case .refused(let code): "The address refused this API key (\(code))"
        case .unlisted: "This address lists no models. You can type one"
        case .status(let code): "The address answered \(code) and listed no models"
        case .unreachable(let why): why.isEmpty || why == "fetch failed" ? "Couldn’t reach this address" : "Couldn’t reach this address: \(why)"
        }
    }
}

/// How a change went under one profile.
public struct AddonResult: Decodable, Sendable, Hashable {
    public let profile: String
    public let ok: Bool
    public let said: String
}
