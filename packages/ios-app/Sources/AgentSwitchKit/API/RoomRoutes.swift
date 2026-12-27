import Foundation

// Chat Room's routes a paired phone may use (docs/chatroom-v0.md §10; the daemon's remote allowlist): the rooms on the
// Mac asked, and the user in them — making a room, seating sessions that run there, speaking. The lists are sent with
// the version the page has (`If-None-Match`): an unchanged one is a 304, nothing new. A Mac from before Chat Room
// answers 403 or 404 for `/rooms`: read as "not there" (`RoomsUnsupported`).

/// The Mac asked has no Chat Room (an older AgentSwitch).
public struct RoomsUnsupported: Error, Equatable { public init() {} }

private struct CreateRoomBody: Encodable { let name: String; let topic: String?; let terminals: [String]? }
/// Only what changes is sent (the daemon's `PATCH /rooms/:id` schema is `.strict()`);
/// resetting `quiet` to `.inherit` (Default) explicitly encodes `"quiet": null` (user #5424).
private struct UpdateRoomBody: Encodable {
    let name: String?
    let topic: String?
    let paused: Bool?
    var pinned: Bool? = nil
    var quiet: RoomQuietMode? = nil

    private enum CodingKeys: String, CodingKey { case name, topic, paused, pinned, quiet }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encodeIfPresent(topic, forKey: .topic)
        try c.encodeIfPresent(paused, forKey: .paused)
        try c.encodeIfPresent(pinned, forKey: .pinned)
        switch quiet {
        case .inherit: try c.encodeNil(forKey: .quiet)
        case .on: try c.encode(true, forKey: .quiet)
        case .off: try c.encode(false, forKey: .quiet)
        case nil: break
        }
    }
}
/// `{"endsAt": null}`: the date taken away, the room kept.
private struct NoEndBody: Encodable {
    private enum CodingKeys: String, CodingKey { case endsAt }
    func encode(to encoder: Encoder) throws { var c = encoder.container(keyedBy: CodingKeys.self); try c.encodeNil(forKey: .endsAt) }
}
private struct AddSeatBody: Encodable { let terminal: String; let nodeId: String?; let canAdd: Bool? }
private struct SetSeatBody: Encodable { let canAdd: Bool }
private struct MuteSeatBody: Encodable { let muted: Bool }
private struct NameSeatBody: Encodable { let name: String }
private struct RewindSeenBody: Encodable { let rewindSeen = true }
private struct ForceBody: Encodable { let force: Bool }
private struct RewindFilesReply: Decodable { let files: [RewindFile]; let rewound: Int64? }

/// What putting a member's own edits back would do, as it was shown: of which member, and of which time it was taken back
/// (lead #4818, #4820) — given back as they are put back, so that no other's are. Neither from an older service.
public struct RewindFiles: Sendable, Equatable {
    public let files: [RewindFile]
    public let member: RoomMember
    let rewound: Int64?
    /// As it was known before they were asked for: an older service puts back whatever the last time is by then.
    let seat: Seat

    struct Seat: Sendable, Equatable {
        let joinedAt: Int64?, terminal: String?, rewoundAt: Int64?
        init(_ seat: RoomSeat?) { joinedAt = seat?.joinedAt; terminal = seat?.terminal; rewoundAt = seat?.rewound?.at }
    }

    /// Shown by an older service: before they are put back the room is read again, and they are still those only if
    /// nothing about the member changed, and the service is still such a one (lead #4871).
    public var byNameAlone: Bool { member.member == nil }
    public func isStill(in detail: RoomDetail?) -> Bool { refusal(in: detail) == nil }
    /// Why what an older service showed cannot be put back now; nil when it still can.
    /// Upgraded in place (`member` appeared while the seat is otherwise unchanged) says so rather than blaming the member (lead #4889).
    public func refusal(in detail: RoomDetail?) -> String? {
        guard let now = detail?.seat(member.handle) else { return changed }
        guard seat == Seat(now) else { return changed }
        return now.member == nil ? nil : Self.upgraded
    }
    /// Said when they are not.
    public var changed: String { "@\(member.handle) 有了变化，请重新预览" }
    /// Said when the Mac updated while the preview was open, and nothing about the member changed (lead #4889).
    public static let upgraded = "服务刚更新过，请重新打开"

