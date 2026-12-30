import Foundation

// Chat Room as the Mac gives it (docs/chatroom-v0.md; the service's `api/rooms.ts`): the rooms, a room with its seats
// and what was said, and what the pages make of them — a seat's state in the room's words, who a message still has to
// reach, how the timeline is laid out, the `@name` being typed.

/// A seat's face (§1 头像): five rows of five, `#` lit; one of ten colours. Made on the Mac from the seat's name, so
/// every screen draws the same one.
public struct RoomFace: Decodable, Sendable, Hashable {
    public let rows: [String]
    public let color: Int

    public init(rows: [String], color: Int) {
        self.rows = rows
        self.color = color
    }

    /// The lit cells, column and row.
    public var cells: [(x: Int, y: Int)] {
        rows.prefix(5).enumerated().flatMap { y, row in row.prefix(5).enumerated().compactMap { x, c in c == "#" ? (x, y) : nil } }
    }

    /// The ten face colours, on a dark and on a light ground (the concept page's `--f0…--f9`): none of them a state's
    /// colour, the signal pink or the accent blue.
    public static let colorsDark: [UInt32] = [0xB18CFF, 0xE2C48D, 0x7FE3C0, 0xE08CE8, 0xC3C95A, 0x9DB2D9, 0xF0A585, 0xA3A9F5, 0xEDA0B8, 0x86BFC9]
    public static let colorsLight: [UInt32] = [0x7A4FE0, 0x9A7B3F, 0x1F9A75, 0xB043BC, 0x7C8220, 0x5A719F, 0xC0623A, 0x5560D6, 0xC2557A, 0x2F8496]

    public func rgb(dark: Bool) -> UInt32 {
        let set = dark ? Self.colorsDark : Self.colorsLight
        return set[((color % set.count) + set.count) % set.count]
    }
}

/// A seat's state in the room (§6.1). The first four are the terminal's own; the rest say what is wrong with it.
public enum SeatState: String, Sendable, Hashable, CaseIterable {
    case busy, waiting, idle, exited, reconnecting, limited
    case signedOut = "signed_out"
    case blocked, error, offline

    /// How its mark is drawn. Amber is what needs the user's hands, red what went wrong; what mends itself has no
    /// colour (a spinner while it tries, a dim key while it only waits).
    public enum Mark: Sendable, Hashable { case spinner, amber, ready, ended, red, held }

    public var mark: Mark {
        switch self {
        case .busy, .reconnecting: return .spinner
        case .waiting, .signedOut: return .amber
        case .idle: return .ready
        case .exited: return .ended
        case .blocked, .error: return .red
        case .limited, .offline: return .held
        }
    }

    /// The pixel look's word; the classic look's where it differs (`ClassicWords`: Working, Needs You, Ready, Ended).
    public var word: String {
        switch self {
        case .busy: return "Busy"
        case .waiting: return "Waiting"
        case .idle: return "Idle"
        case .exited: return "Exited"
        case .reconnecting: return "Reconnecting"
        case .limited: return "Limited"
        case .signedOut: return "Signed Out"
        case .blocked: return "Blocked"
        case .error: return "Error"
        case .offline: return "Offline"
        }
    }

    public func word(in look: InterfaceLook) -> String { ClassicWords.word(word, in: look) }

    /// What becomes of a message sent to a seat in this state; nil for the four everyday ones.
    public var says: String? {
        switch self {
        case .reconnecting: return "连不上它的服务，正在重试。发给它的消息先留着，连上之后交给它。"
        case .limited: return "额度用完或被限速。发给它的消息留到恢复之后。"
        case .signedOut: return "登录失效，需要你重新登录。发给它的消息交不了。"
        case .blocked: return "这一轮被模型的安全措施拦下了。发给它的那一条它没能处理。"
        case .error: return "这一轮出错结束。发给它的消息会再试一次。"
        case .offline: return "它所在的节点连不上。发给它的消息留到节点回来。"
        default: return nil
        }
    }

    /// A message for it is kept until it mends itself.
    public var holds: Bool { self == .reconnecting || self == .limited || self == .offline || self == .error }
}

/// A seat's card (§1 名片): no account, no address.
public struct SeatCard: Decodable, Sendable, Hashable {
    public let agent: String
    public let name: String
    public let cwd: String
    public let model: String?
    /// The profile's name; nil: the Mac's own (`Default`).
    public let profile: String?
    public let color: ProfileColor?
    /// How it asks, in its agent's own word.
    public let mode: String?
    /// The node it runs on; nil: the one asked.
    public let node: String?
    /// Current thinking/effort level (e.g. `xhigh`), when set or reported (#5259/#5260).
    public let effort: String?
    /// Profile id (`default` or custom id) for per-profile model lists (#5259).
    public let profileId: String?
    /// Whether the running terminal supports live model/effort switching (#5259).
    public let sets: Bool?

    private enum CodingKeys: String, CodingKey { case agent, name, cwd, model, profile, color, mode, node, effort, profileId, sets }

    public init(agent: String, name: String, cwd: String, model: String? = nil, profile: String? = nil, color: ProfileColor? = nil, mode: String? = nil, node: String? = nil,
                effort: String? = nil, profileId: String? = nil, sets: Bool? = nil) {
        self.agent = agent
        self.name = name
        self.cwd = cwd
        self.model = model
        self.profile = profile
        self.color = color
        self.mode = mode
        self.node = node
        self.effort = effort
        self.profileId = profileId
        self.sets = sets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        agent = (try? c.decode(String.self, forKey: .agent)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        cwd = (try? c.decode(String.self, forKey: .cwd)) ?? ""
        model = (try? c.decodeIfPresent(String.self, forKey: .model)).flatMap { $0 }
        profile = (try? c.decodeIfPresent(String.self, forKey: .profile)).flatMap { $0 }
        color = (try? c.decodeIfPresent(String.self, forKey: .color)).flatMap { $0 }.flatMap(ProfileColor.init(rawValue:))
        mode = (try? c.decodeIfPresent(String.self, forKey: .mode)).flatMap { $0 }
        node = (try? c.decodeIfPresent(String.self, forKey: .node)).flatMap { $0 }
        effort = (try? c.decodeIfPresent(String.self, forKey: .effort)).flatMap { $0 }
        profileId = (try? c.decodeIfPresent(String.self, forKey: .profileId)).flatMap { $0 }
        sets = (try? c.decodeIfPresent(Bool.self, forKey: .sets)).flatMap { $0 }
    }
}

public struct RoomSeat: Decodable, Sendable, Hashable, Identifiable {
    /// The user's own seat, in every room.
    public static let you = "you"
    /// Everyone in the room; only the user may write it.
    public static let all = "all"
    /// The name the user goes by on the Mac shown (`YourName`); nil: none, "You".
    public static var youName: String? { YourName.shown }
    /// What the user is called where "You" was written.
    public static var youWord: String { YourName.word(YourName.mac) }

    /// Its own number from when it sat down until it sits down anew, kept over a rename; nil: an older service (review
    /// #4769).
    public let member: String?
    /// What others write after `@`; never changes.
    public let handle: String
    public let isUser: Bool
    /// The terminal behind it, on the Mac asked.
    public let terminal: String?
    public let face: RoomFace?
    public let joinedAt: Int64
    public let addedBy: String
    /// Chatroom Kit's one switch (§6).
    public let canAdd: Bool
    /// Started by another session: its switch stays off.
    public let byAgent: Bool
    /// When it left; nil while it sits.
    public let left: Int64?
    /// nil for the user, and for a state this app does not know (shown as it is, no mark).
    public let state: SeatState?
    public let card: SeatCard?
    /// Its session has the Chatroom Kit (§6): it can speak in the room and be woken. False for one started before
    /// there was a Kit, until it is resumed; nil for the user, and from a Mac that does not say.
    public let kit: Bool?
    /// Muted by the user or an admin (§6.2): it reads and works but may not post; `mutedBy`: who did it.
    public let muted: Bool
    public let mutedBy: String?
    /// Its session's two avatars (2026-11-24), the same in every room; nil for the user and when neither was chosen.
    public let avatar: RoomAvatar?
    /// Taken back to before a message (user #288): by a recall, or on its own when Claude's safeguard refused its reply.
    /// `marked` until the user has seen it on its card. nil: never.
    public let rewound: Rewound?
    /// The node it sat on before the room was moved here (chatroom-v0 §13.5, user #328); nil: it sits on this node.
    /// Until a session of this node takes its seat it has none here.
    public let from: String?
    /// Paired peer node id for cross-node federated seats (`#6229`); nil on local or carried seats.
    public let nodeId: String?
    /// The user's seat: the name the user goes by (user #591), the same in every room; nil: "You".
    public let name: String?

    /// How a member was taken back (the Mac's `RoomSeat.Rewound`).
    public struct Rewound: Decodable, Sendable, Hashable {
        public let at: Int64
        /// `recall` or `safeguard`.
        public let why: String
        public let seq: Int
        public let marked: Bool
        public init(at: Int64 = 0, why: String, seq: Int, marked: Bool) { self.at = at; self.why = why; self.seq = seq; self.marked = marked }
        public var bySafeguard: Bool { why == "safeguard" }
        public var says: String {
            bySafeguard ? "回复 #\(seq) 时触发了 Claude 的 safeguard，已自动退回到收到 #\(seq) 之前，那条消息不会再送给它。"
                : "#\(seq) 撤回后，它的对话已退回到这条消息之前。"
        }
    }

    public var id: String { handle }
    public var here: Bool { left == nil }
    /// It sits here, its session goes on, and it has no Kit: it can neither speak in the room nor be woken until the
    /// user resumes it once.
    public var needsResume: Bool { !isUser && here && kit == false && state != .exited }
    /// Brought with the room from another node and still without a session here: nothing to resume, one to give.
    public var carried: Bool { !isUser && here && from != nil && terminal == nil }
    /// Live cross-node federated member hosted on a mutually paired peer (`#6064`, `#6229`): has `from`/`nodeId` and remote `terminal`.
    public var isRemote: Bool { !isUser && (nodeId != nil || from != nil) && terminal != nil }
    /// Display name of the remote peer hosting this federated seat; nil for local or carried seats.
    public var remoteNodeName: String? { isRemote ? (card?.node ?? from) : nil }
    /// Whether this seat may be promoted/demoted as room Admin (remote seats are disallowed by Daemon `#6064`).
    public var canSetAdmin: Bool { here && !isUser && !isRemote }
    /// Whether this seat's card exposes live Model / Effort switching menus (`#5259`, `#6229` remote proxy).
    public var canSwitchModelLive: Bool { here && terminal != nil && card?.sets == true && state != .exited && state != .offline }
    /// Model switch is enabled only while idle; Effort switch is also enabled while `busy` for Claude Code (#5259).
    public var canPickModelNow: Bool { canSwitchModelLive && state == .idle }
    public var canPickEffortNow: Bool {
        guard canSwitchModelLive, let card else { return false }
        if state == .idle { return true }
        return state == .busy && TerminalModelMenu.levelTakenWhileWorking(harness: card.agent, sets: card.sets) == true
    }

    /// What the user has to do for a seat without the Kit.
    public static let noKitSays = "这个会话在 Chat Room 上线之前就已开着，身上没有 Chatroom Kit：它不能在房间里发言，也不会被消息唤醒。请将它恢复一次（记录不丢）。"

    /// Its work now is for another room, or for the user in its terminal (the Mac's #636): not answering here.
    public var elsewhere = false
    /// Its agent is compacting its context now (the Mac's #344).
    public var compacting = false
    /// Its last turn ended in an error and it has not worked since (the Mac's #350): the error's line.
    public var failedLine: String?
    /// When that turn failed, in milliseconds: which failure it is (nil: none, or a Mac that does not say).
    public var failedAt: Int64?
    /// The session that turn failed in, as the Mac says it, and as Retry gives it back (`retryFailedTurn`); nil: a
    /// service from before Retry had a route of its own, which does not say.
    public var failedSession: FailedSession?
    public struct FailedSession: Sendable, Hashable {
        /// Nil: said, and the agent had none yet.
        public let id: String?
        public init(id: String?) { self.id = id }
    }
    /// It waits to try its service again.
    public var retrying = false
    /// A room message cannot be typed into it now (the service's `sayBlocked`): why — `输入框里有字`, `屏幕上有选项列表` … —
    /// never what is typed in its box. Nil: nothing in the way.
    public var sayBlocked: String?

