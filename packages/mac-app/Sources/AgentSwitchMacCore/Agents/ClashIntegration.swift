import Foundation

/// Clash Integration (docs/clash-v0.md §7): the subscription AgentSwitch works from, the nodes chosen for Claude and
/// for OpenAI in their order, the addresses that go direct — and what the service found of Clash Verge and of the
/// core it runs: whether it is on AgentSwitch's subscription, and what each service's group uses now.
public enum ClashService: String, CaseIterable, Sendable, Identifiable {
    /// `grok`, `agy` (2026-11-26, user #508): Grok Build and the Antigravity CLI have rules of their own.
    case claude, openai, grok, agy

    public var id: String { rawValue }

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

/// Stable `ForEach` identity slot for Clash node lists so unique nodes animate cleanly across drag-reorder
/// while hypothetical duplicate names never collide or crash SwiftUI identity diffing (#8595).
public struct ClashNodeSlot: Hashable, Sendable, Identifiable {
    public let name: String
    public let occurrence: Int
    public var id: Self { self }

    public init(name: String, occurrence: Int = 0) {
        self.name = name
        self.occurrence = occurrence
    }
}

/// Pure, race-safe failover priority reorder helpers shared by Mac drag-and-drop and step buttons (#8595).
public enum ClashNodeOrder {
    /// Builds deterministic `ForEach` slots preserving list order and disambiguating duplicate names.
    public static func indexedSlots(_ items: [String]) -> [ClashNodeSlot] {
        var counts: [String: Int] = [:]
        var out: [ClashNodeSlot] = []
        out.reserveCapacity(items.count)
        for name in items {
            let occ = counts[name, default: 0]
            counts[name] = occ + 1
            out.append(ClashNodeSlot(name: name, occurrence: occ))
        }
        return out
    }

    /// Moves `source` to `target`'s current index for live drag preview; returns `nodes` unchanged on invalid/no-op input.
    public static func previewMove(_ nodes: [String], dragging source: String, onto target: String) -> [String] {
        guard nodes.count > 1, source != target,
              let from = nodes.firstIndex(of: source),
              let to = nodes.firstIndex(of: target) else {
            return nodes
        }
        var next = nodes
        let item = next.remove(at: from)
        next.insert(item, at: to)
        return next
    }

    /// Reconciles a dragged `draft` order against the latest authoritative `live` node list at drop commit time:
    /// - If `movedNode` was removed concurrently, returns `live` unchanged (never resurrects deleted nodes).
    /// - Preserves any nodes added concurrently to `live` and places `movedNode` before its first surviving successor in `draft`.
    public static func applyReorder(live: [String], draft: [String], movedNode: String) -> [String] {
        guard live.count > 1,
              live.contains(movedNode),
              let draftIdx = draft.firstIndex(of: movedNode) else {
            return live
        }
        let liveSet = Set(live)
        let successor = draft[(draftIdx + 1)...].first { $0 != movedNode && liveSet.contains($0) }
        var next = live
        next.removeAll { $0 == movedNode }
        if let successor, let insertAt = next.firstIndex(of: successor) {
            next.insert(movedNode, at: insertAt)
        } else {
            next.append(movedNode)
        }
        return next
    }

    /// Single-step keyboard/button reorder (`-1` up, `+1` down); no-op at bounds or missing node.
    public static func moveStep(_ nodes: [String], node: String, by offset: Int) -> [String] {
        guard offset != 0,
              let i = nodes.firstIndex(of: node),
              nodes.indices.contains(i + offset) else {
            return nodes
        }
        var next = nodes
        next.swapAt(i, i + offset)
        return next
    }
}

/// Pure FIFO queue of pending `ClashSettings` edit intents for optimistic UI + race-safe sequential saves
/// (#8595, #8610, #8611). Every edit mutates only its own target field(s) when its turn arrives on top of the
/// latest server-confirmed `ClashSettings`, preventing cross-service drags or rule toggles from overwriting each other.
public struct ClashSettingsEditQueue: Sendable {
    public struct Entry: Sendable {
        public let id: UInt64
        public let apply: @Sendable (inout ClashSettings) -> Void

        public init(id: UInt64, apply: @escaping @Sendable (inout ClashSettings) -> Void) {
            self.id = id
            self.apply = apply
        }
    }

