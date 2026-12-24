import Foundation

/// Clash Integration from the phone (docs/clash-v0.md §7, §9): the subscription AgentSwitch works from, the nodes
/// chosen for Claude and for OpenAI in their order, the addresses that go direct — and what the Mac's service found
/// of Clash Verge and of the core it runs: whether it is on AgentSwitch's subscription, and what each service's group
/// uses now. The same models as the Mac's page (`AgentSwitchMacCore/Agents/ClashIntegration.swift`).
public enum ClashService: String, CaseIterable, Sendable {
    /// `grok`, `agy` (2026-11-26, user #508): Grok Build and the Antigravity CLI have rules of their own.
    case claude, openai, grok, agy

    public var title: String {
        switch self {
        case .claude: "Claude"
        case .openai: "OpenAI"
        case .grok: "Grok"
        case .agy: "Antigravity"
        }
    }
}

public struct ClashServiceNodes: Codable, Equatable, Sendable {
    /// Nodes by name, the first preferred.
    public var nodes: [String]

    public init(nodes: [String] = []) { self.nodes = nodes }
}

/// A rule template (docs/clash-v0.md §7.7): a set of rules that go one way, put on with a switch.
public enum ClashTemplate: String, CaseIterable, Sendable {
    /// Domestic and local traffic goes direct.
    case domestic
    /// Ads and trackers are rejected.
    case block

    public var title: String { self == .domestic ? "Domestic & Local Direct" : "Block Ads & Trackers" }
}

public struct ClashTemplateSetting: Codable, Equatable, Sendable {
    public var on: Bool
    /// The user's own rules, a line each; nil: the template as it is built in.
    public var rules: [String]?

    public init(on: Bool = false, rules: [String]? = nil) {
        self.on = on
        self.rules = rules
    }

    private enum CodingKeys: String, CodingKey { case on, rules }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(on, forKey: .on)
        try c.encode(rules, forKey: .rules)   // null is said, not left out
    }
}

public struct ClashTemplates: Codable, Equatable, Sendable {
    public var domestic: ClashTemplateSetting
    public var block: ClashTemplateSetting

    public init(domestic: ClashTemplateSetting = .init(), block: ClashTemplateSetting = .init()) {
        self.domestic = domestic
        self.block = block
    }

    public subscript(template: ClashTemplate) -> ClashTemplateSetting {
        get { template == .domestic ? domestic : block }
        set { if template == .domestic { domestic = newValue } else { block = newValue } }
    }
}

/// The DNS template (docs/clash-v0.md §7.8): on, the subscription handed over has it under `dns:` in place of its own.
public struct ClashDNSSetting: Codable, Equatable, Sendable {
    public var on: Bool
    /// The user's own text (YAML, what goes under `dns:`); nil: the built-in one.
    public var text: String?

    public init(on: Bool = false, text: String? = nil) {
        self.on = on
        self.text = text
    }

    private enum CodingKeys: String, CodingKey { case on, text }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(on, forKey: .on)
        try c.encode(text, forKey: .text)   // null is said, not left out
    }
}

/// The DNS template as it stands: on or off, whether its text is the user's own, and whether Clash Verge has its own
/// DNS settings on — the core then takes those, and this changes nothing.
public struct ClashDNSState: Decodable, Equatable, Sendable {
    public let on: Bool
    public let custom: Bool
    public let overridden: Bool
}

/// The DNS template's text as it is in use, to edit it.
public struct ClashDNSText: Decodable, Equatable, Sendable {
    public let text: String
    public let custom: Bool

    public init(text: String, custom: Bool) {
        self.text = text
        self.custom = custom
    }
}

public struct ClashSettings: Codable, Equatable, Sendable {
    public var claude: ClashServiceNodes
    public var openai: ClashServiceNodes
    public var grok: ClashServiceNodes
    public var agy: ClashServiceNodes
    public var direct: [String]
    /// The subscription is fetched again after this many hours; 0: only when asked.
    public var autoUpdateHours: Int
    public var templates: ClashTemplates
    /// The subscription's default group is called `Manual` in what Clash Verge is handed.
    public var renameDefault: Bool
    public var dns: ClashDNSSetting
    /// What Clash Verge is handed keeps the subscription's nodes alone: AgentSwitch's groups and rules are all there is,
    /// and the domestic template is on while this is (docs/clash-v0.md §7.11).
    public var ownRules: Bool
    /// A change to the subscription's text is loaded into the running core by AgentSwitch itself, without waiting for
    /// Clash Verge to fetch it (docs/clash-v0.md §7.12).
    public var applyNow: Bool