    private enum CodingKeys: String, CodingKey { case member, handle, kind, terminal, face, joinedAt, addedBy, canAdd, byAgent, left, state, card, kit, muted, mutedBy, avatar, rewound, from, nodeId, name, elsewhere, compacting, failed, retrying, sayBlocked }
    private struct Failed: Decodable {
        let at: Int64?, line: String?, session: FailedSession?
        private enum Keys: String, CodingKey { case at, line, session }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            at = try c.decodeIfPresent(Int64.self, forKey: .at)
            line = try c.decodeIfPresent(String.self, forKey: .line)
            if !c.contains(.session) { session = nil }
            else if try c.decodeNil(forKey: .session) { session = FailedSession(id: nil) }
            else { session = (try? c.decode(String.self, forKey: .session)).map { FailedSession(id: $0) } }
        }
    }

    public init(handle: String, isUser: Bool = false, terminal: String? = nil, face: RoomFace? = nil, joinedAt: Int64 = 0, addedBy: String = RoomSeat.you,
                canAdd: Bool = false, byAgent: Bool = false, left: Int64? = nil, state: SeatState? = nil, card: SeatCard? = nil, kit: Bool? = nil, muted: Bool = false, mutedBy: String? = nil, avatar: RoomAvatar? = nil,
                rewound: Rewound? = nil, from: String? = nil, nodeId: String? = nil, name: String? = nil, member: String? = nil) {
        self.member = member
        self.name = name
        self.from = from
        self.nodeId = nodeId
        self.rewound = rewound
        self.avatar = avatar
        self.muted = muted
        self.mutedBy = mutedBy
        self.handle = handle
        self.isUser = isUser
        self.terminal = terminal
        self.face = face
        self.joinedAt = joinedAt
        self.addedBy = addedBy
        self.canAdd = canAdd
        self.byAgent = byAgent
        self.left = left
        self.state = state
        self.card = card
        self.kit = kit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kit = (try? c.decodeIfPresent(Bool.self, forKey: .kit)).flatMap { $0 }
        muted = (try? c.decode(Bool.self, forKey: .muted)) ?? false
        mutedBy = (try? c.decodeIfPresent(String.self, forKey: .mutedBy)).flatMap { $0 }
        handle = try c.decode(String.self, forKey: .handle)
        member = (try? c.decodeIfPresent(String.self, forKey: .member)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
        isUser = (try? c.decode(String.self, forKey: .kind)) == "user"
        terminal = (try? c.decodeIfPresent(String.self, forKey: .terminal)).flatMap { $0 }
        face = (try? c.decodeIfPresent(RoomFace.self, forKey: .face)).flatMap { $0 }
        joinedAt = (try? c.decode(Int64.self, forKey: .joinedAt)) ?? 0
        addedBy = (try? c.decode(String.self, forKey: .addedBy)) ?? RoomSeat.you
        canAdd = (try? c.decode(Bool.self, forKey: .canAdd)) ?? false
        byAgent = (try? c.decode(Bool.self, forKey: .byAgent)) ?? false
        left = (try? c.decodeIfPresent(Int64.self, forKey: .left)).flatMap { $0 }
        state = (try? c.decodeIfPresent(String.self, forKey: .state)).flatMap { $0 }.flatMap(SeatState.init(rawValue:))
        card = (try? c.decodeIfPresent(SeatCard.self, forKey: .card)).flatMap { $0 }
        avatar = (try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)).flatMap { $0 }
        rewound = (try? c.decodeIfPresent(Rewound.self, forKey: .rewound)).flatMap { $0 }
        from = (try? c.decodeIfPresent(String.self, forKey: .from)).flatMap { $0 }
        nodeId = (try? c.decodeIfPresent(String.self, forKey: .nodeId)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
        name = (try? c.decodeIfPresent(String.self, forKey: .name)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
        elsewhere = (try? c.decodeIfPresent(Bool.self, forKey: .elsewhere)).flatMap { $0 } ?? false
        compacting = (try? c.decodeIfPresent(Bool.self, forKey: .compacting)).flatMap { $0 } ?? false
        let failed = (try? c.decodeIfPresent(Failed.self, forKey: .failed)).flatMap { $0 }
        failedLine = failed.map { $0.line ?? "" }
        failedAt = failed?.at
        failedSession = failed?.session
        retrying = ((try? c.decodeNil(forKey: .retrying)) == false)
        sayBlocked = (try? c.decodeIfPresent(String.self, forKey: .sayBlocked)).flatMap { $0 }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Why a message for it waits, in the Mac's words (lead #4533; its `RoomSeat`, Android's).
public extension RoomSeat {
    /// The service giving it a message right now: in the way a moment, nothing for the user.
    static let sayTrying = "正在尝试投递"

    /// True when this seat's active turn (`busy` or `waiting`) belongs to another room or direct terminal input (`#6229`).
    var busyElsewhere: Bool { elsewhere && (state == .busy || state == .waiting) }

    /// Effective failure line for this room (suppressed when working elsewhere, `#6229`).
    var roomFailedLine: String? { elsewhere ? nil : failedLine }

    /// Effective compacting flag for this room (suppressed when working elsewhere, `#6229`).
    var roomCompacting: Bool { !elsewhere && compacting }

    /// At rest and a message cannot be typed in: the user's to see to, drawn as what waits on the user; gone when its
    /// reason is, and nothing is sent out for it. Preserved while `state == .idle` even when `elsewhere == true` (`#6229`).
    var sayHeld: Bool { state == .idle && sayBlocked != nil && sayBlocked != Self.sayTrying }

    /// `打不进去：输入框里有字` at rest, `正在尝试投递` while one is on its way, what it waits on the user for when the
    /// service names it (agy asking to be rated). Suppressed in `.waiting` when `elsewhere == true` (`#6229`).
    var blockedSays: String? {
        guard let why = sayBlocked else { return nil }
        switch state {
        case .idle: return why == Self.sayTrying ? why : "打不进去：\(why)"
        case .waiting: return elsewhere ? nil : why
        default: return nil
        }
    }

    /// Waiting on the user for what the service names: said in place of `Waiting`. Suppressed when `elsewhere == true`.
    var waitingSays: String? { !elsewhere && state == .waiting ? blockedSays : nil }

    /// How its mark is drawn: as what waits on the user while it is held at rest; neutral `.held` when its active
    /// `busy`/`waiting` turn belongs to another room (`#6229`); else as its state.
    var mark: SeatState.Mark? {
        if sayHeld { return .amber }
        if busyElsewhere { return .held }
        return state?.mark
    }

    /// Status text for member rows, cards, and `@`-mention lists: suppresses active `waiting`/`busy` when `elsewhere == true` (`#6229`).
    func statusWord(in look: InterfaceLook) -> String {
        if left != nil { return "Left" }
        if busyElsewhere { return "在别的群忙" }
        return waitingSays ?? state?.word(in: look) ?? "—"
    }
}

/// Model & effort catalog for a cross-node remote seat (`GET /rooms/:id/seats/:handle/models`, `#6229`).
public struct RemoteSeatModels: Decodable, Sendable, Hashable {
    public let terminal: TerminalInfo?
    public let models: [String: [TerminalModelOption]]
    public let defaults: [String: String]
    public let efforts: [String: [String]]
    public let effortDefaults: [String: String]
    public let daybreak: [String: Bool]
    public let profileModels: [String: [String: TerminalList.ProfileModelList]]

    private enum CodingKeys: String, CodingKey { case terminal, models, defaults, efforts, effortDefaults, daybreak, profileModels }

    public init(terminal: TerminalInfo? = nil, models: [String: [TerminalModelOption]] = [:], defaults: [String: String] = [:],
                efforts: [String: [String]] = [:], effortDefaults: [String: String] = [:], daybreak: [String: Bool] = [:],
                profileModels: [String: [String: TerminalList.ProfileModelList]] = [:]) {
        self.terminal = terminal
        self.models = models
        self.defaults = defaults
        self.efforts = efforts
        self.effortDefaults = effortDefaults
        self.daybreak = daybreak
        self.profileModels = profileModels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        terminal = (try? c.decodeIfPresent(TerminalInfo.self, forKey: .terminal)).flatMap { $0 }
        models = (try? c.decodeIfPresent([String: [TerminalModelOption]].self, forKey: .models)) ?? [:]
        defaults = (try? c.decodeIfPresent([String: String].self, forKey: .defaults)) ?? [:]
        efforts = (try? c.decodeIfPresent([String: [String]].self, forKey: .efforts)) ?? [:]
        effortDefaults = (try? c.decodeIfPresent([String: String].self, forKey: .effortDefaults)) ?? [:]
        daybreak = (try? c.decodeIfPresent([String: Bool].self, forKey: .daybreak)) ?? [:]
        profileModels = (try? c.decodeIfPresent([String: [String: TerminalList.ProfileModelList]].self, forKey: .profileModels)) ?? [:]
    }

    /// Adapts this remote catalog into a `TerminalList` so existing `offeredModels` and `EffortDisplay` helpers work uniformly.
    public var terminalList: TerminalList {
        TerminalList(terminals: terminal.map { [$0] } ?? [], agents: [], models: models, defaults: defaults,
                     efforts: efforts, effortDefaults: effortDefaults, daybreak: daybreak, profileModels: profileModels)
    }
}

/// A file a member changed after the moment it was taken back to (退代码, user #290): what putting it back would do.
public struct RewindFile: Decodable, Sendable, Hashable, Identifiable {
    public let path: String
    /// `restore`, or `remove` (it was made after that moment).
    public let action: String
    /// Changed since by someone else: left as it is unless forced.
    public let changed: Bool
    /// Its content from before is not known: it can not be put back.
    public let unknown: Bool?
    public var id: String { path }
    public init(path: String, action: String, changed: Bool, unknown: Bool? = nil) { self.path = path; self.action = action; self.changed = changed; self.unknown = unknown }
}

public struct RoomMessage: Decodable, Sendable, Hashable, Identifiable {
    public let seq: Int
    public let from: String
    /// The seats it is for, by handle; empty: written into the room, waking nobody.
    public let to: [String]
    public let replyTo: Int?
    public let text: String
    /// Milliseconds since 1970.
    public let at: Int64
    /// Files it comes with, by where they are on the node (§3 附件).
    public let files: [String]
    /// The task of the room's list it is about (`T3`), as a topic (2026-11-24); nil: about no one task.
    public let task: Int?
    /// `answer`: its sender waits for one (a question, a request); `none`: told for knowledge; nil: not said.
    public let expects: String?
    /// Deleted by the user (user #278): its words and files are gone; drawn as 「这条消息已删除」 in its place.
    public let deleted: Bool
    /// A member's answer beside its turn (its own `/btw`, docs/chatroom-v0.md §13): marked `Aside` by its name.
    public let aside: Bool
    /// Said by a member that was taken back to before it (user #288): it no longer remembers saying it.
    public let rewound: Bool
    /// Not posted by the member: its turn ended with nothing said in the room, and the service posted the last thing it
    /// said in its terminal for it (user #586) — marked 「转自终端」 by its name.
    public let relayed: Bool
    /// Said in a topic (the Mac's #568): the number of the message the topic hangs from; nil: in the room's own talk.
    public let topic: Int?
    /// Said in a topic and sent to the room's talk as well (「同时发送到群」).
    public let alsoRoom: Bool
    /// An answer in a chain of them (user #1493, lead #1504): the number of the message the chain begins with — b
    /// answers a and c answers b, both a's; nil from a service before it (the chain then found up `replyTo`).
    public let thread: Int?
    /// The app's own number the user sent it with (`Idempotency-Key`, lead #2490): a phone knows its message by it.
    /// Nil from a Mac before it, or sent without one.
    public let cid: String?

    public var id: Int { seq }
    public var date: Date { Date(timeIntervalSince1970: TimeInterval(at) / 1000) }

    /// A file's name, as the timeline shows it: the last part of where it is.
    public static func fileName(_ path: String) -> String {
        let name = path.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        return name.isEmpty ? path : name
    }

    /// The most files one message comes with (the service's own count).
    public static let maxFiles = 10

    /// A file the timeline draws as a picture, by its name.
    public static func isPicture(_ path: String) -> Bool {
        ["png", "jpg", "jpeg", "gif", "heic", "webp"].contains((fileName(path) as NSString).pathExtension.lowercased())
    }

    private enum CodingKeys: String, CodingKey { case seq, from, to, replyTo, text, at, files, task, expects, deleted, aside, rewound, relayed, topic, alsoRoom, thread, cid }

    public init(seq: Int, from: String, to: [String] = [], replyTo: Int? = nil, text: String, at: Int64 = 0, files: [String] = [], task: Int? = nil, expects: String? = nil, deleted: Bool = false, aside: Bool = false, rewound: Bool = false, relayed: Bool = false, topic: Int? = nil, alsoRoom: Bool = false, thread: Int? = nil, cid: String? = nil) {
        self.cid = cid
        self.thread = thread == seq ? nil : thread
        self.topic = topic
        self.alsoRoom = alsoRoom
        self.relayed = relayed
        self.rewound = rewound
        self.aside = aside
        self.expects = expects
        self.deleted = deleted
        self.files = files
        self.task = task
        self.seq = seq
        self.from = from
        self.to = to
        self.replyTo = replyTo
        self.text = text
        self.at = at
    }

    /// Deleted (删除, 撤回) as a read would have it now: no words, no files, its place kept — for a copy above the room's
    /// last messages, which a read of the room does not reach.
    public func asDeleted() -> RoomMessage {
        RoomMessage(seq: seq, from: from, to: to, replyTo: replyTo, text: "", at: at, files: [], task: task, expects: expects, deleted: true, aside: aside,
                    rewound: rewound, relayed: relayed, topic: topic, alsoRoom: alsoRoom, thread: thread, cid: cid)
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int.self, forKey: .seq)
        from = try c.decode(String.self, forKey: .from)
        to = (try? c.decode([String].self, forKey: .to)) ?? []
        replyTo = (try? c.decodeIfPresent(Int.self, forKey: .replyTo)).flatMap { $0 }
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
        at = (try? c.decode(Int64.self, forKey: .at)) ?? 0
        files = (try? c.decode([String].self, forKey: .files)) ?? []
        task = (try? c.decodeIfPresent(Int.self, forKey: .task)).flatMap { $0 }
        expects = (try? c.decodeIfPresent(String.self, forKey: .expects)).flatMap { $0 }
        deleted = c.contains(.deleted) && !((try? c.decodeNil(forKey: .deleted)) ?? true)
        aside = (try? c.decodeIfPresent(Bool.self, forKey: .aside)) == true
        rewound = c.contains(.rewound) && !((try? c.decodeNil(forKey: .rewound)) ?? true)
        relayed = (try? c.decodeIfPresent(Bool.self, forKey: .relayed)) == true
        topic = (try? c.decodeIfPresent(Int.self, forKey: .topic)).flatMap { $0 }
        alsoRoom = (try? c.decodeIfPresent(Bool.self, forKey: .alsoRoom)) == true
        let thread = (try? c.decodeIfPresent(Int.self, forKey: .thread)).flatMap { $0 }
        self.thread = thread == seq ? nil : thread
        cid = (try? c.decodeIfPresent(String.self, forKey: .cid)).flatMap { $0 }
    }

    /// Who may be taken back by recalling it (the Mac's rule): its sender if a member, or the members it was for.
    public var recallable: Bool { !deleted && (from != RoomSeat.you || to.contains { $0 != RoomSeat.you }) }

    /// Folded in the timeline (user #280): more than `lines` lines, or more characters than that many wide lines hold.
    public static func isLong(_ text: String, lines: Int = 12) -> Bool {
        var n = 1
        for c in text where c == "\n" { n += 1; if n > lines { return true } }
        return text.count > lines * 60
    }
}

/// The room's pinned notes (§9): one text every member reads and replaces whole.
public struct RoomNotes: Decodable, Sendable, Hashable {
    public let text: String
    /// Milliseconds since 1970.
    public let at: Int64
    /// The seat that wrote them last.
    public let by: String

    public var date: Date { Date(timeIntervalSince1970: TimeInterval(at) / 1000) }

    public init(text: String, at: Int64 = 0, by: String = RoomSeat.you) {
        self.text = text
        self.at = at
        self.by = by
    }
}

/// How a task of the room's list stands (§9).
public enum RoomTaskState: String, Sendable, Hashable, CaseIterable {
    /// `blocked`: its owner can not go on — waiting on someone or something, said in its note (2026-11-24).
    case todo, doing, blocked, done

    /// The list's heading for the tasks that stand so.
    public var word: String {
        switch self {
        case .todo: return "To Do"
        case .doing: return "Doing"
        case .blocked: return "Blocked"
        case .done: return "Done"
        }
    }

    /// In the room's own words (the task drawer, a task's card).
    public var says: String {
        switch self {
        case .todo: return "未开始"
        case .doing: return "进行中"
        case .blocked: return "卡住"
        case .done: return "已完成"
        }
    }
}

/// One task of the room's list (§9): every member reads it, adds to it and takes from it.
public struct RoomTask: Decodable, Sendable, Hashable, Identifiable {
    /// Its number in the room, written `T<n>`; never used again.
    public let n: Int
    public let title: String
    public let detail: String?
    /// A state this app does not know reads as to do.
    public let state: RoomTaskState
    /// The seat whose it is, by handle.
    public let owner: String?
    /// The seat that added it.
    public let by: String
    /// Milliseconds since 1970.
    public let createdAt: Int64
    public let updatedAt: Int64
    /// The tasks that come first, by number.
    public let after: [Int]
    /// What was last said of it by whoever changed it.
    public let note: String?
    /// The message its talk hangs from (the Mac's c3827f79): its topic, closed when it is done; nil from a Mac before.
    public internal(set) var topic: Int?

    public var id: Int { n }
    public var name: String { "T\(n)" }

    private enum CodingKeys: String, CodingKey { case n, title, detail, state, owner, by, createdAt, updatedAt, after, note, topic }

    public init(n: Int, title: String, detail: String? = nil, state: RoomTaskState = .todo, owner: String? = nil, by: String = RoomSeat.you,
                createdAt: Int64 = 0, updatedAt: Int64 = 0, after: [Int] = [], note: String? = nil, topic: Int? = nil) {
        self.topic = topic
        self.n = n
        self.title = title
        self.detail = detail
        self.state = state
        self.owner = owner
        self.by = by
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.after = after
        self.note = note
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = try c.decode(Int.self, forKey: .n)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        detail = (try? c.decodeIfPresent(String.self, forKey: .detail)).flatMap { $0 }
        state = (try? c.decode(String.self, forKey: .state)).flatMap(RoomTaskState.init(rawValue:)) ?? .todo
        owner = (try? c.decodeIfPresent(String.self, forKey: .owner)).flatMap { $0 }
        by = (try? c.decode(String.self, forKey: .by)) ?? RoomSeat.you
        createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        updatedAt = (try? c.decode(Int64.self, forKey: .updatedAt)) ?? 0
        after = (try? c.decode([Int].self, forKey: .after)) ?? []
        note = (try? c.decodeIfPresent(String.self, forKey: .note)).flatMap { $0 }
        topic = (try? c.decodeIfPresent(Int.self, forKey: .topic)).flatMap { $0 }
    }
}

/// How a room's tasks stand, as the list of rooms has it.
public struct RoomTaskCounts: Decodable, Sendable, Hashable {
    public let todo: Int
    public let doing: Int
    public let done: Int

    private enum CodingKeys: String, CodingKey { case todo, doing, done }

    public init(todo: Int = 0, doing: Int = 0, done: Int = 0) {
        self.todo = todo
        self.doing = doing
        self.done = done
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        todo = (try? c.decode(Int.self, forKey: .todo)) ?? 0
        doing = (try? c.decode(Int.self, forKey: .doing)) ?? 0
        done = (try? c.decode(Int.self, forKey: .done)) ?? 0
    }

    /// Not done yet.
    public var open: Int { todo + doing }
}

/// A member saying which files it is changing (§9): a word to the others, not a lock, and gone by itself at `until`.
public struct RoomClaim: Decodable, Sendable, Hashable, Identifiable {
    public let handle: String
    /// Files or folders, as the member wrote them.
    public let paths: [String]
    public let why: String?
    /// Milliseconds since 1970.
    public let at: Int64
    public let until: Int64

    public var id: String { handle }
    public var ends: Date { Date(timeIntervalSince1970: TimeInterval(until) / 1000) }

    private enum CodingKeys: String, CodingKey { case handle, paths, why, at, until }

    public init(handle: String, paths: [String], why: String? = nil, at: Int64 = 0, until: Int64) {
        self.handle = handle
        self.paths = paths
        self.why = why
        self.at = at
        self.until = until
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handle = try c.decode(String.self, forKey: .handle)
        paths = (try? c.decode([String].self, forKey: .paths)) ?? []
        why = (try? c.decodeIfPresent(String.self, forKey: .why)).flatMap { $0 }
        at = (try? c.decode(Int64.self, forKey: .at)) ?? 0
        until = (try? c.decode(Int64.self, forKey: .until)) ?? 0
    }

    /// The files by name, the first `limit` of them and how many more: `phone.ts, clash-v0.md +2`.
    public func names(limit: Int = 2) -> String {
        let names = paths.map(RoomMessage.fileName)
        let shown = names.prefix(max(1, limit)).joined(separator: ", ")
        return names.count > max(1, limit) ? "\(shown) +\(names.count - max(1, limit))" : shown
    }

    /// When it ends by itself: `until 14:30`.
    public func untilWord(calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: ends)
        return String(format: "until %02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

/// A file in a room's shared folder (§9).
public struct RoomFile: Decodable, Sendable, Hashable, Identifiable {
    /// Where it is under the folder.
    public let path: String
    public let size: Int64
    /// Milliseconds since 1970.
    public let modifiedAt: Double

    public var id: String { path }
    public var modified: Date { Date(timeIntervalSince1970: modifiedAt / 1000) }

    private enum CodingKeys: String, CodingKey { case path, size, modifiedAt }

    public init(path: String, size: Int64 = 0, modifiedAt: Double = 0) {
        self.path = path
        self.size = size
        self.modifiedAt = modifiedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        size = (try? c.decode(Int64.self, forKey: .size)) ?? 0
        modifiedAt = (try? c.decode(Double.self, forKey: .modifiedAt)) ?? 0
    }
}

/// What is in a room's shared folder, the newest first; `more`: the folder holds more than was listed.
public struct RoomFiles: Decodable, Sendable, Hashable {
    /// Where the folder is on the Mac.
    public let folder: String
    public let files: [RoomFile]
    public let more: Bool

    private enum CodingKeys: String, CodingKey { case folder, files, more }

    public init(folder: String, files: [RoomFile] = [], more: Bool = false) {
        self.folder = folder
        self.files = files
        self.more = more
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folder = (try? c.decode(String.self, forKey: .folder)) ?? ""
        files = (try? c.decode([RoomFile].self, forKey: .files)) ?? []
        more = (try? c.decode(Bool.self, forKey: .more)) ?? false
    }

    /// Where a file of the folder is on the Mac.
    public static func whole(_ path: String, in folder: String) -> String { folder.hasSuffix("/") ? folder + path : folder + "/" + path }

    /// The most of one file the room's own routes give or take.
    public static let maxFileBytes: Int64 = 25 * 1024 * 1024

    /// Where a file is under the room's shared folder, as the room's own file route takes it; nil for one that is
    /// not in the folder — or is not one the route would give (a part that is `..` or begins with a dot) — which is
    /// then asked of the Mac's Files routes instead.
    public static func relative(_ path: String, in folder: String) -> String? {
        let base = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        guard !base.isEmpty, path.hasPrefix(base + "/") else { return nil }
        let under = String(path.dropFirst(base.count + 1))
        let parts = under.split(separator: "/", omittingEmptySubsequences: false)
        guard !under.isEmpty, !parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else { return nil }
        return under
    }
}

/// Where a message is on its way to a seat (§5). Dealt with, there is no receipt.
public enum RoomReceipt: String, Sendable, Hashable {
    case sent, queued, delivered, ended

    public var word: String {
        switch self {
        case .sent: return "Sent"
        case .queued: return "Queued"
        case .delivered: return "Delivered"
        case .ended: return "Ended"
        }
    }

    public var tick: String {
        switch self {
        case .sent: return "·"
        case .queued: return "…"
        case .delivered: return "✓"
        case .ended: return "×"
        }
    }
}

/// Per-channel Reduce Interruptions override (`room.quiet`, user #5424):
/// `.inherit` follows the Mac's global setting (decoded from absent/`null`; encoded as explicit JSON `null` on `PATCH`),
/// `.on` forces quiet mode on (`true`), and `.off` forces it off (`false`).
public enum RoomQuietMode: String, CaseIterable, Hashable, Sendable {
    case inherit
    case on
    case off

    public init(quiet: Bool?) {
        switch quiet {
        case nil: self = .inherit
        case true?: self = .on
        case false?: self = .off
        }
    }

    /// Raw `room.quiet` value (`nil` = inherit global default).
    public var quiet: Bool? {
        switch self {
        case .inherit: nil
        case .on: true
        case .off: false
        }
    }

    /// User-facing label (`Default` / `On` / `Off`).
    public var label: String {
        switch self {
        case .inherit: "Default"
        case .on: "On"
        case .off: "Off"
        }
    }
}

public struct RoomInfo: Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let topic: String
    public let paused: Bool
    /// Per-channel Reduce Interruptions override (user #5424); `nil` follows the global default.
    public let quiet: Bool?
    public var quietMode: RoomQuietMode { RoomQuietMode(quiet: quiet) }
    public let createdAt: Int64
    public let lastSeq: Int
    public let readSeq: Int
    /// Sessions have sent one another this many messages with no word from the user (§7); nil under the room's limit.
    /// The user is told; nothing is stopped.
    public let rounds: Int?
    public let roundsLimit: Int
    /// The dispatch desk (调度台): the user and the dispatch session; what the user says there is for the dispatch,
    /// with no `@`.
    public let desk: Bool
    /// When the service dissolves it on its own (ms since 1970; dispatch-rooms/phones.md §2); nil: never.
    public let endsAt: Int64?
    /// When its messages were cleared, and up to which (Clear Messages, user #4555); nil: never.
    public internal(set) var cleared: RoomCleared?

    private enum CodingKeys: String, CodingKey { case id, name, topic, paused, quiet, createdAt, lastSeq, readSeq, rounds, roundsLimit, desk, endsAt, cleared }

    public init(id: String, name: String, topic: String = "", paused: Bool = false, createdAt: Int64 = 0, lastSeq: Int = 0, readSeq: Int = 0, rounds: Int? = nil, roundsLimit: Int = 6, desk: Bool = false, endsAt: Int64? = nil, cleared: RoomCleared? = nil, quiet: Bool? = nil) {
        self.cleared = cleared
        self.quiet = quiet
        self.endsAt = endsAt
        self.desk = desk
        self.rounds = rounds
        self.roundsLimit = roundsLimit
        self.id = id
        self.name = name
        self.topic = topic
        self.paused = paused
        self.createdAt = createdAt
        self.lastSeq = lastSeq
        self.readSeq = readSeq
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        topic = (try? c.decode(String.self, forKey: .topic)) ?? ""
        paused = (try? c.decode(Bool.self, forKey: .paused)) ?? false
        quiet = (try? c.decodeIfPresent(Bool.self, forKey: .quiet)).flatMap { $0 }
        createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        lastSeq = (try? c.decode(Int.self, forKey: .lastSeq)) ?? 0
        readSeq = (try? c.decode(Int.self, forKey: .readSeq)) ?? 0
        rounds = (try? c.decodeIfPresent(Int.self, forKey: .rounds)).flatMap { $0 }
        endsAt = RoomLifetime.decode(c, .endsAt)
        cleared = RoomCleared.decode(c, .cleared)
        roundsLimit = (try? c.decode(Int.self, forKey: .roundsLimit)) ?? 6
        desk = (try? c.decode(Bool.self, forKey: .desk)) ?? false
    }
}

/// A topic as the timeline shows it under the message it hangs from (the Mac's #568): its replies, the last one, who
/// has spoken in it; closed with what it came to; who follows it and how far the user has read it.
public struct RoomTopicInfo: Decodable, Sendable, Hashable {
    public struct Last: Decodable, Sendable, Hashable {
        public let seq: Int
        public let from: String
        public let at: Int64
        public init(seq: Int, from: String, at: Int64) { self.seq = seq; self.from = from; self.at = at }
        public var date: Date { Date(timeIntervalSince1970: TimeInterval(at) / 1000) }
    }
    public struct Closed: Decodable, Sendable, Hashable {
        public let at: Int64
        public let by: String
        public let text: String
        public init(at: Int64 = 0, by: String = RoomSeat.you, text: String) { self.at = at; self.by = by; self.text = text }
    }
    public let replies: Int
    public let last: Last?
    /// Who has spoken in it, first to last.
    public let people: [String]
    public let closed: Closed?
    public let followers: [String]
    /// The last of it the user has read.
    public let seen: Int?
    /// The user follows it (user #782): said so, or began it or spoke in it and has not said not. A service before
    /// says nothing: followed, as it was.
    public let following: Bool
    /// The service said whether the user follows it (not taken for granted): a chain of answers' from 45c5c9ae on
    /// (lead #1523).
    public let saysFollowing: Bool
    /// Its last two replies, each in a line.
    public let recent: [RoomTopicReply]
    /// The answers to its message said in the room, not in it; nil from a service before.
    public let answers: Int?
    /// Its first message in a line, as the service has it (user #833: a room's topics listed, their first message perhaps
    /// not on the page); nil from a service before 1.5.12.
    public let title: String?

    private enum CodingKeys: String, CodingKey { case replies, last, people, closed, followers, seen, following, recent, answers, title }

    public init(replies: Int, last: Last? = nil, people: [String] = [], closed: Closed? = nil, followers: [String] = [], seen: Int? = nil,
                following: Bool = true, recent: [RoomTopicReply] = [], answers: Int? = nil, title: String? = nil) {
        self.replies = replies; self.last = last; self.people = people; self.closed = closed; self.followers = followers; self.seen = seen
        self.following = following; self.recent = recent; self.answers = answers; self.title = title; saysFollowing = true
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        replies = (try? c.decodeIfPresent(Int.self, forKey: .replies)).flatMap { $0 } ?? 0
        last = (try? c.decodeIfPresent(Last.self, forKey: .last)).flatMap { $0 }
        people = (try? c.decodeIfPresent([String].self, forKey: .people)).flatMap { $0 } ?? []
        closed = (try? c.decodeIfPresent(Closed.self, forKey: .closed)).flatMap { $0 }
        followers = (try? c.decodeIfPresent([String].self, forKey: .followers)).flatMap { $0 } ?? []
        seen = (try? c.decodeIfPresent(Int.self, forKey: .seen)).flatMap { $0 }
        let said = (try? c.decodeIfPresent(Bool.self, forKey: .following)).flatMap { $0 }
        following = said ?? true
        saysFollowing = said != nil
        recent = ((try? c.decodeIfPresent([RoomTopicReply].self, forKey: .recent)).flatMap { $0 } ?? []).suffix(2)
        answers = (try? c.decodeIfPresent(Int.self, forKey: .answers)).flatMap { $0 }
        title = (try? c.decodeIfPresent(String.self, forKey: .title)).flatMap { $0 }
    }

    /// Something in it the user has not read: its last reply is another's, after where the user read to.
    public var unseen: Bool { guard let last, replies > 0 else { return false }; return last.from != RoomSeat.you && last.seq > (seen ?? 0) }
    /// Followed, as the service says (user #782).
    public var followed: Bool { following }
    /// Something unread in one the user follows: the room's topic list marks it (user #833).
    public var news: Bool { following && unseen }
    /// Shown under the message it hangs from: answered, or closed.
    public var shows: Bool { replies > 0 || closed != nil }

    /// Topics as the service sends them, by the number of the message each hangs from.
    static func keyed(_ raw: [String: RoomTopicInfo]) -> [Int: RoomTopicInfo] {
        raw.reduce(into: [:]) { out, e in if let n = Int(e.key) { out[n] = e.value } }
    }
}

/// A reply of a topic in a line (user #782: 消息下面露出最近 2 条回复): who, what — `[文件]` for files alone,
/// `（已删除）` when deleted.
public struct RoomTopicReply: Decodable, Sendable, Hashable, Identifiable {
    public let seq: Int
    public let from: String
    public let text: String
    public let at: Int64
    /// How many files it came with: the service says a count (a message read here, its files counted).
    public let files: Int
    public let deleted: Bool

    public var id: Int { seq }
    public var date: Date { Date(timeIntervalSince1970: TimeInterval(at) / 1000) }

    private enum CodingKeys: String, CodingKey { case seq, from, text, at, files, deleted }

    public init(seq: Int, from: String, text: String, at: Int64 = 0, files: Int = 0, deleted: Bool = false) {
        self.seq = seq; self.from = from; self.text = text; self.at = at; self.files = files; self.deleted = deleted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int.self, forKey: .seq)
        from = (try? c.decode(String.self, forKey: .from)) ?? ""
        text = (try? c.decodeIfPresent(String.self, forKey: .text)).flatMap { $0 } ?? ""
        at = (try? c.decode(Int64.self, forKey: .at)) ?? 0
        files = (try? c.decodeIfPresent(Int.self, forKey: .files)).flatMap { $0 } ?? (try? c.decodeIfPresent([String].self, forKey: .files)).flatMap { $0 }?.count ?? 0
        deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)).flatMap { $0 } ?? false
    }

