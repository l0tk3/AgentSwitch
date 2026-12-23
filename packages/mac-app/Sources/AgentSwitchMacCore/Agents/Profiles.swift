import Foundation

public struct ProfileHealth: Decodable, Sendable {
    public struct Window: Decodable, Sendable {
        public let label: String
        public let usedPercent: Double
        public let resetsAt: Double?
        public var summary: String {
            let used = String(format: "%.0f", usedPercent)
            let reset = resetsAt.map { " · Resets " + Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) } ?? ""
            return "\(label) · \(used)% Used\(reset)"
        }
    }
    public let status: String
    public let checkedAt: Double
    public let message: String
    public let windows: [Window]
    public var title: String {
        switch status {
        case "healthy": "Healthy"
        case "warning": "Limited"
        case "unhealthy": "Unhealthy"
        default: "Unknown"
        }
    }
}

extension DaemonClient {
    /// `endTerminals`: the Codex terminals that run under the profile are ended first (the service refuses with 409
    /// while one runs).
    public func setCodexAuth(id: String, content: String, endTerminals: Bool = false) async throws -> [String: AgentProfiles] {
        struct Body: Encodable { let content: String; let endTerminals: Bool? }
        return try decode(ProfilesReply.self, try await call("PUT", "/profiles/codex/\(Self.segment(id))/auth", body: try JSONEncoder().encode(Body(content: content, endTerminals: endTerminals ? true : nil)))).agents
    }
    public func profileHealthStates() async throws -> [String: ProfileHealth] {
        struct Reply: Decodable { let health: [String: ProfileHealth] }
        return try decode(Reply.self, try await call("GET", "/profiles/health")).health
    }
    public func checkProfileHealth(agent: String, id: String) async throws -> ProfileHealth {
        try decode(ProfileHealth.self, try await call("POST", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/health", timeout: 45))
    }
}

/// Profiles (docs/profiles-v0.md §3): several sign-ins per agent, each started with a folder of its own; `Default` is
/// the Mac's own. The service keeps them (`GET /profiles`).
/// Where a profile's own proxy let traffic out when it was last checked (docs/profiles-v0.md §4).
public struct ProfileExit: Decodable, Equatable, Sendable {
    public let ip: String
    public let place: String?

    public init(ip: String, place: String? = nil) {
        self.ip = ip
        self.place = place
    }

    /// `Tokyo 203.0.113.9`.
    public var text: String { [place, ip].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
}

/// A profile's colour (docs/profiles-v0.md §3.2): the lit dot its terminals are marked with. The service keeps it by
/// name; what each looks like is here. None is a colour a state is said in (busy, waiting, done, failed), the signal
/// or the accent.
public enum ProfileColor: String, CaseIterable, Sendable, Identifiable {
    case violet, sand, mint, orchid, olive, slate

    public var id: String { rawValue }
    /// `Violet`, in a menu.
    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    /// On a dark ground (the terminals' list and bars are dark in both looks).
    public var dark: UInt32 {
        switch self {
        case .violet: 0xB18CFF
        case .sand: 0xE2C48D
        case .mint: 0x7FE3C0
        case .orchid: 0xE08CE8
        case .olive: 0xC3C95A
        case .slate: 0x9DB2D9
        }
    }

    /// On a light ground (the settings' rows by day).
    public var light: UInt32 {
        switch self {
        case .violet: 0x7A4FE0
        case .sand: 0x9A7B3F
        case .mint: 0x1F9A75
        case .orchid: 0xB043BC
        case .olive: 0x7C8220
        case .slate: 0x5A719F
        }
    }
}

/// How a profile that pays by a key reaches its model (docs/profiles-v0.md §3.6), as the screens are told: where the
/// key is sent when that is not the vendor's own address, the model it starts on. Never the key.
public struct ProfileApiInfo: Decodable, Equatable, Sendable {
    public let baseUrl: String?
    public let model: String?
    /// The API its address speaks (`ApiWire`), for the agents that can speak any; nil for the others.
    public let wire: String?

    public init(baseUrl: String? = nil, model: String? = nil, wire: String? = nil) {
        self.baseUrl = baseUrl
        self.model = model
        self.wire = wire
    }
}

/// The API an address speaks (docs/profiles-v0.md §3.6.3).
public enum ApiWire: String, CaseIterable, Sendable, Identifiable {
    case chat, responses, messages

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .chat: "Chat Completions"
        case .responses: "Responses"
        case .messages: "Messages"
        }
    }

    /// The agents that can speak any of them; the others speak one alone, and are not asked.
    public static func asked(_ agent: String) -> Bool { ["opencode", "pi", "grok"].contains(agent) }
}

/// What `POST /profiles/models` said: the models to choose from, or why there are none.
public enum ProfileModelsAnswer: Decodable, Equatable, Sendable {
    /// `corrected`: the address the list came from, when it is not the one asked — the one asked with `/v1` added
    /// (user #836); the sheet takes it as its address.
    case models([String], corrected: String? = nil)
    /// The address answers with a web page, not the API.
    case page
    /// The address refused the key (401, 403).
    case refused(Int)
    /// The address keeps no list.
    case unlisted
    case status(Int)
    case unreachable(String)