    private var nextId: UInt64 = 0
    private var entries: [Entry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    @discardableResult
    public mutating func enqueue(_ apply: @escaping @Sendable (inout ClashSettings) -> Void) -> Entry {
        nextId &+= 1
        let entry = Entry(id: nextId, apply: apply)
        entries.append(entry)
        return entry
    }

    public mutating func complete(id: UInt64) {
        entries.removeAll { $0.id == id }
    }

    public mutating func clear() {
        entries.removeAll()
    }

    /// Replays all still-pending edit intents in FIFO order on top of the latest server-confirmed `base`.
    public func optimisticSettings(base: ClashSettings) -> ClashSettings {
        var out = base
        for entry in entries {
            entry.apply(&out)
        }
        return out
    }
}

/// Production FIFO async mutation runner for ALL `ClashView`-returning writes (`PUT /clash/settings`,
/// `POST /clash/select`, `POST /clash/tun`, `PUT /clash/controller`, subscription fetches/edits; #8610, #8611, #8626, #8628, #8629):
/// - Optimistically records settings edit intents immediately so UI never flashes back or loses edits across tabs.
/// - Serializes ALL `ClashView` mutations on one FIFO `saveTail` (aligned with iOS `OneAtATime` / Android `turn.withLock`)
///   so delayed responses from `Select Exit`, `fetch`, `setTun`, or `setController` can never overtake or clobber a
///   settings reorder, and each queued settings intent always merges onto the latest server-confirmed state.
/// - Tracks `inFlightMutations` + `mutationSeq` so background `load()` polls never overwrite in-flight or newer writes.
/// - On error, removes the failed settings intent immediately (instant rollback) without clobbering subsequent queued intents.
@MainActor
public enum ClashSettingsMutationRunner {
    public struct Hooks {
        public let isCurrent: @MainActor () -> Bool
        public let readLoaded: @MainActor () -> ClashView?
        public let writeLoaded: @MainActor (ClashView) -> Void
        public let enqueueEdit: @MainActor (@escaping @Sendable (inout ClashSettings) -> Void) -> ClashSettingsEditQueue.Entry
        public let completeEdit: @MainActor (UInt64) -> Void
        public let readTail: @MainActor () -> Task<Void, Never>?
        public let writeTail: @MainActor (Task<Void, Never>?) -> Void
        public let bumpMutationSeq: @MainActor () -> Void
        public let adjustInFlight: @MainActor (Int) -> Void
        public let clearError: @MainActor () -> Void
        public let recordError: @MainActor (Error) -> Void

        public init(
            isCurrent: @escaping @MainActor () -> Bool,
            readLoaded: @escaping @MainActor () -> ClashView?,
            writeLoaded: @escaping @MainActor (ClashView) -> Void,
            enqueueEdit: @escaping @MainActor (@escaping @Sendable (inout ClashSettings) -> Void) -> ClashSettingsEditQueue.Entry,
            completeEdit: @escaping @MainActor (UInt64) -> Void,
            readTail: @escaping @MainActor () -> Task<Void, Never>?,
            writeTail: @escaping @MainActor (Task<Void, Never>?) -> Void,
            bumpMutationSeq: @escaping @MainActor () -> Void,
            adjustInFlight: @escaping @MainActor (Int) -> Void = { _ in },
            clearError: @escaping @MainActor () -> Void,
            recordError: @escaping @MainActor (Error) -> Void
        ) {
            self.isCurrent = isCurrent
            self.readLoaded = readLoaded
            self.writeLoaded = writeLoaded
            self.enqueueEdit = enqueueEdit
            self.completeEdit = completeEdit
            self.readTail = readTail
            self.writeTail = writeTail
            self.bumpMutationSeq = bumpMutationSeq
            self.adjustInFlight = adjustInFlight
            self.clearError = clearError
            self.recordError = recordError
        }
    }