    /// A message of the room as such a line: its words in one.
    public init(_ m: RoomMessage) {
        self.init(seq: m.seq, from: m.from, text: RoomRow.quote(m.text), at: m.at, files: m.files.count, deleted: m.deleted)
    }

    /// What the line says (fenced code-block delimiter lines stripped before flattening, `#6460`).
    public var line: String {
        if deleted { return "（已删除）" }
        let words = RoomMarkdown.stripFences(text)
        return words.isEmpty && files > 0 ? "[文件]" : words
    }
}

/// A topic the user follows, in any room (`GET /rooms/topics`, user #782): the Rooms list's 「话题」.
public struct RoomFollowedTopic: Decodable, Sendable, Hashable, Identifiable {
    public struct Last: Decodable, Sendable, Hashable {
        public let seq: Int
        public let from: String
        public let at: Int64
        public let text: String
        public var date: Date { Date(timeIntervalSince1970: TimeInterval(at) / 1000) }
        public init(seq: Int, from: String, at: Int64, text: String) { self.seq = seq; self.from = from; self.at = at; self.text = text }
        private enum CodingKeys: String, CodingKey { case seq, from, at, text }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            seq = (try? c.decode(Int.self, forKey: .seq)) ?? 0
            from = (try? c.decode(String.self, forKey: .from)) ?? ""
            at = (try? c.decode(Int64.self, forKey: .at)) ?? 0
            text = (try? c.decodeIfPresent(String.self, forKey: .text)).flatMap { $0 } ?? ""
        }
    }
    public let room: String
    public let roomName: String
    public let n: Int
    public let title: String
    /// With the answers said in the room.
    public let replies: Int
    public let last: Last?
    public let unseen: Bool
    public let closed: Bool
    /// Its last two replies, the older first (user #833: the Topics page shows them); none from a service before 1.5.12.
    public let recent: [RoomTopicReply]
    /// Its status, as the service says it (`task`; user #837).
    public let status: RoomTopicStatus?
    /// Who wrote its last replies and who owns it, as its room draws them (lead #2362); none from a service before 1.5.22.
    public let faces: [RoomTopicFace]

    public var id: String { "\(room)#\(n)" }

    private enum CodingKeys: String, CodingKey { case room, roomName, n, title, replies, last, unseen, closed, recent, status = "task", faces }

    public init(room: String, roomName: String, n: Int, title: String, replies: Int = 0, last: Last? = nil, unseen: Bool = false, closed: Bool = false,
                recent: [RoomTopicReply] = [], status: RoomTopicStatus? = nil, faces: [RoomTopicFace] = []) {
        self.room = room; self.roomName = roomName; self.n = n; self.title = title; self.replies = replies; self.last = last; self.unseen = unseen; self.closed = closed
        self.recent = recent; self.status = status; self.faces = faces
    }

    /// The face `handle` is drawn with; nil: drawn as before (a service without faces, a handle not among them).
    public func face(of handle: String) -> RoomTopicFace? { faces.first { $0.handle == handle } }

    /// The name the user goes by as this topic's faces say it: `.some(nil)` the Mac says they have set none; nil it
    /// says nothing.
    public var yourName: String?? { faces.first { $0.isUser && $0.saysName }.map(\.name) }

    /// The name the user goes by as the first of `topics` that says it says it; nil none says it.
    public static func yourName(in topics: [RoomFollowedTopic]) -> String?? {
        for topic in topics { if let said = topic.yourName { return said } }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        room = try c.decode(String.self, forKey: .room)
        n = try c.decode(Int.self, forKey: .n)
        roomName = (try? c.decode(String.self, forKey: .roomName)) ?? ""
        title = (try? c.decode(String.self, forKey: .title)) ?? "#\(n)"
        replies = (try? c.decode(Int.self, forKey: .replies)) ?? 0
        last = (try? c.decodeIfPresent(Last.self, forKey: .last)).flatMap { $0 }
        unseen = (try? c.decode(Bool.self, forKey: .unseen)) ?? false
        // `closed` as the service says it: a flag, or what it came to.
        closed = (try? c.decode(Bool.self, forKey: .closed)) ?? ((try? c.decodeNil(forKey: .closed)) == false && c.contains(.closed))
        recent = ((try? c.decodeIfPresent([Lenient<RoomTopicReply>].self, forKey: .recent)).flatMap { $0 } ?? []).compactMap(\.value).suffix(2)
        status = (try? c.decodeIfPresent(RoomTopicStatus.self, forKey: .status)).flatMap { $0 }
        faces = ((try? c.decodeIfPresent([Lenient<RoomTopicFace>].self, forKey: .faces)).flatMap { $0 } ?? []).compactMap(\.value)
    }
}

