import AgentSwitchKit
import Foundation
import Observation
import SwiftUI

/// The Rooms tab's data (docs/chatroom-v0.md §10): the rooms on the Mac shown. Read with the version the list has, so
/// an unchanged one costs nothing; often while the tab is on screen, now and then from the other tabs (the tab's
/// badge), seldom from a Mac that has no Chat Room.
@MainActor
@Observable
final class RoomsStore {
    private(set) var list: RoomList?
    /// The Mac shown is from before Chat Room.
    private(set) var unsupported = false
    /// The last read failed (kept list shown); cleared by the next good one.
    var error: String?
    /// The list shown is the one kept from an earlier run (ResponseCache), from then; nil once a read came.
    private(set) var keptAt: Date?
    @ObservationIgnored private var etag: String?
    /// Moved on by `reset` (another Mac): a read or an action that started before it keeps nothing (review #1037 §5).
    @ObservationIgnored let turn = MacTurn()
    /// The Mac the list is from, by its fingerprint: whose name the user goes by in the widget's copy.
    @ObservationIgnored var mac: String?
    /// The rooms' own settings on the Mac (lead #2291), as 设置 shows and sets them: here, past its views (review
    /// #2331), by the same turn.
    @ObservationIgnored private(set) lazy var settings = RoomSettingsHolder(turn: turn)
    /// The Retries pressed on members' failed turns (review #1238): kept here, not on a card, so a card opened again
    /// does not send `continue` twice; by Mac, so kept across a switch.
    var retries = RetryLedger()

    /// How far each room was cleared (Clear Messages, user #4555), for the lists, the outbox and the open pages alike.
    let clearings = RoomClearings()
    /// Clear Messages, and what is deleted or recalled, one at a time in each room; kept past its page.
    @ObservationIgnored private(set) lazy var deeds = RoomDeeds { [weak self] room, up in self?.cleared(room, upTo: up.seq) }
    /// The notifications of a room's messages up to a number are to go.
    @ObservationIgnored var clearedNotices: (@MainActor (_ room: String, _ upTo: Int) -> Void)?
    /// Told what the user should know of what went without their asking.
    @ObservationIgnored var notice: (@MainActor (String) -> Void)?

    /// The API of the Mac in use now (AppModel's): what the outbox sends with.
    @ObservationIgnored var apiNow: @MainActor () -> AgentSwitchAPI? = { nil }
    /// What the user sent and the Mac has not said back yet, for the Mac in use (batch2-send.md, batch2-ios.md): one
    /// line per room, the room's page's and its topics' together.
    @ObservationIgnored private(set) lazy var outbox: RoomOutbox = {
        let box = RoomOutbox(send: { [weak self] outgoing in
            guard let self else { throw CancellationError() }
            return try await self.deliver(outgoing)
        }, said: { [weak self] outgoing, message in
            self?.outgoingFiles[outgoing.cid] = nil
            self?.saidBack(message, in: outgoing.room)
        }, gone: { [weak self] outgoing in
            self?.outgoingFiles[outgoing.cid] = nil
        })
        box.settled = { [weak self] in self?.letGoBehind() }
        return box
    }()
    /// The pictures and files of what waits in the outbox, by its number: put on the Mac one by one, each one's path
    /// kept so a message sent again does not put it there twice.
    @ObservationIgnored private var outgoingFiles: [String: [RoomAttachment]] = [:]
    /// The messages the Mac said back to the outbox, by room: a page shows them until its own read has them, so there
    /// is no moment with neither the waiting row nor the message.
    private(set) var said: [String: [RoomMessage]] = [:]
    /// The time asked of the system while something is Sending (batch2-ios.md §4): the message just sent can go on
    /// behind; let go once nothing is.
    @ObservationIgnored private var behindTask: UIBackgroundTaskIdentifier = .invalid

    static let pollInterval: Duration = .seconds(3)
    static let backgroundInterval: Duration = .seconds(20)
    static let unsupportedInterval: Duration = .seconds(60)

    /// The dispatch desk (调度台) first, then the rest as the Mac lists them.
    var rooms: [RoomSummary] { list?.ordered ?? [] }
    /// Messages not seen yet: the tab's badge.
    var unread: Int { list?.unread ?? 0 }
    /// What waits on the user's hand in every room (等你处理), newest first; read when the list's count of them
    /// changes and while its page is on screen.
    private(set) var attention: [RoomAttentionItem] = []
    /// The list's count of them, at the last read of the items.
    @ObservationIgnored private var attentionAt: Int?
    /// How many things wait, as the list says.
    var attentionCount: Int { list?.attention ?? 0 }
    /// The items there were at the last read, by identity (room, kind, member, task, message); nil before the first
    /// read, whose items are not new to anyone (they were there when the app started).
    @ObservationIgnored private var attentionSeen: Set<String>?
    /// The topics the user follows in every room (user #782): the list's 「话题」, read with it.
    private(set) var topics: [RoomFollowedTopic] = []
    @ObservationIgnored private var topicsEtag: String?
    /// The topics' reads in the order they were asked: one answered after a later one was taken is late (review #2392).
    @ObservationIgnored private var topicsOrder = ReadOrder()
    /// Items not there at the last read: the app tells of them (a notification while it is not in front).
    @ObservationIgnored var newAttention: ((@MainActor ([RoomAttentionItem]) -> Void))?

