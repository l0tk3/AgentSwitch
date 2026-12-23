import Foundation

/// How a room's page reads the room again and again (batch2-item5.md, agreed in lead #2711 and iPhone #2718; the same
/// rules as Android's `RoomReads.kt`): only what is new, most of the time, the room read whole now and then.
/// - With messages read already, a read asks for those after the last (`Ask.after`: `GET /rooms/:id?main=1&after=N`);
///   what comes is added to what the page has, and the rest (the room, its seats, receipts, reads) stands in place of
///   what was.
/// - Whole (no `after`, the last `whole` messages), what an `after` cannot see (one deleted, taken back, rewound): the
///   first read, the first after `again` (the page back on screen, another address, the user's own doing), the first
///   after one that failed (the connection back), and every `wholeEvery`.
/// - Exactly `most` new ones: there may be more after them (the Mac gives the earliest `most`), so the page lets go of
///   what it has and reads the room whole at once (review #2777). A whole read whose `whole` messages all come after
///   what the page has may not reach it either: the page starts again from it (review #2759).
/// - The versions (`ETag`) of the two kinds are kept apart, an `after`'s only for the same `after`; a 304 brings back
///   the room as that version had it, when the other kind's answer came since (review #2756).
/// - Answers and failures are taken in the order the reads were sent, whole or not (one number for both): one that
///   comes after a later one was taken is let go, and leaves the page as it is (review #2755, #2760).
/// - What `Ask.after` counts from is the last message an answer brought (or a copy kept from before), not one the page
///   put in itself (the user's own, said back as it was sent): others' that came before it would be skipped.
public struct RoomReads: Sendable {
    /// One read: its number, what it asks for (`after`: those after it; nil: the room whole), with what version.
    public struct Ask: Sendable, Equatable {
        public let ticket: Int
        public let after: Int?
        public let etag: String?
    }

    /// What the page does with an answer.
    public enum Take: Sendable, Equatable {
        /// Late: a later read's answer or failure was taken; the page is left as it is, its error too (review #2755).
        case late
        /// Unchanged since what the page shows: nothing new, all is well.
        case same
        /// The room as it is now: `detail` in place of the last (its messages: the last `whole` of those the page had
        /// and those that came); `messages`: every one this answer brought, for the page to keep (review #2754);
        /// `startOver`: what the page had is let go first (review #2759).
        case room(RoomDetail, messages: [RoomMessage], startOver: Bool)
        /// There may be more than came: the page lets go of what it has and reads the room whole at once — `messages`
        /// (those that came) said to what waits to be sent first (review #2777).
        case again([RoomMessage])
    }

    /// How many messages a whole read brings (the Mac's `PAGE`).
    public static let whole = 200
    /// How many an `after` brings at most (the Mac's `PAGE * 5`).
    public static let most = 1000

    /// Each kind's last answer, its version and the read it came by: a 304 says the room is as that answer had it,
    /// which may not be what the page shows if the other kind's came since (review #2756).
    private struct Seen: Sendable {
        let ticket: Int
        let etag: String?
        let detail: RoomDetail
    }

    private let wholeEvery: Duration
    private var tickets = 0
    private var taken = 0
    /// When the last whole read was taken (unchanged or not); nil: none yet.
    private var wholeAt: ContinuousClock.Instant?
    private var wholeSeen: Seen?
    private var afterSeen: (after: Int, seen: Seen)?
    /// The read whose answer the page's room (its name, seats, receipts…) is from.
    private var shown = 0
    /// The last message read (an answer's, or what the page kept from the last time: `known`); nil: none yet.
    private var last: Int?
    /// The last whole read taken, by its number; and the number after which one is wanted.
    private var wholeTaken = 0
    private var wholeWanted = 0
    /// The seats as last read, and how many times a name in them has been another's since (`RoomMember.moved`).
    private var seats: [RoomSeat]?
    public private(set) var moves = 0

    public init(wholeEvery: Duration = .seconds(30)) {
        self.wholeEvery = wholeEvery
    }

    /// What the next read asks for.
    public mutating func next(now: ContinuousClock.Instant = .now) -> Ask {
        tickets += 1
        if let from = last, wholeTaken > wholeWanted, let since = wholeAt, now - since < wholeEvery {
            return Ask(ticket: tickets, after: from, etag: afterSeen.flatMap { $0.after == from ? $0.seen.etag : nil })
        }
        return Ask(ticket: tickets, after: nil, etag: wholeSeen?.etag)
    }

    /// Messages the page shows from a read of before (ResponseCache): a whole read that does not reach them starts the
    /// page over (review #2759), as one that does not reach the last answer's.
    public mutating func known(_ messages: [RoomMessage]) {
        last = Self.max(last, messages.map(\.seq).max())
    }