/// One of a followed topic's faces (lead #2362, user #2355): with no room's seats at hand, the Topics page drew the user
/// as the default YOU and everyone else by their initials. A seat's face and the avatars it chose, the user's with the
/// name they go by.
public struct RoomTopicFace: Decodable, Sendable, Hashable {
    public let handle: String
    /// `user` or `session`, as the seat's.
    public let kind: String?
    public let face: RoomFace?
    public let avatar: RoomAvatar?
    /// The user's: the name they go by; nil they have set none (or another's, which has none).
    public let name: String?
    /// The Mac said the user's name, or that they have set none (`name` in what it sent).
    public let saysName: Bool

    public var isUser: Bool { kind == "user" || handle == RoomSeat.you }

    private enum CodingKeys: String, CodingKey { case handle, kind, face, avatar, name }

    public init(handle: String, kind: String? = nil, face: RoomFace? = nil, avatar: RoomAvatar? = nil, name: String? = nil, saysName: Bool = false) {
        self.handle = handle; self.kind = kind; self.face = face; self.avatar = avatar; self.name = name; self.saysName = saysName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handle = try c.decode(String.self, forKey: .handle)
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)).flatMap { $0 }
        face = (try? c.decodeIfPresent(RoomFace.self, forKey: .face)).flatMap { $0 }
        avatar = (try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)).flatMap { $0 }
        let named = (try? c.decodeIfPresent(String.self, forKey: .name)).flatMap { $0 }
        name = named.flatMap { $0.isEmpty ? nil : $0 }
        saysName = named != nil || (try? c.decodeNil(forKey: .name)) == true
    }
}

