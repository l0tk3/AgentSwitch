import Foundation

// Chat Room as the service gives it (docs/chatroom-v0.md §1–§6, `packages/daemon/src/api/rooms.ts`): the rooms, a room
// with its seats and what was said, and what the user does in one. Beside the shapes, what the page decides without
// AppKit: a state's word and tone, a receipt's line, which messages run together, the `@names` in a text.

// MARK: - shapes

/// A seat's face (§1 头像): five rows of five, `#` lit; one of ten colours. Made by the service, kept with the seat.
public struct RoomFace: Decodable, Equatable, Sendable {
    public let rows: [String]
    public let color: Int

    public init(rows: [String], color: Int) {
        self.rows = rows
        self.color = color
    }

    /// The lit cells, a face of anything but five rows of five drawn as nothing.
    public var cells: [(x: Int, y: Int)] {
        guard rows.count == 5, rows.allSatisfy({ $0.count == 5 }) else { return [] }
        return rows.enumerated().flatMap { y, row in row.enumerated().compactMap { x, c in c == "#" ? (x, y) : nil } }
    }

    /// The ten colours a face comes in (the concept page's `--f0…--f9`): soft, each clear of the state colours, the
    /// signal and the accent, so a face's colour is never read as a state.
    public static let dark: [UInt32] = [0xB18CFF, 0xE2C48D, 0x7FE3C0, 0xE08CE8, 0xC3C95A, 0x9DB2D9, 0xF0A585, 0xA3A9F5, 0xEDA0B8, 0x86BFC9]
    public static let light: [UInt32] = [0x7A4FE0, 0x9A7B3F, 0x1F9A75, 0xB043BC, 0x7C8220, 0x5A719F, 0xC0623A, 0x5560D6, 0xC2557A, 0x2F8496]

    /// Which of the ten: whatever number the service gave, one of them.
    public var colorIndex: Int { ((color % 10) + 10) % 10 }
}

/// A session's avatar (2026-11-24, daemon `rooms/avatars.ts`): one for the pixel look, one for the classic, the same in
/// every room. nil of either: unchosen — the seat's face in the pixel look, its initials in the classic.
public struct RoomAvatar: Decodable, Equatable, Sendable {
    public enum Pixel: Equatable, Sendable {
        case face(id: String?, RoomFace)
        /// A 16 × 16 picture: each cell a palette index (`0-9a-zA-Z`), `.` empty.
        case grid(id: String, palette: [UInt32], rows: [String])

        public var id: String? { switch self { case .face(let id, _): id; case .grid(let id, _, _): id } }

        /// The cells of a grid with their colours.
        public var cells: [(x: Int, y: Int, rgb: UInt32)] {
            guard case .grid(_, let palette, let rows) = self else { return [] }
            return rows.enumerated().flatMap { y, row in row.enumerated().compactMap { x, ch -> (Int, Int, UInt32)? in
                guard let i = RoomAvatar.index(ch), i < palette.count else { return nil }
                return (x, y, palette[i])
            } }
        }
    }
    public struct Classic: Equatable, Sendable {
        public let id: String?; public let emoji: String; public let bg: Int
        public init(id: String?, emoji: String, bg: Int) { self.id = id; self.emoji = emoji; self.bg = bg }
    }

    public let pixel: Pixel?
    public let classic: Classic?

    public init(pixel: Pixel?, classic: Classic?) { self.pixel = pixel; self.classic = classic }

    static func index(_ c: Character) -> Int? {
        let digits = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return digits.firstIndex(of: c)
    }

    private struct Raw: Decodable {
        let kind: String?; let id: String?; let rows: [String]?; let color: Int?; let palette: [String]?; let emoji: String?; let bg: Int?
    }
    private enum CodingKeys: String, CodingKey { case pixel, classic }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try? c.decodeIfPresent(Raw.self, forKey: .pixel)
        switch p?.kind {
        case "face": pixel = p.flatMap { r in r.rows.map { .face(id: r.id, RoomFace(rows: $0, color: r.color ?? 0)) } }
        case "grid": pixel = p.flatMap { r in r.rows.map { .grid(id: r.id ?? "", palette: (r.palette ?? []).map { UInt32($0, radix: 16) ?? 0 }, rows: $0) } }
        default: pixel = nil
        }
        let k = try? c.decodeIfPresent(Raw.self, forKey: .classic)
        classic = k?.kind == "emoji" ? k?.emoji.map { Classic(id: k?.id, emoji: $0, bg: k?.bg ?? 0) } : nil
    }
}

/// The library a picker offers (`GET /rooms/avatars`).
public struct RoomAvatarLibrary: Decodable, Equatable, Sendable {
    public struct Face: Decodable, Equatable, Sendable, Identifiable { public let id: String; public let rows: [String]; public let color: Int }
    public struct Art: Decodable, Equatable, Sendable, Identifiable { public let id: String; public let palette: [String]; public let rows: [String] }
    public struct Emoji: Decodable, Equatable, Sendable, Identifiable { public let id: String; public let emoji: String }
    public let faces: [Face]
    public let art: [Art]
    public let emoji: [Emoji]
}

/// A seat's state in the room (§6.1). The first four are a terminal's own; the others say what is wrong with it.
public enum SeatState: String, Sendable, CaseIterable {
    case busy, waiting, idle, exited, reconnecting, limited, signedOut = "signed_out", blocked, error, offline

    /// The pixel look's word; the classic look's is `ClassicWords.word` of it (Busy → Working …).
    public var word: String {
        switch self {
        case .busy: "Busy"
        case .waiting: "Waiting"
        case .idle: "Idle"
        case .exited: "Exited"
        case .reconnecting: "Reconnecting"
        case .limited: "Limited"
        case .signedOut: "Signed Out"
        case .blocked: "Blocked"
        case .error: "Error"
        case .offline: "Offline"
        }
    }

    /// How its mark is drawn. Amber is what needs the user's hands, red what went wrong; what mends itself has no
    /// colour — a spinner while it tries again, a dithered key while it only waits. Never the colour alone.
    public enum Tone: Equatable, Sendable { case working, retrying, needsYou, ready, off, failed, held }

    public var tone: Tone {
        switch self {
        case .busy: .working
        case .reconnecting: .retrying
        case .waiting, .signedOut: .needsYou
        case .idle: .ready
        case .exited: .off
        case .blocked, .error: .failed
        case .limited, .offline: .held
        }
    }

    /// What becomes of a message sent to a seat in this state, in a sentence; nil for the four everyday states.
    public var says: String? {
        switch self {
        case .reconnecting: "连不上它的服务，正在重试。发给它的消息先留着，连上之后交给它。"
        case .limited: "额度用完或被限速。发给它的消息留到恢复之后。"
        case .signedOut: "登录失效，需要你重新登录。发给它的消息交不了。"
        case .blocked: "这一轮被模型的安全措施拦下了。发给它的那一条它没能处理。"
        case .error: "这一轮出错结束。发给它的消息会再试一次。"
        case .offline: "它所在的节点连不上。发给它的消息留到节点回来。"
        case .busy, .waiting, .idle, .exited: nil
        }
    }

    /// A message for a seat in this state is kept until the seat mends: its receipt says the state, not `Queued`.
    public var holds: Bool { self == .reconnecting || self == .limited || self == .offline || self == .error }
}

/// A seat's card (§1 名片): no account, no address.
public struct SeatCard: Decodable, Equatable, Sendable {
    public let agent: String
    public let name: String
    public let cwd: String
    public let model: String?
    public let effort: String?
    public let profile: String?
    public let profileId: String?
    public let color: String?
    public let mode: String?
    public let node: String?
    /// Whether the running terminal supports live model and effort switching (`a5f9fd11`, #5259); nil from older daemons.
    public let sets: Bool?

    public init(agent: String, name: String, cwd: String, model: String? = nil, effort: String? = nil,
                profile: String? = nil, profileId: String? = nil, color: String? = nil, mode: String? = nil,
                node: String? = nil, sets: Bool? = nil) {
        self.agent = agent
        self.name = name
        self.cwd = cwd
        self.model = model
        self.effort = effort
        self.profile = profile
        self.profileId = profileId
        self.color = color
        self.mode = mode
        self.node = node
        self.sets = sets
    }

    public var profileColor: ProfileColor? { color.flatMap(ProfileColor.init(rawValue:)) }
}

public struct RoomSeat: Decodable, Equatable, Sendable, Identifiable {
    public let handle: String
    public let kind: String
    public let terminal: String?
    public let face: RoomFace?
    public let joinedAt: Int64
    /// Tells it from every other member of the room, also one that has its name later; nil: an older service does not say.
    public let member: String?
    public let addedBy: String
    public let canAdd: Bool
    public let byAgent: Bool
    public let left: Int64?
    /// Muted by an admin or the user (docs/chatroom-v0.md §6.2): it reads and works but may not post or write the notes.
    public let muted: Bool
    public let mutedBy: String?
    /// Its conversation was taken back last (撤回, or Claude's safeguard refused a reply; user #288): `marked` until
    /// the user has seen it — its face carries a mark meanwhile.
    public struct Rewound: Decodable, Equatable, Sendable {
        public let at: Int64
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
    public let rewound: Rewound?
    /// What the seat has cost so far, as the room counts it: woken how often, with how many characters, how many
    /// messages it posted and tool calls it made here. The tokens are the agent's own to say.
    public struct Stats: Decodable, Equatable, Sendable {
        public let wakes: Int
        public let chars: Int
        public let posts: Int
        public let calls: Int

        /// `Woken 12× · 8.4K chars · 5 posts · 20 calls`.
        public var says: String {
            let size = chars < 1000 ? "\(chars)" : String(format: "%.1fK", Double(chars) / 1000)
            return "Woken \(wakes)× · \(size) chars · \(posts) posts · \(calls) calls"
        }
    }
    public let stats: Stats?
    /// What its own screen asks now (a list to choose from, like "trust this folder?" at its start); `trust`: it is
    /// exactly that question, which the room can answer for all at once.
    public struct Asks: Decodable, Equatable, Sendable {
        public let title: String
        public let options: [String]
        public let trust: Bool
    }
    public let asks: Asks?
    /// How many of the room's messages it has not read yet.
    public let unread: Int
    /// The state as the service wrote it; one this app does not know reads as `error`.
    public let stateWord: String?
    public let card: SeatCard?
    /// Its session has the Chatroom Kit (§6): it can speak in the room and be woken. False for one started before
    /// there was a Kit, until it is resumed; nil for the user, and from a service that does not say.
    public let kit: Bool?
    /// Its session's avatar, one for each look (2026-11-24); nil: unchosen.
    public let avatar: RoomAvatar?
    /// The user's seat: the name the user goes by, the same in every room (user #591); nil: "You".
    public let name: String?
    /// Its work now is for another room, or for the user in its terminal (user #636): not answering here.
    public let elsewhere: Bool
    /// Paired peer node id for live cross-node remote seats (`#6229`); absent on local seats.
    public let nodeId: String?
    /// Brought with its room from another node (user #328): that node's name. No session runs for it here until one
    /// of this node's takes the seat (`takeSeat`); nil: it sat down here.
    public let from: String?
    /// Its agent is compacting its context now (user #344): said in place of `Working`.
    public let compacting: Bool
    /// Its last turn ended in an error and it has not worked since (user #350): when, and the error's line.
    public struct Failed: Decodable, Equatable, Sendable {
        public let at: Int64
        public let line: String
        /// The agent's session it failed in, which Retry sends back (SeatRetry); its `id` is nil where the agent had
        /// not said one. Nil: a service that does not say.
        public struct Session: Equatable, Sendable { public let id: String? }
        public let session: Session?
        public init(at: Int64, line: String, session: Session? = nil) { self.at = at; self.line = line; self.session = session }

        private enum CodingKeys: String, CodingKey { case at, line, session }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            at = try c.decode(Int64.self, forKey: .at)
            line = try c.decode(String.self, forKey: .line)
            session = c.contains(.session) ? Session(id: try c.decodeIfPresent(String.self, forKey: .session)) : nil
        }
    }
    public let failed: Failed?
    /// It waits to try its service again, as its own screen counts it.
    public let retrying: TerminalRetry?
    /// At rest (`idle`), yet a room message cannot be typed into it now (lead #2988; the service's `sayBlocked`,
    /// 08101ef9): why — `输入框里有字`, `屏幕上有选项列表` … — never what is typed in its box. Nil: nothing in the way.
    public let sayBlocked: String?
    /// The service giving it a message through its companion right now: in the way a moment, nothing for the user.
    public static let sayTrying = "正在尝试投递"
    /// At rest and a message cannot be typed in: the user's to see to (amber, as what waits on the user), though
    /// nothing is sent out for it; gone when its reason is.
    public var sayHeld: Bool { state == .idle && !(sayBlocked ?? "").isEmpty && sayBlocked != Self.sayTrying }
    /// What follows its state word while it rests and a message cannot be typed in: `打不进去：输入框里有字`, or
    /// `正在尝试投递` while one is on its way.
    public var sayBlockedSays: String? {
        guard state == .idle, let why = sayBlocked, !why.isEmpty else { return nil }
        return why == Self.sayTrying ? why : "打不进去：\(why)"
    }
    /// Waiting on the user for something the service names in `sayBlocked` (agy asking to be rated, 0921a77b): that,
    /// as it is, in the list and the @ suggestions (review #3638); suppressed while working elsewhere (`#6229`).
    public var waitingSays: String? {
        guard !elsewhere, state == .waiting, let why = sayBlocked, !why.isEmpty else { return nil }
        return why
    }
    /// Why it cannot take a message now, at rest or waiting: what the list, the @ suggestions and the marks' help say.
    /// `idle` `sayBlocked` is preserved even when `elsewhere == true` (`#6229`).
    public var blockedSays: String? { sayBlockedSays ?? waitingSays }
    /// Prompts/failures/retries/compacting suppressed in rooms where the session is working elsewhere (`#6229`).
    public var visibleAsks: Asks? { elsewhere ? nil : asks }
    public var visibleFailed: Failed? { elsewhere ? nil : failed }
    public var visibleRetrying: TerminalRetry? { elsewhere ? nil : retrying }
    public var visibleCompacting: Bool { !elsewhere && compacting }
    /// How its mark is drawn: idle `sayBlocked` stays amber; busy/waiting elsewhere becomes neutral `.held` (`#6229`).
    public var tone: SeatState.Tone? {
        if sayHeld { return .needsYou }
        if elsewhere, state == .busy || state == .waiting { return .held }
        return state?.tone
    }
    /// Its state in a word for the list, suppressing active/waiting/failed/compacting wording while elsewhere (`#6229`).
    public var stateSays: String? {
        if elsewhere, state == .busy || state == .waiting { return "Elsewhere" }
        if visibleRetrying != nil && state == .busy { return "Retrying" }
        if visibleFailed != nil && state != .exited { return "Failed" }
        return visibleCompacting && state == .busy ? "Compacting" : state?.word
    }
    /// Live federated member seated from a mutually-paired peer node (`#6064`, `#6229`).
    public var isRemote: Bool { !isUser && (nodeId != nil || (from != nil && terminal != nil)) }
    /// Peer node label when seated from a remote node (`#6064`).
    public var remoteNodeName: String? {
        guard isRemote else { return nil }
        let label = (card?.node ?? from)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return label?.isEmpty == false ? label : nil
    }
    /// Brought from another node via room import and not given a session of this one yet.
    public var waitsForSession: Bool { from != nil && terminal == nil && here && !isUser }

