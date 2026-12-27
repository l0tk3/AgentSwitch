import AgentSwitchMacCore
import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// The Chat Room page's state (docs/chatroom-v0.md §10): the rooms of the node the window is on, the room on screen,
/// what is being written, and what floats over the page. Everything it shows is the service's; each thing the user
/// does is one call, after which the room is read again.
@MainActor
@Observable
final class RoomsModel {
    /// What floats over the page: a room being made, sessions being added to the one on screen, or its name and topic
    /// being changed.
    enum Sheet: Equatable { case new, add, edit, notes, tasks, files, models, avatar, words, thinking }

    @ObservationIgnored var client: () -> DaemonClient = { fatalError("no client") } { didSet { hasClient = true } }
    /// The page has said whose rooms these are. Its task does, and a task of a view inside it may run before that one.
    @ObservationIgnored private(set) var hasClient = false
    /// A made-up page for the design preview: shown as it is, the service never asked.
    @ObservationIgnored var demo = false
    /// The rooms are this Mac's own: a file's path is one this Mac has, so files can be picked and shown in Finder.
    var onThisMac = true
    /// The node the rooms are on; nil: this Mac.
    @ObservationIgnored var nodeId: String? { didSet { if nodeId != oldValue { previewRound += 1 } } }

    /// The name the user goes by on this page's node (user #591), the same in every room of it: whichever room is read
    /// says it; gone with the node (`reset`). Each page its own (audit #1069).
    private(set) var you = Room.You()
    /// The asks for the list and the rooms: an answer to one made before the node was taken up, or overtaken by a later
    /// ask's, is let go (review #1197, #1211).
    @ObservationIgnored private var asks = Room.Asks()
    /// What the user is called on this page: the name, or "You" (`\.youWord` below the page).
    var youWord: String { you.word }

    private(set) var rooms: [RoomSummary] = []
    /// The name the user goes by (user #591) is read from it where it is set (`you.read`): a fresh answer, or a room
    /// kept from before.
    private(set) var room: Room?
    private(set) var rows: [RoomRow] = []
    /// The rooms were read at least once (an empty list is then "no rooms", not "not yet").
    private(set) var loaded = false
    /// The service could not be read.
    private(set) var error: String?
    /// What the last thing the user did came to, when it failed; gone with the next that works.
    private(set) var problem: String?
    /// The one room this page shows (the Dispatch page: the 调度台 room); nil: any of the list.
    var pinned: String? { didSet { if let pinned, selected != pinned { selected = pinned } } }
    var selected: String? {
        didSet {
            // A channel taken from the list, the one shown again too: the Topics page gives way to it.
            topicsPage = false
            guard selected != oldValue else { return }
            roomOpenings += 1
            roomSure = false
            deletedHeard = []
            naming += 1
            remoteSeatGen += 1
            remoteSeatModels = [:]
            remoteSeatProfiles = [:]
            // A preview still on its way belongs to the room left, even if it is come back to (review #1181).
            previewRound += 1
            // What was being written stays with its channel (user #345: 聊天框的缓存是全channel共享的？).
            if let oldValue { drafts[oldValue] = Draft(text: draft, files: files, tokens: attachTokens, replyTo: replyTo, task: draftTask, edits: draftEdits) }
            // What follows is the room's draft put back, not the user's editing.
            restoringDraft = true
            defer { restoringDraft = false }
            // The channel as it was last seen is shown at once, and asked for now — not at the page's next look, a
            // second and a half of an empty page later (user #532: 切换channel的时候会白屏加载一小段时间).
            let had = selected.flatMap { kept[$0] }
            mainHistory = RoomMainHistory()
            loadingOlder = false
            olderFailed = nil
            if let had { _ = mainHistory.merge(fresh: had.room, previous: nil) }
            room = had?.room
            you.read(had?.room, fresh: false)
            rows = []
            roomVersion = had?.version
            replyTo = nil
            files = []
            card = nil
            filesBack = nil
            only = nil
            selection = nil
            clearing = nil
            deletingMessage = nil
            taskFilter = nil
            draftTask = nil
            drawer = false
            openTopic = nil
            topicList = false
            closeSearch()
            taskSeen = [:]
            taskBase = nil
            if let selected, pinned == nil { UserDefaults.standard.set(selected, forKey: "roomsSelected") }
            if let had { rows = RoomRow.rows(had.room, task: nil, byLatestReply: byLatestReply); seen(had.room) }
            let writing = selected.flatMap { drafts[$0] } ?? Draft()
            attachTokens = writing.tokens
            files = writing.files
            draft = writing.text
            replyTo = writing.replyTo
            draftTask = writing.task
            draftEdits = writing.edits
            if selected != nil, !demo { Task { await loadRoom() } }
        }
    }
    /// What was being written in each channel, kept while another is shown.
    private struct Draft {
        var text = ""
        var files: [String] = []
        var tokens = RoomAttachTokens()
        var replyTo: Int?
        var task: Int?
        var edits = 0
    }
    @ObservationIgnored private var drafts: [String: Draft] = [:]
    /// Counts the user's changes to the draft on screen (its text, files, the message it answers), kept with the room's
    /// draft when another is shown: a message's answer clears the draft only if it is the very one that was sent —
    /// the same words typed again after are a new one (review #1305).
    @ObservationIgnored private var draftEdits = 0
    @ObservationIgnored private var restoringDraft = false
    /// Counts the nodes taken up (`reset`): an answer to a message sent before touches no draft after (review #1319).
    @ObservationIgnored private var resets = 0
    private func edited() { if !restoringDraft { draftEdits += 1 } }

    /// The channels read since the page opened, each as it was last answered (with the version to ask after).
    @ObservationIgnored private var kept: [String: (room: Room, version: String?)] = [:]

    // writing
    var draft = "" { didSet { if draft != oldValue { edited(); typed(); tokensChanged() } } }
    /// The `[Image #1]` / `[File …]` tokens standing in the box for the files (RoomAttachTokens).
    private var attachTokens = RoomAttachTokens()
    /// Put in at the cursor once: a file's token.
    private(set) var insert: InsertRequest?
    /// Put in place of the `@…` being typed once: a name taken from the list.
    private(set) var replace: ReplaceRequest?
    /// Where the caret is in the box (UTF-16); nil: not told yet, the end.
    private var caret: Int?
    var draftHeight: CGFloat = 0
    var replyTo: Int? { didSet { if replyTo != oldValue { edited() }; if let replyTo, let task = room?.messages.first(where: { $0.seq == replyTo })?.task { draftTask = task } } }
    /// The task the next message is about (its label, 2026-11-24): taken from the message answered, or the one the
    /// timeline is narrowed to; the user can change it beside the box. nil: about no one task.
    var draftTask: Int?
    /// The timeline narrowed to one task's messages (a label clicked); nil: all of them.
    var taskFilter: Int? {
        didSet {
            guard taskFilter != oldValue else { return }
            only = nil
            selection = nil
            if let taskFilter { draftTask = taskFilter } else { draftTask = nil }
            if let room { rows = RoomRow.rows(room, task: taskFilter, byLatestReply: byLatestReply); seen(room) }
            if searching { Task { await runSearch() } }
        }
    }

    // topics (user #568: 类似飞书的 topic 机制)
    /// A topic stands at its last reply (user #595: Topic 的排序方式), as Settings › Channels says.
    var byLatestReply: Bool { RoomTopicOrder.load(UserDefaults.standard.string(forKey: RoomTopicOrder.key) ?? "") == .latest }
    /// The order changed in Settings: the timeline laid again.
    func relayout() { if let room { rows = RoomRow.rows(room, task: taskFilter, byLatestReply: byLatestReply) } }
    /// The topic open at the side: the number of the message it hangs from.
    var openTopic: Int? {
        didSet {
            guard openTopic != oldValue else { return }
            topicOpenings += 1
            topicLit = nil
            litWanted = nil
            topicAt = nil
            topicSaid = nil
            // Its first is the one the service names on loading it (lead #1832: a reply with a status of its own is
            // its own, which the message cannot tell). From a service that names none: as the room's page has the
            // one opened (review #1716), else as the load's.
            topicRoot = nil
            // As the room has them when it is opened: a status taken away by the room's very next answer counts.
            topicOwned = room.map { Set($0.tasks.compactMap(\.topic)) }
            topicGuess = openTopic.flatMap { n in room?.messages.first { $0.seq == n }.map { $0.topic ?? $0.thread ?? n } }
            topicThread = []
            topicDraft = ""
            topicFiles = []
            topicAlso = false
            closingTopic = false
            topicNames.close()
            topicCaret = nil
            if openTopic != nil, !demo { Task { await loadTopic() } }
        }
    }
    /// Counts the topics opened: a reply's draft is the one of the opening it was begun in (review #1109: A, B, then A
    /// again is a new draft, which a file picked for the first does not join).
    @ObservationIgnored private var topicOpenings = 0
    /// The open topic whole: the message it hangs from, then its replies.
    private(set) var topicThread: [RoomMessage] = []
    var topicDraft = "" { didSet { if topicDraft != oldValue { topicEdits += 1 } } }
    /// The names offered for the `@…` being typed in the reply box, where its caret is, and a name taken put in place.
    private(set) var topicNames = RoomNameOffer()
    @ObservationIgnored private var topicCaret: Int?
    var topicReplace: ReplaceRequest?
    var topicFocusRequests = 0
    /// Counts the changes to the reply's draft: an answer clears it only when it is the very one sent (review #1305).
    @ObservationIgnored private var topicEdits = 0
    /// Files and pictures going with the reply in the topic (user #707: 话题里不能粘贴图片).
    private(set) var topicFiles: [String] = [] { didSet { if topicFiles != oldValue { topicEdits += 1 } } }
    var canSendInTopic: Bool {
        !topicSending && uploading == 0 && topicHead != nil && (!topicDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !topicFiles.isEmpty)
    }
    /// The reply goes to the room's own talk as well (「同时发到群」; user #573: 默认不勾).
    var topicAlso = false
    /// Its conclusion is being written, to close it.
    var closingTopic = false
    private(set) var topicSending = false
    /// Counts the replies sent (and the nodes taken up): only the latest one's answer lets `topicSending` go.
    @ObservationIgnored private var topicSends = 0

    /// `page`: the page asked for by this message again (one a `#n` was shown on, `topicAt`); nil: the last.
    /// `again`: asked once more by its first, as the page before told (not a third time).
    func loadTopic(page: Int? = nil, again: Bool = false) async {
        guard !demo, let id = selected, let n = openTopic else { return }
        // Asked of this node, for this opening of the room and of the topic; only the last asked is taken (review
        // #1627: 7, 8, 7 again — the first 7's late answer is not the topic's now, nor is it read for it).
        topicLoads += 1
        let mine = topicLoads, node = nodeId, round = resets, entered = roomOpenings, opening = topicOpenings
        let ask = self.client()
        // A message to light asks for the page that has it; else the conversation's first, for its last page — one
        // said in it just now too (review #1703).
        let wanted = litWanted.flatMap { $0.go == numberGoes && $0.topic == n ? $0.n : nil }
        let known = topicRoot
        let still = {
            self.topicLoads == mine && self.nodeId == node && self.resets == round && self.roomOpenings == entered
                && self.topicOpenings == opening && self.selected == id && self.openTopic == n
        }
        do {
            let got = try await ask.topicMessages(n, in: id, at: wanted ?? page ?? known, head: known ?? topicGuess)
            let thread = got.messages
            guard still() else { return }
            // The page of a `#n` clicked before another: not shown over what that one did (review #1734).
            if let wanted, litWanted.map({ $0.go != numberGoes || $0.n != wanted }) ?? true { return }
            topicThread = thread
            heard(thread)
            topicAt = wanted ?? page
            // Its first: as the service names it, each time (review #1863: a reply's own status taken away, it is the
            // chain's again); none on an empty page, where nothing is written (review #1864). From a service that names
            // none: from a page that has the one opened, not from one that has not (review #1744).
            if thread.isEmpty {
                topicRoot = nil
                problem = "没有读到这个话题，请稍后再试"
            } else if let root = got.root {
                topicRoot = root
            } else if known == nil {
                if thread.contains(where: { $0.seq == n }) { topicRoot = topicGuess ?? RoomThread.head(thread, of: n) }
                else { problem = "没有读到这个话题，请稍后再试" }
            }
            // Asked by another than its first (the one opened, a reply far up a long one; or its first before a status
            // taken away made it the chain's, review #1887), more after: its last page is asked by its first, once
            // (lead #1681).
            let asked = wanted ?? page ?? known ?? n
            if wanted == nil, page == nil, got.later, let root = topicRoot, root != asked, !again {
                await loadTopic(again: true)
                return
            }
            // A message to light there (`#n`): lit if the load has it, not deleted (review #1639) — and only for the
            // last `#n` clicked, in this topic (review #1647); a click since has its own way.
            if let wanted = litWanted {
                litWanted = nil
                if wanted.go == numberGoes, wanted.topic == n {
                    if thread.contains(where: { $0.seq == wanted.n && !$0.deleted }) { topicLit = wanted.n }
                    else { problem = "#\(wanted.n) 不在这个群里，或已经删除。" }
                }
            }
            // Read: as far as it goes now.
            if let head = topicRoot, let last = thread.last, last.seq > (room?.topics[head]?.seen ?? 0) { try? await ask.markTopic(head, seen: last.seq, in: id) }
        } catch {
            // Not loaded: no message is lit there either; one lit since by another click stays. A load for a `#n`
            // clicked before another says nothing over what that one said (review #1659).
            guard still() else { return }
            let stale = litWanted.map { $0.go != numberGoes } ?? false
            litWanted = nil
            if !stale { problem = Self.say(error) }
        }
    }
    /// The page shown was asked for by this message (a `#n` clicked), not the conversation's last: kept as it is when
    /// the room says more, until a reply is sent or it is opened again (review #1735).
    @ObservationIgnored private var topicAt: Int?
    /// The last said in the open topic as the room's last answer told it: a page kept is read again only when it moves.
    @ObservationIgnored private var topicSaid: Int?
    /// The message a `#n` clicked lights once its topic is loaded (`loadTopic`): its number, the click, the topic.
    @ObservationIgnored private var litWanted: (n: Int, go: Int, topic: Int)?
    /// The open topic's conversation's first, as the service names it (lead #1832): what is written of it is written there.
    /// nil until known: nothing is written of it before (review #1716: opened from #2, not #2's then #1's).
    var topicHead: Int? { openTopic == nil ? nil : topicRoot }
    /// Found at the topic's first load (`RoomThread.head`); a later page of a long one may not hold the one opened.
    private(set) var topicRoot: Int?
    /// The open topic's first as the room's page has the one opened: for a service that does not name it.
    @ObservationIgnored private var topicGuess: Int?
    /// The topics with a task (a status) of their own as the room last said, from the topic's opening on: when those
    /// of the open topic and its first change, which conversation it is may have (review #1863), so it is read again.
    @ObservationIgnored private var topicOwned: Set<Int>?
    /// Counts the topic's loads asked for (`loadTopic`).
    @ObservationIgnored private var topicLoads = 0
    /// Counts the rooms opened (`selected`): A, B, then A again is another opening (review #1627).
    @ObservationIgnored private var roomOpenings = 0

    #if DEBUG
    /// The design preview: a topic open at the side with these in it.
    func showTopic(demo n: Int, thread: [RoomMessage]) { openTopic = n; topicThread = thread; topicRoot = RoomThread.head(thread, of: n) }
    #endif

    /// A reply in the open topic.
    func sendInTopic() {
        guard let id = selected, let head = topicHead, canSendInTopic else { return }
        let text = topicDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let also = topicAlso, sent = topicFiles
        topicNames.close()
        // The draft it was written in: this node, this room, this opening of the topic (review #1299).
        let node = nodeId, opening = topicOpenings, edits = topicEdits, round = resets
        topicSending = true
        topicSends += 1
        let tag = topicSends
        // The node's client as of the press, not as of whenever the task runs (review #1306).
        let api = client()
        Task {
            let here = { self.resets == round && self.nodeId == node && self.selected == id && self.topicOpenings == opening }
            var said = false
            do {
                try await api.say(text, files: sent, topic: head, alsoRoom: also, in: id)
                said = true
                // Another room's, another topic's, the same topic opened again: its draft is not this one's.
                if here() {
                    if topicEdits == edits { topicDraft = ""; topicFiles = [] }
                    problem = nil
                }
            } catch {
                if here() { problem = Self.say(error) }
            }
            // Only the latest reply's own lock is let go; one from before the node was taken up again does nothing
            // more (review #1325).
            if topicSends == tag { topicSending = false }
            guard here() else { return }
            // Said: the conversation's last page, the reply on it. Not said: the page shown stays (review #1760).
            await loadTopic(page: said ? nil : topicAt)
            await load()
        }
    }