    /// The intervals offered (the service takes no other).
    public static let updateHours = [0, 1, 6, 12, 24]

    public init(claude: ClashServiceNodes = .init(), openai: ClashServiceNodes = .init(), grok: ClashServiceNodes = .init(), agy: ClashServiceNodes = .init(),
                direct: [String] = [], autoUpdateHours: Int = 24,
                templates: ClashTemplates = .init(), renameDefault: Bool = false, dns: ClashDNSSetting = .init(), ownRules: Bool = false, applyNow: Bool = false) {
        self.claude = claude
        self.openai = openai
        self.grok = grok
        self.agy = agy
        self.direct = direct
        self.autoUpdateHours = autoUpdateHours
        self.templates = templates
        self.renameDefault = renameDefault
        self.dns = dns
        self.ownRules = ownRules
        self.applyNow = applyNow
    }

    private enum CodingKeys: String, CodingKey { case claude, openai, grok, agy, direct, autoUpdateHours, templates, renameDefault, dns, ownRules, applyNow }

    /// A Mac from before §7.11 says nothing of `ownRules`: off; one from before §7.12 nothing of `applyNow`: off;
    /// one from before `grok` and `agy` nothing of them: none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(claude: try c.decode(ClashServiceNodes.self, forKey: .claude), openai: try c.decode(ClashServiceNodes.self, forKey: .openai),
                  // A Mac from before them (not yet updated) has none.
                  grok: try c.decodeIfPresent(ClashServiceNodes.self, forKey: .grok) ?? .init(), agy: try c.decodeIfPresent(ClashServiceNodes.self, forKey: .agy) ?? .init(),
                  direct: try c.decode([String].self, forKey: .direct), autoUpdateHours: try c.decode(Int.self, forKey: .autoUpdateHours),
                  templates: try c.decode(ClashTemplates.self, forKey: .templates), renameDefault: try c.decode(Bool.self, forKey: .renameDefault),
                  dns: try c.decode(ClashDNSSetting.self, forKey: .dns), ownRules: try c.decodeIfPresent(Bool.self, forKey: .ownRules) ?? false,
                  applyNow: try c.decodeIfPresent(Bool.self, forKey: .applyNow) ?? false)
    }

    public subscript(service: ClashService) -> ClashServiceNodes {
        get {
            switch service {
            case .claude: claude
            case .openai: openai
            case .grok: grok
            case .agy: agy
            }
        }
        set {
            switch service {
            case .claude: claude = newValue
            case .openai: openai = newValue
            case .grok: grok = newValue
            case .agy: agy = newValue
            }
        }
    }
}

/// A node set the subscription names by link, which AgentSwitch fetches too.
public struct ClashSourceProvider: Decodable, Equatable, Sendable {
    public let name: String
    public let host: String
    public let nodes: Int
    public let error: String?
}

public struct ClashTraffic: Decodable, Equatable, Sendable {
    /// Bytes used, of how many; when it ends (ms), if the subscription service says.
    public let used: Double
    public let total: Double
    public let expire: Double?
}

public struct ClashSource: Decodable, Equatable, Sendable {
    /// `link` or `file`.
    public let kind: String
    public let name: String
    /// Where a link goes (its host; the rest is never told).
    public let host: String?
    public let updatedAt: Double
    public let nodes: Int
    public let providers: [ClashSourceProvider]
    /// The last fetch did not work; what is kept is the one before.
    public let error: String?
    public let traffic: ClashTraffic?
}

/// One of the subscriptions worked from (docs/clash-v0.md §10): a link or a file with its own name and its own
/// interval.
public struct ClashSubscription: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    /// `link` or `file`.
    public let kind: String
    public let name: String
    public let host: String?
    public let updatedAt: Double
    public let nodes: Int
    public let providers: [ClashSourceProvider]
    public let error: String?
    public let traffic: ClashTraffic?
    /// Fetched again after this many hours; 0: only when asked.
    public let hours: Int

    /// Where it comes from, in a word: a link's host, `File` for a file.
    public var origin: String { kind == "link" ? (host ?? name) : "File" }
}