    public var id: String { handle }
    /// Seated, running, and without the Kit: it reads nothing and says nothing until it is resumed once.
    public var needsResume: Bool { !isUser && here && kit == false && state != .exited }
    public static let needsResumeSays = "这个会话还没连上房间，消息送不到它。刚启动的会话可能正停在它自己的确认上（比如“是否信任这个文件夹”）：到终端里看一眼。很早以前启动的会话没有 Chatroom Kit：恢复一次。"
    public var isUser: Bool { kind == "user" }
    /// The member it was, told by which one it is; of an older service, by when it came in and its terminal: there one
    /// brought back in another terminal counts as another, rather than another as the same.
    public func isSame(as was: Self) -> Bool {
        member != nil || was.member != nil ? member == was.member : isSameSitting(as: was)
    }
    /// It came in then and sits in that terminal: all there is to go by where either answer was an older service's.
    public func isSameSitting(as was: Self) -> Bool { joinedAt == was.joinedAt && terminal == was.terminal }
    public var here: Bool { left == nil }
    public var state: SeatState? { stateWord.map { SeatState(rawValue: $0) ?? .error } }

    private enum CodingKeys: String, CodingKey { case member, handle, kind, terminal, face, joinedAt, addedBy, canAdd, byAgent, left, card, kit, muted, mutedBy, rewound, stats, asks, unread, avatar, name, elsewhere, nodeId, from, compacting, failed, retrying, sayBlocked, stateWord = "state" }

    public init(handle: String, member: String? = nil, kind: String = "session", terminal: String? = nil, face: RoomFace? = nil, joinedAt: Int64 = 0, addedBy: String = Room.you,
                canAdd: Bool = false, byAgent: Bool = false, left: Int64? = nil, muted: Bool = false, mutedBy: String? = nil,
                state: SeatState? = nil, card: SeatCard? = nil, kit: Bool? = nil, rewound: Rewound? = nil, nodeId: String? = nil, from: String? = nil, avatar: RoomAvatar? = nil, name: String? = nil, elsewhere: Bool = false) {
        self.name = name
        self.elsewhere = elsewhere
        self.kit = kit
        self.nodeId = nodeId.flatMap { $0.isEmpty ? nil : $0 }
        self.from = from
        self.compacting = false
        self.failed = nil
        self.retrying = nil
        self.sayBlocked = nil
        self.rewound = rewound
        self.handle = handle
        self.member = member
        self.kind = kind
        self.terminal = terminal
        self.face = face
        self.joinedAt = joinedAt
        self.addedBy = addedBy
        self.canAdd = canAdd
        self.byAgent = byAgent
        self.left = left
        self.muted = muted
        self.mutedBy = mutedBy
        self.stats = nil
        self.asks = nil
        self.unread = 0
        self.stateWord = state?.rawValue
        self.card = card
        self.avatar = avatar
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handle = try c.decode(String.self, forKey: .handle)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "session"
        terminal = try? c.decodeIfPresent(String.self, forKey: .terminal)
        name = (try? c.decodeIfPresent(String.self, forKey: .name)).flatMap { $0.isEmpty ? nil : $0 }
        elsewhere = (try? c.decodeIfPresent(Bool.self, forKey: .elsewhere)) ?? false
        face = try? c.decodeIfPresent(RoomFace.self, forKey: .face)
        joinedAt = RoomJSON.int(c, .joinedAt) ?? 0
        member = (try? c.decodeIfPresent(String.self, forKey: .member)).flatMap { $0.isEmpty ? nil : $0 }
        addedBy = (try? c.decodeIfPresent(String.self, forKey: .addedBy)) ?? Room.you
        canAdd = (try? c.decodeIfPresent(Bool.self, forKey: .canAdd)) ?? false
        byAgent = (try? c.decodeIfPresent(Bool.self, forKey: .byAgent)) ?? false
        left = RoomJSON.int(c, .left)
        muted = (try? c.decodeIfPresent(Bool.self, forKey: .muted)) ?? false
        mutedBy = try? c.decodeIfPresent(String.self, forKey: .mutedBy)
        rewound = try? c.decodeIfPresent(Rewound.self, forKey: .rewound)
        stats = try? c.decodeIfPresent(Stats.self, forKey: .stats)
        asks = try? c.decodeIfPresent(Asks.self, forKey: .asks)
        unread = (try? c.decodeIfPresent(Int.self, forKey: .unread)) ?? 0
        stateWord = try? c.decodeIfPresent(String.self, forKey: .stateWord)
        card = try? c.decodeIfPresent(SeatCard.self, forKey: .card)
        kit = try? c.decodeIfPresent(Bool.self, forKey: .kit)
        avatar = try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)
        nodeId = (try? c.decodeIfPresent(String.self, forKey: .nodeId)).flatMap { $0.isEmpty ? nil : $0 }
        from = try? c.decodeIfPresent(String.self, forKey: .from)
        compacting = (try? c.decodeIfPresent(Bool.self, forKey: .compacting)) ?? false
        failed = try? c.decodeIfPresent(Failed.self, forKey: .failed)
        retrying = try? c.decodeIfPresent(TerminalRetry.self, forKey: .retrying)
        sayBlocked = (try? c.decodeIfPresent(String.self, forKey: .sayBlocked)).flatMap { $0.isEmpty ? nil : $0 }
    }
}

public struct RoomMessage: Decodable, Equatable, Sendable, Identifiable {
    public let seq: Int
    public let from: String
    public let to: [String]
    public let replyTo: Int?
    public let text: String
    public let at: Int64
    /// Files it comes with, by where they are on the room's node (§3 附件).
    public let files: [String]
    /// The task of the room's list it is about (`T3`), as a topic (2026-11-24); nil: about no one task.
    public let task: Int?
    /// Deleted by the user (user #278): drawn as 「这条消息已删除」 in its place.
    public let deleted: Bool
    /// Said in a stretch of its sender's conversation that was taken back since (user #288): 「已退回」.
    public let rewound: Bool
    /// A member at work answering at once through its own `/btw`, the message it answers still in its queue (§13,
    /// 2026-11-26, user #529): drawn with an `Aside` beside its name.
    public let aside: Bool
    /// Not posted by its sender: what it said last in its terminal at the end of a turn the room started, posted for it
    /// because it posted nothing (user #586): 「转自终端」.
    public let relayed: Bool
    /// Said in a topic (user #568): the number of the message the topic hangs from; nil: in the room's own talk.
    public let topic: Int?
    /// Said in a topic and sent to the room as well (「同时发到群」).
    public let alsoRoom: Bool
    /// An answer in a chain of them (user #1493, lead #1496): the number of the message the chain begins with, as the
    /// service has it; nil from a service before it (the chain then found up `replyTo`).
    public let thread: Int?

    public var id: Int { seq }
    public var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }

    private enum CodingKeys: String, CodingKey { case seq, from, to, replyTo, text, at, files, task, deleted, rewound, aside, relayed, topic, alsoRoom, thread }

    public init(seq: Int, from: String, to: [String] = [], replyTo: Int? = nil, text: String, at: Int64 = 0, files: [String] = [], task: Int? = nil, deleted: Bool = false, rewound: Bool = false, aside: Bool = false, relayed: Bool = false, topic: Int? = nil, alsoRoom: Bool = false, thread: Int? = nil) {
        self.thread = thread
        self.relayed = relayed
        self.topic = topic
        self.alsoRoom = alsoRoom
        self.deleted = deleted
        self.rewound = rewound
        self.aside = aside
        self.files = files
        self.task = task
        self.seq = seq
        self.from = from
        self.to = to
        self.replyTo = replyTo
        self.text = text
        self.at = at
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int.self, forKey: .seq)
        from = try c.decode(String.self, forKey: .from)
        to = (try? c.decodeIfPresent([String].self, forKey: .to)) ?? []
        replyTo = try? c.decodeIfPresent(Int.self, forKey: .replyTo)
        text = try c.decode(String.self, forKey: .text)
        at = RoomJSON.int(c, .at) ?? 0
        files = (try? c.decodeIfPresent([String].self, forKey: .files)) ?? []
        task = try? c.decodeIfPresent(Int.self, forKey: .task)
        deleted = (try? c.contains(.deleted) && !c.decodeNil(forKey: .deleted)) ?? false
        rewound = (try? c.contains(.rewound) && !c.decodeNil(forKey: .rewound)) ?? false
        aside = (try? c.contains(.aside) && !c.decodeNil(forKey: .aside)) ?? false
        relayed = (try? c.contains(.relayed) && !c.decodeNil(forKey: .relayed)) ?? false
        topic = try? c.decodeIfPresent(Int.self, forKey: .topic)
        alsoRoom = (try? c.decodeIfPresent(Bool.self, forKey: .alsoRoom)) ?? false
        let seq = seq, thread = (try? c.decodeIfPresent(Int.self, forKey: .thread)) ?? nil
        self.thread = thread == seq ? nil : thread
    }
}

/// A file a member's own edits changed after the moment it was taken back to.
/// A point a terminal's conversation can be taken back to (user #395): before this was given it — what the user typed
/// (`you`), or a room's message (`room`, its room's name and numbers).
public struct RewindPoint: Decodable, Equatable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let text: String
    /// When, in ms.
    public let at: Double?
    public let room: String?
    public let seqs: [Int]?
    public init(id: String, kind: String, text: String, at: Double?, room: String? = nil, seqs: [Int]? = nil) {
        self.id = id; self.kind = kind; self.text = text; self.at = at; self.room = room; self.seqs = seqs
    }
}

/// A terminal's points, oldest first; `files`: its own edits can be put back with it (Claude Code's).
public struct RewindPoints: Decodable, Equatable, Sendable {
    public let agent: String
    public let points: [RewindPoint]
    public let files: Bool
    public init(agent: String, points: [RewindPoint], files: Bool) { self.agent = agent; self.points = points; self.files = files }
}

public struct RewindFile: Decodable, Equatable, Sendable, Identifiable {
    public let path: String
    /// `restore` or `remove` (it was made after that moment).
    public let action: String
    /// Changed since by someone else: left as it is unless forced.
    public let changed: Bool
    /// Its content from before is not known: it can not be put back.
    public let unknown: Bool?
    public var id: String { path }
}

/// The room's pinned notes (§9): one text every member reads and writes whole.
public struct RoomNotes: Decodable, Equatable, Sendable {
    public let text: String
    public let at: Int64
    public let by: String

    public init(text: String, at: Int64, by: String) {
        self.text = text
        self.at = at
        self.by = by
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        at = RoomJSON.int(c, .at) ?? 0
        by = (try? c.decodeIfPresent(String.self, forKey: .by)) ?? Room.you
    }

    private enum CodingKeys: String, CodingKey { case text, at, by }
    public var date: Date { Date(timeIntervalSince1970: Double(at) / 1000) }
    /// Who wrote them: `you` is what the user is called on the node the room is on (`Room.youWord`).
    public func who(you: String) -> String { by == Room.you ? you : "@\(by)" }
}

/// Where a message is on its way to a seat (§5); a seat that has dealt with it has none.
public enum RoomReceipt: String, Sendable {
    case sent, queued, delivered, ended

    public var word: String {
        switch self {
        case .sent: "Sent"
        case .queued: "Queued"
        case .delivered: "Delivered"
        case .ended: "Ended"
        }
    }

    /// The mark before the name in the receipts' line.
    public var tick: String {
        switch self {
        case .sent: "·"
        case .queued: "…"
        case .delivered: "✓"
        case .ended: "×"
        }
    }
}