    private enum Keys: String, CodingKey { case models, refused, unlisted, status, unreachable, page, baseUrl }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let list = try? c.decode([String].self, forKey: .models) { self = .models(list.filter { !$0.isEmpty }, corrected: try? c.decodeIfPresent(String.self, forKey: .baseUrl)) }
        else if (try? c.decode(Bool.self, forKey: .page)) == true { self = .page }
        else if let code = try? c.decode(Int.self, forKey: .refused) { self = .refused(code) }
        else if (try? c.decode(Bool.self, forKey: .unlisted)) == true { self = .unlisted }
        else if let code = try? c.decode(Int.self, forKey: .status) { self = .status(code) }
        else { self = .unreachable((try? c.decode(String.self, forKey: .unreachable)) ?? "") }
    }

    /// The models, or nil with what to say instead.
    public var models: [String]? { if case .models(let list, _) = self, !list.isEmpty { return list }; return nil }
    /// The address to use instead of the one asked (`/v1` added), when the service found the list there.
    public var corrected: String? { if case .models(_, let to) = self { return to }; return nil }

    /// It would not work as typed: not an API, the key refused, an error, or not there.
    public var failed: Bool {
        switch self { case .models, .unlisted: false; case .page, .refused, .status, .unreachable: true }
    }

    /// What the sheet says when there is no list.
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

/// A profile that pays by a key, as it is typed (docs/profiles-v0.md §3.6): its name when it is a new one, the key,
/// another address than the vendor's own, a model. The key is sealed by this Mac's gate for the address's site before
/// anything is sent.
public struct ApiKeyDraft: Equatable, Sendable {
    public var name = ""
    public var key = ""
    public var baseUrl = ""
    public var model = ""
    public var wire = ApiWire.chat

    public init(_ info: ProfileApiInfo? = nil) {
        baseUrl = info?.baseUrl ?? ""
        model = info?.model ?? ""
        wire = info?.wire.flatMap(ApiWire.init(rawValue:)) ?? .chat
    }

    /// OpenCode and Pi have no address of a vendor's own to fall back on.
    public static func needsAddress(_ agent: String) -> Bool { home(agent) == nil }
    /// The agents that speak any API have no model of their own at another address: theirs names one.
    public static func needsModel(_ agent: String) -> Bool { ApiWire.asked(agent) }
    /// The API to send with it; nil for an agent that speaks one alone.
    public func wire(for agent: String) -> String? { ApiWire.asked(agent) ? wire.rawValue : nil }

    /// Something in it is not as `info` has it: there is something to save.
    public func differs(from info: ProfileApiInfo?) -> Bool {
        let kept = ApiKeyDraft(info)
        return !cleanKey.isEmpty || cleanBaseUrl != kept.cleanBaseUrl || cleanModel != kept.cleanModel || wire != kept.wire
    }

