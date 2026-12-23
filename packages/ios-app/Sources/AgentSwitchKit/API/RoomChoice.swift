import Foundation
import Observation

/// `GET /rooms/:id/messages/numbers`: the numbers of some of a room's messages, oldest first; `total` when there are more
/// than are given at once (the newest are).
public struct RoomNumbers: Decodable, Sendable, Hashable {
    public let seqs: [Int]
    public let total: Int

    public init(seqs: [Int], total: Int? = nil) {
        self.seqs = seqs
        self.total = total ?? seqs.count
    }

    /// The service is from before it: a route it does not have, not a room that is gone.
    static func unknown(_ error: any Error) -> Bool {
        guard case .http(404, let message)? = error as? APIError else { return false }
        return message.isEmpty || message.lowercased() == "not found"
    }
}

/// One member, whatever it is called: a name is given to another once its member left (reviews #4760, #4769), so it is
/// known by the seat's own number (`RoomSeat.member`). One that left, its name nobody's, is still the one.
public struct RoomMember: Sendable, Hashable {
    public let handle: String
    /// Nil: a service from before it, or no seat of that name.
    public let member: String?
    /// What it is told by then.
    private let joinedAt: Int64?
    private let terminal: String?

    public init(_ handle: String, in detail: RoomDetail?) { self.init(handle, detail?.seat(handle)) }

    private init(_ handle: String, _ seat: RoomSeat?) {
        self.handle = handle
        member = seat?.member
        joinedAt = seat?.joinedAt
        terminal = seat?.terminal
    }

    public func isStill(in detail: RoomDetail) -> Bool { isStill(detail.seat(handle)) }

    private func isStill(_ seat: RoomSeat?) -> Bool {
        if let member, let now = seat?.member { return member == now }
        return joinedAt == seat?.joinedAt && terminal == seat?.terminal
    }

    /// A name that was there is another's, or nobody's: renamed, replaced, seated anew (lead #4778). One new to the room
    /// is no such change: nothing read before is by it.
    static func moved(_ was: [RoomSeat], _ now: [RoomSeat]) -> Bool {
        let by = Dictionary(now.map { ($0.handle, $0) }, uniquingKeysWith: { a, _ in a })
        return was.contains { !RoomMember($0.handle, $0).isStill(by[$0.handle]) }
    }

    /// Said when it is not: as the service says it.
    public var changed: String { "@\(handle) 已经不是刚才那位成员，请重新打开" }
    /// Said when it is not known which of them it was.
    public static let someMoved = "群里有成员改名或换了人，请重新打开"

    /// Its messages, or their numbers, are asked for as this one's: the service refuses when the name is another's by
    /// then (review #4763). One from before that looks at the name alone.
    var query: [URLQueryItem] {
        [URLQueryItem(name: "from", value: handle)] + asked
    }

    /// This one, not who has the name by then; none from an older service.
    var asked: [URLQueryItem] { member.map { [URLQueryItem(name: "member", value: $0)] } ?? [] }

    /// What the service said, when that is why it refused.
    func refused(_ error: any Error) -> String? {
        guard case .http(409, let message)? = error as? APIError else { return nil }
        return message.isEmpty ? changed : message
    }
}

/// The messages of a room being chosen, on its page or on the page of one member's (user #4561, #4742), and what the user
/// is asked about them. Which are deleted is settled when the box opens: the numbers it counted, nothing said since.
@MainActor @Observable
public final class RoomChoice {
    public let room: String
    /// Only this member's are on the page; nil: the room's own talk.
    public private(set) var member: RoomMember?
    public var from: String? { member?.handle }
    /// Those chosen; nil: none are being chosen.
    public private(set) var picks: RoomPicks?
    /// What the user is asked about, while its box is open: one message's `删除消息…`, what was pressed under several
    /// chosen, or Clear Messages — on the Mac, in the room and of the messages it was then (lead #4598).
    public var asking: RoomAsking?
    /// The numbers of what is not on the page are being read: nothing is chosen, nor asked about, meanwhile.
    public private(set) var reading = false
    /// The service gives numbers; nil: not known yet. Without them no 全选, nothing over what is not on the page, and
    /// 200 at once.
    public private(set) var numbered: Bool?

    /// The name is not the member's any more, as the service said: the page closes, nothing is chosen on it again.
    public private(set) var refused: String?

    /// The page's messages, and how far the room is known to be cleared, as they are when asked.
    @ObservationIgnored public var shown: @MainActor () -> [RoomMessage] = { [] }
    @ObservationIgnored public var cleared: @MainActor () -> Int? = { nil }
    /// Counts the choosings: numbers that come after theirs ended go nowhere.
    @ObservationIgnored private var round = 0
    /// Those any read has said are deleted, on the page or not: never chosen (lead #4811).
    @ObservationIgnored private var deleted: Set<Int> = []

