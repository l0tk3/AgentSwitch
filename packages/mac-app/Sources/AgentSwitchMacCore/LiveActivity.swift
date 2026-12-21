import Foundation

/// The Mac's Live Activity (assistant-v0 §4, docs/design/implemented/mac-live.html): `GET /live` as the daemon sends it —
/// the terminals at work and the ones waiting for you, the waiting first, and the turns that ended in the last
/// minute. The daemon builds the titles and steps by the phone's rules; the Mac only draws them. Rows and results of
/// any other kind (a service that still lists the old dispatch's tasks, a node that does) are left out as they are read.
public struct LiveSnapshot: Decodable, Equatable, Sendable {
    /// The one kind of row read: a terminal's.
    static let terminal = "terminal"

    /// A row or a result as it is sent: read only when it is a terminal's.
    private struct Sent<Value: Decodable>: Decodable {
        let value: Value?
        private enum CodingKeys: String, CodingKey { case kind }

        init(from decoder: Decoder) throws {
            let kind = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
            value = kind == LiveSnapshot.terminal ? try Value(from: decoder) : nil
        }
    }

    /// Another node a row or a result is of (docs/mesh-v0.md §5.2 跨节点的提醒): this Mac's service lists what waits
    /// for you on the nodes it uses, and what ended there, beside its own. Absent: this Mac's.
    public struct Node: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    /// What a row waits for, in a form the card can answer.
    public enum Ask: Equatable, Sendable {
        /// Allow or deny a terminal's permission request. `target`: the command, file or page; `place`: the folder
        /// it works in.
        case decide(id: String, tool: String, target: String, place: String)
        /// A question the agent asks (AskUserQuestion, Codex's own): its words and choices, answered in its terminal,
        /// never by Allow or Deny (user #3917: a question put up an empty 同意/拒绝 card). Also any ask not plainly a
        /// permission: of a kind not known, or a permission with no tool or one that is a question's.
        case question(id: String, text: String, options: [String])

        public var id: String {
            switch self {
            case .decide(let id, _, _, _), .question(let id, _, _): return id
            }
        }

        /// What a question card says it asks: its words, else what the row says it waits for, else that it asks.
        public static func questionLine(_ text: String, step: String) -> String {
            !text.isEmpty ? text : !step.isEmpty ? step : "它在问你问题"
        }

        /// The tool by which an agent asks the user, which a permission from a service may carry when it could not read
        /// the question (Claude Code's).
        static let askTool = "AskUserQuestion"
    }

    public struct Row: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        public let title: String
        public let step: String
        /// The model at work (as people say it); a terminal's agent.
        public let model: String?
        /// A terminal's agent id (its pixel mark).
        public let agent: String?
        /// For the clock: when the terminal's turn started, when it asked.
        public let startedAt: Date
        public let needsYou: Bool
        public let ask: Ask?
        /// What it is doing in one word (`Run`, `Edit`, `Allow?`), for the capsule; nil from a service that does not say.
        public let doing: String?
        /// The node it is on; nil: this Mac.
        public let node: Node?
        /// The room it sits in, as a member (user #338); nil: none.
        public let seat: Seat?
        /// The room whose message set this turn going (lead #2241): the room's line tells of it, and the island shows no
        /// row of its own for it unless it waits for you (user #2235, #2240). nil: you said it in the terminal, or not known.
        public let forRoom: String?
        /// The row among every node's: ids are each node's own (two nodes both have a terminal `s5`).
        public var key: String { LiveSnapshot.key(id, on: node) }

        public init(id: String, title: String, step: String, model: String? = nil, agent: String? = nil,
                    startedAt: Date, needsYou: Bool = false, ask: Ask? = nil, doing: String? = nil, node: Node? = nil, seat: Seat? = nil,
                    forRoom: String? = nil) {
            self.id = id
            self.seat = seat
            self.forRoom = forRoom
            self.node = node
            self.title = title
            self.step = step
            self.doing = doing
            self.model = model
            self.agent = agent
            self.startedAt = startedAt
            self.needsYou = needsYou
            self.ask = ask
        }