    /// The vendor's own address for each agent that can pay by a key.
    public static func home(_ agent: String) -> String? {
        switch agent {
        case "claude-code": "https://api.anthropic.com"
        case "codex": "https://api.openai.com/v1"
        // Antigravity CLI on the Gemini API (`modelProvider: gemini`): what `GOOGLE_GEMINI_BASE_URL` is when unset.
        case "agy": "https://generativelanguage.googleapis.com"
        case "grok": "https://api.x.ai/v1"
        default: nil
        }
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var cleanKey: String { Self.trimmed(key) }
    public var cleanBaseUrl: String? { Self.trimmed(baseUrl).isEmpty ? nil : Self.trimmed(baseUrl) }
    public var cleanModel: String? { Self.trimmed(model).isEmpty ? nil : Self.trimmed(model) }

    /// The site the key is sealed for: the address it is sent to (`https://relay.example/api` → `https://relay.example/`).
    public func site(agent: String) -> String? {
        guard let said = cleanBaseUrl ?? Self.home(agent), let url = URLComponents(string: said), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty, url.user == nil, url.query == nil else { return nil }
        return "\(scheme)://\(host.lowercased())\(url.port.map { ":\($0)" } ?? "")/"
    }

    /// Why it cannot be saved yet, in the sheet's words; nil when it can, or nothing has been typed that is wrong.
    /// `kept`: the profile has a key already, on `keptSite` — none need be typed while the address stays there.
    public func problem(agent: String, keptSite: String? = nil) -> String? {
        if cleanBaseUrl != nil, site(agent: agent) == nil { return "The address must be http or https, with no user name and no parameters" }
        if !cleanKey.isEmpty, cleanKey.count < 8 || cleanKey.contains(where: \.isWhitespace) { return "This does not look like an API key" }
        if cleanKey.isEmpty, let keptSite, site(agent: agent) != keptSite { return "This address is on another site. The saved API key was encrypted for the old one, so enter the key again" }
        return nil
    }

    public func canSave(agent: String, new: Bool, keptSite: String? = nil) -> Bool {
        guard problem(agent: agent, keptSite: keptSite) == nil, site(agent: agent) != nil else { return false }
        if Self.needsModel(agent), cleanModel == nil { return false }
        if new { return !Self.trimmed(name).isEmpty && !cleanKey.isEmpty }
        return !cleanKey.isEmpty || keptSite != nil
    }
}

/// What can be copied from `Default` into a Claude Code profile of its own, or what such a profile holds
/// (docs/profiles-v0.md §3.8): names only. A node that does not know plugins or the status line yet says neither.
public struct ClaudeProfileCopyOptions: Decodable, Sendable, Equatable {
    public let skills: [String]
    public let mcpServers: [String]
    public let commands: [String]
    public let agents: [String]
    /// Installed plugins, by their key (`name@marketplace`).
    public let plugins: [String]
    public let instructions: Bool
    public let preferences: Bool
    public let statusLine: Bool

    public init(skills: [String] = [], mcpServers: [String] = [], commands: [String] = [], agents: [String] = [], plugins: [String] = [], instructions: Bool = false, preferences: Bool = false, statusLine: Bool = false) {
        self.skills = skills; self.mcpServers = mcpServers; self.commands = commands; self.agents = agents; self.plugins = plugins
        self.instructions = instructions; self.preferences = preferences; self.statusLine = statusLine
    }

    private enum Keys: String, CodingKey { case skills, mcpServers, commands, agents, plugins, instructions, preferences, statusLine }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        func list(_ key: Keys) -> [String] { (try? c.decode([String].self, forKey: key)) ?? [] }
        func flag(_ key: Keys) -> Bool { (try? c.decode(Bool.self, forKey: key)) ?? false }
        self.init(skills: list(.skills), mcpServers: list(.mcpServers), commands: list(.commands), agents: list(.agents), plugins: list(.plugins),
                  instructions: flag(.instructions), preferences: flag(.preferences), statusLine: flag(.statusLine))
    }

    /// The same as a selection: everything it holds, ticked.
    public var all: ClaudeProfileCopies {
        var copies = ClaudeProfileCopies()
        copies.skills = skills; copies.mcpServers = mcpServers; copies.commands = commands; copies.agents = agents; copies.plugins = plugins
        copies.instructions = instructions; copies.preferences = preferences; copies.statusLine = statusLine
        return copies
    }
}

/// `GET`/`PUT /profiles/claude-code/:id/copies`: what `Default` offers beside what the profile holds.
public struct ClaudeProfileCopyState: Decodable, Sendable, Equatable {
    public let options: ClaudeProfileCopyOptions
    public let held: ClaudeProfileCopyOptions
}

public struct ClaudeProfileCopies: Codable, Sendable, Equatable {
    public var skills: [String] = []
    public var mcpServers: [String] = []
    public var commands: [String] = []
    public var agents: [String] = []
    public var plugins: [String] = []
    public var instructions = false
    public var preferences = false
    public var statusLine = false
    public init() {}