/// One thing in a room that waits on the user's hand (等你处理, 2026-11-24): a member's screen asking (trust its
/// folder, or a list to choose from), a member waiting on a permission, a task stuck, a question put to the user and
/// not answered yet, or sessions talking long with no word from the user.
public struct RoomAttention: Decodable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Decodable, Sendable { case trust, asks, permission, blocked, question, rounds, other }
    public let room: String
    public let roomName: String
    public let kind: Kind
    public let handle: String?
    public let terminal: String?
    public let nodeId: String?
    public let task: Int?
    public let seq: Int?
    public let text: String
    public let at: Int64

    public var id: String { "\(room)|\(kind.rawValue)|\(handle ?? "")|\(task ?? 0)|\(seq ?? 0)" }

    private enum CodingKeys: String, CodingKey { case room, roomName, kind, handle, terminal, nodeId, task, seq, text, at }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        room = try c.decode(String.self, forKey: .room)
        roomName = (try? c.decodeIfPresent(String.self, forKey: .roomName)) ?? ""
        kind = Kind(rawValue: (try? c.decode(String.self, forKey: .kind)) ?? "") ?? .other
        handle = try? c.decodeIfPresent(String.self, forKey: .handle)
        terminal = try? c.decodeIfPresent(String.self, forKey: .terminal)
        nodeId = (try? c.decodeIfPresent(String.self, forKey: .nodeId)).flatMap { $0.isEmpty ? nil : $0 }
        task = try? c.decodeIfPresent(Int.self, forKey: .task)
        seq = try? c.decodeIfPresent(Int.self, forKey: .seq)
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        at = (try? c.decodeIfPresent(Int64.self, forKey: .at)) ?? 0
    }

    /// Its line in the list, in the user's words.
    public var line: String {
        let who = handle.map { "@" + $0 } ?? ""
        switch kind {
        case .trust: return "\(who) 等你信任它的文件夹"
        case .asks: return "\(who) 在等你选：\(RoomAttention.oneLine(text))"
        case .permission: return "\(who) 等你确认权限"
        case .blocked: return "T\(task ?? 0) 卡住：\(RoomAttention.oneLine(text))"
        case .question: return "\(who) 问你：\(RoomAttention.oneLine(text))"
        case .rounds: return "会话之间已聊 \(text) 条，没有你参与"
        case .other: return RoomAttention.oneLine(text)
        }
    }

    static func oneLine(_ s: String) -> String {
        DispatchMarkdown.stripFenceLines(s)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// A room in the list.
public struct RoomSummary: Decodable, Equatable, Sendable, Identifiable {
    public struct Last: Decodable, Equatable, Sendable {
        public let seq: Int
        public let from: String
        public let text: String
        public let at: Int64
    }

    public let id: String
    public let name: String
    public let topic: String
    public let paused: Bool
    /// Per-channel override for Reduce Interruptions (#5424): true = on, false = off, nil = inherit global default.
    public let quiet: Bool?
    public let members: Int
    public internal(set) var last: Last?
    public internal(set) var unread: Int
    /// One of the unread is for the user: amber.
    public internal(set) var forYou: Bool
    /// Sessions have exchanged this many messages with no word from the user (§7); nil under the room's limit.
    public internal(set) var rounds: Int?
    /// The sessions seated here, by terminal: a session sits in one room at a time.
    public let terminals: [String]
    /// How many things in it wait on the user's hand (等你处理, `GET /rooms/attention`).
    public let attention: Int
    /// The dispatch desk (调度台): the user and the dispatch session; listed first.
    public let desk: Bool
    /// Made by the dispatch: listed with its desk, under Dispatch (user #500).
    public let byDesk: Bool
    /// How many of its sessions are at work now (user #269); 0 from a service that does not say.
    public let working: Int
    /// Pinned by the user (user #371): listed first, the latest pinned first; the service sorts them.
    public let pinned: Bool
    /// When its messages were cleared, and up to which (`Room.Head.cleared`).
    public internal(set) var cleared: RoomCleared?
    public var clearedSeq: Int? { cleared?.seq }

    private enum CodingKeys: String, CodingKey { case id, name, topic, paused, quiet, members, last, unread, forYou, rounds, terminals, attention, desk, byDesk, working, pinnedAt, cleared }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        topic = (try? c.decodeIfPresent(String.self, forKey: .topic)) ?? ""
        paused = (try? c.decodeIfPresent(Bool.self, forKey: .paused)) ?? false
        quiet = try? c.decodeIfPresent(Bool.self, forKey: .quiet)
        members = (try? c.decodeIfPresent(Int.self, forKey: .members)) ?? 0
        last = try? c.decodeIfPresent(Last.self, forKey: .last)
        unread = (try? c.decodeIfPresent(Int.self, forKey: .unread)) ?? 0
        forYou = (try? c.decodeIfPresent(Bool.self, forKey: .forYou)) ?? false
        rounds = try? c.decodeIfPresent(Int.self, forKey: .rounds)
        terminals = (try? c.decodeIfPresent([String].self, forKey: .terminals)) ?? []
        attention = (try? c.decodeIfPresent(Int.self, forKey: .attention)) ?? 0
        desk = (try? c.decodeIfPresent(Bool.self, forKey: .desk)) ?? false
        byDesk = (try? c.decodeIfPresent(Bool.self, forKey: .byDesk)) ?? false
        working = (try? c.decodeIfPresent(Int.self, forKey: .working)) ?? 0
        cleared = try? c.decodeIfPresent(RoomCleared.self, forKey: .cleared)
        pinned = (try? c.decodeIfPresent(Double.self, forKey: .pinnedAt)) != nil
    }

    /// The list's second line: who said the last thing and what, on one line (with fenced code delimiter lines stripped
    /// first, #6460); the topic before anything is said. `you`: what the user is called on the node the list is from.
    public func lastLine(you: String) -> String {
        guard let last else { return topic }
        let text = DispatchMarkdown.stripFenceLines(last.text)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty }) ?? ""
        return "\(last.from == Room.you ? you : last.from): \(text)"
    }
}

/// One piece of the room's work (§9 任务表): who does what, and how far it is.
public struct RoomTask: Decodable, Equatable, Sendable, Identifiable {
    /// `blocked`: its owner can not go on; its note says why (2026-11-24).
    public enum State: String, Sendable, CaseIterable { case blocked, doing, todo, done }

    public let n: Int
    public let title: String
    public let detail: String?
    public let state: State
    public let owner: String?
    public let by: String
    public let updatedAt: Int64
    /// Tasks that come first, by number.
    public let after: [Int]
    /// How it ended, in a line.
    public let note: String?
    /// The topic it is talked in: the seq of the message that added it (user #633, tasks as topics).
    public internal(set) var topic: Int?

    public var id: Int { n }
    public var name: String { "T\(n)" }

    private enum CodingKeys: String, CodingKey { case n, title, detail, state, owner, by, updatedAt, after, note, topic }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        n = try c.decode(Int.self, forKey: .n)
        title = try c.decode(String.self, forKey: .title)
        detail = try? c.decodeIfPresent(String.self, forKey: .detail)
        state = State(rawValue: (try? c.decode(String.self, forKey: .state)) ?? "") ?? .todo
        owner = try? c.decodeIfPresent(String.self, forKey: .owner)
        by = (try? c.decodeIfPresent(String.self, forKey: .by)) ?? Room.you
        updatedAt = RoomJSON.int(c, .updatedAt) ?? 0
        after = (try? c.decodeIfPresent([Int].self, forKey: .after)) ?? []
        note = try? c.decodeIfPresent(String.self, forKey: .note)
        topic = try? c.decodeIfPresent(Int.self, forKey: .topic)
    }
}

/// A member saying which files it is changing (§9): a word to the others, not a lock, gone by itself at `until`.
public struct RoomClaim: Decodable, Equatable, Sendable {
    public let handle: String
    public let paths: [String]
    public let why: String?
    public let until: Int64

    private enum CodingKeys: String, CodingKey { case handle, paths, why, until }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        handle = try c.decode(String.self, forKey: .handle)
        paths = (try? c.decodeIfPresent([String].self, forKey: .paths)) ?? []
        why = try? c.decodeIfPresent(String.self, forKey: .why)
        until = RoomJSON.int(c, .until) ?? 0
    }

    public var untilDate: Date { Date(timeIntervalSince1970: Double(until) / 1000) }

    /// `form.ts +2`: the first one's name, and how many more.
    public var names: String {
        let all = paths.map { ($0 as NSString).lastPathComponent }
        return (all.first ?? "") + (all.count > 1 ? " +\(all.count - 1)" : "")
    }
}

/// What is in a room's shared folder (§9), the newest first.
public struct RoomFiles: Decodable, Equatable, Sendable {
    public struct File: Decodable, Equatable, Sendable, Identifiable {
        /// Under the folder.
        public let path: String
        public let size: Int64
        public let modifiedAt: Int64

        public var id: String { path }
        public var date: Date { Date(timeIntervalSince1970: Double(modifiedAt) / 1000) }

        private enum CodingKeys: String, CodingKey { case path, size, modifiedAt }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            path = try c.decode(String.self, forKey: .path)
            size = RoomJSON.int(c, .size) ?? 0
            modifiedAt = RoomJSON.int(c, .modifiedAt) ?? 0
        }
    }

    public let folder: String
    public let files: [File]
    public let more: Bool

    private enum CodingKeys: String, CodingKey { case folder, files, more }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        folder = try c.decode(String.self, forKey: .folder)
        files = (try? c.decodeIfPresent([File].self, forKey: .files)) ?? []
        more = (try? c.decodeIfPresent(Bool.self, forKey: .more)) ?? false
    }
}

/// The rooms' own settings, one set for all of a node's rooms (`GET /rooms/settings`).
public struct RoomSettings: Decodable, Equatable, Sendable {
    /// When a member Claude's safeguard flagged goes back to before the room's message it was answering (user #2286):
    /// once the safeguard has stopped its reply (`stop`, as before), or as soon as Claude Code falls back to another model
    /// on the flag (`fallback`), going on with the model it had.
    public enum SafeguardRewind: String, Decodable, Equatable, Sendable, CaseIterable { case stop, fallback }

    public var safeguardRewind: SafeguardRewind
    /// Whether a room's message waits while the member's input box has text the user has not sent (user #4150, lead
    /// #4153; the service's default on). nil: a service from before it, and no switch is shown. Off lets only that one
    /// wait go: a permission asked, a list of choices, a first set-up, an input box not seen still hold it.
    public var holdForDraft: Bool?
    /// Global default for reducing @you interruptions in channels (#5424); older daemons default to false.
    public var quietMentions: Bool

    public init(safeguardRewind: SafeguardRewind = .stop, holdForDraft: Bool? = nil, quietMentions: Bool = false) {
        self.safeguardRewind = safeguardRewind
        self.holdForDraft = holdForDraft
        self.quietMentions = quietMentions
    }

    private enum CodingKeys: String, CodingKey { case safeguardRewind, holdForDraft, quietMentions }

    /// A word this app does not know is the service's default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        safeguardRewind = (try? c.decodeIfPresent(SafeguardRewind.self, forKey: .safeguardRewind)) ?? .stop
        holdForDraft = try? c.decodeIfPresent(Bool.self, forKey: .holdForDraft)
        quietMentions = (try? c.decodeIfPresent(Bool.self, forKey: .quietMentions)) ?? false
    }
}

/// Per-channel override for Reduce Interruptions (#5424): follow the node's global setting, or force on/off.
public enum RoomQuietOverride: String, CaseIterable, Hashable, Sendable {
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

    /// The value stored on `Room.Head` / `RoomSummary` (`nil` means follow the global default).
    public var value: Bool? {
        switch self {
        case .inherit: nil
        case .on: true
        case .off: false
        }
    }

    public var title: String {
        switch self {
        case .inherit: "Default"
        case .on: "On"
        case .off: "Off"
        }
    }

    public func says(globalDefault: Bool? = nil) -> String {
        switch self {
        case .inherit:
            if let globalDefault {
                return "Follow node default (currently \(globalDefault ? "On" : "Off"))."
            }
            return "Follow node default (Settings › Channels)."
        case .on:
            return "Only @you for major decisions or blockers."
        case .off:
            return "Allow normal @you mentions in this channel."
        }
    }
}

/// One running terminal on a mutually-paired peer node (`GET /rooms/peers`, `#6064`).
public struct RoomPeerTerminal: Decodable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let harness: String
    public let workdir: String
    public let status: String
    public let model: String?

    public init(id: String, name: String, harness: String, workdir: String = "", status: String = "idle", model: String? = nil) {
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
        let rawName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = rawName.isEmpty ? id : rawName
        harness = (try? c.decodeIfPresent(String.self, forKey: .harness)) ?? "claude-code"
        workdir = (try? c.decodeIfPresent(String.self, forKey: .workdir)) ?? ""
        status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "idle"
        model = (try? c.decodeIfPresent(String.self, forKey: .model)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Maps the peer terminal's raw status string to `SeatState` for row indicators (`#6064`).
    public var seatState: SeatState {
        switch status {
        case "working", "busy", "starting": .busy
        case "waiting": .waiting
        case "reconnecting": .reconnecting
        case "signed_out": .signedOut
        case "exited": .exited
        case "error": .error
        default: .idle
        }
    }
}

/// One mutually-paired peer node returned by `GET /rooms/peers` (`#6064`).
public struct RoomPeer: Decodable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let kind: String
    public let online: Bool
    public let terminals: [RoomPeerTerminal]

    public init(id: String, name: String, kind: String = "mac", online: Bool, terminals: [RoomPeerTerminal] = []) {
        self.id = id
        self.name = name
        self.kind = kind
        self.online = online
        self.terminals = terminals
    }

    private enum CodingKeys: String, CodingKey { case id, name, kind, online, terminals }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let rawName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = rawName.isEmpty ? id : rawName
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "mac"
        online = (try? c.decodeIfPresent(Bool.self, forKey: .online)) ?? false
        terminals = (try? c.decodeIfPresent([RoomPeerTerminal].self, forKey: .terminals)) ?? []
    }
}

/// Which models a session may start a session on, per profile (docs/chatroom-v0.md §6.2): every agent's models and
/// profiles, and for each profile the models the user has turned off.
public struct RoomModels: Decodable, Equatable, Sendable {
    public struct Model: Decodable, Equatable, Sendable, Identifiable {
        public let id: String; public let name: String
        public let description: String?
        /// A newer one of the same family is listed: folded under "Earlier versions".
        public let older: Bool?
        public var isOlder: Bool { older == true }
    }
    public struct Profile: Decodable, Equatable, Sendable, Identifiable {
        public let id: String; public let name: String; public let off: [String]
        /// This profile's own models (another vendor's address lists its own); nil from an older service: the agent's.
        public let models: [Model]?
        /// `agent`, `vendor` (the address listed them) or `profile` (only the model the profile was given).
        public let source: String?
        /// The model it starts on unless told.
        public let model: String?
        public let baseUrl: String?
        public func models(_ agent: Agent) -> [Model] { models ?? agent.models }
        public var elsewhere: Bool { source == "vendor" || source == "profile" }
        /// Where it sends its requests, for the row's label: the address's host.
        public var host: String? { baseUrl.flatMap { URL(string: $0)?.host } }
    }
    public struct Agent: Decodable, Equatable, Sendable { public let models: [Model]; public let current: String?; public let profiles: [Profile] }
    public let agents: [String: Agent]

