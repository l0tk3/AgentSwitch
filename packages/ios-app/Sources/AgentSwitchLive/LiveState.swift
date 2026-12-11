import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// What the Live Activity and the Dynamic Island show (assistant-v0 §4): one summary for all terminals, not one
/// activity each — at most three at work or waiting for you (terminal-v0 §1), the one that needs you first, how many
/// run and wait in all. Its own module with no dependencies, so the widget extension stays small; the app builds it
/// from the terminals (AgentSwitchKit's LiveSummary). ActivityKit keeps a state under 4 KB: every text is short.
public struct LiveState: Codable, Hashable, Sendable {
    public struct Row: Codable, Hashable, Sendable, Identifiable {
        public let id: String
        /// The terminal's name.
        public let title: String
        /// What it is using, or what it asks to run when it waits for you.
        public let step: String
        /// The terminal's agent.
        public let model: String?
        /// For the running clock (`Text(timerInterval:)` keeps counting while the app is suspended): since this turn
        /// began, or since it asked.
        public let startedAt: Date
        public let needsYou: Bool
        /// What it is doing now in one short word, for the compact island (`Run`, `Edit`, `Read`, `Search`, `Web`,
        /// `Agents`…; `Allow?` or `Answer` while it waits for you). Nil from an activity saved before 2026-10-01.
        public let doing: String?
        /// The room it sits in as a member, and its face there (user #418): the chat list shows it as `@handle`.
        public let seat: Seat?

        public init(id: String, title: String, step: String, model: String?, startedAt: Date, needsYou: Bool, doing: String? = nil, seat: Seat? = nil) {
            self.seat = seat
            self.id = id
            self.title = title
            self.step = step
            self.model = model
            self.startedAt = startedAt
            self.needsYou = needsYou
            self.doing = doing
        }

        /// Where a tap on it goes: the terminal.
        public var link: URL { LiveLink.terminal(id) }
    }

    /// A terminal as a room's member: the room, and the member's face.
    public struct Seat: Codable, Hashable, Sendable {
        public let room: String
        public let roomName: String
        public let face: Avatar
        public init(room: String, roomName: String, face: Avatar) { self.room = room; self.roomName = roomName; self.face = face }
    }

    /// A member's face small enough to ride in the state (no picture: ActivityKit keeps a state under 4 KB): the rooms'
    /// 5 × 5 face as 25 bits, row by row from the top left, and one of its ten colours; nil bits draw the handle's
    /// first letter on the colour.
    public struct Avatar: Codable, Hashable, Sendable {
        public let handle: String
        public let bits: Int?
        public let color: Int
        public init(handle: String, bits: Int?, color: Int) { self.handle = handle; self.bits = bits; self.color = color }

        /// Whether the cell at column `x`, row `y` is lit.
        public func lit(_ x: Int, _ y: Int) -> Bool { (bits ?? 0) >> (y * 5 + x) & 1 == 1 }

        /// The letter drawn where there is no face.
        public var initial: String { handle.first.map { String($0).uppercased() } ?? "?" }
    }

    /// A room with something going on (user #418: 聊天风格的群聊列表和群消息弹窗): what was said last and by whom, what is
    /// unread, who is at work, the questions waiting for the user's answer; its first faces for its picture.
    public struct Room: Codable, Hashable, Sendable, Identifiable {
        public struct Said: Codable, Hashable, Sendable {
            /// The handle; `you` for the user.
            public let from: String
            public let text: String
            public let at: Date
            public let face: Avatar?
            public init(from: String, text: String, at: Date, face: Avatar?) { self.from = from; self.text = text; self.at = at; self.face = face }

            public var byYou: Bool { from == "you" }
        }

        public let id: String
        public let name: String
        public let unread: Int
        /// An unread message names the user, or answers them.
        public let forYou: Bool
        public let questions: Int
        public let working: Int
        public let last: Said?
        public let faces: [Avatar]

        public init(id: String, name: String, unread: Int = 0, forYou: Bool = false, questions: Int = 0, working: Int = 0, last: Said? = nil, faces: [Avatar] = []) {
            self.id = id; self.name = name; self.unread = unread; self.forYou = forYou; self.questions = questions; self.working = working
            self.last = last; self.faces = faces
        }