        private enum CodingKeys: String, CodingKey { case id, title, step, model, agent, startedAt, needsYou, ask, doing, node, seat, forRoom }
        private enum AskKeys: String, CodingKey { case kind, id, tool, target, `where`, text, options }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            node = try? c.decodeIfPresent(Node.self, forKey: .node)
            seat = try? c.decodeIfPresent(Seat.self, forKey: .seat)
            forRoom = (try? c.decodeIfPresent(String.self, forKey: .forRoom)).flatMap { $0.isEmpty ? nil : $0 }
            title = try c.decode(String.self, forKey: .title)
            step = try c.decodeIfPresent(String.self, forKey: .step) ?? ""
            doing = (try c.decodeIfPresent(String.self, forKey: .doing)).flatMap { $0.isEmpty ? nil : $0 }
            model = try c.decodeIfPresent(String.self, forKey: .model)
            agent = try c.decodeIfPresent(String.self, forKey: .agent)
            startedAt = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .startedAt) / 1000)
            needsYou = try c.decodeIfPresent(Bool.self, forKey: .needsYou) ?? false
            if c.contains(.ask), try !c.decodeNil(forKey: .ask) {
                let a = try c.nestedContainer(keyedBy: AskKeys.self, forKey: .ask)
                let askID = try a.decode(String.self, forKey: .id)
                // A permission only as such: its kind says so, or it has none at all (a service before kinds); a kind
                // null, not a word or not known, no tool (blanks are none), or the question's tool is put to you in its
                // terminal, never as Allow or Deny (review #3922, #3934).
                let kind: String? = a.contains(.kind) ? (try? a.decode(String.self, forKey: .kind)) : "permission"
                let tool = (try? a.decodeIfPresent(String.self, forKey: .tool)) ?? ""
                let bare = tool.trimmingCharacters(in: .whitespacesAndNewlines)
                if kind == "permission", !bare.isEmpty, bare != Ask.askTool {
                    ask = .decide(id: askID, tool: tool, target: (try? a.decodeIfPresent(String.self, forKey: .target)) ?? "",
                                  place: (try? a.decodeIfPresent(String.self, forKey: .where)) ?? "")
                } else {
                    ask = .question(id: askID, text: (try? a.decodeIfPresent(String.self, forKey: .text)) ?? "",
                                    options: (try? a.decodeIfPresent([String].self, forKey: .options)) ?? [])
                }
            } else {
                ask = nil
            }
        }
    }

    /// A terminal as a member of a room: the room, its name there, its face and avatar.
    public struct Seat: Decodable, Equatable, Sendable {
        public let room: String
        public let roomName: String
        public let handle: String
        public let face: RoomFace?
        public let avatar: RoomAvatar?
        public init(room: String, roomName: String, handle: String, face: RoomFace? = nil, avatar: RoomAvatar? = nil) {
            self.room = room; self.roomName = roomName; self.handle = handle; self.face = face; self.avatar = avatar
        }
        private enum CodingKeys: String, CodingKey { case room, roomName, handle, face, avatar }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            room = try c.decode(String.self, forKey: .room)
            roomName = try c.decodeIfPresent(String.self, forKey: .roomName) ?? ""
            handle = try c.decode(String.self, forKey: .handle)
            face = try? c.decodeIfPresent(RoomFace.self, forKey: .face)
            avatar = try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)
        }
    }

    /// A room with something going on (user #338): what came last and from whom, what the user has not read, who is at
    /// work, the questions waiting for the user's answer.
    public struct RoomLine: Decodable, Equatable, Sendable, Identifiable {
        public struct Member: Decodable, Equatable, Sendable {
            public let handle: String
            public let face: RoomFace?
            public let avatar: RoomAvatar?
            public let working: Bool
            public init(handle: String, face: RoomFace? = nil, avatar: RoomAvatar? = nil, working: Bool = false) {
                self.handle = handle; self.face = face; self.avatar = avatar; self.working = working
            }
            private enum CodingKeys: String, CodingKey { case handle, face, avatar, working }
            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                handle = try c.decode(String.self, forKey: .handle)
                face = try? c.decodeIfPresent(RoomFace.self, forKey: .face)
                avatar = try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)
                working = (try? c.decodeIfPresent(Bool.self, forKey: .working)) ?? false
            }
        }

        public struct Last: Decodable, Equatable, Sendable {
            public let seq: Int
            public let from: String
            public let text: String
            public let at: Date
            /// Addressed to the user: an answer to what the user said, or naming the user.
            public let toYou: Bool
            public let face: RoomFace?
            public let avatar: RoomAvatar?
            public init(seq: Int, from: String, text: String, at: Date, toYou: Bool = false, face: RoomFace? = nil, avatar: RoomAvatar? = nil) {
                self.seq = seq; self.from = from; self.text = text; self.at = at; self.toYou = toYou; self.face = face; self.avatar = avatar
            }
            private enum CodingKeys: String, CodingKey { case seq, from, text, at, toYou, face, avatar }
            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                seq = try c.decode(Int.self, forKey: .seq)
                from = try c.decode(String.self, forKey: .from)
                text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
                at = Date(timeIntervalSince1970: (try c.decodeIfPresent(Double.self, forKey: .at) ?? 0) / 1000)
                toYou = (try? c.decodeIfPresent(Bool.self, forKey: .toYou)) ?? false
                face = try? c.decodeIfPresent(RoomFace.self, forKey: .face)
                avatar = try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)
            }
        }

        public let id: String
        public let name: String
        public let unread: Int
        public let forYou: Bool
        public let questions: Int
        public let working: Int
        public let last: Last?
        /// The latest message for the user not read yet, when it is not `last` (lead #2257): one for you that another
        /// came after between two looks is still told (review #2253). Always for you; its face from `faces`.
        public let mention: Last?
        public let faces: [Member]
        public let node: Node?
        public var key: String { LiveSnapshot.key(id, on: node) }

        public init(id: String, name: String, unread: Int = 0, forYou: Bool = false, questions: Int = 0, working: Int = 0, last: Last? = nil,
                    mention: Last? = nil, faces: [Member] = [], node: Node? = nil) {
            self.id = id; self.name = name; self.unread = unread; self.forYou = forYou; self.questions = questions; self.working = working
            self.last = last; self.mention = mention; self.faces = faces; self.node = node
        }

        /// The latest message for the user it tells of: `mention`, or `last` when that is for the user.
        public var forYouLast: Last? {
            [mention, last?.toYou == true ? last : nil].compactMap { $0 }.max { $0.seq < $1.seq }
        }

        /// The same room showing this message.
        public func showing(_ message: Last?) -> RoomLine {
            .init(id: id, name: name, unread: unread, forYou: forYou, questions: questions, working: working, last: message, mention: mention, faces: faces, node: node)
        }
        private enum CodingKeys: String, CodingKey { case id, name, unread, forYou, questions, working, last, mention, faces, node }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
            unread = (try? c.decodeIfPresent(Int.self, forKey: .unread)) ?? 0
            forYou = (try? c.decodeIfPresent(Bool.self, forKey: .forYou)) ?? false
            questions = (try? c.decodeIfPresent(Int.self, forKey: .questions)) ?? 0
            working = (try? c.decodeIfPresent(Int.self, forKey: .working)) ?? 0
            last = try? c.decodeIfPresent(Last.self, forKey: .last)
            let faces = (try? c.decodeIfPresent([Member].self, forKey: .faces)) ?? []
            self.faces = faces
            mention = (try? c.decodeIfPresent(Last.self, forKey: .mention)).flatMap { $0 }.map { m in
                let member = faces.first { $0.handle == m.from }
                return Last(seq: m.seq, from: m.from, text: m.text, at: m.at, toYou: true, face: m.face ?? member?.face, avatar: m.avatar ?? member?.avatar)
            }
            node = try? c.decodeIfPresent(Node.self, forKey: .node)
        }

        /// How long a message for the user keeps its room on the island once nothing else does.
        public static let forYouFor: TimeInterval = 30 * 60

        /// Something on it is the user's: a question to answer, members at work, or a message for the user lately.
        public func asksForIsland(now: Date) -> Bool {
            questions > 0 || working > 0 || (forYou && now.timeIntervalSince(last?.at ?? .distantPast) < Self.forYouFor)
        }
    }

    /// A result in the last minute: a terminal's turn (assistant-v0 §4 "结果要提示"), and what it came to.
    public struct End: Decodable, Equatable, Sendable, Identifiable {
        /// The terminal's id.
        public let id: String
        public let title: String
        public let line: String
        public let ok: Bool
        public let at: Date
        /// The node it ended on; nil: this Mac.
        public let node: Node?
        /// A turn a room's message set going that failed (lead #2241): shown, but it does not drop the card nor sound
        /// (user #2235: only what you said in a terminal tells you of its end).
        public let byRoom: Bool
        /// One result: a terminal has one per turn.
        public var key: String { LiveSnapshot.key("\(LiveSnapshot.terminal):\(id):\(Int(at.timeIntervalSince1970 * 1000))", on: node) }
        /// What ended, among every node's (`LiveSnapshot.key`): what a window says it is showing is named the same way.
        public var itemKey: String { LiveSnapshot.key(id, on: node) }

        public init(id: String, title: String, line: String, ok: Bool, at: Date, node: Node? = nil, byRoom: Bool = false) {
            self.node = node
            self.byRoom = byRoom
            self.id = id
            self.title = title
            self.line = line
            self.ok = ok
            self.at = at
        }

        private enum CodingKeys: String, CodingKey { case id, title, line, ok, at, node, byRoom }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            node = try? c.decodeIfPresent(Node.self, forKey: .node)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decode(String.self, forKey: .title)
            line = try c.decodeIfPresent(String.self, forKey: .line) ?? ""
            ok = try c.decode(Bool.self, forKey: .ok)
            at = Date(timeIntervalSince1970: try c.decode(Double.self, forKey: .at) / 1000)
            byRoom = (try? c.decodeIfPresent(Bool.self, forKey: .byRoom)) ?? false
        }
    }

    /// A terminal's id among every node's: its own on this Mac, `<node>/<id>` on another.
    public static func key(_ id: String, on node: Node?) -> String { node.map { "\($0.id)/\(id)" } ?? id }
    public static func key(_ id: String, on node: String?) -> String { node.map { "\($0)/\(id)" } ?? id }

    /// Ordered: the waiting first, then the newest. The card shows the first `cardRows`.
    public private(set) var rows: [Row]
    public private(set) var running: Int
    public let waiting: Int
    /// The latest first.
    public let ended: [End]
    /// Terminals not exited, idle or not (the Mac stays awake while one is open); 0 from a service that does not say.
    public let open: Int
    /// The daemon's clock when it answered.
    public let now: Date
    /// The page a terminal last had opened in its profile's own browser for a person to act on — a sign-in (docs/
    /// profiles-v0.md §5.3): that browser's window is brought to the front once. nil: none yet.
    public var shown: Shown?
    /// Rooms with something going on, the ones waiting on the user first (user #338); none from an older service.
    public let rooms: [RoomLine]

    public struct Shown: Decodable, Equatable, Sendable {
        /// The browser's key (`claude-code.abc123def0`).
        public let browser: String
        public let tab: String
        /// When, ms.
        public let at: Double

        public init(browser: String, tab: String, at: Double) {
            self.browser = browser
            self.tab = tab
            self.at = at
        }

        /// It was asked for just now (within `window` of the service's clock) and is not the one already acted on.
        public func fresh(after last: Double?, now: Date, window: TimeInterval = 20) -> Bool {
            at > (last ?? 0) && now.timeIntervalSince1970 * 1000 - at < window * 1000
        }
    }

    public static let cardRows = 3

    public init(rows: [Row], ended: [End] = [], open: Int = 0, now: Date, rooms: [RoomLine] = []) {
        self.rows = rows
        self.rooms = rooms
        waiting = rows.filter(\.needsYou).count
        running = rows.count - waiting
        self.ended = ended
        self.open = open
        self.now = now
    }

    private enum CodingKeys: String, CodingKey { case rows, running, waiting, ended, open, now, shown, rooms }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sent = try c.decodeIfPresent([Sent<Row>].self, forKey: .rows) ?? []
        rows = sent.compactMap(\.value)
        // The service's own counts, unless rows were left out: then what is left is counted.
        let whole = rows.count == sent.count
        running = (whole ? try c.decodeIfPresent(Int.self, forKey: .running) : nil) ?? rows.filter { !$0.needsYou }.count
        waiting = (whole ? try c.decodeIfPresent(Int.self, forKey: .waiting) : nil) ?? rows.filter(\.needsYou).count
        ended = (try c.decodeIfPresent([Sent<End>].self, forKey: .ended) ?? []).compactMap(\.value)
        open = try c.decodeIfPresent(Int.self, forKey: .open) ?? 0
        now = try c.decodeIfPresent(Double.self, forKey: .now).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        shown = try? c.decodeIfPresent(Shown.self, forKey: .shown)
        rooms = (try? c.decodeIfPresent([RoomLine].self, forKey: .rooms)) ?? []
    }

    /// What the island shows (user #2235, #2240; lead #2241): a terminal a room's message set going is told of by the
    /// room's line ("2 位成员工作中"), not by a row of its own, unless it waits for you; `running` counts the rows left.
    /// The main window's counts and the Mac's staying awake go by every row.
    public var island: LiveSnapshot {
        let kept = rows.filter { $0.forRoom == nil || $0.needsYou }
        guard kept.count < rows.count else { return self }
        var s = self
        s.rows = kept
        s.running = kept.filter { !$0.needsYou }.count
        return s
    }

    /// The rooms the island lists now.
    public func islandRooms(now: Date) -> [RoomLine] { rooms.filter { $0.asksForIsland(now: now) || $0.unread > 0 } }
}

