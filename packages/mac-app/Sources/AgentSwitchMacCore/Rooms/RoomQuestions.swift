import Foundation

/// Where a question about a room's messages was asked: the node, which stay on it (come back to, it is another), and the
/// room. Carried by the question itself, so that its answer, come after the page went elsewhere, is not taken for the
/// room shown then (review #4597).
public struct RoomAt: Equatable, Sendable {
    public let node: String?
    public let round: Int
    public let room: String
    public init(node: String?, round: Int, room: String) { self.node = node; self.round = round; self.room = room }
}

/// One deletion, recall or clearing of a room at a time (review #4599): only what took the room lets it go.
public struct RoomLocks: Sendable {
    private struct Held { let key: Int; let goingBack: Bool }
    private var held: [String: Held] = [:]
    private var made = 0
    public init() {}

    /// The room taken: the key it is let go with; nil: something else has it. `goingBack`: its members are taken back.
    public mutating func take(_ room: String, goingBack: Bool = false) -> Int? {
        guard held[room] == nil else { return nil }
        made += 1
        held[room] = Held(key: made, goingBack: goingBack)
        return made
    }

    public mutating func release(_ room: String, _ key: Int) { if held[room]?.key == key { held[room] = nil } }
    /// The node changed: none of it is held here. The keys go on, so that one of before opens nothing taken since.
    public mutating func forget() { held = [:] }

    public func has(_ room: String?) -> Bool { room.map { held[$0] != nil } ?? false }
    public func goingBack(_ room: String?) -> Bool { room.flatMap { held[$0]?.goingBack } ?? false }
}

/// An answer asked for before a clearing, come after it, told of what is gone again (review #4597): what is read of a
/// room is held against how far it is known to be cleared when the answer lands, not when it was asked.
public extension RoomClearings {
    func left(_ topics: [FollowedTopic]) -> [FollowedTopic] { topics.filter { !RoomClear.gone($0.n, upTo($0.room)) } }
    func left(_ items: [RoomAttention]) -> [RoomAttention] { items.filter { !RoomClear.gone($0.seq, upTo($0.room)) } }
    func left(_ rooms: [RoomSummary]) -> [RoomSummary] { rooms.map { room in upTo(room.id).map(room.cleared) ?? room } }
}

extension RoomSummary {
    /// As the list has it once its messages up to `seq` are gone.
    func cleared(upTo seq: Int) -> RoomSummary {
        guard (clearedSeq ?? -1) < seq else { return self }
        var copy = self
        copy.cleared = RoomCleared(at: cleared?.at ?? 0, seq: seq)
        if RoomClear.gone(last?.seq, seq) { copy.last = nil; copy.unread = 0; copy.forYou = false; copy.rounds = nil }
        return copy
    }
}

public extension Room {
    /// The room once its messages up to `seq` are gone, their topics too: known to be cleared that far.
    func cleared(upTo seq: Int) -> Room {
        guard (room.clearedSeq ?? -1) < seq else { return self }
        var copy = with(messages: messages.filter { !RoomClear.gone($0.seq, seq) })
        copy.room.cleared = RoomCleared(at: room.cleared?.at ?? 0, seq: seq)
        copy.topics = topics.filter { !RoomClear.gone($0.key, seq) }
        copy.threads = threads.filter { !RoomClear.gone($0.key, seq) }
        // A task stays; the topic it was talked in is gone (one not done is given another, told with the next answer).
        copy.tasks = tasks.map { task in var task = task; if RoomClear.gone(task.topic, seq) { task.topic = nil }; return task }
        return copy
    }
}