    /// The lists, by kind: one place that names them all.
    public static var lists: [WritableKeyPath<ClaudeProfileCopies, [String]>] { [\.skills, \.mcpServers, \.commands, \.agents, \.plugins] }
    public static var flags: [WritableKeyPath<ClaudeProfileCopies, Bool>] { [\.instructions, \.preferences, \.statusLine] }

    public var isEmpty: Bool { Self.lists.allSatisfy { self[keyPath: $0].isEmpty } && Self.flags.allSatisfy { !self[keyPath: $0] } }

    /// What turns `held` into `self`: what to copy from `Default`, and what the profile gives up.
    public func change(from held: ClaudeProfileCopies) -> (add: ClaudeProfileCopies, remove: ClaudeProfileCopies) {
        var add = ClaudeProfileCopies(), remove = ClaudeProfileCopies()
        for list in Self.lists {
            let now = Set(self[keyPath: list]), before = Set(held[keyPath: list])
            add[keyPath: list] = self[keyPath: list].filter { !before.contains($0) }
            remove[keyPath: list] = held[keyPath: list].filter { !now.contains($0) }
        }
        for flag in Self.flags {
            add[keyPath: flag] = self[keyPath: flag] && !held[keyPath: flag]
            remove[keyPath: flag] = !self[keyPath: flag] && held[keyPath: flag]
        }
        return (add, remove)
    }
}

/// A plugin's key as it is read: its name, and the marketplace it came from.
public enum PluginKey {
    public static func parts(_ key: String) -> (name: String, market: String?) {
        guard let at = key.lastIndex(of: "@"), at != key.startIndex else { return (key, nil) }
        return (String(key[..<at]), String(key[key.index(after: at)...]))
    }
}

public struct AgentProfile: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    /// `subscription` or `api`.
    public let kind: String
    /// Who is signed in, as the agent's own files say; nil: nobody yet.
    public let account: String?
    /// Its own proxy (the password is never told, only that it has one); nil: this Mac's own way out.
    public let proxy: BrowserProxy?
    public let exit: ProfileExit?
    /// Its colour, by name (`ProfileColor`); nil for `Default`, which has none.
    public let color: String?
    /// A claude.ai session key is kept for its own browser (docs/profiles-v0.md §3.4); the key itself is never told.
    public let sessionKey: Bool?
    /// The device Claude Code says it is under this profile (§3.5); nil till it has run there.
    public let device: String?
    /// One that pays by a key (§3.6): where the key is sent, the model it starts on; nil: it signs in with an account.
    public let api: ProfileApiInfo?
    /// `false`: Claude Code's telemetry is off under it (docs/profiles-v0.md §3.7); nil: on.
    public let telemetry: Bool?
    public let isolated: Bool?
    public let workspace: String?
    /// What its browser and terminals reach straight, past its proxy (docs/profiles-v0.md §4.3); nil from a service
    /// before these rules.
    public let direct: [String]?
    public var hasSessionKey: Bool { sessionKey == true }
    public var telemetryOff: Bool { telemetry == false }
    public var paysByKey: Bool { kind == "api" }

    public var isDefault: Bool { id == "default" }
    /// Its colour as the screens draw it; nil for none, or one this app does not know yet.
    public var tint: ProfileColor? { color.flatMap(ProfileColor.init(rawValue:)) }

    public init(id: String, name: String, kind: String = "subscription", account: String? = nil, proxy: BrowserProxy? = nil, exit: ProfileExit? = nil, color: String? = nil, sessionKey: Bool? = nil, device: String? = nil, api: ProfileApiInfo? = nil, telemetry: Bool? = nil, isolated: Bool? = nil, workspace: String? = nil, direct: [String]? = nil) {
        self.direct = direct
        self.isolated = isolated
        self.workspace = workspace
        self.api = api
        self.telemetry = telemetry
        self.sessionKey = sessionKey
        self.device = device
        self.id = id
        self.name = name
        self.kind = kind
        self.account = account
        self.proxy = proxy
        self.exit = exit
        self.color = color
    }

