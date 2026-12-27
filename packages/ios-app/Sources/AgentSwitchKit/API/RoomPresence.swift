import Foundation

/// Who is in a room and what each is at (#1045, as the Mac's room page: user #543): the members' faces under the room's
/// name, each with its state's dot, and those answering now at the timeline's end, three dots in a bubble.
public extension RoomSeat {
    /// Answering here now: seated, its session working — not at another room's work or its user's, not trying its
    /// service again, not failed, not compacting (the Mac's `typing`).
    var answering: Bool {
        !isUser && here && state == .busy && !elsewhere && !retrying && failedLine == nil && !compacting
    }

    /// The dot on its face: what it is at, as `SeatState.mark` — red once its last turn failed.
    /// Suppresses waiting/busy/failed/retrying dots when the active turn belongs to another room (`elsewhere == true`, `#6229`).
    var dot: SeatState.Mark {
        guard here else { return .ended }
        if !elsewhere, failedLine != nil, state != .exited { return .red }
        if !elsewhere, retrying, state == .busy { return .spinner }
        if busyElsewhere { return .held }
        return state?.mark ?? .ended
    }
}

public extension RoomDetail {
    /// The members answering now; none while the room is paused.
    var typing: [RoomSeat] { room.paused ? [] : seats.filter(\.answering) }

    /// The faces under the room's name: the members seated here, not the user; those that need the user first, then
    /// those at work, then the rest as they sat down.
    var strip: [RoomSeat] {
        let here = seats.filter { !$0.isUser && $0.here }
        func rank(_ s: RoomSeat) -> Int {
            switch s.dot {
            case .amber, .red: 0
            case .spinner: 1
            default: 2
            }
        }
        return here.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }
}

/// The members under the room's name, in place of the Members bar that took a row off the timeline (user #2462,
/// #3113; concept #2470): `RoomDetail.strip`'s faces, four at most, then what is left of them and what matters most —
/// how many wait for the user (one that went wrong needs the user too), else how many are at work, else how many
/// there are: `+2 · 2 个等你`.
public enum RoomTitleMembers {
    public static let faces = 4

    public static func words(_ seats: [RoomSeat]) -> String {
        let more = seats.count - faces
        return more > 0 ? "+\(more) · \(word(seats))" : word(seats)
    }

    /// What matters most of `seats`: `2 个等你`, else `2 个工作中`, else `3 位成员`.
    public static func word(_ seats: [RoomSeat]) -> String {
        let needs = seats.filter { $0.dot == .amber || $0.dot == .red }.count
        let busy = seats.filter { $0.dot == .spinner }.count
        return needs > 0 ? "\(needs) 个等你" : busy > 0 ? "\(busy) 个工作中" : "\(seats.count) 位成员"
    }
}

/// The whole line under the room's name (user #3113; lead #3321, as the phone's review #3320): the faces and their
/// words (`n Sessions` while none is seated), whether it is paused, when it dissolves. Where the bar is narrow, said
/// narrower, never without the pause nor the time: `ways`, widest first, of which the page shows the first that fits.
public enum RoomTitleLine {
    /// One way to say it: the first `faces` of the strip, then `text`.
    public struct Way: Sendable, Hashable {
        public let faces: Int
        public let text: String
        public init(faces: Int, text: String) { self.faces = faces; self.text = text }
    }

    /// Widest first: every face and all the words; when it dissolves said short (`RoomLifetime.saysShort`); the words
    /// without `+n`; a face fewer at a time, down to one; that face, the pause and the time; the pause and the time;
    /// paused said as the list's widget says it, `‖ 5h后解散`. While it is neither paused nor dissolving, the one face
    /// and its word are the last.
    public static func ways(seats: [RoomSeat], sessions: Int, paused: Bool, life: String?, lifeShort: String?) -> [Way] {
        let tail = [paused ? "Paused" : nil, life].compactMap { $0 }
        let short = [paused ? "Paused" : nil, lifeShort ?? life].compactMap { $0 }
        func line(_ parts: [String]...) -> String { parts.flatMap { $0 }.joined(separator: " · ") }
        var ways: [Way] = []
        if seats.isEmpty {
            let head = ["\(sessions) \(sessions == 1 ? "Session" : "Sessions")"]
            ways.append(Way(faces: 0, text: line(head, tail)))
            ways.append(Way(faces: 0, text: line(head, short)))
            if !short.isEmpty { ways.append(Way(faces: 0, text: line(short))) }
        } else {
            let most = min(seats.count, RoomTitleMembers.faces)
            ways.append(Way(faces: most, text: line([RoomTitleMembers.words(seats)], tail)))
            ways.append(Way(faces: most, text: line([RoomTitleMembers.words(seats)], short)))
            for k in stride(from: most, through: 1, by: -1) {
                ways.append(Way(faces: k, text: line([RoomTitleMembers.word(seats)], short)))
            }
            if !short.isEmpty {
                ways.append(Way(faces: 1, text: line(short)))
                ways.append(Way(faces: 0, text: line(short)))
            }
        }
        if paused { ways.append(Way(faces: 0, text: ["‖", lifeShort ?? life].compactMap { $0 }.joined(separator: " "))) }
        var seen = Set<Way>()
        return ways.filter { seen.insert($0).inserted }
    }