    /// `ask`'s answer (`answer` nil: unchanged since its version), to be put on `before` (the room the page has).
    /// A name another's since (lead #4778): the service moved what the one before said to its new name, also above what
    /// is read again, so the page lets go of all it had and reads the room whole, asked anew: what was asked before then
    /// is late, whatever it brings (lead #4780).
    public mutating func took(_ ask: Ask, _ answer: (detail: RoomDetail, etag: String?)?, before: RoomDetail?,
                              now: ContinuousClock.Instant = .now) -> Take {
        // "Unchanged" to one asked without a version: overtaken each time by others' reads (`exchange`), it brought
        // nothing — the Mac has not said that the room is as it was (review #4895). Not taken: the next asks again.
        guard answer != nil || ask.etag != nil else { return .late }
        let take = put(ask, answer, before: before, now: now)
        // Looked at first, however much came and whatever becomes of it (review #4808).
        let now: [RoomSeat], came: [RoomMessage]
        switch take {
        case .late, .same: return take
        case .room(let room, let messages, _): (now, came) = (room.seats, messages)
        case .again(let messages): (now, came) = (answer?.detail.seats ?? [], messages)
        }
        let was = seats ?? before?.seats ?? []
        seats = now
        guard RoomMember.moved(was, now) else { return take }
        moves += 1
        taken = tickets
        wholeWanted = tickets
        last = nil
        forget()
        return .again(came)
    }

    private mutating func put(_ ask: Ask, _ answer: (detail: RoomDetail, etag: String?)?, before: RoomDetail?,
                              now: ContinuousClock.Instant) -> Take {
        guard ask.ticket > taken else { return .late }
        taken = ask.ticket
        let after = ask.after
        if after == nil {
            wholeAt = now
            wholeTaken = ask.ticket
        }
        guard let answer else {
            let kind = after == nil ? wholeSeen : afterSeen.flatMap { $0.after == after ? $0.seen : nil }
            guard let seen = kind, seen.ticket != shown else { return .same }
            // The room is as that answer had it, not as the other kind's since.
            shown = seen.ticket
            return .room(Self.merged(before, seen.detail, after: after), messages: seen.detail.messages, startOver: false)
        }
        let seen = Seen(ticket: ask.ticket, etag: answer.etag, detail: answer.detail)
        shown = ask.ticket
        let messages = answer.detail.messages
        guard let after else {
            wholeSeen = seen
            let had = last
            var startOver = false
            if let had, let first = messages.map(\.seq).min(), messages.count >= Self.whole { startOver = first > had }
            last = Self.max(startOver ? nil : had, messages.map(\.seq).max())
            return .room(answer.detail, messages: messages, startOver: startOver)
        }
        afterSeen = (after, seen)
        if messages.count >= Self.most {
            // The rest of what came is as good as ever; the messages are read whole.
            wholeWanted = tickets
            last = nil
            afterSeen = nil
            return .again(messages)
        }
        last = Self.max(last, messages.map(\.seq).max())
        return .room(Self.merged(before, answer.detail, after: after), messages: messages, startOver: false)
    }

    /// `ask` failed: false when a later read was taken (late: the page is left as it is); else taken, in its turn (a
    /// later read's answer that comes after it is late), and the next read is whole (the connection back, what changed
    /// meanwhile is seen).
    public mutating func failed(_ ask: Ask) -> Bool {
        guard ask.ticket > taken else { return false }
        taken = ask.ticket
        wholeWanted = tickets
        return true
    }

    /// The next read is whole: the page back on screen, another address, something the user did to the room.
    public mutating func again() {
        wholeWanted = tickets
    }

    /// The next answer is a whole one, not "unchanged": the page shows something no answer had (the user's own message,
    /// said back), or the user did something to the room.
    public mutating func forget() {
        wholeSeen = nil
        afterSeen = nil
    }

    /// `detail` with its messages: a whole read's as they are; an after's added to those `before` had, the last `whole`.
    static func merged(_ before: RoomDetail?, _ detail: RoomDetail, after: Int?) -> RoomDetail {
        guard after != nil else { return detail }
        var kept: [Int: RoomMessage] = [:]
        for m in before?.messages ?? [] { kept[m.seq] = m }
        for m in detail.messages { kept[m.seq] = m }
        return detail.with(messages: Array(kept.values.sorted { $0.seq < $1.seq }.suffix(whole)))
    }

    private static func max(_ a: Int?, _ b: Int?) -> Int? {
        guard let a else { return b }
        guard let b else { return a }
        return Swift.max(a, b)
    }
}