    /// The open topic closed with what it came to; "" opens it again.
    func closeTopic(_ conclusion: String) {
        guard let id = selected, let n = topicHead else { return }
        closingTopic = false
        act { try await $0.markTopic(n, closed: conclusion.trimmingCharacters(in: .whitespacesAndNewlines), in: id) }
    }

    func followTopic(_ on: Bool) {
        guard let id = selected, let n = topicHead else { return }
        act { try await $0.markTopic(n, follow: on, in: id) }
    }

    // the topics the user follows, in every channel (user #782: 左边栏加「话题」一组)
    private(set) var followed: [FollowedTopic] = []
    @ObservationIgnored private var followedVersion: String?

    func loadFollowed() async {
        guard !demo else { return }
        // Asked by the polling, the Topics page and following alike: the slower answer does not undo the newer, nor
        // one from a node left (review #1220).
        let ask = asks.ask()
        // "Nothing new" counts as an answer; a failure says nothing (as before).
        guard let reply = try? await Optional(client().followedTopics(version: followedVersion)), asks.take(ask, for: "followed"), let answer = reply else { return }
        followedVersion = answer.version
        // Those of messages cleared since it was asked are not told of again.
        let left = clearings.left(answer.value)
        if left != followed { followed = left }
    }

    /// A followed topic taken from the list: its channel, the topic open at the side.
    func open(followed topic: FollowedTopic) {
        selected = topic.room
        openTopic = topic.n
    }

    /// The page of the topics the user follows, in place of a channel (user #833: 左边栏 Topics 入口, as Slack's
    /// Threads): each with its last replies, answered there.
    var topicsPage = false {
        didSet { if topicsPage, !oldValue { Task { await loadFollowed() } } }
    }
    /// The channel's topics listed at the side (user #833: 群顶部「话题」按钮); a topic opened from it stands over it.
    var topicList = false

    /// A reply in a followed topic, from the Topics page: true when it went.
    func reply(in topic: FollowedTopic, _ text: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !demo else { return false }
        let at = at(topic.room)
        do {
            try await client().say(text, topic: topic.n, in: topic.room)
            guard still(at) else { return true }
            problem = nil
            followedVersion = nil
            await loadFollowed()
            if selected == topic.room { await load() }
            return true
        } catch {
            if still(at) { problem = Self.say(error) }
            return false
        }
    }

    /// The topic a message's talk is in (user #773: 回复 A 和 B 各开一个话题不对): its own when it has one, the one it
    /// is in, else the one of the message it answers — up the answers to the first, as far as the page has them.
    func topicFor(_ seq: Int) -> Int {
        guard let room else { return seq }
        return room.threadRoot(of: seq)
    }

    // the task drawer (2026-11-24, user #191: 任务栏收进抽屉)
    /// The drawer of the room's tasks is out.
    var drawer = false
    /// The last message the user has seen in each task's view, and below which all counted as seen when the room
    /// was opened: a task's count is what came for it since (Discord's channel counts).
    @ObservationIgnored private var taskSeen: [Int: Int] = [:]
    @ObservationIgnored private var taskBase: Int?

    /// What the user has not seen of one task.
    func unseen(task n: Int) -> Int {
        guard let room else { return 0 }
        let from = max(taskSeen[n] ?? 0, taskBase ?? room.room.readSeq)
        return room.messages.reduce(0) { $0 + ($1.task == n && $1.seq > from && $1.from != Room.you ? 1 : 0) }
    }

    /// The view shown now is seen: one task's, or all of them.
    private func seen(_ room: Room) {
        if taskBase == nil { taskBase = room.room.readSeq }
        let last = room.messages.last?.seq ?? 0
        if let taskFilter { taskSeen[taskFilter] = last } else { for t in room.tasks { taskSeen[t.n] = last } }
    }

    // searching (⌕)
    var searching = false { didSet { if searching { only = nil; selection = nil } } }
    var query = ""
    private(set) var found: [RoomMessage] = []
    private(set) var finding = false
    /// A result opened that the timeline has not loaded (an older one): shown whole in the results.
    var opened: Int?

    /// The design preview: what a search found and what waits on the user, as they are, the service never asked.
    func show(demoFound: [RoomMessage], attention items: [RoomAttention]) { found = demoFound; attention = items }
    /// The design preview's followed topics.
    func show(demoFollowed items: [FollowedTopic]) { followed = items }