    /// Where what runs under it leaves from, in a few words: `This Mac`; with a proxy of its own, where that proxy
    /// lets traffic out (`Tokyo 203.0.113.9`), or the proxy itself while that is not known (`proxy.example:8080`).
    public var way: String {
        guard let proxy else { return "This Mac" }
        return exit?.text ?? BrowserIdentityText.proxySite(proxy.server) ?? proxy.server
    }
}

/// A profile's `Direct` rules (docs/profiles-v0.md §4.3).
public enum ProfileDirect {
    /// What the service gives a profile that has no rules of its own: NetBird's service and its peers.
    public static let defaults = ["netbird.io", "*.netbird.io", "*.netbird.cloud", "100.64.0.0/10"]

    /// A failed save in words where the words are not the service's own: a node whose service does not have the route
    /// answers `{"error":"not found"}` (remote/app.ts; user #246, 2026-12-08: a rule added to another node's profile
    /// said only "not found"). Nil: say the error as it is.
    public static func problem(_ error: Error) -> String? {
        switch error as? DaemonError {
        case .notSupported, .http(status: 404, message: "not found"):
            return "AgentSwitch on that node can’t take Direct rules from another node yet. Update it, or change them on that node"
        default: return nil
        }
    }

    /// A rule as typed, tidied as the service keeps it (lower case, no dot at the end); nil when it is not one —
    /// a name, `*.` and a name, an IPv4 address, or an IPv4 CIDR. The service checks it again.
    public static func rule(_ said: String) -> String? {
        var r = said.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if r.hasSuffix(".") { r.removeLast() }
        guard !r.isEmpty, r.count <= 253 else { return nil }
        if let slash = r.firstIndex(of: "/") {
            let base = String(r[..<slash]), bits = String(r[r.index(after: slash)...])
            guard ipv4(base), let n = Int(bits), bits.count <= 2, n <= 32 else { return nil }
            return "\(base)/\(n)"
        }
        if r.allSatisfy({ $0.isNumber || $0 == "." }) { return ipv4(r) ? r : nil }
        let name = r.hasPrefix("*.") ? String(r.dropFirst(2)) : r
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }) else { return nil }
        }
        return r
    }

    private static func ipv4(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isNumber) && Int($0)! <= 255 }
    }
}

/// A profile in a line of a menu, and who is signed in to it.
public enum ProfileWords {
    /// `This Mac’s own` for `Default`, the account once somebody is signed in, `Not Signed In` till then; one that
    /// pays by a key: `API Key`, with where the key is sent when that is not the vendor's own (`API Key · relay.example`).
    public static func who(_ profile: AgentProfile) -> String {
        if profile.paysByKey {
            let host = profile.api?.baseUrl.flatMap { URLComponents(string: $0)?.host }
            return host.map { "API Key · \($0)" } ?? "API Key"
        }
        return profile.account ?? (profile.isDefault ? "This Mac’s own" : "Not Signed In")
    }

    /// A profile's line on its agent's page: who signs in or where the key goes, what is set apart, the way out.
    /// `API Key · relay.example.com · model-a · This Mac`, `Pi’s Own Settings · This Mac`.
    public static func detail(_ profile: AgentProfile, agent: String, onNode: Bool) -> String {
        let own = profile.isDefault && !profile.paysByKey && profile.account == nil
        return [own ? "\(agent)’s Own Settings" : who(profile), profile.paysByKey ? profile.api?.model : nil, profile.isolated == true ? "Isolated" : nil,
                profile.telemetryOff ? "Telemetry Off" : nil, way(profile, onNode: onNode)].compactMap { $0 }.joined(separator: " · ")
    }

    /// Where what runs under it leaves from, on the node it is on.
    public static func way(_ profile: AgentProfile, onNode: Bool) -> String { profile.proxy == nil && onNode ? "This Node" : profile.way }

    /// `work — work@example.com`.
    public static func line(_ profile: AgentProfile) -> String { "\(profile.name) — \(who(profile))" }
}

/// A claude.ai session key as it is typed (docs/profiles-v0.md §3.4): `sk-ant-sid01-…`. Pasted as a cookie
/// (`sessionKey=sk-ant-sid01-…`) it is taken down to the key.
public enum SessionKeyText {
    /// The site it is sealed for.
    public static let site = "claude.ai"