    @discardableResult
    public static func enqueue(
        _ edit: @escaping @Sendable (inout ClashSettings) -> Void,
        hooks: Hooks,
        save: @escaping @Sendable (ClashSettings) async throws -> ClashView
    ) -> Task<Void, Never> {
        let entry = hooks.enqueueEdit(edit)
        hooks.adjustInFlight(1)
        hooks.bumpMutationSeq()
        let previous = hooks.readTail()
        let task = Task { @MainActor in
            defer {
                if hooks.isCurrent() {
                    hooks.adjustInFlight(-1)
                }
            }
            await previous?.value
            guard !Task.isCancelled, hooks.isCurrent() else {
                if hooks.isCurrent() {
                    hooks.completeEdit(entry.id)
                    hooks.bumpMutationSeq()
                }
                return
            }
            guard let base = hooks.readLoaded()?.settings else {
                hooks.completeEdit(entry.id)
                return
            }
            var next = base
            entry.apply(&next)
            guard next != base else {
                hooks.completeEdit(entry.id)
                return
            }
            do {
                let got = try await save(next)
                guard !Task.isCancelled, hooks.isCurrent() else {
                    if hooks.isCurrent() {
                        hooks.completeEdit(entry.id)
                        hooks.bumpMutationSeq()
                    }
                    return
                }
                hooks.writeLoaded(got)
                hooks.completeEdit(entry.id)
                hooks.bumpMutationSeq()
                hooks.clearError()
            } catch is CancellationError {
                if hooks.isCurrent() {
                    hooks.completeEdit(entry.id)
                    hooks.bumpMutationSeq()
                }
                return
            } catch {
                guard hooks.isCurrent() else { return }
                hooks.completeEdit(entry.id)
                hooks.bumpMutationSeq()
                hooks.recordError(error)
            }
        }
        hooks.writeTail(task)
        return task
    }

    /// Waits for any queued mutations ahead of a sheet save (rules/DNS text), then merges onto the latest server-confirmed
    /// `ClashSettings` and saves in strict FIFO order so sheet edits never clobber an in-flight node drag (#8610).
    public static func saveAfterPending(
        _ edit: @escaping @Sendable (inout ClashSettings) -> Void,
        hooks: Hooks,
        save: @escaping @Sendable (ClashSettings) async throws -> ClashView
    ) async throws {
        let previous = hooks.readTail()
        let entry = hooks.enqueueEdit(edit)
        hooks.adjustInFlight(1)
        hooks.bumpMutationSeq()
        let work = Task<Error?, Never> { @MainActor in
            defer {
                if hooks.isCurrent() {
                    hooks.adjustInFlight(-1)
                }
            }
            await previous?.value
            guard !Task.isCancelled, hooks.isCurrent() else {
                if hooks.isCurrent() {
                    hooks.completeEdit(entry.id)
                    hooks.bumpMutationSeq()
                }
                return nil
            }
            guard let base = hooks.readLoaded()?.settings else {
                hooks.completeEdit(entry.id)
                return nil
            }
            var next = base
            entry.apply(&next)
            guard next != base else {
                hooks.completeEdit(entry.id)
                return nil
            }
            do {
                let got = try await save(next)
                guard !Task.isCancelled, hooks.isCurrent() else {
                    if hooks.isCurrent() {
                        hooks.completeEdit(entry.id)
                        hooks.bumpMutationSeq()
                    }
                    return nil
                }
                hooks.writeLoaded(got)
                hooks.completeEdit(entry.id)
                hooks.bumpMutationSeq()
                hooks.clearError()
                return nil
            } catch is CancellationError {
                if hooks.isCurrent() {
                    hooks.completeEdit(entry.id)
                    hooks.bumpMutationSeq()
                }
                return nil
            } catch {
                guard hooks.isCurrent() else { return nil }
                hooks.completeEdit(entry.id)
                hooks.bumpMutationSeq()
                return error
            }
        }
        hooks.writeTail(Task<Void, Never> { _ = await work.value })
        if let err = await work.value {
            throw err
        }
    }

    /// Serializes a non-settings `ClashView`-returning write (`select`, `fetch`, `setTun`, `remove`, etc.) on the same
    /// FIFO `saveTail` as `enqueue`/`saveAfterPending` so delayed responses can never overtake or overwrite newer settings (#8626, #8628, #8629).
    @discardableResult
    public static func enqueueViewAction(
        _ work: @escaping @Sendable () async throws -> ClashView,
        hooks: Hooks,
        onSuccess: (@MainActor () -> Void)? = nil,
        onError: (@MainActor (Error) -> Void)? = nil,
        onFinally: (@MainActor () -> Void)? = nil
    ) -> Task<Void, Never> {
        hooks.adjustInFlight(1)
        hooks.bumpMutationSeq()
        let previous = hooks.readTail()
        let task = Task { @MainActor in
            defer {
                if hooks.isCurrent() {
                    hooks.adjustInFlight(-1)
                    onFinally?()
                }
            }
            await previous?.value
            guard !Task.isCancelled, hooks.isCurrent() else { return }
            do {
                let got = try await work()
                guard !Task.isCancelled, hooks.isCurrent() else { return }
                hooks.writeLoaded(got)
                hooks.bumpMutationSeq()
                if let onSuccess {
                    onSuccess()
                } else {
                    hooks.clearError()
                }
            } catch is CancellationError {
                return
            } catch {
                guard hooks.isCurrent() else { return }
                hooks.bumpMutationSeq()
                if let onError {
                    onError(error)
                } else {
                    hooks.recordError(error)
                }
            }
        }
        hooks.writeTail(task)
        return task
    }

