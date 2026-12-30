import Foundation

/// Several messages of a room chosen, to be deleted or recalled together (user #4561): by their numbers, the messages
/// themselves where they were loaded, kept though the room's page moves on past them. Of one member's all, or of all
/// between two, there may be some never loaded (user #4742): their numbers alone.
public struct RoomSelection: Equatable, Sendable {
    /// What is done with them: the three ways one message is deleted.
    public enum Way: String, Sendable, CaseIterable { case delete, tell, rewind }
    /// The most that are recalled at once; and deleted, by a service of before `messages/numbers`.
    public static let limit = 200
    /// The most deleted at once by a service that has it.
    public static let most = 5000

    public private(set) var messages: [Int: RoomMessage] = [:]
    private var numbers: Set<Int> = []
    /// In the order they were chosen: `Select to Here` runs from the first. Those taken in by it, from where it ran to
    /// its other end; all of a member's, the oldest first (lead #4802).
    private var picked: [Int] = []
    /// All of a member's were asked for, and there are more than are taken at once: how many. Only while it is that
    /// choice untouched: with one more or less, which are left out is not said (lead #4811).
    public private(set) var outOf: Int?
    public init() {}
    public init(_ first: RoomMessage) { toggle(first) }
    /// All there are, of `total`: `seqs` are the newest when they are not all.
    public init(all seqs: [Int], total: Int, known: [RoomMessage]) {
        numbers = Set(seqs)
        picked = numbers.sorted()
        for m in known where numbers.contains(m.seq) { messages[m.seq] = m }
        if total > numbers.count { outOf = total }
    }

    public var seqs: [Int] { numbers.sorted() }
    public var count: Int { numbers.count }
    /// The same ones are chosen in both.
    public func isOfSame(_ was: RoomSelection) -> Bool { was.numbers == numbers }
    public func has(_ n: Int) -> Bool { numbers.contains(n) }
    /// The first chosen that still is; nil: none is.
    public var anchor: Int? { picked.first }

    /// Chosen, or not any more; one deleted, or over what is taken at once, is not.
    public mutating func toggle(_ m: RoomMessage, most: Int = RoomSelection.limit) {
        if numbers.contains(m.seq) { leave { $0 == m.seq }; return }
        guard !m.deleted, count < most else { return }
        outOf = nil
        numbers.insert(m.seq)
        messages[m.seq] = m
        picked.append(m.seq)
    }

    /// These too. Nil: done; else how many it would have been, more than are taken at once, and nothing is changed.
    public mutating func add(_ seqs: some Sequence<Int>, known: [RoomMessage] = [], most: Int) -> Int? {
        let all = numbers.union(seqs)
        guard all.count <= most else { return all.count }
        let more = all.subtracting(numbers).sorted()
        if !more.isEmpty { outOf = nil }
        picked += anchor.map { a in (more.first ?? a) < a } ?? false ? more.reversed() : more
        numbers = all
        for m in known where numbers.contains(m.seq) { messages[m.seq] = m }
        return nil
    }

    /// Those of which it is so are not chosen any more.
    public mutating func leave(_ gone: (Int) -> Bool) {
        let had = numbers.count
        numbers = numbers.filter { !gone($0) }
        if numbers.count != had { outOf = nil }
        messages = messages.filter { !gone($0.key) }
        picked.removeAll(where: gone)
    }

    /// Those deleted meanwhile, or cleared, are left out. False when that leaves none of those chosen: the choosing is over.
    public mutating func follow(_ room: Room) -> Bool {
        guard count > 0 else { return true }
        let deleted = Set(room.messages.filter(\.deleted).map(\.seq))
        leave { deleted.contains($0) || RoomClear.gone($0, room.room.clearedSeq) }
        return count > 0
    }

    /// Some were never loaded: to whom they were is not known.
    private var unread: Bool { messages.count < numbers.count }
    /// Some are past the room's loaded page: who read them, or has them waiting, is not known.
    private func beyond(_ room: Room) -> Bool { !numbers.isSubset(of: room.messages.map(\.seq)) }

    /// More than are recalled at once: they can only be deleted.
    public var tooManyToRecall: Bool { count > Self.limit }

    /// Whether a room seat supports rewinding in place: local non-`grok` seats only (`agy` enabled in `#6813`, remote seats excluded per `#6834`).
    public static func canRewind(_ seat: RoomSeat) -> Bool { !seat.isRemote && seat.card?.agent != "grok" }