public struct RoomFollowedTopics: Decodable, Sendable, Hashable {
    public let topics: [RoomFollowedTopic]
    private enum CodingKeys: String, CodingKey { case topics }
    public init(topics: [RoomFollowedTopic]) { self.topics = topics }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        topics = ((try? c.decode([Lenient<RoomFollowedTopic>].self, forKey: .topics)) ?? []).compactMap(\.value)
    }
}

/// One of a list read as far as it reads: what does not is left out.
struct Lenient<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

/// Chains of answers (user #1493, lead #1496): b answers a and c answers b — the three of them one talk, a's.
public enum RoomChains {
    /// The message whose talk message `seq` is in (user #773: 回复 A 和 B 各开一个话题不对): the topic it was said in,
    /// the chain it is in as the service says (`thread`, as the service's own reckoning: before a topic hanging from
    /// it), its own when a topic hangs from it, else up the answers to the first message — as far as `message` goes
    /// (the one answered last found is taken when it is not there).
    public static func root(of seq: Int, topics: [Int: RoomTopicInfo], message: (Int) -> RoomMessage?) -> Int {
        var at = seq
        var been: Set<Int> = []
        while been.insert(at).inserted, let m = message(at) {
            if let n = m.topic ?? m.thread { return n }
            guard topics[at] == nil, let up = m.replyTo, up != at else { break }
            at = up
        }
        return at
    }

