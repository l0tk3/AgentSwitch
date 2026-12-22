import Foundation
import Observation

/// A message the user sent that the Mac has not said back yet (user #2488, connection-2476 plan §4): in the room at
/// once, Sending until the Mac has it, Not Sent when it could not be (batch2-send.md, batch2-ios.md).
public struct RoomOutgoing: Sendable, Hashable, Identifiable {
    public enum State: Sendable, Hashable { case sending, notSent }

    /// The app's own number for it, the same each time it is sent (`Idempotency-Key`).
    public let cid: String
    public let room: String
    public let text: String
    public internal(set) var replyTo: Int?
    /// Said in a topic (the number of the message it hangs from); `alsoRoom`: to the room's talk as well.
    public let topic: Int?
    public let alsoRoom: Bool
    /// What it comes with, counted: the app keeps the pictures and files themselves by `cid` until they are on the Mac.
    public let files: Int
    public let at: Date
    public internal(set) var state: State = .sending
    /// Why the Mac would not take it (Not Sent); nil: the way to it failed.
    public internal(set) var why: String?
    /// A send of it may have reached the Mac (it left the phone and no answer came): sent again by itself only to a
    /// Mac known to keep the numbers, until the Mac has it or the user taps Retry (review #2980).
    public internal(set) var mayBeThere = false

    public var id: String { cid }

    /// Its words can go back in the box: refused, not one the Mac may have, nor one with files (kept only for its send).
    public var canEdit: Bool { state == .notSent && why != nil && !mayBeThere && files == 0 }

    /// It stands in the room's own talk (not only in a topic).
    public var inRoom: Bool { topic == nil || alsoRoom }

    public init(cid: String = RoomOutgoing.newCid(), room: String, text: String, replyTo: Int? = nil, topic: Int? = nil, alsoRoom: Bool = false,
                files: Int = 0, at: Date = Date(), state: State = .sending, why: String? = nil) {
        self.cid = cid
        self.room = room
        self.text = text
        self.replyTo = replyTo
        self.topic = topic
        self.alsoRoom = topic != nil && alsoRoom
        self.files = files
        self.at = at
        self.state = state
        self.why = why
    }

    /// Its row's number on a page: below every message's, the same for it as long as it waits.
    public var shownSeq: Int { -1 - (Int(cid.prefix(12), radix: 16) ?? abs(cid.hashValue % 1_000_000_007)) }

    /// As the page draws it until the Mac says it back: the user's, now, with no files of the Mac's yet.
    public var standIn: RoomMessage {
        RoomMessage(seq: shownSeq, from: RoomSeat.you, replyTo: replyTo, text: text, at: Int64(at.timeIntervalSince1970 * 1000),
                    topic: topic, alsoRoom: alsoRoom, cid: cid)
    }

    /// A new number: 32 hex digits (the Mac takes 8 to 64 letters, digits, `-`, `_`).
    public static func newCid() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// The numbers of the user's own messages among `messages`: only those say one sent from here is there — the Mac
    /// knows a number again only from the one who sent it, and a member's message may carry the same (#2688).
    public static func numbers(_ messages: [RoomMessage]) -> Set<String> {
        Set(messages.compactMap { $0.from == RoomSeat.you ? $0.cid : nil })
    }
}

/// What the user sent and the Mac has not said back yet, for one Mac (user #2488; batch2-send.md, batch2-ios.md, as
/// Android's RoomOutbox and the reviews of it):
/// - One line per room, its page's and its topics' together, in the order sent. One still Sending holds back those
///   after it; one Not Sent does not. Retry puts it at the end.
/// - What never left the phone (`APIError.neverLeft`: no network, no address, refused, no such host, the secure
///   connection not made) stays Sending on any Mac: the Mac cannot have it.
/// - What may have reached the Mac (a wait run out, the line cut): on a Mac known to keep the numbers (its last answer
///   came with one) it stays Sending and goes again with the same number; on any other it is Not Sent, sent again
///   only when tapped. Known so before each send, not only when it failed: the Mac's answers to other rooms meanwhile
///   may say it keeps none now; and kept so through a later try that never left the phone (review #2980).
/// - Sent again at once when the connection is back (`connected`); while connected but failing, at the retries' pace;
///   behind (`leave`) not on a timer, nor on one set before it went behind — the app's own `connected` after its
///   check in front sends it (review #2981).
/// - The Mac refused it (an error answer, `Refused`): Not Sent, with why.
/// - Gone once the Mac has it: from its answer, or a read of the room that holds its number among the user's own
///   (`seen`) — at once, even on its way (that send is stopped, and the next goes).
@MainActor @Observable
public final class RoomOutbox {
    /// The Mac would not take it, in the app's words (a picture too large): Not Sent, not tried again by itself.
    public struct Refused: Error, LocalizedError {
        public let why: String
        public init(_ why: String) { self.why = why }
        public var errorDescription: String? { why }
    }