    /// All of it, for the screen reader whatever way is shown: the widest.
    public static func spoken(seats: [RoomSeat], sessions: Int, paused: Bool, life: String?) -> String {
        ways(seats: seats, sessions: sessions, paused: paused, life: life, lifeShort: nil)[0].text
    }
}

public enum RoomTyping {
    /// `@a 正在输入…`, `@a、@b 都在输入…`, past three `@a、@b 等 4 人都在输入…`; nil: nobody (the Mac's words).
    public static func line(_ handles: [String]) -> String? {
        switch handles.count {
        case 0: return nil
        case 1: return "@\(handles[0]) 正在输入…"
        case 2, 3: return handles.map { "@\($0)" }.joined(separator: "、") + " 都在输入…"
        default: return handles.prefix(2).map { "@\($0)" }.joined(separator: "、") + " 等 \(handles.count) 人都在输入…"
        }
    }

    /// One face at the timeline's end as it is read aloud: who is answering, and that it opens the member's card
    /// (lead #2443, review #2444; the Mac's words). Each its own, so two answering at once can each be opened.
    public static func face(_ handle: String) -> String { "@\(handle) 正在输入，查看成员详情" }
}

/// A member's turn, read on its card (#1045, as the Mac's thinking sheet, user #350): what it was last asked and all it
/// did after — what it thought, the steps it took, what it said.
public enum RoomTurn {
    /// The items from the last thing it was asked on; all of them when what is read holds nothing asked.
    public static func last(_ items: [RecordItem]) -> [RecordItem] {
        guard let start = items.lastIndex(where: { $0.kind == .user }) else { return items }
        return Array(items[start...])
    }

    /// Pages read back at most for the last thing asked (review #1205): a turn longer than that is shown from where
    /// the reading stopped, and says so.
    public static let pages = 5
    public static let pageSize = 40

    /// The failure Retry was pressed on, as the room said it then.
    public struct Failure: Sendable, Hashable {
        public let terminal: String
        /// Nil: the agent had not said its session (sent as null).
        public let session: String?
        public let at: Int64
        public init(terminal: String, session: String?, at: Int64) { self.terminal = terminal; self.session = session; self.at = at }
    }

    /// What became of a Retry.
    public enum Retried: Sendable, Equatable {
        case sent
        /// Nothing went, and why.
        case refused(String)
        /// It may have gone: no answer, one lost further on, or the agent did not confirm it (504).
        case unsure
    }

    public static let tooOld = "Mac 上的服务版本较旧，不能从这里重试，请先更新 Mac。"
    public static let gone = "它的终端已经不在了。"
}

extension AgentSwitchAPI {
    /// OpenCode is given it through its own service, which may take a moment.
    static let retryTimeout: TimeInterval = 20

    /// A member's failed turn goes on (docs/terminal-v0.md 失败后点 Retry): the service looks, right before it types,
    /// that it is still that failure in that session, at rest, its input box empty, and takes the same failure once.
    /// Sent once; never `/input` in its place, which types whatever is there by then (review #4301, lead #4311).
    public func retryFailedTurn(_ failure: RoomTurn.Failure) async -> RoomTurn.Retried {
        await sendRetry(["terminals", failure.terminal, "retry"], failure: failure)
    }

    /// Retries a cross-node remote seat's failed turn via Host A proxy (`POST /rooms/:id/seats/:handle/retry`, `#6229`).
    public func retryRemoteFailedTurn(_ handle: String, in room: String, failure: RoomTurn.Failure) async -> RoomTurn.Retried {
        await sendRetry(["rooms", room, "seats", handle, "retry"], failure: failure)
    }