/// When the capsule shows, what it says, and when the card under it opens and closes by itself: a new request drops it
/// (and sounds) and it stays until every request is answered; a result (a terminal's turn) drops it
/// for a few seconds unless a request waits (a request is never covered), with a tone; a failure stays — the capsule red —
/// until it has been looked at (assistant-v0 §4 "失败留到你看过"). A click on the capsule opens or closes it, a click
/// elsewhere closes it. What waits or has ended when the app starts is taken as known, as the phone does; the terminal
/// on screen in the main window's Terminals page says nothing of its own turns (you saw them).
public struct LivePresenter: Equatable, Sendable {
    /// Who opened the card: a card the user opened stays open when its requests are answered.
    public enum Opener: Equatable, Sendable { case user, request, result, message }

    /// The tone for what just came: something needs you, a result, a failure.
    public enum Cue: Equatable, Sendable { case needsYou, done, failed, message }

    /// The app mark's look (busy, waiting, done, incomplete).
    public enum Look: Equatable, Sendable { case busy, waiting, done, incomplete }

    /// Right of the mark in the capsule: what the one terminal is doing in a word (amber when it waits for you;
    /// 2026-10-03, user: 电脑上这个实时活动的设计还是老的计时器设计，改成和手机上一样 — the phone's compact island since
    /// 2026-10-01; the clock stays on the card's rows), how many wait and run, or the result.
    public enum Trail: Equatable, Sendable {
        case word(String, waiting: Bool)
        case tally(waiting: Int, running: Int)
        case result(ok: Bool)
        /// Rooms only (user #338): a message for the user on show, or rooms with something going on; their unread.
        case chat(unread: Int)
    }