/// A node in the table of them all: its name as Clash has it, the subscription it is of, whether it is switched off.
public struct ClashNode: Decodable, Equatable, Sendable, Identifiable {
    public let name: String
    public let sub: String
    public let type: String
    public let off: Bool
    public var id: String { name }
}

public struct ClashServiceState: Decodable, Equatable, Sendable {
    /// Its two groups by the names they have in Clash.
    public let group: String
    public let auto: String
    /// The core has this service's groups from AgentSwitch: what its group uses can be picked from here.
    public let live: Bool
    /// What its group uses now (a node, or the automatic group's name), and what the automatic one uses.
    public let now: String?
    public let autoNow: String?
    /// Chosen nodes the subscription no longer has.
    public let missing: [String]

    /// The group follows the automatic one.
    public var automatic: Bool { live && now == auto }
}

/// A rule template as it stands: on or off, whether its rules are the user's own, how many are in use.
public struct ClashTemplateState: Decodable, Equatable, Sendable {
    public let on: Bool
    public let custom: Bool
    public let count: Int
}

/// A template's rules as they are in use, to edit them.
public struct ClashTemplateRules: Decodable, Equatable, Sendable {
    public let rules: [String]
    public let custom: Bool

    public init(rules: [String], custom: Bool) {
        self.rules = rules
        self.custom = custom
    }
}

/// One line of the routing check (docs/clash-v0.md §7.9): a kind of traffic, the name tried for it, what it should do
/// and what the running core did with it.
public struct ClashCheckRow: Decodable, Equatable, Sendable, Identifiable {
    public struct Expect: Decodable, Equatable, Sendable {
        /// `group`, `direct` or `reject`.
        public let kind: String
        public let group: String?
    }

    public struct Exit: Decodable, Equatable, Sendable {
        public let ip: String
        public let loc: String
    }

    public struct Observed: Decodable, Equatable, Sendable {
        /// `proxied`, `direct`, `rejected`, or `unknown` (the core listed nothing: the node did not answer).
        public let outcome: String
        /// The rule that matched, as the core names it.
        public let rule: String?
        /// The way out, from the group the rule names down to the node.
        public let path: [String]
        /// Where the far end saw it come from, where that was asked.
        public let exit: Exit?
        public let ms: Int?
    }

    public let id: String
    public let title: String
    public let host: String
    /// nil: nothing is asked of this kind here (its template is off); it is shown for what it is.
    public let expect: Expect?
    public let observed: Observed
    public let ok: Bool?

    /// What happened, in a line: `RuleSet as-claude → Claude → Claude自动选择 → 日本家宽-02`, `Rejected`, `No Answer`.
    public var route: String {
        switch observed.outcome {
        case "rejected": return "Rejected"
        case "unknown": return "No Answer"
        default: return ([observed.rule].compactMap { $0 } + observed.path).joined(separator: " → ")
        }
    }

    /// Where the far end saw it come from and how long it took: `JP 126.36.1.2 · 362 ms`; nil where it was not asked.
    public var seen: String? {
        guard let exit = observed.exit else { return nil }
        return ([exit.loc, exit.ip].filter { !$0.isEmpty }.joined(separator: " ")) + (observed.ms.map { " · \($0) ms" } ?? "")
    }

    /// What it should have done, said when it did not; nil when it did, or nothing was asked.
    public var problem: String? {
        guard ok == false, let expect else { return nil }
        let should = expect.kind == "group" ? "应该走 \(expect.group ?? "") 这一组" : expect.kind == "direct" ? "应该直连" : "应该被拦截"
        return observed.outcome == "unknown" ? "\(should)，但内核没有列出这条连接（节点没有回应，或没有连上）" : "\(should)，实际不是"
    }
}

public struct ClashProfile: Decodable, Equatable, Sendable, Identifiable {
    public let uid: String
    public let name: String
    public let type: String
    public var id: String { uid }
}