    /// Where a profile's models stand, said before its Turn All On / Turn All Off (lead #2498: "All on" gray and "All
    /// off" red read as off chosen): `8 个全开`, `开了 5 个，共 8 个`, `8 个全关`; nil: none to list.
    public static func standing(on: Int, of total: Int) -> String? {
        guard total > 0 else { return nil }
        if on >= total { return "\(total) 个全开" }
        if on <= 0 { return "\(total) 个全关" }
        return "开了 \(on) 个，共 \(total) 个"
    }
}

/// A topic as the room's screen shows it under the message it hangs from (user #568): its replies, the last one,
/// who has spoken in it; closed with what it came to; who follows it and how far the user has read it.
public struct RoomTopicInfo: Decodable, Equatable, Sendable {
    public struct Last: Decodable, Equatable, Sendable {
        public let seq: Int
        public let from: String
        public let at: Int64
        public init(seq: Int, from: String, at: Int64) { self.seq = seq; self.from = from; self.at = at }
    }
    public struct Closed: Decodable, Equatable, Sendable {
        public let at: Int64
        public let by: String
        public let text: String
    }
    /// One of its last replies, shown under the message it hangs from (user #782, as Feishu does).
    public struct Reply: Decodable, Equatable, Sendable {
        public let seq: Int
        public let from: String
        public let text: String
        public let at: Int64
        public let files: Int
        public let deleted: Bool
        private enum CodingKeys: String, CodingKey { case seq, from, text, at, files, deleted }
        public init(seq: Int, from: String, text: String, at: Int64, files: Int = 0, deleted: Bool = false) {
            self.seq = seq; self.from = from; self.text = text; self.at = at; self.files = files; self.deleted = deleted
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            seq = try c.decode(Int.self, forKey: .seq)
            from = (try? c.decodeIfPresent(String.self, forKey: .from)) ?? ""
            text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
            at = (try? c.decodeIfPresent(Int64.self, forKey: .at)) ?? 0
            files = (try? c.decodeIfPresent(Int.self, forKey: .files)) ?? 0
            deleted = (try? c.decodeIfPresent(Bool.self, forKey: .deleted)) ?? false
        }
    }
    public let replies: Int
    public let last: Last?
    public let people: [String]
    public let closed: Closed?
    public let followers: [String]
    public let seen: Int?
    /// Its last two replies, oldest first (a service before 1.5.12: none).
    public let recent: [Reply]
    /// The user follows it — said so, or began it or spoke in it and has not said otherwise (user #782). A service
    /// before 1.5.12 does not say: followed, as every topic was then.
    public let following: Bool
    /// The service said whether the user follows it (`following` not taken for granted): a chain of answers' from
    /// 45c5c9ae on (lead #1523).
    public let saysFollowing: Bool
    /// Its first message in a line, as the service has it (user #833: a channel's topics listed, their first message
    /// perhaps not on the page). A service before 1.5.12: nil.
    public let title: String?

    private enum CodingKeys: String, CodingKey { case replies, last, people, closed, followers, seen, recent, following, title }

    public init(replies: Int, last: Last?, people: [String] = [], closed: Closed? = nil, followers: [String] = [], seen: Int? = nil, recent: [Reply] = [], following: Bool = true, title: String? = nil) {
        self.replies = replies; self.last = last; self.people = people; self.closed = closed; self.followers = followers; self.seen = seen
        self.recent = recent; self.following = following; self.title = title; self.saysFollowing = true
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        replies = (try? c.decodeIfPresent(Int.self, forKey: .replies)) ?? 0
        last = try? c.decodeIfPresent(Last.self, forKey: .last)
        people = (try? c.decodeIfPresent([String].self, forKey: .people)) ?? []
        closed = try? c.decodeIfPresent(Closed.self, forKey: .closed)
        followers = (try? c.decodeIfPresent([String].self, forKey: .followers)) ?? []
        seen = try? c.decodeIfPresent(Int.self, forKey: .seen)
        recent = (try? c.decodeIfPresent([Reply].self, forKey: .recent)) ?? []
        let said = try? c.decodeIfPresent(Bool.self, forKey: .following)
        following = said ?? true
        saysFollowing = said != nil
        title = try? c.decodeIfPresent(String.self, forKey: .title)
    }

    /// Something in it the user has not read: its last reply is another's, after where the user read to.
    public var unseen: Bool { guard let last, replies > 0 else { return false }; return last.from != Room.you && last.seq > (seen ?? 0) }
    /// Something new in it said where the user is told: in one they follow (user #782: a topic one has no part in is
    /// no news).
    public var news: Bool { following && unseen }
}

/// A topic the user follows, in whichever room (the rooms list's Topics, user #782).
public struct FollowedTopic: Decodable, Equatable, Sendable, Identifiable {
    public struct Last: Decodable, Equatable, Sendable {
        public let seq: Int
        public let from: String
        public let at: Int64
        public let text: String
        public init(seq: Int, from: String, at: Int64, text: String) { self.seq = seq; self.from = from; self.at = at; self.text = text }
    }
    /// The task a topic is the talk of, as the list shows it.
    public struct Task: Decodable, Equatable, Sendable {
        public let n: Int
        public let title: String
        public let state: String
        public let owner: String?
        public init(n: Int, title: String, state: String, owner: String? = nil) { self.n = n; self.title = title; self.state = state; self.owner = owner }
    }
    public let room: String
    public let roomName: String
    public let n: Int
    public let title: String
    public let replies: Int
    public let last: Last
    public let unseen: Bool
    public let closed: Bool
    /// Its last two replies, oldest first (user #833: the Topics page shows them; a service before 1.5.12: none).
    public let recent: [RoomTopicInfo.Reply]
    public let task: Task?
    public var id: String { "\(room)#\(n)" }
    private enum CodingKeys: String, CodingKey { case room, roomName, n, title, replies, last, unseen, closed, recent, task }
    public init(room: String, roomName: String, n: Int, title: String, replies: Int, last: Last, unseen: Bool, closed: Bool = false, recent: [RoomTopicInfo.Reply] = [], task: Task? = nil) {
        self.room = room; self.roomName = roomName; self.n = n; self.title = title; self.replies = replies; self.last = last; self.unseen = unseen; self.closed = closed
        self.recent = recent; self.task = task
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        room = try c.decode(String.self, forKey: .room)
        roomName = (try? c.decodeIfPresent(String.self, forKey: .roomName)) ?? ""
        n = try c.decode(Int.self, forKey: .n)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "#\(n)"
        replies = (try? c.decodeIfPresent(Int.self, forKey: .replies)) ?? 0
        last = try c.decode(Last.self, forKey: .last)
        unseen = (try? c.decodeIfPresent(Bool.self, forKey: .unseen)) ?? false
        closed = (try? c.decodeIfPresent(Bool.self, forKey: .closed)) ?? false
        recent = (try? c.decodeIfPresent([RoomTopicInfo.Reply].self, forKey: .recent)) ?? []
        task = try? c.decodeIfPresent(Task.self, forKey: .task)
    }
}