    /// `room`'s messages up to `upTo` were cleared, as an answer of the Mac in use says: what the lists and the line out
    /// hold of them goes, once.
    func cleared(_ room: String, upTo: Int?) {
        if clearings.note(room, upTo) { sweep([room]) }
    }

    private func sweep(_ rooms: [String]) {
        guard !rooms.isEmpty else { return }
        for room in rooms {
            guard let upTo = clearings.upTo(room) else { continue }
            // Nor does it stay on the phone's disk, in the shade or among the pictures drawn small (lead #4616).
            apiNow()?.cache?.cleared(room, upTo: upTo)
            RoomFileStore.shared.forget(room: room, mac: mac)
            clearedNotices?(room, upTo)
        }
        if let now = list.map(clearings.current) {
            if now != list { list = now; ChannelsWidgetFeed.save(now, you: YourName.of(mac)) }
        } else if let kept = apiNow()?.cached(["rooms"], as: RoomList.self) {
            // Heard of before the list was read: the widget's copy is from an earlier run (review #4632).
            ChannelsWidgetFeed.save(clearings.current(kept.value), you: YourName.of(mac))
        } else {
            ChannelsWidgetFeed.forget()
        }
        topics = clearings.current(topics)
        attention = clearings.current(attention)
        var lost = 0
        for room in rooms {
            guard let upTo = clearings.upTo(room) else { continue }
            said[room]?.removeAll { RoomClear.gone($0.seq, upTo) }
            lost += outbox.cleared(room, upTo: upTo)
        }
        if lost > 0 { notice?(RoomClear.lost(lost)) }
    }

    /// The items read again; `always`: even when the list's count has not changed (their page is open). `ticket`: the
    /// Mac's, taken where the read began (`turn`).
    func refreshAttention(_ api: AgentSwitchAPI?, always: Bool = false, ticket: Int? = nil) async {
        let asked = ticket ?? turn.ticket
        guard let api, !unsupported, turn.isNow(asked) else { return }
        guard always || attentionAt != attentionCount else { return }
        let count = attentionCount
        do {
            let read = try await api.roomAttention().items
            guard turn.isNow(asked) else { return }
            // Read before a clearing known by now: what is gone is neither listed nor told of.
            let items = clearings.current(read)
            attention = items
            attentionAt = count
            let ids = Set(items.map(\.id))
            if let seen = attentionSeen {
                let fresh = items.filter { !seen.contains($0.id) }
                if !fresh.isEmpty { newAttention?(fresh) }
            }
            // What went away and comes back later is new again.
            attentionSeen = ids
        } catch {
            // A Mac from before 等你处理: nothing to show.
            if turn.isNow(asked), case APIError.http(let status, _) = error, status == 404 || status == 403 { attention = []; attentionAt = count }
        }
    }

    /// The list read again. `ticket`: the Mac's, taken where what asks for it began — before its first wait (`turn`).
    func refresh(_ api: AgentSwitchAPI?, ticket: Int? = nil) async {
        let asked = ticket ?? turn.ticket
        guard let api, turn.isNow(asked) else { return }
        if list == nil, let kept = api.cached(["rooms"], as: RoomList.self) {
            let (now, news) = clearings.take(kept.value)
            list = now
            keptAt = kept.at
            sweep(news)
        }
        do {
            let fresh = try await api.rooms(etag: etag)
            guard turn.isNow(asked) else { return }
            if let fresh {
                let (now, news) = clearings.take(fresh.list)
                list = now
                etag = fresh.etag
                sweep(news)
            }
            // The widget's copy written from the list — unchanged too (304): the user's name is not in the list, so a
            // name the Mac said since, in a room's page, reaches the widget only so (review #1158). The same copy is
            // not written twice.
            ChannelsWidgetFeed.save(list, you: YourName.of(mac))
            keptAt = nil
            unsupported = false
            error = nil
            // Read again when the count changed — and when the list did while something waits: one item can take
            // another's place with the count the same.
            if attentionAt != attentionCount || (fresh != nil && attentionCount > 0) { await refreshAttention(api, ticket: asked) }
            await refreshTopics(api, asked: asked)
        } catch is RoomsUnsupported {
            guard turn.isNow(asked) else { return }
            unsupported = true
            list = RoomList(rooms: [])
            etag = nil
            error = nil
        } catch {
            if turn.isNow(asked) { self.error = error.localizedDescription }
        }
    }

    /// The followed topics read again, unless unchanged; a Mac before them has none.
    private func refreshTopics(_ api: AgentSwitchAPI, asked: Int) async {
        // A read for a Mac before takes no number among this one's (review #2393).
        guard turn.isNow(asked) else { return }
        let mine = topicsOrder.ask()
        // The renames taken before the read (review #2388): a rename while it is on its way makes the name it says old.
        let renames = YourName.renames(mac)
        // What the read is weighed against: "unchanged" (304) says these are still so (review #2395).
        let had = (topics: topics, etag: topicsEtag)
        let got: (topics: [RoomFollowedTopic], etag: String?)?
        do { got = try await api.followedTopics(etag: had.etag) } catch { return }
        // Late (review #2392): for a Mac before, begun before a rename on the phone, or asked before a read already
        // taken (a rename on the Mac between them) — its topics, their version and the name they say are older than
        // what is here, and are dropped whole.
        guard turn.isNow(asked), YourName.renames(mac) == renames, topicsOrder.take(mine) else { return }
        // Unchanged since it was asked: what was here then stands, though an earlier read's answer came in between.
        let now = got ?? had
        let there = clearings.current(now.topics)
        if topics != there { topics = there }
        topicsEtag = now.etag
        // The name the user goes by, as the topics' faces say it (lead #2362): the page names the user by it before any
        // room of this Mac has been opened.
        if let name = RoomFollowedTopic.yourName(in: now.topics) { YourName.note(name, mac: mac, since: renames) }
    }