/// What a room's page shows of its messages: the room as last read (`detail`, its last `RoomReads.whole`) and what is
/// above it (`older`: what fell off its top, what an answer brought beyond it, the pages read above).
/// - Nothing falls off the page as the room moves on: every message an answer brought stays (review #2754), until the
///   page starts over (review #2759).
/// - One the user deleted or took back here is shown deleted from then on, whatever comes: a read asked before it, or
///   a copy above the room's last that no read reaches any more (review #3055).
/// - What was cleared (Clear Messages, user #4555) is gone from then on, whatever comes: a read asked before the
///   clearing is weighed against it as it comes (lead #4614).
public struct RoomTimeline: Sendable, Equatable {
    public private(set) var detail: RoomDetail?
    public private(set) var older: [RoomMessage] = []
    /// The messages deleted or taken back on this page, by number.
    private var deletedHere: Set<Int> = []
    /// The room's messages up to this were cleared, as far as is known; nil: never.
    public private(set) var clearedUpTo: Int?

    public init(detail: RoomDetail? = nil) {
        self.detail = detail
        clearedUpTo = detail?.room.cleared?.seq
    }

    /// The room as an answer has it (or a copy kept from before): what had been shown above it and fell off its top
    /// stays, with `came` (every message the answer brought); `startOver`: what the page had is let go first.
    public mutating func show(_ room: RoomDetail, came: [RoomMessage] = [], startOver: Bool = false) {
        cleared(room.room.cleared?.seq)
        let room = current(room)
        if startOver {
            older = []
        } else if let first = room.messages.first?.seq {
            var kept: [Int: RoomMessage] = [:]
            for m in older + (detail?.messages ?? []) + came where m.seq < first && !RoomClear.gone(m.seq, clearedUpTo) { kept[m.seq] = m }
            older = marked(kept.values.sorted { $0.seq < $1.seq })
        }
        detail = deletedHere.isEmpty ? room : room.with(messages: marked(room.messages))
    }

    /// The page lets go of its messages: those read next are not known to reach them (review #2759, #2777).
    public mutating func startOver() {
        older = []
        detail = detail?.with(messages: [])
    }

    /// A page read above the first shown. Read twice (a read above and a jump's, both above the same first; review
    /// #3534): each message once, one here kept as it is, not taken again from a read that came later. How many it
    /// added.
    @discardableResult
    public mutating func putAbove(_ page: [RoomMessage]) -> Int {
        let here = Set(older.map(\.seq))
        var added: [Int: RoomMessage] = [:]
        for m in page where !here.contains(m.seq) && !RoomClear.gone(m.seq, clearedUpTo) { added[m.seq] = m }
        guard !added.isEmpty else { return 0 }
        older = marked((older + added.values).sorted { $0.seq < $1.seq })
        return added.count
    }

    /// Its messages up to `upTo` were cleared, here or on another device: gone at once. False: known already, or further.
    @discardableResult
    public mutating func cleared(_ upTo: Int?) -> Bool {
        guard let upTo, upTo > (clearedUpTo ?? -1) else { return false }
        clearedUpTo = upTo
        older.removeAll { $0.seq <= upTo }
        detail = detail.map(current)
        return true
    }

    /// Read before a clearing known by now.
    public func isStale(_ room: RoomDetail) -> Bool { (clearedUpTo ?? -1) > (room.room.cleared?.seq ?? -1) }

    private func current(_ room: RoomDetail) -> RoomDetail { clearedUpTo.map(room.clearedUpTo) ?? room }

    /// The room's first message is on the page, or none yet: its beginning, where it was last cleared if it was.
    public var atStart: Bool { shown.first.map { $0.seq <= (clearedUpTo ?? 0) + 1 } ?? true }

    /// Deleted or taken back here, the Mac said so: shown deleted at once, and from then on.
    public mutating func deleted(_ seqs: [Int]) {
        guard !seqs.isEmpty else { return }
        deletedHere.formUnion(seqs)
        older = marked(older)
        if let detail { self.detail = detail.with(messages: marked(detail.messages)) }
    }

    /// The messages shown, oldest first: those above the room's, then the room's.
    public var shown: [RoomMessage] {
        guard let detail else { return [] }
        guard let first = detail.messages.first?.seq else { return older }
        return older.filter { $0.seq < first } + detail.messages
    }

    /// A message by number, wherever the page has it.
    public func message(_ seq: Int) -> RoomMessage? {
        detail?.message(seq) ?? older.first { $0.seq == seq }
    }

    /// What the Mac said back to the outbox (`RoomsStore.said`) that the room's read has not brought yet: the room's own
    /// talk after its last, oldest first — one deleted here shown so, as any (review #3080).
    public func notYetRead(_ said: [RoomMessage]) -> [RoomMessage] {
        let last = detail?.messages.last?.seq ?? 0
        return marked(said.filter { $0.seq > last && !RoomClear.gone($0.seq, clearedUpTo) && ($0.topic == nil || $0.alsoRoom) }.sorted { $0.seq < $1.seq })
    }

    private func marked(_ messages: [RoomMessage]) -> [RoomMessage] {
        guard !deletedHere.isEmpty else { return messages }
        return messages.map { deletedHere.contains($0.seq) && !$0.deleted ? $0.asDeleted() : $0 }
    }
}