    public static func cleaned(_ typed: String) -> String {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("sessionKey=") { text.removeFirst("sessionKey=".count) }
        if let end = text.firstIndex(of: ";") { text = String(text[..<end]) }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
    }

    public static func valid(_ typed: String) -> Bool {
        cleaned(typed).range(of: #"^sk-ant-sid\d{2}-[A-Za-z0-9_-]{20,400}$"#, options: .regularExpression) != nil
    }

    /// What is wrong with what is typed so far; nil: nothing yet, or nothing.
    public static func problem(_ typed: String) -> String? {
        let text = cleaned(typed)
        if text.isEmpty || valid(typed) { return nil }
        if text.hasPrefix("sk-ant-api") { return "This is an API key, not a claude.ai session key" }
        if text.hasPrefix("sk-ant-oat") { return "This is a token from claude setup-token, not a claude.ai session key" }
        // Still being typed: nothing is said until it could not become one.
        if "sk-ant-sid".hasPrefix(text) || (text.hasPrefix("sk-ant-sid") && text.count < 40) { return nil }
        return "A session key starts with sk-ant-sid"
    }
}

public struct AgentProfiles: Decodable, Equatable, Sendable {
    /// The one last chosen for a new terminal: what the next new terminal is offered first (docs/profiles-v0.md §3.3).
    public let current: String
    public let profiles: [AgentProfile]
    /// There is something to choose between: more than the Mac's own.
    public var several: Bool { profiles.count > 1 }
    /// What a new terminal is offered first: the one last chosen, while it is still there.
    public var offered: AgentProfile? { profiles.first { $0.id == current } ?? profiles.first }
    /// More than `Default` can be made for this agent.
    public let creatable: Bool
    /// The ways a new profile of this agent can sign in (`subscription`, `api`); nil from a service that does not say
    /// (an older one: an account only).
    public let kinds: [String]?
    public var newKinds: [String] { kinds ?? (creatable ? ["subscription"] : []) }
    /// `Default` can be given an address and a key; nil: it cannot, or the service is from before it.
    public let defaultKey: Bool?

    public init(current: String, profiles: [AgentProfile], creatable: Bool, kinds: [String]? = nil, defaultKey: Bool? = nil) {
        self.defaultKey = defaultKey
        self.current = current
        self.profiles = profiles
        self.creatable = creatable
        self.kinds = kinds
    }
}

extension DaemonClient {
    private struct ProfilesReply: Decodable { let agents: [String: AgentProfiles] }

