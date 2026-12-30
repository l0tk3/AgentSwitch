import Foundation
import Observation

/// A room's last clearing, as the service writes it: when, and up to which message.
public struct RoomCleared: Decodable, Sendable, Hashable {
    /// Milliseconds since 1970.
    public let at: Int64
    public let seq: Int

    public init(at: Int64 = 0, seq: Int) {
        self.at = at
        self.seq = seq
    }

    private enum CodingKeys: String, CodingKey { case at, seq }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int.self, forKey: .seq)
        at = (try? c.decode(Int64.self, forKey: .at)) ?? 0
    }

    static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> RoomCleared? {
        (try? c.decodeIfPresent(RoomCleared.self, forKey: key)).flatMap { $0 }
    }
}

/// Clear Messages (user #4555): `POST /rooms/:id/clear` takes away all that was said in a room, its topics too; the
/// members, tasks, notes and files stay, and the numbers go on from where they were. Which messages are gone is the
/// service's to say (`cleared.seq`: up to that number), never told from numbers grown smaller: the room may have been
/// cleared from another device, and more said in it since. The Mac's `RoomClear`, in its words.
public enum RoomClear {
    public static let says = "群里的消息和话题都会删掉，找不回来；还没送到成员手里的消息也不再送。成员、任务、笔记和共享文件都留着。成员看过的内容，它们自己的会话里还记得。\n\n想留一份，先点 Export First… 导出。"

    public static func question(_ name: String) -> String { "清空“\(name)”的消息？" }

    /// Whether message `n` was taken away by a clearing up to `cleared`; nil: never cleared.
    public static func gone(_ n: Int?, _ cleared: Int?) -> Bool {
        guard let n, let cleared else { return false }
        return n <= cleared
    }

    /// Said when replies to its topics that had not gone yet went with them.
    public static func lost(_ n: Int) -> String { "消息已清空，\(n) 条还没发出的话题回复也一起没了" }
    /// Said of a `#n` that went with them, and of a topic whose page was open.
    public static func wentWith(_ seq: Int) -> String { "#\(seq) 已随消息清空" }
    /// The service refused an answer because the message it answers went with the room's (409): only that quote is
    /// let go of, no other refusal is taken for it (review #4627, #4632).
    static func refusesQuote(_ error: APIError?, of replyTo: Int) -> Bool {
        guard case .http(409, let message)? = error else { return false }
        return message.contains("#\(replyTo) 已随群消息一起清空")
    }
    /// A notification (its `userInfo`) told of a message of `room` on `mac` that was cleared.
    public static func told(_ info: [AnyHashable: Any], room: String, upTo: Int, mac: String) -> Bool {
        guard info["room"] as? String == room, let of = (info["mac"] as? String).flatMap(CertificatePin.normalize), of == CertificatePin.normalize(mac) else { return false }
        return gone(info["seq"] as? Int, upTo)
    }
    public static let topicGone = "消息已清空，这个话题也没了"
}

/// The room was cleared from elsewhere after the user was asked: the service took nothing away (409), and says how far
/// it is cleared now.
public struct RoomClearedSince: Error, LocalizedError {
    public let cleared: RoomCleared
    public let message: String
    public var errorDescription: String? { message.isEmpty ? "这个群刚刚已经清空过，没有再清" : message }
}

/// How far each Mac's rooms were cleared, for the notifications: one on its way to the shade is weighed against it as it
/// arrives (review #4669). Asked from any thread.
public final class RoomNoticesCleared: @unchecked Sendable {
    private struct Place: Hashable { let mac: String, room: String }
    private let lock = NSLock()
    private var upTo: [Place: Int] = [:]

    public init() {}

    public func note(_ room: String, upTo n: Int, mac: String) {
        guard let mac = CertificatePin.normalize(mac) else { return }
        lock.withLock { upTo[Place(mac: mac, room: room)] = max(n, upTo[Place(mac: mac, room: room)] ?? n) }
    }