    /// Awaits prior queued mutations and executes an async `ClashView`-returning write (e.g. `setController`) in FIFO order (#8628, #8629).
    @discardableResult
    public static func runViewActionAfterPending(
        _ work: @escaping @Sendable () async throws -> ClashView,
        hooks: Hooks
    ) async throws -> ClashView? {
        hooks.adjustInFlight(1)
        hooks.bumpMutationSeq()
        let previous = hooks.readTail()
        let task = Task<Result<ClashView?, Error>, Never> { @MainActor in
            defer {
                if hooks.isCurrent() {
                    hooks.adjustInFlight(-1)
                }
            }
            await previous?.value
            guard !Task.isCancelled, hooks.isCurrent() else { return .success(nil) }
            do {
                let got = try await work()
                guard !Task.isCancelled, hooks.isCurrent() else { return .success(nil) }
                hooks.writeLoaded(got)
                hooks.bumpMutationSeq()
                return .success(got)
            } catch is CancellationError {
                return .success(nil)
            } catch {
                guard hooks.isCurrent() else { return .success(nil) }
                hooks.bumpMutationSeq()
                return .failure(error)
            }
        }
        hooks.writeTail(Task<Void, Never> { _ = await task.value })
        return try await task.value.get()
    }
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

    public init(claude: ClashServiceNodes = .init(), openai: ClashServiceNodes = .init(), grok: ClashServiceNodes = .init(), agy: ClashServiceNodes = .init(), direct: [String] = [], autoUpdateHours: Int = 24,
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

    /// A service from before §7.11 (another node not yet updated) says nothing of `ownRules`, one from before §7.12
    /// nothing of `applyNow`: off.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(claude: try c.decode(ClashServiceNodes.self, forKey: .claude), openai: try c.decode(ClashServiceNodes.self, forKey: .openai),
                  // A service from before them (another node not yet updated) has none.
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

    public init(id: String, kind: String, name: String, host: String? = nil, updatedAt: Double, nodes: Int, providers: [ClashSourceProvider] = [],
                error: String? = nil, traffic: ClashTraffic? = nil, hours: Int) {
        self.id = id
        self.kind = kind
        self.name = name
        self.host = host
        self.updatedAt = updatedAt
        self.nodes = nodes
        self.providers = providers
        self.error = error
        self.traffic = traffic
        self.hours = hours
    }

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

    public init(name: String, sub: String, type: String, off: Bool) {
        self.name = name
        self.sub = sub
        self.type = type
        self.off = off
    }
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
        return observed.outcome == "unknown" ? "\(should)，但内核没有列出这条连接（节点没有回应，或没有连上）。" : "\(should)，实际不是。"
    }
}

public struct ClashProfile: Decodable, Equatable, Sendable, Identifiable {
    public let uid: String
    public let name: String
    public let type: String
    public var id: String { uid }
}

/// What a phone's Clash or Stash takes the subscription by (docs/clash-v0.md §12): switched on, being listened for,
/// the address at each of the Mac's addresses a phone can reach, and why it is not listened for.
public struct ClashPhone: Decodable, Equatable, Sendable {
    public struct Link: Decodable, Equatable, Sendable, Identifiable {
        /// `lan` or `tailnet`.
        public let kind: String
        public let url: String
        public var id: String { url }
        /// The Mac's address in it (`192.168.1.20`), for telling the links apart.
        public var host: String { URLComponents(string: url)?.host ?? "" }
        public var title: String { kind == "tailnet" ? "Tailscale" : "Wi-Fi" }
        /// What a phone's camera opens the app with: the app is handed the address and takes the subscription.
        public var install: String {
            // The address is one value of this one: every `&`, `=` and `?` in it is escaped.
            "clash://install-config?url=\(url.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")&name=AgentSwitch"
        }
    }
    public let on: Bool
    public let listening: Bool
    public let links: [Link]
    public let problem: String?
}

/// Current Clash / Mihomo controller connection summary (v1.5.36). Never carries any secret.
public struct ClashControllerInfo: Decodable, Equatable, Sendable {
    public let custom: Bool
    public let address: String?
    public let hasSecret: Bool