    /// The followed topics read again: the Topics page shown or pulled.
    func refreshTopics(_ api: AgentSwitchAPI?) async {
        guard let api else { return }
        await refreshTopics(api, asked: turn.ticket)
    }

    /// A reply to a followed topic from its card on the Topics page (user #833): to the topic only, not the room as
    /// well; the list read again after it. Given up once the Mac the card is of is not the one now.
    func reply(to topic: RoomFollowedTopic, _ text: String, call: MacCall?) async throws {
        guard let call else {
            #if DEBUG
            if DemoRooms.isDemo { return }
            #endif
            throw APIError.transport("未连接 Mac。")
        }
        guard let got = await call.ask({ _ = try await $0.say(text, in: topic.room, topic: topic.n) }) else { throw CancellationError() }
        try got.get()
        await refreshTopics(call.api, asked: call.ticket)
    }

    func reset() {
        turn.next()
        // Nothing of the Mac before's goes to the next (review #2690 on Android).
        outbox.reset()
        outgoingFiles = [:]
        deeds.reset()
        clearings.reset()
        said = [:]
        letGoBehind()
        mac = nil
        topics = []
        topicsEtag = nil
        ChannelsWidgetFeed.forget()
        list = nil
        keptAt = nil
        etag = nil
        attention = []
        attentionAt = nil
        attentionSeen = nil
        unsupported = false
        error = nil
    }

    /// The user's message, in the room at once: put in the outbox with what it comes with, the time behind asked for.
    func submit(_ outgoing: RoomOutgoing, files: [RoomAttachment]) {
        if !files.isEmpty { outgoingFiles[outgoing.cid] = files }
        holdBehind()
        outbox.submit(outgoing)
    }

    /// Not Sent, tapped: Sending again, the time behind asked for again as for a new one (review #2984: given back
    /// once it was Not Sent, a Retry went on without it).
    func retry(_ cid: String) {
        guard outbox.items.contains(where: { $0.cid == cid && $0.state == .notSent }) else { return }
        holdBehind()
        outbox.retry(cid)
    }

    /// One message to the Mac in use: its pictures put into the room's shared folder first (each one once), then the
    /// words with where they are and its number. Taken off the line meanwhile, nothing more of it goes.
    private func deliver(_ outgoing: RoomOutgoing) async throws -> RoomSaid {
        guard let api = apiNow() else { throw APIError.unreachable }
        var paths: [String] = []
        for item in outgoingFiles[outgoing.cid] ?? [] {
            if let path = item.path { paths.append(path); continue }
            guard outbox.holds(outgoing.cid) else { throw CancellationError() }
            let put: MacUploaded
            do {
                put = try await api.putRoomFile(outgoing.room, name: item.name, data: item.data)
            } catch APIError.http(let status, _) where status == 413 {
                throw RoomOutbox.Refused("文件超过 25 MB，没有发出")
            }
            if let i = outgoingFiles[outgoing.cid]?.firstIndex(where: { $0.id == item.id }) { outgoingFiles[outgoing.cid]?[i].path = put.path }
            paths.append(put.path)
        }
        guard outbox.holds(outgoing.cid) else { throw CancellationError() }
        do {
            return try await api.say(outgoing.text, in: outgoing.room, replyTo: outgoing.replyTo, files: paths, topic: outgoing.topic,
                                     alsoRoom: outgoing.alsoRoom, cid: outgoing.cid)
        } catch APIError.http(let status, _) where status == 413 {
            throw RoomOutbox.Refused("文件超过 25 MB，没有发出")
        }
    }

    /// The Mac has it: kept for the pages until their reads have it (the last few of each room).
    private func saidBack(_ message: RoomMessage, in room: String) {
        guard !RoomClear.gone(message.seq, clearings.upTo(room)) else { return }
        var kept = said[room] ?? []
        guard !kept.contains(where: { $0.seq == message.seq }) else { return }
        kept.append(message)
        said[room] = Array(kept.suffix(20))
    }

    private func holdBehind() {
        guard behindTask == .invalid else { return }
        behindTask = UIApplication.shared.beginBackgroundTask(withName: "room outbox") { [weak self] in self?.letGoBehind() }
    }

    private func letGoBehind() {
        guard behindTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(behindTask)
        behindTask = .invalid
    }

    #if DEBUG
    /// The sample screens' rooms.
    func show(_ list: RoomList, attention: [RoomAttentionItem] = [], topics: [RoomFollowedTopic] = []) {
        self.list = list; self.attention = attention; self.topics = topics; attentionAt = list.attention
        if let name = RoomFollowedTopic.yourName(in: topics) { YourName.note(name, mac: mac) }
        ChannelsWidgetFeed.save(list, you: YourName.of(mac))
    }
    #endif
}