    /// The ways there are: nobody but the user had them, there is none to tell or take back. A member that read one not
    /// addressed to it goes back too, as the service has it (review #4613). What is not known counts as had.
    public func ways(in room: Room) -> [Way] {
        let members = !room.sessions.isEmpty
        let rewindableMembers = room.sessions.contains(where: Self.canRewind)
        let to = messages.values.contains { $0.to.contains { $0 != Room.you } } || (unread && members)
        let rewindableTo = messages.values.contains { m in
            m.to.contains { h in h != Room.you && room.seat(h).map(Self.canRewind) != false }
        } || (unread && rewindableMembers)
        let rewindableOthers = messages.values.contains { m in
            m.from != Room.you && room.seat(m.from).map(Self.canRewind) != false
        }
        let back = rewindableTo || rewindableOthers || (beyond(room) && rewindableMembers) || !goingBack(in: room).isEmpty
        return [.delete] + (to ? [.tell] : []) + (back && !tooManyToRecall ? [.rewind] : [])
    }

    /// Who had any of them by being named: told to leave them aside.
    public func reached(in room: Room) -> [String] {
        var out: Set<String> = []
        for m in messages.values {
            let waiting = Set(room.receipts(of: m.seq).filter { $0.receipt == .sent || $0.receipt == .queued }.map(\.handle))
            out.formUnion(m.to.filter { !waiting.contains($0) })
        }
        return room.sessions.map(\.handle).filter(out.contains)
    }

    /// Who goes back: whoever said one of them, was given one, or read one itself (excluding remote and non-rewindable `grok` seats).
    public func goingBack(in room: Room) -> [String] {
        var out = Set(reached(in: room))
        for m in messages.values { out.insert(m.from); out.formUnion(room.reads[String(m.seq)] ?? []) }
        return room.sessions.filter { Self.canRewind($0) && out.contains($0.handle) }.map(\.handle)
    }

    public func question(_ way: Way) -> String { way == .rewind ? "撤回这 \(count) 条消息，并让成员退回？" : "删除这 \(count) 条消息？" }

    /// What the question says of a way, in this room as it is now.
    public func says(_ way: Way, in room: Room) -> String {
        let part = outOf.map { "一共有 \($0) 条，一次最多删 \(Self.most) 条，更早的 \($0 - count) 条没有选上，这次不会删。" } ?? ""
        let gone = part + "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到。"
        func names(_ of: [String]) -> String { of.map { "@" + $0 }.joined(separator: " ") }
        switch way {
        case .delete: return gone
        case .tell:
            if unread { return gone + "\n\n会发一句，让已收到的成员忽略它们。" }
            let who = reached(in: room)
            return gone + (who.isEmpty ? "" : "\n\n会发一句，让已收到的成员忽略它们：\(names(who))")
        case .rewind:
            let who = goingBack(in: room), far = beyond(room)
            return gone + (who.isEmpty && !far ? "\n\n没有成员需要退回。" : "\n\n\(far ? "碰到过它们的成员都会退回。" : "会退回的成员：\(names(who))\n")每个成员退到它最早碰到其中一条之前，那之后的对话都会收回，没选中的消息会重新送给它；它改过的文件不动。有退不了的会告诉你是谁、为什么。可能要几十秒。")
        }
    }

    /// How what is said begins when nothing was done.
    public static let not = "没有删除"
    public static let tooOld = "没有删除：这个群所在那台 Mac 的服务版本较旧，请先更新"
    public static let unsure = "没有收到确认，可能已经删除，请先看一眼群里"
    public static let unsureBack = "没有收到确认，成员可能还在退回，请先看一眼群里，别急着再撤一次"

    public static func why(_ error: Error, _ way: Way) -> String {
        RoomClear.why(error, not: not, tooOld: tooOld, unsure: way == .rewind ? unsureBack : unsure)
    }
}

public extension DaemonClient {
    /// Several deleted together, all or none (`POST /rooms/:id/messages/delete`). Of `rewind`: who could not go back,
    /// and why. The members go back one after another, each in some tens of seconds: waited for, never sent again.
    func deleteMessages(_ seqs: [Int], _ way: RoomSelection.Way, in room: String) async throws -> [(handle: String, why: String)] {
        struct Body: Encodable { let seqs: [Int]; var tell: Bool?; var rewind: Bool? }
        struct Answer: Decodable { struct Back: Decodable { let handle: String; let ok: Bool; let error: String? }; let rewound: [Back]? }
        let body = Body(seqs: seqs, tell: way == .tell ? true : nil, rewind: way == .rewind ? true : nil)
        let data = try await call("POST", "/rooms/\(DaemonClient.segment(room))/messages/delete", body: try JSONEncoder().encode(body), timeout: way == .rewind ? 900 : 30)
        return (try decode(Answer.self, data).rewound ?? []).filter { !$0.ok }.map { ($0.handle, $0.error ?? "没退回") }
    }
}

