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

    private enum CodingKeys: String, CodingKey { case agent, name, cwd, model, profile, color, mode, node }

    public init(agent: String, name: String, cwd: String, model: String? = nil, profile: String? = nil, color: ProfileColor? = nil, mode: String? = nil, node: String? = nil) {
        self.agent = agent
        self.name = name
        self.cwd = cwd
        self.model = model
        self.profile = profile
        self.color = color
        self.mode = mode
        self.node = node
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
    }
}

public struct RoomSeat: Decodable, Sendable, Hashable, Identifiable {
    /// The user's own seat, in every room.
    public static let you = "you"
    /// Everyone in the room; only the user may write it.
    public static let all = "all"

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

    /// What the user has to do for a seat without the Kit.
    public static let noKitSays = "这个会话在 Chat Room 上线之前就已开着，身上没有 Chatroom Kit：它不能在房间里发言，也不会被消息唤醒。请将它恢复一次（记录不丢）。"

    private enum CodingKeys: String, CodingKey { case handle, kind, terminal, face, joinedAt, addedBy, canAdd, byAgent, left, state, card, kit, muted, mutedBy, avatar, rewound, from }

    public init(handle: String, isUser: Bool = false, terminal: String? = nil, face: RoomFace? = nil, joinedAt: Int64 = 0, addedBy: String = RoomSeat.you,
                canAdd: Bool = false, byAgent: Bool = false, left: Int64? = nil, state: SeatState? = nil, card: SeatCard? = nil, kit: Bool? = nil, muted: Bool = false, mutedBy: String? = nil, avatar: RoomAvatar? = nil,
                rewound: Rewound? = nil, from: String? = nil) {
        self.from = from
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

    private enum CodingKeys: String, CodingKey { case seq, from, to, replyTo, text, at, files, task, expects, deleted, aside, rewound }

    public init(seq: Int, from: String, to: [String] = [], replyTo: Int? = nil, text: String, at: Int64 = 0, files: [String] = [], task: Int? = nil, expects: String? = nil, deleted: Bool = false, aside: Bool = false, rewound: Bool = false) {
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
    }

    /// Who may be taken back by recalling it (the Mac's rule): its sender if a member, or the members it was for.
    public var recallable: Bool { !deleted && (from != RoomSeat.you || to.contains { $0 != RoomSeat.you }) }

    /// Folded in the timeline (user #280): more than `lines` lines, or more characters than that many wide lines hold.
    public static func isLong(_ text: String, lines: Int = 12) -> Bool {
        var n = 1
        for c in text where c == "\n" { n += 1; if n > lines { return true } }
        return text.count > lines * 60
    }

    /// A task's label (2026-11-24): `T3 登录接口`, the title cut to what fits beside a name.
    public static func taskWord(_ n: Int, _ title: String?) -> String {
        guard let title, !title.isEmpty else { return "T\(n)" }
        return "T\(n) " + (title.count > 20 ? String(title.prefix(19)) + "…" : title)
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

    public var id: Int { n }
    public var name: String { "T\(n)" }

    private enum CodingKeys: String, CodingKey { case n, title, detail, state, owner, by, createdAt, updatedAt, after, note }

    public init(n: Int, title: String, detail: String? = nil, state: RoomTaskState = .todo, owner: String? = nil, by: String = RoomSeat.you,
                createdAt: Int64 = 0, updatedAt: Int64 = 0, after: [Int] = [], note: String? = nil) {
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

public struct RoomInfo: Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let topic: String
    public let paused: Bool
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

    private enum CodingKeys: String, CodingKey { case id, name, topic, paused, createdAt, lastSeq, readSeq, rounds, roundsLimit, desk, endsAt }

    public init(id: String, name: String, topic: String = "", paused: Bool = false, createdAt: Int64 = 0, lastSeq: Int = 0, readSeq: Int = 0, rounds: Int? = nil, roundsLimit: Int = 6, desk: Bool = false, endsAt: Int64? = nil) {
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
        createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        lastSeq = (try? c.decode(Int.self, forKey: .lastSeq)) ?? 0
        readSeq = (try? c.decode(Int.self, forKey: .readSeq)) ?? 0
        rounds = (try? c.decodeIfPresent(Int.self, forKey: .rounds)).flatMap { $0 }
        endsAt = RoomLifetime.decode(c, .endsAt)
        roundsLimit = (try? c.decode(Int.self, forKey: .roundsLimit)) ?? 6
        desk = (try? c.decode(Bool.self, forKey: .desk)) ?? false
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

    private enum CodingKeys: String, CodingKey { case room, seats, messages, receipts, problems, notes, tasks, folder, claims, taskStats, reads }

    public init(room: RoomInfo, seats: [RoomSeat], messages: [RoomMessage] = [], receipts: [Int: [String: RoomReceipt]] = [:], problems: [String] = [], notes: RoomNotes? = nil,
                tasks: [RoomTask] = [], folder: String = "", claims: [RoomClaim] = [], taskStats: [Int: RoomStats] = [:], reads: [Int: [String]] = [:]) {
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
    public let createdAt: Int64
    /// Seats taken, the user's among them.
    public let members: Int
    public let faces: [Sitter]
    public let last: Last?
    /// Messages after what the user has seen; `forYou`: one of them names the user.
    public let unread: Int
    public let forYou: Bool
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

    private enum CodingKeys: String, CodingKey { case id, name, topic, paused, createdAt, members, faces, last, unread, forYou, rounds, tasks, attention, desk, endsAt, pinnedAt }

    public init(id: String, name: String, topic: String = "", paused: Bool = false, createdAt: Int64 = 0, members: Int = 1, faces: [Sitter] = [], last: Last? = nil, unread: Int = 0, forYou: Bool = false, rounds: Int? = nil,
                tasks: RoomTaskCounts = RoomTaskCounts(), attention: Int = 0, desk: Bool = false, endsAt: Int64? = nil, pinnedAt: Int64? = nil) {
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
        createdAt = (try? c.decode(Int64.self, forKey: .createdAt)) ?? 0
        members = (try? c.decode(Int.self, forKey: .members)) ?? 1
        faces = (try? c.decode([Sitter].self, forKey: .faces)) ?? []
        last = (try? c.decodeIfPresent(Last.self, forKey: .last)).flatMap { $0 }
        unread = (try? c.decode(Int.self, forKey: .unread)) ?? 0
        forYou = (try? c.decode(Bool.self, forKey: .forYou)) ?? false
        rounds = (try? c.decodeIfPresent(Int.self, forKey: .rounds)).flatMap { $0 }
        endsAt = RoomLifetime.decode(c, .endsAt)
        pinnedAt = RoomLifetime.decode(c, .pinnedAt)
        tasks = (try? c.decode(RoomTaskCounts.self, forKey: .tasks)) ?? RoomTaskCounts()
        attention = (try? c.decode(Int.self, forKey: .attention)) ?? 0
        desk = (try? c.decode(Bool.self, forKey: .desk)) ?? false
    }

    /// The list's second line: who said the last thing and what; the topic before anything was said.
    public var lastLine: String {
        guard let last else { return topic.isEmpty ? "还没有消息" : topic }
        let text = last.text.replacingOccurrences(of: "\n", with: " ")
        return "\(last.from == RoomSeat.you ? "You" : last.from): \(text)"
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
    /// `Sent`, `Queued`, `Delivered`, `Ended` — or the seat's own state where that says why (`Reconnecting`, `Signed Out`).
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

    /// `task`: only the messages about that task of the list (its label tapped); nil: all of them.
    public static func rows(_ messages: [RoomMessage], task: Int? = nil, calendar: Calendar = .current) -> [RoomRow] {
        var rows: [RoomRow] = []
        var before: RoomMessage?
        for m in messages where task == nil || m.task == task {
            let newDay = before.map { !calendar.isDate($0.date, inSameDayAs: m.date) } ?? true
            let continues = !newDay && m.replyTo == nil && before?.from == m.from && before?.task == m.task && m.date.timeIntervalSince(before?.date ?? m.date) < gap
            rows.append(RoomRow(message: m, continues: continues, newDay: newDay, quoted: m.replyTo.flatMap { n in messages.first { $0.seq == n } }))
            before = m
        }
        return rows
    }

    /// A quoted message in one line: no code marks, no `@names`.
    public static func quote(_ text: String) -> String {
        let plain = RoomText.pieces(text, handles: nil).compactMap { piece -> String? in
            switch piece {
            case .text(let s), .code(let s): return s
            case .mention: return nil
            }
        }.joined()
        return plain.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces)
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
    public static func pieces(_ text: String, handles: Set<String>?) -> [Piece] {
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
            if c == "@", before.map({ !wordly($0) && $0 != "@" && $0 != "." && $0 != "-" }) ?? true, i + 1 < chars.count, chars[i + 1].isLetter || chars[i + 1].isNumber {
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
        let left = Double(endsAt) / 1000 - now.timeIntervalSince1970
        guard left >= 60 else { return "即将解散" }
        if left < 3600 { return "\(Int((left / 60).rounded(.up))) 分钟后解散" }
        if left < 86_400 { return "\(Int((left / 3600).rounded(.up))) 小时后解散" }
        return "\(Int((left / 86_400).rounded(.up))) 天后解散"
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