/// One room's page: the room as the Mac last gave it, what is being written, and what the user does in it.
@MainActor
@Observable
final class RoomPageModel {
    let id: String
    /// The room's messages as the page shows them: the room as last read, what is above it, and what was deleted here
    /// (RoomTimeline).
    private(set) var timeline: RoomTimeline
    /// The room as last read (its last messages).
    var detail: RoomDetail? { timeline.detail }
    /// Messages above the room's last page: those that fell off its top, and those read to reach one further up (a
    /// search's hit, a quote's original).
    var older: [RoomMessage] { timeline.older }
    /// When the reading that `detail` now stands for was asked — one the Mac answered (a new room, or "unchanged"
    /// against the version shown) — not a copy kept on the phone: what a Retry kept is let go by (review #1251).
    /// Kept `@ObservationIgnored` with `onConfirmed` so unchanged 2s polls do not invalidate the timeline view tree.
    @ObservationIgnored private(set) var confirmedAt: ContinuousClock.Instant?
    /// Invoked once a reading from the Mac is confirmed (even when unchanged), so retry state settles without
    /// re-evaluating `RoomPage.body`.
    @ObservationIgnored var onConfirmed: (@MainActor (ContinuousClock.Instant, [RoomSeat]) -> Void)?
    /// How the room is read again and again (batch2-item5.md): only what is new, now and then whole; answers and
    /// failures in the order the reads were asked, one asked before the one last taken late, and dropped (review #1251,
    /// #2755).
    @ObservationIgnored private var reads = RoomReads()
    /// The times the page let go of the messages it had and started again (review #2759): a page above read before is
    /// not its.
    @ObservationIgnored private var startedOver = 0
    /// The room was deleted (here or elsewhere): the page closes.
    private(set) var gone = false
    var error: String?
    /// What is written; a picture's `[Image #1]` deleted from it takes the picture off (`RoomDraftFiles`).
    var draft = "" { didSet { if draft != oldValue { files.follow(draft) } } }
    /// The message being answered.
    var replyTo: Int?
    /// A message to bring into view and mark for a moment (a search's hit, a quote tapped, 等你处理).
    var focus: Int?
    /// The pictures and files picked here to go with the next message, and those still being read (`RoomAttaching`).
    var files = RoomDraftFiles<RoomAttachment>()
    /// Each topic's box (lead #3215): a topic left and opened again has its words, files and 「同时发送到群」 as they
    /// were; gone with this page, as the room's own box is.
    let topicBoxes = RoomTopicBoxes<RoomAttachment>()
    /// A read of the room: the outbox takes off what it holds (`RoomOutbox.seen`).
    @ObservationIgnored var read: (@MainActor (String, [RoomMessage]) -> Void)?
    /// How far the room is known to be cleared by what else is read of the Mac (the list), as it is when asked; and told
    /// of what this page's reads say (`RoomsStore`).
    @ObservationIgnored var clearedElsewhere: (@MainActor () -> Int?)?
    @ObservationIgnored var tellCleared: (@MainActor (Int) -> Void)?
    /// Why the last message, or a picture for it, did not go: said above the box until the next try (the page's own
    /// error is cleared by the next good read of the room).
    var sendError: String?
    /// What the user had seen when the page opened: later messages that name the user are marked until it closes.
    private(set) var seenAtOpen: Int?
    @ObservationIgnored private var marking = false

    static let pollInterval: Duration = .seconds(2)

    /// The Mac the room is on, by its fingerprint: the one shown when the page opened.
    let mac: String?

    /// The page is of one member's messages only (user #4742): what it shows in place of the timeline's.
    let only: RoomOnly?
    /// The messages chosen, and what the user is asked about them, or about the room.
    let choice: RoomChoice

    init(id: String, detail: RoomDetail? = nil, mac: String? = YourName.mac, only: RoomMember? = nil) {
        self.id = id
        self.timeline = RoomTimeline(detail: detail)
        self.mac = mac
        self.only = only.map { RoomOnly(room: id, member: $0) }
        choice = RoomChoice(room: id, member: only)
        seenAtOpen = detail?.room.readSeq
        noteYourName(detail, kept: true)
        if let upTo = timeline.clearedUpTo { self.only?.cleared(upTo) }
        choice.shown = { [weak self] in self?.shown ?? [] }
        choice.cleared = { [weak self] in self?.clearedNow }
    }

    /// The name the user goes by (user #591) is the same in every room of a Mac: whichever is read says it — for the
    /// Mac it is on, whatever is shown when it comes (review #1037).
    /// `kept`: the room as the phone kept it, not as the Mac says it now — its name does not undo one the Mac said since
    /// (review #1159).
    private func noteYourName(_ detail: RoomDetail?, kept: Bool) {
        if let you = detail?.seat(RoomSeat.you) { YourName.note(you.name, mac: mac, kept: kept) }
    }

    /// `api`, while it is of the Mac this room is on; nil once another is in use: a tap as the page closes, or a question
    /// answered after the change, asks nothing of a Mac this room is not on — its rooms may have the same ids and
    /// numbers, one copied from the other (lead #4402, #4416).
    func here(_ api: AgentSwitchAPI?) -> AgentSwitchAPI? { mac == nil || mac == YourName.mac ? api : nil }

    /// The Mac this room is on is the one in use.
    var isHere: Bool { mac == nil || mac == YourName.mac }

    /// Words, or pictures alone.
    var canSend: Bool { !preparing && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }

    /// The words a message of pictures alone is written with: the service takes no message without words.
    static func wordsForPictures(_ n: Int) -> String { n == 1 ? "[图片]" : "[图片 × \(n)]" }

    /// The words a message of files alone is written with: pictures as before, else files.
    static func wordsForFiles(_ items: [RoomAttachment]) -> String {
        items.allSatisfy({ $0.thumbnail != nil }) ? wordsForPictures(items.count) : items.count == 1 ? "[文件]" : "[文件 × \(items.count)]"
    }