/// A room as it is read: itself, its seats (those that left too: they said things), what was said, and the receipts
/// still open.
public struct Room: Decodable, Equatable, Sendable {
    public static let you = "you"
    public static let all = "all"
    /// What the user is called on the screens: the name they go by on the node the rooms are on (user #591), as its
    /// service last said it, or "You". Each rooms page keeps its node's own (audit #1069: one for the whole app mixed
    /// one node's up with another's).
    public static func youWord(_ name: String?) -> String {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return "You" }
        return name
    }

    /// What the user is called on one node's rooms (user #591): the name its service last said, kept by that node's
    /// rooms page alone — another node's never mixed in (audit #1069) — and let go with the node.
    public struct You: Equatable, Sendable {
        public private(set) var name: String?
        /// The node's service has said it (a name, or none) since the node was taken up.
        public private(set) var known = false
        public init() {}
        /// A room read: the user's seat in it says the name (the same in every room of the node). A `fresh` answer of
        /// the node's says it outright — no name too; a room kept from before (shown at once on switching) only when
        /// nothing fresher was said: an older room's name never covers a newer one (review #1197).
        public mutating func read(_ room: Room?, fresh: Bool) {
            guard let seat = room?.seat(Room.you), fresh || !known else { return }
            name = seat.name
            known = true
        }
        public mutating func forget() { name = nil; known = false }
        public var word: String { Room.youWord(name) }
    }

    /// The asks made of one node for its rooms (the list's key: ""), in order: an answer is taken only when no later ask
    /// of the same key was answered before it — the polling and a channel chosen ask at once, and the slower answer
    /// must not undo the newer one (review #1211). A node let go (`forget`) takes nothing asked before.
    public struct Asks: Sendable {
        private var made = 0
        private var since = 0
        private var answered: [String: Int] = [:]
        public init() {}
        public mutating func ask() -> Int { made += 1; return made }
        /// Whether `ask`'s answer (any answer: "nothing new" too) is the newest of `key`'s; it is noted if so.
        public mutating func take(_ ask: Int, for key: String) -> Bool {
            guard ask > since, ask > answered[key, default: 0] else { return false }
            answered[key] = ask
            return true
        }
        /// Whether `ask` still stands — the node not let go, no later ask of `key` answered: a failure of it may be told,
        /// what follows its answer may go on.
        public func current(_ ask: Int, for key: String) -> Bool { ask > since && ask >= answered[key, default: 0] }
        public mutating func forget() { since = made; answered = [:] }
    }

    /// A handle as the screens say it: the user's name for `you`, else `@handle` (`at`) or the handle itself.
    public static func word(_ handle: String, you: String, at: Bool = true) -> String {
        handle == Room.you ? you : at ? "@" + handle : handle
    }

    public struct Head: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        public let topic: String
        public let paused: Bool
        /// Per-channel override for Reduce Interruptions (#5424): true = on, false = off, nil = inherit global default.
        public let quiet: Bool?
        public let lastSeq: Int
        public let readSeq: Int
        /// Sessions have exchanged this many messages with no word from the user (§7); nil under the limit.
        public let rounds: Int?
        public let roundsLimit: Int?
        /// The dispatch desk (调度台): what the user says is for the dispatch, named or not.
        public let desk: Bool?
        /// When it is dissolved by itself, in milliseconds (its lifetime, set by the dispatch; user #252); nil: never.
        public let endsAt: Int64?
        /// When its messages were cleared, and up to which (Clear Messages, user #4555); nil: never.
        public internal(set) var cleared: RoomCleared?
        public var clearedSeq: Int? { cleared?.seq }
    }

    /// How long a room has left before it is dissolved by itself, as its bar says it (`23 分钟后解散`, `5 小时后解散`,
    /// `3 天后解散`); nil without an end.
    public static func endsSays(_ endsAt: Int64?, now: Date = Date()) -> String? {
        guard let endsAt else { return nil }
        let min = max(1, Int((Double(endsAt) / 1000 - now.timeIntervalSince1970) / 60 + 0.5))
        if min < 60 { return "\(min) 分钟后解散" }
        let h = Int(Double(min) / 60 + 0.5)
        return h < 24 ? "\(h) 小时后解散" : "\(Int(Double(h) / 24 + 0.5)) 天后解散"
    }

    /// What the notice of many rounds says: nothing was stopped.
    public static func roundsSays(_ n: Int) -> String { "这里的会话已经连续往返 \(n) 次，没有你参与。没有中断它们。" }

    public let notes: RoomNotes?
    public internal(set) var tasks: [RoomTask]
    /// What members say they are changing now.
    public let claims: [RoomClaim]
    /// Who has read which message: message number → the members that were given it whole or read it themselves.
    public let reads: [String: [String]]
    /// The room's shared folder on its node; nil from a service that has none.
    public let folder: String?
    public internal(set) var room: Head
    public let seats: [RoomSeat]
    public private(set) var messages: [RoomMessage]
    /// Message number → handle → where it is.
    public let receipts: [String: [String: String]]

    /// What each task has cost so far, by its number (2026-11-24): the wakes, characters, messages and calls counted
    /// while a member worked on it.
    public let taskStats: [Int: RoomSeat.Stats]
    /// What is on the room's stage (user #368), the latest put up last.
    public let stage: [StageItem]
    /// The room's topics, by the number of the message each hangs from (user #568).
    public internal(set) var topics: [Int: RoomTopicInfo]
    /// The room's chains of answers no topic hangs from, by the message each begins with (user #1508: 有回复的消息就算
    /// 一个话题; lead #1514): listed with the topics, opened as one — all of them said in the room. A service before
    /// it: none.
    public internal(set) var threads: [Int: RoomTopicInfo]

    private enum CodingKeys: String, CodingKey { case room, seats, messages, receipts, notes, tasks, claims, folder, reads, taskStats, stage, topics, threads }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        room = try c.decode(Head.self, forKey: .room)
        seats = try c.decode([RoomSeat].self, forKey: .seats)
        messages = try c.decode([RoomMessage].self, forKey: .messages)
        receipts = (try? c.decodeIfPresent([String: [String: String]].self, forKey: .receipts)) ?? [:]
        notes = try? c.decodeIfPresent(RoomNotes.self, forKey: .notes)
        tasks = (try? c.decodeIfPresent([RoomTask].self, forKey: .tasks)) ?? []
        claims = (try? c.decodeIfPresent([RoomClaim].self, forKey: .claims)) ?? []
        reads = (try? c.decodeIfPresent([String: [String]].self, forKey: .reads)) ?? [:]
        folder = try? c.decodeIfPresent(String.self, forKey: .folder)
        let stats = (try? c.decodeIfPresent([String: RoomSeat.Stats].self, forKey: .taskStats)) ?? [:]
        taskStats = Dictionary(uniqueKeysWithValues: stats.compactMap { k, v in Int(k).map { ($0, v) } })
        stage = ((try? c.decodeIfPresent([StageLenient].self, forKey: .stage)) ?? []).compactMap(\.value)
        let topics = (try? c.decodeIfPresent([String: RoomTopicInfo].self, forKey: .topics)) ?? [:]
        let byN = Dictionary(uniqueKeysWithValues: topics.compactMap { k, v in Int(k).map { ($0, v) } })
        self.topics = byN
        let threads = (try? c.decodeIfPresent([String: RoomTopicInfo].self, forKey: .threads)) ?? [:]
        // One a topic hangs from is listed as that topic (lead #1514 lists it once; kept so whatever the service says).
        self.threads = Dictionary(uniqueKeysWithValues: threads.compactMap { k, v in Int(k).flatMap { byN[$0] == nil ? ($0, v) : nil } })
    }

    /// The tasks in the order they are read: being done, to do, done (the last finished first).
    public func tasks(_ state: RoomTask.State) -> [RoomTask] {
        let found = tasks.filter { $0.state == state }
        return state == .done ? found.sorted { $0.updatedAt > $1.updatedAt } : found
    }

    /// The tasks a task still waits for.
    public func waits(_ task: RoomTask) -> [Int] { task.after.filter { n in tasks.contains { $0.n == n && $0.state != .done } } }

    /// Of the sessions a message was for: those that have read it, and those that have not yet (the ones still seated).
    public func readers(of message: RoomMessage) -> (read: [String], unread: [String]) {
        let here = Set(sessions.map(\.handle))
        let asked = message.to.filter { here.contains($0) && $0 != message.from }
        let read = Set(reads[String(message.seq)] ?? [])
        return (asked.filter { read.contains($0) }, asked.filter { !read.contains($0) })
    }

    /// What a member says it is changing now.
    public func claim(of handle: String) -> RoomClaim? { claims.first { $0.handle == handle } }

    public init(room: Head, seats: [RoomSeat], messages: [RoomMessage], receipts: [String: [String: String]] = [:], notes: RoomNotes? = nil, stage: [StageItem] = [], topics: [Int: RoomTopicInfo] = [:], threads: [Int: RoomTopicInfo] = [:], tasks: [RoomTask] = []) {
        self.topics = topics
        self.threads = threads
        self.stage = stage
        self.notes = notes
        self.tasks = tasks
        self.claims = []
        self.reads = [:]
        self.taskStats = [:]
        self.folder = nil
        self.room = room
        self.seats = seats
        self.messages = messages
        self.receipts = receipts
    }

    public func seat(_ handle: String) -> RoomSeat? { seats.first { $0.handle == handle } }

    /// A name of it is another member's in `now`, or nobody's (lead #4784): what was read under the old names may be
    /// said of the wrong one. One that came in with a name of its own, or left and has it still, changes nothing.
    public func isRenamed(in now: Room) -> Bool {
        seats.contains { was in now.seat(was.handle).map { !$0.isSame(as: was) } ?? true }
    }

    /// The same room with other messages (a topic's thread): who read what, its receipts and folder kept.
    public func with(messages: [RoomMessage]) -> Room {
        var copy = self
        copy.messages = messages
        return copy
    }

    /// The message whose topic a message's talk is in (user #773: 回复 A 和 B 各开一个话题不对): the topic it was said in,
    /// the chain it is in as the service says (`thread`, lead #1504: as the service's `threadOf`, before a topic hanging
    /// from it), its own when a topic hangs from it, else up the answers to the first message — as far as these
    /// messages go (the one answered last found is taken when it is not among them).
    public func threadRoot(of seq: Int) -> Int {
        threadRoot(of: seq) { at in messages.first { $0.seq == at } }
    }

    private func threadRoot(of seq: Int, _ message: (Int) -> RoomMessage?) -> Int {
        var at = seq
        var been: Set<Int> = []
        while been.insert(at).inserted, let m = message(at) {
            if let n = m.topic { return n }
            // A reply in a chain with a task of its own (left by an older version) is a topic of its own, as the
            // service has it (`topicKey`; review #1812, lead #1832).
            if m.thread != nil, tasks.contains(where: { $0.topic == at }) { return at }
            if let n = m.thread { return n }
            guard topics[at] == nil, let up = m.replyTo, up != at else { break }
            at = up
        }
        return at
    }

    /// Each answer's place in a chain of answers (user #1493): b answers a and c answers b — both are a's, the message
    /// the chain begins with (as `threadRoot` finds it). By the answer's seq; messages that answer nothing are not in it.
    public func answerRoots() -> [Int: Int] {
        let bySeq = Dictionary(messages.map { ($0.seq, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [Int: Int] = [:]
        for m in messages {
            if let n = m.thread { out[m.seq] = m.topic ?? n; continue }
            guard let up = m.replyTo, up != m.seq else { continue }
            out[m.seq] = m.topic ?? threadRoot(of: up) { bySeq[$0] }
        }
        return out
    }

    /// The sessions seated now, in the order they sat down.
    public var sessions: [RoomSeat] { seats.filter { !$0.isUser && $0.here } }

    /// A message's open receipts, by the seats' order.
    public func receipts(of seq: Int) -> [(handle: String, receipt: RoomReceipt)] {
        guard let of = receipts[String(seq)] else { return [] }
        let order = seats.map(\.handle)
        return of.compactMap { handle, raw in RoomReceipt(rawValue: raw).map { (handle, $0) } }
            .sorted { (order.firstIndex(of: $0.handle) ?? .max, $0.handle) < (order.firstIndex(of: $1.handle) ?? .max, $1.handle) }
    }
}

enum RoomJSON {
    /// A whole number the service may write with a fraction (a time in milliseconds).
    static func int<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Int64? {
        if let n = try? c.decodeIfPresent(Int64.self, forKey: key) { return n }
        if let d = try? c.decodeIfPresent(Double.self, forKey: key) { return Int64(d.rounded()) }
        return nil
    }
}

// MARK: - what the page decides

public enum RoomText {
    /// The messages a text names by number (user 21:14, lead #1582: 消息里的编号找不到，要做成超链接): each `#n` standing
    /// alone — not after a letter, a digit, `/`, `_` or `&` (`C#`, an address's `/#123`, `&#123;`), not followed by a
    /// letter or a digit — as where it stands, counted in characters, and n. Latin letters: Chinese right against it is
    /// words around it (`见#1572的`). At most 9 digits, none leading 0 (`#0`, `#012`: lead #1586, as the iPhone's). Code is
    /// the caller's to leave out.
    public static func numbers(_ text: String) -> [(range: Range<Int>, n: Int)] {
        let chars = Array(text)
        var out: [(Range<Int>, Int)] = []
        func word(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber) }
        func joins(_ c: Character) -> Bool { word(c) || c == "/" || c == "_" || c == "&" }
        var i = 0
        while i < chars.count {
            guard chars[i] == "#", i == 0 || !joins(chars[i - 1]) else { i += 1; continue }
            var j = i + 1
            while j < chars.count, chars[j].isASCII, chars[j].isNumber { j += 1 }
            // `[Image #1]`: a picture's place in what was typed (lead #1707), no message; `[File #1]` or `[File 周报.pdf #2]`
            // a file's (lead #3223, #3228: `]` right after, and the nearest `[` back on its line starts `[File ` with no
            // `]` between, as the iPhone's); `[Pasted text #1 +12 lines]` a pasted text's (lead #1720).
            func before(_ s: String) -> Bool { i >= s.count && String(chars[(i - s.count)..<i]) == s }
            func file() -> Bool {
                guard j < chars.count, chars[j] == "]" else { return false }
                var k = i - 1
                while k >= 0, chars[k] != "[", chars[k] != "]", !chars[k].isNewline { k -= 1 }
                return k >= 0 && chars[k] == "[" && k + 6 <= i && String(chars[k..<(k + 6)]) == "[File "
            }
            func pasted() -> Bool {
                let rest = String(chars[j...])
                guard rest.hasPrefix(" +") else { return false }
                let digits = rest.dropFirst(2).prefix { $0.isASCII && $0.isNumber }
                return !digits.isEmpty && rest.dropFirst(2 + digits.count).hasPrefix(" lines]")
            }
            let picture = before("[Image ") && j < chars.count && chars[j] == "]" || file()
            let paste = before("[Pasted text ") && pasted()
            if !picture, !paste, j > i + 1, j - i <= 10, chars[i + 1] != "0", j == chars.count || !word(chars[j]), let n = Int(String(chars[(i + 1)..<j])), n > 0 {
                out.append((i..<j, n))
            }
            i = max(j, i + 1)
        }
        return out
    }

    /// A receipt's line under a message: `… daemon · Queued`. One that waits for a seat that must mend first says the
    /// seat's state in its place (`gate · Reconnecting`); one that can not be given says why when the seat's state
    /// tells (`web · Signed Out`), else `Ended`.
    public static func receipt(_ receipt: RoomReceipt, to seat: RoomSeat?, handle: String, classic: Bool, you: String) -> String {
        let word: String
        if let state = seat?.state, receipt == .ended ? (state == .signedOut || state == .blocked) : (receipt != .delivered && state.holds) {
            word = state.word
        } else {
            word = receipt.word
        }
        return "\(receipt.tick) \(handle == Room.you ? you : handle) · \(classic ? ClassicWords.word(word, in: .classic) : word)"
    }

    /// A receipt that says something went wrong (red); the others are quiet.
    public static func failed(_ receipt: RoomReceipt) -> Bool { receipt == .ended }

    /// A stretch of a message's text (2026-12-02, user #191: 聊天框里要支持表格渲染; #6411: 围栏代码块渲染): words as
    /// they are drawn now, a table drawn as one, or a fenced code block drawn in monospace with horizontal scrolling.
    public enum Segment: Equatable, Sendable {
        case text(String)
        case table(header: [String], rows: [[String]])
        case code(language: String?, text: String)
    }

    /// A message's text cut where its fenced code blocks (` ``` ` / `~~~`, `DispatchFence`) and tables are. A table,
    /// outside a fenced block, begins at a line with `|` whose next line is a separator row with a `|` of its own
    /// (`|---|:--:|`; a `---` alone is a rule), and goes on while its lines have `|`. A text without either is one
    /// stretch, as it was.
    public static func segments(_ text: String) -> [Segment] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var out: [Segment] = []
        var words: [String] = []
        var i = 0
        func flush() { if !words.isEmpty { out.append(.text(words.joined(separator: "\n"))); words = [] } }
        while i < lines.count {
            let line = lines[i]
            if let fence = DispatchFence(opening: line) {
                flush()
                var body: [String] = []
                i += 1
                while i < lines.count, !fence.closes(lines[i]) {
                    body.append(fence.body(lines[i]))
                    i += 1
                }
                if i < lines.count { i += 1 }
                while body.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { body.removeLast() }
                out.append(.code(language: fence.language, text: body.joined(separator: "\n")))
                continue
            }
            if line.contains("|"), i + 1 < lines.count, lines[i + 1].contains("|"), DispatchBlockParser.isTableSeparator(lines[i + 1]) {
                var end = i + 2
                while end < lines.count, lines[end].contains("|"), !lines[end].trimmingCharacters(in: .whitespaces).isEmpty { end += 1 }
                if case .table(let header, let rows)? = DispatchMarkdown.blocks(lines[i..<end].joined(separator: "\n")).first {
                    flush()
                    out.append(.table(header: header, rows: rows))
                    i = end
                    // The empty line that only parted the table from what follows is not drawn again.
                    if i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).isEmpty, !words.isEmpty || i + 1 < lines.count { i += 1 }
                    continue
                }
            }
            words.append(line)
            i += 1
        }
        flush()
        guard out.contains(where: {
            switch $0 {
            case .table, .code: return true
            case .text: return false
            }
        }) else { return [.text(text)] }
        // Words before/after a table or fenced code block end where it begins: the empty line between them is the block's own spacing.
        return out.map { if case .text(let t) = $0 { return .text(t.trimmingCharacters(in: .newlines)) } else { return $0 } }
            .filter { if case .text(let t) = $0 { return !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { return true } }
    }

    /// A piece of a message's text: plain, code between backticks, or an `@name` of the room.
    public enum Piece: Equatable, Sendable {
        case plain(String), code(String), mention(String)
    }

    /// A text cut into its pieces. An `@name` is a mention only when it names a seat of the room (or `all`), and
    /// stands where a word begins: an address in an e-mail is not one. `inlineCode: false`: code between backticks
    /// stays in the plain text, backticks and all, for Markdown to read with what is around it — a bold that ends in
    /// code (`**1 个 `a.yaml`**`) is one bold (user #3826); no `@name` in it is a mention all the same.
    public static func pieces(_ text: String, handles: Set<String>, inlineCode: Bool = true) -> [Piece] {
        var out: [Piece] = []
        var plain = ""
        func flush() { if !plain.isEmpty { out.append(.plain(plain)); plain = "" } }
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            // A fenced block (```), at a line's start with no backtick in its info string (so ```ls``` stays an inline
            // code span), to its closing fence or the end (user #281, #6411): its lines as they are, language left out.
            if c == "`", i + 2 < chars.count, chars[i + 1] == "`", chars[i + 2] == "`", i == 0 || chars[i - 1] == "\n" {
                var openEnd = i
                while openEnd < chars.count, chars[openEnd] == "`" { openEnd += 1 }
                var lineEnd = openEnd
                while lineEnd < chars.count, chars[lineEnd] != "\n" { lineEnd += 1 }
                if !chars[openEnd..<lineEnd].contains("`") {
                    let start = lineEnd < chars.count ? lineEnd + 1 : lineEnd
                    var end = start, close = chars.count
                    while end < chars.count {
                        if (end == start || chars[end - 1] == "\n"), end + 2 < chars.count, chars[end] == "`", chars[end + 1] == "`", chars[end + 2] == "`" { close = end; break }
                        end += 1
                    }
                    flush()
                    var body = start < close ? String(chars[start..<close]) : ""
                    if body.hasSuffix("\n") { body.removeLast() }
                    out.append(.code(body))
                    i = close
                    if i < chars.count {
                        i += 3
                        while i < chars.count, chars[i] != "\n" { i += 1 }
                        if i < chars.count { plain.append("\n"); i += 1 }
                    }
                    continue
                }
            }
            if c == "`" {
                var open = 0
                while i + open < chars.count, chars[i + open] == "`" { open += 1 }
                var j = i + open
                var close: Int? = nil
                while j < chars.count, chars[j] != "\n" {
                    if chars[j] == "`" {
                        var run = 0
                        while j + run < chars.count, chars[j + run] == "`" { run += 1 }
                        if run == open { close = j; break }
                        j += run
                    } else {
                        j += 1
                    }
                }
                if let close, close > i + open {
                    if !inlineCode {
                        plain += String(chars[i..<(close + open)])
                    } else {
                        flush()
                        out.append(.code(String(chars[(i + open)..<close])))
                    }
                    i = close + open
                    continue
                }
                plain += String(chars[i..<(i + open)])
                i += open
                continue
            }
            if c == "@", i == 0 || !wordish(chars[i - 1]) {
                var j = i + 1
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "-" || chars[j] == "_" { j += 1 }
                let name = String(chars[(i + 1)..<j]).lowercased()
                if !name.isEmpty, handles.contains(name) || name == Room.all {
                    flush()
                    out.append(.mention(name))
                    i = j
                    continue
                }
            }
            plain.append(c)
            i += 1
        }
        flush()
        return out
    }

    /// The web links a message's text holds, for its menu's Copy Link (user #282: 超链接应该可以选择复制).
    public static func links(_ text: String) -> [String] {
        var found: [String] = []
        for m in text.matches(of: /https?:\/\/[^\s]+/) {
            let s = address(m.output)
            if s.count > 8, !found.contains(s) { found.append(s) }
        }
        return found
    }

    /// The address a written-out link begins with: its own characters only — printable ASCII but for what ends an
    /// address in prose —, with a sentence's punctuation and an unpaired `)` taken off its end. Chinese text and its
    /// brackets follow an address without a space and are no part of it (user #458, of `…/passwords-v2.html（经典暗夜`
    /// linked as one: html链接标注的不对).
    public static func address(_ written: some StringProtocol) -> String {
        let ends: Set<Character> = ["<", ">", "\"", "`", "{", "}", "|", "\\", "^"]
        var s = Substring(String(written.prefix { c in c.asciiValue.map { $0 > 0x20 && $0 < 0x7F } == true && !ends.contains(c) }))
        let trailing: Set<Character> = [".", ",", ";", ":", "!", "?", "'", "*", "_", "~"]
        while let last = s.last {
            if trailing.contains(last) { s = s.dropLast(); continue }
            if last == ")", s.filter({ $0 == ")" }).count > s.filter({ $0 == "(" }).count { s = s.dropLast(); continue }
            break
        }
        return String(s)
    }

    private static func wordish(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" || c == "@" || c == "." || c == "-" }

    /// A quoted message's first words for the line above a reply, its Markdown kept (2026-11-24, #6460): strips fenced
    /// code delimiter lines first (`DispatchFence`), joins to one line up to `limit` characters, and closes a bold or
    /// inline code span cut in two so it renders cleanly instead of leaking raw marks.
    public static func quoteHead(_ text: String, handles: Set<String>, limit: Int = 60) -> String {
        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var parts: [String] = []
        var open: DispatchFence? = nil
        for (idx, raw) in rawLines.enumerated() {
            if let active = open {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                let isTruncatedClose = idx == rawLines.count - 1
                    && trimmed.hasSuffix("…")
                    && active.closes(String(trimmed.dropLast()))
                if active.closes(raw) || isTruncatedClose {
                    open = nil
                } else {
                    let body = active.body(raw).trimmingCharacters(in: .whitespaces)
                    if !body.isEmpty { parts.append(body) }
                }
            } else if let fence = DispatchFence(opening: raw) {
                open = fence
            } else {
                let cleaned = raw.trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: #"^(#{1,6}|[-*+]|>)\s+"#, with: "", options: .regularExpression)
                if !cleaned.isEmpty { parts.append(cleaned) }
            }
        }
        var line = parts.joined(separator: " ")
        if line.count > limit { line = String(line.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…" }
        if line.components(separatedBy: "`").count % 2 == 0 { line += "`" }
        if line.replacingOccurrences(of: "`[^`]*`", with: "", options: .regularExpression).components(separatedBy: "**").count % 2 == 0 { line += "**" }
        return line
    }

    /// A quoted message's line above a reply: one line, without its backticks and its `@names`.
    public static func quote(_ text: String, handles: Set<String>) -> String {
        pieces(text, handles: handles).compactMap { piece -> String? in
            switch piece {
            case .plain(let s), .code(let s): s
            case .mention: nil
            }
        }.joined().split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// What is being typed after the last `@`, when the caret's word is one: the member list is offered for it.
    public static func mentionQuery(_ draft: String) -> String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex, wordish(draft[draft.index(before: at)]) { return nil }
        let term = draft[draft.index(after: at)...]
        guard term.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return term.lowercased()
    }

    /// The `@…` being typed where the caret is (UTF-16), not only at the end: written above lines already typed, it
    /// offered nothing (user #262: 输入了好几行之后 @ 就不起作用了). The query and the range of `@…` in the text.
    public static func mention(in text: String, caret: Int) -> (query: String, range: NSRange)? {
        let ns = text as NSString
        guard caret >= 0, caret <= ns.length else { return nil }
        let before = ns.substring(to: caret)
        guard let query = mentionQuery(before), let at = before.lastIndex(of: "@") else { return nil }
        let length = before[at...].utf16.count
        return (query, NSRange(location: caret - length, length: length))
    }

    /// A message folded in the timeline (user #280): more than `lines` lines, or as many characters as a wide line
    /// holds times that.
    public static func isLong(_ text: String, lines: Int) -> Bool {
        var n = 1
        for c in text where c == "\n" { n += 1; if n > lines { return true } }
        return text.count > lines * 60
    }

    /// The draft with the `@…` being typed finished as `@handle `.
    public static func completing(_ draft: String, with handle: String) -> String {
        guard mentionQuery(draft) != nil, let at = draft.lastIndex(of: "@") else { return draft + "@\(handle) " }
        return draft[..<at] + "@\(handle) "
    }

    /// The names offered for what is typed after `@`: the sessions seated whose handle begins with it, then `all`.
    public static func offered(_ query: String, in room: Room) -> [String] {
        (room.sessions.map(\.handle) + [Room.all]).filter { $0.hasPrefix(query) }
    }
}

/// A message as the timeline draws it.
public struct RoomRow: Equatable, Sendable, Identifiable {
    public let message: RoomMessage
    /// It runs on from the one before: the same seat, soon after, no quote — no face and no name again.
    public let continues: Bool
    /// The day's line stands before it: the first message, or the first of another day.
    public let day: String?
    /// It is for the user and the user has not seen it: amber, what waits for you.
    public let forYou: Bool
    /// How many of the room's loaded messages answer it (user #554: 看某个消息被谁引用回复过).
    public var answers: Int = 0
    /// Of those, the ones said in the room's talk (not in a topic hanging from it): a topic's count adds these.
    public var answersInRoom: Int = 0
    public var id: Int { message.seq }

    public init(message: RoomMessage, continues: Bool, day: String? = nil, forYou: Bool = false, answers: Int = 0, answersInRoom: Int = 0) {
        self.message = message
        self.continues = continues
        self.day = day
        self.forYou = forYou
        self.answers = answers
        self.answersInRoom = answersInRoom
    }

    /// What the user is sending now, drawn at the timeline's end until the service has it (user #543): as the row it
    /// will be, running on from the last one when that is the user's own, soon before.
    public static func sending(_ text: String, files: [String], replyTo: Int?, task: Int?, after last: RoomMessage?, at: Date = Date()) -> RoomRow {
        let ms = Int64(at.timeIntervalSince1970 * 1000)
        let message = RoomMessage(seq: -1, from: Room.you, replyTo: replyTo, text: text, at: ms, files: files, task: task)
        let continues = last.map { $0.from == Room.you && replyTo == nil && $0.task == task && ms - $0.at <= together && Calendar.current.isDate($0.date, inSameDayAs: at) } ?? false
        return RoomRow(message: message, continues: continues)
    }

    /// Messages of one seat within this long run together.
    public static let together: Int64 = 5 * 60 * 1000

    /// `task`: only the messages about that task of the list (the label clicked); nil: all of them.
    /// `byLatestReply` (user #595: Topic 的排序方式): a topic stands at its last reply, not where it was started.
    public static func rows(_ room: Room, task: Int? = nil, byLatestReply: Bool = false, now: Date = Date(), calendar: Calendar = .current) -> [RoomRow] {
        var out: [RoomRow] = []
        var previous: RoomMessage?
        // A chain of answers counted under the message it begins with, and there only (user #1493: b answers a and c
        // answers b — 2 under a, none under b).
        var answers: [Int: Int] = [:], inRoom: [Int: Int] = [:]
        let topicOf = Dictionary(room.messages.map { ($0.seq, $0.topic) }, uniquingKeysWith: { first, _ in first })
        let roots = room.answerRoots()
        for (seq, root) in roots where seq != root {
            answers[root, default: 0] += 1
            if topicOf[seq] ?? nil != root { inRoom[root, default: 0] += 1 }
        }
        let ordered = !byLatestReply || room.topics.isEmpty ? room.messages : room.messages.enumerated().sorted { a, b in
            let ka = room.topics[a.element.seq].flatMap { $0.replies > 0 ? $0.last?.at : nil } ?? a.element.at
            let kb = room.topics[b.element.seq].flatMap { $0.replies > 0 ? $0.last?.at : nil } ?? b.element.at
            return ka == kb ? a.offset < b.offset : ka < kb
        }.map(\.element)
        // Answers that come straight after what they answer say so themselves (`↩ #n` on each): no `N 条回复` for
        // those (user #669: 好难看; kept, lead #1498). Counted only when one of the chain stands further down. A topic's
        // count (`answersInRoom`) has them all.
        let shown = ordered.filter { task == nil || $0.task == task }
        for (i, message) in shown.enumerated() where (answers[message.seq] ?? 0) > 0 {
            var next = i + 1, adjacent = 0
            while next < shown.count, roots[shown[next].seq] == message.seq { adjacent += 1; next += 1 }
            if adjacent == answers[message.seq] { answers[message.seq] = 0 }
        }
        for message in shown {
            let newDay = previous.map { !calendar.isDate($0.date, inSameDayAs: message.date) } ?? true
            let continues = !newDay && previous?.from == message.from && message.replyTo == nil && previous?.task == message.task && message.at - (previous?.at ?? 0) <= together
            out.append(RoomRow(message: message, continues: continues, day: newDay ? TimeText.day(message.date, now: now, calendar: calendar) : nil,
                               forYou: message.seq > room.room.readSeq && message.from != Room.you && message.to.contains(Room.you), answers: answers[message.seq] ?? 0,
                               answersInRoom: inRoom[message.seq] ?? 0))
            previous = message
        }
        return out
    }
}

// MARK: - the service

public extension DaemonClient {
    private struct RoomList: Decodable { let rooms: [RoomSummary] }

    /// The rooms, unless the service still has the list under `version`.
    func rooms(version: String? = nil) async throws -> Versioned<[RoomSummary]>? {
        guard let answer = try await callUnlessUnchanged("/rooms", version: version) else { return nil }
        return Versioned(value: try decode(RoomList.self, answer.value).rooms, version: answer.version)
    }

    /// A room with its last messages, unless unchanged.
    func room(_ id: String, version: String? = nil) async throws -> Versioned<Room>? {
        // The room's own talk: a topic's replies are read in the topic (user #568).
        guard let answer = try await callUnlessUnchanged("/rooms/\(DaemonClient.segment(id))?main=1", version: version) else { return nil }
        return Versioned(value: try decode(Room.self, answer.value), version: answer.version)
    }

    /// What the service did not seat of the sessions named, each in a sentence.
    struct RoomMade: Decodable, Sendable {
        public let room: Room.Head
        public let problems: [String]
    }

    func makeRoom(name: String, topic: String, terminals: [String]) async throws -> RoomMade {
        let body = try JSONSerialization.data(withJSONObject: ["name": name, "topic": topic, "terminals": terminals])
        return try decode(RoomMade.self, try await call("POST", "/rooms", body: body, timeout: 10))
    }

    /// The room's end taken off (`endsAt` null): it stays until someone dissolves it.
    func keepRoom(_ id: String) async throws {
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(id))", body: Data(#"{"endsAt":null}"#.utf8), timeout: 10)
    }

    func updateRoom(_ id: String, name: String? = nil, topic: String? = nil, paused: Bool? = nil, pinned: Bool? = nil, quiet: RoomQuietOverride? = nil) async throws {
        var object: [String: Any] = [:]
        if let pinned { object["pinned"] = pinned }
        if let name { object["name"] = name }
        if let topic { object["topic"] = topic }
        if let paused { object["paused"] = paused }
        if let quiet {
            switch quiet {
            case .inherit: object["quiet"] = NSNull()
            case .on: object["quiet"] = true
            case .off: object["quiet"] = false
            }
        }
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(id))", body: try JSONSerialization.data(withJSONObject: object), timeout: 10)
    }

    /// The whole room as one zip archive (`GET /rooms/:id/export`, user #328): what another node imports.
    func exportRoom(_ id: String) async throws -> Data {
        try await call("GET", "/rooms/\(DaemonClient.segment(id))/export", accept: "application/zip", timeout: 600)
    }

    /// What an import made: the new room, how many files came with it, how many of its messages' files did not.
    struct RoomImported: Decodable, Sendable {
        public let room: RoomSummary
        public let files: Int
        public let missing: Int
    }

    /// An archive made a new room on this client's node (`POST /rooms/import`). The room it came from is not touched.
    func importRoom(_ archive: Data) async throws -> RoomImported {
        var request = request("POST", "/rooms/import")
        request.httpBody = archive
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await transport.send(request) } catch let error as DaemonError { throw error } catch {
            throw DaemonError.unreachable(error.localizedDescription)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw DaemonError.http(status: response.statusCode, message: DaemonClient.errorMessage(data))
        }
        return try decode(RoomImported.self, data)
    }

    /// A session of this node takes a seat that has none running (one brought from another node).
    func takeSeat(_ handle: String, terminal: String, in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/terminal", body: try JSONSerialization.data(withJSONObject: ["terminal": terminal]), timeout: 10)
    }

    func deleteRoom(_ id: String) async throws { _ = try await call("DELETE", "/rooms/\(DaemonClient.segment(id))", timeout: 10) }

    /// Mutually-paired peer nodes and their running terminals (`GET /rooms/peers`, `#6064`).
    /// Silently returns `[]` on older or restricted daemons that do not expose this route (403 / 404 / notSupported).
    func roomPeers() async throws -> [RoomPeer] {
        struct Reply: Decodable { let peers: [RoomPeer] }
        do {
            return try decode(Reply.self, try await call("GET", "/rooms/peers", timeout: 15)).peers
        } catch DaemonError.notSupported(_) {
            return []
        } catch DaemonError.http(status: 403, _), DaemonError.http(status: 404, _) {
            return []
        }
    }

    func seat(terminal: String, nodeId: String? = nil, canAdd: Bool? = nil, in room: String) async throws {
        var payload: [String: Any] = ["terminal": terminal]
        let trimmedNode = nodeId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedNode, !trimmedNode.isEmpty {
            payload["nodeId"] = trimmedNode
        } else if let canAdd {
            payload["canAdd"] = canAdd
        }
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats", body: try JSONSerialization.data(withJSONObject: payload), timeout: trimmedNode == nil ? 10 : 20)
    }

    /// Model catalog + terminal snapshot proxied from a remote seat's peer node (`GET /rooms/:id/seats/:handle/models`, `#6229`).
    struct RemoteSeatModels: Decodable, Sendable {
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
            self.terminal = terminal; self.models = models; self.defaults = defaults; self.efforts = efforts
            self.effortDefaults = effortDefaults; self.daybreak = daybreak; self.profileModels = profileModels
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            terminal = try? c.decodeIfPresent(TerminalInfo.self, forKey: .terminal)
            models = (try? c.decodeIfPresent([String: [TerminalModelOption]].self, forKey: .models)) ?? [:]
            defaults = (try? c.decodeIfPresent([String: String].self, forKey: .defaults)) ?? [:]
            efforts = (try? c.decodeIfPresent([String: [String]].self, forKey: .efforts)) ?? [:]
            effortDefaults = (try? c.decodeIfPresent([String: String].self, forKey: .effortDefaults)) ?? [:]
            daybreak = (try? c.decodeIfPresent([String: Bool].self, forKey: .daybreak)) ?? [:]
            profileModels = (try? c.decodeIfPresent([String: [String: TerminalList.ProfileModelList]].self, forKey: .profileModels)) ?? [:]
        }
    }

    func remoteSeatTerminal(room: String, handle: String) async throws -> TerminalInfo {
        struct Reply: Decodable { let terminal: TerminalInfo }
        return try decode(Reply.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/terminal", timeout: 15)).terminal
    }

    func remoteSeatRecord(room: String, handle: String, limit: Int = 40, before: Int64? = nil, version: String? = nil) async throws -> Versioned<SessionRecord>? {
        let query = "?limit=\(limit)" + (before.map { "&before=\($0)" } ?? "")
        let path = "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/record\(query)"
        guard let got = try await callUnlessUnchanged(path, version: version) else { return nil }
        do {
            return Versioned(value: try JSONDecoder().decode(SessionRecord.self, from: got.value), version: got.version)
        } catch {
            throw DaemonError.unreachable("会话记录的格式不符：\(error)")
        }
    }

    func remoteSeatRetry(room: String, handle: String, session: String?, failedAt: Int64) async throws {
        struct Body: Encodable {
            let session: String?, failedAt: Int64
            enum Keys: String, CodingKey { case session, failedAt }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(session, forKey: .session)
                try c.encode(failedAt, forKey: .failedAt)
            }
        }
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/retry",
                           body: try JSONEncoder().encode(Body(session: session, failedAt: failedAt)), timeout: 20)
    }

    func remoteSeatModels(room: String, handle: String) async throws -> RemoteSeatModels {
        try decode(RemoteSeatModels.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/models", timeout: 15))
    }

    func setRemoteSeatModel(room: String, handle: String, model: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/model",
                           body: try JSONSerialization.data(withJSONObject: ["model": model]), timeout: 25)
    }

    func setRemoteSeatEffort(room: String, handle: String, effort: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/effort",
                           body: try JSONSerialization.data(withJSONObject: ["effort": effort]), timeout: 25)
    }

    func remoteSeatProfiles(room: String, handle: String) async throws -> [String: AgentProfiles] {
        struct Reply: Decodable {
            let agents: [String: AgentProfiles]?
            let profiles: [String: AgentProfiles]?
        }
        let reply = try decode(Reply.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/profiles", timeout: 15))
        return reply.agents ?? reply.profiles ?? [:]
    }

    /// Switches a remote seat's profile via Host A proxy (`#6229`). Always omits `mode` so Daemon inherits cleanly.
    func remoteSeatContinueAs(room: String, handle: String, profile: String, model: String? = nil, effort: String? = nil, allowContextTransfer: Bool = true) async throws {
        var payload: [String: Any] = ["profile": profile, "allowContextTransfer": allowContextTransfer]
        if let model, !model.isEmpty { payload["model"] = model }
        if let effort, !effort.isEmpty { payload["effort"] = effort }
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/continue-as",
                           body: try JSONSerialization.data(withJSONObject: payload), timeout: 35)
    }

    func setCanAdd(_ on: Bool, seat handle: String, in room: String) async throws {
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))", body: try JSONSerialization.data(withJSONObject: ["canAdd": on]), timeout: 10)
    }

    /// Muted or unmuted by the user (docs/chatroom-v0.md §6.2): it reads and works, but may not post.
    func setMuted(_ on: Bool, seat handle: String, in room: String) async throws {
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))", body: try JSONSerialization.data(withJSONObject: ["muted": on]), timeout: 10)
    }

    /// The same conversation behind an ended seat goes on in a new terminal; the seat keeps its name.
    func resumeSeat(_ handle: String, in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/resume", timeout: 60)
    }

    /// Out of the room. `close`: `"end"` closes its terminal too (the conversation is kept), `"delete"` deletes the
    /// conversation's record as well.
    func unseat(_ handle: String, close: String? = nil, in room: String) async throws {
        _ = try await call("DELETE", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))" + (close.map { "?close=\($0)" } ?? ""), timeout: 30)
    }

    /// A member's name in the room (its nickname there; its session's own name is another thing).
    func renameSeat(_ handle: String, to name: String, in room: String) async throws {
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))", body: try JSONSerialization.data(withJSONObject: ["name": name]), timeout: 10)
    }

    func roomModels() async throws -> RoomModels { try decode(RoomModels.self, try await call("GET", "/rooms/models", timeout: 15)) }

    /// The rooms' own settings (user #2286); a service from before them answers 404.
    func roomSettings() async throws -> RoomSettings { try decode(RoomSettings.self, try await call("GET", "/rooms/settings", timeout: 10)) }

    /// When a member the safeguard flagged goes back; the settings as they are now.
    func setRoomSettings(safeguardRewind: RoomSettings.SafeguardRewind) async throws -> RoomSettings {
        try decode(RoomSettings.self, try await call("PUT", "/rooms/settings", body: try JSONSerialization.data(withJSONObject: ["safeguardRewind": safeguardRewind.rawValue]), timeout: 10))
    }

    /// Wait for Unsent Text, that field alone (lead #4153: nothing else written back over another's change just made);
    /// the settings as they are now.
    func setRoomSettings(holdForDraft: Bool) async throws -> RoomSettings {
        try decode(RoomSettings.self, try await call("PUT", "/rooms/settings", body: try JSONSerialization.data(withJSONObject: ["holdForDraft": holdForDraft]), timeout: 10))
    }

    /// Reduce Interruptions, that field alone (#5424); the settings as they are now.
    func setRoomSettings(quietMentions: Bool) async throws -> RoomSettings {
        try decode(RoomSettings.self, try await call("PUT", "/rooms/settings", body: try JSONSerialization.data(withJSONObject: ["quietMentions": quietMentions]), timeout: 10))
    }

    /// The models turned off, under one profile of an agent, for sessions a session starts.
    func setRoomModels(off: [String], agent: String, profile: String) async throws {
        _ = try await call("PUT", "/rooms/models/\(DaemonClient.segment(agent))/\(DaemonClient.segment(profile))", body: try JSONSerialization.data(withJSONObject: ["off": off]), timeout: 10)
    }

    /// Every member whose session has ended is brought back.
    func resumeAll(in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/resume", timeout: 180)
    }

    /// "Trust this folder?" answered yes for every member whose screen asks exactly that.
    func trustAll(in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/trust", timeout: 20)
    }

    /// The body of what the user says: `files` only when there are some (the service takes no unknown or empty extra).
    static func sayBody(_ text: String, replyTo: Int?, files: [String], task: Int? = nil) -> [String: Any] {
        var object: [String: Any] = ["text": text]
        if let task { object["task"] = task }
        if let replyTo { object["replyTo"] = replyTo }
        if !files.isEmpty { object["files"] = files }
        return object
    }

    /// The user has seen the sessions' rounds go by (`OK`): counted from here again.
    func roundsSeen(in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/rounds/ok", timeout: 10)
    }

    /// A task the user adds; `owner`: the member whose it is.
    /// A topic given a status (user #837): `topic`, one already there; else a new one begun with the title.
    func addTask(_ title: String, detail: String = "", owner: String? = nil, topic: Int? = nil, in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/tasks", body: try JSONSerialization.data(withJSONObject: DaemonClient.taskBody(title: title, detail: detail, owner: owner, topic: topic)), timeout: 10)
    }

    static func taskBody(title: String, detail: String, owner: String?, topic: Int? = nil) -> [String: Any] {
        var object: [String: Any] = ["title": title]
        if let topic { object["topic"] = topic }
        if !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { object["detail"] = detail }
        if let owner { object["owner"] = owner }
        return object
    }

    /// A task's state, or whose it is (`.some(nil)`: nobody's).
    func setTask(_ n: Int, state: RoomTask.State? = nil, owner: String?? = nil, in room: String) async throws {
        var object: [String: Any] = [:]
        if let state { object["state"] = state.rawValue }
        if let owner { object["owner"] = owner ?? NSNull() }
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(room))/tasks/\(n)", body: try JSONSerialization.data(withJSONObject: object), timeout: 10)
    }

    func deleteTask(_ n: Int, in room: String) async throws {
        _ = try await call("DELETE", "/rooms/\(DaemonClient.segment(room))/tasks/\(n)", timeout: 10)
    }

    /// What is in the room's shared folder.
    func roomFiles(_ room: String) async throws -> RoomFiles {
        try decode(RoomFiles.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/files", timeout: 10))
    }

    /// The pinned notes, whole, in place of what was there.
    func writeNotes(_ text: String, in room: String) async throws {
        _ = try await call("PUT", "/rooms/\(DaemonClient.segment(room))/notes", body: try JSONSerialization.data(withJSONObject: ["text": text]), timeout: 10)
    }

    func say(_ text: String, replyTo: Int? = nil, files: [String] = [], task: Int? = nil, topic: Int? = nil, alsoRoom: Bool = false, in room: String) async throws {
        var object = DaemonClient.sayBody(text, replyTo: replyTo, files: files, task: task)
        if let topic { object["topic"] = topic; if alsoRoom { object["alsoRoom"] = true } }
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/messages", body: try JSONSerialization.data(withJSONObject: object), timeout: 10)
    }

    /// A topic whole (user #568): the message it hangs from first, then its replies — with the answers to it said in
    /// the room (user #724: 回复和话题用同一个面板), each where it falls.
    /// `at`: the page of a long one that has this message (lead #1681: it gives 500 at most, around the one asked
    /// by, its first always first; asked by its first, its last 500). `head`: its first, known from a page before.
    func topicMessages(_ topic: Int, in room: String, at: Int? = nil, head: Int? = nil) async throws -> RoomTopicPage {
        try RoomTopicPage.read(try await call("GET", "/rooms/\(DaemonClient.segment(room))/messages?topic=\(at ?? topic)", timeout: 10), of: topic, head: head)
    }

    /// One message of a room by its number (lead #1582: `#n` clicked, n older than the page the room has), wherever it
    /// was said — its talk or a topic; nil: none such (deleted ones come as they are).
    func roomMessage(_ n: Int, in room: String) async throws -> RoomMessage? {
        try decode(Found.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/messages?before=\(n + 1)&limit=1", timeout: 10)).messages.first { $0.seq == n }
    }

    /// A topic closed with what it came to (`closed` "" opens it again), followed or not, read this far.
    func markTopic(_ topic: Int, closed: String? = nil, follow: Bool? = nil, seen: Int? = nil, in room: String) async throws {
        var object: [String: Any] = [:]
        if let closed { object["closed"] = closed.isEmpty ? NSNull() : closed }
        if let follow { object["follow"] = follow }
        if let seen { object["seen"] = seen }
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/topics/\(topic)", body: try JSONSerialization.data(withJSONObject: object), timeout: 10)
    }

    private struct Followed: Decodable { let topics: [FollowedTopic] }
    /// The topics the user follows in every room, the unread first (user #782); a service before 1.5.12 has none.
    func followedTopics(version: String? = nil) async throws -> Versioned<[FollowedTopic]>? {
        guard let answer = try await callUnlessUnchanged("/rooms/topics", version: version) else { return nil }
        return Versioned(value: (try? decode(Followed.self, answer.value).topics) ?? [], version: answer.version)
    }

    private struct Attention: Decodable { let items: [RoomAttention] }
    /// What waits on the user in every room (等你处理), newest first.
    func roomAttention() async throws -> [RoomAttention] {
        try decode(Attention.self, try await call("GET", "/rooms/attention", timeout: 10)).items
    }

    private struct Found: Decodable { let messages: [RoomMessage] }
    /// The messages of a room whose words contain `query`, newest first; of one task when `task` is given.
    /// Narrowed further (user #554): one member's (`from`), within a time (`since`/`until`), those answering one message
    /// (`replies`); any of them together.
    func searchRoom(_ room: String, query: String, task: Int? = nil, from: String? = nil, since: Date? = nil, until: Date? = nil, replies: Int? = nil, limit: Int = 50) async throws -> [RoomMessage] {
        var path = "/rooms/\(DaemonClient.segment(room))/messages?limit=\(limit)&q=\(query.addingPercentEncoding(withAllowedCharacters: CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))) ?? "")"
        if let task { path += "&task=\(task)" }
        if let from { path += "&from=\(from.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? from)" }
        if let since { path += "&after=\(Int64(since.timeIntervalSince1970 * 1000))" }
        if let until { path += "&until=\(Int64(until.timeIntervalSince1970 * 1000))" }
        if let replies { path += "&replies=\(replies)" }
        return try decode(Found.self, try await call("GET", path, timeout: 10)).messages
    }

    func avatarLibrary() async throws -> RoomAvatarLibrary { try decode(RoomAvatarLibrary.self, try await call("GET", "/rooms/avatars", timeout: 10)) }

    /// A member's avatar: a JSON object of `pixel` / `classic` as the service takes them (`{"id": "p7"}`,
    /// `{"emoji": "🦊", "bg": 2}`), null to go back to its own; a key left out is not changed.
    func setAvatar(_ body: Data, seat handle: String, in room: String) async throws {
        _ = try await call("PUT", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))/avatar", body: body, timeout: 10)
    }

    /// 戳一下 (user #236): what waits for the room's members (one, with `handle`) is given to them now, what they are
    /// doing interrupted. Those it could not reach, with why.
    func poke(room: String, handle: String? = nil) async throws -> [(handle: String, why: String)] {
        var body: [String: Any] = [:]
        if let handle { body["handle"] = handle }
        let data = try await call("POST", "/rooms/\(DaemonClient.segment(room))/poke", body: try JSONSerialization.data(withJSONObject: body), timeout: 30)
        let results = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["results"] as? [[String: Any]] ?? []
        return results.compactMap { r in
            guard (r["given"] as? Bool) != true, let h = r["handle"] as? String else { return nil }
            return (h, r["why"] as? String ?? "没送到")
        }
    }

    /// A message deleted (user #278); `tell`: the members who had it already are told to leave it aside.
    func deleteMessage(_ seq: Int, in room: String, tell: Bool) async throws {
        _ = try await call("DELETE", "/rooms/\(DaemonClient.segment(room))/messages/\(seq)\(tell ? "?tell=1" : "")", timeout: 15)
    }

    /// 撤回 (user #288): the message is deleted, its sender taken back to before it sent it and each member that had it
    /// to before it was given it (Claude Code's only); the others are told to leave it aside. Who could not be.
    func recallMessage(_ seq: Int, in room: String) async throws -> [(handle: String, why: String)] {
        let data = try await call("DELETE", "/rooms/\(DaemonClient.segment(room))/messages/\(seq)?rewind=1", timeout: 900)
        let rows = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["rewound"] as? [[String: Any]] ?? []
        return rows.compactMap { r in
            guard (r["ok"] as? Bool) != true, let h = r["handle"] as? String else { return nil }
            return (h, r["error"] as? String ?? "没退回")
        }
    }

    /// The mark on a seat's face (a safeguard's rewind) is seen.
    func rewindSeen(seat handle: String, in room: String) async throws {
        _ = try await call("PATCH", "/rooms/\(DaemonClient.segment(room))/seats/\(DaemonClient.segment(handle))", body: try JSONSerialization.data(withJSONObject: ["rewindSeen": true]), timeout: 10)
    }

    /// What putting a seat's files back to before its last rewind would do (only its own edits).
    /// `member`: whose, refused (409) once the name is another's. `rewound`: which rewind's they are, given back with
    /// `putRewindFiles`; nil: an older service does not say.
    func rewindFiles(seat handle: String, member: String?, in room: String) async throws -> (files: [RewindFile], rewound: Int64?) {
        let data = try await call("GET", Self.rewindFiles(handle, room, member: member, rewound: nil), timeout: 20)
        struct Answer: Decodable { let files: [RewindFile]; let rewound: Int64? }
        let answer = try JSONDecoder().decode(Answer.self, from: data)
        return (answer.files, answer.rewound)
    }
    private static func rewindFiles(_ handle: String, _ room: String, member: String?, rewound: Int64?) -> String {
        let asks = [member.map { "member=\(segment($0))" }, rewound.map { "rewound=\($0)" }].compactMap { $0 }
        return "/rooms/\(segment(room))/seats/\(segment(handle))/rewind/files" + (asks.isEmpty ? "" : "?" + asks.joined(separator: "&"))
    }

    /// Where terminal `id`'s conversation can be taken back to (user #395).
    func rewindPoints(terminal id: String) async throws -> RewindPoints {
        let data = try await call("GET", "/terminals/\(DaemonClient.segment(id))/rewind", timeout: 30)
        return try JSONDecoder().decode(RewindPoints.self, from: data)
    }

    /// Takes it back to before `point`; `files`: its own edits since are put back too. The terminal it goes on in
    /// (a new one but for OpenCode's) and the files put back.
    func rewindTerminal(_ id: String, to point: String, files: Bool) async throws -> (terminal: String, restored: [String]) {
        let data = try await call("POST", "/terminals/\(DaemonClient.segment(id))/rewind", body: try JSONSerialization.data(withJSONObject: ["point": point, "files": files]), timeout: 120)
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (o["terminal"] as? String ?? id, o["restored"] as? [String] ?? [])
    }

    /// Puts them back; `force`: also those changed since. The ones put back. Refused (409) when they are not those shown:
    /// the name is another's, or the member was taken back again since.
    func putRewindFiles(seat handle: String, member: String?, rewound: Int64?, in room: String, force: Bool) async throws -> [String] {
        let data = try await call("POST", Self.rewindFiles(handle, room, member: member, rewound: rewound), body: try JSONSerialization.data(withJSONObject: ["force": force]), timeout: 30)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["restored"] as? [String] ?? []
    }

    /// A file's bytes put into the room's shared folder (a room on another node, whose disk this Mac's paths do not
    /// reach): where it is there, to send a message with.
    func putRoomFile(_ data: Data, name: String, in room: String) async throws -> String {
        let query = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) ?? "file"
        let answer = try await call("PUT", "/rooms/\(DaemonClient.segment(room))/files/content?name=\(query)", body: data, timeout: 120)
        guard let path = ((try? JSONSerialization.jsonObject(with: answer)) as? [String: Any])?["path"] as? String else { throw DaemonError.unreachable("文件没传上去") }
        return path
    }

    /// A file of the room's shared folder (`path` in it), or one a message came with (`path` whole), as its bytes.
    func roomFile(_ path: String, in room: String) async throws -> Data {
        let query = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) ?? ""
        return try await call("GET", "/rooms/\(DaemonClient.segment(room))/files/content?path=\(query)", timeout: 120)
    }

    /// A room's file's first `limit` bytes (`Range`, lead bede7bb0): a Markdown file of a room on another node shown
    /// (review #1800); the whole size as the service says. A service that sends it whole is read no further either.
    func roomFileStart(_ path: String, in room: String, limit: Int) async throws -> (data: Data, size: Int64?) {
        let query = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#"))) ?? ""
        return try await start(of: "/rooms/\(DaemonClient.segment(room))/files/content?path=\(query)", limit: limit)
    }

    func markRead(_ seq: Int, in room: String) async throws {
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/read", body: try JSONSerialization.data(withJSONObject: ["seq": seq]), timeout: 10)
    }
}