    private func sendRetry(_ path: [String], failure: RoomTurn.Failure) async -> RoomTurn.Retried {
        struct Body: Encodable {
            let session: String?, failedAt: Int64
            enum Keys: String, CodingKey { case session, failedAt }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(session, forKey: .session)
                try c.encode(failedAt, forKey: .failedAt)
            }
        }
        struct Coded: Decodable { let code: String?; let error: String? }
        do {
            let body = try JSONEncoder().encode(Body(session: failure.session, failedAt: failure.at))
            let (data, response) = try await exchange("POST", path, query: [], body: body, timeout: Self.retryTimeout)
            // A route it does not know and a terminal that is no more are both 404; the second has a code (lead #4335).
            if response.statusCode == 404 {
                let decoded = try? JSONDecoder().decode(Coded.self, from: data)
                if decoded?.code == "gone" { return .refused(RoomTurn.gone) }
                if let msg = decoded?.error, !msg.isEmpty, msg.lowercased() != "not found" {
                    return .refused("没有重试：\(msg)")
                }
                return .refused(RoomTurn.tooOld)
            }
            try Self.check(data, response)
            return .sent
        } catch APIError.http(let status, _) where status >= 500 {
            return .unsure
        } catch let error as APIError {
            switch error {
            case .http, .unauthorized: return .refused("没有重试：\(error.localizedDescription)")
            default: return error.neverLeft ? .refused("没有重试：\(error.localizedDescription)") : .unsure
            }
        } catch {
            return .unsure
        }
    }
}

/// A member's last turn as read from its session's record: which session it is of — what is shown is never another's
/// (review #1205) — and whether its start was further back than was read.
public struct TurnRead: Sendable, Equatable {
    public let harness: String
    public let session: String
    public let items: [RecordItem]
    /// What it was asked, and maybe more of the turn, lies before what was read.
    public let cut: Bool

    public init(harness: String, session: String, items: [RecordItem], cut: Bool) {
        self.harness = harness
        self.session = session
        self.items = items
        self.cut = cut
    }

    public func isOf(harness: String, session: String?) -> Bool { self.harness == harness && self.session == session }
}

extension AgentSwitchAPI {
    /// A session's last turn: its record's last page, and the pages before it until what it was last asked is there —
    /// `RoomTurn.pages` at most. `previous`: the turn read last time; when the last page goes on from inside it, what
    /// was read of it before is kept rather than read again. A session just begun has no record until something is said
    /// in it: an empty turn, not a fault (lead #4445); one that was read and is gone since is thrown.
    public func lastTurn(harness: String, session: String, previous: TurnRead? = nil, pageSize: Int = RoomTurn.pageSize,
                         pages: Int = RoomTurn.pages) async throws -> TurnRead {
        var page: SessionRecord
        do {
            page = try await sessionRecord(harness: harness, id: session, limit: pageSize)
        } catch APIError.http(status: 404, message: "no such session") where previous?.isOf(harness: harness, session: session) != true || previous?.items.isEmpty == true {
            return TurnRead(harness: harness, session: session, items: [], cut: false)
        }
        if !page.items.contains(where: { $0.kind == .user }), let previous, previous.isOf(harness: harness, session: session),
           let first = page.items.first, let at = previous.items.firstIndex(where: { $0.id == first.id }) {
            // Kept within what one reading may hold, the card left open as long as it is (review #1225).
            let joined = Array(previous.items[..<at]) + page.items
            let most = pageSize * pages
            return TurnRead(harness: harness, session: session, items: Array(joined.suffix(most)), cut: previous.cut || joined.count > most)
        }
        var items = page.items
        var read = 1
        while !items.contains(where: { $0.kind == .user }), page.more, read < pages {
            page = try await sessionRecord(harness: harness, id: session, limit: pageSize, before: page.cursor)
            items = page.items + items
            read += 1
        }
        let asked = items.contains { $0.kind == .user }
        return TurnRead(harness: harness, session: session, items: RoomTurn.last(items), cut: !asked && page.more)
    }