/// The numbers of a room's messages, but for the deleted (`GET /rooms/:id/messages/numbers`): the newest where there are
/// more (`total`) than the service gives.
public struct RoomSeqs: Decodable, Equatable, Sendable {
    public let seqs: [Int]
    public let total: Int
    public init(seqs: [Int], total: Int) { self.seqs = seqs; self.total = total }
    public var isWhole: Bool { total <= seqs.count }
}

/// One member's messages alone (user #4742), the oldest first, read a page at a time from the newest back: nothing is
/// left out between the first and the last of them but what was deleted.
public struct MemberTalk: Equatable, Sendable {
    public static let page = 100
    public let handle: String
    public private(set) var messages: [RoomMessage] = []
    /// There are earlier ones; asked for before `oldest`.
    public private(set) var more = false
    public private(set) var oldest: Int?
    /// Read at least once.
    public private(set) var isRead = false
    /// How many there are; nil: the service does not say.
    public private(set) var total: Int?
    /// Messages known deleted while this view is open (observed directly or inferred from `live=1` / `messages/numbers`).
    public private(set) var gone: Set<Int> = []
    /// Bumped whenever `take(newest:...)` replaces `kept` or reaches earlier than `oldest`, so stale in-flight older
    /// page fetches are dropped (review #4944, #4978).
    public private(set) var generation = 0
    /// Which member of that name: one who took it after they left, or a name changed, is another (review #4763).
    public let seat: RoomSeat?
    /// Nil: an older service does not tell them apart by it.
    public var member: String? { seat?.member }
    /// The highest seq currently loaded; recorded before a `messages/numbers` check so newer messages aren't mistaken
    /// for deleted (lead #4940).
    public var newest: Int? { messages.last?.seq }
    public init(_ handle: String, seat: RoomSeat? = nil) { self.handle = handle; self.seat = seat }
    /// The member it was opened of still has the name in this room, gone from it or not.
    public func isThere(in room: Room) -> Bool { seat.flatMap { was in room.seat(handle).map { $0.isSame(as: was) } } ?? false }

    /// The newest page as it is now, and the numbers if they were given. What was read before it stays, unless some
    /// between are missing, or the numbers / `live=1` range say it was deleted (lead #4925, review #4944).
    /// Returns the seqs newly learned to be deleted.
    @discardableResult
    public mutating func take(newest page: [RoomMessage], more: Bool, numbers: RoomSeqs?) -> Set<Int> {
        let first = page.map(\.seq).min()
        let live = shown(page)
        let liveSet = Set(live.map(\.seq))
        var deleted = Set(page.lazy.filter(\.deleted).map(\.seq))
        // New daemon (`member != nil`) honours `live=1` and omits deleted items: any previously loaded message inside
        // the covered range (`[first, ∞)`, or `[0, ∞)` when `!more`) missing from `page` was deleted elsewhere (#4925).
        if member != nil {
            let rangeStart = more ? (first ?? Int.max) : 0
            for m in messages where m.seq >= rangeStart && !liveSet.contains(m.seq) {
                deleted.insert(m.seq)
            }
        }
        let oldOldest = oldest
        var kept = first.map { n in messages.filter { $0.seq < n && !deleted.contains($0.seq) } } ?? []
        // More was said than a page since: what is between the two is not here.
        if more, let first, let last = messages.last?.seq, last < first, oldOldest != nil { kept = [] }
        if !more { kept = [] }
        if kept.isEmpty {
            if oldOldest != nil && (first != oldOldest || (!more && self.more)) { generation += 1 }
            self.more = more
            oldest = first
        } else if let first, let oldOldest, first < oldOldest {
            // Reached earlier than the previous oldest (heavy deletions elsewhere, #4944/#4978): drop in-flight older fetch.
            generation += 1
            oldest = first
        }
        if let numbers {
            total = numbers.total
            let there = Set(numbers.seqs), from = numbers.isWhole ? 0 : (numbers.seqs.first ?? Int.max)
            let upper = live.first?.seq ?? Int.max
            for m in kept where m.seq >= from && m.seq < upper && !there.contains(m.seq) {
                deleted.insert(m.seq)
            }
            kept.removeAll { $0.seq >= from && !there.contains($0.seq) }
            if numbers.isWhole {
                if let minLive = numbers.seqs.first {
                    if let o = oldest, o <= minLive { self.more = false }
                } else {
                    self.more = false
                }
            }
        }
        gone.formUnion(deleted)
        messages = kept + live
        isRead = true
        return deleted
    }

