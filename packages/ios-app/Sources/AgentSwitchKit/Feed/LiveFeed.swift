import AgentSwitchLive
import Foundation

/// What the phone reads of `GET /live` (assistant-v0 §4; user #418): the rooms with something going on, and the room each
/// terminal sits in as a member. The terminals themselves come from the terminals' list as before. What is of another
/// node is left out: the phone opens this Mac's rooms and terminals only.
public struct LiveFeed: Decodable, Sendable, Equatable {
    public struct Seat: Decodable, Sendable, Equatable {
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
            roomName = (try? c.decodeIfPresent(String.self, forKey: .roomName)) ?? ""
            handle = try c.decode(String.self, forKey: .handle)
            face = (try? c.decodeIfPresent(RoomFace.self, forKey: .face)).flatMap { $0 }
            avatar = (try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)).flatMap { $0 }
        }
    }

    public struct Room: Decodable, Sendable, Equatable, Identifiable {
        public struct Member: Decodable, Sendable, Equatable {
            public let handle: String
            public let face: RoomFace?
            public let avatar: RoomAvatar?
            public init(handle: String, face: RoomFace? = nil, avatar: RoomAvatar? = nil) { self.handle = handle; self.face = face; self.avatar = avatar }
            private enum CodingKeys: String, CodingKey { case handle, face, avatar }
            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                handle = try c.decode(String.self, forKey: .handle)
                face = (try? c.decodeIfPresent(RoomFace.self, forKey: .face)).flatMap { $0 }
                avatar = (try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)).flatMap { $0 }
            }
        }

        public struct Last: Decodable, Sendable, Equatable {
            public let seq: Int
            public let from: String
            public let text: String
            public let at: Date
            /// An answer to what the user said, or naming the user.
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
                text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
                at = Date(timeIntervalSince1970: ((try? c.decodeIfPresent(Double.self, forKey: .at)) ?? 0) / 1000)
                toYou = (try? c.decodeIfPresent(Bool.self, forKey: .toYou)) ?? false
                face = (try? c.decodeIfPresent(RoomFace.self, forKey: .face)).flatMap { $0 }
                avatar = (try? c.decodeIfPresent(RoomAvatar.self, forKey: .avatar)).flatMap { $0 }
            }
        }

        public let id: String
        public let name: String
        public let unread: Int
        public let forYou: Bool
        public let questions: Int
        public let working: Int
        public let last: Last?
        public let faces: [Member]

        public init(id: String, name: String, unread: Int = 0, forYou: Bool = false, questions: Int = 0, working: Int = 0, last: Last? = nil, faces: [Member] = []) {
            self.id = id; self.name = name; self.unread = unread; self.forYou = forYou; self.questions = questions; self.working = working
            self.last = last; self.faces = faces
        }

        private enum CodingKeys: String, CodingKey { case id, name, unread, forYou, questions, working, last, faces }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
            unread = (try? c.decodeIfPresent(Int.self, forKey: .unread)) ?? 0
            forYou = (try? c.decodeIfPresent(Bool.self, forKey: .forYou)) ?? false
            questions = (try? c.decodeIfPresent(Int.self, forKey: .questions)) ?? 0
            working = (try? c.decodeIfPresent(Int.self, forKey: .working)) ?? 0
            last = (try? c.decodeIfPresent(Last.self, forKey: .last)).flatMap { $0 }
            faces = (try? c.decodeIfPresent([Member].self, forKey: .faces)) ?? []
        }

        /// How long a message for the user keeps its room on the island once nothing else does (the Mac's).
        public static let forYouFor: TimeInterval = 30 * 60

        /// On the island: a question for the user, members at work, something unread, or a message for the user lately.
        public func onIsland(now: Date) -> Bool {
            questions > 0 || working > 0 || unread > 0 || (forYou && now.timeIntervalSince(last?.at ?? .distantPast) < Self.forYouFor)
        }
    }

    /// This Mac's rooms, the ones waiting on the user first (the service's order).
    public let rooms: [Room]
    /// Terminal id → the room it sits in.
    public let seats: [String: Seat]
    /// The service's clock when it answered.
    public let now: Date

    public init(rooms: [Room], seats: [String: Seat] = [:], now: Date) {
        self.rooms = rooms
        self.seats = seats
        self.now = now
    }

    private struct Line: Decodable {
        let id: String
        let kind: String?
        let seat: Seat?
        let own: Bool
        private enum CodingKeys: String, CodingKey { case id, kind, seat, node }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            kind = try? c.decodeIfPresent(String.self, forKey: .kind)
            seat = (try? c.decodeIfPresent(Seat.self, forKey: .seat)).flatMap { $0 }
            own = !c.contains(.node) || ((try? c.decodeNil(forKey: .node)) ?? false)
        }
    }

    /// A room as it is sent, with the node it is of.
    private struct Sent: Decodable {
        let room: Room?
        let own: Bool
        private enum CodingKeys: String, CodingKey { case node }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            own = !c.contains(.node) || ((try? c.decodeNil(forKey: .node)) ?? false)
            room = try? Room(from: decoder)
        }
    }

    private enum CodingKeys: String, CodingKey { case rows, rooms, now }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let lines = (try? c.decodeIfPresent([Line].self, forKey: .rows)) ?? []
        var seats: [String: Seat] = [:]
        for line in lines where line.own && (line.kind ?? "terminal") == "terminal" { if let seat = line.seat { seats[line.id] = seat } }
        self.seats = seats
        rooms = ((try? c.decodeIfPresent([Sent].self, forKey: .rooms)) ?? []).filter(\.own).compactMap(\.room)
        now = ((try? c.decodeIfPresent(Double.self, forKey: .now)) ?? nil).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
    }

    /// The rooms the island lists now.
    public func islandRooms(now: Date) -> [Room] { rooms.filter { $0.onIsland(now: now) } }
}

/// A room's new message for the user, picked out of each `GET /live` (the Mac's `LivePresenter`, user #340): the last
/// message of a room, newer than the one seen before, addressed to the user, and not in the room on screen. What is
/// there when the phone first reads the service is taken as seen, unless it came within the last few seconds.
public struct LiveMessages: Sendable {
    /// How long the message is shown by itself.
    public static let shown: TimeInterval = 6
    /// A message first seen this long after it was said (the app just started) is not shown.
    public static let fresh: TimeInterval = 10

    private var seen: [String: Int] = [:]
    private var started = false

    public init() {}

    /// The room whose new message for the user is to be shown, if any. `watching`: the room on screen.
    public mutating func receive(_ feed: LiveFeed, watching: String?) -> LiveFeed.Room? {
        var said: LiveFeed.Room?
        for room in feed.rooms {
            guard let last = room.last else { continue }
            let was = seen[room.id]
            seen[room.id] = last.seq
            guard started, said == nil, last.toYou, last.seq > (was ?? 0), room.id != watching else { continue }
            if was != nil || feed.now.timeIntervalSince(last.at) < Self.fresh { said = room }
        }
        started = true
        return said
    }
}

extension AgentSwitchAPI {
    /// `GET /live`: the rooms with something going on, and each terminal's room. A service without it says 404.
    public func live() async throws -> LiveFeed {
        try await get(["live"])
    }
}