    /// Each answer's chain, by the answer's seq: the message it begins with (`root`). Messages that answer nothing
    /// are not in it.
    public static func roots(_ messages: [RoomMessage], topics: [Int: RoomTopicInfo]) -> [Int: Int] {
        let bySeq = Dictionary(messages.map { ($0.seq, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [Int: Int] = [:]
        for m in messages {
            if let n = m.thread { out[m.seq] = m.topic ?? n; continue }
            guard let up = m.replyTo, up != m.seq else { continue }
            out[m.seq] = m.topic ?? root(of: up, topics: topics) { bySeq[$0] }
        }
        return out
    }

    /// The talk a message of the room's timeline opens (「在话题里回复」): its own where it is a topic of its own — one
    /// hangs from it, or it has a status (review #1857: a reply #2 with its own, though its chain is #1's) — and the
    /// one it was said in is not; else as `root` reckons. The same talk as the topic list opens.
    public static func opened(_ m: RoomMessage, in detail: RoomDetail, message: (Int) -> RoomMessage?) -> Int {
        if m.topic == nil, detail.topics[m.seq] != nil || detail.topicStatus(m.seq) != nil { return m.seq }
        return root(of: m.seq, topics: detail.topics) { $0 == m.seq ? m : message($0) }
    }

    /// The first message of the conversation `at` is in, as the service reads it (`threadOf`): the topic it was said in,
    /// the chain it is in, else its own — from `at` as given among `messages` (review #1695).
    public static func head(of at: Int, in messages: [RoomMessage]) -> Int {
        guard let m = messages.first(where: { $0.seq == at }) else { return at }
        return m.topic ?? m.thread ?? at
    }

    /// A topic's messages as its page shows them: the one it hangs from, those said in it, every answer whose chain
    /// leads up to it, and what is said in a topic hanging from one of those (the service gives those too, lead
    /// #1504) — not the rest of a page a service before gives.
    public static func keep(_ messages: [RoomMessage], of topic: Int) -> [RoomMessage] {
        let bySeq = Dictionary(messages.map { ($0.seq, $0) }, uniquingKeysWith: { first, _ in first })
        func leads(_ m: RoomMessage) -> Bool {
            var at: RoomMessage? = m
            var been: Set<Int> = []
            while let x = at, been.insert(x.seq).inserted {
                if x.seq == topic || x.topic == topic || x.thread == topic { return true }
                guard let up = x.topic ?? x.thread ?? x.replyTo else { return false }
                if up == topic { return true }
                at = bySeq[up]
            }
            return false
        }
        return messages.filter(leads)
    }
}

/// What the timeline says under a message of the talk about it (user #724: 回复和话题用同一个面板): its topic's
/// replies and the answers to it said in the room, together — how many, who, the last, whether something is new.
public struct RoomThread: Sendable, Hashable {
    public let replies: Int
    /// Who has spoken in it, first to last.
    public let people: [String]
    public let last: RoomTopicInfo.Last?
    /// Something new in a topic the user follows (user #782: 「N 条新」只给关注的话题).
    public let unseen: Bool
    /// The last two replies, shown over the count (user #782).
    public let recent: [RoomTopicReply]

    public init(replies: Int, people: [String] = [], last: RoomTopicInfo.Last? = nil, unseen: Bool = false, recent: [RoomTopicReply] = []) {
        self.replies = replies; self.people = people; self.last = last; self.unseen = unseen; self.recent = recent
    }

    /// The threads of the room's talk by the message each hangs from: an open topic answered, with every answer to it
    /// said in the room (user #765: as many as its page holds); or answers alone, not all straight under what they
    /// answer, which say so themselves (the Mac's rule, user #669). A closed topic is its own line. `readSeq`: an answer
    /// after it, another's, is new.
    /// A chain of answers is the first one's (user #1493): b answers a and c answers b — both under a, none under b.
    public static func of(_ messages: [RoomMessage], topics: [Int: RoomTopicInfo], readSeq: Int) -> [Int: RoomThread] {
        let roots = RoomChains.roots(messages, topics: topics)
        var answers: [Int: [RoomMessage]] = [:]
        for m in messages { if let n = roots[m.seq], n != m.seq, m.topic != n { answers[n, default: []].append(m) } }
        let open = { (n: Int) in topics[n].map { $0.closed == nil && $0.replies > 0 } ?? false }
        for (i, m) in messages.enumerated() where !open(m.seq) {
            guard let of = answers[m.seq] else { continue }
            var next = i + 1, adjacent = 0
            while next < messages.count, roots[messages[next].seq] == m.seq { adjacent += 1; next += 1 }
            if adjacent == of.count { answers[m.seq] = nil }
        }
        var out: [Int: RoomThread] = [:]
        for m in messages where m.topic == nil {
            let topic = topics[m.seq].flatMap { $0.closed == nil && $0.replies > 0 ? $0 : nil }
            let said = answers[m.seq] ?? []
            guard topic != nil || !said.isEmpty else { continue }
            var people = topic?.people ?? []
            for a in said where !people.contains(a.from) { people.append(a.from) }
            let lastAnswer = said.last.map { RoomTopicInfo.Last(seq: $0.seq, from: $0.from, at: $0.at) }
            let last = [topic?.last, lastAnswer].compactMap { $0 }.max { $0.seq < $1.seq }
            // New only in a topic the user follows (user #782); answers alone are no topic to follow.
            let unseen = topic.map { $0.unseen && $0.following } ?? false
            // The service counts its answers in the room, those not on this page too.
            let answered = topic?.answers.map { max($0, said.count) } ?? said.count
            // Its own last two replies, or the last two answers; with both, the last two of them.
            let recent = (topic?.recent ?? []) + said.suffix(2).map(RoomTopicReply.init)
            out[m.seq] = RoomThread(replies: (topic?.replies ?? 0) + answered, people: people, last: last, unseen: unseen,
                                    recent: Array(recent.sorted { $0.seq < $1.seq }.suffix(2)))
        }
        return out
    }
}

/// A room as its page has it: the seats as they are now, the last messages, and what has not arrived.
public struct RoomDetail: Decodable, Sendable, Hashable {
    public let room: RoomInfo
    public let seats: [RoomSeat]
    public let messages: [RoomMessage]
    /// Message number → handle → where it is.
    public let receipts: [Int: [String: RoomReceipt]]
    /// Why a session named when the room was made could not be seated.
    public let problems: [String]
    public let notes: RoomNotes?
    /// The room's task list (§9), in the order the tasks were added; none from a Mac that has no list.
    public let tasks: [RoomTask]
    /// Where the room's shared folder is on the Mac (§9); empty from a Mac that has none.
    public let folder: String
    /// Who has said which files they are changing, as far as it still holds.
    public let claims: [RoomClaim]
    /// What each task of the list has cost so far, by its number (2026-11-24).
    public let taskStats: [Int: RoomStats]
    /// Message number → the seats that have read it (given it whole, or read it themselves); kept for the newest few
    /// hundred.
    public let reads: [Int: [String]]
    /// The room's topics, by the number of the message each hangs from (the Mac's #568); none from a Mac without them.
    public let topics: [Int: RoomTopicInfo]
    /// The room's chains of answers no topic hangs from, by the message each begins with (user #1508: 有回复的消息就算一个
    /// 话题; lead #1514): listed with the topics, opened as one — all of them said in the room. None from a service before.
    public let threads: [Int: RoomTopicInfo]

    private enum CodingKeys: String, CodingKey { case room, seats, messages, receipts, problems, notes, tasks, folder, claims, taskStats, reads, topics, threads }

    public init(room: RoomInfo, seats: [RoomSeat], messages: [RoomMessage] = [], receipts: [Int: [String: RoomReceipt]] = [:], problems: [String] = [], notes: RoomNotes? = nil,
                tasks: [RoomTask] = [], folder: String = "", claims: [RoomClaim] = [], taskStats: [Int: RoomStats] = [:], reads: [Int: [String]] = [:], topics: [Int: RoomTopicInfo] = [:],
                threads: [Int: RoomTopicInfo] = [:]) {
        self.topics = topics
        self.threads = threads.filter { topics[$0.key] == nil }
        self.taskStats = taskStats
        self.reads = reads
        self.tasks = tasks
        self.folder = folder
        self.claims = claims
        self.notes = notes
        self.room = room
        self.seats = seats
        self.messages = messages
        self.receipts = receipts
        self.problems = problems
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        room = try c.decode(RoomInfo.self, forKey: .room)
        seats = (try? c.decode([RoomSeat].self, forKey: .seats)) ?? []
        messages = (try? c.decode([RoomMessage].self, forKey: .messages)) ?? []
        receipts = RoomDetail.receipts((try? c.decode([String: [String: String]].self, forKey: .receipts)) ?? [:])
        problems = (try? c.decode([String].self, forKey: .problems)) ?? []
        notes = (try? c.decodeIfPresent(RoomNotes.self, forKey: .notes)).flatMap { $0 }
        tasks = (try? c.decode([RoomTask].self, forKey: .tasks)) ?? []
        folder = (try? c.decode(String.self, forKey: .folder)) ?? ""
        claims = (try? c.decode([RoomClaim].self, forKey: .claims)) ?? []
        taskStats = ((try? c.decode([String: RoomStats].self, forKey: .taskStats)) ?? [:]).reduce(into: [:]) { out, e in if let n = Int(e.key) { out[n] = e.value } }
        reads = ((try? c.decode([String: [String]].self, forKey: .reads)) ?? [:]).reduce(into: [:]) { out, e in if let n = Int(e.key) { out[n] = e.value } }
        let topics = RoomTopicInfo.keyed((try? c.decode([String: RoomTopicInfo].self, forKey: .topics)) ?? [:])
        self.topics = topics
        // One a topic hangs from is listed as that topic (lead #1514 lists it once; kept so whatever the service says).
        threads = RoomTopicInfo.keyed((try? c.decode([String: RoomTopicInfo].self, forKey: .threads)) ?? [:]).filter { topics[$0.key] == nil }
    }

    static func receipts(_ raw: [String: [String: String]]) -> [Int: [String: RoomReceipt]] {
        var made: [Int: [String: RoomReceipt]] = [:]
        for (seq, of) in raw {
            guard let n = Int(seq) else { continue }
            let kept = of.compactMapValues(RoomReceipt.init(rawValue:))
            if !kept.isEmpty { made[n] = kept }
        }
        return made
    }

    /// The same room with other messages: those an `after` read added to the ones the page had (RoomReads).
    public func with(messages: [RoomMessage]) -> RoomDetail {
        RoomDetail(room: room, seats: seats, messages: messages, receipts: receipts, problems: problems, notes: notes, tasks: tasks, folder: folder,
                   claims: claims, taskStats: taskStats, reads: reads, topics: topics, threads: threads)
    }

    /// As it is once its messages up to `upTo` were cleared (user #4555): they and their topics gone, the rest as it was —
    /// a done task stays on the board, with no topic to open.
    public func clearedUpTo(_ upTo: Int) -> RoomDetail {
        var room = room
        if (room.cleared?.seq ?? -1) < upTo { room.cleared = RoomCleared(seq: upTo) }
        let tasks = tasks.map { task in
            var task = task
            if RoomClear.gone(task.topic, upTo) { task.topic = nil }
            return task
        }
        return RoomDetail(room: room, seats: seats, messages: messages.filter { $0.seq > upTo }, receipts: receipts.filter { $0.key > upTo }, problems: problems,
                          notes: notes, tasks: tasks, folder: folder, claims: claims, taskStats: taskStats, reads: reads.filter { $0.key > upTo },
                          topics: topics.filter { $0.key > upTo }, threads: threads.filter { $0.key > upTo })
    }

    public func seat(_ handle: String) -> RoomSeat? { seats.first { $0.handle == handle } }
    /// The sessions sitting now, in the order they sat down.
    public var sessions: [RoomSeat] { seats.filter { !$0.isUser && $0.here } }
    public func message(_ seq: Int) -> RoomMessage? { messages.first { $0.seq == seq } }

    /// The tasks that stand so, as the list shows them: by number, the ones done the last finished first.
    public func tasks(_ state: RoomTaskState) -> [RoomTask] {
        let of = tasks.filter { $0.state == state }
        return state == .done ? of.sorted { ($0.updatedAt, $0.n) > ($1.updatedAt, $1.n) } : of.sorted { $0.n < $1.n }
    }

    /// The tasks `task` still waits for: the ones that come first and are not done. One taken off the list holds
    /// nothing up.
    public func waits(_ task: RoomTask) -> [Int] {
        guard task.state != .done else { return [] }
        return task.after.filter { n in tasks.contains { $0.n == n && $0.state != .done } }
    }

    /// `waits for T1, T3`; nil when it waits for nothing.
    public func waitsWord(_ task: RoomTask) -> String? {
        let waits = waits(task)
        return waits.isEmpty ? nil : "waits for " + waits.map { "T\($0)" }.joined(separator: ", ")
    }

    /// Tasks not done yet.
    public var openTasks: Int { tasks.filter { $0.state != .done }.count }

    /// What a seat says it is changing, while that holds.
    public func claim(of handle: String, now: Date = Date()) -> RoomClaim? {
        claims.first { $0.handle == handle && !$0.paths.isEmpty && $0.ends > now }
    }
}

/// A room as the list has it.
public struct RoomSummary: Decodable, Sendable, Hashable, Identifiable {
    public struct Last: Decodable, Sendable, Hashable {
        public let seq: Int
        public let from: String
        public let text: String
        public let at: Int64

        public init(seq: Int, from: String, text: String, at: Int64) {
            self.seq = seq
            self.from = from
            self.text = text
            self.at = at
        }
    }

    public struct Sitter: Decodable, Sendable, Hashable {
        public let handle: String
        public let face: RoomFace?
    }

    public let id: String
    public let name: String
    public let topic: String
    public let paused: Bool
    /// Per-channel Reduce Interruptions override (user #5424); `nil` follows the global default.
    public let quiet: Bool?
    public var quietMode: RoomQuietMode { RoomQuietMode(quiet: quiet) }
    public let createdAt: Int64
    /// Seats taken, the user's among them.
    public let members: Int
    public let faces: [Sitter]
    public internal(set) var last: Last?
    /// Messages after what the user has seen; `forYou`: one of them names the user.
    public internal(set) var unread: Int
    public internal(set) var forYou: Bool
    /// Sessions talking among themselves with no word from the user (§7); nil under the room's limit.
    public let rounds: Int?
    /// How the room's tasks stand (§9); all zero from a Mac that has no list.
    public let tasks: RoomTaskCounts
    /// How many things in the room wait on the user's hand (`GET /rooms/attention`, 2026-11-24).
    public let attention: Int
    /// The dispatch desk (调度台): listed first.
    public let desk: Bool
    /// When the service dissolves it on its own (ms since 1970); nil: never.
    public let endsAt: Int64?
    /// When it was pinned to the top of the list (ms since 1970); nil: not pinned. The service lists the pinned
    /// first, the last pinned first; the phone keeps its order.
    public let pinnedAt: Int64?
    public var pinned: Bool { pinnedAt != nil }
    /// When its messages were cleared, and up to which (Clear Messages, user #4555); nil: never.
    public internal(set) var cleared: RoomCleared?

    private enum CodingKeys: String, CodingKey { case id, name, topic, paused, quiet, createdAt, members, faces, last, unread, forYou, rounds, tasks, attention, desk, endsAt, pinnedAt, cleared }

    public init(id: String, name: String, topic: String = "", paused: Bool = false, createdAt: Int64 = 0, members: Int = 1, faces: [Sitter] = [], last: Last? = nil, unread: Int = 0, forYou: Bool = false, rounds: Int? = nil,
                tasks: RoomTaskCounts = RoomTaskCounts(), attention: Int = 0, desk: Bool = false, endsAt: Int64? = nil, pinnedAt: Int64? = nil, cleared: RoomCleared? = nil, quiet: Bool? = nil) {
        self.cleared = cleared
        self.quiet = quiet
        self.pinnedAt = pinnedAt
        self.endsAt = endsAt
        self.desk = desk
        self.attention = attention
        self.tasks = tasks
        self.rounds = rounds
        self.id = id
        self.name = name
        self.topic = topic
        self.paused = paused
        self.createdAt = createdAt
        self.members = members
        self.faces = faces
        self.last = last
        self.unread = unread
        self.forYou = forYou
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        topic = (try? c.decode(String.self, forKey: .topic)) ?? ""
        paused = (try? c.decode(Bool.self, forKey: .paused)) ?? false
        quiet = (try? c.decodeIfPresent(Bool.self, forKey: .quiet)).flatMap { $0 }
        createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        members = (try? c.decode(Int.self, forKey: .members)) ?? 1
        faces = (try? c.decode([Sitter].self, forKey: .faces)) ?? []
        last = (try? c.decodeIfPresent(Last.self, forKey: .last)).flatMap { $0 }
        unread = (try? c.decode(Int.self, forKey: .unread)) ?? 0
        forYou = (try? c.decode(Bool.self, forKey: .forYou)) ?? false
        rounds = (try? c.decodeIfPresent(Int.self, forKey: .rounds)).flatMap { $0 }
        endsAt = RoomLifetime.decode(c, .endsAt)
        pinnedAt = RoomLifetime.decode(c, .pinnedAt)
        cleared = RoomCleared.decode(c, .cleared)
        tasks = (try? c.decode(RoomTaskCounts.self, forKey: .tasks)) ?? RoomTaskCounts()
        attention = (try? c.decode(Int.self, forKey: .attention)) ?? 0
        desk = (try? c.decode(Bool.self, forKey: .desk)) ?? false
    }

    /// As it is once its messages up to `upTo` were cleared: read before that, its last words and what was not seen of
    /// them are gone.
    public func clearedUpTo(_ upTo: Int) -> RoomSummary {
        var room = self
        if (cleared?.seq ?? -1) < upTo { room.cleared = RoomCleared(seq: upTo) }
        guard RoomClear.gone(last?.seq, upTo) else { return room }
        room.last = nil
        room.unread = 0
        room.forYou = false
        return room
    }

    /// The list's second line: who said the last thing and what (fenced code-block delimiter lines stripped before
    /// flattening newlines, `#6460`); the topic before anything was said.
    public var lastLine: String {
        guard let last else { return topic.isEmpty ? "还没有消息" : topic }
        let text = RoomMarkdown.stripFences(last.text)
        return "\(last.from == RoomSeat.you ? RoomSeat.youWord : last.from): \(text)"
    }
}

public struct RoomList: Decodable, Sendable, Hashable {
    public let rooms: [RoomSummary]

    public init(rooms: [RoomSummary]) { self.rooms = rooms }

    /// The rooms as the list shows them: the dispatch desk first, the rest in the order given.
    public var ordered: [RoomSummary] { rooms.filter(\.desk) + rooms.filter { !$0.desk } }

    /// Messages not seen yet, in all rooms: the tab's badge.
    public var unread: Int { rooms.reduce(0) { $0 + $1.unread } }
    /// Things that wait on the user's hand, in all rooms: the 等你处理 entry's count.
    public var attention: Int { rooms.reduce(0) { $0 + $1.attention } }
    /// Something in a room waits for the user: a message that names them, or sessions' rounds they have not seen.
    public var needsYou: Bool { rooms.contains { ($0.forYou && $0.unread > 0) || $0.rounds != nil } }
}

// MARK: - what the pages make of them

/// One line under a message: a seat it has not reached, and where it is.
public struct RoomReceiptLine: Sendable, Hashable, Identifiable {
    public let handle: String
    public let tick: String
    /// `Sent`, `Queued`, `Delivered`, `Ended` — or the seat's own state where that says why (`Reconnecting`, `Signed Out`), or
    /// what keeps a message out of it (`打不进去：输入框里有字`).
    public let word: String
    /// It can not be given at all.
    public let failed: Bool

    public var id: String { handle }

    /// The lines for one message, in the order its seats sat down. Said only while it matters: a message everyone has
    /// taken has none.
    public static func lines(_ message: RoomMessage, in room: RoomDetail) -> [RoomReceiptLine] {
        guard let of = room.receipts[message.seq], !of.isEmpty else { return [] }
        let order = room.seats.map(\.handle)
        return of.keys.sorted { (order.firstIndex(of: $0) ?? .max, $0) < (order.firstIndex(of: $1) ?? .max, $1) }.map { handle in
            let receipt = of[handle]!
            let state = room.seat(handle)?.state
            var word = receipt.word
            // One that waits says what for; one that could not be handed over says why — the seat's state, in its word.
            if receipt == .queued, let state, state.holds { word = state.word }
            if receipt == .ended, let state, state != .idle, state != .busy, state != .waiting { word = state.word }
            if receipt == .sent || receipt == .queued, let why = room.seat(handle)?.blockedSays { word = why }
            return RoomReceiptLine(handle: handle, tick: receipt.tick, word: word, failed: receipt == .ended)
        }
    }
}

/// The timeline's rows: a speaker's consecutive messages run together under one head; a reply, a new day and a long
/// pause start a new one.
public struct RoomRow: Sendable, Hashable, Identifiable {
    public let message: RoomMessage
    /// It goes on under the head of the one before: no face, no name.
    public let continues: Bool
    /// The first of its day: the day is written above it.
    public let newDay: Bool
    /// The message it answers, when the page has it.
    public let quoted: RoomMessage?

    public var id: Int { message.seq }

    /// Messages further apart than this do not run together.
    public static let gap: TimeInterval = 5 * 60

    /// `task`: only the messages about that task of the list (its label tapped); nil: all of them. `apart`: messages
    /// the next does not run on under (a topic's foot or its closed line under them).
    public static func rows(_ messages: [RoomMessage], task: Int? = nil, apart: Set<Int> = [], calendar: Calendar = .current) -> [RoomRow] {
        var rows: [RoomRow] = []
        var before: RoomMessage?
        for m in messages where task == nil || m.task == task {
            let newDay = before.map { !calendar.isDate($0.date, inSameDayAs: m.date) } ?? true
            let continues = !newDay && m.replyTo == nil && before?.from == m.from && before?.task == m.task && m.date.timeIntervalSince(before?.date ?? m.date) < gap
                && !(before.map { apart.contains($0.seq) } ?? false) && !apart.contains(m.seq)
            rows.append(RoomRow(message: m, continues: continues, newDay: newDay, quoted: m.replyTo.flatMap { n in messages.first { $0.seq == n } }))
            before = m
        }
        return rows
    }

    /// A quoted message in one line: no fence delimiter lines (`#6460`), no code marks, no `@names`.
    public static func quote(_ text: String) -> String {
        let stripped = RoomMarkdown.stripFences(text)
        let plain = RoomText.pieces(stripped, handles: nil).compactMap { piece -> String? in
            switch piece {
            case .text(let s), .code(let s): return s
            case .mention: return nil
            }
        }.joined()
        return plain.replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
    }
}

/// A message's text in pieces: plain words, `code` between backticks, and the `@names` that are seats of the room.
public enum RoomText {
    public enum Piece: Sendable, Hashable {
        case text(String)
        case code(String)
        /// A seat's handle (or `all`), without the `@`.
        case mention(String)
    }

    /// `handles`: the names that count, lower case; nil: every `@name` does. As the service reads them: the `@` stands
    /// at the start or after something that is not part of a word (an e-mail address is not a mention).
    /// `words`: where, in characters, an `@` is part of the words (an address: `markingMentions`).
    public static func pieces(_ text: String, handles: Set<String>?, words: [Range<Int>] = []) -> [Piece] {
        var pieces: [Piece] = []
        var plain = ""
        func flush() { if !plain.isEmpty { pieces.append(.text(plain)); plain = "" } }
        let chars = Array(text)
        var i = 0
        var before: Character?
        while i < chars.count {
            let c = chars[i]
            if c == "`", let end = chars[(i + 1)...].firstIndex(of: "`"), end > i + 1, !chars[(i + 1)..<end].contains("\n") {
                flush()
                pieces.append(.code(String(chars[(i + 1)..<end])))
                before = "`"
                i = end + 1
                continue
            }
            if c == "@", before.map({ !wordly($0) && $0 != "@" && $0 != "." && $0 != "-" }) ?? true, i + 1 < chars.count, chars[i + 1].isLetter || chars[i + 1].isNumber,
               !words.contains(where: { $0.contains(i) }) {
                var j = i + 1
                while j < chars.count, wordly(chars[j]) || chars[j] == "-" { j += 1 }
                let name = String(chars[(i + 1)..<j]).lowercased()
                if handles?.contains(name) ?? true {
                    flush()
                    pieces.append(.mention(name))
                    before = chars[j - 1]
                    i = j
                    continue
                }
            }
            plain.append(c)
            before = c
            i += 1
        }
        flush()
        return pieces
    }

    private static func wordly(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// Where a mention stands while a message is read as Markdown (`markingMentions`): one character each, in the
    /// order of the names, from the end of a private-use plane nobody types in.
    static let mentionBase: UInt32 = 0x10F000
    static let mentionLimit = 0xFFD

    /// The text with each mention `pieces` finds standing in as one character, and the names in that order — so a
    /// message is read as Markdown whole and a `**` around a code span or a `@name` closes (lead #2553: split at them
    /// first, `**2. `code` (x)：「…」。**` had no half with both of its ends, and showed its asterisks). Code spans are
    /// left as written, for the Markdown to read; a mention in one is none.
    public static func markingMentions(_ text: String, handles: Set<String>?) -> (text: String, names: [String]) {
        let marked = marking(text, handles: handles, asWritten: [])
        return (marked.text, marked.names)
    }

    /// `markingMentions`, the mentions numbered `asWritten` (counted from 0, in the order they stand) left as written;
    /// `ordinals`: each name's number so counted.
    static func marking(_ text: String, handles: Set<String>?, asWritten: Set<Int>) -> (text: String, names: [String], ordinals: [Int]) {
        // A text that has such characters of its own keeps them, and its mentions as words: written out, or as the
        // Markdown reads `&#x10F000;` (#2610), lest a name be drawn where none was written.
        if text.unicodeScalars.contains(where: { isMark($0.value) }) || writesAMark(text) {
            return (text, [], [])
        }
        var out = ""
        var names: [String] = []
        var ordinals: [Int] = []
        var ordinal = -1
        for piece in pieces(text, handles: handles, words: addresses(in: text)) {
            switch piece {
            case .text(let s): out += s
            case .code(let s): out += "`" + s + "`"
            case .mention(let name):
                ordinal += 1
                guard !asWritten.contains(ordinal), names.count < mentionLimit, let mark = Unicode.Scalar(mentionBase + UInt32(names.count)) else {
                    out += "@" + name
                    continue
                }
                out.unicodeScalars.append(mark)
                names.append(name)
                ordinals.append(ordinal)
            }
        }
        return (out, names, ordinals)
    }

    /// `text` read by `parse` (RoomMarkdown, as the page reads it) with its mentions standing in (`markingMentions`),
    /// and the names. Where a link goes is not for the room's members to change (review #2641, #2644): a name the
    /// reading took into a link's target — in a form `addresses` does not know — is put back as written and the text
    /// read again; and where the links still go elsewhere than in the text read as written (an address cut short at a
    /// name: `https://example.org/a\_b/@ios`, `https&#58;//…`), it is read as written, its names as words.
    public static func reading(_ text: String, handles: Set<String>?, parse: (String) -> AttributedString) -> (run: AttributedString, names: [String]) {
        var asWritten: Set<Int> = []
        for _ in 0..<4 {
            let marked = marking(text, handles: handles, asWritten: asWritten)
            let run = parse(marked.text)
            guard !marked.names.isEmpty else { return (run, []) }
            let taken = marksInLinks(run).compactMap { $0 < marked.ordinals.count ? marked.ordinals[$0] : nil }
            if !taken.isEmpty {
                asWritten.formUnion(taken)
                continue
            }
            // Only a text with something a link is made of is read the second time. None this Foundation reads
            // needs it (each link is the same with the names standing in), but the phone's may read otherwise.
            guard ["://", "www", "<", "](", "&#", "\\"].contains(where: { text.localizedCaseInsensitiveContains($0) }) else { return (run, marked.names) }
            let asRead = parse(text)
            return targets(run) == targets(asRead) ? (run, marked.names) : (asRead, [])
        }
        return (parse(text), [])
    }

    /// Where the links of `run` go, in order, each once where it runs on.
    static func targets(_ run: AttributedString) -> [String] {
        var out: [String] = []
        for r in run.runs {
            guard let link = r.link?.absoluteString, out.last != link else { continue }
            out.append(link)
        }
        return out
    }

    /// The names (by their place in `markingMentions`' order) standing in a link's target in `run`.
    static func marksInLinks(_ run: AttributedString) -> Set<Int> {
        var out: Set<Int> = []
        for r in run.runs {
            guard let link = r.link?.absoluteString else { continue }
            for written in [link, link.removingPercentEncoding ?? ""] {
                for scalar in written.unicodeScalars where isMark(scalar.value) { out.insert(Int(scalar.value - mentionBase)) }
            }
        }
        return out
    }

    /// Where addresses stand in `text`, in characters: the web addresses written out (LinkText, and `www.…`), and a
    /// Markdown link's target, `](…)`. A `@name` in one is a part of the address, kept as written, its case and its `%20`s with it
    /// (review #2576: `[docs](https://example.org/@ios/doc)` went to `…/%F4%8F%80%80/doc`).
    static func addresses(in text: String) -> [Range<Int>] {
        var out = LinkText.webAddresses(in: text).map { found -> Range<Int> in
            let lower = text.distance(from: text.startIndex, to: found.range.lowerBound)
            return lower..<(lower + found.address.count)
        }
        let chars = Array(text)
        // `<ftp://…>`, `<mailto:…>`: an address in angle brackets, of any scheme.
        var a = 0
        while a < chars.count {
            defer { a += 1 }
            guard chars[a] == "<", let end = chars[(a + 1)...].firstIndex(where: { $0 == ">" || $0 == "<" || $0.isWhitespace }), chars[end] == ">",
                  let colon = chars[(a + 1)..<end].firstIndex(of: ":"), colon > a + 1, chars[a + 1].isASCII, chars[a + 1].isLetter else { continue }
            out.append((a + 1)..<end)
            a = end
        }
        // `www.…`, which the Markdown links by itself, as far as it goes: to a space or a `<` (review #2614).
        var w = 0
        while w + 4 <= chars.count {
            defer { w += 1 }
            guard String(chars[w..<(w + 4)]).lowercased() == "www.", w == 0 || !(wordly(chars[w - 1]) || chars[w - 1] == ".") else { continue }
            var end = w + 4
            while end < chars.count, !chars[end].isWhitespace, chars[end] != "<" { end += 1 }
            out.append(w..<end)
            w = end
        }
        var i = 0
        while i + 1 < chars.count {
            guard chars[i] == "]", chars[i + 1] == "(" else { i += 1; continue }
            var j = i + 2
            while j < chars.count, chars[j].isWhitespace { j += 1 }
            let start = j
            if j < chars.count, chars[j] == "<" {
                while j < chars.count, chars[j] != ">", chars[j] != "\n" { j += chars[j] == "\\" ? 2 : 1 }
            } else {
                // Brackets in pairs, and `\)` a bracket of the address (review #2614).
                var depth = 0
                while j < chars.count, !chars[j].isWhitespace {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "(" { depth += 1 } else if chars[j] == ")" { if depth == 0 { break }; depth -= 1 }
                    j += 1
                }
            }
            j = min(j, chars.count)
            if j > start { out.append(start..<j) }
            i = max(j, i + 2)
        }
        return out
    }

    /// `run` read from `markingMentions`' text, each name's character drawn again by `drawn` (given the bold, italics
    /// or strikethrough it stood in), on the link it stood in: `[@ios](https://…)` still opens it (review #2578).
    public static func unmarking(_ run: AttributedString, names: [String],
                                 drawn: (String, InlinePresentationIntent) -> AttributedString) -> AttributedString {
        var out = run
        guard !names.isEmpty else { return out }
        while let at = out.characters.firstIndex(where: { mention($0, of: names) != nil }) {
            let here = at..<out.characters.index(after: at)
            let stood = out[here].runs.first
            var name = drawn(mention(out.characters[at], of: names) ?? "", stood?.inlinePresentationIntent ?? [])
            if let link = stood?.link { name.link = link }
            out.replaceSubrange(here, with: name)
        }
        return out
    }

    private static func isMark(_ v: UInt32) -> Bool { v >= mentionBase && v < mentionBase + UInt32(mentionLimit) }

    /// Whether `text` has a `&#…;` the Markdown may read as one of `markingMentions`' characters: `&#x10F000;`,
    /// `&#1110016;`, with leading zeros too.
    static func writesAMark(_ text: String) -> Bool {
        guard text.contains("&#") else { return false }
        let s = Array(text.unicodeScalars)
        var i = 0
        while i + 3 < s.count {
            defer { i += 1 }
            guard s[i] == "&", s[i + 1] == "#" else { continue }
            var j = i + 2
            let hex = s[j] == "x" || s[j] == "X"
            if hex { j += 1 }
            // As many digits as are written: the Markdown here reads more than CommonMark's 6 and 7 (`&#01110016;`).
            let start = j
            var v: UInt64 = 0
            while j < s.count, s[j].isASCII, let d = Int(String(s[j]), radix: hex ? 16 : 10) {
                v = min(v * (hex ? 16 : 10) + UInt64(d), 0x110000)
                j += 1
            }
            if j > start, j < s.count, s[j] == ";", isMark(UInt32(v)) { return true }
        }
        return false
    }

    /// Which of `markingMentions`' names `c` stands for; nil for a character of the words.
    public static func mention(_ c: Character, of names: [String]) -> String? {
        guard c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value, v >= mentionBase else { return nil }
        let i = Int(v - mentionBase)
        return i < names.count ? names[i] : nil
    }

    /// The names a room's messages may mention: its seats and `all`.
    public static func handles(of seats: [RoomSeat]) -> Set<String> { Set(seats.map(\.handle) + [RoomSeat.all]) }
}

/// The `@name` being typed at the end of the reply box, and the seats it may become.
public enum RoomMention {
    /// What stands after the last `@` when the text ends in one being typed (`"看一下 @da"` → `"da"`, `"@"` → `""`);
    /// nil when it does not.
    public static func query(_ text: String) -> String? {
        guard let at = text.lastIndex(of: "@") else { return nil }
        if at > text.startIndex {
            let before = text[text.index(before: at)]
            if before.isLetter || before.isNumber || before == "_" || before == "@" || before == "." || before == "-" { return nil }
        }
        let typed = text[text.index(after: at)...]
        guard typed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
        return typed.lowercased()
    }

    /// The seats to offer: the sessions sitting whose name starts with what was typed, then `all` (the user's alone).
    public static func offers(_ query: String, seats: [RoomSeat]) -> [String] {
        (seats.filter { !$0.isUser && $0.here }.map(\.handle) + [RoomSeat.all]).filter { $0.hasPrefix(query) }
    }

    /// The text with the `@name` being typed made whole, a space after it.
    public static func complete(_ text: String, with handle: String) -> String {
        guard query(text) != nil, let at = text.lastIndex(of: "@") else { return text }
        return "\(text[..<at])@\(handle) "
    }
}

/// A room's lifetime (dispatch-rooms/phones.md §2): the service dissolves it at `endsAt` on its own; the phone only
/// says when, and can take the date away (`Cancel Auto-Dissolve`). Setting or stretching it is the dispatch's.
public enum RoomLifetime {
    /// `endsAt` as a whole number of milliseconds or a fractional one; anything else, or none: never.
    static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Int64? {
        if let ms = (try? c.decodeIfPresent(Int64.self, forKey: key)).flatMap({ $0 }) { return ms }
        if let ms = (try? c.decodeIfPresent(Double.self, forKey: key)).flatMap({ $0 }), ms.isFinite { return Int64(ms) }
        return nil
    }

    /// `23 分钟后解散`, `5 小时后解散`, `3 天后解散`; under a minute left (or past, until the service has dissolved it):
    /// `即将解散`. Rounded up, so it never says less time than there is.
    public static func says(endsAt: Int64, now: Date = Date()) -> String {
        guard let (n, unit) = left(endsAt: endsAt, now: now) else { return "即将解散" }
        return "\(n) \(unit == "m" ? "分钟" : unit == "h" ? "小时" : "天")后解散"
    }

    /// `says`, short, where the line under the room's name is narrow (lead #3321, as the phone's review #3320):
    /// `23m后解散`, `5h后解散`, `3d后解散`; under a minute `即将解散` as it is.
    public static func saysShort(endsAt: Int64, now: Date = Date()) -> String {
        guard let (n, unit) = left(endsAt: endsAt, now: now) else { return "即将解散" }
        return "\(n)\(unit)后解散"
    }

    /// How long is left, rounded up, and in what: `m`, `h` or `d`; nil under a minute.
    private static func left(endsAt: Int64, now: Date) -> (Int, String)? {
        let left = Double(endsAt) / 1000 - now.timeIntervalSince1970
        guard left >= 60 else { return nil }
        if left < 3600 { return (Int((left / 60).rounded(.up)), "m") }
        if left < 86_400 { return (Int((left / 3600).rounded(.up)), "h") }
        return (Int((left / 86_400).rounded(.up)), "d")
    }
}

/// What came of `Resume All` (`POST /rooms/:id/resume`): the members resumed, and those that could not be, with why.
public struct RoomResumed: Decodable, Sendable, Hashable {
    public struct Failed: Decodable, Sendable, Hashable {
        public let handle: String
        public let error: String
        public init(handle: String, error: String) { self.handle = handle; self.error = error }
    }
    public let resumed: [String]
    public let failed: [Failed]

    private enum CodingKeys: String, CodingKey { case resumed, failed }

    public init(resumed: [String], failed: [Failed] = []) { self.resumed = resumed; self.failed = failed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resumed = (try? c.decode([String].self, forKey: .resumed)) ?? []
        failed = (try? c.decode([Failed].self, forKey: .failed)) ?? []
    }

    /// `@a：why`, a line each; nil when none failed.
    public var says: String? { failed.isEmpty ? nil : failed.map { "@\($0.handle)：\($0.error)" }.joined(separator: "\n") }
}

extension RoomDetail {
    /// The members whose sessions have ended (Mac RoomsPage `needs`): the `Resume` banner's.
    public var ended: [RoomSeat] { seats.filter { !$0.isUser && $0.here && $0.state == .exited && !$0.carried } }
    /// The members brought from another node with the room, still without a session here: no `Resume` for them.
    public var carried: [RoomSeat] { seats.filter(\.carried) }
}

/// A room imported on a node (`POST /rooms/import`): the new room, how many files came with it, and how many of its
/// messages' files were already gone where it was exported.
public struct RoomImported: Decodable, Sendable, Equatable {
    public let room: RoomSummary
    public let files: Int
    public let missing: Int
    public init(room: RoomSummary, files: Int, missing: Int) { self.room = room; self.files = files; self.missing = missing }

    private enum CodingKeys: String, CodingKey { case room, files, missing }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        room = try c.decode(RoomSummary.self, forKey: .room)
        files = (try? c.decode(Int.self, forKey: .files)) ?? 0
        missing = (try? c.decode(Int.self, forKey: .missing)) ?? 0
    }
}

/// A room carried to another node (user #328, #330; chatroom-v0 §13.5), said as the Mac says it (`RoomCarry`).
public enum RoomCarry {
    /// `<name>.agentswitch-room.zip`, as the service names it: what a file name may not hold made a space.
    public static func archiveName(_ room: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let clean = String(String.UnicodeScalarView(room.unicodeScalars.map { bad.contains($0) ? " " : $0 }))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "\(clean.isEmpty ? "room" : String(clean.prefix(80))).agentswitch-room.zip"
    }

    /// What an import made. `at`: the node it was moved to; nil: imported here from a file.
    public static func imported(_ done: RoomImported, at node: String?) -> String {
        var out = node.map { "已搬到 \($0)：新群“\(done.room.name)”" } ?? "已导入为新群“\(done.room.name)”"
        if done.files > 0 { out += "，带了 \(done.files) 个文件" }
        out += "。"
        if done.missing > 0 { out += "有 \(done.missing) 个附件在原节点上已经不在了。" }
        out += "原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个\(node == nil ? "这个节点" : "那个节点")上的会话。"
        if node != nil { out += "这里的群保持原样。" }
        return out
    }

    /// A member brought with the room, on its card.
    public static func carriedSays(_ seat: RoomSeat) -> String {
        "跟着群从 \(seat.from ?? "另一个节点") 搬来，这里还没有它的会话。"
    }

    /// The banner's line for the members brought with the room (in place of `Resume`, which has nothing to resume).
    public static func carriedBanner(_ seats: [RoomSeat]) -> String? {
        guard let first = seats.first else { return nil }
        let froms = Set(seats.compactMap(\.from))
        let whence = froms.count == 1 ? "从 \(first.from ?? "") " : "从别的节点"
        return "\(seats.map { "@\($0.handle)" }.joined(separator: " ")) 是跟着群\(whence)搬来的，这里还没有会话：点头像，给它一个这个节点上的会话。"
    }
}

// MARK: - Cross-Node Peers (#6064)

/// A running terminal on a mutually paired peer node, returned by `GET /rooms/peers`.
public struct RoomPeerTerminal: Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let harness: String
    public let workdir: String
    public let status: TerminalStatus
    public let model: String?

    public init(id: String, name: String, harness: String = "claude-code", workdir: String = "",
                status: TerminalStatus = .idle, model: String? = nil) {
        self.id = id
        self.name = name
        self.harness = harness
        self.workdir = workdir
        self.status = status
        self.model = model.flatMap { $0.isEmpty ? nil : $0 }
    }

    private enum CodingKeys: String, CodingKey { case id, name, harness, workdir, status, model }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = decodedName.isEmpty ? id : decodedName
        let decodedHarness = (try? c.decodeIfPresent(String.self, forKey: .harness)) ?? "claude-code"
        harness = decodedHarness.isEmpty ? "claude-code" : decodedHarness
        workdir = (try? c.decodeIfPresent(String.self, forKey: .workdir)) ?? ""
        status = (try? c.decodeIfPresent(TerminalStatus.self, forKey: .status)) ?? .idle
        model = (try? c.decodeIfPresent(String.self, forKey: .model)).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// A mutually paired peer node and its currently running terminals (`GET /rooms/peers`, `#6064`).
public struct RoomPeer: Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let kind: String
    public let online: Bool
    public let terminals: [RoomPeerTerminal]

    public init(id: String, name: String, kind: String = "mac", online: Bool = false, terminals: [RoomPeerTerminal] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.online = online
        self.terminals = terminals
    }

    private enum CodingKeys: String, CodingKey { case id, name, kind, online, terminals }

    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let decodedName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = decodedName.isEmpty ? id : decodedName
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "mac"
        online = (try? c.decodeIfPresent(Bool.self, forKey: .online)) ?? false
        terminals = (try? c.decode([Lossy<RoomPeerTerminal>].self, forKey: .terminals).compactMap(\.value)) ?? []
    }
}

struct RoomPeerList: Decodable {
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }
    let peers: [RoomPeer]