    /// True: this very reading was answered, and its answer taken — not one sent before it (review #4864).
    @discardableResult
    func refresh(_ api: AgentSwitchAPI?) async -> Bool {
        guard let api = here(api), !gone else { return false }
        cleared(clearedElsewhere?())
        // The room as it was last time, while this read is on its way (ResponseCache).
        let first = detail == nil
        if first {
            let reading = CACurrentMediaTime()
            let kept = api.cached(["rooms", id], as: RoomDetail.self)
            OpenClock.mark("kept room read in \(OpenClock.ms(since: reading))ms, \(kept.map { "\($0.value.messages.count) messages" } ?? "none")")
            if let kept {
                take(kept.value, kept: true)
                reads.known(kept.value.messages)
            }
        }
        // Only what is new, now and then whole (RoomReads); exactly as many new as come at most: whole at once.
        var taken = false
        for _ in 0..<3 {
            let ask = reads.next()
            let startedAt = ContinuousClock.now
            let asking = CACurrentMediaTime()
            let fresh: (room: RoomDetail, etag: String?)?
            do {
                fresh = try await api.room(id, etag: ask.etag, after: ask.after)
            } catch APIError.http(let status, _) where status == 404 {
                // Another Mac chosen while it was on its way: neither its answer nor its failure is this room's any
                // more (lead #4614).
                guard here(api) != nil else { return false }
                // Late, after a later reading was taken: not this room's state now — no closing the page on it, no
                // stale error over what is shown (review #1276, #2760). Taken, it stands for this reading in the order.
                guard reads.failed(ask) else { return false }
                gone = true
                return false
            } catch {
                guard here(api) != nil, reads.failed(ask) else { return false }
                self.error = error.localizedDescription
                return false
            }
            // Before it touches what the Mac now in use has: its outbox, its clearings.
            guard here(api) != nil else { return false }
            // The clearing as known now, not as it was when this was asked (lead #4614).
            cleared(clearedElsewhere?())
            // And as this answer says it, before it is known what becomes of its messages (lead #4830).
            let before = clearedUpTo
            cleared(fresh?.room.room.cleared?.seq)
            if let upTo = clearedUpTo, upTo > (before ?? -1) { tellCleared?(upTo) }
            let moves = reads.moves
            let took = reads.took(ask, fresh.map { ($0.room, $0.etag) }, before: detail)
            if reads.moves != moves { movedMembers(fresh?.room) }
            switch took {
            // One asked later has been taken already: this answer is older than what is shown — even "unchanged",
            // which was against the version it was asked with. Nothing, not even the error cleared nor the room read.
            case .late: return false
            case .same: break
            case .again(let came):
                restarting = true
                // What came holds the user's own too, Sending until said; the rest is read whole now.
                read?(id, came)
                choice.heard(came)
                startOver()
                continue
            case .room(let room, let came, let startOver):
                if startOver { startedOver += 1 }
                // Every message that came is the outbox's to look at, not only the last ones the room keeps (#2754).
                let stale = timeline.isStale(room)
                take(room, came: came, startOver: startOver)
                if startOver || restarting { restarting = false; restarted += 1 }
                // Read before a clearing known by now: the rest of it is as old, and the room is read whole next.
                if stale { reads.again(); reads.forget() }
            }
            // What is shown is the Mac's as of when this was asked, not a copy kept from before.
            confirmedAt = startedAt
            if let seats = detail?.seats { onConfirmed?(startedAt, seats) }
            taken = true
            if first { OpenClock.mark("room read from the Mac in \(OpenClock.ms(since: asking))ms") }
            break
        }
        if error != nil { error = nil }
        // One member's alone on the page: the others' are not seen by it.
        guard only == nil else { await readOnly(api); return taken }
        await markRead(api)
        if first { OpenClock.mark("marked read") }
        return taken
    }

    /// The member's messages, read after the room: when something was said in it since, or done to them.
    private func readOnly(_ api: AgentSwitchAPI) async {
        guard let only, let detail, onlyChanged == nil else { return }
        guard only.member.isStill(in: detail) else {
            movedOn = only.member.changed
            choice.end()
            return
        }
        only.know(detail)
        choice.know(detail)
        if only.note(timeline.shown) { countOnly = true }
        guard only.isBehind(detail.room.lastSeq) else { return }
        let first = !only.loaded
        do {
            let came = try await only.read(api, lastSeq: detail.room.lastSeq, still: { here(api) != nil && onlyChanged == nil })
            choice.heard(deleted: only.gone)
            if only.refused != nil { return choice.end() }
            if came || first || only.total == nil { countOnly = true }
        } catch {
            if here(api) != nil { self.error = error.localizedDescription }
        }
    }

    /// The member was renamed, or its name is another's now (review #4760), as the room says it or as the service
    /// refused: the page of its messages closes, saying this.
    var onlyChanged: String? { movedOn ?? only?.refused ?? choice.refused }
    private var movedOn: String?

    /// The times a name in the room has become another's (lead #4778): what was read is let go (`RoomReads.took`), and
    /// what is open over it closes with the box — on one member's page the page itself.
    private(set) var membersMoved = 0

    /// `now`: the room that says so. At once, not once it is read whole: that may fail (review #4808).
    private func movedMembers(_ now: RoomDetail?) {
        // First of all: a tap of before is known by it (`RoomPage.timeline`).
        membersMoved += 1
        choice.moved()
        guard let only, movedOn == nil else { return }
        movedOn = now.map(only.member.isStill) == false ? only.member.changed : RoomMember.someMoved
    }