    public init(room: String, member: RoomMember? = nil) {
        self.room = room
        self.member = member
    }

    public var most: Int { numbered == true ? RoomPicks.most : RoomPicks.mostBefore }
    /// The chosen that can still be, oldest first.
    public var chosen: [Int] { picks?.live(in: shown()) ?? [] }

    private func tooMany(_ n: Int? = nil) -> String { (n.map { "这一段有 \($0) 条，" } ?? "") + "一次最多选 \(most) 条" }

    /// Choosing begins, with `first` or none; whether the service gives numbers is asked meanwhile.
    public func begin(_ first: Int? = nil, call: MacCall?) {
        guard refused == nil, first.map(canStill) != false else { return }
        round += 1
        reading = false
        picks = RoomPicks(first)
        guard numbered != true, let call else { return }
        Task { _ = await numbers(call, after: 0, before: 1) }
    }

    /// The page's member as the Mac says it now, not as the phone kept it: the numbers are asked for by its own number
    /// alone, the name could be another's (review #4785). None said: an older service, only what is on the page.
    public func know(_ detail: RoomDetail) {
        guard let was = member, was.isStill(in: detail) else { return }
        let now = RoomMember(was.handle, in: detail)
        if now != was { member = now }
        if now.member == nil { numbered = false }
    }

    /// Who is called what has changed (lead #4780): what was chosen, asked and on its way was of the names before.
    public func moved() {
        names += 1
        end()
    }
    @ObservationIgnored private var names = 0

    public func end() {
        asking = nil
        round += 1
        reading = false
        picks = nil
    }

    /// Not known to be deleted, nor cleared: a row's tap may come after that was read.
    private func canStill(_ seq: Int) -> Bool { !deleted.contains(seq) && !RoomClear.gone(seq, cleared()) && !shown().contains { $0.seq == seq && !RoomPicks.can($0) } }

    /// Chosen or not any more; what is to be said when it could not be.
    public func toggle(_ seq: Int) -> String? {
        guard !reading, canStill(seq), picks?.toggle(seq, in: shown(), most: most) == false else { return nil }
        return tooMany()
    }

    // MARK: 选到这里

    /// Where 「选到这里」 starts: the first chosen that is still there.
    public var first: Int? { picks?.first(in: shown()) }

    /// Those between `first` and `seq`, both among them, when all that is between is on the page: what it read (`shown`)
    /// is the talk without a gap. Nil: one of the two is not of that — the first tapped, the page started over since; the
    /// user's own just said, drawn before what others said ahead of it was read (review #4760).
    private func loaded(_ first: Int, _ seq: Int, in shown: [RoomMessage]) -> [Int]? {
        guard shown.contains(where: { $0.seq == first }), shown.contains(where: { $0.seq == seq }) else { return nil }
        let range = min(first, seq)...max(first, seq)
        return there(shown.lazy.filter { range.contains($0.seq) }.map(\.seq), in: shown)
    }

    /// 「选到这里」 at `seq` would choose something, and can.
    public func reaches(_ seq: Int) -> Bool {
        let shown = shown()
        guard !reading, let picks, let first = picks.first(in: shown), first != seq else { return false }
        guard let between = loaded(first, seq, in: shown) else { return numbered == true && !(picks.isAll && picks.seqs.contains(seq)) }
        return !picks.seqs.isSuperset(of: between)
    }

    /// All from the first tapped to `seq`; what is not on the page is asked of the service. What is to be said when
    /// nothing came of it.
    public func select(to seq: Int, call: MacCall?) async -> String? {
        let here = shown()
        guard !reading, var now = picks, let first = now.first(in: here), first != seq else { return nil }
        if let between = loaded(first, seq, in: here) {
            guard now.add(seq < first ? between.reversed() : between, in: here, most: most) else { return tooMany(between.count) }
            picks = now
            return nil
        }
        guard numbered == true, let call else { return nil }
        let got = await reading(call, after: min(first, seq), before: max(first, seq))
        guard let got else { return nil }
        switch got {
        case .failure(let error): return "没能读到中间的消息：\(error.localizedDescription)"
        case .success(let all):
            guard all.total == all.seqs.count else { return tooMany(all.total + 2) }
            let shown = shown()
            guard var picks else { return nil }
            let between = there(([first, seq] + all.seqs).sorted(), in: shown)
            guard picks.add(seq < first ? between.reversed() : between, in: shown, most: most) else { return tooMany(all.total + 2) }
            self.picks = picks
            return nil
        }
    }