    public init(custom: Bool, address: String?, hasSecret: Bool) {
        self.custom = custom
        self.address = address
        self.hasSecret = hasSecret
    }
}

/// One selectable tab in the Option B v2 horizontal Proxy Groups strip (v1.5.36).
public enum ClashGroupTab: Hashable, Identifiable, Sendable {
    case manual
    case service(ClashService)
    case selector(String)

    public var id: String {
        switch self {
        case .manual: "manual"
        case .service(let service): "service:\(service.rawValue)"
        case .selector(let name): "selector:\(name)"
        }
    }
}

/// Color bucket for node latency badges in the Proxy Groups grid (v1.5.36).
public enum ClashDelayTone: Equatable, Sendable {
    case none, good, warn, bad
}

public struct ClashView: Decodable, Equatable, Sendable {
    /// A Clash / Mihomo client or controller is found on this Mac; its core answers.
    public let found: Bool
    public let running: Bool
    public let version: String?
    public let mode: String?
    public let tun: Bool?
    /// Detected/connected Clash client name (e.g. "Clash Verge", "Mihomo Party", "FlClash", "Custom"); nil when stopped or from older daemon.
    public let client: String?
    /// Current controller connection summary; nil from older daemon.
    public let controller: ClashControllerInfo?
    public let source: ClashSource?
    /// Every node that can be used, by name.
    public let nodes: [String]
    /// Each subscription, every node of them with the ones switched off, and whether there are several (§10). nil
    /// from a service that knows of one subscription alone (another node not yet updated).
    public let subscriptions: [ClashSubscription]?
    public let table: [ClashNode]?
    public let together: Bool?
    /// Clash Verge's own subscriptions, to import one.
    public let profiles: [ClashProfile]
    public var settings: ClashSettings
    private let services: [String: ClashServiceState]
    private let templates: [String: ClashTemplateState]
    /// The subscription's default group, which can be called `Manual`; nil: it has none such, or has a `Manual`.
    public let defaultGroup: String?
    public let dns: ClashDNSState
    /// The core runs the subscription AgentSwitch makes; it is the one made now (else Clash Verge fetches it again).
    public let active: Bool
    public let upToDate: Bool
    /// The link Clash Verge takes the subscription by.
    public let install: String
    /// When Clash Verge last fetched it (ms); nil: not since the service started.
    public let fetchedAt: Double?
    /// With `applyNow` on: what the core said of the subscription it would not load; nil: it took it, or there was
    /// nothing to load (and a service from before §7.12 says nothing).
    public let applyProblem: String?
    /// nil from a service from before §12.
    public let phone: ClashPhone?
    /// With only AgentSwitch's rules, its `Manual` group to pick a node of (user #300); nil otherwise, and from a
    /// service from before it.
    public let manual: ClashManual?
    /// Live `Selector` groups from the running core outside the per-service groups and `Manual` (when `manual` is
    /// shown); nil from an older service.
    public let groups: [ClashSelectorGroup]?

    public func state(_ service: ClashService) -> ClashServiceState? { services[service.rawValue] }

    /// Returns a copy with `settings` replaced (used to overlay pending optimistic edits cleanly; #8610).
    public func withSettings(_ settings: ClashSettings) -> ClashView {
        var copy = self
        copy.settings = settings
        return copy
    }

    /// Live `Selector` groups to show; empty when omitted by an older service.
    public var selectorGroups: [ClashSelectorGroup] { groups ?? [] }

    /// Total number of cards inside the unified `Proxy Groups` section (`Manual` + services + live `Selector` groups).
    public var proxyGroupCount: Int {
        (source != nil && manual != nil ? 1 : 0) + (source != nil ? ClashService.allCases.count : 0) + selectorGroups.count
    }

    /// Ordered tabs for the Option B v2 horizontal Proxy Groups strip: Manual -> AI services -> live Selector groups.
    public var proxyGroupTabs: [ClashGroupTab] {
        var tabs: [ClashGroupTab] = []
        if source != nil, manual != nil { tabs.append(.manual) }
        if source != nil { tabs.append(contentsOf: ClashService.allCases.map { .service($0) }) }
        tabs.append(contentsOf: selectorGroups.map { .selector($0.name) })
        return tabs
    }