    /// `member` is still who has that name; else what is to be said.
    func notStill(_ member: RoomMember) -> String? { detail.map(member.isStill) == false ? member.changed : nil }

    /// How many the member has is to be asked again.
    var countOnly = false

    func countOnly(_ call: MacCall?) async {
        guard countOnly, let only, let call, here(call.api) != nil else { return }
        countOnly = false
        let asked = only.newest, numbers = await choice.count(call)
        guard call.isNow, self.only === only else { return }
        only.counted(numbers, asked: asked)
        choice.heard(deleted: only.gone)
    }

    /// The times the page let go of what it had and the last messages came anew: it is at its newest again — left where it
    /// was, far up, it was past all there is, an empty screen.
    var restarts: Int { only?.restarts ?? restarted }
    private var restarted = 0
    @ObservationIgnored private var restarting = false

    /// The page lets go of the messages it has: those of a read now are not known to reach them (review #2759, #2777).
    private func startOver() {
        startedOver += 1
        timeline.startOver()
    }

    /// The next read is whole: the page back on screen, another address (RoomReads).
    func readWhole() { reads.again() }

    /// The timeline's messages with those the Mac said back to the outbox that this page's read has not yet: in the
    /// room's own talk, after what it has.
    func shown(with said: [RoomMessage]) -> [RoomMessage] {
        if let only { return only.messages }
        let more = timeline.notYetRead(said)
        return more.isEmpty ? shown : shown + more
    }

    /// The messages the timeline shows: the room's, with what was read above them.
    var shown: [RoomMessage] {
        if let only { return only.messages }
        #if DEBUG
        guard detail?.messages.isEmpty == false else { return timeline.shown }
        return timeline.shown + demoSaid
        #else
        return timeline.shown
        #endif
    }

    /// The room's messages as far as they are read: those the picture viewer pages through.
    var roomMessages: [RoomMessage] { shown }

    /// The message by number, wherever the page has it.
    func message(_ seq: Int) -> RoomMessage? {
        only?.messages.first { $0.seq == seq } ?? timeline.message(seq)
    }

    /// The first message there is, is on the page.
    var atStart: Bool { only?.atStart ?? timeline.atStart }

    /// A message looked for by number: had, none in the room, or not to be read now (review #1696).
    enum Found { case message(RoomMessage), none, cleared, failed }

    /// A message by number, wherever it is — this page's, or asked of the Mac (a topic's reply, one far above).
    func find(_ seq: Int, api: AgentSwitchAPI?) async -> Found {
        if RoomClear.gone(seq, clearedUpTo) { return .cleared }
        if let m = message(seq) { return .message(m) }
        #if DEBUG
        if api == nil, DemoRooms.isDemo { return [34, 31].flatMap(DemoRooms.topicThread).first { $0.seq == seq }.map(Found.message) ?? .none }
        #endif
        guard let api = here(api) else { return .failed }
        guard let page = try? await api.roomMessages(id, before: seq + 1, limit: 1) else { return RoomClear.gone(seq, clearedUpTo) ? .cleared : .failed }
        if RoomClear.gone(seq, clearedUpTo) { return .cleared }
        choice.heard(page.messages)
        return page.messages.first { $0.seq == seq }.map(Found.message) ?? .none
    }

    /// The `#n` jumps asked for, counted (review #1696): only the last one asked goes on — one answered after a later
    /// one was asked neither scrolls, opens nor says anything.
    private(set) var jumps = 0
    /// A jump asked for now: its count, to be checked with `still`.
    func jump() -> Int { jumps += 1; return jumps }
    func still(_ jump: Int) -> Bool { jump == jumps }

    /// Bring a message into view: the pages above read until it is there (a few at most). What stopped it, when it is
    /// not there after all (review #1616): nil once it is.
    /// Asked for as jump `jump` (`self.jump()`; nil: a jump of its own): given up, saying nothing, once another is.
    @discardableResult
    func reveal(_ seq: Int, api: AgentSwitchAPI?, jump: Int? = nil) async -> String? {
        guard api == nil || here(api) != nil else { return nil }
        let jump = jump ?? self.jump()
        if RoomClear.gone(seq, clearedUpTo) { return RoomClear.wentWith(seq) }
        if !(shown.contains { $0.seq == seq }), let api {
            var tries = 0
            var failed = false
            while tries < Self.revealPages, let top = shown.first?.seq, top > seq {
                tries += 1
                let era = startedOver
                let page = try? await api.roomMessages(id, before: top, limit: 200, main: true)
                guard still(jump), here(api) != nil else { return nil }
                if RoomClear.gone(seq, clearedUpTo) { return RoomClear.wentWith(seq) }
                guard let page else { failed = true; break }
                // The page started over meanwhile (review #2759): what was above its old first is not above its first
                // now — read on from where it is. So too when the page above was read above it meanwhile (review #3534).
                guard era == startedOver, shown.first?.seq == top else { continue }
                guard !page.messages.isEmpty else { break }
                choice.heard(page.messages)
                timeline.putAbove(page.messages)
            }
            if !(shown.contains { $0.seq == seq }) {
                return failed ? "没能往前读到 #\(seq)，稍后再试" : tries >= Self.revealPages ? "#\(seq) 太早了：往前读了 \(Self.revealPages * 200) 条还没到，可以搜它的字" : "群里没有 #\(seq)"
            }
        }
        guard still(jump) else { return nil }
        focus = seq
        return nil
    }