    /// How long a result stays on the card by itself.
    public static let resultShown: TimeInterval = 4
    /// How long a room's message for the user is shown by itself (user #340).
    public static let messageShown: TimeInterval = 6
    /// An end first seen later than this after it happened (the app just started) does not drop the card.
    public static let freshEnd: TimeInterval = 10

    public private(set) var snapshot: LiveSnapshot?
    public private(set) var opener: Opener?
    /// The result on show by itself, until `flashUntil`.
    public private(set) var flash: LiveSnapshot.End?
    private var flashUntil: Date?
    /// Failures not looked at yet, the newest first: no minute's window takes them away.
    public private(set) var unseenFailures: [LiveSnapshot.End] = []
    private var seenAsks: Set<String> = []
    private var seenEnds: Set<String> = []
    private var started = false
    /// The room's message for the user on show by itself, until `messageUntil` (user #340: 群里回复我就提示群组消息).
    public private(set) var message: LiveSnapshot.RoomLine?
    private var messageUntil: Date?
    /// The last message seen of each room (`RoomLine.key`).
    private var seenMessages: [String: Int] = [:]

    public init() {}

    public var isOpen: Bool { opener != nil }

    /// Something to show: work, a request, a result in the last minute, or a failure not looked at.
    public var visible: Bool {
        guard let s = snapshot else { return false }
        return !s.rows.isEmpty || !s.ended.isEmpty || !unseenFailures.isEmpty || message != nil || s.rooms.contains { $0.asksForIsland(now: s.now) }
    }