    /// Said by a service that tells members apart, asked without: of whoever has the name (review #4853). Not to be shown.
    public var unsure: Bool { member.member == nil && rewound != nil }

    /// Whose they are is not known: the room is not read from the Mac yet, or was before it told its members apart.
    public static let notYet = "还没从 Mac 读到最新的成员，请稍后再试"
}
private struct RestoredReply: Decodable { let restored: [String]? }
private struct RecallReply: Decodable {
    struct Row: Decodable { let handle: String; let ok: Bool?; let error: String? }
    let rewound: [Row]?

    var said: RoomRecalled {
        let rows = rewound ?? []
        return RoomRecalled(back: rows.filter { $0.ok == true }.map(\.handle),
                            missed: rows.filter { $0.ok != true }.map { RoomRecallMiss(handle: $0.handle, why: $0.error ?? "没退回") })
    }
}
private struct ClearReply: Decodable { let cleared: RoomCleared?; let error: String? }
private struct ClearBody: Encodable { let after: Int }
private struct DeleteManyBody: Encodable { let seqs: [Int]; var tell: Bool? = nil; var rewind: Bool? = nil }

/// A member a recall could not take back, and why.
public struct RoomRecallMiss: Sendable, Hashable {
    public let handle: String
    public let why: String
}
private struct ResumedSeat: Decodable { let seat: RoomSeat }
private struct TakeSeatBody: Encodable { let terminal: String }
private struct RemoteSeatModelBody: Encodable { let model: String }
private struct RemoteSeatEffortBody: Encodable { let effort: String }
private struct RemoteSeatTerminalReply: Decodable { let terminal: TerminalInfo }
private struct SayBody: Encodable { let text: String; let replyTo: Int?; let files: [String]?; let task: Int?; var topic: Int? = nil; var alsoRoom: Bool? = nil }
/// A topic marked (the Mac's #568): only what changes is sent; opened again, `closed` goes as `null`.
struct TopicMarkBody: Encodable {
    /// nil: left as it is; "": opened again; else closed with this.
    let closed: String?
    let follow: Bool?
    let seen: Int?

    private enum CodingKeys: String, CodingKey { case closed, follow, seen }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if let closed { if closed.isEmpty { try c.encodeNil(forKey: .closed) } else { try c.encode(closed, forKey: .closed) } }
        try c.encodeIfPresent(follow, forKey: .follow)
        try c.encodeIfPresent(seen, forKey: .seen)
    }
}
private struct TopicsReply: Decodable { let topics: [String: RoomTopicInfo]? }
private struct ReadBody: Encodable { let seq: Int }
private struct NotesBody: Encodable { let text: String }
private struct NotesReply: Decodable { let notes: RoomNotes? }
private struct AddTaskBody: Encodable { let title: String; let detail: String?; let owner: String?; let after: [Int]? }
/// A status given to a topic already there (user #837): by its number, no title — the service takes its first message's.
private struct TrackTopicBody: Encodable { let topic: Int; let owner: String? }
private struct TaskReply: Decodable { let task: RoomTask }
/// Only what changes is sent; an owner taken away goes as `null`.
private struct SetTaskBody: Encodable {
    let state: RoomTaskState?
    let owner: RoomTaskOwner?
    let title: String?
    let detail: String?
    let note: String?

    private enum CodingKeys: String, CodingKey { case state, owner, title, detail, note }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(state?.rawValue, forKey: .state)
        switch owner {
        case .seat(let handle): try c.encode(handle, forKey: .owner)
        case .nobody: try c.encodeNil(forKey: .owner)
        case nil: break
        }
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(detail, forKey: .detail)
        try c.encodeIfPresent(note, forKey: .note)
    }
}
private struct Nothing: Encodable {}
private struct SeatReply: Decodable { let seat: RoomSeat }
private struct SummaryReply: Decodable { let room: RoomSummary }
private struct ReadReply: Decodable { let readSeq: Int }
private struct Done: Decodable { let ok: Bool? }
private struct PokeBody: Encodable { let handle: String? }
private struct PokeReply: Decodable { let results: [RoomPoke] }