    /// How many pages above a message is read for at most.
    static let revealPages = 10

    /// The page above the oldest the page has is being read (lead #3112: all of it drawn, the top reached).
    private(set) var readingAbove = false
    /// Since which start the Mac has had nothing above the oldest the page has in the room's own talk (none, or only
    /// topics' replies): not asked again until the page starts over.
    private var noneAboveSince: Int?
    var noneAbove: Bool { noneAboveSince == startedOver }

    /// What reading the page above came to.
    enum Above { case read, noMore, failed, skipped }

    /// The page above the oldest the page has (Android's `loadOlder`), put above it.
    func readAbove(api: AgentSwitchAPI?) async -> Above {
        guard let api = here(api), !readingAbove, !noneAbove, !atStart, let top = shown.first?.seq else { return .skipped }
        readingAbove = true
        defer { readingAbove = false }
        if let only {
            defer { choice.heard(deleted: only.gone) }
            do { return try await only.readAbove(api, still: { here(api) != nil && onlyChanged == nil }).map { $0 ? .read : .noMore } ?? .skipped } catch { return here(api) == nil ? .skipped : .failed }
        }
        let era = startedOver
        let page = try? await api.roomMessages(id, before: top, limit: 200, main: true)
        // The page started over meanwhile (review #2759): what was above its old first is not above its first now. Or
        // a jump read above it first (review #3534): this page is that one, put once. Failed all the same (review
        // #3535): an old read's failure is not said over the page that started over.
        guard era == startedOver, shown.first?.seq == top else { return .skipped }
        guard let page else { return .failed }
        guard !page.messages.isEmpty else { noneAboveSince = era; return .noMore }
        choice.heard(page.messages)
        return timeline.putAbove(page.messages) > 0 ? .read : .skipped
    }