/// What this phone's Stash or Clash takes the subscription by (docs/clash-v0.md §12): the address at each of the Mac's
/// addresses a phone can reach.
public struct ClashPhone: Decodable, Equatable, Sendable {
    public struct Link: Decodable, Equatable, Sendable, Identifiable {
        /// `lan` or `tailnet`.
        public let kind: String
        public let url: String
        public var id: String { url }
        /// The Mac's address in it (`192.168.1.20`), for telling the links apart.
        public var host: String { URLComponents(string: url)?.host ?? "" }
        public var title: String { kind == "tailnet" ? "Tailscale" : "Wi-Fi" }
        /// What opens Stash (or another Clash) with the address to take the subscription from.
        public var install: URL? {
            // The address is one value of this one: every `&`, `=` and `?` in it is escaped.
            URL(string: "clash://install-config?url=\(url.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")&name=AgentSwitch")
        }
    }
    public let on: Bool
    public let listening: Bool
    public let links: [Link]
    public let problem: String?

    /// Picks the best subscription link for the phone's current connection to this Mac (#5210):
    /// 1. Exact host match against `endpoint.host` (case-insensitive, IPv6 brackets stripped)
    /// 2. Same network kind (`tailnet` if `endpoint.kind == .tailnet` or Tailscale host; else `lan`)
    /// 3. Fallback to first link.
    public func preferredLink(for endpoint: APIEndpoint?) -> Link? {
        guard !links.isEmpty else { return nil }
        if let endpoint {
            let currentHost = Self.normalizeHost(endpoint.host)
            if !currentHost.isEmpty, let exact = links.first(where: { Self.normalizeHost($0.host) == currentHost }) {
                return exact
            }
            let wantKind = (endpoint.kind == .tailnet || Self.isTailscaleHost(currentHost)) ? "tailnet" : "lan"
            if let sameKind = links.first(where: { $0.kind == wantKind }) {
                return sameKind
            }
        }
        return links.first
    }

    /// Remaining links outside the auto-selected primary link, preserving server order (#5210).
    public func otherLinks(excluding primary: Link?) -> [Link] {
        guard let primary else { return links }
        return links.filter { $0.id != primary.id }
    }

    private static func normalizeHost(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
    }

    private static func isTailscaleHost(_ normalizedHost: String) -> Bool {
        if normalizedHost.hasSuffix(".ts.net") || normalizedHost.hasPrefix("fd7a:115c:a1e0:") { return true }
        let parts = normalizedHost.split(separator: ".")
        if parts.count == 4, parts[0] == "100", let second = Int(parts[1]), (64...127).contains(second) { return true }
        return false
    }
}

public struct ClashView: Decodable, Equatable, Sendable {
    /// Clash Verge is on this Mac; its core answers.
    public let found: Bool
    public let running: Bool
    public let version: String?
    public let tun: Bool?
    public let source: ClashSource?
    /// Every node that can be used, by name.
    public let nodes: [String]
    /// Each subscription, every node of them with the ones switched off, and whether there are several (§10). nil
    /// from a Mac that knows of one subscription alone (not yet updated).
    public let subscriptions: [ClashSubscription]?
    public let table: [ClashNode]?
    public let together: Bool?

    /// The Mac keeps several subscriptions (§10); one that does not has the one, replaced or removed.
    public var keepsSeveral: Bool { subscriptions != nil }

    /// The groups and the rules are AgentSwitch's alone: asked for, or there are several subscriptions.
    public var ownRules: Bool { settings.ownRules || together == true }
    /// Clash Verge's own subscriptions, to import one.
    public let profiles: [ClashProfile]
    public let settings: ClashSettings
    private let services: [String: ClashServiceState]
    private let templates: [String: ClashTemplateState]
    /// The subscription's default group, which can be called `Manual`; nil: it has none such, or has a `Manual`.
    public let defaultGroup: String?
    public let dns: ClashDNSState
    /// The core runs the subscription AgentSwitch makes; it is the one made now (else Clash Verge fetches it again).
    public let active: Bool
    public let upToDate: Bool
    /// When Clash Verge last fetched it (ms); nil: not since the service started.
    public let fetchedAt: Double?
    /// With `applyNow` on: what the core said of the subscription it would not load; nil: it took it, or there was
    /// nothing to load (and a Mac from before §7.12 says nothing).
    public let applyProblem: String?
    /// nil from a Mac from before §12.
    public let phone: ClashPhone?
    /// With only AgentSwitch's rules, its `Manual` group to pick a node of (user #300); nil otherwise, and from a
    /// Mac from before it.
    public let manual: ClashManual?
    /// Live `Selector` proxy groups from the running core outside AgentSwitch's per-service groups and `Manual`
    /// (when `manual` is shown); empty from a Mac before #5045.
    public let groups: [ClashGroup]