    /// The search narrowed (user #554): one member's words, a time, the answers to one message.
    var searchFrom: String? { didSet { if searching { Task { await runSearch() } } } }
    var searchSpan: RoomSpan = .any { didSet { if searching { Task { await runSearch() } } } }
    var searchReplies: Int? { didSet { if searching { Task { await runSearch() } } } }
    /// Anything to search by: words, a member, a time or a message's answers.
    var searchAsks: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || searchFrom != nil || searchSpan != .any || searchReplies != nil || (opened != nil && found.count == 1 && found[0].seq == opened) }

    func closeSearch() { searching = false; query = ""; found = []; opened = nil; searchFrom = nil; searchSpan = .any; searchReplies = nil }

    /// The search opened on what answers one message (its `N 条回复` clicked).
    func showReplies(_ seq: Int) { query = ""; searchFrom = nil; searchSpan = .any; searchReplies = seq; searching = true; Task { await runSearch() } }

    func runSearch() async {
        guard !demo, let id = selected else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard searchAsks else { found = []; return }
        let asked = (q, searchFrom, searchSpan, searchReplies)
        let at = at(id), names = naming
        finding = true
        defer { finding = false }
        do {
            let (since, until) = searchSpan.range(now: Date())
            var answer = try await client().searchRoom(id, query: q, task: taskFilter, from: searchFrom, since: since, until: until, replies: searchReplies, limit: 200)
            // A service before 1.5.8 (another node's, often) knows no `replies` and answers with the room's whole talk
            // (user #661: 点了之后出来的是全部的消息记录): only what answers the message is kept.
            // So with whose words and when.
            if let n = searchReplies { answer = answer.filter { $0.replyTo == n } }
            if let from = searchFrom { answer = answer.filter { $0.from == from } }
            if let since { answer = answer.filter { Double($0.at) >= since.timeIntervalSince1970 * 1000 } }
            if let until { answer = answer.filter { Double($0.at) <= until.timeIntervalSince1970 * 1000 } }
            let gone = clearings.upTo(id)
            answer = answer.filter { !RoomClear.gone($0.seq, gone) }
            if still(at), selected == id, naming == names, asked == (query.trimmingCharacters(in: .whitespacesAndNewlines), searchFrom, searchSpan, searchReplies) { found = answer; heard(answer) }
        } catch { if still(at), selected == id { problem = Self.say(error) } }
    }

    /// The heights of the timeline's rows as measured (RoomTable), kept while the page lives: a room opened again
    /// lays out nothing it laid out before.
    @ObservationIgnored let lineHeights = RoomLineHeights()
    /// The long messages opened whole, by room and number (kept here: the table's rows are reused).
    var openedMessages: Set<String> = []

    /// The picture viewer (user #554: 群内图片能不能改成按前后按钮可翻页的): the room's pictures in the order they
    /// were sent, and the one on screen.
    var viewing: RoomPictureSet?

    /// A picture clicked: the viewer, on it, with every picture of the loaded room to page through — in the topic's panel,
    /// the topic's (user #4196: the room's page does not hold what was said in it).
    func view(picture path: String, inTopic: Bool = false) {
        guard let room else { return }
        var all = RoomTextFiles.pictures(shownBy: inTopic ? topicThread : room.messages, in: room)
            .map { RoomPictureSet.Item(path: $0.path, from: $0.message.from, at: $0.message.date, seq: $0.message.seq) }
        if !all.contains(where: { $0.path == path }) { all.append(.init(path: path, from: "", at: Date(), seq: 0)) }
        viewing = RoomPictureSet(items: all, index: all.firstIndex { $0.path == path } ?? 0)
    }

    /// A message to bring into view and light for a moment (a quote, a search result, an item of 等你处理).
    var jump: Int?

    /// Go to a message: in the timeline when it is loaded (the task narrowing let go when it hides it), else opened
    /// in the results.
    /// A message of the topic open at the side gone to (`#n` clicked, lead #1582): brought into sight there and lit.
    var topicLit: Int?

    /// `#n` in a message's words clicked (user 21:14, lead #1582): the timeline's brought into sight; one said in a
    /// topic, that topic opened at it; one the room has not loaded, asked for — in a topic, opened there; an older one of
    /// the talk, whole in the search (the timeline holds the last page alone).
    func goTo(number n: Int) {
        numberGoes += 1
        guard let room, let id = selected else { return }
        let gone = "#\(n) 不在这个群里，或已经删除。"
        if let m = room.messages.first(where: { $0.seq == n }), m.topic == nil || m.alsoRoom {
            if m.deleted { problem = gone } else { go(to: n) }
            return
        }
        // One deleted in the open topic is not lit (review #1616).
        if openTopic != nil, let m = topicThread.first(where: { $0.seq == n }) {
            if m.deleted { problem = gone } else { topicLit = n }
            return
        }
        guard !demo else { return }
        // What the click was made on (review #1611): an answer come after anything of it changed — another `#n`
        // clicked, another node, room or topic, the reply's draft or files touched, a search begun — is let go, found
        // or not, and the page stays as the user has it.
        let go = numberGoes, node = nodeId, round = resets, topic = openTopic, opening = topicOpenings
        let edits = topicEdits, wasSearching = searching, words = query, wasOpened = opened, entered = roomOpenings, names = naming
        let ask = self.client()
        func still() -> Bool {
            go == numberGoes && naming == names && selected == id && roomOpenings == entered && nodeId == node && resets == round && openTopic == topic
                && topicOpenings == opening && topicEdits == edits && searching == wasSearching && query == words
                && opened == wasOpened
        }
        Task {
            do {
                let found = try await ask.roomMessage(n, in: id)
                guard still() else { return }
                if let m = found { heard([m]) }
                guard let m = found, !m.deleted, !RoomClear.gone(n, clearings.upTo(id)) else { problem = gone; return }
                if let at = m.topic {
                    // Lit once the topic's load has it, not deleted, and is still the one open (`loadTopic`).
                    if openTopic == at {
                        litWanted = (n, go, at)
                        await loadTopic()
                    } else {
                        openTopic = at
                        litWanted = (n, go, at)
                    }
                } else {
                    searching = true
                    self.found = [m]
                    opened = n
                }
            } catch { if still() { problem = Self.say(error) } }
        }
    }
    /// Counts the `#n` clicked: only the last one's answer is acted on (review #1611).
    @ObservationIgnored private var numberGoes = 0

    func go(to seq: Int) {
        guard let room else { return }
        guard let message = room.messages.first(where: { $0.seq == seq }) else { opened = seq; return }
        if let taskFilter, message.task != taskFilter { self.taskFilter = nil }
        searching = false
        only = nil
        jump = seq
    }

    // MARK: the room's replacement words (docs/model-gate-v0.md; user #343: in each room, only while the switch is on)

    /// The global switch of Settings › Redaction of the node the rooms are on: off, a room has no words to set. Another
    /// node's rooms too, through it (2026-11-28, user #89-#91); a node too old for that answers nothing, and its rooms
    /// have no `Words…`.
    private(set) var redactOn = false
    private(set) var roomWords: [RedactWord]?
    var wordsSaid: String?
    @ObservationIgnored private var redactLooked = Date.distantPast
    /// The node `redactOn` was looked up on: another one is looked up at once.
    @ObservationIgnored private var redactNode: String??

    func lookRedact() async {
        guard !demo else { redactOn = demo; return }
        if redactNode != .some(nodeId) { redactNode = .some(nodeId); redactOn = false; redactLooked = .distantPast }
        guard Date().timeIntervalSince(redactLooked) > 10 else { return }
        redactLooked = Date()
        let node = nodeId
        let on = (try? await client().redaction().settings.enabled) ?? false
        if node == nodeId { redactOn = on }
    }

    func loadRoomWords() {
        guard let id = selected else { return }
        Task {
            do { roomWords = try await client().roomRedactWords(id) }
            catch { roomWords = []; wordsSaid = wordsProblem(error) }
        }
    }

    /// What is said of a room's words that could not be had or set: on another node, that it is too old first.
    private func wordsProblem(_ error: Error) -> String {
        if nodeId != nil, let tooOld = RedactionRemote.problem(error) { return tooOld }
        return (error as? CommandError)?.message ?? (error as? DaemonError)?.reason ?? error.localizedDescription
    }

    func addRoomWord(_ value: String, replace: String, regex: Bool = false) async -> Bool {
        guard let id = selected else { return false }
        do {
            let (_, warning) = try await client().addRedactWord(value.trimmingCharacters(in: .whitespaces), replace: replace.trimmingCharacters(in: .whitespaces), regex: regex, room: id)
            wordsSaid = warning
            roomWords = try await client().roomRedactWords(id)
            return true
        } catch {
            wordsSaid = wordsProblem(error)
            return false
        }
    }

    func removeRoomWord(_ w: RedactWord) {
        guard let id = selected else { return }
        Task {
            do { try await client().removeRedactWord(w.id, room: id); roomWords = try await client().roomRedactWords(id) }
            catch { wordsSaid = wordsProblem(error) }
        }
    }

    func show(demoWords: [RedactWord], said: String?) { roomWords = demoWords; wordsSaid = said }

    // avatars (2026-11-24, user #203)
    /// The member whose avatar the sheet chooses.
    private(set) var avatarSeat: String?
    private(set) var avatarLibrary: RoomAvatarLibrary?

    func chooseAvatar(_ handle: String) {
        avatarSeat = handle
        card = nil
        open(.avatar)
        if avatarLibrary == nil, !demo { Task { avatarLibrary = try? await client().avatarLibrary() } }
    }

    /// The name the user goes by in every room (user #591); blank: "You" again.
    func setYourName(_ name: String) {
        guard let id = selected else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        act { try await $0.renameSeat(Room.you, to: clean.isEmpty ? " " : clean, in: id) }
    }

    /// The design preview: the library as it is.
    func show(demoLibrary: RoomAvatarLibrary) { avatarLibrary = demoLibrary }

    func setAvatar(_ change: [String: Any]) {
        guard let id = selected, let handle = avatarSeat, let body = try? JSONSerialization.data(withJSONObject: change) else { return }
        Task {
            do { try await client().setAvatar(body, seat: handle, in: id); roomVersion = nil; await load() }
            catch { problem = Self.say(error) }
        }
    }

    // 等你处理 (2026-11-24, user #191: 顶部单独一个入口)
    private(set) var attention: [RoomAttention] = []
    var attentionShown = false
    var attentionCount: Int { rooms.reduce(0) { $0 + $1.attention } }

    func loadAttention() async {
        // Before the page's own task (the preview crashed there): asked again when the rooms read say something waits.
        guard !demo, hasClient else { return }
        let ask = asks.ask()
        if let items = try? await client().roomAttention(), asks.take(ask, for: "attention") { attention = clearings.left(items) }
    }

    /// An item of 等你处理 taken: its room, then its task, its message, or its member's card.
    func open(attention item: RoomAttention) {
        attentionShown = false
        selected = item.room
        Task {
            await load()
            switch item.kind {
            case .blocked: if let n = item.task, let topic = room?.tasks.first(where: { $0.n == n })?.topic { openTopic = topic }
            case .question: if let seq = item.seq { go(to: seq) }
            case .trust, .asks, .permission: card = item.handle
            default: break
            }
        }
    }
    /// Files the next message comes with, by their paths on this Mac (§3 附件).
    private(set) var files: [String] = [] { didSet { if files != oldValue { edited() } } }
    private(set) var focusRequests = 0
    private(set) var sending = false
    /// Counts the messages sent (and the nodes taken up): only the latest one's answer lets `sending` go (review #1325).
    @ObservationIgnored private var sends = 0
    /// The message on its way, drawn rising at the timeline's end until the room read back has it (user #543), and
    /// the last seq there was when it was sent.
    private(set) var outgoing: (row: RoomRow, after: Int, room: String, node: String?)?
    /// The user's message just read back while its outgoing row had not finished rising (a service that answers at
    /// once): it rises in its place (user #672: 发消息也没有动画). Cleared once it has.
    private(set) var risen: Int?
    /// The outgoing message while the room does not have it yet.
    var outgoingRow: RoomRow? {
        // Only in the room it was sent from, on its node (review #1305).
        guard let outgoing, outgoing.room == selected, outgoing.node == nodeId else { return nil }
        let there = room?.messages.contains { $0.seq > outgoing.after && $0.from == Room.you && $0.text == outgoing.row.message.text } ?? false
        return there ? nil : outgoing.row
    }
    /// The members answering now (user #543): seated here, their session working, not stuck retrying or failed.
    var typing: [RoomSeat] {
        guard let room, !room.room.paused else { return [] }
        return room.seats.filter { !$0.isUser && $0.here && $0.state == .busy && !$0.elsewhere && $0.retrying == nil && $0.failed == nil && !$0.compacting }
    }
    /// The names offered for the `@…` being typed, and the one the keys are on.
    private(set) var names = RoomNameOffer()
    var offered: [String] { names.names }
    var offeredIndex: Int { names.index }

    // what floats
    /// The file shown in a preview (Quick Look) now.
    /// Its copy's folder is let go when the preview closes (review #1153).
    var previewing: URL? { didSet { if previewing == nil { shownCopy = nil; previewRound += 1 } } }
    /// A Markdown file a message came with, shown as it reads (user #1764) rather than in Quick Look: read from
    /// `local` (this Mac's file, or the copy fetched); its links by place lead from `path`, where it is on its node.
    var markdownShown: RoomMarkdown? { didSet { if markdownShown == nil { shownCopy = nil; previewRound += 1 } } }
    struct RoomMarkdown: Identifiable, Equatable {
        let id = UUID()
        let name: String
        let local: URL
        let path: String
        /// The node and room it was opened in: its links lead from there, nowhere else (review #1799).
        let node: String?
        let room: String?
        /// Read already (another node's, its start asked with `Range`): not read from `local`.
        var read: MarkdownFile.Read? = nil
    }
    /// Counts the previews asked for, and their closings: only the latest one asked, not closed meanwhile, is shown.
    @ObservationIgnored private var previewRound = 0
    /// The folder of the copy shown, held from before it is fetched until the preview closes or another is shown (review #1140).
    @ObservationIgnored private var shownCopy: MacCopyClaim?
    var card: String?
    var sheet: Sheet?
    /// Which models admins may use under which profile, read when its sheet opens.
    var adminModels: RoomModels? { admin.list }
    /// Read and changed on the node shown only (review #2538: another node's late answer was shown, and changed).
    let admin = RoomModelsHolder()
    /// What is in the room's shared folder, read when its sheet opens; nil: not read yet.
    private(set) var shared: RoomFiles?
    /// The sessions running on the node, for a sheet's list.
    private(set) var terminals: [TerminalInfo] = []
    var deleting = false { didSet { if deleting != oldValue { deleting ? measureDissolving() : (dissolvingFolder = nil) } } }
    /// While the dissolve question is up: what the shared folder holds, said in it when it is not empty (storage-cleanup
    /// brief §4).
    private(set) var dissolvingFolder: String?

    private func measureDissolving() {
        dissolvingFolder = nil
        guard let id = selected else { return }
        Task {
            var said: String?
            if let report = try? await client().storage(), let room = report.rooms.first(where: { $0.id == id }) {
                said = StorageWords.dissolveFolder(bytes: room.bytes, files: room.files)
            } else if let files = try? await client().roomFiles(id) {
                said = StorageWords.dissolveFolder(bytes: files.files.reduce(0) { $0 + $1.size }, files: files.files.count)
            }
            guard deleting, selected == id else { return }
            dissolvingFolder = said
        }
    }
    /// The room whose messages are asked about (`Clear Messages…`). Sent, if at all, to the node it was asked on, while
    /// that room is shown and cleared no further than it was (`upTo`): cleared elsewhere meanwhile, what is there now was said since (review #4639).
    struct Clearing { let at: RoomAt; let name: String; let upTo: Int?; let api: DaemonClient }
    var clearing: Clearing?
    func askClear(_ room: Room.Head) { clearing = Clearing(at: at(room.id), name: room.name, upTo: clearings.upTo(room.id), api: client()) }

    private func at(_ id: String) -> RoomAt { RoomAt(node: nodeId, round: resets, room: id) }
    /// The node is the one it was then, not left since. Whether the room is on screen is asked apart.
    private func still(_ at: RoomAt) -> Bool { at.node == nodeId && at.round == resets }
    /// How far each room of this node was cleared, here or on another device.
    @ObservationIgnored private var clearings = RoomClearings()

    /// A room being carried to another node, or brought here (user #328), and what came of it: said in a band over
    /// the timeline until the user closes it. `busy`: still on its way.
    private(set) var carrying: (text: String, busy: Bool)?

    @ObservationIgnored private var listVersion: String?
    @ObservationIgnored private var roomVersion: String?

    /// Words, or files alone: a picture says enough.
    var canSend: Bool { !sending && uploading == 0 && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !files.isEmpty) && room != nil }
    var summary: RoomSummary? { rooms.first { $0.id == selected } }

    // MARK: reading

    /// The node changed: nothing of the one before stays.
    func reset() {
        kept = [:]
        you.forget()
        asks.forget()
        resets += 1
        peersFetchGen += 1
        peers = []
        loadingPeers = false
        admin.clear()
        // A message or reply on its way belongs to the node left: what is sent here is not held up by it, nor drawn.
        sends += 1
        topicSends += 1
        sending = false
        topicSending = false
        outgoing = nil
        risen = nil
        followed = []
        followedVersion = nil
        attention = []
        rooms = []
        pictures = [:]
        asked = []
        loaded = false
        listVersion = nil
        selected = nil
        error = nil
        problem = nil
        models = [:]
        efforts = [:]
        profileModels = [:]
        remoteSeatGen += 1
        remoteSeatModels = [:]
        remoteSeatProfiles = [:]
        seatChanging = []
        draft = ""
        drafts = [:]
        sheet = nil
        // A Markdown file shown is the node left's (review #1799).
        markdownShown = nil
        clearing = nil
        clearings = RoomClearings()
        roomSure = false
        deletedHeard = []
        naming += 1
        deletingMessage = nil
        filesBack = nil
        only = nil
        selection = nil
        mainHistory = RoomMainHistory()
        loadingOlder = false
        olderFailed = nil
        numbersThere = nil
        working.forget()
        viewing = nil
    }

    func show(demo list: [RoomSummary], room: Room) {
        demo = true
        rooms = list
        loaded = true
        selected = room.room.id
        self.room = room
        you.read(room, fresh: true)
        rows = RoomRow.rows(room, task: taskFilter, byLatestReply: byLatestReply)
        seen(room)
    }

    #if DEBUG
    /// The design preview's stage: the room on screen with these on its stage, the one shown chosen.
    func show(demoStage items: [StageItem], selected: String?) {
        guard let room else { return }
        self.room = Room(room: room.room, seats: room.seats, messages: room.messages, receipts: room.receipts, notes: room.notes, stage: items)
        stageSelected = selected
        stageShown = true
    }
    #endif

    /// The list alone: the rail's mark while another page is shown.
    func loadList() async {
        guard !demo else { return }
        let ask = asks.ask()
        do {
            let answer = try await client().rooms(version: listVersion)
            guard asks.take(ask, for: "") else { return }
            if let answer {
                listVersion = answer.version
                let left = clearings.left(answer.value)
                if left != rooms { rooms = left }
                for room in answer.value { cleared(room.clearedSeq, in: room.id) }
            }
            await loadFollowed()
            guard asks.current(ask, for: "") else { return }
            loaded = true
            if error != nil { error = nil }
            if let pinned {
                if selected != pinned { selected = pinned }
            } else if selected == nil || !rooms.contains(where: { $0.id == selected }) {
                let kept = UserDefaults.standard.string(forKey: "roomsSelected")
                selected = rooms.first { $0.id == kept }?.id ?? rooms.first?.id
            }
        } catch {
            guard asks.current(ask, for: "") else { return }
            self.error = Self.say(error)
        }
    }

    /// Which names stand for which members, counted (lead #4780): what was drawn, asked or read under an earlier count
    /// is not acted on — a menu held open, a button's click still on its way.
    private(set) var naming = 0
    /// What is done to a member by its name, if the name is still whose it was when `mark` was drawn.
    func named(_ mark: Int, _ act: () -> Void) { if mark == naming { act() } }
    /// A name in a row clicked: its member's card, of who has it as the row is drawn.
    func opensCard(you: Bool = true) -> (String) -> Void {
        let mark = naming
        return { [weak self] handle in
            guard let self else { return }
            named(mark) { if handle != Room.you { self.card = handle } else if you { self.chooseAvatar(handle) } }
        }
    }
    func opensOnly() -> (String) -> Void {
        let mark = naming
        return { [weak self] handle in guard let self else { return }; named(mark) { self.showOnly(handle) } }
    }

    /// What a row does to its message, if what it was drawn in is still shown: the room (a number is another's message in
    /// the next), its names, and the talk or that member's messages alone (review #4816).
    func ofRow(_ act: @escaping (RoomMessage) -> Void) -> (RoomMessage) -> Void {
        let mark = naming, view = onlyOpenings, wasSearching = searching
        // Read, that the rows are drawn anew as it changes: the count is not watched.
        _ = only?.handle
        return { [weak self] message in
            guard let self, naming == mark, onlyOpenings == view, searching == wasSearching else { return }
            act(message)
        }
    }

    /// The room's names changed hands. Its own page comes with them; what was read apart from it is read again, and what
    /// was opened or chosen by a name is let go.
    private func namesChanged(in now: Room) {
        naming += 1
        let chosen = selection != nil
        if let only {
            leaveOnly(only.isThere(in: now) ? "群里有成员改了名字或换了人，请重新打开" : "@\(only.handle) 已经不是刚才那位成员，请重新打开")
        } else if chosen { problem = "群里有成员改了名字或换了人，请重新选" } else if let filesBack {
            if filesBack.member == nil, let was = filesBack.seat, let seat = now.seat(filesBack.handle),
               seat.isSameSitting(as: was), seat.rewound?.at == was.rewound?.at, seat.member != nil {
                problem = Self.upgraded
            } else {
                problem = Self.renamed
            }
        }
        card = nil
        filesBack = nil
        selection = nil
        deletingMessage = nil
        // Asked for again with the room (`loadRoom`); a page of it on its way is not taken then.
        topicThread = []
        if searching {
            found = []
            if searchFrom != nil { searchFrom = nil } else { Task { await runSearch() } }
        }
    }

    /// The list and the room on screen; what the user had not seen of it is seen now.
    func load() async {
        guard !demo else { return }
        await lookRedact()
        await loadList()
        if attentionCount > 0 || !attention.isEmpty { await loadAttention() }
        await loadRoom()
    }

    /// The channel chosen, alone: what changed in it since it was last answered.
    func loadRoom() async { _ = await readRoom() }

    /// True: this very ask was answered, its answer taken, and the room is still shown. `roomSure` does not say that: an
    /// ask from before may have set it (review #4864).
    private func readRoom() async -> Bool {
        guard !demo, let id = selected else { return false }
        // An answer from a node left meanwhile (even one come back to) is not kept, shown, nor said (review #1197).
        let ask = asks.ask(), opening = roomOpenings
        do {
            let answer = try await client().room(id, version: roomVersion)
            // "Nothing new" answers too: an earlier ask's answer is no newer than what it says is current.
            guard asks.take(ask, for: id) else { return false }
            if let answer {
                // One read before a clearing the list has told of since: the messages gone are not shown again.
                // Who has which name it says all the same: what was opened or chosen by the old ones goes, and the room
                // is not known until its next answer (review #4837).
                if let upTo = clearings.upTo(id), (answer.value.room.clearedSeq ?? -1) < upTo {
                    if id == selected, let room, room.room.id == id, room.isRenamed(in: answer.value) {
                        namesChanged(in: answer.value)
                        roomSure = false
                        roomVersion = nil
                    }
                    return false
                }
                cleared(answer.value.room.clearedSeq, in: id)
                kept[id] = (answer.value, answer.version)
                guard id == selected else { return false }
                roomVersion = answer.version
                let renamed = room.map { $0.room.id == id && $0.isRenamed(in: answer.value) } ?? false
                if renamed { namesChanged(in: answer.value) }
                let merged = mainHistory.merge(fresh: answer.value, previous: room)
                room = merged
                you.read(merged, fresh: true)
                rows = RoomRow.rows(merged, task: taskFilter, byLatestReply: byLatestReply)
                seen(merged)
                heard(answer.value.messages)
                if let went = only?.apply(roomMessages: answer.value.messages), !went.isEmpty {
                    deletedHeard.formUnion(went)
                    selection?.leave { went.contains($0) }
                    if selection?.count == 0 { selection = nil }
                }
                if selection?.follow(merged) == false { selection = nil }
                typed()
                // The topic open at the side, read again when something was said in it.
                // Its answers said in the room are in it too (user #724), a chain of them as well (user #1493).
                if let n = openTopic {
                    let roots = answer.value.answerRoots()
                    // Opened from one answering the chain's first, what is said at the first is its too (lead #1681).
                    let heads: Set<Int> = [n, topicHead ?? n]
                    let topicLast = heads.compactMap { answer.value.topics[$0]?.last?.seq }.max() ?? n
                    let said = answer.value.messages.last { roots[$0.seq].map(heads.contains) == true }?.seq ?? n
                    let now = max(topicLast, said), before = topicSaid
                    topicSaid = now
                    let (owned, moved) = RoomThread.owned(answer.value, heads: heads, before: topicOwned)
                    topicOwned = owned
                    // A page a `#n` was shown on: read again as it is, when something was said (review #1760) — a
                    // short one shows it; only a read moved, nothing. A status given or taken away: read again too.
                    if let at = topicAt { if now != before || moved || renamed { await loadTopic(page: at) } }
                    else if now != topicThread.last?.seq || moved || renamed { await loadTopic() }
                }
            }
            if room?.room.id == id, roomOpenings == opening {
                let first = !roomSure
                roomSure = true
                if only != nil, first || answer != nil { Task { await readOnly() } }
            }
            if let room, room.room.id == id, room.room.lastSeq > room.room.readSeq {
                try? await client().markRead(room.room.lastSeq, in: id)
            }
            return room?.room.id == id && selected == id && roomOpenings == opening
        } catch {
            guard asks.current(ask, for: id) else { return false }
            // A room deleted elsewhere: the list says so next time.
            self.error = Self.say(error)
            if only?.isRead == false, !roomSure { onlyFailed = Self.say(error) }
            return false
        }
    }

    /// The room's messages up to `seq` were cleared, by whichever device: what is held of them here goes, once. What is
    /// being written to the room stays, but for what it answered; a reply in a topic goes with its topic.
    private func cleared(_ seq: Int?, in id: String) {
        guard clearings.take(seq, room: id), let seq else { return }
        let gone = { (n: Int?) in RoomClear.gone(n, seq) }
        if let had = kept[id], (had.room.room.clearedSeq ?? -1) < seq { kept[id] = nil }
        if gone(drafts[id]?.replyTo) { drafts[id]?.replyTo = nil }
        rooms = clearings.left(rooms)
        if clearing?.at.room == id { clearing = nil }
        followed.removeAll { $0.room == id && gone($0.n) }
        followedVersion = nil
        attention.removeAll { $0.room == id && gone($0.seq) }
        openedMessages = openedMessages.filter { key in
            guard key.hasPrefix(id + "#") else { return true }
            return !gone(Int(key.dropFirst(id.count + 1)))
        }
        guard id == selected else { return }
        if let room, (room.room.clearedSeq ?? -1) < seq {
            // Emptied at once; the room's next answer has what was said since, and is asked for whole.
            mainHistory.cleared(upTo: seq)
            olderFailed = nil
            self.room = room.cleared(upTo: seq)
            rows = RoomRow.rows(self.room!, task: taskFilter, byLatestReply: byLatestReply)
            roomVersion = nil
        }
        if gone(replyTo) { unquote() }
        if gone(openTopic) || gone(topicRoot) { openTopic = nil }
        if gone(deletingMessage?.message.seq) { deletingMessage = nil }
        only?.leave { gone($0) }
        if let room = self.room, selection?.follow(room) == false { selection = nil }
        if gone(jump) { jump = nil }
        // A search is over with what it found, one still on its way too (`runSearch` leaves out what is gone).
        if gone(opened) || gone(searchReplies) { closeSearch() } else { found.removeAll { gone($0.seq) } }
        viewing = nil
    }

    /// The quote taken off what is being written, its words left as they are. Not the user's editing: the same draft, on
    /// its way as this happens, is still let go once it has arrived.
    private func unquote() {
        restoringDraft = true
        defer { restoringDraft = false }
        replyTo = nil
    }

    private static func say(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? String(describing: error) }

    // MARK: writing

    /// The box's text and caret as they change.
    func caretMoved(_ text: String, _ at: Int) {
        guard text == draft else { return }
        caret = at
        typed()
    }

    private func typed() {
        names.typed(draft, caret: caret ?? Int.max, in: room)
    }

    /// The keys of the field while the names are offered: true when the list took the key.
    func key(_ key: ComposeKey) -> Bool {
        guard !names.names.isEmpty else {
            if key == .escape, replyTo != nil { replyTo = nil; return true }
            return false
        }
        if let handle = names.key(RoomNameOffer.Key(key)) { take(handle) }
        return true
    }

    func take(_ handle: String) {
        switch RoomNameOffer.taking(handle, in: draft, caret: caret) {
        case .replace(let range, let text): replace = ReplaceRequest(range: range, text: text)
        case .whole(let text): draft = text
        }
        names.close()
        focusRequests += 1
    }

    /// The topic's reply box as it is typed in (user #2520): the names after an `@` there, as in the room's box.
    func topicCaretMoved(_ text: String, _ at: Int) {
        guard text == topicDraft else { return }
        topicCaret = at
        topicNames.typed(topicDraft, caret: at, in: room)
    }

    func topicKey(_ key: ComposeKey) -> Bool {
        guard !topicNames.names.isEmpty else { return false }
        if let handle = topicNames.key(RoomNameOffer.Key(key)) { takeInTopic(handle) }
        return true
    }

    func takeInTopic(_ handle: String) {
        switch RoomNameOffer.taking(handle, in: topicDraft, caret: topicCaret) {
        case .replace(let range, let text): topicReplace = ReplaceRequest(range: range, text: text)
        case .whole(let text): topicDraft = text
        }
        topicNames.close()
        topicFocusRequests += 1
    }

    func mention(_ handle: String) {
        let lead = draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " "
        draft += "\(lead)@\(handle) "
        card = nil
        focusRequests += 1
    }

    func reply(to seq: Int) {
        replyTo = seq
        focusRequests += 1
    }

    /// Where files attached go: the room's box, or the open topic's.
    enum AttachTo { case room, topic }

    /// Home directory root used when classifying macOS app-sandbox paths (overridable in unit tests, `#5620`).
    @ObservationIgnored var sandboxHome: String = NSHomeDirectory()

    /// Files dropped on the box or picked: added once each, ten at most (the service's limit).
    /// Local app-sandbox container files (e.g. WeChat) are read immediately while drag permissions are active and
    /// uploaded into the room's shared folder so child agents can read them without TCC `EPERM` (`#5620`).
    func attach(urls: [URL], to target: AttachTo = .room) {
        attach(urls: urls, to: target, fallbackImage: nil)
    }

    private func attach(urls: [URL], to target: AttachTo, fallbackImage: (() -> DispatchUploadFile?)?) {
        guard onThisMac else { upload(urls: urls, to: target, fallbackImage: fallbackImage); return }
        let fileURLs = urls.filter(\.isFileURL)
        var directPaths: [String] = []
        var unreadableNames: [String] = []
        var uploadedSandbox = 0
        let maxRoomBytes = 25 * 1024 * 1024

        for url in fileURLs {
            let path = url.standardizedFileURL.path
            if AppContainerPath.needsLocalCopy(path, home: sandboxHome) {
                switch SandboxFileReader.readImmediately(url, maxBytes: maxRoomBytes) {
                case .directory:
                    directPaths.append(path)
                case .tooLarge(let name):
                    problem = "\(name) 太大（最多 25 MB）"
                case .data(let data, _, let name):
                    uploadedSandbox += 1
                    upload(data, name: name, to: target)
                case .unreadable(let name):
                    unreadableNames.append(name)
                }
            } else {
                directPaths.append(path)
            }
        }

        if !directPaths.isEmpty {
            attach(paths: directPaths, to: target)
        }
        if !unreadableNames.isEmpty {
            if uploadedSandbox == 0, let image = fallbackImage?() {
                upload(image.data, name: image.name, to: target)
            } else {
                problem = "读不了 \(unreadableNames.joined(separator: "、"))"
            }
        }
    }

    /// A room on another node: what is attached is put into its shared folder first, and comes along from there.
    private func upload(urls: [URL], to target: AttachTo, fallbackImage: (() -> DispatchUploadFile?)? = nil) {
        let maxRoomBytes = 25 * 1024 * 1024
        var skippedDirectory = false
        var unreadableSandbox: [String] = []
        var uploaded = 0
        for url in urls where url.isFileURL {
            switch SandboxFileReader.readImmediately(url, maxBytes: maxRoomBytes) {
            case .directory:
                skippedDirectory = true
            case .tooLarge(let name):
                problem = "\(name) 太大（最多 25 MB）"
            case .data(let data, _, let name):
                uploaded += 1
                upload(data, name: name, to: target)
            case .unreadable(let name):
                if AppContainerPath.needsLocalCopy(url.standardizedFileURL.path, home: sandboxHome) {
                    unreadableSandbox.append(name)
                } else {
                    problem = "读不了 \(name)"
                }
            }
        }
        if skippedDirectory { problem = "文件夹不能发到别的机器上的房间，只能发文件" }
        if !unreadableSandbox.isEmpty {
            if uploaded == 0, let image = fallbackImage?() {
                upload(image.data, name: image.name, to: target)
            } else {
                problem = "读不了 \(unreadableSandbox.joined(separator: "、"))"
            }
        }
    }

    private func upload(_ data: Data, name: String, to target: AttachTo) {
        guard let id = selected else { return }
        guard data.count <= 25 * 1024 * 1024 else { problem = "\(name) 太大（最多 25 MB）"; return }
        // The reply it goes with: another topic opened meanwhile, or this one opened again, does not get it (#1080, #1109).
        let opening = topicOpenings
        uploading += 1
        Task {
            do {
                let path = try await client().putRoomFile(data, name: name, in: id)
                // Its picture from what was sent, not fetched back, nor a file of this Mac at the same path (review #1063).
                if RoomPictures.isPicture(path), let image = RoomPictures.thumb(data: data) {
                    pictures["\(id)|\(path)"] = image
                    asked.insert("\(id)|\(path)")
                }
                if selected == id, target == .room || topicOpenings == opening { attach(paths: [path], to: target) }
            } catch {
                problem = "\(name) 没传上去：\(Self.say(error))"
            }
            uploading -= 1
        }
    }

    /// Files being put into a room on another node.
    private(set) var uploading = 0

    private func attach(paths: [String], to target: AttachTo) {
        if target == .topic {
            for path in paths where !topicFiles.contains(path) && topicFiles.count < 10 { topicFiles.append(path) }
            return
        }
        var put: [String] = []
        for path in paths where !files.contains(path) && files.count < 10 {
            files.append(path)
            put.append(attachTokens.add(path))
        }
        if put.isEmpty { focusRequests += 1; return }
        let lead = draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " "
        insert = InsertRequest(text: lead + put.joined(separator: " ") + " ")
    }

    /// A file taken off with its `×`: its token goes from the box too.
    func detach(_ path: String) {
        files.removeAll { $0 == path }
        if let token = attachTokens.forget(path) {
            draft = draft.replacingOccurrences(of: token + " ", with: "").replacingOccurrences(of: token, with: "")
        }
    }

    /// A token deleted from the box takes its file off.
    private func tokensChanged() {
        if draft.isEmpty && files.isEmpty { attachTokens.clear(); return }
        for path in attachTokens.gone(in: draft) { files.removeAll { $0 == path } }
    }

    /// ⌘V with files or a picture on the clipboard: files come along by their paths (sandboxed app container files are
    /// staged via `putRoomFile`, falling back to clipboard image bytes on `EPERM` for WeChat ⌘C/⌘V); a picture alone is
    /// written into the room's shared folder.
    func pasteFromClipboard(to target: AttachTo = .room) {
        pasteFromClipboard(from: .general, to: target)
    }

    func pasteFromClipboard(from board: NSPasteboard, to target: AttachTo = .room) {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            attach(urls: urls, to: target, fallbackImage: { DispatchModel.pastedImage(board) })
            return
        }
        guard let image = DispatchModel.pastedImage(board) else { return }
        guard onThisMac else { upload(image.data, name: image.name, to: target); return }
        let folder = room?.folder.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory.appendingPathComponent("agentswitch-attach")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var url = folder.appendingPathComponent(image.name)
            var n = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = folder.appendingPathComponent(image.name.replacingOccurrences(of: ".png", with: "-\(n).png"))
                n += 1
            }
            try image.data.write(to: url)
            attach(urls: [url], to: target)
        } catch {
            problem = "图片没能存下来：\(error.localizedDescription)"
        }
    }

    /// A file taken off the topic's reply.
    func detachFromTopic(_ path: String) { topicFiles.removeAll { $0 == path } }

    func pickFiles(to target: AttachTo = .room) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = onThisMac
        panel.canChooseFiles = true
        panel.prompt = "Attach"
        if panel.runModal() == .OK { attach(urls: panel.urls, to: target) }
    }

    /// A file a message came with, in a preview (Quick Look); one that is gone is said so. A Markdown file is shown
    /// as it reads once the service says it may be (review #1800: as the Files column has it — not one of
    /// AgentSwitch's locked places, a file).
    func preview(file path: String) {
        guard onThisMac else { return }
        guard FileManager.default.fileExists(atPath: path) else { problem = "文件不在了：\(path)"; return }
        previewRound += 1  // a fetch still on its way is not shown over it
        shownCopy = nil
        guard MarkdownFile.named(path) else { previewing = URL(fileURLWithPath: path); return }
        let round = previewRound, node = nodeId, room = selected
        let ask = client()
        Task {
            let refusal: String?
            do {
                let entry = try await ask.fileDetails(path: path).entry
                refusal = entry.locked ? "这个文件不能在这里打开" : entry.kind == .file || entry.link?.kind == .file ? nil : "这不是一个普通文件"
            } catch {
                refusal = "读不到这个文件：\(Self.say(error))"
            }
            guard previewRound == round, nodeId == node, selected == room else { return }
            if let refusal { problem = refusal; return }
            markdownShown = RoomMarkdown(name: (path as NSString).lastPathComponent, local: URL(fileURLWithPath: path), path: path, node: node, room: room)
        }
    }

    /// A link in a Markdown file shown to another one beside it (user #1764): shown in its place, fetched first when
    /// it is on another node — on the node and in the room it was opened in, or not at all (review #1799).
    func openMarkdownLink(_ url: URL, from doc: RoomMarkdown) {
        guard doc.node == nodeId, doc.room == selected else { markdownShown = nil; return }
        if onThisMac { preview(file: url.path) } else { fetch(file: url.path, as: .preview) }
    }

    /// Opens a room file on left-click (#5274): Markdown files always open in the built-in Markdown preview on both
    /// local and remote nodes (no Downloads copy or external app launch); other files preview locally or download-and-open remotely.
    func openRoomFile(_ path: String) {
        if MarkdownFile.named(path) || onThisMac {
            if onThisMac { preview(file: path) } else { fetch(file: path, as: .preview) }
        } else {
            fetch(file: path, as: .open)
        }
    }

    /// What a file of a room on another node is fetched for (user #255, #258: 点开就下载; #5505: standalone Download).
    enum Fetch { case open, download, preview, saveAs }

    /// Testable hooks for `.open`/`.download` caching, Downloads target folder, Finder highlight, stack bounce, Save As panel, and opening files (#5248, #5505, #5626).
    @ObservationIgnored var openFileCache: RoomOpenFileCache = .shared
    /// Incremented whenever a remote attachment is cached locally so SwiftUI views and `RoomTable` activate `.onDrag` (#5626, #5630).
    private(set) var cachedFilesStamp = 0
    @ObservationIgnored var openDownloadsFolder: () -> URL = {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
    }
    @ObservationIgnored var openWorkspaceFile: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @ObservationIgnored var revealWorkspaceFile: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    @ObservationIgnored var notifyDownloadFinished: (URL) -> Void = { FilesDownloadProgress.bounce($0) }
    @ObservationIgnored var pickSaveDestination: ((String) -> URL?)?

    private func wantedRoomPath(_ path: String) -> String {
        if let folder = room?.folder, path.hasPrefix(folder + "/") {
            return String(path.dropFirst(folder.count + 1))
        }
        return path
    }

    private func askSaveDestination(name: String) -> URL? {
        if let pick = pickSaveDestination { return pick(name) }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Returns an on-disk URL for a room attachment when available: the local file on this Mac, or the locally
    /// cached download for a remote room (#5626, #5630).
    func cachedLocalURL(for path: String) -> URL? {
        if onThisMac {
            let url = URL(fileURLWithPath: path)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        guard let id = selected else { return nil }
        let key = RoomOpenFileCache.Key(nodeId: nodeId ?? "", roomId: id, path: wantedRoomPath(path))
        return openFileCache.existingURL(for: key)
    }

    /// Non-triggering lookup for a picture already available locally or loaded in memory (#5626).
    func loadedPicture(for path: String) -> NSImage? {
        guard RoomPictures.isPicture(path) else { return nil }
        if onThisMac { return NSImage(contentsOfFile: path) }
        guard let id = selected else { return nil }
        let key = "\(id)|\(path)"
        return largePictures[key] ?? pictures[key]
    }

    /// Whether `path` currently has a local file, cached download, or loaded image ready to drag out (#5626, #5630).
    func canDragFile(_ path: String) -> Bool {
        if onThisMac { return FileManager.default.fileExists(atPath: path) }
        _ = cachedFilesStamp
        if cachedLocalURL(for: path) != nil { return true }
        return loadedPicture(for: path) != nil
    }

    /// Builds an `NSItemProvider` for dragging a room image or file attachment out to Finder or other apps (#5626, #5630).
    /// Prefers a real local/cached file URL; falls back to an already-loaded `NSImage` + `public.png` for remote images.
    func dragProvider(for path: String, fallbackImage: NSImage? = nil) -> NSItemProvider? {
        if let url = cachedLocalURL(for: path) {
            let provider = NSItemProvider(contentsOf: url) ?? NSItemProvider()
            if !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.registerObject(url as NSURL, visibility: .all)
            }
            return provider
        }
        guard RoomPictures.isPicture(path), let image = fallbackImage ?? loadedPicture(for: path) else { return nil }
        let provider = NSItemProvider()
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        provider.suggestedName = stem.isEmpty ? "image" : stem
        if let png = Self.pngData(from: image) {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { completion in
                completion(png, nil)
                return nil
            }
        }
        provider.registerObject(image, visibility: .all)
        return provider
    }

    /// Copies a room picture to the clipboard as PNG + TIFF (#5626).
    @discardableResult
    func copyImage(at path: String, fallback: NSImage? = nil, to board: NSPasteboard = .general) -> Bool {
        let image: NSImage?
        let rawPNG: Data?
        if let url = cachedLocalURL(for: path), let loaded = NSImage(contentsOf: url) {
            image = loaded
            rawPNG = url.pathExtension.lowercased() == "png" ? (try? Data(contentsOf: url)) : nil
        } else {
            image = fallback ?? loadedPicture(for: path)
            rawPNG = nil
        }
        guard let image else {
            problem = onThisMac ? "图片不在了：\(path)" : "图片还没加载完"
            return false
        }
        let item = NSPasteboardItem()
        if let png = rawPNG ?? Self.pngData(from: image) {
            item.setData(png, forType: .png)
        }
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        guard !item.types.isEmpty else {
            problem = "图片没能复制"
            return false
        }
        board.clearContents()
        board.writeObjects([item])
        return true
    }

    /// Saves a copy of a room attachment to a user-chosen location on both local and remote nodes (#5626).
    func saveAs(file path: String) {
        guard onThisMac else {
            fetch(file: path, as: .saveAs)
            return
        }
        let source = URL(fileURLWithPath: path)
        let name = source.lastPathComponent
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            problem = "文件不在了：\(path)"
            return
        }
        guard let destination = askSaveDestination(name: name) else { return }
        if source.resolvingSymlinksInPath().standardizedFileURL == destination.resolvingSymlinksInPath().standardizedFileURL {
            revealWorkspaceFile(destination)
            return
        }
        do {
            if fm.fileExists(atPath: destination.path) {
                let stage = destination.deletingLastPathComponent()
                    .appendingPathComponent(".\(destination.lastPathComponent).agentswitch-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: stage) }
                try fm.copyItem(at: source, to: stage)
                _ = try fm.replaceItemAt(destination, withItemAt: stage)
            } else {
                try fm.copyItem(at: source, to: destination)
            }
            revealWorkspaceFile(destination)
        } catch {
            problem = "\(name) 没能保存：\(error.localizedDescription)"
        }
    }

    private static func pngData(from image: NSImage) -> Data? {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) { return png }
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// A file of a room on another node: fetched from there (the folder's own by its place in it, any other a message
    /// came with by its whole path). `open`: into Downloads and opened in its app; `download`: into Downloads,
    /// quarantined, Downloads stack bounced, and highlighted in Finder without opening; both share `openFileCache` so
    /// repeat clicks reuse the downloaded copy and concurrent clicks do not download twice; `preview`: Quick Look;
    /// `saveAs`: where the user says.
    func fetch(file path: String, as how: Fetch) {
        guard let id = selected else { return }
        let name = (path as NSString).lastPathComponent
        let wanted = wantedRoomPath(path)
        // A Markdown file shown as it reads: its start, as large as is shown, not the whole of it (review #1800).
        if how == .preview, MarkdownFile.named(name) { return fetchMarkdown(wanted, path: path, name: name, in: id) }
        let node = nodeId
        let ask = client()
        if how == .open || how == .download {
            let key = RoomOpenFileCache.Key(nodeId: node ?? "", roomId: id, path: wanted)
            if let cached = openFileCache.existingURL(for: key) {
                if how == .download {
                    revealWorkspaceFile(cached)
                } else {
                    openWorkspaceFile(cached)
                }
                return
            }
            guard openFileCache.begin(key) else { return }
            let downloads = openDownloadsFolder()
            Task {
                defer { openFileCache.finish(key) }
                do {
                    let data = try await ask.roomFile(wanted, in: id)
                    let target = Self.free(downloads.appendingPathComponent(name))
                    try data.write(to: target)
                    try? DispatchQuarantine.mark(target)
                    openFileCache.store(target, for: key)
                    cachedFilesStamp += 1
                    if how == .download {
                        notifyDownloadFinished(target)
                        revealWorkspaceFile(target)
                    } else {
                        openWorkspaceFile(target)
                    }
                } catch {
                    if nodeId == node, selected == id {
                        problem = "\(name) 取不下来：\(Self.say(error))"
                    }
                }
            }
            return
        }
        var target: URL?
        /// A preview's folder, held while it is fetched (Settings › Storage leaves it be).
        var claim: MacCopyClaim?
        switch how {
        case .saveAs:
            guard let url = askSaveDestination(name: name) else { return }
            target = url
        case .open, .download:
            return
        case .preview:
            // Its own folder each time: two windows' previews of one name never meet (review #1163).
            let dir = MacFetchedCopies.roomFolder(id).appendingPathComponent(String(UUID().uuidString.prefix(8)), isDirectory: true)
            claim = MacCopyClaims.shared.claim(dir)
            target = dir.appendingPathComponent(name)
            previewRound += 1
        }
        guard let target else { return }
        let round = previewRound
        Task {
            do {
                let data = try await ask.roomFile(wanted, in: id)
                // A preview for a room left meanwhile (or another node's page), or one asked after it, or the preview closed
                // since: neither written nor shown (review #1174).
                if claim != nil, !(selected == id && nodeId == node && previewRound == round) { return }
                if claim != nil { try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true) }
                try data.write(to: target)
                switch how {
                case .open: openWorkspaceFile(target)
                case .download:
                    try? DispatchQuarantine.mark(target)
                    notifyDownloadFinished(target)
                    revealWorkspaceFile(target)
                case .preview:
                    shownCopy = claim
                    if MarkdownFile.named(name) { markdownShown = RoomMarkdown(name: name, local: target, path: path, node: node, room: id) } else { previewing = target }
                case .saveAs:
                    try? DispatchQuarantine.mark(target)
                    revealWorkspaceFile(target)
                }
            } catch {
                // A stale preview's failure is not told to the room shown now.
                if claim != nil, !(selected == id && nodeId == node && previewRound == round) { return }
                problem = "\(name) 取不下来：\(Self.say(error))"
            }
        }
    }

    /// A Markdown file of a room on another node, shown as it reads: its first `renderLimit` bytes asked for, the
    /// whole size as the service says; a preview asked after it, closed, or another room's or node's page: not shown.
    private func fetchMarkdown(_ wanted: String, path: String, name: String, in id: String) {
        previewRound += 1
        let node = nodeId, round = previewRound
        let ask = client()
        Task {
            do {
                let start = try await ask.roomFileStart(wanted, in: id, limit: Int(MarkdownFile.renderLimit))
                guard selected == id, nodeId == node, previewRound == round else { return }
                shownCopy = nil
                markdownShown = RoomMarkdown(name: name, local: URL(fileURLWithPath: path), path: path, node: node, room: id,
                                             read: MarkdownFile.read(start.data, size: start.size))
            } catch {
                guard selected == id, nodeId == node, previewRound == round else { return }
                problem = "\(name) 取不下来：\(Self.say(error))"
            }
        }
    }

    /// Every rooms page's model (the Chat Room page's, the Dispatch page's): Settings › Storage counts and lets go of
    /// the pictures they fetched from other nodes (storage-cleanup brief §3).
    @ObservationIgnored private static let live = NSHashTable<RoomsModel>.weakObjects()
    @ObservationIgnored private lazy var listed: Void = { Self.live.add(self) }()

    /// The pictures fetched from other nodes' rooms, kept in memory by every rooms page: how many, and about how much
    /// memory they take (four bytes a pixel).
    static var fetchedPictures: (count: Int, bytes: Int64) {
        var count = 0, bytes: Int64 = 0
        for model in live.allObjects {
            for image in Array(model.pictures.values) + Array(model.largePictures.values) {
                count += 1
                let rep = image.representations.first
                bytes += Int64(max(rep?.pixelsWide ?? 0, 0)) * Int64(max(rep?.pixelsHigh ?? 0, 0)) * 4
            }
        }
        return (count, bytes)
    }

    /// Lets them go: fetched again when next shown.
    static func forgetFetchedPictures() {
        for model in live.allObjects {
            model.pictures = [:]
            model.asked = []
            model.largePictures = [:]
            model.askedLarge = []
        }
    }

    /// Pictures in a room on another node, made small once fetched (user #264: 其他节点发送的图片应该也可以看到),
    /// by room and path; a path being fetched or that could not be is in `asked`.
    private(set) var pictures: [String: NSImage] = [:] { didSet { _ = listed } }
    @ObservationIgnored private var asked: Set<String> = []

    /// A picture a message in a room on another node comes with: nil while it is fetched (asked for once).
    func picture(_ path: String) -> NSImage? {
        guard let id = selected, RoomPictures.isPicture(path) else { return nil }
        let key = "\(id)|\(path)"
        if let image = pictures[key] { return image }
        guard !asked.contains(key) else { return nil }
        asked.insert(key)
        let wanted: String
        if let folder = room?.folder, path.hasPrefix(folder + "/") { wanted = String(path.dropFirst(folder.count + 1)) } else { wanted = path }
        Task {
            guard let data = try? await client().roomFile(wanted, in: id), let image = RoomPictures.thumb(data: data) else { return }
            pictures[key] = image
        }
        return nil
    }

    /// A file waiting in the box, small: this Mac's own; in a room on another node, the picture put there (its path
    /// is the other node's).
    func attachedThumb(_ path: String) -> NSImage? {
        onThisMac ? RoomPictures.thumb(path) : picture(path)
    }

    /// A file waiting in the box, clicked: Quick Look on this Mac's own; on another node's, fetched from there first.
    func previewAttached(_ path: String) {
        if onThisMac { preview(file: path) } else { fetch(file: path, as: .preview) }
    }

    /// The pictures opened large from a room on another node, whole (user #686: 在群里打开图片会很糊 — the viewer
    /// showed the 720-pixel thumbnail); by room and path, the last few kept.
    private(set) var largePictures: [String: NSImage] = [:] { didSet { _ = listed } }
    @ObservationIgnored private var askedLarge: Set<String> = []

    /// A picture as the viewer shows it from another node's room: whole once fetched; till then, its thumbnail.
    func largePicture(_ path: String) -> NSImage? {
        guard let id = selected, RoomPictures.isPicture(path) else { return nil }
        let key = "\(id)|\(path)"
        if let image = largePictures[key] { return image }
        if !askedLarge.contains(key) {
            askedLarge.insert(key)
            let wanted: String
            if let folder = room?.folder, path.hasPrefix(folder + "/") { wanted = String(path.dropFirst(folder.count + 1)) } else { wanted = path }
            Task {
                guard let data = try? await client().roomFile(wanted, in: id), let image = RoomPictures.large(data: data) else { askedLarge.remove(key); return }
                if largePictures.count >= 8 { largePictures.removeAll(); askedLarge = [key] }
                largePictures[key] = image
            }
        }
        return picture(path)
    }

    /// `url`, or `name-2.ext`… when it is taken.
    private static func free(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let stem = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension, dir = url.deletingLastPathComponent()
        for n in 2... {
            let next = dir.appendingPathComponent(ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)")
            if !FileManager.default.fileExists(atPath: next.path) { return next }
        }
        return url
    }

    func reveal(_ path: String) {
        guard onThisMac else { return }
        revealWorkspaceFile(URL(fileURLWithPath: path))
    }

    func send() {
        guard canSend, let id = selected else { return }
        let text = draft, reply = replyTo, sent = files, task = draftTask
        // What is said is seen in the talk, not among one member's messages.
        only = nil
        // The names offered go with the press: open, they stand over the timeline, where the message flies from (review #950).
        names.close()
        sending = true
        let after = room?.messages.last?.seq ?? 0, shownAt = Date()
        let node = nodeId, edits = draftEdits, round = resets
        sends += 1
        let tag = sends
        let flying = RoomRow.sending(text, files: sent, replyTo: reply, task: task, after: room?.messages.last)
        outgoing = (flying, after, id, node)
        // The node's client as of the press, not as of whenever the task runs (review #1306).
        let api = client()
        Task {
            // The room it was sent in is still the one shown (review #1299): another's draft is not touched — one
            // left meanwhile has its own kept draft let go instead, when it is still what was sent.
            let here = { self.resets == round && self.nodeId == node && self.selected == id }
            do {
                try await api.say(text, replyTo: reply, files: sent, task: task, in: id)
                // The draft as it was sent, untouched since (review #1305): on screen, or kept for the room left.
                if here() {
                    if draftEdits == edits { draft = ""; files = []; attachTokens.clear(); replyTo = nil }
                    problem = nil
                } else if resets == round, nodeId == node, let kept = drafts[id], kept.edits == edits {
                    drafts[id] = Draft(task: kept.task, edits: kept.edits + 1)
                }
            } catch {
                // What it answered was cleared meanwhile (409): said in the service's words, the draft kept without the
                // quote, sent again only by the user (lead #4590).
                if let reply, let why = RoomClear.refused(answering: reply, error) {
                    if here() {
                        if replyTo == reply { unquote() }
                        problem = why
                    } else if resets == round, nodeId == node, drafts[id]?.replyTo == reply { drafts[id]?.replyTo = nil }
                } else if here() { self.problem = Self.say(error) }
            }
            if sends == tag { sending = false }
            guard resets == round else { return }
            await load()
            if here(), Date().timeIntervalSince(shownAt) < 0.45, let own = room?.messages.last(where: { $0.seq > after && $0.from == Room.you && $0.text == text })?.seq {
                risen = own
                Task { try? await Task.sleep(for: .seconds(1)); if risen == own { risen = nil } }
            }
            // Its own rising row only: a later message's stays.
            if outgoing?.row.message.at == flying.message.at, outgoing?.room == id { outgoing = nil }
        }
    }

    // MARK: what the user does to a room

    /// 戳一下: what waits for the members is given now; who could not be reached is said as the problem.
    func poke(_ handles: [String]) {
        guard let id = selected else { return }
        act { client in
            var missed: [(handle: String, why: String)] = []
            for h in handles { missed += try await client.poke(room: id, handle: h) }
            if !missed.isEmpty { throw RoomsModel.Missed(text: missed.map { "@\($0.handle)：\($0.why)" }.joined(separator: "；")) }
        }
    }

    /// The message the user asked to delete, while its confirmation is open: of the room and node it was asked in.
    struct DeletingMessage { let at: RoomAt; let message: RoomMessage; let api: DaemonClient; let naming: Int }
    var deletingMessage: DeletingMessage?
    func askDelete(_ message: RoomMessage) { if let id = selected, !isGone(message.seq) { deletingMessage = DeletingMessage(at: at(id), message: message, api: client(), naming: naming) } }

    /// 删除消息 (user #278); `tell`: those who had it already are told to leave it aside.
    func delete(_ asked: DeletingMessage, tell: Bool) {
        deletingMessage = nil
        guard selected == asked.at.room, asked.naming == naming else { return }
        once(asked.at, by: asked.api) { try await $0.deleteMessage(asked.message.seq, in: asked.at.room, tell: tell) } done: { [self] answer in
            if case .success = answer { markOlderDeleted([asked.message.seq], in: asked.at.room) }
            return Self.failed(answer)
        }
    }

    /// 撤回 (user #288): deleted, and its sender and those who had it taken back to before it (Claude Code's). Who
    /// could not be is said.
    func recall(_ asked: DeletingMessage) {
        deletingMessage = nil
        guard selected == asked.at.room, asked.naming == naming else { return }
        once(asked.at, by: asked.api, goingBack: true) { try await $0.recallMessage(asked.message.seq, in: asked.at.room) } done: { [self] answer in
            switch answer {
            case .success(let missed):
                markOlderDeleted([asked.message.seq], in: asked.at.room)
                return Self.notBack(missed)
            // No word of how it went, from the service or from the node between (502): it may be going on still.
            case .failure(DaemonError.unreachable), .failure(DaemonError.http(status: 500..., _)): return RoomSelection.unsureBack
            case .failure(let error): return Self.say(error)
            }
        }
    }

    // several at once (user #4561)
    /// The messages chosen, while they are being chosen (`Select`); nil: not choosing.
    var selection: RoomSelection? {
        didSet {
            if deletingSelected != nil, selection != deletingSelected?.chosen { deletingSelected = nil }
            // The choosing over, or begun: numbers asked for before are not taken into another one.
            // Nor once anything chosen changed, by hand or deleted elsewhere: they would choose again what was let go
            // (lead #4794, #4802).
            let same = selection.map { now in oldValue.map(now.isOfSame) ?? false } ?? (oldValue == nil)
            if !same { choosings += 1; choosingMore = false }
        }
    }
    @ObservationIgnored private var choosings = 0
    /// The numbers of messages not loaded are on their way, to be chosen too.
    private(set) var choosingMore = false
    /// The service of this node gives the numbers of messages (user #4742), and deletes as many at once; nil: not known yet.
    private(set) var numbersThere: Bool?
    /// The most chosen at once.
    private var most: Int { numbersThere == true ? RoomSelection.most : RoomSelection.limit }
    /// The way asked about, and the messages it was asked of: these are deleted, or none.
    struct DeletingSelected { let at: RoomAt; let way: RoomSelection.Way; let chosen: RoomSelection; let api: DaemonClient; let view: Int; let naming: Int }
    var deletingSelected: DeletingSelected?
    func askDeleteSelected(_ way: RoomSelection.Way) {
        guard let id = selected, let chosen = selection, chosen.count > 0 else { return }
        deletingSelected = DeletingSelected(at: at(id), way: way, chosen: chosen, api: client(), view: onlyOpenings, naming: naming)
    }

    /// The rooms of this node being deleted from, recalled in or cleared now: one such at a time in each.
    private var working = RoomLocks()
    /// The members of the room shown are going back now: nothing else is deleted or cleared there meanwhile.
    var isRecalling: Bool { working.goingBack(selected) }

    /// A message chosen, or not any more; the first begins the choosing.
    func select(_ message: RoomMessage) {
        guard !isRecalling, !isGone(message.seq) else { return }
        // One gone from the member's list since it was drawn: deleted, as the numbers had it.
        if let only, only.isRead, !only.messages.contains(where: { $0.seq == message.seq }) { return }
        if selection == nil { selection = RoomSelection(message) } else { selection?.toggle(message, most: most) }
        if numbersThere == nil { Task { await lookForNumbers(message.seq) } }
    }

    /// The room's messages read as deleted since it was opened: none of them is chosen, by a click on its way as little as
    /// by numbers asked for before (lead #4811).
    @ObservationIgnored private var deletedHeard: Set<Int> = []
    /// Known to be deleted, or cleared with what was before it (lead #4830): not to be chosen nor deleted.
    private func isGone(_ n: Int) -> Bool { deletedHeard.contains(n) || RoomClear.gone(n, selected.flatMap(clearings.upTo)) }
    /// Read, wherever: those of them deleted are not chosen any more, for good — the page may move on past them.
    private func heard(_ messages: [RoomMessage]) {
        let deleted = Set(messages.filter(\.deleted).map(\.seq))
        deletedHeard.formUnion(deleted)
        guard var chosen = selection, chosen.seqs.contains(where: deleted.contains) else { return }
        chosen.leave(deleted.contains)
        selection = chosen.count > 0 ? chosen : nil
    }

    /// Whether the service gives numbers, asked with one message's.
    private func lookForNumbers(_ n: Int) async {
        guard !demo, let id = selected else { return }
        let at = at(id)
        // An error says nothing of whether it does.
        do {
            let answer = try await client().messageNumbers(in: id, from: nil, after: n - 1, before: n + 1)
            if still(at) { numbersThere = answer != nil }
        } catch {}
    }

    /// The messages on screen to choose among, as they stand one under another.
    private var choosable: [RoomMessage] { only?.messages ?? rows.map(\.message) }

    /// Everything between the first chosen and this one may be chosen with one press: both are on screen's list, or the
    /// service can say what is between. Not where the list is narrowed or in another order than the numbers'.
    func canSelect(to message: RoomMessage) -> Bool {
        guard !isRecalling, !choosingMore, !message.deleted, !isGone(message.seq), let anchor = selection?.anchor, anchor != message.seq else { return false }
        if only?.messages.contains(where: { $0.seq == anchor }) ?? rows.contains(where: { $0.id == anchor }) { return true }
        return numbersThere == true && (only.map { $0.member != nil } ?? false || only == nil && taskFilter == nil && !byLatestReply)
    }

    /// All from the first one chosen to this one (user #4742, as WeChat does).
    func select(to message: RoomMessage) {
        guard canSelect(to: message), let id = selected, let anchor = selection?.anchor else { return }
        let list = choosable
        if let a = list.firstIndex(where: { $0.seq == anchor }), let b = list.firstIndex(where: { $0.seq == message.seq }) {
            let run = list[min(a, b)...max(a, b)].filter { !$0.deleted && !isGone($0.seq) }
            choose(run.map(\.seq), known: run)
            return
        }
        let at = at(id), api = client(), round = choosings, view = onlyOpenings, whose = only?.handle, who = only?.member
        let low = min(anchor, message.seq), high = max(anchor, message.seq)
        choosingMore = true
        Task {
            let answer: Result<RoomSeqs?, Error>
            do { answer = .success(try await api.messageNumbers(in: id, from: whose, member: who, after: low - 1, before: high + 1)) } catch { answer = .failure(error) }
            guard still(at), selected == id, choosings == round, onlyOpenings == view else { return }
            choosingMore = false
            switch answer {
            case .failure(let error): if !leftOnly(error) { problem = "没有选上：\(Self.say(error))" }
            case .success(nil): numbersThere = false; problem = Self.noNumbers
            case .success(let found?):
                guard found.isWhole else { problem = Self.tooMany(found.total); return }
                let seqs = found.seqs.filter { !isGone($0) }
                // The one it runs from was deleted elsewhere, past the page: it is no start, nor chosen (lead #4778).
                guard seqs.contains(anchor) else {
                    selection?.leave { $0 == anchor }
                    if selection?.count == 0 { selection = nil }
                    problem = "最先选的那条已经删除，请重新选"
                    return
                }
                choose(seqs, known: list)
            }
        }
    }

    private func choose(_ seqs: [Int], known: [RoomMessage]) {
        if let over = selection?.add(seqs, known: known, most: most) { problem = tooMany(over) }
    }

    private static let noNumbers = "这个群所在那台 Mac 的服务版本较旧，不能选还没加载的消息，请先更新"
    private static func tooMany(_ n: Int, most: Int = RoomSelection.most) -> String { "一次最多选 \(most) 条，这样会选到 \(n) 条，没有改动" }
    private func tooMany(_ n: Int) -> String { Self.tooMany(n, most: most) }

    // earlier main-chat history above the latest 200 messages (user #4904 #3, #4907)
    private var mainHistory = RoomMainHistory()
    private(set) var loadingOlder = false
    private(set) var olderFailed: String?
    var canLoadOlder: Bool { !demo && room.map { mainHistory.canLoadMore(in: $0) } == true }
    var olderAtStart: Bool { mainHistory.atStart }

    /// Fetches the next page of main-room messages before the earliest one loaded and prepends it to the timeline.
    @discardableResult
    func loadOlderMessages() async -> Int {
        guard !demo, let id = selected, let current = room, mainHistory.canLoadMore(in: current), !loadingOlder else { return 0 }
        let at = at(id), opening = roomOpenings, api = client()
        loadingOlder = true
        olderFailed = nil
        defer { if roomOpenings == opening { loadingOlder = false } }
        var addedRows = 0, retries = 0
        while let now = room, mainHistory.canLoadMore(in: now), let before = now.messages.first?.seq {
            let gen = mainHistory.generation, rowsBefore = rows.count
            do {
                let page = try await api.mainMessages(before: before, in: id)
                guard still(at), selected == id, roomOpenings == opening, let latest = room else { return addedRows }
                let clearedSeq = clearings.upTo(id) ?? latest.room.clearedSeq
                guard let updated = mainHistory.prepend(page, before: before, currentRoom: latest, clearedSeq: clearedSeq, generation: gen) else {
                    // Window slid by a concurrent poll before any older page was loaded: retry with the new top seq.
                    if latest.messages.first?.seq != before, mainHistory.generation == gen, retries < 2 {
                        retries += 1
                        continue
                    }
                    return addedRows
                }
                room = updated
                rows = RoomRow.rows(updated, task: taskFilter, byLatestReply: byLatestReply)
                heard(page)
                olderFailed = nil
                addedRows += max(0, rows.count - rowsBefore)
                if addedRows > 0 || taskFilter == nil { return addedRows }
            } catch {
                if still(at), selected == id, roomOpenings == opening { olderFailed = Self.say(error) }
                return addedRows
            }
        }
        return addedRows
    }

    private func markOlderDeleted(_ seqs: Set<Int>, in id: String) {
        guard selected == id else { return }
        deletedHeard.formUnion(seqs)
        if let updated = mainHistory.markDeleted(seqs, in: room) {
            room = updated
            rows = RoomRow.rows(updated, task: taskFilter, byLatestReply: byLatestReply)
        }
        only?.markDeleted(seqs)
    }

    // one member's messages alone (user #4742)
    /// The member whose messages alone are shown, in place of the talk; nil: the talk.
    private(set) var only: MemberTalk? {
        didSet {
            guard only?.handle != oldValue?.handle else { return }
            onlyOpenings += 1
            onlyReading = false
            onlyFailed = nil
            selection = nil
            // Nothing chosen yet, there may be numbers on their way all the same (`Select All`).
            choosings += 1
            choosingMore = false
        }
    }
    @ObservationIgnored private var onlyOpenings = 0
    /// The room on screen is as the service has it since it was opened, not only as it was kept: who has a name is known.
    /// Before that nobody's messages are asked for by theirs (lead #4804).
    @ObservationIgnored private var roomSure = false
    /// Counts the times its newest page was asked for: an earlier ask's answer, come later, is let go.
    @ObservationIgnored private var onlyAsks = 0
    /// A page of earlier ones is on its way.
    private(set) var onlyReading = false
    /// Why the last page asked for did not come.
    private(set) var onlyFailed: String?

    func showOnly(_ handle: String) {
        guard selected != nil, let room else { return }
        closeSearch()
        card = nil
        only = nil
        only = MemberTalk(handle, seat: room.seat(handle))
        Task { await readOnly() }
    }
    func closeOnly() { only = nil }
    /// The name is another member's by now, or nobody's: what is shown and chosen is not of who has it (review #4763).
    private func leaveOnly(_ why: String) { only = nil; problem = why }
    /// The service's word that it is (409); the view is left. False: another error.
    private func leftOnly(_ error: Error) -> Bool {
        guard only != nil, case DaemonError.http(status: 409, let message) = error else { return false }
        leaveOnly(message)
        // Who has the name now is not known here yet: opened again, it waits to be, and is that one.
        roomSure = false
        Task { await loadRoom() }
        return true
    }

    /// The member's newest messages, and how many there are: as it is opened, and whenever something changed in the room.
    func readOnly() async {
        guard !demo, let id = selected, let handle = only?.handle else { return }
        // Asked again: come, it reads on by itself (`loadRoom`); or says why it did not.
        guard roomSure else { onlyFailed = nil; await loadRoom(); return }
        let who = only?.member
        onlyAsks += 1
        let ask = onlyAsks, at = at(id), view = onlyOpenings, api = client()
        func here() -> Bool { still(at) && selected == id && onlyOpenings == view && onlyAsks == ask }
        do {
            // The numbers first: what is said between the two answers is in the page, not taken for deleted.
            var numbers: RoomSeqs?
            if let who {
                do { numbers = try await api.messageNumbers(in: id, from: handle, member: who); if here() { numbersThere = numbers != nil } }
                catch { guard here(), !leftOnly(error) else { return } }
            }
            let page = try await api.messages(of: handle, member: who, in: id)
            guard here() else { return }
            let went = only?.take(newest: page.messages, more: page.more, numbers: numbers) ?? []
            heard(page.messages)
            onlyFailed = nil
            let gone = clearings.upTo(id)
            only?.leave { RoomClear.gone($0, gone) }
            if !went.isEmpty {
                deletedHeard.formUnion(went)
                selection?.leave { went.contains($0) }
                if selection?.count == 0 { selection = nil }
            }
            if let numbers, numbers.isWhole, let last = numbers.seqs.last ?? selection?.seqs.last, let count = selection?.count, count > 0 {
                let there = Set(numbers.seqs)
                selection?.leave { $0 <= last && !there.contains($0) }
                if selection?.count == 0 { selection = nil }
            }
        } catch { if here(), !leftOnly(error) { onlyFailed = Self.say(error) } }
        // A page whose messages were all deleted shows nothing to reach the next from.
        if here(), only?.messages.isEmpty == true, only?.more == true { await readOnlyEarlier() }
    }

    /// Periodic 30 s foreground check of `messages/numbers` while one member's page is open, so older pages deleted
    /// elsewhere disappear too without false-deleting items beyond the 5000 cap or newer than `asked` (lead #4940).
    func checkOnlyNumbers() async {
        guard !demo, let id = selected, let current = only, current.isRead, let who = current.member else { return }
        let asked = current.newest, handle = current.handle, at = at(id), view = onlyOpenings, api = client()
        do {
            guard let numbers = try await api.messageNumbers(in: id, from: handle, member: who) else { return }
            guard still(at), selected == id, onlyOpenings == view, only?.handle == handle, only?.member == who else { return }
            numbersThere = true
            let went = only?.apply(numbers: numbers, asked: asked) ?? []
            if !went.isEmpty {
                deletedHeard.formUnion(went)
                selection?.leave { went.contains($0) }
                if selection?.count == 0 { selection = nil }
            }
            if only?.messages.isEmpty == true, only?.more == true { await readOnlyEarlier() }
        } catch {
            if still(at), selected == id, onlyOpenings == view { _ = leftOnly(error) }
        }
    }

    /// The page before those read.
    func readOnlyEarlier() async {
        guard !demo, let id = selected, let handle = only?.handle, only?.more == true, !onlyReading else { return }
        let at = at(id), view = onlyOpenings, api = client(), who = only?.member
        onlyReading = true
        defer { if onlyOpenings == view { onlyReading = false } }
        while let before = only?.oldest, let gen = only?.generation, only?.more == true {
            let had = only?.messages.count
            do {
                let page = try await api.messages(of: handle, member: who, before: before, in: id)
                guard still(at), selected == id, onlyOpenings == view, only?.take(older: page.messages, before: before, more: page.more, generation: gen) == true else { return }
                heard(page.messages)
                onlyFailed = nil
                let gone = clearings.upTo(id)
                only?.leave { RoomClear.gone($0, gone) }
            } catch {
                if still(at), selected == id, onlyOpenings == view, !leftOnly(error) { onlyFailed = Self.say(error) }
                return
            }
            if only?.messages.count != had { return }
        }
    }

    /// The service gives this member's numbers: asked for by which member it is, never by the name alone, which may be
    /// another's by now (review #4785).
    var canSelectAll: Bool { numbersThere == true && only?.member != nil }

    /// All the member said, loaded or not, as of now: what comes after is not among them.
    func selectAll() {
        guard !isRecalling, !choosingMore, canSelectAll, let id = selected, let handle = only?.handle, let who = only?.member else { return }
        let at = at(id), api = client(), round = choosings, view = onlyOpenings
        choosingMore = true
        Task {
            let answer: Result<RoomSeqs?, Error>
            do { answer = .success(try await api.messageNumbers(in: id, from: handle, member: who)) } catch { answer = .failure(error) }
            guard still(at), selected == id, choosings == round, onlyOpenings == view else { return }
            choosingMore = false
            switch answer {
            case .failure(let error): if !leftOnly(error) { problem = "没有选上：\(Self.say(error))" }
            case .success(nil): numbersThere = false; problem = Self.noNumbers
            case .success(let found?):
                let seqs = found.seqs.filter { !isGone($0) }
                guard !seqs.isEmpty, !isRecalling, let only else { return }
                // Some of them left out here: how many earlier ones there are is not said, it is not that choice (lead #4830).
                selection = RoomSelection(all: seqs, total: found.isWhole || seqs.count < found.seqs.count ? seqs.count : found.total, known: only.messages)
            }
        }
    }

    #if DEBUG
    /// The design preview's: a member's messages, and those chosen, as they are.
    func show(demoOnly talk: MemberTalk, chosen: RoomSelection?) { only = talk; numbersThere = true; selection = chosen }
    #endif

    /// The messages chosen deleted in the way asked. Sent once: with no answer it is said so, never sent again.
    func deleteSelected(_ asked: DeletingSelected) {
        deletingSelected = nil
        // Others are chosen by now, or another room is shown: what the question said is not so any more.
        guard selected == asked.at.room, asked.naming == naming, selection == asked.chosen else { return }
        let opening = roomOpenings
        let sent = once(asked.at, by: asked.api, goingBack: asked.way == .rewind) { try await $0.deleteMessages(asked.chosen.seqs, asked.way, in: asked.at.room) } done: { [self] answer in
            guard case .failure(let error) = answer else {
                markOlderDeleted(Set(asked.chosen.seqs), in: asked.at.room)
                return Self.notBack((try? answer.get()) ?? [])
            }
            let said = RoomSelection.why(error, asked.way)
            // Refused, nothing done: still chosen, to try again; not those cleared meanwhile.
            var chosen = asked.chosen
            if said.hasPrefix(RoomSelection.not), roomOpenings == opening, onlyOpenings == asked.view, naming == asked.naming, selection == nil, !searching, let room, chosen.follow(room) {
                chosen.leave(isGone)
                if chosen.count > 0 { selection = chosen }
            }
            return said
        }
        if sent { selection = nil }
    }

    /// Done to a room's messages where it was asked, once, and nothing else of the kind there meanwhile. `done`: what came
    /// of it, only while the node is still the one asked; its words are shown. False: not sent.
    @discardableResult
    private func once<T: Sendable>(_ at: RoomAt, by api: DaemonClient, goingBack: Bool = false, _ what: @escaping @Sendable (DaemonClient) async throws -> T,
                                   done: @escaping (Result<T, Error>) -> String?) -> Bool {
        guard !demo, still(at) else { return false }
        guard let key = working.take(at.room, goingBack: goingBack) else {
            problem = "这个群里正在删除或退回，等它完成再试"
            return false
        }
        let name = rooms.first { $0.id == at.room }?.name ?? at.room
        Task {
            let answer: Result<T, Error>
            do { answer = .success(try await what(api)) } catch { answer = .failure(error) }
            guard still(at) else { return }
            working.release(at.room, key)
            let said = done(answer)
            // Another room is shown by now: told whose it is, and what is said of that one is left.
            if selected == at.room { problem = said } else if let said { problem = "“\(name)”：\(said)" }
            await load()
            // What was past the room's page may leave its answer as it was: the member's are read again.
            await readOnly()
        }
        return true
    }

    private static func failed(_ answer: Result<Void, Error>) -> String? {
        if case .failure(let error) = answer { say(error) } else { nil }
    }

    /// The members that could not go back, and why; nil: all did.
    private static func notBack(_ missed: [(handle: String, why: String)]) -> String? {
        missed.isEmpty ? nil : "这些成员没能退回：" + missed.map { "@\($0.handle)：\($0.why)" }.joined(separator: "；")
    }

    /// The mark on a seat's face is seen.
    func rewindSeen(_ handle: String) {
        guard let id = selected else { return }
        act { try await $0.rewindSeen(seat: handle, in: id) }
    }

    /// A seat whose files are being looked at before they are put back (退代码, user #290), and what that would do: of
    /// the room, the node and the member they were asked of, and of which of its rewinds (review #4816, #4817).
    struct FilesBack { let at: RoomAt; let handle: String; let seat: RoomSeat?; let files: [RewindFile]; let rewound: Int64?; let api: DaemonClient; let naming: Int
        /// The seat is as the room had it before the files were asked for. Nil: an older service's.
        var member: String? { seat?.member }
    }
    var filesBack: FilesBack?
    /// Counts the times they were asked for: an earlier ask's answer, come later, is let go.
    @ObservationIgnored private var filesAsks = 0

    func lookAtFilesBack(_ handle: String) {
        guard let id = selected, !demo else { return }
        filesAsks += 1
        let ask = filesAsks, at = at(id), api = client(), opening = roomOpenings
        var names = naming
        func here() -> Bool { still(at) && selected == id && roomOpenings == opening && filesAsks == ask }
        Task {
            // As it was kept, who has the name is not known.
            if !roomSure { await loadRoom() }
            guard here() else { return }
            guard names == naming else { problem = Self.renamed; return }
            guard roomSure else { problem = error ?? Self.notRead; return }
            var seat = room?.seat(handle)
            do {
                var found = try await api.rewindFiles(seat: handle, member: seat?.member, in: id)
                guard here() else { return }
                guard names == naming else { problem = Self.renamed; return }
                // Told which rewind's, not having said whose: the service was updated under the page. Whoever has the name
                // now, these are of. Read who that is, and asked again, once, if it is the same one (lead #4855).
                if seat?.member == nil, found.rewound != nil {
                    let read = await readRoomAnew()
                    guard here() else { return }
                    guard read else { problem = error ?? Self.notRead; return }
                    guard let was = seat, let now = room?.seat(handle), now.isSameSitting(as: was) else { problem = Self.renamed; return }
                    guard now.member != nil else { problem = Self.notRead; return }
                    // Every name counts as changed as the members get their numbers: this one was just looked at.
                    names = naming
                    seat = now
                    found = try await api.rewindFiles(seat: handle, member: now.member, in: id)
                    guard here() else { return }
                    guard names == naming else { problem = Self.renamed; return }
                }
                filesBack = FilesBack(at: at, handle: handle, seat: seat, files: found.files, rewound: found.rewound, api: api, naming: names)
                problem = nil
            } catch {
                guard here() else { return }
                problem = names == naming ? Self.refusal(error) : Self.renamed
                await readNames(after: error)
            }
        }
    }

    func putFilesBack(_ asked: FilesBack, force: Bool) {
        filesBack = nil
        guard !demo else { return }
        Task {
            // Looked at as it is sent: the name may have changed hands since the click.
            guard still(asked.at), selected == asked.at.room else { return }
            guard asked.naming == naming else { problem = Self.renamed; return }
            // An older service's, which looks neither whose they are nor of which rewind: it may have been updated since,
            // the name be another's, or the member taken back again. Read again first, and each looked at (lead #4871).
            if asked.member == nil {
                let read = await readRoomAnew()
                guard still(asked.at), selected == asked.at.room else { return }
                guard read else { problem = error ?? Self.notRead; return }
                guard let was = asked.seat, let now = room?.seat(asked.handle), now.isSameSitting(as: was) else { problem = Self.renamed; return }
                guard now.member == nil else { problem = Self.upgraded; return }
                guard now.rewound?.at == was.rewound?.at else { problem = "@\(asked.handle) 又退回过一次，请重新预览"; return }
                guard asked.naming == naming else { problem = Self.renamed; return }
            }
            var said: String?, failed: Error?
            do { _ = try await asked.api.putRewindFiles(seat: asked.handle, member: asked.member, rewound: asked.rewound, in: asked.at.room, force: force) }
            catch { said = Self.refusal(error); failed = error }
            guard still(asked.at) else { return }
            problem = said
            if let failed, selected == asked.at.room { await readNames(after: failed) }
            await load()
        }
    }

    /// Refused, in the service's own words alone.
    private static func refusal(_ error: Error) -> String { (error as? DaemonError)?.reason ?? say(error) }
    private static let notRead = "还没读到这个群现在的样子，请再试一次"
    /// The room read whole, not only what changed: until it is, who has which name is not known.
    /// Whether that was done, by this ask itself.
    private func readRoomAnew() async -> Bool {
        roomSure = false
        roomVersion = nil
        return await readRoom()
    }
    private static let renamed = "群里有成员改了名字或换了人，请重新打开"
    private static let upgraded = "服务刚更新过，请重新打开"
    /// Refused as not that member's any more, or not that rewind's (409): the room is read again before its names are gone by.
    private func readNames(after error: Error) async {
        guard case DaemonError.http(status: 409, _) = error else { return }
        roomSure = false
        await loadRoom()
    }

    private struct Missed: LocalizedError { let text: String; var errorDescription: String? { "没戳到 \(text)" } }

    private func act(_ what: @escaping (DaemonClient) async throws -> Void) {
        guard !demo else { return }
        let api = client(), node = nodeId, round = resets
        Task {
            var said: String?
            do { try await what(api) } catch { said = Self.say(error) }
            // The node left meanwhile: its answer is not the one's shown now.
            guard resets == round, nodeId == node else { return }
            problem = said
            await load()
        }
    }

    /// A channel pinned to the top of the list, or not (user #371).
    func setPinned(_ pinned: Bool, room id: String) {
        guard !demo else { return }
        Task {
            do { try await client().updateRoom(id, pinned: pinned); problem = nil } catch { problem = Self.say(error) }
            await loadList()
        }
    }

    func setPaused(_ paused: Bool) {
        guard let id = selected else { return }
        act { try await $0.updateRoom(id, paused: paused) }
    }

    /// Per-channel override for Reduce Interruptions (#5424): `.inherit` sends explicit `"quiet": null`.
    func setQuiet(_ quiet: RoomQuietOverride) {
        guard let id = selected else { return }
        act { try await $0.updateRoom(id, quiet: quiet) }
    }

    /// `Cancel Auto-Dissolve`: the room's lifetime taken off (user #252).
    func keepRoom() {
        guard let id = selected else { return }
        act { try await $0.keepRoom(id) }
    }

    /// `OK` on the notice of many rounds: counted from here again; nothing was stopped.
    func roundsSeen() {
        guard let id = selected else { return }
        act { try await $0.roundsSeen(in: id) }
    }

    func saveNotes(_ text: String) {
        guard let id = selected else { return }
        sheet = nil
        act { try await $0.writeNotes(text, in: id) }
    }

    // MARK: the room's work (§9)

    func addTask(_ title: String, detail: String, owner: String?) {
        guard let id = selected else { return }
        act { try await $0.addTask(title, detail: detail, owner: owner, in: id) }
    }

    /// A topic already there given a status, to do (user #837: 任何话题都能设状态), and whose it is.
    func track(topic n: Int, owner: String?) {
        guard let id = selected else { return }
        guard n != openTopic || topicHead != nil else { return }
        let n = n == openTopic ? topicHead ?? n : n
        act { try await $0.addTask("", owner: owner, topic: n, in: id) }
    }

    /// The status of the topic hanging from #`n`, if it has one.
    func status(of n: Int) -> RoomTask? { room?.tasks.first { $0.topic == n } }

    func setTask(_ n: Int, state: RoomTask.State) {
        guard let id = selected else { return }
        act { try await $0.setTask(n, state: state, in: id) }
    }

    /// Whose a task is; nil: nobody's.
    func setTask(_ n: Int, owner: String?) {
        guard let id = selected else { return }
        act { try await $0.setTask(n, owner: .some(owner), in: id) }
    }

    func deleteTask(_ n: Int) {
        guard let id = selected else { return }
        act { try await $0.deleteTask(n, in: id) }
    }

    func loadShared() {
        guard let id = selected, !demo else { return }
        Task {
            do { shared = try await client().roomFiles(id) } catch { problem = Self.say(error) }
        }
    }

    /// The room's shared folder, or a file in it, in Finder.
    func revealShared(_ path: String? = nil) {
        guard let folder = shared?.folder ?? room?.folder else { return }
        if let path { reveal(folder + "/" + path) } else if onThisMac { NSWorkspace.shared.open(URL(fileURLWithPath: folder)) }
    }

    func setCanAdd(_ on: Bool, seat: String) {
        guard let id = selected, room?.seat(seat)?.isRemote != true else { return }
        act { try await $0.setCanAdd(on, seat: seat, in: id) }
    }

    /// Muted or unmuted: it reads and works, but may not post in the room.
    func setMuted(_ on: Bool, seat: String) {
        guard let id = selected else { return }
        act { try await $0.setMuted(on, seat: seat, in: id) }
    }

    /// The same conversation behind an ended seat goes on in a new terminal; the card stays open to show it back.
    func resume(seat: String) {
        guard let id = selected, room?.seat(seat)?.isRemote != true else { return }
        act { try await $0.resumeSeat(seat, in: id) }
    }

    /// Out of the room (docs/chatroom-v0.md §6.2): the session itself keeps running.
    func kick(seat: String) {
        guard let id = selected else { return }
        card = nil
        act { try await $0.unseat(seat, in: id) }
    }

    /// Out of the room and its terminal closed; `delete`: its conversation's record deleted too.
    func end(seat: String, delete: Bool) {
        guard let id = selected, room?.seat(seat)?.isRemote != true else { return }
        card = nil
        act { try await $0.unseat(seat, close: delete ? "delete" : "end", in: id) }
    }

    /// A member's nickname in this room; its card closes (it is found under the new name).
    func rename(seat: String, to name: String) {
        guard let id = selected else { return }
        card = nil
        act { try await $0.renameSeat(seat, to: name, in: id) }
    }

    /// The sessions whose words matched (`harness:id` → the words around the match); nil when it could not be asked.
    func searchSaid(_ q: String) async -> [String: String]? {
        guard !demo, let hits = try? await client().searchSessions(q) else { return nil }
        return Dictionary(hits.map { ("\($0.harness):\($0.id)", $0.excerpt) }, uniquingKeysWith: { first, _ in first })
    }

    /// The node's models read, its client and the node taken now (review #2538, #2569).
    func loadAdminModels() {
        guard !demo else { return }
        let client = client()
        admin.load(nodeId ?? "", read: { try await client.roomModels() }, failed: { [weak self] in self?.problem = Self.say($0) })
    }

    /// One model on or off, for sessions a session starts under one profile: worked out from the profile as it stands on
    /// the node when the change is sent, to the node shown when it was clicked; not written if the model is gone by
    /// then (review #2768).
    func setAdminModel(_ model: String, on: Bool, agent: String, profile: RoomModels.Profile) {
        guard !demo else { return }
        let client = client()
        admin.set(on: nodeId ?? "", agent: agent, profile: profile.id, off: { entry, now in try now.off(model, on: on, of: entry) },
                  write: { try await client.setRoomModels(off: $0, agent: agent, profile: profile.id) },
                  read: { try await client.roomModels() }, failed: { [weak self] in self?.problem = Self.say($0) })
    }

    /// Every model of a profile on (`on`) or off at once: its models as they stand on the node when it is sent (review
    /// #2719), what was off kept off (review #2768).
    func setAllAdminModels(on: Bool, agent: String, profile: RoomModels.Profile) {
        guard !demo else { return }
        let client = client()
        admin.set(on: nodeId ?? "", agent: agent, profile: profile.id, off: { entry, now in try now.offAll(on: on, of: entry) },
                  write: { try await client.setRoomModels(off: $0, agent: agent, profile: profile.id) },
                  read: { try await client.roomModels() }, failed: { [weak self] in self?.problem = Self.say($0) })
    }

    /// What the last thing came to is put away (the banner's `×`).
    func dismissProblem() { problem = nil }

    /// A room a session already sits in, other than the one on screen (said beside it when sessions are offered).
    func roomHolding(_ terminal: String, besides room: String?) -> RoomSummary? {
        rooms.first { $0.id != room && $0.terminals.contains(terminal) }
    }

    func resumeAll() {
        guard let id = selected else { return }
        act { try await $0.resumeAll(in: id) }
    }

    func trustAll() {
        guard let id = selected else { return }
        act { try await $0.trustAll(in: id) }
    }

    /// `Always Trust`: the folders go on this Mac's list of trusted folders (agents started in them, or below them,
    /// no longer ask), then the members asking now are answered as by `Trust`. A folder the service refuses (the home
    /// folder, `/`) is said so, and nobody is answered.
    func trustAll(always folders: [String]) {
        guard let id = selected else { return }
        act { client in
            var list = try await client.trustedFolders()
            for folder in folders { list = list.adding(folder) }
            try await client.saveTrustedFolders(list)
            try await client.trustAll(in: id)
        }
    }

    // MARK: carrying a room (user #328: 导出channel，在另一个节点可以导入; #330: 原节点不用管)

    func dismissCarrying() { carrying = nil }

    /// The room on screen as one zip archive, saved where the user says. The panel does not hold up what called
    /// it (`exportFirst`).
    func exportRoom() {
        guard !demo, let id = selected, let name = room?.room.name else { return }
        let api = client()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = RoomCarry.archiveName(name)
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.begin { answer in
            MainActor.assumeIsolated {
                guard answer == .OK, let url = panel.url else { return }
                self.export(id, named: name, to: url, by: api)
            }
        }
    }

    /// `Export First…`: the panel once the question it was asked from has closed. Opened as that one closes, the two hold
    /// each other: the question stays up under the panel.
    func exportFirst() {
        guard let at = clearing?.at else { return }
        clearing = nil
        Task {
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(50))
                if !NSApp.windows.contains(where: { $0.attachedSheet != nil }) { break }
            }
            if still(at), selected == at.room { exportRoom() }
        }
    }

    private func export(_ id: String, named name: String, to url: URL, by api: DaemonClient) {
        carrying = ("正在导出“\(name)”…", true)
        Task {
            do {
                let data = try await api.exportRoom(id)
                try data.write(to: url, options: .atomic)
                carrying = ("已导出到 \(url.path(percentEncoded: false))（\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))）。在另一个节点上用 File › Import Channel… 导入。", false)
            } catch { carrying = nil; problem = "导出失败：\(Self.say(error))" }
        }
    }

    /// Archives picked by the user, each made a new room on this page's node.
    func importRooms() {
        guard !demo else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = true
        panel.message = "选一个从 AgentSwitch 导出的群聊（.agentswitch-room.zip）"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        carrying = ("正在导入…", true)
        Task {
            var made: [String] = []
            for url in urls {
                do {
                    let data = try Data(contentsOf: url)
                    let done = try await client().importRoom(data)
                    made.append(done.room.id)
                    carrying = (RoomCarry.imported(done, at: nil), false)
                } catch { carrying = nil; problem = "导入 \(url.lastPathComponent) 失败：\(Self.say(error))" }
            }
            await loadList()
            if let last = made.last { selected = last }
        }
    }

    /// The room on screen made a new room on another node (`to`, named `name`); the room here stays as it is.
    func moveRoom(to target: DaemonClient, named name: String) {
        guard !demo, let id = selected, let title = room?.room.name else { return }
        carrying = ("正在把“\(title)”搬到 \(name)…", true)
        Task {
            do {
                let data = try await client().exportRoom(id)
                let done = try await target.importRoom(data)
                carrying = (RoomCarry.imported(done, at: name), false)
            } catch { carrying = nil; problem = "搬到 \(name) 失败：\(Self.say(error))" }
        }
    }

    /// A session of this node takes a seat brought from another node.
    func takeSeat(_ handle: String, terminal: String) {
        guard let id = selected else { return }
        card = nil
        act { try await $0.takeSeat(handle, terminal: terminal, in: id) }
    }

    /// The sessions running on the node, for a seat to be given one.
    /// Every agent's profiles (`profiles`, below) read again, for `Continue As` on a member's card (user #503).
    func loadProfiles() {
        guard !demo else { return }
        profilesFetchGen += 1
        let gen = profilesFetchGen
        let expectedNode = nodeId
        Task {
            guard let all = try? await client().profiles(), gen == profilesFetchGen, expectedNode == nodeId else { return }
            if profiles != all { profiles = all }
        }
    }

    /// The profiles a member's terminal could go on under (`Continue As`): its agent's, but the one it runs under now;
    /// empty when it cannot (not Claude Code, Codex, or Antigravity, no session yet, or only the Mac's own).
    func continueChoices(_ terminal: TerminalInfo) -> [AgentProfile] {
        guard ["claude-code", "codex", "agy"].contains(terminal.harness), terminal.agentSessionId != nil,
              let choices = profiles[terminal.harness], choices.several else { return [] }
        return choices.profiles.filter { $0.id != (terminal.profileId ?? "default") }
    }

    /// `Continue As` from a member's card: its session goes on under `profile` in a new terminal, the old one ended;
    /// its seat follows it there (the service's own doing), the same member.
    func continueAs(seat: String, terminal: TerminalInfo, profile: AgentProfile) {
        guard let session = terminal.agentSessionId else { return }
        card = nil
        act { c in
            let request = ResumeTerminalRequest(harness: terminal.harness, cwd: terminal.cwd, agentSessionId: session, title: terminal.name,
                                                mode: terminal.resumeMode, profile: profile.id, switchFrom: terminal.id, allowContextTransfer: true)
            switch try await c.resumeTerminal(request) {
            case .started, .existing: break
            case .elsewhere: throw DaemonError.http(status: 409, message: "会话正在其他程序中运行，请先在那里退出。")
            case .folderGone: throw DaemonError.http(status: 422, message: "会话的文件夹已不存在，请到终端页面选新目录后恢复。")
            }
        }
        loadTerminals()
    }

    func loadTerminals() {
        guard !demo else { return }
        let node = nodeId
        let ask = client()
        Task {
            guard let list = try? await ask.terminals(), nodeId == node else { return }
            terminals = list.terminals.filter { $0.status != "exited" }
            models = list.models
            efforts = list.efforts
            profileModels = list.profileModels
        }
    }

    /// Handles whose model or effort change request is currently in flight (#5259).
    private(set) var seatChanging: Set<String> = []

    /// Cached model catalogs and profile lists fetched per remote seat handle via Host A proxy (`#6229`).
    private(set) var remoteSeatModels: [String: DaemonClient.RemoteSeatModels] = [:]
    private(set) var remoteSeatProfiles: [String: [String: AgentProfiles]] = [:]
    @ObservationIgnored private var remoteSeatGen = 0

    /// Loads model/effort catalog and profiles for a cross-node remote seat when its member card opens (`#6229`).
    func loadRemoteSeat(_ handle: String) {
        guard !demo, let roomId = selected, let seat = room?.seat(handle), seat.here, seat.isRemote else { return }
        remoteSeatGen += 1
        let gen = remoteSeatGen
        let node = nodeId
        let ask = client()
        Task { [weak self] in
            async let gotModels = try? ask.remoteSeatModels(room: roomId, handle: handle)
            async let gotProfiles = try? ask.remoteSeatProfiles(room: roomId, handle: handle)
            let (m, p) = await (gotModels, gotProfiles)
            guard let self, self.nodeId == node, self.selected == roomId, gen == self.remoteSeatGen else { return }
            if let m { self.remoteSeatModels[handle] = m }
            if let p { self.remoteSeatProfiles[handle] = p }
        }
    }

    /// Profiles a remote seat can switch to via `Continue As` (`#6229`).
    func remoteContinueChoices(for seat: RoomSeat) -> [AgentProfile] {
        guard seat.isRemote,
              let term = remoteSeatModels[seat.handle]?.terminal,
              ["claude-code", "codex", "agy"].contains(term.harness),
              term.agentSessionId != nil,
              let choices = remoteSeatProfiles[seat.handle]?[term.harness],
              choices.several else { return [] }
        return choices.profiles.filter { $0.id != (term.profileId ?? seat.card?.profileId ?? "default") }
    }

    /// `Continue As` on a cross-node remote seat via Host A proxy (`POST /rooms/:id/seats/:handle/continue-as`, omitting `mode`, `#6229`).
    /// Waits for `remoteSeatContinueAs` and `load()` to finish before clearing stale cache and re-fetching remote models/profiles (`#6253`).
    func continueAsRemote(seat handle: String, profile: AgentProfile) {
        guard !demo, let roomId = selected, let seat = room?.seat(handle), seat.here, seat.isRemote else { return }
        card = nil
        let api = client(), node = nodeId, round = resets
        Task {
            var said: String?
            var switched = false
            do {
                try await api.remoteSeatContinueAs(room: roomId, handle: handle, profile: profile.id, allowContextTransfer: true)
                switched = true
            } catch {
                said = Self.say(error)
            }
            guard resets == round, nodeId == node else { return }
            problem = said
            if switched, selected == roomId {
                remoteSeatModels.removeValue(forKey: handle)
                remoteSeatProfiles.removeValue(forKey: handle)
            }
            await load()
            if switched, resets == round, nodeId == node, selected == roomId {
                loadRemoteSeat(handle)
            }
        }
    }

    /// Base model options for a room seat's agent and profile (before Daybreak filtering).
    func seatBaseModels(for seat: RoomSeat, running: TerminalInfo? = nil) -> [TerminalModelOption] {
        guard let agent = seat.card?.agent else { return [] }
        if seat.isRemote, let remote = remoteSeatModels[seat.handle] {
            let profileId = seat.card?.profileId ?? remote.terminal?.profileId ?? "default"
            return remote.profileModels[agent]?[profileId]?.models ?? remote.models[agent] ?? []
        }
        let profileId = seat.card?.profileId ?? running?.profileId ?? "default"
        return profileModels[agent]?[profileId]?.models ?? models[agent] ?? []
    }

    /// Offered model options for a room seat, respecting Codex Daybreak when running info is loaded.
    func seatModelOptions(for seat: RoomSeat, running: TerminalInfo? = nil) -> [TerminalModelOption] {
        let daybreak = seat.isRemote ? remoteSeatModels[seat.handle]?.terminal?.daybreak : running?.daybreak
        return TerminalDaybreak.offered(seatBaseModels(for: seat, running: running), on: daybreak)
    }

    /// Thinking/effort levels for a room seat's current model.
    func seatEffortLevels(for seat: RoomSeat, running: TerminalInfo? = nil) -> [String] {
        guard let agent = seat.card?.agent else { return [] }
        let base = seatBaseModels(for: seat, running: running)
        if seat.isRemote, let remote = remoteSeatModels[seat.handle] {
            let current = seat.card?.model ?? remote.terminal?.modelNow ?? remote.terminal?.model
            return TerminalEffort.levels(models: [agent: base], any: remote.efforts, harness: agent, current: current)
        }
        let current = seat.card?.model ?? running?.modelNow ?? running?.model
        return TerminalEffort.levels(models: [agent: base], any: efforts, harness: agent, current: current)
    }

    /// Live-switches a seated member's model directly from its member card (#5259, remote proxy #6229).
    func setSeatModel(_ modelId: String, seat handle: String) {
        guard !demo, let seat = room?.seat(handle), seat.here, let terminalId = seat.terminal, seat.card?.sets == true else { return }
        guard seatChanging.insert(handle).inserted else { return }
        let ask = client(), node = nodeId, roomId = selected, isRemote = seat.isRemote
        Task {
            defer { seatChanging.remove(handle) }
            do {
                if isRemote {
                    guard let roomId else { return }
                    try await ask.setRemoteSeatModel(room: roomId, handle: handle, model: modelId)
                } else {
                    try await ask.setTerminalModel(id: terminalId, model: modelId)
                }
                if nodeId == node, selected == roomId {
                    problem = nil
                    await load()
                    if isRemote { loadRemoteSeat(handle) } else { loadTerminals() }
                }
            } catch {
                if nodeId == node, selected == roomId {
                    let message = Self.say(error)
                    problem = RecordDisplay.refusal(message) ?? message
                }
            }
        }
    }

    /// Live-switches a seated member's thinking/effort level directly from its member card (#5259, remote proxy #6229).
    func setSeatEffort(_ level: String, seat handle: String) {
        guard !demo, let seat = room?.seat(handle), seat.here, let terminalId = seat.terminal, seat.card?.sets == true else { return }
        guard seatChanging.insert(handle).inserted else { return }
        let ask = client(), node = nodeId, roomId = selected, isRemote = seat.isRemote
        Task {
            defer { seatChanging.remove(handle) }
            do {
                if isRemote {
                    guard let roomId else { return }
                    try await ask.setRemoteSeatEffort(room: roomId, handle: handle, effort: level)
                } else {
                    try await ask.setTerminalEffort(id: terminalId, effort: level)
                }
                if nodeId == node, selected == roomId {
                    problem = nil
                    await load()
                    if isRemote { loadRemoteSeat(handle) } else { loadTerminals() }
                }
            } catch {
                if nodeId == node, selected == roomId {
                    let message = Self.say(error)
                    problem = RecordDisplay.refusal(message) ?? message
                }
            }
        }
    }

    // MARK: the stage (user #368)

    /// The stage beside the talk is out (it comes out by itself when something is put up).
    var stageShown = true
    /// The item on the stage shown; nil: the latest.
    var stageSelected: String?
    /// How narrow the room on screen can be with its stage out beside the talk (the talk alone, the stage away), as its
    /// layout measures it: the members' column is put away while it would leave the room narrower (lead #2926).
    var roomLeast: CGFloat = 0
    /// As narrow as the talk can be: the rooms' list gives up its dragged width rather than push it past the window's
    /// edge (review #2964).
    var talkLeast: CGFloat = 0

    /// Something put up by the user: a member's tab or terminal, or a file of the shared folder.
    func stagePut(_ kind: StageItem.Kind, handle: String? = nil, path: String? = nil) {
        guard let id = selected else { return }
        card = nil
        stageShown = true
        stageSelected = nil
        act { try await $0.stagePut(kind, handle: handle, path: path, in: id) }
    }

    func stageRemove(_ item: String) {
        guard let id = selected else { return }
        act { try await $0.stageRemove(item, in: id) }
    }

    /// The member whose thinking is shown (user #350).
    private(set) var thinkingOf: String?
    /// The page's way to its Terminals page (terminal id, optional peer node id for cross-node jump `#6229`).
    @ObservationIgnored var openTerminal: ((String, String?) -> Void)?

    func showThinking(_ handle: String) {
        thinkingOf = handle
        open(.thinking)
    }

    /// Members whose turns failed go on (user #350: 网络失败的时候点一下重试), as the button's own view showed them:
    /// the service refuses a failure that is past, and what it would type over (SeatRetry).
    func retry(_ seats: [RoomSeat]) {
        guard !demo, !seats.isEmpty else { return }
        card = nil
        problem = nil
        let asked = client(), at = selected, node = nodeId
        Task {
            let said = await retries.run(seats, room: at, node: node, client: asked)
            guard selected == at, nodeId == node else { return }
            // One that went well says nothing over what another was refused for.
            if let said { problem = said }
            await load()
        }
    }
    @ObservationIgnored private let retries = SeatRetries()

    func delete() {
        guard let id = selected else { return }
        sheet = nil
        act { client in
            try await client.deleteRoom(id)
            await MainActor.run { self.selected = nil }
        }
    }

    /// `Clear Messages…` answered: the room it was asked of, on the node it is on.
    func clearMessages(_ asked: Clearing) {
        clearing = nil
        guard selected == asked.at.room, clearings.upTo(asked.at.room) == asked.upTo else { return }
        once(asked.at, by: asked.api) { try await $0.clearRoom(asked.at.room, after: asked.upTo) } done: { [self] answer in
            switch answer {
            // Emptied by the answer itself: the room read again may not come.
            case .success(let upTo): cleared(upTo?.seq, in: asked.at.room); return nil
            case .failure(let error):
                // Cleared from another device first: what that one took goes here too, and it is not asked again.
                if let already = error as? RoomClear.Already { cleared(already.cleared.seq, in: asked.at.room) }
                return RoomClear.why(error)
            }
        }
    }

    func open(_ sheet: Sheet) {
        self.sheet = sheet
        card = nil
        if sheet == .files { shared = demo ? RoomsDemo.files : nil; loadShared() }
        if sheet == .models {
            // Read afresh each time it opens: nothing of before is shown meanwhile (review #2538).
            admin.clear()
            if demo { admin.demo(RoomsDemo.models) }
            loadAdminModels()
        }
        if sheet == .words { wordsSaid = nil; roomWords = nil; loadRoomWords() }
        guard sheet == .new || sheet == .add, !demo else { return }
        loadPeers()
        Task {
            if let list = try? await client().terminals() {
                terminals = list.terminals.filter { $0.status != "exited" }
                models = list.models
                efforts = list.efforts
                profileModels = list.profileModels
            }
            if let all = try? await client().profiles() { profiles = all }
        }
    }

    /// Mutually-paired peer nodes and their running terminals (`GET /rooms/peers`, `#6064`).
    private(set) var peers: [RoomPeer] = []
    private(set) var loadingPeers = false
    @ObservationIgnored private var peersFetchGen = 0

    /// Loads paired peer nodes for the Add/New Channel sheet; older daemons (404) return `[]` quietly.
    func loadPeers() {
        guard !demo else { return }
        peersFetchGen += 1
        let gen = peersFetchGen
        let node = nodeId
        let ask = client()
        loadingPeers = true
        Task { [weak self] in
            defer {
                if let self, gen == self.peersFetchGen { self.loadingPeers = false }
            }
            let list = (try? await ask.roomPeers()) ?? []
            guard let self, gen == self.peersFetchGen, self.nodeId == node else { return }
            if self.peers != list { self.peers = list }
        }
    }

    #if DEBUG
    /// Stages peer nodes for previews and UI tests (`#6064`).
    func stagePeers(_ next: [RoomPeer]) {
        peers = next
        loadingPeers = false
    }
    #endif

    /// One selected remote session to seat into a room (`#6064`).
    struct RemotePick: Equatable, Hashable, Sendable {
        let nodeId: String
        let terminal: String
    }

    /// The sheet's primary button: a room made with the sessions picked, sessions added to the one on screen, or its
    /// name and topic changed.
    /// Each agent's profiles, for a session started from the sheet (user #504).
    private(set) var profiles: [String: AgentProfiles] = [:]
    @ObservationIgnored private var profilesFetchGen = 0
    /// Each agent's models, and the thinking levels of its default one, for the same sheet (user #506).
    private(set) var models: [String: [TerminalModelOption]] = [:]
    private(set) var efforts: [String: [String]] = [:]
    /// Per-profile models for key-paid profiles (TerminalList.profileModels, #5081).
    private(set) var profileModels: [String: [String: TerminalList.ProfileModelList]] = [:]

    /// A session to start and seat with the channel: where, which agent, under which profile.
    struct NewSession: Identifiable, Equatable {
        let id = UUID()
        var folder: String
        var agent: String
        var profile: String?
        var model: String?
        var effort: String?
        /// Sent as the start request's `trust`: false, or nil for the service's own way.
        var trust: Bool? = nil
    }

    /// The sessions asked for, started (permissions bypassed, as a session an admin brings in) and seated in `room`;
    /// what went wrong with any of them, in words.
    private func start(_ fresh: [NewSession], in room: String) async -> [String] {
        var problems: [String] = []
        for one in fresh {
            do {
                let made = try await client().createTerminal(NewTerminalRequest(harness: one.agent, cwd: one.folder, model: one.model, effort: one.effort, mode: "bypass", profile: one.profile, trust: one.trust))
                try await client().seat(terminal: made.id, in: room)
            } catch { problems.append("\(one.folder)：\(Self.say(error))") }
        }
        return problems
    }

    func finish(name: String, topic: String, picked: [String], pickedRemote: [RemotePick] = [], fresh: [NewSession] = [], quiet: RoomQuietOverride? = nil) {
        guard let kind = sheet else { return }
        sheet = nil
        guard !demo else { return }
        let id = selected
        let api = client(), node = nodeId, round = resets
        Task {
            do {
                switch kind {
                case .new:
                    let made = try await api.makeRoom(name: name, topic: topic, terminals: picked)
                    var remoteProblems: [String] = []
                    for remote in pickedRemote {
                        do { try await api.seat(terminal: remote.terminal, nodeId: remote.nodeId, in: made.room.id) } catch { remoteProblems.append(Self.say(error)) }
                    }
                    let started = await start(fresh, in: made.room.id)
                    guard resets == round, nodeId == node else { return }
                    selected = made.room.id
                    let all = made.problems + remoteProblems + started
                    problem = all.isEmpty ? nil : all.joined(separator: " ")
                case .add:
                    guard let id else { break }
                    var problems: [String] = []
                    for terminal in picked {
                        do { try await api.seat(terminal: terminal, in: id) } catch { problems.append(Self.say(error)) }
                    }
                    for remote in pickedRemote {
                        do { try await api.seat(terminal: remote.terminal, nodeId: remote.nodeId, in: id) } catch { problems.append(Self.say(error)) }
                    }
                    problems += await start(fresh, in: id)
                    guard resets == round, nodeId == node else { return }
                    problem = problems.isEmpty ? nil : problems.joined(separator: " ")
                case .notes, .tasks, .files, .models, .avatar, .words, .thinking: break
                case .edit:
                    guard let id else { break }
                    try await api.updateRoom(id, name: name, topic: topic, quiet: quiet)
                    guard resets == round, nodeId == node else { return }
                    problem = nil
                }
            } catch {
                guard resets == round, nodeId == node else { return }
                self.problem = Self.say(error)
            }
            guard resets == round, nodeId == node else { return }
            await load()
        }
    }
}