/// One thing on a room's stage (user #366-#368; daemon rooms/stage.ts): a member's browser tab (its live picture), a
/// member's terminal (its screen), a file of the shared folder; who put it up and when.
public struct StageItem: Decodable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Decodable, Sendable { case tab, terminal, file }
    public let id: String
    public let kind: Kind
    public let by: String
    public let at: Int64
    public let title: String
    public let handle: String?
    public let terminal: String?
    /// Paired peer node id when the staged terminal or tab belongs to a cross-node remote seat (`#6229`).
    public let nodeId: String?
    /// A tab's browser: a profile's own by its key; nil the shared one.
    public let browser: String?
    public let tab: String?
    public let url: String?
    /// A file's path under the shared folder.
    public let path: String?

    public init(id: String, kind: Kind, by: String, at: Int64 = 0, title: String, handle: String? = nil, terminal: String? = nil, nodeId: String? = nil, browser: String? = nil, tab: String? = nil, url: String? = nil, path: String? = nil) {
        self.id = id; self.kind = kind; self.by = by; self.at = at; self.title = title; self.handle = handle; self.terminal = terminal; self.nodeId = nodeId
        self.browser = browser; self.tab = tab; self.url = url; self.path = path
    }

    /// `@alpha 放上台`, `你放上台`.
    public var whoPut: String { by == Room.you ? "你放上台" : "@\(by) 放上台" }
}