    /// The page before `oldest`. False: it is not that one's any more, and nothing is taken.
    @discardableResult
    public mutating func take(older page: [RoomMessage], before: Int, more: Bool, generation: Int? = nil) -> Bool {
        if let generation, generation != self.generation { return false }
        guard oldest == before else { return false }
        let deleted = Set(page.lazy.filter(\.deleted).map(\.seq))
        gone.formUnion(deleted)
        let live = shown(page).filter { !gone.contains($0.seq) }
        messages = live + messages
        self.more = more && !page.isEmpty
        oldest = page.map(\.seq).min() ?? oldest
        return true
    }

    /// Applies a `messages/numbers` snapshot taken while the newest loaded seq was `asked` (lead #4940): removes any
    /// loaded message within `[from, asked]` absent from `numbers.seqs`, leaving older pages beyond the 5000 cap and
    /// newer messages above `asked` untouched. Returns the seqs removed.
    @discardableResult
    public mutating func apply(numbers: RoomSeqs, asked: Int?) -> Set<Int> {
        total = numbers.total
        guard let asked else {
            if numbers.isWhole, numbers.seqs.isEmpty { more = false }
            return []
        }
        let from = numbers.isWhole ? 0 : (numbers.seqs.first ?? Int.max)
        let there = Set(numbers.seqs)
        let went = Set(messages.lazy.map(\.seq).filter { $0 >= from && $0 <= asked && !there.contains($0) })
        if !went.isEmpty {
            gone.formUnion(went)
            messages.removeAll { went.contains($0.seq) }
        }
        if numbers.isWhole {
            if let first = numbers.seqs.first {
                if let o = oldest, o <= first { more = false }
            } else {
                more = false
            }
        }
        return went
    }

    /// Removes messages that a fresh room snapshot already reports as deleted. Returns the seqs removed.
    @discardableResult
    public mutating func apply(roomMessages: [RoomMessage]) -> Set<Int> {
        let me = handle
        let deleted = Set(roomMessages.lazy.filter { $0.deleted && $0.from == me }.map(\.seq))
        guard !deleted.isEmpty else { return [] }
        gone.formUnion(deleted)
        let before = messages.count
        messages.removeAll { deleted.contains($0.seq) }
        return messages.count != before ? deleted : []
    }

    public mutating func leave(_ gone: (Int) -> Bool) { messages.removeAll { gone($0.seq) } }

    /// Records messages known deleted locally and removes them from the list.
    public mutating func markDeleted(_ seqs: Set<Int>) {
        guard !seqs.isEmpty else { return }
        gone.formUnion(seqs)
        messages.removeAll { seqs.contains($0.seq) }
    }

    private func shown(_ page: [RoomMessage]) -> [RoomMessage] { page.filter { !$0.deleted && $0.from == handle }.sorted { $0.seq < $1.seq } }
}

public extension DaemonClient {
    /// A page of one member's messages before `before` (nil: the newest), without deleted ones (`live=1`, user #4907);
    /// older daemons ignore `live=1` and return deleted ones too, which `MemberTalk` filters out.
    func messages(of handle: String, member: String? = nil, before: Int? = nil, in room: String) async throws -> (messages: [RoomMessage], more: Bool) {
        struct Found: Decodable { let messages: [RoomMessage] }
        let path = "/rooms/\(DaemonClient.segment(room))/messages?from=\(DaemonClient.segment(handle))&limit=\(MemberTalk.page)&live=1" + (member.map { "&member=\(DaemonClient.segment($0))" } ?? "") + (before.map { "&before=\($0)" } ?? "")
        let found = try decode(Found.self, try await call("GET", path, timeout: 10)).messages
        return (found, found.count >= MemberTalk.page)
    }

    /// The numbers of one member's messages (`from`, in the topics too), or of the room's own talk (nil), between two
    /// numbers, neither of them among these. Nil: the service is from before it.
    func messageNumbers(in room: String, from handle: String?, member: String? = nil, after: Int? = nil, before: Int? = nil) async throws -> RoomSeqs? {
        let asks = [handle.map { "from=\(DaemonClient.segment($0))" } ?? "main=1", handle == nil ? nil : member.map { "member=\(DaemonClient.segment($0))" }, after.map { "after=\($0)" }, before.map { "before=\($0)" }].compactMap { $0 }
        do { return try decode(RoomSeqs.self, try await call("GET", "/rooms/\(DaemonClient.segment(room))/messages/numbers?" + asks.joined(separator: "&"), timeout: 15)) }
        catch DaemonError.notSupported { return nil }
        catch DaemonError.http(status: 404, message: "not found") { return nil }
    }
}