    /// Every one not said back yet, in the order they go.
    public private(set) var items: [RoomOutgoing] = [] { didSet { if !items.contains(where: { $0.state == .sending }) { settled?() } } }

    /// This Mac keeps the numbers (sending again is safe): what its last answer said; nil until one did.
    public private(set) var dedupes: Bool?

    /// Nothing is Sending any more (all gone, or Not Sent): the app lets go of the time it asked for behind.
    @ObservationIgnored public var settled: (@MainActor () -> Void)?

    @ObservationIgnored private let send: @MainActor (RoomOutgoing) async throws -> RoomSaid
    @ObservationIgnored private let said: @MainActor (RoomOutgoing, RoomMessage) -> Void
    @ObservationIgnored private let gone: @MainActor (RoomOutgoing) -> Void
    @ObservationIgnored private let retry: RetrySchedule
    @ObservationIgnored private let random: @Sendable () -> Double
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// How far each room was cleared (`cleared`).
    @ObservationIgnored private var clearedUpTo: [String: Int] = [:]
    /// Behind: nothing is sent again on a timer.
    @ObservationIgnored private var behind = false
    /// The times it went behind, counted: a timer set before the last one does not end its wait.
    @ObservationIgnored private var leaves = 0
    /// Each room's line, going.
    @ObservationIgnored private var draining: [String: Task<Void, Never>] = [:]
    /// Each room's message on its way and its send: stopped when it leaves the line, so the next need not wait.
    @ObservationIgnored private var onTheWay: [String: OnItsWay] = [:]
    /// Each room's message waiting to go again, and what ends its wait.
    @ObservationIgnored private var waits: [String: Wait] = [:]
    /// The connection coming back, counted: one that comes while a send is out is not missed by the wait after it.
    @ObservationIgnored private var wakings = 0
    /// The Macs, counted (`reset`): a send to the last one that ends after says nothing to this one (#2690).
    @ObservationIgnored private var era = 0

    /// `send`: one message to the Mac, its pictures put there first — the Mac's answer, or what went wrong. `said`: the
    /// Mac has it (the page shows the message itself). `gone`: off the line without its answer (Delete, a read that
    /// holds it) — what it came with can be let go.
    public init(send: @escaping @MainActor (RoomOutgoing) async throws -> RoomSaid,
                said: @escaping @MainActor (RoomOutgoing, RoomMessage) -> Void = { _, _ in },
                gone: @escaping @MainActor (RoomOutgoing) -> Void = { _ in },
                retry: RetrySchedule = .standard,
                random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
                sleep: (@Sendable (Duration) async throws -> Void)? = nil) {
        self.send = send
        self.said = said
        self.gone = gone
        self.retry = retry
        self.random = random
        self.sleep = sleep ?? Self.pause
    }

    /// The wait before sending again, a function and not a closure written as `sleep`'s default: built by Xcode 26.6
    /// (Swift 6.3.3) and run on macOS 26 (GitHub's `swift test`), awaiting such a default closure that sleeps aborted
    /// with "freed pointer was not the last allocation" (ConnectionManager's `pause`, fdddb2b7, lead #3042, #3073).
    /// Not seen on an iOS 26 phone, but the app's queue waits with this default, so it is kept clear of the same risk
    /// (review #3098).
    nonisolated private static func pause(_ delay: Duration) async throws {
        try await Task.sleep(for: delay)
    }

    /// Sent now, after those of its room before it.
    public func submit(_ outgoing: RoomOutgoing) {
        var item = outgoing
        item.state = .sending
        item.why = nil
        items.append(item)
        drain(item.room)
    }

    /// Tapped: sent again, with its number, after those waiting now — the user's choice, whether or not the Mac may
    /// have it already. An answer to a message cleared since goes without its quote: with it, the Mac refuses it each
    /// time (409; lead #4590).
    public func retry(_ cid: String) {
        guard var item = items.first(where: { $0.cid == cid }) else { return }
        item.state = .sending
        item.why = nil
        item.mayBeThere = false
        if RoomClear.gone(item.replyTo, clearedUpTo[item.room]) { item.replyTo = nil }
        // One write: a moment with nothing Sending would let go of the time behind just asked for (review #3024).
        var line = items
        line.removeAll { $0.cid == cid }
        line.append(item)
        items = line
        drain(item.room)
    }

    /// Taken off the phone, Sending or Not Sent: not sent again; one on its way is stopped (one the Mac took anyway
    /// is read back with the room, as any message).
    public func remove(_ cid: String) {
        guard let item = items.first(where: { $0.cid == cid }) else { return }
        items.removeAll { $0.cid == cid }
        letGo(item)
    }

