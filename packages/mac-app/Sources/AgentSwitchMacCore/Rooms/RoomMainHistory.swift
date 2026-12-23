import Foundation

/// Earlier pages of the room's own talk (`main=1`) loaded above the latest 200 messages returned by `GET /rooms/:id?main=1`
/// (user #4904 #3, #4907): oldest first, kept across room polls while the room stays open, dropped on clear or an
/// unbridged gap, and bumped by `generation` so stale in-flight older fetches are discarded.
public struct RoomMainHistory: Equatable, Sendable {
    /// How many older main messages each upward fetch asks for.
    public static let page = 100
    /// How many main messages `GET /rooms/:id?main=1` returns at most (daemon `PAGE = 200`).
    public static let roomPage = 200

    /// Messages held strictly before the latest room snapshot's first message, oldest first.
    public private(set) var older: [RoomMessage] = []
    /// No earlier main messages remain (reached seq 1, cleared boundary, short room snapshot, or short older page).
    public private(set) var atStart = false
    /// At least one older page has been fetched for the current room opening.
    public private(set) var loadedOlder = false
    /// Incremented whenever the timeline is reset or cleared so stale in-flight fetches are ignored.
    public private(set) var generation = 0

    public init() {}

    /// Whether there may be earlier main messages before the first message currently in `room`.
    public func canLoadMore(in room: Room) -> Bool {
        guard !atStart, let first = room.messages.first?.seq, first > 1 else { return false }
        if let cleared = room.room.clearedSeq, first <= cleared + 1 { return false }
        return true
    }

    /// Merges a fresh `GET /rooms/:id?main=1` snapshot with any older messages already loaded in this room opening.
    /// Messages that slid off the top of the 200-message window between polls are carried over into `older` so no gap
    /// opens between `older` and `fresh`; if more than a full window arrived with zero overlap, `older` is reset.
    public mutating func merge(fresh: Room, previous: Room?) -> Room {
        let cleared = fresh.room.clearedSeq
        let live = fresh.messages
        guard let liveFirst = live.first?.seq else {
            if !older.isEmpty || loadedOlder { generation += 1 }
            older = []
            loadedOlder = false
            atStart = true
            return fresh
        }
        if !loadedOlder {
            atStart = live.count < Self.roomPage || liveFirst <= 1 || (cleared.map { liveFirst <= $0 + 1 } ?? false)
            return fresh
        }
        if let prev = previous, prev.room.id == fresh.room.id, let prevLast = prev.messages.last?.seq, prevLast < liveFirst {
            // More than a full room page arrived since the last poll: unbridged gap, reset older history cleanly.
            older = []
            loadedOlder = false
            generation += 1
            atStart = live.count < Self.roomPage || liveFirst <= 1 || (cleared.map { liveFirst <= $0 + 1 } ?? false)
            return fresh
        }
        let source = (previous?.room.id == fresh.room.id ? previous?.messages : nil) ?? older
        older = source.filter { $0.seq < liveFirst && !RoomClear.gone($0.seq, cleared) }
        if let first = older.first?.seq ?? live.first?.seq {
            if first <= 1 || (cleared.map { first <= $0 + 1 } ?? false) { atStart = true }
        }
        return fresh.with(messages: older + live)
    }

    /// Prepends an older page fetched with `before`. Returns nil if the response is stale (`generation` or `before`
    /// no longer matches the current timeline's first message).
    public mutating func prepend(_ page: [RoomMessage], before: Int, limit: Int = RoomMainHistory.page, currentRoom: Room, clearedSeq: Int?, generation: Int) -> Room? {
        guard generation == self.generation, currentRoom.messages.first?.seq == before else { return nil }
        var seen = Set(currentRoom.messages.map(\.seq))
        let clean = page
            .filter { ($0.topic == nil || $0.alsoRoom) && $0.seq < before && !RoomClear.gone($0.seq, clearedSeq) }
            .sorted { $0.seq < $1.seq }
            .filter { seen.insert($0.seq).inserted }
        loadedOlder = true
        older = clean + older
        let earliest = clean.first?.seq ?? before
        if page.count < limit || clean.isEmpty || earliest <= 1 || (clearedSeq.map { earliest <= $0 + 1 } ?? false) {
            atStart = true
        }
        return currentRoom.with(messages: clean + currentRoom.messages)
    }

    /// Marks messages deleted in place inside `older` (those past the latest 200 window that `GET /rooms/:id` no longer
    /// returns) and updates `room` if any matched.
    public mutating func markDeleted(_ seqs: Set<Int>, in room: Room?) -> Room? {
        guard !seqs.isEmpty, !older.isEmpty else { return nil }
        var changed = false
        older = older.map { m in
            guard seqs.contains(m.seq), !m.deleted else { return m }
            changed = true
            return m.asDeleted()
        }
        guard changed, let room else { return nil }
        return room.with(messages: room.messages.map { seqs.contains($0.seq) && !$0.deleted ? $0.asDeleted() : $0 })
    }

    /// Drops cleared older messages and bumps `generation` so in-flight older fetches are discarded.
    public mutating func cleared(upTo seq: Int) {
        older.removeAll { RoomClear.gone($0.seq, seq) }
        if older.isEmpty { loadedOlder = false }
        generation += 1
    }
}

public extension RoomMessage {
    /// This message as it looks once deleted (text and file links removed, `deleted = true`).
    func asDeleted() -> RoomMessage {
        RoomMessage(seq: seq, from: from, to: to, replyTo: replyTo, text: "", at: at, files: [], task: task,
                    deleted: true, rewound: rewound, aside: aside, relayed: relayed, topic: topic, alsoRoom: alsoRoom, thread: thread)
    }
}

public extension DaemonClient {
    /// Earlier messages of the room's own talk (`GET /rooms/:id/messages?main=1&before=...&limit=...`), oldest first.
    func mainMessages(before: Int, limit: Int = RoomMainHistory.page, in room: String) async throws -> [RoomMessage] {
        struct Found: Decodable { let messages: [RoomMessage] }
        let path = "/rooms/\(DaemonClient.segment(room))/messages?main=1&before=\(before)&limit=\(limit)"
        return try decode(Found.self, try await call("GET", path, timeout: 10)).messages
    }
}