/// A stage item read whole or left out, so one odd item never empties the list.
struct StageLenient: Decodable {
    let value: StageItem?
    init(from decoder: Decoder) throws { value = try? StageItem(from: decoder) }
}

public extension DaemonClient {
    /// Something put up on a room's stage by the user: a member's tab (`tab`: words of it, else the one it used last) or
    /// terminal, or a file of the shared folder (`path` under it).
    func stagePut(_ kind: StageItem.Kind, handle: String? = nil, tab: String? = nil, path: String? = nil, in room: String) async throws {
        var body: [String: Any] = ["kind": kind.rawValue]
        if let handle { body["handle"] = handle }
        if let tab { body["tab"] = tab }
        if let path { body["path"] = path }
        _ = try await call("POST", "/rooms/\(DaemonClient.segment(room))/stage", body: try JSONSerialization.data(withJSONObject: body), timeout: 10)
    }

    func stageRemove(_ id: String, in room: String) async throws {
        _ = try await call("DELETE", "/rooms/\(DaemonClient.segment(room))/stage/\(DaemonClient.segment(id))", timeout: 10)
    }

    /// A terminal on the stage, its screen as text.
    struct StageScreen: Decodable, Sendable, Equatable {
        public let rows: [String]
        public let cols: Int
        public let status: String
        public init(rows: [String], cols: Int, status: String) { self.rows = rows; self.cols = cols; self.status = status }
    }