    // MARK: 全选

    /// All of the member's are offered: the service says which they are.
    public var offersAll: Bool { from != nil && numbered == true }

    /// All of the member's, as the service has them now: one that comes later is not among them.
    public func selectAll(call: MacCall?) async -> String? {
        guard offersAll, !reading, picks != nil, let call else { return nil }
        guard let got = await reading(call) else { return nil }
        switch got {
        case .failure(let error): return "没能全选：\(error.localizedDescription)"
        case .success(let all):
            let seqs = there(all.seqs, in: shown())
            // Some gone since: which stay is not known any more (lead #4830).
            picks?.all(seqs, left: seqs.count == all.seqs.count ? max(all.total - all.seqs.count, 0) : 0)
            return seqs.isEmpty ? "没有可以选的消息" : nil
        }
    }

    public func selectNone() { if !reading { picks?.none() } }

    /// Those that are still: not cleared, nor deleted here, since the service counted them.
    private func there(_ seqs: [Int], in shown: [RoomMessage]) -> [Int] {
        let upTo = cleared(), gone = Set(shown.lazy.filter { !RoomPicks.can($0) }.map(\.seq))
        return seqs.filter { !RoomClear.gone($0, upTo) && !gone.contains($0) && !deleted.contains($0) }
    }

    /// Nil: this choosing ended meanwhile, or another Mac was chosen.
    private func reading(_ call: MacCall, after: Int? = nil, before: Int? = nil) async -> Result<RoomNumbers, any Error>? {
        let mine = round
        reading = true
        let got = await numbers(call, after: after, before: before)
        guard mine == round else { return nil }
        reading = false
        return got
    }

    private func numbers(_ call: MacCall, after: Int? = nil, before: Int? = nil) async -> Result<RoomNumbers, any Error>? {
        if let member, member.member == nil { return nil }
        let got = await call.ask { try await $0.roomNumbers(room, from: member, main: member == nil, after: after, before: before) }
        switch got {
        case .success?: numbered = true
        case .failure(let error)? where RoomNumbers.unknown(error): numbered = false
        case .failure(let error)?:
            guard let why = member?.refused(error) else { break }
            refused = why
            end()
        default: break
        }
        return got
    }

    /// The member's there are, for its page (`RoomOnly.counted`); nil: an older service, or no answer.
    public func count(_ call: MacCall) async -> RoomNumbers? { try? await numbers(call)?.get() }

    // MARK: asked

    /// `seqs` as the button drew them: others chosen since, before it was drawn again, nothing is asked (review #4661).
    /// `kind` nil: one message's `删除消息…`.
    public func ask(_ seqs: [Int], _ kind: RoomDeedKind? = nil, in detail: RoomDetail, call: MacCall?) {
        guard let call, call.isNow, !reading, !seqs.isEmpty, still(seqs, kind) == seqs else { return }
        let want = Set(seqs), here = shown().filter { want.contains($0.seq) }
        let unseen = want.subtracting(here.map(\.seq)).sorted()
        asking = RoomAsking(here, unseen: unseen, from: from, left: kind == nil ? 0 : picks?.left ?? 0, kind: kind, in: detail, clearedUpTo: cleared(), call: call)
        asking?.names = names
    }

    public func askClear(call: MacCall?) {
        guard let call, call.isNow else { return }
        asking = RoomAsking(clear: room, clearedUpTo: cleared(), call: call)
        asking?.names = names
    }

    /// What a deed asked of `seqs` would be of now: those chosen, or the one message while it is there.
    private func still(_ seqs: [Int], _ kind: RoomDeedKind?) -> [Int] {
        kind == nil ? shown().filter { seqs.contains($0.seq) && RoomPicks.can($0) }.map(\.seq) : chosen
    }

    /// Yes, in the box opened as `asked`: done once, if it still is to what was asked (review #4633) — the room cleared
    /// elsewhere since, others chosen, or another Mac: nothing is sent.
    @discardableResult
    public func confirm(_ asked: RoomAsking, _ kind: RoomDeedKind, with deeds: RoomDeeds) -> Task<Void, Never>? {
        asking = nil
        guard asked.room == room, asked.names == names, asked.stands(clearedUpTo: cleared(), chosen: still(asked.seqs, asked.kind)) else { return nil }
        return deeds.start(kind, in: room, asked.seqs, after: asked.clearedUpTo ?? 0, call: asked.call)
    }