    /// What a notification (its `userInfo`) tells of was cleared.
    public func took(_ info: [AnyHashable: Any]) -> Bool {
        guard let room = info["room"] as? String, let mac = (info["mac"] as? String).flatMap(CertificatePin.normalize),
              let n = lock.withLock({ upTo[Place(mac: mac, room: room)] }) else { return false }
        return RoomClear.told(info, room: room, upTo: n, mac: mac)
    }
}

/// How far each room of the Mac in use was cleared, as it last said, by whichever read, answer or device; never taken
/// back by an older answer. What comes is weighed against this as it is when it comes, not as it was when it was
/// asked for (lead #4614).
@MainActor @Observable
public final class RoomClearings {
    private var seqs: [String: Int] = [:]

    public init() {}

    public func upTo(_ room: String) -> Int? { seqs[room] }

    /// True when it is news: further than was known.
    @discardableResult
    public func note(_ room: String, _ upTo: Int?) -> Bool {
        guard let upTo, upTo > (seqs[room] ?? -1) else { return false }
        seqs[room] = upTo
        return true
    }

    /// Another Mac.
    public func reset() { seqs = [:] }

    /// The list without what was cleared since it was read, what it says of clearings noted first: the rooms news to
    /// this are in `news`.
    public func take(_ list: RoomList) -> (list: RoomList, news: [String]) {
        let news = list.rooms.filter { note($0.id, $0.cleared?.seq) }.map(\.id)
        return (current(list), news)
    }

    public func current(_ list: RoomList) -> RoomList {
        RoomList(rooms: list.rooms.map { room in upTo(room.id).map(room.clearedUpTo) ?? room })
    }

    public func current(_ topics: [RoomFollowedTopic]) -> [RoomFollowedTopic] {
        topics.filter { !RoomClear.gone($0.n, upTo($0.room)) }
    }

    /// What still waits on the user: a question went with its message; a member's screen or a stuck topic waits still,
    /// without the topic that is gone.
    public func current(_ items: [RoomAttentionItem]) -> [RoomAttentionItem] {
        items.compactMap { item in
            let upTo = upTo(item.room)
            if item.kind == .question, RoomClear.gone(item.seq, upTo) { return nil }
            return RoomClear.gone(item.topic, upTo) ? item.withoutTopic() : item
        }
    }
}

/// What the user does to a room's messages at once, each asked for once until it is answered.
public enum RoomDeedKind: Sendable, Hashable, CaseIterable {
    case clear, delete, tell, recall

    /// What is done to messages chosen, in the order of its buttons.
    public static let ofMessages: [RoomDeedKind] = [.delete, .tell, .recall]

    /// Its button (the same words as on one message).
    public var word: String {
        switch self {
        case .clear: return "Clear Messages"
        case .delete: return "删除"
        case .tell: return "删除并告诉成员"
        case .recall: return "撤回并退回成员"
        }
    }

    private var undone: String {
        switch self {
        case .clear: return "没有清空"
        case .delete, .tell: return "没有删除"
        case .recall: return "没有撤回"
        }
    }

    /// What is said while it goes on.
    public func going(_ count: Int) -> String {
        switch self {
        case .clear: return "正在清空消息…"
        case .delete, .tell: return "正在删除 \(count) 条消息…"
        case .recall: return "正在撤回 \(count) 条消息，成员一个一个退回，可能要几十秒…"
        }
    }

    /// Why it was not done. A service without the route answers 404 with nothing or `not found`. No answer to one that
    /// left the phone is not said to have failed: the Mac may have done it, or be doing it.
    public func why(_ error: any Error) -> String {
        if error is RoomClearedSince { return "\(undone)：\(error.localizedDescription)" }
        switch error as? APIError {
        case .http(404, let message)? where message.isEmpty || message.lowercased() == "not found":
            return "\(undone)：这个群所在那台 Mac 的服务版本较旧，请先更新"
        case .http(let status, _)? where status < 500 || status == 503: return "\(undone)：\(error.localizedDescription)"
        case .unauthorized?: return "\(undone)：\(error.localizedDescription)"
        case let api? where api.neverLeft: return "\(undone)：\(error.localizedDescription)"
        default: break
        }
        switch self {
        case .clear: return "没有收到确认，消息可能已经清空，请看一眼群里还有没有"
        case .recall: return "没有收到确认，消息可能已经删掉，成员可能还在退回，请先看一眼群里再决定要不要再撤回"
        case .delete, .tell: return "没有收到确认，消息可能已经删掉，请看一眼群里还有没有"
        }
    }
}