    private enum CodingKeys: String, CodingKey {
        case found, running, version, tun, source, nodes, subscriptions, table, together, profiles, settings, services,
             templates, defaultGroup, dns, active, upToDate, fetchedAt, applyProblem, phone, manual, groups
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        found = try c.decode(Bool.self, forKey: .found)
        running = try c.decode(Bool.self, forKey: .running)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        tun = try c.decodeIfPresent(Bool.self, forKey: .tun)
        source = try c.decodeIfPresent(ClashSource.self, forKey: .source)
        nodes = try c.decode([String].self, forKey: .nodes)
        subscriptions = try c.decodeIfPresent([ClashSubscription].self, forKey: .subscriptions)
        table = try c.decodeIfPresent([ClashNode].self, forKey: .table)
        together = try c.decodeIfPresent(Bool.self, forKey: .together)
        profiles = try c.decode([ClashProfile].self, forKey: .profiles)
        settings = try c.decode(ClashSettings.self, forKey: .settings)
        services = try c.decode([String: ClashServiceState].self, forKey: .services)
        templates = try c.decode([String: ClashTemplateState].self, forKey: .templates)
        defaultGroup = try c.decodeIfPresent(String.self, forKey: .defaultGroup)
        dns = try c.decode(ClashDNSState.self, forKey: .dns)
        active = try c.decode(Bool.self, forKey: .active)
        upToDate = try c.decode(Bool.self, forKey: .upToDate)
        fetchedAt = try c.decodeIfPresent(Double.self, forKey: .fetchedAt)
        applyProblem = try c.decodeIfPresent(String.self, forKey: .applyProblem)
        phone = try c.decodeIfPresent(ClashPhone.self, forKey: .phone)
        manual = try c.decodeIfPresent(ClashManual.self, forKey: .manual)
        groups = try c.decodeIfPresent([ClashGroup].self, forKey: .groups) ?? []
    }

    public func state(_ service: ClashService) -> ClashServiceState? { services[service.rawValue] }

    public func state(_ template: ClashTemplate) -> ClashTemplateState? { templates[template.rawValue] }

    /// What is still to do, in order; empty when nothing is. Said from the phone: Clash Verge is on the Mac, and
    /// adding AgentSwitch's subscription to it is done there (the address it takes it by works on the Mac alone).
    public var todo: [String] {
        guard found else { return ["Mac 上没有找到 Clash Verge"] }
        guard running else { return ["Mac 上的 Clash Verge 没有在运行：在 Mac 上打开它"] }
        var steps: [String] = []
        if source == nil { steps.append("先在下面添加一份订阅：一条链接、一个文件，或者从 Clash Verge 导入") }
        else if !active { steps.append("在 Mac 的 Clash Verge 里添加并切换到 AgentSwitch 订阅（Mac 上 AgentSwitch 的 Clash 页有一键添加）") }
        else if !upToDate {
            if let applyProblem { steps.append("内核没有接受新的订阅：\(applyProblem)") }
            else { steps.append("订阅的正文变了（分组、规则集或 DNS）：在 Mac 的 Clash Verge 里更新一次 AgentSwitch 订阅，或者等它自己来取（每小时一次）") }
        }
        if tun == false { steps.append("打开 Mac 上 Clash Verge 的 TUN 模式") }
        return steps
    }

    /// The state in a word: `Not Found`, `Not Running`, `Set Up` while something is still to do, else `Running`.
    public var word: String { !found ? "Not Found" : !running ? "Not Running" : todo.isEmpty ? "Running" : "Set Up" }
}

/// AgentSwitch's own `Manual` group, where everything else goes with only its rules: what it uses now (a node, or
/// `auto`), what `auto` uses, and what it can use. `live`: the core has it, so it can be picked in from here.
public struct ClashManual: Decodable, Equatable, Sendable {
    public let live: Bool
    public let now: String?
    public let autoNow: String?
    public let auto: String
    public let members: [String]

    public init(live: Bool, now: String?, autoNow: String?, auto: String, members: [String]) {
        self.live = live; self.now = now; self.autoNow = autoNow; self.auto = auto; self.members = members
    }