        /// Where a tap on it goes: the room.
        public var link: URL { LiveLink.room(id) }
    }

    /// `message`: a room's new message for you on show by itself; `chat`: rooms only, nothing at work.
    public enum Phase: String, Sendable { case running, needsYou, chat, message }

    public let rows: [Row]
    /// Terminals at work.
    public let running: Int
    /// Terminals waiting for you.
    public let waiting: Int
    /// The look the app is kept in (docs/ui-v0.md §8): true draws the activity as a standard app's. It rides with the
    /// state because the widget extension reads none of the app's settings; nil (the pixel look) from an activity
    /// saved before 2026-10-04.
    public let classic: Bool?
    /// Rooms with something going on, the ones waiting on the user first, at most three (`roomList`); nil from an
    /// activity saved before 2026-12-11 and where there are none.
    public let rooms: [Room]?
    /// A room's new message for the user, shown by itself for a few seconds (user #340, #418): the island is asked to
    /// expand for it. Never while a terminal waits for you.
    public let message: Room?

    public init(rows: [Row], running: Int, waiting: Int, classic: Bool? = nil, rooms: [Room] = [], message: Room? = nil) {
        self.rows = rows
        self.running = running
        self.waiting = waiting
        self.classic = classic
        self.rooms = rooms.isEmpty ? nil : rooms
        self.message = message
    }

    /// The same state, drawn in the classic look or the pixel one.
    public func looking(classic: Bool) -> LiveState {
        LiveState(rows: rows, running: running, waiting: waiting, classic: classic ? true : nil, rooms: roomList, message: message)
    }

    public var roomList: [Room] { rooms ?? [] }
    /// Questions in the rooms waiting for the user's answer.
    public var questions: Int { roomList.reduce(0) { $0 + $1.questions } }
    public var unread: Int { roomList.reduce(0) { $0 + $1.unread } }
    /// The rooms are on it: the lists are drawn as a chat app's.
    public var chat: Bool { message != nil || !roomList.isEmpty }

    /// Whether it is drawn in the classic look.
    public var isClassic: Bool { classic == true }

    public var phase: Phase {
        if message != nil { return .message }
        if waiting > 0 || questions > 0 { return .needsYou }
        return rows.isEmpty && !roomList.isEmpty ? .chat : .running
    }
    /// The row the island expands to: the one waiting for you, else the newest.
    public var lead: Row? { rows.first }

    /// Who the compact island shows (user #418): the one with a message for you, else the member waiting or at work,
    /// else who spoke last in a room; nil draws the app's mark.
    public var face: Avatar? {
        if let said = message?.last, let face = said.face { return face }
        if let seat = lead?.seat { return seat.face }
        guard lead == nil else { return nil }
        return roomList.compactMap(\.last).filter { !$0.byYou }.max { $0.at < $1.at }?.face
    }

    /// Where a tap on the whole activity goes: the message's room, the lead terminal, else the first room.
    public var link: URL? { message?.link ?? lead?.link ?? roomList.first?.link }
}

/// The links the activity opens: a terminal in the app.
public enum LiveLink {
    public static let scheme = "agentswitch"

    public static func terminal(_ id: String) -> URL { link("terminal", id) }

    /// The terminal id of an `agentswitch://terminal/<id>` link, or nil for any other link (a pairing link, say).
    public static func terminalId(from url: URL) -> String? { id(in: url, host: "terminal") }

    private static func link(_ host: String, _ id: String) -> URL {
        URL(string: "\(scheme)://\(host)/\(id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id)")!
    }

    private static func id(in url: URL, host: String) -> String? {
        guard url.scheme == scheme, url.host == host else { return nil }
        let id = url.pathComponents.dropFirst().first.map { $0.removingPercentEncoding ?? $0 } ?? ""
        return id.isEmpty || id.count > 64 ? nil : id
    }
}

#if canImport(ActivityKit) && os(iOS)
/// The activity's fixed part: which Mac. The rest changes with every update (`LiveState`).
public struct AgentActivityAttributes: ActivityAttributes {
    public typealias ContentState = LiveState
    public let macName: String

    public init(macName: String) {
        self.macName = macName
    }
}
#endif