    /// Whatever was read says some of the chosen are deleted (lead #4794): let go of at once — off the page later, they
    /// would be taken for there — and the numbers on their way go nowhere. None left: the choosing ends.
    public func heard(_ read: some Sequence<RoomMessage>) { heard(deleted: Set(read.lazy.filter { $0.deleted }.map(\.seq))) }

    public func heard(deleted gone: Set<Int>) {
        deleted.formUnion(gone)
        guard !gone.isEmpty, picks?.drop(gone) == true else { return }
        round += 1
        reading = false
        if asking?.kind != nil, asking?.kind != .clear { asking = nil }
        if picks?.seqs.isEmpty == true { end() }
    }

    /// The room was cleared up to this: what was asked was of what was there then.
    public func cleared(upTo: Int) {
        asking = nil
        guard let now = picks else { return }
        round += 1
        reading = false
        picks = now.clearedUpTo(upTo)
    }
}

/// One member's messages (user #4742), those said in topics too: the newest first read, the earlier ones a page at a time
/// above them, without a gap. None of the deleted: gone from it as soon as that is known (user #4907).
@MainActor @Observable
public final class RoomOnly {
    public let room: String
    public private(set) var member: RoomMember
    public var handle: String { member.handle }
    /// The name is not the member's any more, as the service said: the page closes, nothing more is read.
    public private(set) var refused: String?
    /// Oldest first.
    public private(set) var messages: [RoomMessage] = []
    public private(set) var loaded = false
    /// The first of them is on the page, or there are none.
    public private(set) var atStart = false
    /// How many there are, the deleted not counted; nil: not known.
    public var total: Int?
    /// The service gave others' too: it is from before it could tell them apart.
    public private(set) var unsupported = false

    /// How many a page brings, and how many a read for what is new.
    static let page = 100
    static let fresh = 50

    /// Known to be deleted: so from then on, whatever comes.
    @ObservationIgnored public private(set) var gone: Set<Int> = []
    /// The first and the last read, deleted or not: where the page above ends, and what is new begins.
    @ObservationIgnored private var top: Int?
    @ObservationIgnored private var bottom: Int?
    @ObservationIgnored private var clearedUpTo: Int?
    /// The times the page let go of the messages it had: a page above asked for before is not its.
    @ObservationIgnored private var era = 0
    /// The times what came did not reach what was here, which was let go: the page is at its newest again.
    public private(set) var restarts = 0
    @ObservationIgnored private var order = ReadOrder()
    /// The room's last message when the member's were read last; nil: they are to be read.
    @ObservationIgnored private var asOf: Int?

    public init(room: String, member: RoomMember) {
        self.room = room
        self.member = member
    }

    /// The Mac has said since the page opened that the name is still this member's: till then nothing is read — by a name
    /// the phone kept, what another says would be on the page, to be chosen and deleted (review #4803, lead #4804).
    public private(set) var known = false

    /// As the Mac says it now (`RoomChoice.know`), not as the phone kept it.
    public func know(_ detail: RoomDetail) {
        guard member.isStill(in: detail) else { return }
        let now = RoomMember(handle, in: detail)
        if now != member { member = now }
        known = true
    }

    /// Something was said in the room since they were read, or something was done to them.
    public func isBehind(_ lastSeq: Int?) -> Bool { !loaded || isSeeking || asOf == nil || lastSeq.map { $0 > asOf! } == true }
    public func again() { asOf = nil }
    /// Nothing to show yet, with earlier ones not read: those read were all deleted.
    public var isSeeking: Bool { loaded && messages.isEmpty && !atStart }

    /// The newest read; true: one came that was not here, or one that was is gone. `still`: the Mac is the one it was asked of.
    @discardableResult
    public func read(_ api: AgentSwitchAPI, lastSeq: Int?, still: () -> Bool) async throws -> Bool {
        let mine = order.ask(), limit = loaded ? Self.fresh : Self.page
        guard let page = try await page(api, limit: limit, still: still) else { return false }
        guard still(), order.take(mine) else { return false }
        asOf = lastSeq ?? 0
        let changed = took(page.messages, full: page.messages.count >= limit)
        guard isSeeking else { return changed }
        return try await readAbove(api, still: still) == true || changed
    }

    /// The page above the first; nil: let go of (another Mac, or the page started over meanwhile), false: none there. One
    /// whose messages are all deleted (an older service gives them) is not the last: the next is read (user #4907).
    public func readAbove(_ api: AgentSwitchAPI, still: () -> Bool) async throws -> Bool? {
        let mine = era
        while let from = top, !atStart {
            guard let page = try await page(api, before: from, limit: Self.page, still: still) else { return nil }
            guard still(), mine == era, top == from, mark(page.messages) else { return nil }
            let above = kept(page.messages).filter { $0.seq < from }, first = page.messages.map(\.seq).min() ?? from
            if page.messages.count < Self.page || first >= from || reachesCleared(page.messages) { atStart = true }
            top = min(first, from)
            messages = above + messages
            if !above.isEmpty { return true }
            if atStart { return false }
        }
        return nil
    }