/// What came of deleting a message (user #278): the members it had reached, those it was withdrawn from before it
/// reached them, and the line telling those who had it to leave it aside (its seq), when asked for.
public struct RoomMessageDeleted: Decodable, Sendable, Hashable {
    public let reached: [String]
    public let withdrawn: [String]
    public let told: Int?

    private enum CodingKeys: String, CodingKey { case reached, withdrawn, told }

    public init(reached: [String] = [], withdrawn: [String] = [], told: Int? = nil) {
        self.reached = reached
        self.withdrawn = withdrawn
        self.told = told
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reached = (try? c.decode([String].self, forKey: .reached)) ?? []
        withdrawn = (try? c.decode([String].self, forKey: .withdrawn)) ?? []
        told = (try? c.decodeIfPresent(Int.self, forKey: .told)).flatMap { $0 }
    }
}

/// What came of 戳一下 for one member: the user's message still waiting for it was given to it now, or why not.
public struct RoomPoke: Decodable, Sendable, Hashable {
    public let handle: String
    public let given: Bool
    public let why: String?

    public init(handle: String, given: Bool, why: String? = nil) {
        self.handle = handle
        self.given = given
        self.why = why
    }
}

/// Whose a task is to be: a seat's, by handle, or nobody's any more.
public enum RoomTaskOwner: Sendable, Hashable {
    case seat(String)
    case nobody
}

/// What the Mac says of a message just taken: the message, and who it still has to reach.
public struct RoomSaid: Decodable, Sendable, Hashable {
    public let message: RoomMessage
    public let receipts: [String: RoomReceipt]

    private enum CodingKeys: String, CodingKey { case message, receipts }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        message = try c.decode(RoomMessage.self, forKey: .message)
        receipts = ((try? c.decode([String: String].self, forKey: .receipts)) ?? [:]).compactMapValues(RoomReceipt.init(rawValue:))
    }
}

extension AgentSwitchAPI {
    /// The rooms, the one talked in last first; nil: unchanged since `etag`.
    public func rooms(etag: String?) async throws -> (list: RoomList, etag: String?)? {
        do {
            guard let got: (folder: RoomList, etag: String?) = try await versioned(["rooms"], query: [], etag: etag) else { return nil }
            return (got.folder, got.etag)
        } catch APIError.http(let status, _) where status == 403 || status == 404 {
            throw RoomsUnsupported()
        }
    }

    /// One room with its seats as they are now and its last messages (`after`: only those after that number, the
    /// earliest `RoomReads.most`); nil: unchanged since `etag`.
    /// A read of its own, never one already on its way (review #2776): an older read of the same address and version
    /// that comes back late says the room as it was, and shared it would be taken as this one, in this one's turn.
    public func room(_ id: String, etag: String?, after: Int? = nil) async throws -> (room: RoomDetail, etag: String?)? {
        // The room's own talk (`main`): a topic's replies are read in the topic, but those sent to the room as well.
        var query = [URLQueryItem(name: "main", value: "1")]
        if let after { query.append(URLQueryItem(name: "after", value: String(after))) }
        guard let got: (folder: RoomDetail, etag: String?) = try await versioned(["rooms", id], query: query, etag: etag, alone: true) else { return nil }
        return (got.folder, got.etag)
    }

    /// A new room with the sessions named seated in it; `problems` says which could not be.
    public func createRoom(name: String, topic: String, terminals: [String]) async throws -> RoomDetail {
        try await post(["rooms"], body: CreateRoomBody(name: name, topic: topic.isEmpty ? nil : topic, terminals: terminals.isEmpty ? nil : terminals))
    }

    @discardableResult
    public func updateRoom(_ id: String, name: String? = nil, topic: String? = nil, paused: Bool? = nil, pinned: Bool? = nil, quiet: RoomQuietMode? = nil) async throws -> RoomSummary {
        (try await send("PATCH", ["rooms", id], body: UpdateRoomBody(name: name, topic: topic, paused: paused, pinned: pinned, quiet: quiet)) as SummaryReply).room
    }

    public func deleteRoom(_ id: String) async throws {
        let _: Done = try await perform("DELETE", ["rooms", id], query: [], body: nil)
    }