    /// The outcome the capsule and the card show: the result on show, else the latest failure not looked at (neither over
    /// a request), else the last end once no row is left (`LiveSnapshot.island`: with only a room's turns at work, as
    /// the phone's card, lead #2245).
    public var shownEnd: LiveSnapshot.End? {
        guard let s = snapshot else { return nil }
        if let flash, s.waiting == 0 { return flash }
        if s.waiting == 0, let failure = unseenFailures.first { return failure }
        return s.rows.isEmpty ? s.ended.first : nil
    }

    /// The results on the card: the one on show, then the other failures not looked at; the first few, and how many more.
    public var cardEnds: [LiveSnapshot.End] { Array(allEnds.prefix(LiveSnapshot.cardRows)) }
    public var moreEnds: Int { max(0, allEnds.count - LiveSnapshot.cardRows) }
    private var allEnds: [LiveSnapshot.End] {
        guard let first = shownEnd else { return [] }
        return [first] + unseenFailures.filter { $0.key != first.key }
    }

    public var look: Look {
        if let end = shownEnd { return end.ok ? .done : .incomplete }
        return (snapshot?.waiting ?? 0) > 0 ? .waiting : .busy
    }

    public var trail: Trail? {
        if let end = shownEnd { return .result(ok: end.ok) }
        if let s = snapshot, message != nil || s.rows.isEmpty {
            let rooms = s.islandRooms(now: s.now)
            if message != nil || !rooms.isEmpty { return .chat(unread: rooms.reduce(0) { $0 + $1.unread }) }
        }
        guard let s = snapshot, let first = s.rows.first else { return nil }
        return s.rows.count > 1 ? .tally(waiting: s.waiting, running: s.running)
            : .word(first.doing ?? (first.needsYou ? "Waiting" : "Busy"), waiting: first.needsYou)
    }