    /// `room`'s messages up to `upTo` were cleared (user #4555): what was still to go to one of their topics has nowhere
    /// to go, and leaves the line; how many.
    public func cleared(_ room: String, upTo: Int) -> Int {
        clearedUpTo[room] = max(upTo, clearedUpTo[room] ?? upTo)
        let lost = items.filter { $0.room == room && RoomClear.gone($0.topic, upTo) }
        for item in lost { remove(item.cid) }
        return lost.count
    }

    /// Still on the line: a send of it goes on (its pictures one by one, then the words) only while it is.
    public func holds(_ cid: String) -> Bool { items.contains { $0.cid == cid } }

    /// The connection is back: what waits for it goes now — every room's.
    public func connected() {
        wakings += 1
        for wait in waits.values { wait.end() }
        for room in Set(items.filter { $0.state == .sending }.map(\.room)) { drain(room) }
    }

    /// Behind: what waits is sent again only once the app is back and has checked the connection (`connected`) — a
    /// timer set before is no longer heard, however soon the app is in front again (review #2981).
    public func leave() {
        behind = true
        leaves += 1
    }

    /// In front again: the retries' pace again.
    public func front() { behind = false }

    /// A read of `room`: those whose number it holds among the user's own messages are there — off the line at once,
    /// even one on its way, and the room's next goes. Each one's message is `said` first, as an answer's is: read in
    /// the room, a reply sent to a topic as well is shown in the topic too until the topic's own read has it, and the
    /// other way round (review #2984).
    public func seen(_ room: String, _ messages: [RoomMessage]) {
        let numbers = RoomOutgoing.numbers(messages)
        guard !numbers.isEmpty else { return }
        let there = items.compactMap { item -> (RoomOutgoing, RoomMessage)? in
            guard item.room == room, numbers.contains(item.cid),
                  let message = messages.last(where: { $0.from == RoomSeat.you && $0.cid == item.cid }) else { return nil }
            return (item, message)
        }
        guard !there.isEmpty else { return }
        for (item, message) in there { said(item, message) }
        let cids = Set(there.map(\.0.cid))
        items.removeAll { cids.contains($0.cid) }
        for (item, _) in there { letGo(item) }
    }

    /// Another Mac, or none: nothing of the last one's goes to it.
    public func reset() {
        era += 1
        for task in draining.values { task.cancel() }
        draining = [:]
        for way in onTheWay.values { way.stop() }
        onTheWay = [:]
        for wait in waits.values { wait.end() }
        waits = [:]
        items = []
        clearedUpTo = [:]
        dedupes = nil
    }

    #if DEBUG
    /// The sample screens (no Mac): these stand as they are, nothing is sent.
    public func demo(_ shown: [RoomOutgoing]) { items = shown }
    #endif

    /// Off the line: what it came with let go; its send, if on its way, stopped; its room's wait, if its, ended — the
    /// next goes. Another's wait goes on (#2772).
    private func letGo(_ item: RoomOutgoing) {
        gone(item)
        if let way = onTheWay[item.room], way.cid == item.cid { way.stop() }
        if let wait = waits[item.room], wait.cid == item.cid { wait.end() }
    }

    private func drain(_ room: String) {
        guard draining[room] == nil else { return }
        let era = era
        draining[room] = Task { [weak self] in await self?.run(room, era: era) }
    }

    private func run(_ room: String, era: Int) async {
        defer { if self.era == era { draining[room] = nil } }
        var failures = 0
        while self.era == era, !Task.isCancelled {
            guard let next = items.first(where: { $0.room == room && $0.state == .sending }) else { return }
            // It may be on the Mac already, and this Mac is not known to keep the numbers (any more: another room's
            // answer may have said so while it waited): sent again it could be said twice. A tap (review #2980).
            if next.mayBeThere, dedupes != true {
                notSent(next.cid, why: nil)
                continue
            }
            let woken = wakings
            let send = self.send
            let way = OnItsWay(cid: next.cid, Task { @MainActor in try await send(next) })
            onTheWay[room] = way
            // Taken off the line meanwhile, it ends there and then, its answer or not (#2733): the next goes now.
            let outcome = await way.outcome()
            if onTheWay[room] === way { onTheWay[room] = nil }
            // Another Mac since it went: nothing of its answer is this one's.
            guard self.era == era else { return }
            switch outcome {
            case .success(let answer):
                failures = 0
                // What this Mac does now: one put back to an older version keeps no numbers again (batch2-ios.md §6).
                dedupes = answer.message.cid != nil
                guard holds(next.cid) else { continue }
                // The page has the message itself before this one goes: no moment with neither.
                said(next, answer.message)
                items.removeAll { $0.cid == next.cid }
            case .failure(let error):
                // Off the line meanwhile (Delete, a read that holds it): how its send ended is nothing to it.
                guard holds(next.cid) else { continue }
                let api = error as? APIError
                let way = api?.neverLeft == true || api?.isNetworkFailure == true
                // What it answers was cleared: a Retry goes without that quote, however soon it is tapped.
                if let n = next.replyTo, RoomClear.refusesQuote(api, of: n), let i = items.firstIndex(where: { $0.cid == next.cid }) { items[i].replyTo = nil }
                // It left the phone and no answer came: the Mac may have it, from now on (review #2980).
                if way, api?.neverLeft != true, let i = items.firstIndex(where: { $0.cid == next.cid }) { items[i].mayBeThere = true }
                let mayBeThere = items.first { $0.cid == next.cid }?.mayBeThere == true
                if way, !mayBeThere || dedupes == true {
                    // Kept, and sent again with its number: once the connection is back where there is none; while
                    // there is one, at the retries' pace.
                    failures += 1
                    let pace = Self.forConnection(api) ? nil : retry.delay(afterFailures: failures, random: random())
                    await wait(room, next.cid, pace: pace, woken: woken)
                    continue
                }
                // A Mac that may not know it again, and it may have it: sending it twice could say it twice. A tap.
                notSent(next.cid, why: way ? nil : error.localizedDescription)
            }
        }
    }