    /// Human-readable client label with backward-compatible fallback for older daemons.
    public var clientDisplayName: String {
        if let client, !client.isEmpty { return client }
        return "Clash Core"
    }

    /// Human-readable routing mode label (e.g. "Rule", "Global", "Direct"); nil when omitted or empty.
    public var modeDisplayName: String? {
        guard let raw = mode?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw.prefix(1).uppercased() + raw.dropFirst().lowercased()
    }

    /// Whether AgentSwitch's `Manual` card starts expanded (it is always the first card when present).
    public func expandsManualByDefault() -> Bool { source != nil && manual != nil }

    /// Whether a per-service card starts expanded: all when `proxyGroupCount <= 3`; otherwise only the first service
    /// when there is no `Manual` or subscription default `Selector` group to expand instead (#5186).
    public func expandsServiceByDefault(_ service: ClashService) -> Bool {
        guard source != nil else { return false }
        if proxyGroupCount <= 3 { return true }
        if manual != nil { return false }
        if selectorGroups.contains(where: { $0.name == defaultGroup || $0.name == "Manual" }) { return false }
        return service == ClashService.allCases.first
    }

    /// Whether a live `Selector` group card starts expanded: all when `proxyGroupCount <= 3`; otherwise only the
    /// subscription's `Manual`/default group (or the first selector group when there is no source/services) (#5186).
    public func expandsSelectorByDefault(_ group: ClashSelectorGroup) -> Bool {
        if proxyGroupCount <= 3 { return true }
        if source != nil, manual != nil { return false }
        if let preferred = selectorGroups.first(where: { $0.name == defaultGroup || $0.name == "Manual" }) {
            return group.id == preferred.id
        }
        return source == nil && group.id == selectorGroups.first?.id
    }

    /// The service keeps several subscriptions (§10); one that does not has the one, replaced or removed.
    public var keepsSeveral: Bool { subscriptions != nil }

    /// The subscriptions to show: as the service lists them, or the only one of a service that knows of one (its id
    /// is empty: there is nothing to call it by).
    public var listed: [ClashSubscription] {
        if let subscriptions { return subscriptions }
        guard let source else { return [] }
        return [ClashSubscription(id: "", kind: source.kind, name: source.name, host: source.host, updatedAt: source.updatedAt, nodes: source.nodes,
                                  providers: source.providers, error: source.error, traffic: source.traffic, hours: settings.autoUpdateHours)]
    }

    /// The groups and the rules are AgentSwitch's alone: asked for, or there are several subscriptions.
    public var ownRules: Bool { settings.ownRules || together == true }

    public func state(_ template: ClashTemplate) -> ClashTemplateState? { templates[template.rawValue] }

    /// What is still to do, in order; empty when nothing is.
    public var todo: [String] {
        let name = client.flatMap { $0.isEmpty ? nil : $0 } ?? "Clash 客户端"
        guard found else { return ["这台 Mac 上没有找到可用的 Clash 客户端或内核控制器。"] }
        guard running else { return ["\(name) 没有在运行：打开它，或在 Diagnostics 中配置自定义本机控制器。"] }
        var steps: [String] = []
        if source == nil { steps.append("先添加一份订阅：一条链接、一个文件，或者从 Clash Verge 导入。") }
        else if !active { steps.append("在 \(name) 里添加并切换到 AgentSwitch 订阅。") }
        else if !upToDate {
            if let applyProblem { steps.append("内核没有接受新的订阅：\(applyProblem)") }
            else { steps.append("订阅有改动，\(name) 还没有取到：在那里更新一次 AgentSwitch 订阅，或者开启 Apply Changes at Once。") }
        }
        if tun == false { steps.append("打开 \(name) 的 TUN 模式。") }
        return steps
    }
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

/// Any live `Selector` group from the running Clash core outside AgentSwitch's own per-service groups and `Manual`
/// (when `manual` is shown): its name, what it uses now, and what it can switch to.
public struct ClashSelectorGroup: Decodable, Equatable, Sendable, Identifiable {
    public let name: String
    public let now: String?
    public let members: [String]
    public var id: String { name }

    public init(name: String, now: String?, members: [String]) {
        self.name = name
        self.now = now
        self.members = members
    }
}

/// The page's short words (docs/ui-v0.md §7.2.7: a unit that starts with a digit is written as it is).
public enum ClashText {
    /// How long a call that fetches from the subscription service may take (the service gives each fetch 30 s).
    static let fetchTimeout: TimeInterval = 100