    /// Nil: refused, the name another's by now.
    private func page(_ api: AgentSwitchAPI, before: Int? = nil, limit: Int, still: () -> Bool) async throws -> RoomMessagePage? {
        guard known, refused == nil else { return nil }
        do {
            let page = try await api.roomMessages(room, from: member, live: true, before: before, limit: limit)
            return refused == nil ? page : nil
        } catch {
            guard let why = member.refused(error) else { throw error }
            if still() { refused = why }
            return nil
        }
    }

    private func mark(_ page: [RoomMessage]) -> Bool {
        if page.contains(where: { $0.from.lowercased() != handle.lowercased() }) { unsupported = true }
        return !unsupported
    }

    private func reachesCleared(_ page: [RoomMessage]) -> Bool { page.contains { RoomClear.gone($0.seq, clearedUpTo) } }

    /// Those that stand, oldest first. The deleted are known as such from then on, whatever comes.
    private func kept(_ page: [RoomMessage]) -> [RoomMessage] {
        gone.formUnion(page.lazy.filter { $0.deleted }.map(\.seq))
        return page.filter { !RoomClear.gone($0.seq, clearedUpTo) && !gone.contains($0.seq) }.sorted { $0.seq < $1.seq }
    }

    private func took(_ page: [RoomMessage], full: Bool) -> Bool {
        defer { loaded = true }
        guard mark(page) else { atStart = true; return false }
        let came = kept(page), first = page.map(\.seq).min(), last = page.map(\.seq).max()
        guard let had = bottom, !(full && first! > had) else {
            // The first read; or as many new ones as come at once: there may be more between, so it starts over.
            if bottom != nil { restarts += 1 }
            era += 1
            messages = came
            (top, bottom) = (first, last)
            atStart = !full || reachesCleared(page)
            return !came.isEmpty
        }
        // One here that the page reaches to and does not have was deleted elsewhere: the service leaves those out. An
        // older one, that knows no `member`, says so of each (lead #4925).
        let from = full ? first! : 0, there = Set(page.map(\.seq)), was = messages.count
        if member.member != nil { gone.formUnion(messages.lazy.map(\.seq).filter { $0 >= from && !there.contains($0) }) }
        note(page)
        // Many deleted, the service fills the page with earlier ones than were read: they join on, without a gap (review
        // #4944).
        let new = came.filter { $0.seq > had }, above = came.filter { $0.seq < top ?? 0 }
        messages = above + kept(messages) + new
        (top, bottom) = (min(top ?? had, first ?? had), max(had, last ?? had))
        if !full || reachesCleared(page) { atStart = true }
        return !new.isEmpty || !above.isEmpty || messages.count != was
    }

    /// The room's read has some of them as they are now: deleted elsewhere, taken back. True: some went.
    @discardableResult
    public func note(_ read: [RoomMessage]) -> Bool {
        let by = Dictionary(read.filter { $0.from == handle }.map { ($0.seq, $0) }, uniquingKeysWith: { $1 })
        guard !by.isEmpty else { return false }
        let now = kept(messages.map { by[$0.seq] ?? $0 }), went = now.count != messages.count
        if now != messages { messages = now }
        return went
    }

    /// How many there are, and which: one of those read up to `asked` (`newest`, as they were asked for) that is not
    /// among them was deleted elsewhere, further up than a read of the newest reaches.
    public func counted(_ numbers: RoomNumbers?, asked: Int?) {
        total = numbers?.total
        guard let numbers, let asked else { return }
        let from = numbers.total > numbers.seqs.count ? numbers.seqs.first ?? .max : 0, there = Set(numbers.seqs)
        let went = messages.map(\.seq).filter { $0 >= from && $0 <= asked && !there.contains($0) }
        if !went.isEmpty { deleted(went) }
    }
    public var newest: Int? { bottom }

    public func deleted(_ seqs: [Int]) {
        gone.formUnion(seqs)
        messages = kept(messages)
    }

    public func cleared(_ upTo: Int) {
        guard upTo > (clearedUpTo ?? -1) else { return }
        clearedUpTo = upTo
        era += 1
        // Only one of the cleared on the page says that it reaches back to where the room was cleared.
        if let top, top <= upTo { atStart = true }
        messages = kept(messages)
        total = nil
        asOf = nil
    }
}