    /// The nodes it can use, without its automatic choice (offered on a line of its own).
    public var nodes: [String] { members.filter { $0 != auto } }
    public var automatic: Bool { now == auto }
}

/// Any live `Selector` group in the running Clash core outside AgentSwitch's per-service groups and `Manual` (#5045).
public struct ClashGroup: Decodable, Equatable, Sendable, Identifiable {
    public let name: String
    public let now: String?
    public let members: [String]
    public var id: String { name }

    public init(name: String, now: String?, members: [String]) {
        self.name = name; self.now = now; self.members = members
    }
}

/// The page's short words (docs/ui-v0.md §7.2.7: a unit that starts with a digit is written as it is).
public enum ClashText {
    /// How long a call that fetches from the subscription service may take (the service gives each fetch 30 s).
    public static let fetchTimeout: TimeInterval = 100

    /// `428 ms`; `Timeout` for a node that did not answer; nothing for one not tried.
    public static func delay(_ tried: Int??) -> String {
        guard let tried else { return "" }
        return tried.map { "\($0) ms" } ?? "Timeout"
    }

    /// `12.3 / 100 GB`, and when it ends if that is said.
    public static func traffic(_ traffic: ClashTraffic, calendar: Calendar = .current) -> String {
        let gb = 1_073_741_824.0
        let number = { (bytes: Double) -> String in
            let value = bytes / gb
            return value >= 100 || value == value.rounded() ? String(Int(value.rounded())) : String(format: "%.1f", value)
        }
        var text = "\(number(traffic.used)) / \(number(traffic.total)) GB"
        if let expire = traffic.expire {
            let day = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: expire / 1000))
            text += " · Expires \(day.year ?? 0)/\(day.month ?? 0)/\(day.day ?? 0)"
        }
        return text
    }

    /// `1 h`, `24 h`; `Off` for never.
    public static func interval(hours: Int) -> String { hours == 0 ? "Off" : "\(hours) h" }

    /// `42 Nodes`, `1 Node`.
    public static func nodes(_ count: Int) -> String { count == 1 ? "1 Node" : "\(count) Nodes" }

    /// What the table of nodes shows: one subscription's alone where one is picked (nil: all), and those whose name has
    /// what is searched for, whatever its case.
    public static func filtered(_ table: [ClashNode], subscription: String?, search: String) -> [ClashNode] {
        let wanted = search.trimmingCharacters(in: .whitespaces)
        return table.filter { node in
            (subscription == nil || node.sub == subscription) && (wanted.isEmpty || node.name.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil)
        }
    }

    /// `47 Nodes`, and how many are switched off when any is: `47 Nodes · 3 Off`.
    public static func nodeCount(shown: Int, off: Int) -> String { nodes(shown) + (off > 0 ? " · \(off) Off" : "") }

    /// `169 Rules`, `1 Rule`.
    public static func rules(_ count: Int) -> String { count == 1 ? "1 Rule" : "\(count) Rules" }

    /// The lines of an edited template, as they go to the service (which says which of them is not a rule).
    public static func lines(_ text: String) -> [String] { text.components(separatedBy: .newlines) }

    /// Where the subscription comes from, in a line: a link's host, a file's name.
    public static func origin(_ source: ClashSource) -> String {
        source.kind == "link" ? (source.host ?? source.name) : source.name
    }

    /// Single-line status summary for `Manual` in the unified `Proxy Groups` list (#5186).
    public static func manualSummary(_ manual: ClashManual, running: Bool) -> (text: String, warning: Bool) {
        guard manual.live else { return (running ? "Not in Clash" : "", running) }
        if manual.automatic { return (manual.autoNow.map { "Automatic → \($0)" } ?? "Automatic", false) }
        return (manual.now ?? "", false)
    }

    /// Single-line status summary for a `ClashService` in the unified `Proxy Groups` list (#5186).
    public static func serviceSummary(_ view: ClashView, _ service: ClashService) -> (text: String, warning: Bool) {
        let nodes = view.settings[service].nodes
        let state = view.state(service)
        if nodes.isEmpty { return ("Default", false) }
        if let state, nodes.allSatisfy(state.missing.contains) { return ("Gone", true) }
        guard let state, state.live else { return ("Not in Clash", true) }
        if state.automatic { return (state.autoNow.map { "Automatic → \($0)" } ?? "Automatic", false) }
        return (state.now ?? "", false)
    }
}