    /// `428 ms`; `Timeout` for a node that did not answer; nothing for one not tried.
    public static func delay(_ tried: Int??) -> String {
        guard let tried else { return "" }
        return tried.map { "\($0) ms" } ?? "Timeout"
    }

    /// Color tone for a node latency value: green `< 250ms`, amber `250..<500ms`, red `>= 500ms` or timeout.
    public static func delayTone(_ tried: Int??) -> ClashDelayTone {
        guard let tried else { return .none }
        guard let ms = tried else { return .bad }
        if ms < 250 { return .good }
        if ms < 500 { return .warn }
        return .bad
    }

    /// Client-side pre-check for custom loopback HTTP controller URLs (`PUT /clash/controller`).
    /// Empty string is valid (clears custom override); returns an error message when invalid, or nil when valid.
    public static func validateLoopbackAddress(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "http",
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              let host = components.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              let port = components.port, (1...65535).contains(port) else {
            return "Only loopback HTTP URLs are allowed (e.g. http://127.0.0.1:9090)."
        }
        return nil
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
}

extension DaemonClient {
    public func clash() async throws -> ClashView { try decode(ClashView.self, try await call("GET", "/clash")) }

    public func saveClash(_ settings: ClashSettings) async throws -> ClashView {
        try decode(ClashView.self, try await call("PUT", "/clash/settings", body: try JSONEncoder().encode(settings), timeout: 20))
    }

    /// Work from this link from now on (fetched now).
    public func setClashSource(link: String) async throws -> ClashView { try await clashSource(["link": link]) }

    /// Work from this file's text.
    public func setClashSource(yaml: String, name: String) async throws -> ClashView { try await clashSource(["yaml": yaml, "name": name]) }

    /// Take one of Clash Verge's own subscriptions in.
    public func setClashSource(verge uid: String) async throws -> ClashView { try await clashSource(["verge": uid]) }

    /// The routing check: a connection of each kind through the running core, and what the core did with it.
    public func checkClash() async throws -> [ClashCheckRow] {
        struct Answer: Decodable { let rows: [ClashCheckRow] }
        return try decode(Answer.self, try await call("POST", "/clash/check", timeout: 40)).rows
    }

    /// The DNS template's text as it is in use.
    public func clashDNS() async throws -> ClashDNSText { try decode(ClashDNSText.self, try await call("GET", "/clash/dns")) }

    /// A template's rules as they are in use.
    public func clashTemplate(_ template: ClashTemplate) async throws -> ClashTemplateRules {
        try decode(ClashTemplateRules.self, try await call("GET", "/clash/templates/\(template.rawValue)"))
    }

    public func removeClashSource() async throws -> ClashView { try decode(ClashView.self, try await call("DELETE", "/clash/source")) }

    /// The subscription fetched again now.
    public func updateClash() async throws -> ClashView { try decode(ClashView.self, try await call("POST", "/clash/update", timeout: ClashText.fetchTimeout)) }

    /// A service's group uses `node` from now on; nil: its automatic group.
    /// A node of AgentSwitch's `Manual` group (nil: its automatic choice), at once.
    public func selectClashManual(node: String?) async throws -> ClashView {
        let body: [String: Any] = ["node": node ?? NSNull()]
        return try decode(ClashView.self, try await call("POST", "/clash/manual", body: try JSONSerialization.data(withJSONObject: body), timeout: 20))
    }

    /// Pick `choice` for a live `Selector` group in Clash, at once.
    public func selectClashGroup(_ group: String, choice: String) async throws -> ClashView {
        let body: [String: String] = ["group": group, "choice": choice]
        return try decode(ClashView.self, try await call("POST", "/clash/group", body: try JSONSerialization.data(withJSONObject: body), timeout: 20))
    }

    public func selectClash(_ service: ClashService, node: String?) async throws -> ClashView {
        let body: [String: Any] = ["service": service.rawValue, "node": node ?? NSNull()]
        return try decode(ClashView.self, try await call("POST", "/clash/select", body: try JSONSerialization.data(withJSONObject: body), timeout: 20))
    }