    func stageScreen(_ id: String, in room: String) async throws -> StageScreen {
        try decode(StageScreen.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/stage/\(DaemonClient.segment(id))/screen", timeout: 10))
    }
}

/// A topic's messages as the panel shows them (user #1493): the one it hangs from, those said in it, and every answer
/// whose chain leads up to it (c answers b, b answers a: both a's), with what is said in a topic hanging from one of
/// them (the service gives those too, lead #1504) — not the rest of a page an older service gives.
/// A page of a topic (`GET /rooms/:id/messages?topic=n`).
public struct RoomTopicPage: Sendable, Equatable {
    public var messages: [RoomMessage]
    /// The conversation's first as the service says (lead #1832): the one it is closed, followed and posted in by.
    /// Nil from a service before it said so.
    public var root: Int?
    /// More was said after this page.
    public var later: Bool
    public init(messages: [RoomMessage], root: Int?, later: Bool = false) { self.messages = messages; self.root = root; self.later = later }

    /// The service's answer for topic `topic` (`head`: its first, known from before). One that names its first
    /// (lead #1832): as it is. One that does not: a service before 1.5.8 knows no `topic` and answers with the room's
    /// last page (user #675), so its own only.
    public static func read(_ data: Data, of topic: Int, head: Int?) throws -> RoomTopicPage {
        let page: Found
        do { page = try JSONDecoder().decode(Found.self, from: data) } catch { throw DaemonError.decoding(String(describing: error)) }
        guard let root = page.root else {
            return RoomTopicPage(messages: RoomThread.keep(page.messages, of: topic, head: head), root: nil, later: page.more?.after ?? false)
        }
        return RoomTopicPage(messages: page.messages, root: root, later: page.more?.after ?? false)
    }
    private struct Found: Decodable {
        struct More: Decodable { let after: Bool? }
        let root: Int?
        let messages: [RoomMessage]
        let more: More?
    }
}

public enum RoomThread {
    /// The topics with a task (a status) of their own in `room`, and whether, of `heads` (a topic open and its first),
    /// they are not those `before` had (review #1863: a reply's status taken away makes it the chain's again — its last
    /// message the same, the topic is read again all the same). Nothing before: not moved.
    public static func owned(_ room: Room, heads: Set<Int>, before: Set<Int>?) -> (owned: Set<Int>, moved: Bool) {
        let owned = Set(room.tasks.compactMap(\.topic))
        return (owned, before.map { $0.intersection(heads) != owned.intersection(heads) } ?? false)
    }

    public static func keep(_ messages: [RoomMessage], of topic: Int, head known: Int? = nil) -> [RoomMessage] {
        let bySeq = Dictionary(messages.map { ($0.seq, $0) }, uniquingKeysWith: { first, _ in first })
        func leads(_ m: RoomMessage, to roots: Set<Int>) -> Bool {
            var at: RoomMessage? = m
            var been: Set<Int> = []
            while let x = at, been.insert(x.seq).inserted {
                if roots.contains(x.seq) || x.topic.map(roots.contains) == true || x.thread.map(roots.contains) == true { return true }
                guard let up = x.topic ?? x.thread ?? x.replyTo else { return false }
                if roots.contains(up) { return true }
                at = bySeq[up]
            }
            return false
        }
        // Its first as known before, else as this page says (one of its last 500 may not hold the one opened).
        return messages.filter { leads($0, to: [topic, known ?? head(messages, of: topic)]) }
    }

    /// The conversation's own first message (lead #1681): the service gives it first, and the one opened says it is
    /// its chain's (`thread`) or is said in its topic (review #1716); else the one opened (an older service's page begins anywhere, and knows no chains).
    /// What is written of the conversation — read, followed, closed, a status — is written of it (review #1687).
    public static func head(_ messages: [RoomMessage], of opened: Int) -> Int {
        guard let first = messages.first?.seq, first != opened,
              let m = messages.first(where: { $0.seq == opened }), (m.topic ?? m.thread) == first else { return opened }
        return first
    }
}