    /// Every agent's profiles, by the agent's id (`claude-code`, `codex`…).
    public func profiles() async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("GET", "/profiles")).agents
    }

    public func setCurrentProfile(agent: String, id: String) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("POST", "/profiles/current", body: try JSONEncoder().encode(["agent": agent, "id": id]))).agents
    }

    public func claudeProfileCopyOptions() async throws -> ClaudeProfileCopyOptions {
        try decode(ClaudeProfileCopyOptions.self, try await call("GET", "/profiles/claude-code/copy-options"))
    }

    /// What `Default` offers and what the profile holds; only a profile with its own configuration has an answer.
    public func claudeProfileCopies(id: String) async throws -> ClaudeProfileCopyState {
        try decode(ClaudeProfileCopyState.self, try await call("GET", "/profiles/claude-code/\(Self.segment(id))/copies"))
    }

    /// More copied from `Default` (`add`), and what is named given up (`remove`); what the profile holds afterwards.
    public func changeClaudeProfileCopies(id: String, add: ClaudeProfileCopies, remove: ClaudeProfileCopies) async throws -> ClaudeProfileCopyState {
        struct Body: Encodable { let add: ClaudeProfileCopies; let remove: ClaudeProfileCopies }
        return try decode(ClaudeProfileCopyState.self, try await call("PUT", "/profiles/claude-code/\(Self.segment(id))/copies", body: try JSONEncoder().encode(Body(add: add, remove: remove)), timeout: 60))
    }

    /// `telemetry`: false to have Claude Code's telemetry off under it from the start (docs/profiles-v0.md §3.7); nil,
    /// the agent's own — only Claude Code's is this service's to turn off, and another agent is sent no word of it.
    /// `copyCodex`: what of the node's own Codex a new Codex account profile is given a copy of (it has a folder all
    /// its own): names from `codexProfileCopyOptions`.
    public func createProfile(agent: String, name: String, kind: String = "subscription", telemetry: Bool? = nil, sharedSkills: [String] = [], copyFromDefault: ClaudeProfileCopies? = nil, copyCodex: [String]? = nil) async throws -> [String: AgentProfiles] {
        struct Body: Encodable { let agent: String; let name: String; let kind: String; let telemetry: Bool?; let sharedSkills: [String]; let copyFromDefault: ClaudeProfileCopies?; let copyCodex: [String]? }
        return try decode(ProfilesReply.self, try await call("POST", "/profiles", body: try JSONEncoder().encode(Body(agent: agent, name: name, kind: kind, telemetry: telemetry, sharedSkills: sharedSkills, copyFromDefault: copyFromDefault, copyCodex: copyCodex)))).agents
    }

    /// What of the node's own Codex there is to copy into a new profile (`config.toml`, `AGENTS.md`, `skills`, …).
    public func codexProfileCopyOptions() async throws -> [String] {
        struct Reply: Decodable { let items: [String] }
        return try decode(Reply.self, try await call("GET", "/profiles/codex/copy-options")).items
    }

    private struct ApiBody: Encodable { let key: String?; let baseUrl: String?; let model: String?; let wire: String? }

    /// A new profile that pays by a key (§3.6): `ciphertext` is the key sealed for the site it is sent to.
    /// `copyCodex`: a Codex one has a folder of its own (user #858), given a copy of these of the Mac's own Codex.
    public func createKeyProfile(agent: String, name: String, ciphertext: String, baseUrl: String?, model: String?, wire: String? = nil, telemetry: Bool? = nil, sharedSkills: [String] = [], copyFromDefault: ClaudeProfileCopies? = nil, copyCodex: [String]? = nil) async throws -> [String: AgentProfiles] {
        struct Body: Encodable { let agent: String; let name: String; let kind = "api"; let api: ApiBody; let telemetry: Bool?; let sharedSkills: [String]; let copyFromDefault: ClaudeProfileCopies?; let copyCodex: [String]? }
        return try decode(ProfilesReply.self, try await call("POST", "/profiles", body: try JSONEncoder().encode(Body(agent: agent, name: name, api: ApiBody(key: ciphertext, baseUrl: baseUrl, model: model, wire: wire), telemetry: telemetry, sharedSkills: sharedSkills, copyFromDefault: copyFromDefault, copyCodex: copyCodex)))).agents
    }

    /// A Codex profile made before profiles had folders of their own, given one (user #858): each link replaced by a
    /// copy of `carry`, its threads moved into its own sessions. `endTerminals`: those running under it ended first.
    /// Says how many threads were moved.
    public func isolateCodexProfile(id: String, carry: [String], endTerminals: Bool = false) async throws -> (moved: Int, agents: [String: AgentProfiles]) {
        struct Body: Encodable { let carry: [String]; let endTerminals: Bool }
        struct Reply: Decodable { let moved: Int; let agents: [String: AgentProfiles] }
        let r = try decode(Reply.self, try await call("POST", "/profiles/codex/\(Self.segment(id))/isolate", body: try JSONEncoder().encode(Body(carry: carry, endTerminals: endTerminals)), timeout: 60))
        return (r.moved, r.agents)
    }

    /// The models to choose from for a key (`POST /profiles/models`): `ciphertext`, a key just sealed for the address's
    /// site; nil: the one profile `id` keeps. What the address said, or, for Antigravity, the program's own model ids
    /// under a key (what its `--model` takes).
    public func profileModels(agent: String, id: String?, ciphertext: String?, baseUrl: String?, wire: String? = nil) async throws -> ProfileModelsAnswer {
        struct Body: Encodable { let agent: String; let profile: String?; let key: String?; let baseUrl: String?; let wire: String? }
        return try decode(ProfileModelsAnswer.self, try await call("POST", "/profiles/models", body: try JSONEncoder().encode(Body(agent: agent, profile: ciphertext == nil ? id : nil, key: ciphertext, baseUrl: baseUrl, wire: wire)), timeout: 30))
    }

    /// Claude Code's telemetry under a profile, for the terminals started under it from now on (§3.7).
    public func setProfileTelemetry(agent: String, id: String, on: Bool) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/telemetry", body: try JSONEncoder().encode(["on": on]))).agents
    }

    /// A profile's address and model from now on, and its key when one is given (nil: the one it has).
    public func setProfileApi(agent: String, id: String, ciphertext: String?, baseUrl: String?, model: String?, wire: String? = nil) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/api", body: try JSONEncoder().encode(ApiBody(key: ciphertext, baseUrl: baseUrl, model: model, wire: wire)), timeout: 45)).agents
    }

    /// `Default` back to the agent's own sign-in, its key, address and model forgotten (docs/profiles-v0.md §3.6.4).
    public func clearDefaultApi(agent: String) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/default/api", body: try JSONEncoder().encode(["off": true]))).agents
    }

    /// A profile's name from now on (docs/profiles-v0.md §3.3): the same rules as when it is made.
    public func renameProfile(agent: String, id: String, name: String) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/name", body: try JSONEncoder().encode(["name": name]))).agents
    }

    /// A profile's colour from now on; the terminals open under it change their dot with it.
    public func setProfileColor(agent: String, id: String, color: ProfileColor) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/color", body: try JSONEncoder().encode(["color": color.rawValue]))).agents
    }

    /// A profile's own proxy from now on (nil: none, this Mac's own way out). It is checked at once: `problem` is why it
    /// let nothing out, when it did not — it is kept all the same.
    public func setProfileProxy(agent: String, id: String, proxy: BrowserProxyRequest?) async throws -> (agents: [String: AgentProfiles], problem: String?) {
        struct None: Encodable { let server: String? = nil
            func encode(to encoder: Encoder) throws { var c = encoder.container(keyedBy: Key.self); try c.encodeNil(forKey: .server) }
            enum Key: String, CodingKey { case server } }
        let body = try proxy.map { try JSONEncoder().encode($0) } ?? JSONEncoder().encode(None())
        return try profileExitReply(try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/proxy", body: body, timeout: 30))
    }

    /// A profile's `Direct` rules from now on (docs/profiles-v0.md §4.3): names, `*.` and a name, IPv4 addresses and
    /// CIDRs its browser and terminals reach straight; nil: back to the default (`ProfileDirect.defaults`).
    public func setProfileDirect(agent: String, id: String, rules: [String]?) async throws -> [String: AgentProfiles] {
        struct Body: Encodable { let rules: [String]?
            func encode(to encoder: Encoder) throws { var c = encoder.container(keyedBy: Key.self); try c.encode(rules, forKey: .rules) }
            enum Key: String, CodingKey { case rules } }
        return try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/direct", body: try JSONEncoder().encode(Body(rules: rules)))).agents
    }

    /// A profile's claude.ai session key from now on, a ciphertext sealed for claude.ai (nil: forgotten). Its own
    /// browser is signed in to claude.ai with it (docs/profiles-v0.md §3.4).
    public func setProfileSessionKey(agent: String, id: String, ciphertext: String?) async throws -> [String: AgentProfiles] {
        struct Body: Encodable { let key: String?
            func encode(to encoder: Encoder) throws { var c = encoder.container(keyedBy: Key.self); try c.encode(key, forKey: .key) }
            enum Key: String, CodingKey { case key } }
        return try decode(ProfilesReply.self, try await call("PUT", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/session-key", body: try JSONEncoder().encode(Body(key: ciphertext)), timeout: 30)).agents
    }

    /// Where a profile's proxy lets traffic out, asked now.
    public func checkProfileExit(agent: String, id: String) async throws -> (agents: [String: AgentProfiles], problem: String?) {
        try profileExitReply(try await call("POST", "/profiles/\(Self.segment(agent))/\(Self.segment(id))/check", timeout: 30))
    }

    private func profileExitReply(_ data: Data) throws -> (agents: [String: AgentProfiles], problem: String?) {
        struct Reply: Decodable { let agents: [String: AgentProfiles]; let problem: String? }
        let reply = try decode(Reply.self, data)
        return (reply.agents, reply.problem)
    }

    public func deleteProfile(agent: String, id: String) async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("DELETE", "/profiles/\(Self.segment(agent))/\(Self.segment(id))")).agents
    }

    public func resetDefaultClaudeIdentity() async throws -> [String: AgentProfiles] {
        try decode(ProfilesReply.self, try await call("POST", "/profiles/claude-code/default/reset-identity")).agents
    }
}