    /// One more subscription to work from (docs/clash-v0.md §10): a link, a file's text, or one of Clash Verge's.
    public func addClashSubscription(link: String) async throws -> ClashView { try await clashSubscription(["link": link]) }
    public func addClashSubscription(yaml: String, name: String) async throws -> ClashView { try await clashSubscription(["yaml": yaml, "name": name]) }
    public func addClashSubscription(verge uid: String) async throws -> ClashView { try await clashSubscription(["verge": uid]) }

    /// A subscription's name, or how often it is fetched again.
    public func editClashSubscription(_ id: String, name: String? = nil, hours: Int? = nil) async throws -> ClashView {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let hours { body["hours"] = hours }
        return try decode(ClashView.self, try await call("PATCH", "/clash/subscriptions/\(id)", body: try JSONSerialization.data(withJSONObject: body), timeout: 20))
    }

    public func removeClashSubscription(_ id: String) async throws -> ClashView {
        try decode(ClashView.self, try await call("DELETE", "/clash/subscriptions/\(id)", timeout: 20))
    }

    /// One subscription fetched again now.
    public func updateClashSubscription(_ id: String) async throws -> ClashView {
        try decode(ClashView.self, try await call("POST", "/clash/subscriptions/\(id)/update", timeout: ClashText.fetchTimeout))
    }

    /// A node is left out of everything from now on, or is back.
    public func setClashNode(_ name: String, off: Bool) async throws -> ClashView {
        try decode(ClashView.self, try await call("POST", "/clash/node", body: try JSONSerialization.data(withJSONObject: ["name": name, "off": off]), timeout: 20))
    }

    /// Phones may take the subscription, or not; `renew`: the address handed out before answers no more.
    public func setClashPhone(on: Bool? = nil, renew: Bool = false) async throws -> ClashView {
        var body: [String: Bool] = [:]
        if let on { body["on"] = on }
        if renew { body["renew"] = true }
        return try decode(ClashView.self, try await call("POST", "/clash/phone", body: try JSONSerialization.data(withJSONObject: body), timeout: 20))
    }

    /// Live-toggles TUN mode in the running Mihomo core (`POST /clash/tun`, v1.5.36).
    public func setClashTun(_ on: Bool) async throws -> ClashView {
        try decode(ClashView.self, try await call("POST", "/clash/tun", body: try JSONSerialization.data(withJSONObject: ["on": on]), timeout: 20))
    }

    /// Configures or clears a custom loopback HTTP controller override (`PUT /clash/controller`, v1.5.36).
    /// Pass `address: nil` (or `""`) to reset to auto-discovery; pass `secret: nil` (outer nil) to keep the saved
    /// secret, `.some(nil)` or `.some("")` to clear it, or `.some("...")` to replace it.
    public func setClashController(address: String?, secret: String?? = nil) async throws -> ClashView {
        var body: [String: Any] = ["address": address ?? NSNull()]
        if let secret {
            body["secret"] = secret ?? NSNull()
        }
        return try decode(ClashView.self, try await call("PUT", "/clash/controller", body: try JSONSerialization.data(withJSONObject: body), timeout: 20))
    }

    /// How long every node takes to answer, in ms (nil: no answer), whatever it is used for.
    public func clashDelays() async throws -> [String: Int?] {
        struct Answer: Decodable { let delays: [String: Int?] }
        let body = try JSONSerialization.data(withJSONObject: ["service": "any", "scope": "all"])
        return try decode(Answer.self, try await call("POST", "/clash/delays", body: body, timeout: 30)).delays
    }

    private func clashSubscription(_ body: [String: String]) async throws -> ClashView {
        try decode(ClashView.self, try await call("POST", "/clash/subscriptions", body: try JSONSerialization.data(withJSONObject: body), timeout: ClashText.fetchTimeout))
    }

    /// How long each node takes to reach the service, in ms (nil: no answer): the chosen ones, or every node.
    public func clashDelays(_ service: ClashService, all: Bool) async throws -> [String: Int?] {
        struct Answer: Decodable { let delays: [String: Int?] }
        let body = try JSONSerialization.data(withJSONObject: ["service": service.rawValue, "scope": all ? "all" : "chosen"])
        return try decode(Answer.self, try await call("POST", "/clash/delays", body: body, timeout: 20)).delays
    }

    private func clashSource(_ body: [String: String]) async throws -> ClashView {
        try decode(ClashView.self, try await call("POST", "/clash/source", body: try JSONSerialization.data(withJSONObject: body), timeout: ClashText.fetchTimeout))
    }
}