    /// A cross-node remote seat's last turn via Host A proxy (`GET /rooms/:id/seats/:handle/record`, `#6229`),
    /// supporting `If-None-Match` / `304` + `ETag` on the newest page.
    public func remoteLastTurn(handle: String, room: String, harness: String, session: String, previous: TurnRead? = nil, etag: String? = nil,
                               pageSize: Int = RoomTurn.pageSize, pages: Int = RoomTurn.pages) async throws -> (turn: TurnRead, etag: String?) {
        let sameSession = previous?.isOf(harness: harness, session: session) == true
        let got: (record: SessionRecord, etag: String?)?
        do {
            got = try await remoteSeatRecord(handle, in: room, limit: pageSize, etag: sameSession ? etag : nil)
        } catch APIError.http(status: 404, message: "no such session") where !sameSession || previous?.items.isEmpty == true {
            return (TurnRead(harness: harness, session: session, items: [], cut: false), nil)
        }
        guard let got else {
            // 304 Not Modified: keep what was already read for this session.
            if let previous, sameSession { return (previous, etag) }
            return (TurnRead(harness: harness, session: session, items: [], cut: false), etag)
        }
        var page = got.record
        let freshEtag = got.etag
        if !page.items.contains(where: { $0.kind == .user }), let previous, sameSession,
           let first = page.items.first, let at = previous.items.firstIndex(where: { $0.id == first.id }) {
            let joined = Array(previous.items[..<at]) + page.items
            let most = pageSize * pages
            return (TurnRead(harness: harness, session: session, items: Array(joined.suffix(most)), cut: previous.cut || joined.count > most), freshEtag)
        }
        var items = page.items
        var read = 1
        while !items.contains(where: { $0.kind == .user }), page.more, read < pages {
            guard let older = try await remoteSeatRecord(handle, in: room, limit: pageSize, before: page.cursor) else { break }
            page = older.record
            items = page.items + items
            read += 1
        }
        let asked = items.contains { $0.kind == .user }
        return (TurnRead(harness: harness, session: session, items: RoomTurn.last(items), cut: !asked && page.more), freshEtag)
    }
}

/// The Retries pressed, kept beyond one card (review #1238): for each failure — on its Mac, in its terminal and
/// session, at its time — whether Retry is on its way, went, or may have gone. While one is on its way the same failure
/// is not pressed again, from this card or one opened again; a later failure is another, free.
public struct RetryLedger: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case sending
        case sent
        /// The send got no answer: it may have gone.
        case unsure
        /// Nothing went, and why: kept with the failure it was said of, so an answer that comes late is never read
        /// under a later failure (review #4401).
        case refused(String)
    }

    public struct Key: Sendable, Hashable {
        public let mac: String?
        public let failure: RoomTurn.Failure
        /// Remote peer node identifier (`seat.nodeId ?? seat.from`) for cross-node seats; `nil` for local terminals (`#6229`).
        public let node: String?
        public init(mac: String?, failure: RoomTurn.Failure, node: String? = nil) {
            self.mac = mac
            self.failure = failure
            self.node = node
        }
    }

    private struct Entry: Sendable, Equatable {
        var state: State
        /// When it ended: only a room read asked after that may let it go (review #1251).
        var endedAt: ContinuousClock.Instant?
    }

    private var states: [Key: Entry] = [:]

    public init() {}

    public func state(_ key: Key) -> State? { states[key]?.state }

    /// Pressed: true, and on its way, unless one on this failure is already. One that ended may be pressed again: the
    /// service takes the same failure once, and again only when nothing came of it (lead #4311).
    public mutating func begin(_ key: Key) -> Bool {
        guard states[key]?.state != .sending else { return false }
        states[key] = Entry(state: .sending)
        return true
    }

    /// What became of it: kept, from `at`; nil — it was not asked — frees it.
    public mutating func end(_ key: Key, _ state: State?, at: ContinuousClock.Instant = .now) {
        states[key] = state.map { Entry(state: $0, endedAt: at) }
    }

    /// A room of `mac` read, asked at `askedAt`: a Retry whose failure its member no longer has — cleared, or a later
    /// one — is over, and goes (review #1243). Only a reading asked after the Retry ended says so; an earlier failure
    /// is not taken for a later one's end (review #1251). One on its way stays; so does one whose terminal is not in
    /// this room.
    public mutating func settle(mac: String?, seats: [RoomSeat], askedAt: ContinuousClock.Instant) {
        for (key, entry) in states where key.mac == mac && entry.state != .sending {
            guard let ended = entry.endedAt, askedAt > ended else { continue }
            // Match local keys strictly against local seats (`!isRemote`) and remote keys strictly against their peer
            // so remote terminal IDs never collide with local terminals (`#6229`).
            let seat: RoomSeat?
            if let node = key.node {
                seat = seats.first { $0.isRemote && ($0.nodeId ?? $0.from) == node && $0.terminal == key.failure.terminal }
            } else {
                seat = seats.first { !$0.isRemote && $0.terminal == key.failure.terminal }
            }
            guard let seat else { continue }
            if let at = seat.failedAt, at <= key.failure.at, seat.failedLine != nil {
                // The same failure, or one from before it: not over.
                continue
            }
            states[key] = nil
        }
    }

    public var count: Int { states.count }
}