/// What the user is called in the rooms views below a rooms page (`RoomsModel.youWord`): the page's node's own name.
private struct YouWordKey: EnvironmentKey {
    static let defaultValue = "You"
}

extension EnvironmentValues {
    var youWord: String {
        get { self[YouWordKey.self] }
        set { self[YouWordKey.self] = newValue }
    }
}

extension RoomNameOffer.Key {
    /// Tab and Return take the name the keys are on; Esc puts the names away.
    init(_ key: ComposeKey) {
        switch key {
        case .up: self = .up
        case .down: self = .down
        case .tab, .enter: self = .take
        case .escape: self = .close
        }
    }
}

/// Caches locally downloaded room attachments opened from another node (#5248) so repeated clicks reopen the same
/// file instead of re-downloading numbered copies into Downloads, and deduplicates concurrent `.open` clicks.
@MainActor
final class RoomOpenFileCache {
    struct Key: Hashable, Sendable {
        let nodeId: String
        let roomId: String
        let path: String
    }

    static let shared = RoomOpenFileCache()

    private var paths: [Key: URL] = [:]
    private var inFlight: Set<Key> = []

    /// Returns the cached local URL if it still exists on disk as a regular file; prunes stale entries.
    func existingURL(for key: Key) -> URL? {
        guard let url = paths[key] else { return nil }
        if let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType,
           type == .typeRegular {
            return url
        }
        paths.removeValue(forKey: key)
        return nil
    }

    /// Marks `key` as downloading; returns `false` if a download for `key` is already in flight.
    func begin(_ key: Key) -> Bool {
        inFlight.insert(key).inserted
    }

    func finish(_ key: Key) {
        inFlight.remove(key)
    }

    func store(_ url: URL, for key: Key) {
        paths[key] = url
    }
}