    /// The words found in the room, newest first.
    func search(_ query: String, api: AgentSwitchAPI?) async throws -> [RoomMessage] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, api == nil || here(api) != nil else { return [] }
        guard let api else {
            // The sample screens: what the page has.
            return shown.filter { $0.text.range(of: q, options: [.caseInsensitive]) != nil }.reversed()
        }
        return try await api.roomMessages(id, query: q, limit: 100).messages
    }

    /// `came`: the messages the answer brought (an after's may be more than the room keeps); nil: the room's.
    private func take(_ fresh: RoomDetail, came: [RoomMessage]? = nil, startOver: Bool = false, kept: Bool = false) {
        if seenAtOpen == nil { seenAtOpen = fresh.room.readSeq }
        noteYourName(fresh, kept: kept)
        let before = clearedUpTo
        timeline.show(fresh, came: came ?? [], startOver: startOver)
        if let upTo = clearedUpTo, upTo > (before ?? -1) {
            sweep()
            tellCleared?(upTo)
        }
        // What the Mac has of the user's: off the outbox (a copy kept on the phone says only what was).
        if !kept { read?(id, came ?? fresh.messages) }
        choice.heard(came ?? [])
        choice.heard(fresh.messages)
    }

    /// Read again now, not "unchanged": the Mac said a message of the user's back, which the page shows meanwhile. Only
    /// what is new is asked for, after the last message read — not after the user's own, which others' may come before.
    func readAgain(_ api: AgentSwitchAPI?) async {
        reads.forget()
        await refresh(api)
    }

    /// The room whole, as it is now: something the user did to it may be to an older message.
    @discardableResult
    func readAllAnew(_ api: AgentSwitchAPI?) async -> Bool {
        reads.again()
        reads.forget()
        return await refresh(api)
    }

    /// While the room is on screen, what is in it is seen — not under the lock (review #2969): asked as the answer is
    /// in, so a read that went out before the app locked marks nothing either. The first reading after the unlock does.
    private func markRead(_ api: AgentSwitchAPI) async {
        guard let room = detail?.room, room.lastSeq > room.readSeq, !marking, !LockCover.shared.locked else { return }
        marking = true
        defer { marking = false }
        _ = try? await api.markRoomRead(id, upTo: room.lastSeq)
    }

    /// The message the user just sent: it flies from the box to its row (user #995) — the row waiting in the outbox.
    var sent: Int?

    #if DEBUG
    /// The sample screens (`-uiDemoScreen roomsend`): a message said as if the Mac had taken it — `from` another, a
    /// message of theirs; without `receipt`, the room has it before the Mac's answer comes (`demoReceipt`).
    @discardableResult func demoSend(_ text: String, from: String = RoomSeat.you, receipt: Bool = true) -> Int {
        let seq = (shown.last?.seq ?? 0) + 1
        if receipt, from == RoomSeat.you { sent = seq }
        demoSaid.append(RoomMessage(seq: seq, from: from, replyTo: from == RoomSeat.you ? replyTo : nil, text: text, at: Int64(Date().timeIntervalSince1970 * 1000)))
        if from == RoomSeat.you { replyTo = nil }
        return seq
    }
    func demoReceipt(_ seq: Int) { sent = seq }
    private(set) var demoSaid: [RoomMessage] = []
    #endif

    /// The user's words go (batch2-send.md): the box emptied at once and the message in the room as the user's own,
    /// Sending until the Mac has it — its pictures put into the room's shared folder first, by the outbox.
    func send(into rooms: RoomsStore, api: AgentSwitchAPI?) {
        guard here(api) != nil, canSend else { return }
        // Cleared, as the list has it and the page has not read yet: an answer to what is gone goes without it.
        cleared(clearedElsewhere?())
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = words.isEmpty ? Self.wordsForFiles(attachments) : words
        let outgoing = RoomOutgoing(room: id, text: text, replyTo: replyTo, files: attachments.count)
        rooms.submit(outgoing, files: attachments)
        sent = outgoing.shownSeq
        sendError = nil
        files.clear()
        draft = ""
        replyTo = nil
    }

    /// One the Mac refused (Not Sent), back in the box after what is written there, to be put right and sent anew: who
    /// it is for, above all, when what it answered was cleared (lead #4590).
    func edit(_ outgoing: RoomOutgoing, in rooms: RoomsStore) {
        guard here(rooms.apiNow()) != nil, rooms.outbox.holds(outgoing.cid) else { return }
        rooms.outbox.remove(outgoing.cid)
        draft = [draft, outgoing.text].filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
    }

    /// Something done to the room or one of its seats, then the room read again; false and why when the Mac refuses.
    @discardableResult
    func run(_ api: AgentSwitchAPI?, _ work: (AgentSwitchAPI) async throws -> Void) async -> Bool {
        guard let api = here(api) else { return false }
        do {
            try await work(api)
            await readAllAnew(api)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// 戳一下: what waits for each of these members is given to it now, and the room read again; who could not be
    /// given it says why, in the page's error line.
    func poke(_ handles: [String], api: AgentSwitchAPI?) async {
        guard let api = here(api), !handles.isEmpty else { return }
        var missed: [String] = []
        do {
            for h in handles {
                for r in try await api.pokeRoom(id, handle: h) where !r.given {
                    missed.append("没戳到 @\(r.handle)：\(r.why ?? "没给到")")
                }
            }
        } catch {
            missed.append(error.localizedDescription)
        }
        await readAllAnew(api)
        if !missed.isEmpty { self.error = missed.joined(separator: "\n") }
    }

    /// How far the room was cleared, by the last word of it: this page's or the list's.
    private var clearedNow: Int? { [clearedUpTo, clearedElsewhere?()].compactMap { $0 }.max() }

    /// `seqs` as the button drew them; `kind` nil: one message's `删除消息…` (`RoomChoice.ask`).
    func ask(_ seqs: [Int], _ kind: RoomDeedKind? = nil, call: MacCall?) {
        guard let detail, let call, here(call.api) != nil else { return }
        choice.ask(seqs, kind, in: detail, call: call)
    }

    func askClear(call: MacCall?) {
        guard let call, here(call.api) != nil else { return }
        choice.askClear(call: call)
    }

    @discardableResult
    func confirm(_ asked: RoomAsking, _ kind: RoomDeedKind, with deeds: RoomDeeds) -> Task<Void, Never>? {
        guard here(asked.call.api) != nil else { choice.asking = nil; return nil }
        return choice.confirm(asked, kind, with: deeds)
    }

    @ObservationIgnored private var deedSeen = 0

    /// A deed ended: this page read again, then the list, both of the Mac it was asked of (`call`, taken before the first
    /// wait): another one shown meanwhile is not told of this one's rooms (review #4665).
    func ended(_ deed: RoomDeed?, call: MacCall?, in rooms: RoomsStore) async {
        guard let call, call.isNow else { return }
        await ended(deed, api: call.api)
        await rooms.refresh(call.api, ticket: call.ticket)
    }

    /// One of the room's deeds ended (`RoomDeeds`): the messages it deleted are so here — above the room's last ones no
    /// read reaches them, and a read asked before would bring their words back (review #3055) — none are chosen any
    /// more, and the room is read whole, whatever it came to.
    func ended(_ deed: RoomDeed?, api: AgentSwitchAPI?) async {
        guard let deed, !deed.running, deed.n > deedSeen, let api = here(api) else { return }
        deedSeen = deed.n
        if deed.done {
            choice.end()
            if let n = replyTo, deed.seqs.contains(n) { replyTo = nil }
            timeline.deleted(deed.seqs)
            only?.deleted(deed.seqs)
        }
        only?.again()
        countOnly = only != nil
        await readAllAnew(api)
    }

    /// The room's messages up to this were cleared (Clear Messages, user #4555), as far as the page knows; nil: never.
    var clearedUpTo: Int? { timeline.clearedUpTo }

    /// They were, here or on another device: they go from the page at once, with what was being done to them. What is
    /// being written stays, but for what it answered; what was being written to a topic goes with it.
    func cleared(_ upTo: Int?) {
        guard timeline.cleared(upTo) else { return }
        sweep()
    }

    private func sweep() {
        guard let upTo = clearedUpTo else { return }
        // A page above asked for before is of what is gone.
        startedOver += 1
        topicBoxes.clearedUpTo(upTo)
        if RoomClear.gone(replyTo, upTo) { replyTo = nil }
        if RoomClear.gone(focus, upTo) { focus = nil }
        choice.cleared(upTo: upTo)
        only?.cleared(upTo)
        // The next read is whole: it is what is kept for the next time the room is opened (ResponseCache).
        reads.again()
        reads.forget()
    }

    func delete(_ api: AgentSwitchAPI?) async {
        guard let api = here(api) else { return }
        do { try await api.deleteRoom(id); gone = true } catch { self.error = error.localizedDescription }
    }
}