    /// The card's rows (the first few) and how many more there are.
    public var cardRows: [LiveSnapshot.Row] { Array((snapshot?.rows ?? []).prefix(LiveSnapshot.cardRows)) }
    public var moreRows: Int { max(0, (snapshot?.rows.count ?? 0) - LiveSnapshot.cardRows) }

    /// Something on the card spins (ui-v0 §7.4, 2026-10-03): the mark's block while the look is busy, the tally's
    /// spinner while something runs, a row's spinner while it works. A card of results, or of requests alone, is still
    /// but for its rows' clocks (`cardClocks`).
    public var cardSpins: Bool {
        guard shownEnd == nil else { return false }
        if look == .busy { return true }
        if let s = snapshot, s.rows.count > 1, s.running > 0 { return true }
        return cardRows.contains { !$0.needsYou }
    }

    /// Where the card's clocks count from (`0:42` on each row); none while it shows results.
    public var cardClocks: [Date] { shownEnd == nil ? cardRows.map(\.startedAt) : [] }

    /// A new answer from `GET /live` (nil: the service is not answering; everything goes), shown as the island shows it
    /// (`LiveSnapshot.island`). `watching`: the terminals on screen in the main window in use (one a pane), each named
    /// among every node's (`LiveSnapshot.key`): the window may be on another node. Returns the tone for what came
    /// (a request before a failure before a result). Four things drop the card and sound (user #2235, #2237, #2240): a
    /// terminal waiting for you, the end of a turn you set going in a terminal, a room's message naming you, a new
    /// reply in a topic you follow (`RoomLine.Last.toYou`); a room's turn that failed is shown and says nothing.
    @discardableResult
    public mutating func receive(_ sent: LiveSnapshot?, at now: Date, watching: Set<String> = [], watchingRooms: Set<String> = []) -> Cue? {
        let next = sent?.island
        snapshot = next
        guard let next else {
            opener = nil
            flash = nil
            flashUntil = nil
            message = nil
            messageUntil = nil
            return nil
        }
        // A room's new message for the user, not in the room on screen: shown by itself a few seconds.
        var said: LiveSnapshot.RoomLine?
        for room in next.rooms {
            guard let last = room.last else { continue }
            let was = seenMessages[room.key]
            seenMessages[room.key] = last.seq
            // The latest for you since the last look, though another came after it (`mention`).
            guard let mine = room.forYouLast else { continue }
            if started, mine.seq > (was ?? 0), was != nil || next.now.timeIntervalSince(mine.at) < Self.freshEnd, !watchingRooms.contains(room.key), said == nil {
                said = room.showing(mine)
            }
        }
        let asks = Set(next.rows.filter(\.needsYou).map(Self.askKey))
        let ends = next.ended.filter { !seenEnds.contains($0.key) }
        let fresh = asks.subtracting(seenAsks)
        seenAsks = asks
        seenEnds = Set(next.ended.map(\.key))
        let watched = { (end: LiveSnapshot.End) in watching.contains(end.itemKey) }
        // Looking at the terminal is looking at its failures.
        unseenFailures.removeAll(where: watched)
        guard started else {
            started = true
            return nil
        }
        if !fresh.isEmpty, opener != .user { opener = .request }
        if let said {
            message = said
            messageUntil = now.addingTimeInterval(Self.messageShown)
            if opener == nil || opener == .result || opener == .message, next.waiting == 0 { opener = .message }
        } else if let shown = message, let latest = next.rooms.first(where: { $0.key == shown.key }) {
            // The room's counts as they are now; the message on show stays the one for you that dropped it, whatever
            // came after it there (review #2253).
            message = latest.showing(shown.last)
        }
        let news = ends.filter { next.now.timeIntervalSince($0.at) < Self.freshEnd && !watched($0) && !$0.byRoom }
        for end in news.reversed() where !end.ok { unseenFailures.insert(end, at: 0) }
        if let end = news.first {
            flash = end
            flashUntil = now.addingTimeInterval(Self.resultShown)
            if opener == nil, next.waiting == 0 { opener = .result }
        }
        if next.waiting == 0, opener == .request { opener = nil }
        tick(now)
        if !fresh.isEmpty { return .needsYou }
        if news.contains(where: { !$0.ok }) { return .failed }
        if said != nil { return .message }
        return news.isEmpty ? nil : .done
    }