    /// Mutually paired peer nodes and their running terminals for cross-node group chat (`GET /rooms/peers`, `#6064`).
    /// Returns `[]` silently on older daemons that predate the route (403/404).
    public func roomPeers() async throws -> [RoomPeer] {
        do {
            return (try await get(["rooms", "peers"], alone: true) as RoomPeerList).peers
        } catch APIError.http(let status, _) where status == 403 || status == 404 {
            return []
        }
    }

    /// A session running on this Mac (or on a mutually paired peer when `nodeId` is given, `#6064`) takes a seat.
    /// Remote seats never carry `canAdd`.
    @discardableResult
    public func seat(_ terminal: String, in room: String, nodeId: String? = nil, canAdd: Bool? = nil) async throws -> RoomSeat {
        (try await post(["rooms", room, "seats"], body: AddSeatBody(terminal: terminal, nodeId: nodeId, canAdd: nodeId == nil ? canAdd : nil)) as SeatReply).seat
    }

    /// The name the user goes by in every room (user #591); blank: "You" again (sent as one space, which the service
    /// takes as none). What the service refuses — too long, a character it does not take, a reserved word — it says.
    @discardableResult
    public func setYourName(_ name: String, in room: String) async throws -> RoomSeat {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (try await send("PATCH", ["rooms", room, "seats", RoomSeat.you], body: NameSeatBody(name: clean.isEmpty ? " " : clean)) as SeatReply).seat
    }

    /// `Can Add Sessions` for one seat.
    @discardableResult
    public func setSeat(_ handle: String, in room: String, canAdd: Bool) async throws -> RoomSeat {
        (try await send("PATCH", ["rooms", room, "seats", handle], body: SetSeatBody(canAdd: canAdd)) as SeatReply).seat
    }

    /// Out of the room — its session left running; with `close`, its terminal closed too (`delete`: and its
    /// conversation's record). A member with work unfinished writes its handover note first (`handingOver`), unless
    /// `now`.
    @discardableResult
    public func unseat(_ handle: String, in room: String, close: RoomSeatClose? = nil, now: Bool = false) async throws -> RoomUnseated {
        var query: [URLQueryItem] = []
        if let close {
            query.append(URLQueryItem(name: "close", value: close.rawValue))
            if now { query.append(URLQueryItem(name: "now", value: "1")) }
        }
        return try await perform("DELETE", ["rooms", room, "seats", handle], query: query, body: nil)
    }

    /// Muted or unmuted (§6.2): a muted member reads and works but may not post.
    @discardableResult
    public func muteSeat(_ handle: String, in room: String, muted: Bool) async throws -> RoomSeat {
        (try await send("PATCH", ["rooms", room, "seats", handle], body: MuteSeatBody(muted: muted)) as SeatReply).seat
    }

    /// The session behind an ended seat goes on in a new terminal; the seat keeps its name and face.
    @discardableResult
    public func resumeSeat(_ handle: String, in room: String) async throws -> RoomSeat {
        (try await post(["rooms", room, "seats", handle, "resume"], body: Nothing()) as ResumedSeat).seat
    }

    /// Every member whose session has ended goes on as `resumeSeat` would, at once (`Resume All`).
    public func resumeEnded(in room: String) async throws -> RoomResumed {
        try await send("POST", ["rooms", room, "resume"], body: Nothing(), timeout: 60)
    }

    /// `Cancel Auto-Dissolve`: the room is no longer dissolved on its own. A service from before answers 400, said as it is.
    @discardableResult
    public func cancelAutoDissolve(_ room: String) async throws -> RoomSummary {
        (try await send("PATCH", ["rooms", room], body: NoEndBody()) as SummaryReply).room
    }

    /// The room as one archive (`<name>.agentswitch-room.zip`): its messages, tasks, notes, shared folder and the
    /// files its messages came with (chatroom-v0 §13.5).
    public func exportRoom(_ room: String) async throws -> Data {
        try await bytes(["rooms", room, "export"], query: [])
    }

    /// An archive made a new room on this node; the one it came from is not touched.
    public func importRoom(_ archive: Data) async throws -> RoomImported {
        try await perform("POST", ["rooms", "import"], query: [], body: archive, timeout: Self.uploadTimeout, contentType: "application/octet-stream")
    }