    private func notSent(_ cid: String, why: String?) {
        guard let i = items.firstIndex(where: { $0.cid == cid }) else { return }
        items[i].state = .notSent
        items[i].why = why
    }

    /// No way to the Mac now (no network, no address, a certificate not the paired one): only the connection back helps.
    private static func forConnection(_ error: APIError?) -> Bool {
        switch error {
        case .offline?, .unreachable?, .pinMismatch?: return true
        default: return false
        }
    }

    /// `cid`, `room`'s first, waits: until the connection is back (`connected`) — or was since `woken` — or it leaves
    /// the line, or `pace` has gone by in front, the app not behind since.
    private func wait(_ room: String, _ cid: String, pace: Duration?, woken: Int) async {
        guard wakings == woken, holds(cid) else { return }
        let wait = Wait(cid: cid)
        waits[room] = wait
        var timer: Task<Void, Never>?
        // Behind now: no timer — it waits for the connection checked in front.
        if let pace, !behind {
            let sleep = self.sleep
            let leaves = leaves
            timer = Task { [weak self] in
                try? await sleep(pace)
                // Behind when it is due, or since it was set (back in front before the connection's check, review
                // #2981): it waits for that check.
                guard !Task.isCancelled, let self, !self.behind, self.leaves == leaves else { return }
                wait.end()
            }
        }
        await wait.until()
        timer?.cancel()
        if waits[room] === wait { waits[room] = nil }
    }

    /// One message's send: what it came to, or stopped — whichever is first.
    @MainActor private final class OnItsWay {
        let cid: String
        private let task: Task<RoomSaid, Error>
        private var ended: Result<RoomSaid, Error>?
        private var resume: CheckedContinuation<Result<RoomSaid, Error>, Never>?

        init(cid: String, _ task: Task<RoomSaid, Error>) {
            self.cid = cid
            self.task = task
            Task { [weak self] in
                let result = await task.result
                self?.end(result)
            }
        }

        func outcome() async -> Result<RoomSaid, Error> {
            if let ended { return ended }
            return await withCheckedContinuation { resume = $0 }
        }

        /// Off the line: its send is let go of, and what it came to is that.
        func stop() {
            task.cancel()
            end(.failure(CancellationError()))
        }

        private func end(_ result: Result<RoomSaid, Error>) {
            guard ended == nil else { return }
            ended = result
            resume?.resume(returning: result)
            resume = nil
        }
    }

    /// One wait, ended once.
    @MainActor private final class Wait {
        let cid: String
        private var ended = false
        private var resume: CheckedContinuation<Void, Never>?

        init(cid: String) { self.cid = cid }

        func until() async {
            guard !ended else { return }
            await withCheckedContinuation { resume = $0 }
        }

        func end() {
            ended = true
            resume?.resume()
            resume = nil
        }
    }
}

/// When what waits in a `RoomOutbox` goes again, from the connection's news (batch2-ios.md §4): an address where
/// there was none, or another — the network gone and back on the same Wi-Fi is none and then the one kept (#2689).
public struct OutboxWakes: Sendable {
    private var endpoint: APIEndpoint?

    public init() {}

    /// The connection is now at `now` (nil: none): true when what waits should go.
    public mutating func connection(_ now: APIEndpoint?) -> Bool {
        let before = endpoint
        endpoint = now
        return now != nil && now != before
    }

    /// Another Mac: nothing of the last one's is known.
    public mutating func reset() { endpoint = nil }
}