    /// Time passes: a result's few seconds end (and the card it opened closes).
    public mutating func tick(_ now: Date) {
        if let until = flashUntil, now >= until {
            flash = nil
            flashUntil = nil
            if opener == .result { opener = nil }
        }
        if let until = messageUntil, now >= until {
            message = nil
            messageUntil = nil
            if opener == .message { opener = nil }
        }
        if !visible { opener = nil }
    }

    /// A click on the capsule: closing the card is having seen its failures.
    public mutating func toggle() {
        if opener != nil {
            unseenFailures = []
            opener = nil
        } else if visible {
            opener = .user
        }
    }

    /// A click elsewhere, or the thing it pointed at opened. A card the user opened was looked at; one that dropped by
    /// itself may not have been (a click in another app closes it too).
    public mutating func close() {
        if opener == .user { unseenFailures = [] }
        opener = nil
        message = nil
        messageUntil = nil
    }

    /// The room of a message on show was opened.
    public mutating func openedRoom() {
        message = nil
        messageUntil = nil
        if opener == .message { opener = nil }
    }

    /// A result's terminal was opened: that failure has been seen.
    public mutating func opened(_ end: LiveSnapshot.End) {
        unseenFailures.removeAll { $0.itemKey == end.itemKey }
    }

    /// One request per key: its id, or the waiting terminal (a form on its screen has no request id).
    static func askKey(_ row: LiveSnapshot.Row) -> String { LiveSnapshot.key(row.ask?.id ?? "waiting:\(row.id)", on: row.node) }
}

/// How often the Mac reads `GET /live` (assistant-v0 §4 数据): every second while something is under way, waits or has
/// just ended — the capsule's timer and the marks follow it — and every three while nothing is: there is nothing to
/// keep up with, and what starts next shows three seconds later at most.
public enum LivePace {
    public static let busy: Duration = .seconds(1)
    public static let quiet: Duration = .seconds(3)

    public static func interval(after snapshot: LiveSnapshot?) -> Duration {
        guard let snapshot, !(snapshot.rows.isEmpty && snapshot.ended.isEmpty) else { return quiet }
        return busy
    }
}