    /// A session running on this node takes the seat of a member brought from another node.
    @discardableResult
    public func takeSeat(_ handle: String, terminal: String, in room: String) async throws -> RoomSeat {
        (try await post(["rooms", room, "seats", handle, "terminal"], body: TakeSeatBody(terminal: terminal)) as ResumedSeat).seat
    }

    /// Cross-node remote seat live terminal info via Host A proxy (`GET /rooms/:id/seats/:handle/terminal`, `#6229`).
    public func remoteSeatTerminal(_ handle: String, in room: String) async throws -> TerminalInfo {
        (try await get(["rooms", room, "seats", handle, "terminal"], alone: true) as RemoteSeatTerminalReply).terminal
    }

    /// Cross-node remote seat session record page via Host A proxy (`GET /rooms/:id/seats/:handle/record`, `#6229`).
    /// Supports `If-None-Match` / `304` (`nil` when unchanged since `etag`).
    public func remoteSeatRecord(_ handle: String, in room: String, limit: Int = RoomTurn.pageSize, before: Int64? = nil, etag: String? = nil) async throws -> (record: SessionRecord, etag: String?)? {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
        guard let got: (folder: SessionRecord, etag: String?) = try await versioned(["rooms", room, "seats", handle, "record"], query: query, etag: etag, alone: true) else {
            return nil
        }
        return (got.folder, got.etag)
    }

    /// Cross-node remote seat model & effort catalog via Host A proxy (`GET /rooms/:id/seats/:handle/models`, `#6229`).
    public func remoteSeatModels(_ handle: String, in room: String) async throws -> RemoteSeatModels {
        try await get(["rooms", room, "seats", handle, "models"], alone: true)
    }

    /// Switches a cross-node remote seat's active model via Host A proxy (`POST /rooms/:id/seats/:handle/model`, `#6229`).
    public func setRemoteSeatModel(_ handle: String, in room: String, model: String) async throws {
        let _: Done = try await send("POST", ["rooms", room, "seats", handle, "model"], body: RemoteSeatModelBody(model: model), timeout: 25)
    }

    /// Switches a cross-node remote seat's thinking/effort level via Host A proxy (`POST /rooms/:id/seats/:handle/effort`, `#6229`).
    public func setRemoteSeatEffort(_ handle: String, in room: String, effort: String) async throws {
        let _: Done = try await send("POST", ["rooms", room, "seats", handle, "effort"], body: RemoteSeatEffortBody(effort: effort), timeout: 25)
    }

    /// Everything in every room that waits on the user's hand (等你处理), newest first.
    public func roomAttention() async throws -> RoomAttention {
        try await get(["rooms", "attention"])
    }