    private enum CodingKeys: String, CodingKey { case peers }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        peers = (try? c.decode([Lossy<RoomPeer>].self, forKey: .peers).compactMap(\.value)) ?? []
    }
}

/// Outcome mapping for `GET /rooms/peers` in Add/Create Room sheets (`#6564`).
/// Older daemons (403/404) are normalized to `.loaded([])` by `AgentSwitchAPI.roomPeers()`;
/// cancellations stay quiet; transient network/timeout/5xx failures surface an error for Retry.
public enum RoomPeersOutcome: Sendable, Equatable {
    case loaded([RoomPeer])
    case failed(String)
    case cancelled

    public static func from(_ result: Result<[RoomPeer], any Error>) -> RoomPeersOutcome {
        switch result {
        case .success(let list):
            return .loaded(list)
        case .failure(let error):
            if error is CancellationError { return .cancelled }
            if (error as? URLError)?.code == .cancelled { return .cancelled }
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(message.isEmpty ? "无法加载互配节点" : message)
        }
    }
}

public extension RoomSessionSearch {
    /// Search words for a remote peer terminal (`#6064`).
    static func words(_ t: RoomPeerTerminal) -> String {
        [t.name, t.harness, ModelName.harness(t.harness), t.model, t.model.map(ModelName.display), t.workdir]
            .compactMap { $0 }.joined(separator: "  ")
    }

    static func filter(_ terminals: [RoomPeerTerminal], query: String) -> [RoomPeerTerminal] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return terminals }
        return terminals.filter { words($0).range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}