/// What a 撤回 came to: the members taken back, and those that could not be.
public struct RoomRecalled: Sendable, Hashable {
    public let back: [String]
    public let missed: [RoomRecallMiss]

    public init(back: [String] = [], missed: [RoomRecallMiss] = []) {
        self.back = back
        self.missed = missed
    }

    /// In a line or two; nil: nobody had to go back. Only who could not and why: the service tells those it handed the
    /// message to, not one that only sent it (lead #4614).
    public var says: String? {
        var lines: [String] = []
        if !back.isEmpty { lines.append("已退回：" + RoomPicks.names(back)) }
        if !missed.isEmpty { lines.append("这些成员没能退回：" + missed.map { "@\($0.handle)：\($0.why)" }.joined(separator: "；")) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// Several of a room's messages chosen (user #4561): what may be done with them, and what the user is asked first. Not all
/// of them need be on the page (user #4742): all of a member's, or all between two, are chosen by their numbers.
public struct RoomPicks: Sendable, Hashable {
    /// The most the service deletes at once; one before `messages/numbers` takes `mostBefore`.
    public static let most = 5000
    public static let mostBefore = 200
    /// The most it recalls at once: each is looked for in the members' records.
    public static let mostRecalled = 200

    /// Their numbers.
    public private(set) var seqs: Set<Int>
    /// The same in the order they were chosen: 「选到这里」 starts at the first of them; what it brought in goes from its
    /// start to its other end, all of a member's from the oldest (lead #4802).
    private var order: [Int]
    /// All of a member's chosen: how many earlier ones there are than go at once. Said while they are as they were chosen,
    /// not once one is let go of or added: which stay is not known then (lead #4811).
    public private(set) var left = 0
    /// All of a member's chosen, none let go of since.
    public private(set) var isAll = false

    /// Nil: none yet.
    public init(_ first: Int? = nil) {
        order = first.map { [$0] } ?? []
        seqs = Set(order)
    }

    private static func gone(_ shown: [RoomMessage]) -> Set<Int> { Set(shown.lazy.filter { $0.deleted }.map(\.seq)) }

    /// The chosen that can still be, oldest first: one the page shows deleted meanwhile, here or elsewhere, is not among
    /// them; one not on the page is.
    public func live(in shown: [RoomMessage]) -> [Int] { seqs.subtracting(Self.gone(shown)).sorted() }

    /// Where 「选到这里」 starts; nil: none is chosen any more.
    public func first(in shown: [RoomMessage]) -> Int? {
        let gone = Self.gone(shown)
        return order.first { !gone.contains($0) }
    }

    /// Chosen or not any more; false when as many as go at once are (those gone since not counted).
    public mutating func toggle(_ seq: Int, in shown: [RoomMessage], most: Int = Self.mostBefore) -> Bool {
        if seqs.contains(seq) { drop([seq]); return true }
        return add([seq], in: shown, most: most)
    }

    /// These too, in this order, but those known to be deleted; false, and none of them, when that is more than go at once.
    public mutating func add(_ more: some Sequence<Int>, in shown: [RoomMessage], most: Int) -> Bool {
        var now = self
        let gone = Self.gone(shown)
        now.drop(gone)
        for n in more where !gone.contains(n) && now.seqs.insert(n).inserted {
            now.order.append(n)
            now.left = 0
        }
        guard now.seqs.count <= most else { return false }
        self = now
        return true
    }

    /// Not chosen any more; false: none of them was.
    @discardableResult
    public mutating func drop(_ gone: Set<Int>) -> Bool {
        guard !seqs.isDisjoint(with: gone) else { return false }
        seqs.subtract(gone)
        order.removeAll(where: gone.contains)
        left = 0
        isAll = false
        return true
    }

    /// All of a member's, as the service counted them, oldest first: `left` earlier ones are more than go at once.
    public mutating func all(_ numbers: [Int], left: Int) {
        seqs = Set(numbers)
        order = numbers
        self.left = left
        isAll = true
    }

    public mutating func none() { self = RoomPicks() }

    /// Without those cleared; nil: none left.
    public func clearedUpTo(_ upTo: Int) -> RoomPicks? {
        var now = self
        now.drop(seqs.filter { RoomClear.gone($0, upTo) })
        now.left = 0
        return now.seqs.isEmpty ? nil : now
    }

    /// One that can be chosen: not deleted, and on the Mac.
    public static func can(_ m: RoomMessage) -> Bool { !m.deleted && m.seq > 0 }

    /// Whether a room seat supports rewinding in place: local non-`grok` seats only (`agy` enabled in `#6813`, remote seats excluded per `#6834`, `#7037`).
    public static func canRewind(_ seat: RoomSeat) -> Bool {
        !seat.isRemote && seat.card?.agent != "grok"
    }

    /// 撤回 has someone to take back: its sender, whom it is for, or a member that read it by itself with `room_read` —
    /// one that names nobody too (lead #4614, the service's `recallAll`). Excludes remote and non-rewindable (`grok`) seats.
    public static func recallable(_ m: RoomMessage, in detail: RoomDetail) -> Bool {
        guard !m.deleted else { return false }
        if !takenBack(detail, [m]).isEmpty { return true }
        let involved = Set(([m.from] + m.to).filter { $0 != RoomSeat.you })
        guard !involved.isEmpty else { return false }
        let seats = involved.compactMap { detail.seat($0) }
        if !seats.isEmpty && seats.allSatisfy({ !canRewind($0) || $0.left != nil }) { return false }
        return m.recallable
    }

    /// `unseen`: how many more are chosen that are not on the page; whom those were for is the service's to know.
    public static func offers(_ kind: RoomDeedKind, _ messages: [RoomMessage], unseen: Int = 0, in detail: RoomDetail) -> Bool {
        switch kind {
        case .clear: return false
        case .delete: return !messages.isEmpty || unseen > 0
        case .tell: return unseen > 0 || messages.contains { $0.to.contains { $0 != RoomSeat.you } }
        case .recall:
            guard messages.count + unseen <= mostRecalled else { return false }
            if unseen > 0 { return detail.sessions.contains(where: canRewind) }
            return messages.contains { recallable($0, in: detail) }
        }
    }

    /// Why several cannot be recalled though they can be deleted.
    public static let tooManyToRecall = "一次最多撤回 \(mostRecalled) 条，超过的只能删除"

    /// The members seated that recalling `messages` takes back, by the service's rule: who sent one, whom one has reached
    /// (not one still on its way, which is withdrawn), who read one by itself. In the order of the room's seats.
    /// `from`: who sent others chosen, not on the page.
    public static func takenBack(_ detail: RoomDetail, _ messages: [RoomMessage], from: String? = nil) -> [String] {
        var who: Set<String> = from.map { [$0] } ?? []
        for m in messages where !m.deleted {
            let receipts = detail.receipts[m.seq] ?? [:]
            who.insert(m.from)
            who.formUnion(m.to.filter { receipts[$0] != .sent && receipts[$0] != .queued })
            who.formUnion(detail.reads[m.seq] ?? [])
        }
        return detail.sessions.filter(canRewind).map(\.handle).filter(who.contains)
    }

    static func names(_ who: [String]) -> String { who.map { "@" + $0 }.joined(separator: "、") }

    private static let place = "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到"

    /// Asked before `kind` is done to several. `unseen`: how many of them are not on the page; `left`: of all a member's,
    /// how many earlier ones stay.
    public static func asks(_ kind: RoomDeedKind, count: Int, back who: [String], unseen: Int = 0, left: Int = 0) -> String {
        let stay = left > 0 ? "\n\n一次最多 \(most) 条，只选了最新的；更早的 \(left) 条没有选上，这次不会删，删完可以再选。" : ""
        switch kind {
        case .clear: return RoomClear.says
        case .delete: return "删除选中的 \(count) 条？\(place)；已经收到的成员看过了，删不掉它记得的内容。" + stay
        case .tell: return "删除选中的 \(count) 条？\(place)；已经收到的成员会收到一句，让它忽略这些消息。" + stay
        case .recall:
            let others = unseen > 0 ? "其中 \(unseen) 条还没加载出来，收到或读过它们的成员也会退回。" : ""
            let back = who.isEmpty ? (unseen > 0 ? others : "没有成员需要退回。")
                : others + "再让 \(names(who)) 一个一个退回：每个只退一次，退到它最早碰到其中一条之前，之后没选中的消息会重新送给它。只退对话，它改过的文件不动；退不回的会列出是谁、为什么。可能要几十秒。"
            return "撤回选中的 \(count) 条？先全部删掉，" + back
        }
    }

    /// Asked before one is deleted, its box offering what may be done.
    public static func asksOne(_ m: RoomMessage, in detail: RoomDetail, back who: [String]) -> String {
        var says = place + "；已经收到的成员看过了，删不掉它记得的内容"
        says += offers(.tell, [m], in: detail) ? "——选「删除并告诉成员」会发一句让它们忽略这条。" : "。"
        guard recallable(m, in: detail) else { return says }
        says += "「撤回并退回成员」会把发它的成员退回到发之前、收到或读过它的成员退回到那之前（只退对话，代码不动），退不回的会列出是谁、为什么。"
        return who.isEmpty ? says : says + "会退回：\(names(who))。"
    }
}

/// What the user is asked about before it is done, all of it as it was when the box opened: on which Mac, in which
/// room, to which messages, and how far the room was cleared (lead #4598, review #4633). `kind` nil: one message's
/// `删除消息…`, its kind chosen in the box; `.clear`: the room.
@MainActor
public struct RoomAsking: Equatable {
    public let call: MacCall
    public let room: String
    /// Who was called what when it was asked (`RoomChoice.moved`).
    var names = 0
    /// How far the room was cleared, as was known then; nil: never.
    public let clearedUpTo: Int?
    /// Those of them that are on the page.
    public let messages: [RoomMessage]
    /// Their numbers, oldest first: these and no others are deleted, whatever is said while the box is up.
    public let seqs: [Int]
    public let kind: RoomDeedKind?
    /// The members a recall takes back.
    public let back: [String]
    /// What the box offers and says.
    public let offers: [RoomDeedKind]
    public let says: String

    /// To clear the room.
    public init(clear room: String, clearedUpTo: Int?, call: MacCall) {
        self.call = call
        self.room = room
        self.clearedUpTo = clearedUpTo
        messages = []
        seqs = []
        kind = .clear
        back = []
        offers = [.clear]
        says = RoomClear.says
    }

    /// Nil: none of them can be deleted (any more). `unseen`: those chosen that are not on the page, by number; `from`:
    /// they are all this member's; `left`: how many earlier ones of its stay.
    public init?(_ messages: [RoomMessage], unseen: [Int] = [], from: String? = nil, left: Int = 0, kind: RoomDeedKind?, in detail: RoomDetail, clearedUpTo: Int?, call: MacCall) {
        self.clearedUpTo = clearedUpTo
        let going = messages.filter(RoomPicks.can)
        guard kind == nil ? !going.isEmpty : !going.isEmpty || !unseen.isEmpty else { return nil }
        seqs = (going.map(\.seq) + unseen).sorted()
        self.call = call
        self.room = detail.room.id
        self.messages = going
        self.kind = kind
        let back = RoomPicks.takenBack(detail, going, from: unseen.isEmpty ? nil : from)
        self.back = back
        offers = kind.map { [$0] } ?? RoomDeedKind.ofMessages.filter { RoomPicks.offers($0, going, in: detail) }
        says = kind.map { RoomPicks.asks($0, count: going.count + unseen.count, back: back, unseen: unseen.count, left: left) }
            ?? RoomPicks.asksOne(going[0], in: detail, back: back)
    }

    public var head: String { kind?.word ?? "删除 #\(seqs[0])" }

    /// The yes is still to what was asked, as things are at the tap: the same Mac, the room cleared no further, and
    /// the same messages chosen and there (`chosen`). A box still up for a moment after sends nothing.
    public func stands(clearedUpTo now: Int?, chosen: [Int]) -> Bool {
        call.isNow && (now ?? 0) == (clearedUpTo ?? 0) && (kind == .clear || chosen == seqs)
    }
}

/// One clearing, deleting or recalling of a room's messages: under way, or what it came to until that is put away.
public struct RoomDeed: Sendable, Hashable {
    /// Counts them: a page does once what each asks of it.
    public let n: Int
    public let kind: RoomDeedKind
    /// The messages it is of; none for a clearing.
    public let seqs: [Int]
    /// Of a clearing: how far the room had been cleared when it was asked (0: never).
    public let after: Int
    public fileprivate(set) var running = true
    /// The Mac did it.
    public fileprivate(set) var done = false
    /// What it came to, to be read; nil: nothing to say.
    public fileprivate(set) var says: String?

    public var failed: Bool { !running && !done }
}

/// What the user does to a room's messages at once (user #4555, #4561), one at a time in each room and each sent once: a
/// recall takes tens of seconds, and its page may be left and opened again meanwhile — it goes on, and is not to be
/// pressed again, nor the room cleared, until it is answered. Kept past the page, by room; another Mac's are let go.
@MainActor @Observable
public final class RoomDeeds {
    private var states: [String: RoomDeed] = [:]
    @ObservationIgnored private var count = 0
    @ObservationIgnored private let cleared: @MainActor (String, RoomCleared) -> Void

    /// `cleared`: a clearing was answered, from its own answer, whatever becomes of the next read.
    public init(cleared: @escaping @MainActor (String, RoomCleared) -> Void) { self.cleared = cleared }

    public func of(_ room: String) -> RoomDeed? { states[room] }
    public func running(_ room: String) -> Bool { states[room]?.running == true }

    /// The one started; nil, with nothing sent: another is under way in the room, no message, or another Mac was chosen.
    @discardableResult
    public func start(_ kind: RoomDeedKind, in room: String, _ seqs: [Int] = [], after: Int = 0, call: MacCall) -> Task<Void, Never>? {
        guard call.isNow, !running(room), kind == .clear || !seqs.isEmpty else { return nil }
        count += 1
        let deed = RoomDeed(n: count, kind: kind, seqs: seqs, after: after)
        states[room] = deed
        return Task {
            // Nil: another Mac was chosen meanwhile; its deeds went with it, and a room of the same number is not this one.
            guard let got = await call.ask({ try await deed.ask($0, room) }) else { return }
            // Only what holds the room lets go of it.
            guard var end = states[room], end.n == deed.n else { return }
            end.running = false
            switch got {
            case .success(let answer):
                end.done = true
                end.says = answer.says
                states[room] = end
                if let up = answer.cleared { cleared(room, up) }
            case .failure(let error):
                end.says = kind.why(error)
                states[room] = end
                // Cleared elsewhere since: what that took away goes here too, and it is not asked for again.
                if let since = error as? RoomClearedSince { cleared(room, since.cleared) }
            }
        }
    }

    /// What it came to has been read.
    public func putAway(_ room: String) {
        if states[room]?.running == false { states[room]?.says = nil }
    }

    /// Another Mac.
    public func reset() { states = [:] }
}

extension RoomDeed {
    struct Answer: Sendable { var says: String?; var cleared: RoomCleared? }

    /// One alone goes the way it always did, which an older service has too.
    func ask(_ api: AgentSwitchAPI, _ room: String) async throws -> Answer {
        switch kind {
        case .clear:
            return Answer(cleared: try await api.clearRoom(room, after: after))
        case .delete, .tell:
            if seqs.count == 1 { try await api.deleteRoomMessage(room: room, seq: seqs[0], tell: kind == .tell) }
            else { try await api.deleteRoomMessages(room: room, seqs: seqs, tell: kind == .tell) }
            return Answer()
        case .recall:
            let recalled = seqs.count == 1 ? try await api.recallRoomMessage(room: room, seq: seqs[0])
                : try await api.recallRoomMessages(room: room, seqs: seqs)
            return Answer(says: recalled.says)
        }
    }
}