    /// Some of a room's messages: one task's last ones (`task`), the ones whose words contain `query` (newest first;
    /// within `task` when given), or the page above `before`; with how many since `since` are about each task.
    /// `from`: one member's (user #4742), newest first, those said in topics too; 409 when the name is not that member's
    /// any more (review #4763).
    public func roomMessages(_ room: String, task: Int? = nil, query: String? = nil, from: RoomMember? = nil, live: Bool = false, before: Int? = nil, since: Int? = nil, limit: Int = 200, main: Bool = false) async throws -> RoomMessagePage {
        var items: [URLQueryItem] = []
        if let from { items += from.query }
        if live { items.append(URLQueryItem(name: "live", value: "1")) }
        // The room's own talk, page by page, as the room is read.
        if main { items.append(URLQueryItem(name: "main", value: "1")) }
        if let query, !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if let task { items.append(URLQueryItem(name: "task", value: String(task))) }
        if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
        if let since { items.append(URLQueryItem(name: "since", value: String(since))) }
        items.append(URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200))))
        return try await get(["rooms", room, "messages"], query: items)
    }

    /// The numbers alone, to choose what is not on the page (user #4742): one member's (`from`), the room's own talk
    /// (`main`), between `after` and `before`, neither among them; none of the deleted. Asked anew each time: what is
    /// deleted is what this says.
    public func roomNumbers(_ room: String, from: RoomMember? = nil, main: Bool = false, after: Int? = nil, before: Int? = nil) async throws -> RoomNumbers {
        var items: [URLQueryItem] = []
        if let from { items += from.query }
        if main { items.append(URLQueryItem(name: "main", value: "1")) }
        if let after { items.append(URLQueryItem(name: "after", value: String(after))) }
        if let before { items.append(URLQueryItem(name: "before", value: String(before))) }
        return try await get(["rooms", room, "messages", "numbers"], query: items, alone: true)
    }

    /// The user speaks; who it is for is read from the `@names` in the text. `files`: what it comes with, by where
    /// each is on the Mac (`RoomMessage.maxFiles` at most).
    @discardableResult
    /// `cid`: the app's own number for it (`Idempotency-Key`), the same each time it is sent again — a Mac that knows it
    /// gives back the message it has instead of a second one (lead #2490).
    public func say(_ text: String, in room: String, replyTo: Int? = nil, files: [String] = [], task: Int? = nil, topic: Int? = nil, alsoRoom: Bool = false,
                    cid: String? = nil) async throws -> RoomSaid {
        let body = SayBody(text: text, replyTo: replyTo, files: files.isEmpty ? nil : files, task: task, topic: topic, alsoRoom: topic != nil && alsoRoom ? true : nil)
        return try await send("POST", ["rooms", room, "messages"], body: body, headers: cid.map { ["Idempotency-Key": $0] } ?? [:])
    }

    /// A topic whole (the Mac's #568): the message it hangs from first, then its replies.
    /// With the answers to it said in the room (user #724), each where it falls — a chain of them too, from any of its
    /// messages (user #1493, lead #1504: `topic` any one of the chain). A service before topics answers with
    /// the room's last page: what is of this one only.
    public func topicMessages(_ topic: Int, in room: String) async throws -> [RoomMessage] {
        try await conversation(topic, in: room).messages
    }

    /// The conversation message `at` is in, the page of it around `at` (the service's reckoning, review #1614, #1695):
    /// its first message — the service's `root`, its messages as given (lead #1832); from a Mac before, the topic `at` was said in, the chain
    /// it is in, else its own — and what the page shows of it. No messages: none such (a `root` then is only `at` back).
    public func conversation(_ at: Int, in room: String) async throws -> (head: Int, messages: [RoomMessage]) {
        let page: RoomMessagePage = try await get(["rooms", room, "messages"], query: [URLQueryItem(name: "topic", value: String(at))])
        // A service that says the root gives that talk's messages only; one before, maybe the room's last page.
        if let root = page.root { return (root, page.messages) }
        let head = RoomChains.head(of: at, in: page.messages)
        return (head, RoomChains.keep(page.messages, of: head))
    }

    /// The topics the user follows in every room (user #782), the unread first; nil: unchanged since `etag`. A service
    /// before has none. Read alone (review #2388): one begun after a rename never takes the answer of one begun before
    /// it, whose user's name is the old one.
    public func followedTopics(etag: String?) async throws -> (topics: [RoomFollowedTopic], etag: String?)? {
        do {
            guard let got: (folder: RoomFollowedTopics, etag: String?) = try await versioned(["rooms", "topics"], query: [], etag: etag, alone: true) else { return nil }
            return (got.folder.topics, got.etag)
        } catch APIError.http(let status, _) where status == 404 || status == 403 {
            return ([], nil)
        }
    }

    /// A topic closed with what it came to (`closed` "" opens it again), followed or not, read this far; the room's
    /// topics as they are after.
    @discardableResult
    public func markTopic(_ topic: Int, in room: String, closed: String? = nil, follow: Bool? = nil, seen: Int? = nil) async throws -> [Int: RoomTopicInfo] {
        let reply: TopicsReply = try await post(["rooms", room, "topics", String(topic)], body: TopicMarkBody(closed: closed, follow: follow, seen: seen))
        return RoomTopicInfo.keyed(reply.topics ?? [:])
    }

    /// The user has seen up to `seq`.
    @discardableResult
    public func markRoomRead(_ room: String, upTo seq: Int) async throws -> Int {
        (try await post(["rooms", room, "read"], body: ReadBody(seq: seq)) as ReadReply).readSeq
    }

    /// 戳一下: the user's messages still waiting for a busy member (`sent` or `queued` to it) are given to it now;
    /// nil: to every member something waits for.
    public func pokeRoom(_ room: String, handle: String? = nil) async throws -> [RoomPoke] {
        (try await post(["rooms", room, "poke"], body: PokeBody(handle: handle)) as PokeReply).results
    }

    /// 删除消息 (user #278): its words, files and search entry go, its place and number stay. Still on its way it is
    /// withdrawn; `tell`: the members who had it already are told to leave it aside.
    @discardableResult
    public func deleteRoomMessage(room: String, seq: Int, tell: Bool = false) async throws -> RoomMessageDeleted {
        try await perform("DELETE", ["rooms", room, "messages", String(seq)], query: tell ? [URLQueryItem(name: "tell", value: "1")] : [], body: nil)
    }

    /// 撤回 (user #288): deleted, and its sender and those who had it taken back to before it, where they can be (Claude
    /// Code, Codex and pi in a new terminal, OpenCode in place).
    @discardableResult
    public func recallRoomMessage(room: String, seq: Int) async throws -> RoomRecalled {
        (try await perform("DELETE", ["rooms", room, "messages", String(seq)], query: [URLQueryItem(name: "rewind", value: "1")], body: nil, timeout: Self.recallWait) as RecallReply).said
    }

    /// Several deleted at once, all or none (user #4561); `tell`: those who had them are told to leave them aside.
    @discardableResult
    public func deleteRoomMessages(room: String, seqs: [Int], tell: Bool = false) async throws -> RoomMessageDeleted {
        // Thousands (user #4742) take the Mac longer than an ordinary request.
        try await send("POST", ["rooms", room, "messages", "delete"], body: DeleteManyBody(seqs: seqs, tell: tell ? true : nil), timeout: seqs.count > RoomPicks.mostBefore ? 120 : nil)
    }

    /// Several recalled together (user #4561): the service deletes them all first, then takes each member back once, one
    /// after another; asked for once, never a message at a time from here.
    public func recallRoomMessages(room: String, seqs: [Int]) async throws -> RoomRecalled {
        (try await send("POST", ["rooms", room, "messages", "delete"], body: DeleteManyBody(seqs: seqs, rewind: true), timeout: Self.recallWait) as RecallReply).said
    }

    /// Members go back one after another, each in tens of seconds: the answer is waited for, not asked for again.
    private static let recallWait: TimeInterval = 600

    /// Clear Messages (user #4555): all that was said in the room taken away; up to where (nil: nothing had been said).
    /// `after`: how far it had been cleared when the user was asked (0: never) — cleared elsewhere since, nothing goes, and
    /// `RoomClearedSince` says how far it is now (lead #4640).
    public func clearRoom(_ room: String, after: Int) async throws -> RoomCleared? {
        let body = try JSONEncoder().encode(ClearBody(after: after))
        let (data, response) = try await exchange("POST", ["rooms", room, "clear"], query: [], body: body, timeout: 60)
        if response.statusCode == 409, let reply = try? JSONDecoder().decode(ClearReply.self, from: data), let cleared = reply.cleared {
            cache?.cleared(room, upTo: cleared.seq)
            throw RoomClearedSince(cleared: cleared, message: reply.error ?? "")
        }
        let cleared = (try Self.decode(data, response) as ClearReply).cleared
        // This Mac's copies, whichever Mac is shown by now.
        if let cleared { cache?.cleared(room, upTo: cleared.seq) }
        return cleared
    }

    /// The mark on a taken-back member's face is seen.
    public func rewindSeen(_ handle: String, in room: String) async throws {
        _ = try await send("PATCH", ["rooms", room, "seats", handle], body: RewindSeenBody()) as SeatReply
    }

    /// 退代码 (user #290): what putting a member's own edits back to the moment it was taken back to would do.
    /// `detail`: the room as it is known now. 409: the name is another's by then.
    public func rewindFiles(_ handle: String, as detail: RoomDetail?, in room: String) async throws -> RewindFiles {
        let member = RoomMember(handle, in: detail)
        let got: RewindFilesReply = try await perform("GET", ["rooms", room, "seats", member.handle, "rewind", "files"], query: member.asked, body: nil, timeout: 20)
        return RewindFiles(files: got.files, member: member, rewound: got.rewound, seat: .init(detail?.seat(handle)))
    }

    /// Puts them back; `force`: also those changed since by someone else. The ones put back.
    @discardableResult
    /// 409: the name is another's, or it was taken back again since they were shown; nothing is touched.
    public func putRewindFiles(_ shown: RewindFiles, in room: String, force: Bool) async throws -> [String] {
        guard !shown.unsure else { throw APIError.http(status: 409, message: RewindFiles.notYet) }
        let query = shown.member.asked + (shown.rewound.map { [URLQueryItem(name: "rewound", value: String($0))] } ?? [])
        let body = try JSONEncoder().encode(ForceBody(force: force))
        return (try await perform("POST", ["rooms", room, "seats", shown.member.handle, "rewind", "files"], query: query, body: body, timeout: 30) as RestoredReply).restored ?? []
    }

    /// The pinned notes, whole, in place of what was there; nil: they are empty now.
    @discardableResult
    public func setRoomNotes(_ room: String, text: String) async throws -> RoomNotes? {
        (try await send("PUT", ["rooms", room, "notes"], body: NotesBody(text: text)) as NotesReply).notes
    }

    /// A new topic with a status (user #837: no tasks, only topics), begun by the service with its title; `owner`: whose
    /// it is from the start.
    @discardableResult
    public func addRoomTask(_ room: String, title: String, detail: String? = nil, owner: String? = nil, after: [Int] = []) async throws -> RoomTask {
        let detail = detail.flatMap { $0.isEmpty ? nil : $0 }
        return (try await post(["rooms", room, "tasks"], body: AddTaskBody(title: title, detail: detail, owner: owner, after: after.isEmpty ? nil : after)) as TaskReply).task
    }

    /// The user changes a topic's status or owner: only what is named. The user's change of state leaves whose it is
    /// alone; one being done whose owner is taken away is to do again.
    @discardableResult
    public func setRoomTask(_ n: Int, in room: String, state: RoomTaskState? = nil, owner: RoomTaskOwner? = nil, title: String? = nil, detail: String? = nil, note: String? = nil) async throws -> RoomTask {
        (try await send("PATCH", ["rooms", room, "tasks", String(n)], body: SetTaskBody(state: state, owner: owner, title: title, detail: detail, note: note)) as TaskReply).task
    }

    /// A topic already there given a status, to do (user #837): one that has one already keeps it.
    @discardableResult
    public func trackTopic(_ n: Int, in room: String, owner: String? = nil) async throws -> RoomTask {
        (try await post(["rooms", room, "tasks"], body: TrackTopicBody(topic: n, owner: owner)) as TaskReply).task
    }

    /// A topic's status taken off it (`去掉状态`); the topic stays.
    public func deleteRoomTask(_ n: Int, in room: String) async throws {
        let _: Done = try await perform("DELETE", ["rooms", room, "tasks", String(n)], query: [], body: nil)
    }

    /// What is in the room's shared folder (§9), the newest first.
    public func roomFiles(_ room: String) async throws -> RoomFiles {
        try await get(["rooms", room, "files"])
    }

    /// A file of the room's shared folder as its bytes, by where it is under the folder (`RoomFiles.relative`): the
    /// room's own folder only, whatever this phone may see of the Mac's other files. One over
    /// `RoomFiles.maxFileBytes` is refused (413).
    public func roomFile(_ room: String, path: String) async throws -> Data {
        try await bytes(["rooms", room, "files", "content"], query: [URLQueryItem(name: "path", value: path)])
    }

    /// A file of this phone's put into the room's shared folder (a picture picked here), as its bytes: where it is on
    /// the Mac now — under its name, or that name with a number when one was there — is what a message then comes with.
    public func putRoomFile(_ room: String, name: String, data: Data) async throws -> MacUploaded {
        try await perform("PUT", ["rooms", room, "files", "content"], query: [URLQueryItem(name: "name", value: name)], body: data,
                          timeout: Self.uploadTimeout, contentType: "application/octet-stream")
    }
}
