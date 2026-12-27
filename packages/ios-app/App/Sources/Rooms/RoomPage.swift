import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import PhotosUI
import SwiftUI

/// One room (docs/chatroom-v0.md §10; its second version, design-room-ui-v2): its timeline and the box the user writes
/// in. The timeline reads as a chat's: one head per speaker — face, name, agent, time — with what they say under it,
/// no frames; a reply's quote in one line; on the user's own message for others, how many have read it. 话题 lists its
/// topics, ⌕ searches, 👥 opens the members; ⋯ has the board of the topics with a status (user #837: no tasks, only
/// topics). The room is read again every few seconds while the page is on screen, and what is in it is then seen.
/// Back on screen: what changed meanwhile to older messages (deleted, taken back) is read whole (RoomReads). A modifier
/// of its own: the page's body takes long enough to type-check (lead #1601).
private struct ReadsWholeInFront: ViewModifier {
    let model: RoomPageModel
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content.onChange(of: phase) { _, now in if now == .active { model.readWhole() } }
    }
}

struct RoomPage: View {
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var model: RoomPageModel
    /// The members sheet; with a handle, that member's card first.
    @State private var members: MembersRequest?
    /// Choosing the user's own avatar (their face in the timeline tapped).
    @State private var ownAvatar = false
    @State private var adding = false
    @State private var editing = false
    /// The window's width and what its controls take of its top leading corner (iPadOS 26), of which the room's
    /// menu's button takes what the bar's buttons leave (lead #3321, #3379).
    @State private var bar = TitleBar()
    @State private var confirmDelete = false
    @State private var notes = false
    /// The board: the topics with a status, by state (user #837).
    @State private var board = false
    @State private var files = false
    @State private var searching = false
    /// A file of the shared folder's sheet asked for on the Files page (`Show in Files`): shown there once the sheet is gone.
    @State private var fileToShow: (path: String, ticket: Int)?
    /// The reader is at the timeline's end; `unseen`: a message came while they were not.
    @State private var atEnd = true
    /// The topic open on its page, by the message it hangs from (the Mac's #568).
    @State private var openTopic: Int?
    /// The message the topic opened on is to be shown at (a `#n` followed into it, lead #1582).
    @State private var topicFocus: Int?
    /// The room's topics listed, from the 话题 button on its bar (user #833).
    @State private var topicList = false
    #if DEBUG
    @State private var sampled = false
    #endif
    @AppStorage(RoomTopicEntry.key) private var topicEntry = RoomTopicEntry.both.rawValue
    @AppStorage(RoomHeaderStyle.key) private var headerStyle = RoomHeaderStyle.compact.rawValue
    /// The pictures being looked at (user #813): the room's, from the one tapped.
    @State private var viewing: RoomPictureSet?
    /// Messages for the user that were on the screen two seconds: their amber is gone (user #991), for as long as the
    /// page is open.
    @State private var seenForMe: Set<Int> = []
    /// The pictures drawn small, for the viewer to open out of (user #978).
    @Namespace private var pictureZoom
    /// Which of the timeline's rows are drawn: the last ones at first, more each time the top comes near; around a
    /// message jumped to, more each time either end comes near (user #4245).
    @State private var drawn = RoomDrawn()
    /// The batches drawn as the top came near, each once the row it was drawn above was put back in place: the top
    /// still near then, the next batch is drawn (lead #3112: a fling stopped at the top drew one batch more and no
    /// more, the top's being near unchanged; it stood at 100 of 200).
    @State private var batches = 0
    /// Where the top of what is drawn is on screen, and the row to be put back once a batch is drawn above (#3406).
    /// Not observed: the page is not drawn again as it scrolls.
    @State private var marks = TimelineMarks()
    /// The page above could not be read, the top near since (#3112): said over the top, not read again until the top
    /// has gone and come near again.
    @State private var aboveFailed = false
    /// The page is on screen and at its end: from now on the top coming near is the user scrolling up.
    @State private var settled = false
    /// How far from the top of what is drawn the rows before it are drawn, and from its bottom those after it.
    private static let nearTop: CGFloat = 300
    private static let nearBottom: CGFloat = 600
    @State private var unseen = false
    @State private var visibleHeight: CGFloat = 0
    /// A message marked for a moment, once brought into view.
    @State private var flash: Int?
    /// The message just sent on its way from the box to its row, over both (user #995, the Mac's RoomFlight): its row
    /// waits unseen where it lands, measured in the page.
    @State private var flight: Flight?
    @State private var writerHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var flightTask: Task<Void, Never>?

    struct Flight: Equatable {
        let id = UUID()
        let row: RoomRow
        var landed = false
        /// Where its row is in the page, once laid out.
        var lands: CGRect?
    }
    /// Where the page was asked to open (等你处理): a task, a message, a member's card; taken once.
    @State private var opening: RoomRoute.Open?
    /// The box has the keyboard. A plain state: the box is UIKit's text view (it takes pasted pictures), which SwiftUI's
    /// focus does not follow.
    @State private var writing = false
    /// `Resume` / `Resume All` asked and not answered yet: its button waits.
    @State private var resuming = false
    /// Move to Node (chatroom-v0 §13.5): the paired Mac asked about, what is being done, and what it came to.
    @State private var moveTarget: ServerProfile?
    @State private var carrying: String?
    @State private var carried: String?
    /// The room's archive on this phone while the share sheet is up; removed when it closes.
    @State private var exported: URL?
    @State private var passwords = false
    /// Shown as the Dispatch tab's own page (the dispatch desk), not pushed from the list: the tab bar stays, and the
    /// title is this instead of the room's name.
    private let tabTitle: String?
    /// One member's messages only (user #4742), over the room's page: a `#n`, a quote or a topic tapped there is the
    /// room's to go to (`leave`), this page gone first.
    private let only: RoomMember?
    private let leaveTo: ((Int) -> Void)?
    /// The member whose messages are to be shown alone.
    @State private var onlyOf: RoomMember?
    /// The messages in sight while some are being chosen, for 「选到这里」.
    @State private var sight = RoomSight()

    struct MembersRequest: Identifiable {
        let id = UUID()
        var card: String?
    }

    init(id: String, detail: RoomDetail? = nil, open: RoomRoute.Open? = nil, tabTitle: String? = nil) {
        self.tabTitle = tabTitle
        only = nil
        leaveTo = nil
        _model = State(initialValue: RoomPageModel(id: id, detail: detail))
        _opening = State(initialValue: open)
        OpenClock.begin("room", id: id)
    }

    /// `member`'s messages only, over `room`'s page.
    init(only member: RoomMember, of room: RoomPageModel, leave: @escaping (Int) -> Void) {
        tabTitle = nil
        only = member
        leaveTo = leave
        _model = State(initialValue: RoomPageModel(id: room.id, detail: room.detail, mac: room.mac, only: member))
        _opening = State(initialValue: nil)
    }

    var body: some View {
        let detail = model.detail
        pageWithSecondarySheets(
            pageWithPrimarySheets(
                pageWithLifecycle(pageWithChrome(detail)),
                detail: detail),
            detail: detail)
    }

    /// Chrome around `page(_:)`: bar measurement, toolbar, move dialog and export sheet. Split from `body` so
    /// GitHub's Xcode 26.6 type-checks `RoomPage` within budget (CI run 51266646695, lead #4941).
    private func pageWithChrome(_ detail: RoomDetail?) -> some View {
        page(detail)
        .background { Color.clear.ignoresSafeArea().onGeometryChange(for: TitleBar.self) { TitleBar($0) } action: { bar = $0 } }
        .toolbar {
            // Two looks of the bar, Settings › Topics (user #971): either way the name is seen whole.
            let titleMenu = only == nil && RoomHeaderStyle.load(headerStyle) == .titleMenu
            ToolbarItem(placement: .principal) {
                if let only {
                    RoomOnlyTitle(handle: only.handle, talk: model.only)
                } else if titleMenu {
                    Menu { findItems(detail); roomItems(detail) } label: {
                        WidthCap(most: titleMenuWidth(detail)) { titleButton(detail, menu: true).modifier(TitleCapsule()) }
                    }
                        .tint(Theme.ink)
                        .disabled(detail == nil)
                        .accessibilityHint("群的菜单")
                } else {
                    membersTitle(detail)
                }
            }
            if only != nil {
                ToolbarItem(placement: .primaryAction) { selectButton }
            }
            if only == nil, RoomTopicEntry.load(topicEntry).bar, let detail {
                ToolbarItem(placement: .primaryAction) { topicsButton(detail) }
            }
            if only == nil, !titleMenu {
                ToolbarItem(placement: .primaryAction) {
                    Menu { findItems(detail); roomItems(detail) } label: { LookGlyph.more }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                        .accessibilityLabel("More")
                        .disabled(detail == nil)
                }
            }
        }
        .confirmationDialog(moveTarget.map { "把“\(detail?.room.name ?? "")”搬到 \($0.name)？" } ?? "",
                            isPresented: Binding(get: { moveTarget != nil }, set: { if !$0 { moveTarget = nil } }), titleVisibility: .visible,
                            presenting: moveTarget) { mac in
            Button("Move") { move(to: mac) }
            Button("Cancel", role: .cancel) {}
        } message: { mac in
            Text("在 \(mac.name) 上新建一个同样的群：消息、话题和状态、笔记和共享文件夹都带过去，成员保留名字和头像。这里的群保持原样。")
        }
        .alert("Moved", isPresented: Binding(get: { carried != nil }, set: { if !$0 { carried = nil } }), presenting: carried) { _ in
            Button("OK", role: .cancel) {}
        } message: { text in Text(text) }
        .sheet(isPresented: Binding(get: { exported != nil }, set: { if !$0 { endExport() } })) {
            if let exported { ActivitySheet(items: [exported]) { endExport() } }
        }
    }

    private func pageWithLifecycle<V: View>(_ content: V) -> some View {
        content
        .task(id: app.connection.endpoint) {
            // What the room's reads hold of the user's is off the outbox.
            model.read = { [weak rooms = app.rooms] room, messages in rooms?.outbox.seen(room, messages) }
            model.clearedElsewhere = { [weak rooms = app.rooms, id = model.id] in rooms?.clearings.upTo(id) }
            model.tellCleared = { [weak rooms = app.rooms, id = model.id] in rooms?.cleared(id, upTo: $0) }
            // Retries on its members' failures that are over, as a reading the Mac answered says — asked after they
            // ended, not a copy kept on the phone — are let go, the card open or not (review #1243, #1251).
            // Driven by a callback rather than an observed property so unchanged polls do not invalidate the timeline.
            model.onConfirmed = { [weak rooms = app.rooms, mac = model.mac] at, seats in
                rooms?.retries.settle(mac: mac, seats: seats, askedAt: at)
            }
            // Opened, or another address: read whole first, then only what is new (RoomReads).
            model.readWhole()
            while !Task.isCancelled {
                // Read only from the Mac the room is on: another one shown has no such room (and its answer is not
                // this one's).
                // Members going back one after another: what is deleted first is seen so meanwhile, not only at the end.
                if app.rooms.deeds.running(model.id) { model.readWhole() }
                if app.profile?.fingerprint == model.mac {
                    await model.refresh(app.api)
                    await model.countOnly(app.macCall)
                }
                try? await Task.sleep(for: RoomPageModel.pollInterval)
            }
        }
        .modifier(ReadsWholeInFront(model: model))
        .onChange(of: model.onlyChanged) { _, why in
            guard let why else { return }
            model.choice.end()
            members = nil
            viewing = nil
            app.banner = why
            dismiss()
        }
        // Who is called what has changed (lead #4778): the cards and the page over this one were of the ones before.
        .onChange(of: model.membersMoved) { members = nil; onlyOf = nil }
        .modifier(HearsClearing(model: model))
        .onChange(of: model.clearedUpTo) { afterClearing() }
        // The Mac said a message of the user's back: the room read again, the message shown meanwhile.
        .onChange(of: app.rooms.said[model.id]?.last?.seq) { _, seq in
            if seq != nil, app.profile?.fingerprint == model.mac { Task { await model.readAgain(app.api) } }
        }
        // Asked to open somewhere (等你处理): once the room is there.
        .onChange(of: model.detail != nil, initial: true) { _, here in if here { openAsked() } }
        // Deleted, here or from another screen: back to the list.
        .onChange(of: model.gone) { _, gone in if gone { Task { await app.rooms.refresh(app.api) }; dismiss() } }
        .onDisappear {
            flightTask?.cancel()
            flight = nil
            model.sent = nil
            if only == nil, app.viewedRoom == model.id { app.viewedRoom = nil }
            OpenClock.end(model.id)
            Task { await app.rooms.refresh(app.api) }
        }
        // One member's alone: what the others say is still told of.
        .onAppear { if only == nil { app.viewedRoom = model.id }; OpenClock.mark(model.detail == nil ? "page appears, empty" : "page appears") }
    }

    private func pageWithPrimarySheets<V: View>(_ content: V, detail: RoomDetail?) -> some View {
        content
        // The user's own avatar, one for every room (user #495).
        .sheet(isPresented: $ownAvatar) { RoomAvatarPicker(model: model, handle: RoomSeat.you, initialLook: look).followsLook() }
        .sheet(item: $members) { asked in
            RoomMembersSheet(model: model, opening: asked.card, add: { adding = true }, mention: only == nil ? { mention($0) } : nil,
                             only: only == nil ? { showOnly($0, after: 0.45) } : nil).followsLook()
        }
        .sheet(isPresented: $adding) {
            let localSeated = Set(detail?.sessions.filter { !$0.isRemote }.compactMap(\.terminal) ?? [])
            let remoteSeated = Set(detail?.sessions.compactMap { s in s.remoteNodeName.flatMap { n in s.terminal.map { "\(n)|\($0)" } } } ?? [])
            RoomSessionsSheet(purpose: .add(room: model.id, seated: localSeated, seatedRemote: remoteSeated)) { _ in
                Task { await model.run(app.api) { _ in } }
            }
            .followsLook()
        }
        .sheet(isPresented: $editing) {
            editSheet(detail)
        }
    }

    private func editSheet(_ detail: RoomDetail?) -> some View {
        let mac = model.mac ?? app.profile?.fingerprint
        let globalQuiet = mac.map { app.rooms.settings.isShowing($0) ? app.rooms.settings.quietMentions : nil } ?? app.rooms.settings.quietMentions
        return RoomEditSheet(name: detail?.room.name ?? "", topic: detail?.room.topic ?? "", quiet: detail?.room.quietMode ?? .inherit, globalQuiet: globalQuiet) { name, topic, quiet in
            guard name != nil || topic != nil || quiet != nil else { return nil }
            let ok = await model.run(app.api) { try await $0.updateRoom(model.id, name: name, topic: topic, quiet: quiet) }
            return ok ? nil : (model.error ?? "Not connected to Mac")
        }
        .task {
            guard let api = model.here(app.api), let mac else { return }
            if !app.rooms.settings.isShowing(mac) || (app.rooms.settings.settings == nil && !app.rooms.settings.unsupported) {
                await app.rooms.settings.load(mac) { try await api.roomSettings() }
            }
        }
        .followsLook()
    }

    private func pageWithSecondarySheets<V: View>(_ content: V, detail: RoomDetail?) -> some View {
        content
        .sheet(isPresented: $notes) {
            RoomNotesSheet(notes: detail?.notes) { text in
                await model.run(app.api) { try await $0.setRoomNotes(model.id, text: text) }
            }
            .followsLook()
        }
        .sheet(isPresented: $board) {
            RoomBoardSheet(model: model) { n in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { openTopic = n }
            }
            .followsLook()
        }
        .sheet(isPresented: $files, onDismiss: { if let (path, ticket) = fileToShow { fileToShow = nil; showFile(path, ticket) } }) {
            RoomFilesSheet(mac: model.mac, room: model.id, folder: detail?.folder ?? "") { fileToShow = ($0, app.rooms.turn.ticket) }.followsLook()
        }
        .sheet(isPresented: $passwords) {
            PasswordsSheet(room: model.id, roomName: detail?.room.name).followsLook()
        }
        .sheet(isPresented: $searching) {
            RoomSearchPage(model: model, initial: Self.sampleScreen == "roomsearch" ? "接口" : "") { m in
                // Said in a topic only: not in the room's talk, its topic is where it is.
                if let n = m.topic, !m.alsoRoom { DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { openTopic = n } } else { Task { await model.reveal(m.seq, api: app.api) } }
            }
            .followsLook()
        }
        #if DEBUG
        // The sample screens' sheets, as taps would open them.
        .onAppear {
            // Once: back on the room from a page it opened, not opened again.
            guard DemoRooms.isDemo, !sampled else { return }
            sampled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { openSampleSheets() }
        }
        #endif
        .modifier(RoomDeedBoxes(model: model, name: detail?.room.name ?? "", export: carrying == nil ? { export() } : nil))
        .pixelBox(isPresented: $confirmDelete) {
            PixelBox(head: "Dissolve Room", tone: .red, message: "解散“\(detail?.room.name ?? "")”？房间、消息和共享文件夹一并删除。为这个房间新开的会话一起结束，对话记录留着可以恢复；原本就在跑的会话不受影响。",
                     actions: [.init(label: "Dissolve", role: .destructive) { Task { await model.delete(app.api) } }])
        }
    }

    /// The page under its bar and its sheets: the timeline, the box, what is laid over them, where they lead — a part of
    /// `body` of its own, which GitHub's slower Xcode could not type-check in time as one expression (CI run 49298582588,
    /// v1.5.14: "unable to type-check this expression in reasonable time").
    private func page(_ detail: RoomDetail?) -> some View {
        VStack(spacing: 0) {
            HairRule()
            // The connection, under the room's name as on the lists (lead #2490): once it has not been well for a second.
            if app.showsConnectionLine {
                ConnectionBanner().padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.xs)
            }
            // No word any more of sessions going back and forth without the user (§7, user #575): the Mac says none.
            // Nor on one member's page: they are the room's to see to.
            if only == nil, let detail {
                if detail.room.paused { pausedBanner }
                if !detail.ended.isEmpty { endedBanner(detail.ended) }
                if let says = RoomCarry.carriedBanner(detail.carried) { carriedBanner(says) }
            }
            if let carrying { carryingLine(carrying) }
            deedLine
            if let error = model.error {
                ErrorText(message: Binding(get: { model.error }, set: { model.error = $0 }))
                    .padding(.horizontal, Theme.Space.l).padding(.vertical, 6).id(error)
            }
            if let detail { timeline(detail) } else { Spacer(minLength: 0) }
        }
        // `#1572` in what is said, a link to it (lead #1582).
        .environment(\.roomRefs, refsKnown(detail))
        .modifier(RoomRefTaps { go(to: $0) })
        .background { ChristmasPageBackground() }
        .christmasTopAtmosphere()
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let detail, model.choice.picks != nil {
                RoomPickBar(model: model, detail: detail)
            } else if let detail, only == nil {
                RoomWriter(model: model, seats: detail.seats, writing: $writing) { model.send(into: app.rooms, api: app.api) }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { writerHeight = $0 }
            }
        }
        // Over the box too, so what flies from it is drawn whole (the Mac's #783: risen inside the timeline, it was cut).
        .overlay(alignment: .topLeading) { flying }
        .coordinateSpace(name: "roomPage")
        // The message answered stands out a moment as the box says whom it answers (user #995).
        .onChange(of: model.replyTo) { _, n in
            guard let n else { return }
            flash = n
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { if flash == n { flash = nil } }
        }
        .navigationBarTitleDisplayMode(.inline)
        .hidesTabBarWhenPushed(tabTitle == nil)
        .navigationDestination(item: $openTopic) { n in topicPage(n) }
        .modifier(RoomOnlyDestination(member: $onlyOf, room: model) { seq in leave(to: seq) { onlyOf = nil } })
        // The box's keyboard put away as a page goes over the room (user #2115): left up, the box got its focus back as
        // the room came back, the keyboard up over it and the box underneath.
        .onChange(of: openTopic) { _, n in if n == nil { topicFocus = nil } else { putKeyboardAway() } }
        .navigationDestination(isPresented: $topicList) { topicListPage }
        .onChange(of: topicList) { _, on in if on { putKeyboardAway() } }
        .environment(\.roomPictureZoom, pictureZoom)
        .environment(\.roomMac, model.mac)
        .fullScreenCover(item: $viewing) { set in
            if let detail = model.detail { RoomPictureViewer(set: set, mac: model.mac, room: detail.room.id, folder: detail.folder, zoom: pictureZoom).followsLook() }
        }
    }

    /// `member`'s messages alone, on a page over this one; `after`: once the sheet it was asked on is gone. As it was
    /// when the row or the card was drawn: its name another's since, said so (review #4777).
    private func showOnly(_ member: RoomMember, after: Double = 0) {
        putKeyboardAway()
        let show = { if let said = model.notStill(member) { app.banner = said } else { onlyOf = member } }
        if after == 0 { show() } else { DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: show) }
    }

    /// On one member's page: some of its messages to be chosen, or all.
    @ViewBuilder private var selectButton: some View {
        if model.choice.picks == nil {
            Button { model.choice.begin(call: app.macCall) } label: { if look.isClassic { Text("Select") } else { Text("Select").mono(15, weight: .medium) } }
                .tint(look.isClassic ? Theme.signal : Theme.ink)
                .disabled(model.shown.isEmpty || app.rooms.deeds.running(model.id))
        }
    }

    /// Also before a box that asks: over the keyboard its last buttons were under it.
    private func putKeyboardAway() {
        writing = false
        Keyboard.dismiss()
    }

    /// The numbers a `#n` may name here (lead #1582): up to the room's last, none of those known deleted.
    private func refsKnown(_ detail: RoomDetail?) -> RoomRefs.Known? {
        guard let detail else { return nil }
        return RoomRefs.Known(last: detail.room.lastSeq, deleted: (model.only?.gone ?? []).union(model.shown.lazy.filter(\.deleted).map(\.seq)), cleared: model.clearedUpTo)
    }

    /// What is being done to its messages, then what it came to, until it is put away.
    @ViewBuilder private var deedLine: some View {
        if let deed = app.rooms.deeds.of(model.id), app.profile?.fingerprint == model.mac {
            if deed.running {
                carryingLine(deed.kind.going(deed.seqs.count))
            } else if let says = deed.says {
                HStack(alignment: .top, spacing: 8) {
                    Text(says).font(.system(size: 13)).foregroundStyle(deed.failed ? Theme.failed : Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
                    Button { app.rooms.deeds.putAway(model.id) } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 15) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("close")
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, 8)
                .overlay(alignment: .bottom) { HairRule() }
            }
        }
    }

    /// Its messages were cleared, here or on another device: what was over them is put away, and what is said next is at
    /// the end, wherever the reader was.
    private func afterClearing() {
        if let set = viewing, set.items.contains(where: { RoomClear.gone($0.seq, model.clearedUpTo) }) { viewing = nil }
        if RoomClear.gone(topicFocus, model.clearedUpTo) { topicFocus = nil }
        flash = nil
        marks.keep = nil
        aboveFailed = false
        drawn = RoomDrawn()
        atEnd = true
        unseen = false
    }

    /// A topic's page, opened at the message a `#n` followed into it named; a `#n` there not in it goes by the room's page.
    private func topicPage(_ n: Int) -> some View {
        // From one member's page, the room's own goes there.
        RoomTopicPage(room: model, n: n, focus: topicFocus) { seq in if let leaveTo { leaveTo(seq) } else { leave(to: seq) { openTopic = nil } } }
        .followsLook()
    }

    /// The room's topics listed; a `#n` on a topic opened from there that is not in it goes by the room's page (review
    /// #1616), the list and the topic gone first.
    private var topicListPage: some View {
        RoomTopicListPage(model: model) { seq in leave(to: seq) { topicList = false } }
        .followsLook()
    }

    /// A `#n` of a page over the room's not on it: that page gone (`close`), then the room's page goes to it — counted
    /// now, so a `#n` tapped meanwhile is the one gone to (review #1696, #1727).
    private func leave(to seq: Int, close: () -> Void) {
        close()
        let jump = model.jump()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { if model.still(jump) { go(to: seq, jump: jump) } }
    }

    #if DEBUG
    /// What a sample screen opens on the room, as a tap would — a method of its own, not a closure in `body`, which
    /// GitHub's Xcode could not type-check in time with it there (CI run 49232703108).
    private func openSampleSheets() {
        switch DemoRooms.screen {
        case "roommembers", "roommembersremote": members = MembersRequest()
        case "roomcard": members = MembersRequest(card: "android")
        case "roomcardremote": members = MembersRequest(card: "linux-worker")
        case "roomturn", "roomturnfailed": members = MembersRequest(card: "daemon")
        case "roomcarriedcard": members = MembersRequest(card: "mac-app")
        case "roomavatar", "roomavatarclassic": members = MembersRequest(card: "daemon")
        // The user's own name and avatar (user #591).
        case "roomname": ownAvatar = true
        // A topic on its page (the Mac's #568): an open one, and a closed one.
        case "roomtopic", "roomtopicmention": openTopic = 34
        case "roomtopicclosed": openTopic = 31
        // One without a status (user #837): 设状态.
        case "roomtopicnostatus": openTopic = 36
        // The room's topics listed (user #833); narrowed to the tasks'; one opened from it.
        case "roomtopiclist", "roomtopicliststatus", "roomtopiclistopen", "roomchainlist": topicList = true
        // A chain of answers opened from its last answer (user #1493): the first one's page, all of it.
        case "roomchainopen": if let d = model.detail, let c = model.message(45) { openTopic = topicRoot(of: c, detail: d) }
        // A `#n` tapped (lead #1582): one in a topic, one in the room's talk.
        case "roomrefstopic": go(to: 41)
        case "roomrefsroom": go(to: 32)
        case "roomrefslist": topicList = true
        // The pictures large, paged through (user #813): on the first; on the second; zoomed.
        case "roompicture", "roompicturepage", "roompicturezoom":
            if let m = model.roomMessages.first(where: { $0.files.contains(where: RoomMessage.isPicture) }), let first = m.files.first(where: RoomMessage.isPicture) {
                viewing = RoomPictureSet.of(model.roomMessages, tapped: first, in: m, cwd: { model.detail?.cwd(of: $0) })
            }
        // Opened out of the last picture as a tap would (user #978), then closed into it, or paged back first.
        case "roompictureopen", "roompictureback":
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                if let m = model.roomMessages.last(where: { $0.files.contains(where: RoomMessage.isPicture) }), let last = m.files.last(where: RoomMessage.isPicture) {
                    openRoomPictures(RoomPictureSet.of(model.roomMessages, tapped: last, in: m, cwd: { model.detail?.cwd(of: $0) }), into: $viewing)
                }
            }
        // The talk where topics are: a closed one's line, a foot, a reply sent to the room as well.
        case "roomtopics": model.focus = 33
        case "roomswipe": model.focus = 38
        // Answered, then said (user #995): 回复 … slides in and the message answered stands out; the message
        // flies from the box to its row.
        case "roomsend":
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { model.replyTo = 38 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { model.demoSend("好，我先把 PROCESS-NAME 的规则去掉，再拉一次配置。") }
        // Review #1078: the room has it before the Mac's answer, and another's after it; two said at once.
        case "roomsendslow":
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let seq = model.demoSend("好，我先把 PROCESS-NAME 的规则去掉。", receipt: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.demoSend("收到。", from: "daemon") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { model.demoReceipt(seq) }
            }
        case "roomsendtwo":
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                model.demoSend("第一条。")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { model.demoSend("第二条，紧跟着。") }
            }
        // Sent and not on the Mac yet (batch2-send.md): one Sending, one Not Sent with the Mac's reason.
        case "roomsending":
            app.rooms.outbox.demo([
                RoomOutgoing(room: model.id, text: "好，我先把 PROCESS-NAME 的规则去掉，再拉一次配置。", at: Date().addingTimeInterval(-30), state: .notSent, why: "文件超过 25 MB，没有发出"),
                RoomOutgoing(room: model.id, text: "拉好了告诉我。", at: Date()),
            ])
        case "roomadd", "roomaddpeers": adding = true
        case "roomnotes": notes = true
        case "roomboard": board = true
        case "roomfiles": files = true
        case "roompasswords": passwords = true
        case "roomsearch": searching = true
        // A picture named in a member's words, from its folder (§9.3), brought into view.
        case "roomtextfiles": DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { model.focus = 39 }
        // What the room's `+` picks, waiting above the box: a photo, a file of this phone's, the Mac's file and folder.
        case "roomattach":
            // Typed in full: the line GitHub's Xcode stopped at (CI run 49232703108).
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 120))
            let photo: Data = renderer.jpegData(withCompressionQuality: 0.9) { (ctx: UIGraphicsImageRendererContext) in
                UIColor.systemTeal.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
                UIColor.systemOrange.setFill()
                ctx.fill(CGRect(x: 30, y: 40, width: 60, height: 50))
            }
            Task {
                await model.attach([UploadFile(name: "photo.jpg", type: "image/jpeg", data: photo), UploadFile(name: "report.pdf", type: "application/pdf", data: Data("%PDF-1.4".utf8))]).value
                model.attach(mac: [MacPick(path: "/Users/demo/Projects/web/src/login.ts", isFolder: false), MacPick(path: "/Users/demo/Projects/web/docs", isFolder: true)])
                model.draft += "看下这几个"
            }
        default: break
        }
    }
    #endif

    /// Search and Members, at the top of the room's menu.
    @ViewBuilder private func findItems(_ detail: RoomDetail?) -> some View {
        Section {
            Button("Search", systemImage: "magnifyingglass") { searching = true }
            // As many as the members page lists, as the faces under the name count them: not the user (user #3113).
            Button(detail.map { "Members · \($0.sessions.count)" } ?? "Members", systemImage: "person.2") { members = MembersRequest() }
        }
    }

    /// What the room's menu holds under Search and Members.
    @ViewBuilder private func roomItems(_ detail: RoomDetail?) -> some View {
        if detail?.room.paused == true {
            Button("Resume", systemImage: "play") { Task { await model.run(app.api) { try await $0.updateRoom(model.id, paused: false) } } }
        } else {
            Button("Pause", systemImage: "pause") { Task { await model.run(app.api) { try await $0.updateRoom(model.id, paused: true) } } }
        }
        Button(detail?.notes == nil ? "Notes" : "Notes ·", systemImage: "pin") { notes = true }
        Button(detail.map { $0.openTasks > 0 ? "Board · \($0.openTasks)" : "Board" } ?? "Board", systemImage: "square.grid.3x1.below.line.grid.1x2") { board = true }
        Button("Files", systemImage: "folder") { files = true }
        Button("Passwords", systemImage: "key") { passwords = true }
        Button("Add Sessions…", systemImage: "plus") { adding = true }
        Button("Channel Settings…", systemImage: "slider.horizontal.3") { editing = true }
        // To another paired Mac, as a new room; this one is left as it is (user #328, #330).
        if !app.otherMacs.isEmpty {
            Menu("Move to Node", systemImage: "arrow.right.square") {
                ForEach(app.otherMacs, id: \.fingerprint) { mac in Button(mac.name) { moveTarget = mac } }
            }
            .disabled(carrying != nil)
        }
        Button("Export…", systemImage: "square.and.arrow.up") { export() }.disabled(carrying != nil)
        // Dissolved by the service at `endsAt` (dispatch-rooms/phones.md §2); the date taken away here.
        if detail?.room.endsAt != nil {
            Button("Cancel Auto-Dissolve", systemImage: "hourglass") { Task { await model.run(app.api) { try await $0.cancelAutoDissolve(model.id) } } }
        }
        // 解散 (user #230); not the 调度台, which goes with the dispatch turned off on the Mac.
        if detail?.room.desk != true {
            Section {
                clearItem
                Button("Dissolve Room…", systemImage: "trash", role: .destructive) { confirmDelete = true }
            }
        } else {
            Section { clearItem }
        }
    }

    /// All that was said, the room kept (user #4555); not while messages of it are being deleted or recalled.
    private var clearItem: some View {
        Button("Clear Messages…", systemImage: "eraser", role: .destructive) { putKeyboardAway(); model.askClear(call: app.macCall) }
            .disabled(app.rooms.deeds.running(model.id))
    }

    /// The name and the members' faces under it, the bar's own title (not Title Menu): a tap, the members (user #3113).
    private func membersTitle(_ detail: RoomDetail?) -> some View {
        Button { members = MembersRequest() } label: { titleButton(detail) }
            .buttonStyle(.plain)
            .disabled(detail == nil)
            .accessibilityHint("成员")
    }

    /// The room: its name, and under it its members' faces and what matters most of them (user #3113; how many
    /// sessions while none is seated), whether it is paused, when it is dissolved. `menu`: the name is the room's
    /// menu's button (Title Menu), a ⌄ beside it.
    private func titleButton(_ detail: RoomDetail?, menu: Bool = false) -> some View {
        VStack(spacing: 1) {
            HStack(spacing: 3) {
                Text(tabTitle ?? detail?.room.name ?? "Room")
                    .font(.headline).foregroundStyle(Theme.ink).lineLimit(1)
                if menu {
                    if look.isClassic { Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary) }
                    else { PixelIconView(icon: .chevronDown, tier: .micro, color: Theme.secondaryInk) }
                }
            }
            if let detail {
                if let endsAt = detail.room.endsAt {
                    // `23 分钟后解散`, said again every minute.
                    TimelineView(.everyMinute) { tick in titleLine(detail, endsAt: endsAt, now: tick.date) }
                } else {
                    titleLine(detail, endsAt: nil, now: .now)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// The widest the room's menu's button may be, between the back button and the topics one (lead #3321): a menu's
    /// label is laid out as wide as it would be, not as wide as the bar lets it, so it is told. The back button ends
    /// 60pt in, further where the window's controls are in the corner (an iPad, #3379); the topics button takes up to
    /// 84pt and 9pt a digit of its count (the largest text, measured on an SE); 8pt apart from each. Nil until measured.
    private func titleMenuWidth(_ detail: RoomDetail?) -> CGFloat? {
        guard bar.width > 0 else { return nil }
        var trailing: CGFloat = 68
        if RoomTopicEntry.load(topicEntry).bar, let detail {
            let open = RoomTopicList.badge(detail).open
            trailing = 92 + (open > 0 ? 9 * CGFloat(String(open).count) : 0)
        }
        return max(bar.width - (68 + bar.corner) - trailing, 0)
    }

    /// Under the name: as much as the bar has room for, never without the pause nor the time (lead #3321).
    private func titleLine(_ detail: RoomDetail, endsAt: Int64?, now: Date) -> some View {
        let seats = detail.strip
        let ways = RoomTitleLine.ways(seats: seats, sessions: detail.sessions.count, paused: detail.room.paused,
                                      life: endsAt.map { RoomLifetime.says(endsAt: $0, now: now) },
                                      lifeShort: endsAt.map { RoomLifetime.saysShort(endsAt: $0, now: now) })
        return RoomTitleLineView(seats: seats, ways: ways).mono(11).foregroundStyle(.secondary)
    }

    /// Messages are written and not handed over (§2 暂停).
    private var pausedBanner: some View {
        HStack(spacing: 10) {
            SeatStateMark(state: .waiting)
            Text("房间已暂停。消息照写，不投递。").font(.system(size: 13)).foregroundStyle(Theme.ink).frame(maxWidth: .infinity, alignment: .leading)
            Button { Task { await model.run(app.api) { try await $0.updateRoom(model.id, paused: false) } } } label: { ButtonWord("Resume") }
                .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 8)
        .background(Theme.waiting.opacity(0.14))
        .overlay(alignment: .bottom) { HairRule() }
    }

    /// Members whose sessions have ended (Mac RoomsPage `needs`): resumed with the same session in the same folder, the
    /// seat kept. Who could not be says why, in the page's error line; the banner goes when their seats are back.
    private func endedBanner(_ ended: [RoomSeat]) -> some View {
        HStack(spacing: 10) {
            SeatStateMark(state: .exited)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(ended.map { "@" + $0.handle }.joined(separator: " ")) 的会话已经结束。").font(.system(size: 13)).foregroundStyle(Theme.ink).lineLimit(2)
                Text("用同一个会话、同一个目录恢复，席位不变。").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { resumeEnded() } label: {
                if resuming { PixelSpinner(color: Theme.base, classicSmall: true) } else { ButtonWord(ended.count > 1 ? "Resume All" : "Resume") }
            }
            .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
            .disabled(resuming)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 8)
        .background(Theme.secondaryInk.opacity(0.10))
        .overlay(alignment: .bottom) { HairRule() }
    }

    /// Members brought with the room from another node: no Resume, a session of this node given from their cards.
    private func carriedBanner(_ says: String) -> some View {
        HStack(spacing: 10) {
            LookGlyph(glyph: "↘", symbol: "arrow.down.right.square", size: 14).foregroundStyle(Theme.secondaryInk)
            Text(says).font(.system(size: 13)).foregroundStyle(Theme.ink).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 8)
        .background(Theme.secondaryInk.opacity(0.10))
        .overlay(alignment: .bottom) { HairRule() }
    }

    private func carryingLine(_ says: String) -> some View {
        HStack(spacing: 8) {
            PixelSpinner(color: Theme.secondaryInk, classicSmall: true)
            Text(says).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, 6)
    }

    /// Exported here, imported there, the bytes only in this phone's memory on the way; the room here is not touched.
    private func move(to mac: ServerProfile) {
        guard let api = model.here(app.api), carrying == nil else { return }
        let name = model.detail?.room.name ?? ""
        carrying = "正在把“\(name)”搬到 \(mac.name)…"
        Task {
            do {
                let archive = try await api.exportRoom(model.id)
                let done = try await app.onOtherMac(mac.fingerprint) { try await $0.importRoom(archive) }
                carried = RoomCarry.imported(done, at: mac.name)
            } catch {
                model.error = "搬到 \(mac.name) 失败：\(error.localizedDescription)"
            }
            carrying = nil
        }
    }

    /// The archive handed to the share sheet, from a folder of its own under this phone's temporary files.
    private func export() {
        guard let api = model.here(app.api), carrying == nil else { return }
        let name = model.detail?.room.name ?? ""
        carrying = "正在导出“\(name)”…"
        Task {
            do {
                let archive = try await api.exportRoom(model.id)
                let folder = FileManager.default.temporaryDirectory.appending(path: "room-export-\(UUID().uuidString)")
                // In use until the share sheet is done (`endExport`): Settings › Storage leaves it (review #1116).
                PhoneStorage.hold(folder)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let file = folder.appending(path: RoomCarry.archiveName(name))
                    try archive.write(to: file, options: [.atomic, .completeFileProtection])
                    exported = file
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    PhoneStorage.release(folder)
                    throw error
                }
            } catch {
                model.error = "导出失败：\(error.localizedDescription)"
            }
            carrying = nil
        }
    }

    private func endExport() {
        if let exported {
            try? FileManager.default.removeItem(at: exported.deletingLastPathComponent())
            PhoneStorage.release(exported.deletingLastPathComponent())
        }
        exported = nil
    }

    private func resumeEnded() {
        guard !resuming else { return }
        resuming = true
        Task {
            var failed: String?
            _ = await model.run(app.api) { failed = try await $0.resumeEnded(in: model.id).says }
            if let failed { model.error = failed }
            resuming = false
        }
    }

    private func timeline(_ detail: RoomDetail) -> some View {
        let messages = model.shown(with: app.rooms.said[model.id] ?? [])
        // What the user sent that the Mac has not said back yet: at the end, as the user's own (batch2-send.md) —
        // for the Mac in use only.
        let waiting = only == nil && app.profile?.fingerprint == model.mac ? app.rooms.outbox.items.filter { $0.room == model.id && $0.inRoom } : []
        let outgoing = Dictionary(waiting.map { ($0.shownSeq, $0) }, uniquingKeysWith: { a, _ in a })
        // A topic's foot, or its closed line, keeps the next message from running on under it.
        // On one member's page each message is as it is, a closed topic's too.
        let topics = only == nil ? detail.topics.filter { $0.value.shows } : [:]
        // A topic's replies and the answers said in the room, one foot under the message (user #724).
        let threads = only != nil ? [:] : RoomThread.of(messages, topics: topics, readSeq: model.seenAtOpen ?? detail.room.readSeq)
        let all = RoomRow.rows(messages + waiting.map(\.standIn), apart: Set(topics.keys).union(threads.keys))
        // The last rows only (user #617: 点开群聊要等 1 到 2 秒): laying out the 200 the Mac sends held the push up.
        let range = drawn.range(in: all)
        let rows = Array(all[range])
        let hidden = range.lowerBound
        let picks = model.choice.picks
        // What a row does is of who was called what when it was drawn: a tap that comes after that changed does nothing
        // (lead #4780) — its name may be another's.
        let mark = model.membersMoved
        let stands = { model.membersMoved == mark }
        // Neither chosen nor deleted while that is being done to others.
        let busy = app.rooms.deeds.running(model.id)
        // After a jump: those after the last one drawn, the newest not on the page.
        let below = all.count - range.upperBound
        OpenClock.mark("timeline built, \(rows.count) of \(all.count) rows")
        let handles = RoomText.handles(of: detail.seats)
        // The room's beginning is on the page: its first message, or none yet.
        let atStart = messages.isEmpty || model.atStart
        // All of it drawn and the room's beginning not on the page: the top reached reads the page above (lead #3112).
        let readsAbove = !atStart && app.api != nil && !model.noneAbove
        // Then the first row's foot is kept: the page above come, its day or its name may go, the one before it there.
        let footRow = hidden == 0 && readsAbove ? rows.first?.id : nil
        return ScrollViewReader { proxy in
            timelineOverlays(
                timelineEvents(
                    timelineScroll(detail: detail, messages: messages, all: all, rows: rows, hidden: hidden, below: below,
                                   readsAbove: readsAbove, atStart: atStart, outgoing: outgoing, topics: topics,
                                   threads: threads, handles: handles, picks: picks, stands: stands, busy: busy,
                                   footRow: footRow, proxy: proxy),
                    detail: detail, all: all, below: below, picks: picks, proxy: proxy),
                rows: rows, picks: picks, proxy: proxy)
        }
    }

    private func timelineScroll(detail: RoomDetail, messages: [RoomMessage], all: [RoomRow], rows: [RoomRow], hidden: Int,
                                below: Int, readsAbove: Bool, atStart: Bool, outgoing: [Int: RoomOutgoing],
                                topics: [Int: RoomTopicInfo], threads: [Int: RoomThread], handles: Set<String>,
                                picks: RoomPicks?, stands: @escaping () -> Bool, busy: Bool, footRow: Int?,
                                proxy: ScrollViewProxy) -> some View {
        ScrollView {
            // Not lazy (2026-11-24, user: 白屏bug): a lazy stack guesses the heights of rows it has not drawn,
            // and a jump to its end as the keyboard came up landed past what was drawn — an empty screen
            // until it was dragged. What is drawn is laid out whole, the end where it is; but only the last
            // ones at first, more as the top comes near, or a message jumped to and those around it (`RoomDrawn`).
            VStack(alignment: .leading, spacing: 0) {
                if hidden > 0 || readsAbove {
                    // Scrolled near the top of what is drawn: the rows above it (all drawn: the page above read
                    // first, `readAbove`), the row that was first put back where it was on screen once they are
                    // laid out (`keepReading`; its top is this one's bottom).
                    // Not the row that was first scrolled to the top (#3406, review #3404, #3408): that moved the
                    // screen by up to `nearTop`, and, done before the rows were laid out, let the next batch come
                    // at once and land a hundred rows on. Not the end (review #3418, #3419): a message come at it
                    // meanwhile moved what was read by its height, and the screen, at the end on the way, followed
                    // it there.
                    // Near: the batches put back so far, so that one more, the top still near, is another change;
                    // not near before the page has settled at its end (review #3402: at the top within its first
                    // moments, the page stayed at 40, nothing changing once it settled), nor while one is put back.
                    // Not drawn under the user's finger (iOS 18): put back then, the drag's own place came back a
                    // moment later; asked again once it is lifted. Nor while a message jumped to is brought to
                    // the middle: put back, the jump was undone.
                    // Measured off the main actor (review #3438): only what is seen, and what the page had when
                    // drawn, taken by value; whether to draw is asked in `action`, on the main actor.
                    Color.clear.frame(height: 1)
                        .onGeometryChange(for: TopNear.self) { [batches, settled, nearTop = Self.nearTop] g in
                            let y = g.frame(in: .named("roomTimeline")).maxY
                            return TopNear(y: y > -nearTop ? y : nil, batches: batches, settled: settled)
                        } action: { near in
                            marks.near = near.y != nil
                            guard let y = near.y else { if aboveFailed { aboveFailed = false }; return }
                            guard settled, marks.drawsNow, let first = rows.first?.id else { return }
                            guard hidden > 0 else { return readAbove(count: rows.count, first: first) }
                            guard !marks.held else { marks.waits = true; return }
                            keepPlace(first, y, foot: false)
                            drawn.above()
                        }
                } else if atStart, only == nil {
                    RoomOpening(detail: detail)
                }
                if rows.isEmpty { if let talk = model.only { RoomOnlyEmpty(talk: talk, failed: model.error != nil) { await model.refresh(app.api) } } else { empty(detail) } }
                ForEach(rows) { row in
                    timelineRow(row, detail: detail, messages: messages, outgoing: outgoing, topics: topics,
                                threads: threads, handles: handles, picks: picks, stands: stands, busy: busy,
                                footRow: footRow, proxy: proxy)
                }
                // Those answering now (#1045, the Mac's #543).
                if below == 0 {
                    if only == nil { RoomTypingRows(seats: detail.typing) { if stands() { openCard($0) } } }
                } else {
                    // The bottom of what is drawn come near: those after it. Under what is read, which stays.
                    Color.clear.frame(height: 1)
                        .onGeometryChange(for: TopNear.self) { [batches, settled, reach = visibleHeight + Self.nearBottom] g in
                            let y = g.frame(in: .named("roomTimeline")).minY
                            return TopNear(y: y < reach ? y : nil, batches: batches, settled: settled)
                        } action: { near in
                            guard near.y != nil, settled, marks.drawsNow else { return }
                            drawn.below(in: all)
                        }
                }
                Color.clear.frame(height: 8).id("end").reportsListEnd(in: "roomTimeline")
                    .onAppear {
                        OpenClock.mark("timeline laid out")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { settled = true }
                        DispatchQueue.main.async { OpenClock.mark("timeline on screen") }
                    }
            }
        }
        .coordinateSpace(name: "roomTimeline")
        .modifier(FingerOnScroll { held in
            marks.held = held
            // Put back under the finger, the drag undid it: asked again once it is lifted.
            if held, marks.keep != nil { marks.keep = nil; marks.waits = true }
            if !held, marks.waits { marks.waits = false; batches += 1 }
        })
        .environment(\.roomTimelineHeight, visibleHeight)
        .background(GeometryReader { g in Color.clear.onAppear { visibleHeight = g.size.height }.onChange(of: g.size.height) { _, h in visibleHeight = h } })
    }

    @ViewBuilder
    private func timelineRow(_ row: RoomRow, detail: RoomDetail, messages: [RoomMessage], outgoing: [Int: RoomOutgoing],
                             topics: [Int: RoomTopicInfo], threads: [Int: RoomThread], handles: Set<String>,
                             picks: RoomPicks?, stands: @escaping () -> Bool, busy: Bool, footRow: Int?,
                             proxy: ScrollViewProxy) -> some View {
        let m = row.message
        if m.topic == nil, let info = topics[m.seq], let closed = info.closed {
            // Closed (user #573 C): the message and its replies one line, what it came to; a tap opens it.
            VStack(alignment: .leading, spacing: 0) {
                if row.newDay { RoomDayLine(date: m.date) }
                RoomTopicClosedLine(root: m, info: info, conclusion: closed.text, detail: detail) { openTopic = m.seq }
            }
            .modifier(RoomPickRow(message: m, on: picks.map { $0.seqs.contains(m.seq) }, sight: sight) { if stands() { pick(m.seq) } })
            .background { keptMark(row.id, foot: row.id == footRow, proxy: proxy) }
            .id(row.id)
        } else {
            let waitingOne = outgoing[row.id]
            RoomMessageRow(row: row, detail: detail, handles: handles,
                           quoted: row.message.replyTo.flatMap { model.message($0) },
                           forMe: row.message.to.contains(RoomSeat.you) && row.message.seq > (model.seenAtOpen ?? .max) && !seenForMe.contains(m.seq),
                           flashing: flash == row.id,
                           openCard: { if stands() { openCard($0) } },
                           reply: waitingOne != nil || picks != nil || only != nil ? nil : { guard stands() else { return }; model.replyTo = row.message.seq; writing = true },
                           mention: { if stands() { mention($0) } },
                           openFile: { showFile($0) },
                           jump: { seq in if let leaveTo { leaveTo(seq); return }; Task { if let said = await model.reveal(seq, api: app.api) { app.banner = said } } },
                           poke: { handles in Task { if stands() { await model.poke(handles, api: app.api) } } },
                           delete: busy ? nil : { guard stands() else { return }; putKeyboardAway(); model.ask([$0.seq], call: app.macCall) },
                           select: busy ? nil : { guard stands() else { return }; model.choice.begin($0.seq, call: app.macCall); putKeyboardAway() },
                           only: only == nil ? { if stands() { showOnly(RoomMember($0, in: detail)) } } : nil,
                           topic: threads[m.seq],
                           fromTopic: m.alsoRoom || only != nil ? m.topic.map { n in RoomTopicWords.title(model.message(n), n: n, detail: detail) } : nil,
                           openTopic: { openTopic = $0 },
                           topicOf: { topicRoot(of: $0, detail: detail) },
                           viewPicture: { openRoomPictures(RoomPictureSet.of(messages, tapped: $1, in: $0, cwd: detail.cwd(of:)), into: $viewing) },
                           seen: { _ = seenForMe.insert(m.seq) },
                           outgoing: waitingOne, rooms: app.rooms, edit: { model.edit($0, in: app.rooms); writing = true })
                .modifier(RoomPickRow(message: m, on: picks.map { $0.seqs.contains(m.seq) }, sight: sight) { if stands() { pick(m.seq) } })
                .opacity(flight?.row.id == row.id ? 0 : 1)
                .background {
                    if flight?.row.id == row.id {
                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("roomPage")) } action: { flight?.lands = $0 }
                    }
                    keptMark(row.id, foot: row.id == footRow, proxy: proxy)
                }
                .id(row.id)
        }
    }

    private func timelineEvents<V: View>(_ content: V, detail: RoomDetail, all: [RoomRow], below: Int,
                                         picks: RoomPicks?, proxy: ScrollViewProxy) -> some View {
        content
        .onPreferenceChange(ListEndY.self) { endY in
            // Where the end is on the way to a row put back, not where the user is (review #3418).
            guard marks.keep == nil else { return }
            // The end of what is drawn is not the timeline's while there is more below it.
            let now = below == 0 && (visibleHeight == 0 || endY <= visibleHeight + 40)
            if now != atEnd {
                atEnd = now
                if now, drawn != RoomDrawn() { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { restAtEnd(proxy) } }
            }
            if now { unseen = false }
        }
        .modifier(TimelineAnchor(newest: below == 0))
        .scrollDismissesKeyboard(.interactively)
        // A message at the end — the user's own waiting row too: in view.
        .onChange(of: all.last?.id) { had, now in
            // One member's newest deleted: none came, what is read stays where it is.
            if only != nil, let had, now.map({ $0 < had }) ?? true { return }
            // The first to come, the page laid out without them (one member's): at the newest once they are too.
            if had == nil, Date() >= marks.quietUntil { openAtNewest(proxy) }
            else if below > 0, all.last?.message.from == RoomSeat.you { toNewest(proxy) }
            else if atEnd || all.last?.message.from == RoomSeat.you { marks.keep = nil; withAnimation(nil) { proxy.scrollTo("end", anchor: .bottom) } } else { unseen = true }
            land(all)
        }
        // Started over: at the newest, as the page opens.
        .onChange(of: model.restarts) {
            flash = nil
            aboveFailed = false
            openAtNewest(proxy)
        }
        // The Mac's answer after the room had it, or with another's message after it (review #1078): by its seq.
        .onChange(of: model.sent) { land(all) }
        .onChange(of: model.focus) { _, seq in
            guard let seq else { return }
            marks.keep = nil
            marks.quietUntil = .now + 0.8
            // Landed near the top, it is drawn above once the jump is in: nothing else moves then (review #3489).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85) { batches += 1 }
            // With those around it, if it is not drawn or too near an edge of what is.
            drawn.bring(seq, in: all)
            if drawn.last != nil { atEnd = false }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(seq, anchor: .center) }
                flash = seq
                model.focus = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { if flash == seq { flash = nil } }
            }
        }
        // One more answering at the end, the end in sight: it stays there. The box taking the keyboard: the end
        // kept above it (at the end when it came up: the keyboard itself takes the end out of sight). Neither while
        // a message jumped to lands (#3112: the search closed, the box took its focus back with the page still at
        // its end, and the hit was scrolled back off).
        .onChange(of: detail.typing.map(\.handle)) { _, now in
            if atEnd, !now.isEmpty, !marks.held { DispatchQueue.main.async { if !marks.held { followEnd(proxy, animated: true) } } }
        }
        // The bar under those being chosen, in the box's place: the end kept in sight too.
        .onChange(of: picks != nil) { if atEnd { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { followEnd(proxy, animated: false) } } }
        .onChange(of: writing) { _, on in if on && atEnd { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { followEnd(proxy, animated: false) } } }
    }

    private func timelineOverlays<V: View>(_ content: V, rows: [RoomRow], picks: RoomPicks?, proxy: ScrollViewProxy) -> some View {
        content
        // Over the timeline, not in it: in it, its height moved what is read.
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if model.readingAbove || aboveFailed { ReadingAbove(failed: aboveFailed) }
                if picks != nil { RoomSelectToHere(model: model, sight: sight, up: true) }
            }
            .padding(.top, 8)
        }
        .overlay(alignment: .bottom) { if picks != nil { RoomSelectToHere(model: model, sight: sight, up: false).padding(.bottom, 8) } }
        .overlay(alignment: .bottomTrailing) {
            ZStack {
                if !atEnd && !rows.isEmpty {
                    LatestButton(unseen: unseen) {
                        unseen = false
                        if drawn == RoomDrawn() { marks.keep = nil; withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo("end", anchor: .bottom) } } else { toNewest(proxy) }
                    }
                    .padding(.trailing, Theme.Space.l)
                }
            }
            .animation(.easeOut(duration: 0.15), value: atEnd)
        }
    }

    /// Chosen or not any more; as many as go at once are: said so.
    private func pick(_ seq: Int) {
        if let said = model.choice.toggle(seq) { app.banner = said }
    }

    /// Back at the newest from a message jumped to, or from far up: only the last ones drawn again, as the page opened.
    private func toNewest(_ proxy: ScrollViewProxy) {
        marks.keep = nil
        drawn.newest()
        // Once they are laid out.
        DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) }
    }

    /// As the page opens; once more when all of it is laid out.
    private func openAtNewest(_ proxy: ScrollViewProxy) {
        atEnd = true
        unseen = false
        toNewest(proxy)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { if !marks.held { followEnd(proxy, animated: false) } }
    }

    /// Scrolled down to the end and resting there: what was drawn on the way is let go of.
    private func restAtEnd(_ proxy: ScrollViewProxy) {
        guard atEnd, drawn != RoomDrawn(), !marks.held, marks.drawsNow else { return }
        toNewest(proxy)
    }

    /// To the end, no jump landing.
    private func followEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard Date() >= marks.quietUntil else { return }
        if animated { withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) } } else { proxy.scrollTo("end", anchor: .bottom) }
    }

    /// The page above read, all that is here drawn; drawn from at once, the top still near. Counted as many as are drawn
    /// first: counted past them (a last batch asked for more than were left), the page put above drew those at once,
    /// not put back, and the screen jumped by as many rows (#3112). Come, the first row's foot is put back where it was
    /// first: its day or its name gone, the one before it there, what is under it had moved up by as much. One read at a
    /// time: asked again as the top moves, it is let be. Failed: said, and not read again until the top has gone and
    /// come near again (asked as the top moves, it was read again and again). Failed with the top gone already (review
    /// #3540): not said, so that the top come near again reads at once (said, it was read only the second time).
    private func readAbove(count: Int, first: Int) {
        guard !model.readingAbove, !aboveFailed else { return }
        if drawn.rows != count { drawn.rows = count }
        Task {
            switch await model.readAbove(api: app.api) {
            case .read:
                if let foot = marks.foot, foot.row == first { keepPlace(first, foot.y, foot: true) } else { batches += 1 }
            case .failed: if marks.near { aboveFailed = true }
            case .noMore, .skipped: break
            }
        }
    }

    /// A row to be put back where it is on screen (its top, or its foot) once what changes above it is laid out; then
    /// counted (`keepReading`). Not put back, the row not moving: counted all the same.
    private func keepPlace(_ row: Int, _ y: CGFloat, foot: Bool) {
        marks.keep = (row, y, foot)
        marks.tries = 0
        marks.round += 1
        let round = marks.round
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if marks.round == round, marks.keep != nil { marks.keep = nil; batches += 1 } }
    }

    /// Where the row to be put back is on screen, as it moves; where the first row's foot is, all drawn (`foot`);
    /// nothing on the others.
    @ViewBuilder private func keptMark(_ id: Int, foot: Bool, proxy: ScrollViewProxy) -> some View {
        if marks.keep?.row == id {
            Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("roomTimeline")) } action: { keepReading(id, $0, proxy: proxy) }
        } else if foot {
            Color.clear.onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("roomTimeline")).maxY } action: { marks.foot = (id, $0) }
        }
    }

    /// A batch drawn above, laid out: the row that was first put back where it was on screen, so the rows under the top
    /// of the screen are where they were, whatever their heights and whatever came at the end meanwhile (#3406, review
    /// #3419). Then counted, the top still near drawing the next; given up after a few tries, as it is or not.
    private func keepReading(_ id: Int, _ frame: CGRect, proxy: ScrollViewProxy) {
        guard let keep = marks.keep, keep.row == id else { return }
        let room = visibleHeight - frame.height
        let top = keep.foot ? keep.y - frame.height : keep.y
        if abs(frame.minY - top) < 1 || marks.tries >= 3 || abs(room) < 1 {
            // Counted on the next turn, nothing drawn in the pass it landed in: a batch drawn then, the top still near
            // (the page above come, nothing added under the sentinel), was put back and undone a moment later (#3112).
            marks.keep = nil
            marks.landing = true
            DispatchQueue.main.async { marks.landing = false; batches += 1 }
            return
        }
        marks.tries += 1
        // Its top to `top`: its point at `a` of its height on the screen's at `a` of its.
        proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: top / room))
    }

    /// The message just sent, once the room has its row.
    private func land(_ rows: [RoomRow]) {
        guard let sent = model.sent, let row = rows.last(where: { $0.id == sent }) else { return }
        fly(row)
    }

    /// The user's message, from over the box to its row; none where motion is turned down. A flight sent after it takes
    /// its place; each ends only its own (review #1078), and leaving the page ends it.
    private func fly(_ row: RoomRow) {
        model.sent = nil
        guard !reduceMotion else { return }
        let next = Flight(row: row)
        flightTask?.cancel()
        flight = next
        flightTask = Task { @MainActor in
            // Drawn where it starts once its row is laid out (what it lands on), then sent on its way.
            for _ in 0..<10 where flight?.id == next.id && flight?.lands == nil { try? await Task.sleep(for: .milliseconds(16)) }
            guard !Task.isCancelled, flight?.id == next.id else { return }
            guard flight?.lands != nil else { flight = nil; return }
            withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) { flight?.landed = true }
            try? await Task.sleep(for: .milliseconds(420))
            if !Task.isCancelled, flight?.id == next.id { flight = nil }
        }
    }

    @ViewBuilder private var flying: some View {
        if let flight, let lands = flight.lands, let detail = model.detail {
            RoomMessageRow(row: flight.row, detail: detail, handles: RoomText.handles(of: detail.seats), quoted: flight.row.message.replyTo.flatMap { model.message($0) },
                           forMe: false, flashing: false, openCard: { _ in }, reply: nil, mention: { _ in }, openFile: { _ in }, jump: { _ in },
                           poke: { _ in }, delete: nil)
                .frame(width: lands.width, alignment: .topLeading)
                .scaleEffect(flight.landed ? 1 : 0.94, anchor: .bottomLeading)
                .opacity(flight.landed ? 1 : 0.4)
                .offset(x: lands.minX, y: flight.landed ? lands.minY : lands.minY + writerHeight * 0.7)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func empty(_ detail: RoomDetail) -> some View {
        let first = detail.sessions.first?.handle
        return VStack(spacing: 10) {
            if let first {
                Text("写一句并用 @ 指定收件人，例如：\n@\(first) 现在在做什么").font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
            } else {
                Text("房间里还没有会话。点右上角 ⋯ 里的 Add Sessions，把正在运行的会话拉进来。").font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40)
        .padding(.vertical, 24)
    }

    /// 话题 N on the bar (user #833): the topics going on; a dot when one the user follows has news.
    private func topicsButton(_ detail: RoomDetail) -> some View {
        let badge = RoomTopicList.badge(detail)
        return Button { topicList = true } label: {
            HStack(spacing: look.isClassic ? 3 : 4) {
                if look.isClassic {
                    Image(systemName: "bubble.left.and.text.bubble.right")
                } else {
                    PixelIconView(icon: .topics, tier: .bar)
                }
                if badge.open > 0 { Text(verbatim: "\(badge.open)").font(.system(size: 13, weight: .semibold, design: look.isClassic ? .default : .monospaced)).monospacedDigit() }
            }
            .overlay(alignment: .topTrailing) {
                if badge.news { PixelDot(color: Theme.signal, size: look.isClassic ? 7 : 5).offset(x: 5, y: -2) }
            }
        }
        .accessibilityLabel("话题 \(badge.open)")
        .accessibilityValue(badge.news ? "有新回复" : "")
    }

    /// The topic a message's talk is in (user #782): its own where it is a topic of its own (review #1857), the one it
    /// is said in, the chain of answers it is in (user #1493: opened from any of them, the first one's) — as far as the
    /// page goes (`RoomChains.opened`); the page then takes the service's `root`.
    private func topicRoot(of m: RoomMessage, detail: RoomDetail) -> Int {
        RoomChains.opened(m, in: detail) { model.message($0) }
    }

    /// A `#n` tapped (lead #1582): the message where it is — in its topic, the topic's page opened at it; in the room's
    /// talk, scrolled to, the pages above read first. One the room does not have says so.
    /// Only the last `#n` asked for goes on (review #1696): `jump`, the one counted when it was asked, if not now.
    private func go(to seq: Int, jump: Int? = nil) {
        if let leaveTo { return leaveTo(seq) }
        let jump = jump ?? model.jump(), api = app.api
        Task {
            let found = await model.find(seq, api: api)
            guard model.still(jump) else { return }
            switch found {
            case .failed: app.banner = "没能读到 #\(seq)，稍后再试"
            case .cleared: app.banner = RoomClear.wentWith(seq)
            case .none: app.banner = "没有 #\(seq) 这条消息"
            case .message(let m) where m.deleted: app.banner = "#\(seq) 已删除"
            case .message(let m):
                if let topic = m.topic, !m.alsoRoom {
                    topicFocus = seq
                    openTopic = topic
                } else if let said = await model.reveal(seq, api: api, jump: jump) {
                    app.banner = said
                }
            }
        }
    }

    /// Where 等你处理 asked the page to open, once.
    private func openAsked() {
        guard let open = opening else { return }
        opening = nil
        // A message in a topic (a pushed mention's `topic`, lead #1662): the topic's page opened at it, not the room's
        // talk searched for it.
        if let seq = open.seq, open.topic == nil || open.topic == seq { Task { if let said = await model.reveal(seq, api: app.api) { app.banner = said } } }
        if let card = open.card { members = MembersRequest(card: card) }
        // Once the room has come in: a push during its own is lost.
        if let topic = open.topic {
            if let seq = open.seq, seq != topic { topicFocus = seq }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { openTopic = topic }
        }
    }

    /// A file by where it is on the Mac — one a message came with from outside the shared folder, or any `Show in
    /// Files`: the folder it is in, on the Files page.
    /// `ticket`: the Mac's as it was asked for (review #4620); nil: now.
    private func showFile(_ path: String, _ ticket: Int? = nil) {
        if model.isHere { app.showInFiles(MacPath.parent(path) ?? path, ticket: ticket) }
    }

    /// A face or a name tapped, in a message or answering now: the user's own opens the choice of their avatar (user
    /// #495), a member's its card.
    private func openCard(_ handle: String) {
        if handle == RoomSeat.you { ownAvatar = true } else { members = MembersRequest(card: handle) }
    }

    /// The sample screen asked for; nil with a real Mac.
    private static var sampleScreen: String? {
        #if DEBUG
        return DemoRooms.isDemo ? DemoRooms.screen : nil
        #else
        return nil
        #endif
    }

    /// `@name` put at the end of what is being written.
    private func mention(_ handle: String) {
        guard handle != RoomSeat.you else { return }
        let draft = model.draft
        model.draft = draft + (draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? "" : " ") + "@\(handle) "
        writing = true
    }
}

/// Hears of a clearing from what else is read of the Mac (its list, another page): at once, not at the page's next read.
struct HearsClearing: ViewModifier {
    let model: RoomPageModel
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.onChange(of: app.rooms.clearings.upTo(model.id), initial: true) { _, upTo in
            if app.profile?.fingerprint == model.mac { model.cleared(upTo) }
        }
    }
}

/// What is asked before the room is cleared, or messages of it deleted or recalled; and what the page does once one of
/// them ended (`RoomDeeds`). Everything asked is as it was when the box opened: the Mac, the room, the messages.
private struct RoomDeedBoxes: ViewModifier {
    let model: RoomPageModel
    let name: String
    /// Nil: the room is being exported or moved now.
    let export: (() -> Void)?
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        @Bindable var choice = model.choice
        content
            .pixelBox(item: $choice.asking) { asking in
                let clears = asking.kind == .clear
                let yes = asking.offers.map { kind in
                    PixelBox.Action(label: kind.word, role: .destructive) { model.confirm(asking, kind, with: app.rooms.deeds) }
                }
                return PixelBox(head: asking.head, tone: .red, message: clears ? RoomClear.question(name) + "\n\n" + asking.says : asking.says,
                                cancel: clears ? "Cancel" : "取消",
                                actions: yes + (clears ? export.map { [.init(label: "Export First…", run: $0)] } ?? [] : []))
            }
            .onChange(of: app.rooms.deeds.of(model.id), initial: true) { _, deed in
                guard deed?.running == false, app.profile?.fingerprint == model.mac else { return }
                let call = app.macCall
                Task { await model.ended(deed, call: call, in: app.rooms) }
            }
    }
}

/// Under the messages while some are being chosen (user #4561), in the box's place: how many, and the three things done
/// to one, done to them all. While one is done its button turns and none can be pressed.
private struct RoomPickBar: View {
    let model: RoomPageModel
    let detail: RoomDetail
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let choice = model.choice, chosen = choice.chosen, want = Set(chosen)
        let here = model.shown.filter { want.contains($0.seq) }
        let deed = app.rooms.deeds.of(model.id).flatMap { $0.running ? $0 : nil }
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Text(verbatim: "已选 \(chosen.count) 条").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.ink)
                if choice.reading { PixelSpinner(color: Theme.secondaryInk, classicSmall: true) }
                Spacer(minLength: 0)
                if choice.offersAll {
                    Group {
                        if (choice.picks?.left ?? 0) == 0, let total = model.only?.total, total > 0, chosen.count >= total {
                            Button("全不选") { choice.selectNone() }
                        } else {
                            Button("全选") { let call = app.macCall; Task { if let said = await choice.selectAll(call: call) { app.banner = said } } }
                        }
                    }
                    .font(.system(size: 15)).tint(look.isClassic ? Theme.signal : Theme.ink).disabled(choice.reading || deed != nil)
                }
                Button("取消") { choice.end() }.font(.system(size: 15)).tint(look.isClassic ? Theme.signal : Theme.ink)
            }
            // One under another where they do not fit side by side: each word whole.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons(chosen, here, deed) }
                VStack(alignment: .leading, spacing: 8) { buttons(chosen, here, deed) }
            }
            if chosen.count > RoomPicks.mostRecalled { Text(RoomPicks.tooManyToRecall).font(.system(size: 12)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { Theme.base.ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) { HairRule() }
    }

    private func buttons(_ chosen: [Int], _ here: [RoomMessage], _ deed: RoomDeed?) -> some View {
        ForEach(RoomDeedKind.ofMessages, id: \.self) { kind in
            Button { model.ask(chosen, kind, call: app.macCall) } label: {
                HStack(spacing: 6) {
                    if deed?.kind == kind { PixelSpinner(color: Theme.secondaryInk, classicSmall: true) }
                    ButtonWord(kind.word).fixedSize()
                }
            }
            .buttonStyle(SquareButtonStyle(destructive: true, expand: false))
            .disabled(deed != nil || model.choice.reading || !RoomPicks.offers(kind, here, unseen: chosen.count - here.count, in: detail))
        }
    }
}

/// Which of the messages that can be chosen are in sight, while some are being chosen: the first and the last. Kept
/// apart from the page, which is not drawn again as they change.
@MainActor @Observable
final class RoomSight {
    private(set) var top: Int?
    private(set) var bottom: Int?
    @ObservationIgnored private var seen: Set<Int> = []
    @ObservationIgnored private var waits = false

    func mark(_ seq: Int, _ on: Bool) {
        if on { seen.insert(seq) } else { seen.remove(seq) }
        guard !waits else { return }
        waits = true
        // Once for all the rows of one move.
        DispatchQueue.main.async { [self] in
            waits = false
            if top != seen.min() { top = seen.min() }
            if bottom != seen.max() { bottom = seen.max() }
        }
    }
}

/// 「选到这里」 (user #4742, as WeChat's): the first message chosen scrolled out of sight, all from it to the one at this
/// edge of the screen — the top one's when scrolled `up` from it, the bottom one's when down.
private struct RoomSelectToHere: View {
    let model: RoomPageModel
    let sight: RoomSight
    let up: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if let first = model.choice.first, let top = sight.top, let bottom = sight.bottom, up ? bottom < first : top > first,
           model.choice.reaches(up ? top : bottom), !app.rooms.deeds.running(model.id) {
            Button {
                let call = app.macCall
                Task { if let said = await model.choice.select(to: up ? top : bottom, call: call) { app.banner = said } }
            } label: {
                HStack(spacing: 5) {
                    LookGlyph(glyph: up ? "↑" : "↓", symbol: up ? "arrow.up.to.line" : "arrow.down.to.line", size: 13)
                    Text("选到这里").font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(Theme.signal)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .grounded(Theme.panel, radius: 16)
                .framed(Theme.line, radius: 16)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Over one member's messages: whose they are, and how many.
private struct RoomOnlyTitle: View {
    let handle: String
    let talk: RoomOnly?

    var body: some View {
        VStack(spacing: 1) {
            Text(handle == RoomSeat.you ? "只看我的消息" : "只看 @\(handle)").font(.headline).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
            if let total = talk?.total { Text(verbatim: "共 \(total) 条").mono(11).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct RoomOnlyEmpty: View {
    let talk: RoomOnly
    let failed: Bool
    let again: () async -> Void
    @Environment(\.interfaceLook) private var look
    /// It has been a while: `Retry`, though the page asks again by itself.
    @State private var long = false
    @State private var asking = false

    var body: some View {
        Group {
            if talk.unsupported { Text("这个群所在那台 Mac 的服务版本较旧，不能只看一个成员的消息，请先更新") }
            else if talk.loaded, !talk.isSeeking { Text("还没有消息") }
            else {
                VStack(spacing: 12) {
                    HStack(spacing: 8) { PixelSpinner(color: Theme.secondaryInk); Text("正在读取") }
                    if failed || long {
                        Button { asking = true; Task { await again(); asking = false } } label: { ButtonWord("Retry") }
                            .buttonStyle(SquareButtonStyle(expand: false)).disabled(asking)
                    }
                }
                .task { try? await Task.sleep(for: .seconds(5)); if !Task.isCancelled { long = true } }
            }
        }
        .font(.system(size: 13)).foregroundStyle(Theme.inkDim).multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.horizontal, 40).padding(.vertical, 40)
    }
}

/// One member's messages alone, on a page over the room's or over a topic's; `leave`: a `#n` tapped there.
struct RoomOnlyDestination: ViewModifier {
    @Binding var member: RoomMember?
    let room: RoomPageModel
    let leave: (Int) -> Void
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.navigationDestination(item: $member) { RoomPage(only: $0, of: room, leave: leave).followsLook() }
            // It may have closed for a name that is another's: opened again from a topic, which reads no room, it is
            // to be of who has the name now.
            .onChange(of: member) { _, now in if now == nil { Task { await room.refresh(app.api) } } }
    }
}

/// A message while some are being chosen: a tap anywhere on it chooses it or not, and does nothing else. `on` nil: none
/// are being chosen, the message as it is.
private struct RoomPickRow: ViewModifier {
    let message: RoomMessage
    let on: Bool?
    let sight: RoomSight
    let toggle: () -> Void
    @Environment(\.roomTimelineHeight) private var screen

    func body(content: Content) -> some View {
        let can = RoomPicks.can(message)
        HStack(spacing: 0) {
            if let on {
                RoomPickMark(on: on).opacity(can ? 1 : 0).padding(.leading, 12).frame(width: 34, alignment: .leading)
            }
            content.accessibilityHidden(on != nil)
        }
        .background(on == true && can ? Theme.signal.opacity(0.08) : Color.clear)
        .background {
            if on != nil, can {
                // In sight: half of it, or of what fits.
                Color.clear
                    .onGeometryChange(for: Bool.self) { [screen] g in
                        let f = g.frame(in: .named("roomTimeline")), shown = min(f.maxY, screen) - max(f.minY, 0)
                        return shown > 0 && shown >= min(f.height, screen) / 2
                    } action: { sight.mark(message.seq, $0) }
                    .onDisappear { sight.mark(message.seq, false) }
            }
        }
        .overlay {
            // Over the message: its links, pictures and topic are not opened meanwhile.
            if let on {
                Button { if can { toggle() } } label: { Color.clear.contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .disabled(!can)
                    .accessibilityLabel(can ? "\(RoomWords.who(message.from))：\(message.text.prefix(80))" : "这条消息已删除")
                    .accessibilityAddTraits(on && can ? .isSelected : [])
            }
        }
    }
}

/// The mark beside a message while some are being chosen: ticked or empty.
private struct RoomPickMark: View {
    let on: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).foregroundStyle(on ? Theme.signal : Theme.secondaryInk)
        } else {
            Rectangle().fill(on ? Theme.signal : Color.clear).overlay { Rectangle().strokeBorder(on ? Theme.signal : Theme.secondaryInk, lineWidth: 1) }
                .overlay { if on { Text("✓").font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(Theme.base) } }
                .frame(width: 18, height: 18)
        }
    }
}

/// A line across with the day in it, over the first row of a day.
struct RoomDayLine: View {
    let date: Date

    var body: some View {
        HStack(spacing: 10) {
            HairRule()
            Text(RoomWords.day(date)).mono(11.5).foregroundStyle(Theme.inkDim).fixedSize()
            HairRule()
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 0)
    }
}

/// One message of the timeline (design v2): face, name, agent, time — and in `# 全部` its task's tag — on one line;
/// the quote of what it answers; what it says, whole, in Markdown; and on the user's own message for others, how
/// many have read it.
struct RoomMessageRow: View {
    let row: RoomRow
    let detail: RoomDetail
    let handles: Set<String>
    /// The message it answers, wherever the page has it.
    let quoted: RoomMessage?
    /// It names the user and came after what the user had seen: marked amber (amber is what waits for you).
    let forMe: Bool
    /// Just brought into view (a search's hit, a quote tapped): marked for a moment.
    let flashing: Bool
    let openCard: (String) -> Void
    /// nil: no Reply in its menu (a topic's page: its box answers the topic).
    let reply: (() -> Void)?
    let mention: (String) -> Void
    /// A file a message came with, by where it is on the node.
    let openFile: (String) -> Void
    /// The message a quote stands for, brought into view.
    let jump: (Int) -> Void
    /// 戳一下: what still waits for these busy members given to them now.
    let poke: ([String]) -> Void
    /// 删除消息 (user #278): asks first.
    let delete: ((RoomMessage) -> Void)?
    /// Several to delete or recall together (user #4561), this one first.
    var select: ((RoomMessage) -> Void)? = nil
    /// Its writer's messages alone (user #4742); nil: they are already.
    var only: ((String) -> Void)? = nil
    /// Its topic, under it when answered (the Mac's #568); a reply sent to the room as well names the topic it came
    /// from; `openTopic` opens one by the message it hangs from (nil: on a topic's own page).
    var topic: RoomThread? = nil
    /// On a topic's page, the message it hangs from: an answer to it is not quoted there (all of them are).
    var threadRoot: Int? = nil
    /// On a topic's page, said in the room too (an answer there, or a reply sent there as well): marked 群里.
    var inRoom = false
    var fromTopic: String? = nil
    var openTopic: ((Int) -> Void)? = nil
    /// The topic 在话题里回复 opens for it: its own, or up its quotes to the first (user #782).
    var topicOf: ((RoomMessage) -> Int)? = nil
    /// A picture tapped, by its path: the room's viewer (user #813).
    var viewPicture: ((_ message: RoomMessage, _ path: String) -> Void)? = nil
    /// Marked `forMe` and on the screen two seconds: seen, its amber fades (user #991).
    var seen: (() -> Void)? = nil
    /// Sent and not said back by the Mac yet (batch2-send.md): its foot says how it goes; Retry and Delete.
    var outgoing: RoomOutgoing? = nil
    var rooms: RoomsStore? = nil
    /// One the Mac refused, back in the box.
    var edit: ((RoomOutgoing) -> Void)? = nil
    @Environment(\.interfaceLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// A long message opened whole (user #280: 发送的消息太长的话可以折叠).
    @State private var expanded = false
    /// Dragged to the left to answer it, as Telegram's (user #991), iOS 18 on (`RoomReplyPan`) — back to nothing when
    /// the drag ends however it does (review #1071: cut short by the system too).
    @State private var panned = ReplySwipe()
    /// When a sideways drag was last let go.
    @State private var pullSeen = PullSeen()
    /// `-uiDemoScreen roomswipe`: held pulled.
    @State private var held: CGFloat = 0
    @Environment(\.activeHoliday) private var activeHoliday
    private var swipe: CGFloat { panned.offset + held }
    private static let swipeAnswers = ReplySwipe.answers

    private static let faceSide: CGFloat = 30
    /// Folded to this many lines when longer.
    private static let foldLines = 12

    var body: some View {
        let m = row.message
        let seat = detail.seat(m.from)
        VStack(alignment: .leading, spacing: 0) {
            if row.newDay { day(m.date) }
            HStack(alignment: .top, spacing: 10) {
                if row.continues {
                    Color.clear.frame(width: Self.faceSide, height: 1)
                } else {
                    // The user's own face opens the choice of their avatar (user #495); a member's, its card.
                    Button { openCard(m.from) } label: { RoomFaceView(seat: seat, handle: m.from, side: Self.faceSide) }
                        .buttonStyle(.plain).padding(.top, 2)
                }
                VStack(alignment: .leading, spacing: 3) {
                    if !row.continues { head(m, seat) }
                    // Under the same name as the message before it: its `Aside` stands on a line of its own.
                    if row.continues, m.aside { asideTag }
                    if row.continues, m.relayed { relayedTag }
                    if let title = fromTopic, let n = m.topic, let openTopic { RoomFromTopicLine(title: title) { openTopic(n) } }
                    if row.continues, inRoom { roomTag }
                    if let n = m.replyTo, n != threadRoot { quote(n) }
                    said(m, own: m.from == RoomSeat.you, seat: seat)
                    if let outgoing { RoomOutgoingFoot(outgoing: outgoing, rooms: rooms, edit: edit) } else { readers(m) }
                    if let topic, let openTopic { RoomTopicFoot(info: topic, detail: detail) { openTopic(m.seq) } }
                }
            }
            .offset(x: swipe)
            .padding(.horizontal, 14)
            .padding(.top, row.continues ? (look.isClassic ? 3 : 2) : (activeHoliday.decorationsActive ? 15 : 12))
            .padding(.bottom, 2)
            .overlay(alignment: .trailing) { if swipe < 0 { swipeArrow } }
            // Following the finger as it is; let go, it springs back.
            .animation(panned.sideways == true ? nil : reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.75), value: swipe)
            .contentShape(Rectangle())
            .replySwipe(enabled: canSwipe, changed: { panned.follow($0) }) { at in
                let answers = canSwipe && at.map { panned.answers(at: $0) } == true
                if panned.sideways == true { pullSeen.endedAt = Date() }
                panned = ReplySwipe()
                if answers { reply?() }
            }
            .sensoryFeedback(.impact(weight: .light), trigger: swipe <= -Self.swipeAnswers) { _, now in now }
            #if DEBUG
            // `-uiDemoScreen roomswipe`: the last message pulled past where it answers, held there.
            .onAppear {
                if DemoRooms.isDemo, UserDefaults.standard.string(forKey: "uiDemoScreen") == "roomswipe", m.seq == 38 { held = -Self.swipeAnswers - 6 }
            }
            #endif
            .background { rowHighlight }
            .overlay(alignment: .leading) {
                Theme.waiting.frame(width: 3)
                    .opacity(forMe ? 1 : 0)
                    .animation(forMe ? nil : .easeOut(duration: 0.8), value: forMe)
                    .allowsHitTesting(false)
            }
            .modifier(SeenAfter(on: forMe && seen != nil, seconds: 2) { seen?() })
            .geometryGroup()
        }
    }

    private var rowHighlight: some View {
        (flashing ? Theme.signal.opacity(0.14) : forMe && look.isClassic ? Theme.waiting.opacity(0.09) : Color.clear)
            .animation(flashing ? nil : .easeOut(duration: 0.4), value: flashing)
            .animation(forMe ? nil : .easeOut(duration: 0.8), value: forMe)
    }

    /// Pulled sideways now, or let go a moment ago: the picture or file the drag began on does not open as it ends.
    private var swiping: Bool {
        panned.sideways == true || pullSeen.endedAt.map { Date().timeIntervalSince($0) < 0.5 } == true
    }

    /// Answered by a drag: not a deleted message, nor where there is no Reply.
    private var canSwipe: Bool { reply != nil && !row.message.deleted }

    /// Shown as the message is pulled: the reply arrow, coming in with the pull, full at `swipeAnswers`.
    private var swipeArrow: some View {
        let part = min(1, -swipe / Self.swipeAnswers)
        return Group {
            if look.isClassic {
                Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(Circle().fill(part >= 1 ? Theme.signal : Theme.inkDim.opacity(0.6)))
            } else {
                PixelIconView(icon: .reply, tier: .bar, color: part >= 1 ? Theme.signal : Theme.inkDim)
                    .frame(width: 30, height: 30)
            }
        }
        .scaleEffect(0.6 + 0.4 * part)
        .opacity(Double(part))
        .padding(.trailing, 12)
        .accessibilityHidden(true)
    }

    /// What a message says, with its files, on a block of its own as wide as it is (user #487, #498, #644, as on the
    /// Mac): in the classic look round, the user's own on a light tint of the accent; in the pixel look square, a step
    /// off the page, the user's own a step further (docs/ui-v0.md §9.2).
    /// The message's `.contextMenu` lives here on the bubble (before `.offset`/`.animation`/`.replySwipe`, sibling to
    /// `readers` and `RoomMessageFiles`) with an explicit `.contextMenuPreview` shape so iOS 18/26 anchors it reliably
    /// instead of falling back to `(0, 0)` during layout churn (user #5687).
    @ViewBuilder private func said(_ m: RoomMessage, own: Bool, seat: RoomSeat?) -> some View {
        let classic = look.isClassic
        let h: CGFloat = classic ? 11 : 10
        let v: CGFloat = classic ? 7 : 6
        let radius: CGFloat = classic ? Theme.Radius.card : 0
        let previewShape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        // With the files it came with, those its words name (a picture by its path, a Markdown link's file),
        // read from where its writer works (§9.3, user #934).
        let cwd = detail.cwd(of: m.from)
        let files = RoomTextFiles.shown(under: m, cwd: cwd)
        if files.isEmpty {
            saidWords(m)
                .padding(.horizontal, h).padding(.vertical, v)
                .background { bubbleFill(own: own, classic: classic) }
                .contentShape(Rectangle())
                .contentShape(.contextMenuPreview, previewShape)
                .contextMenu { messageMenu(m, seat: seat) }
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let hasWords = m.deleted || !m.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let attachmentOnly = RoomTextFiles.isAttachmentOnly(m.text, files: files, cwd: cwd)
            VStack(alignment: .leading, spacing: 0) {
                if hasWords {
                    saidWords(m)
                        .padding(.horizontal, h).padding(.top, v).padding(.bottom, 3)
                        .background { bubbleFill(own: own, classic: classic) }
                        .contentShape(Rectangle())
                        .contentShape(.contextMenuPreview, previewShape)
                        .contextMenu { messageMenu(m, seat: seat) }
                }
                RoomMessageFiles(room: detail.room.id, folder: detail.folder, paths: files, seq: m.seq,
                                 showInFiles: openFile, viewPicture: viewPicture.map { view in { view(m, $0) } },
                                 swiping: { swiping }, hasExtraMenu: attachmentOnly,
                                 extraMenu: { messageMenu(m, seat: seat) })
                    .padding(.horizontal, h).padding(.top, hasWords ? 0 : v).padding(.bottom, v)
            }
            .background { bubbleFill(own: own, classic: classic) }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func saidWords(_ m: RoomMessage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if m.deleted {
                Text("这条消息已删除").font(.system(size: 14)).italic().foregroundStyle(Theme.inkDim)
            } else {
                let long = RoomMessage.isLong(m.text, lines: Self.foldLines)
                RoomSaidText(text: m.text, handles: handles, look: look, fold: long && !expanded ? Self.foldLines : nil)
                    .opacity(m.rewound ? 0.55 : 1)
                if m.rewound {
                    Text("已退回 · 它退回到这之前了，不记得说过这条").font(.system(size: 12)).foregroundStyle(Theme.inkDim)
                }
                if long {
                    Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                        Text(expanded ? "收起" : "展开全文").font(.system(size: 13)).foregroundStyle(Theme.signal)
                            .padding(.vertical, 2).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private func bubbleFill(own: Bool, classic: Bool) -> some View {
        if classic { RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(own ? Theme.said : Theme.panel) }
        else { Rectangle().fill(own ? Theme.said : Theme.panel) }
    }

    @ViewBuilder private func messageMenu(_ m: RoomMessage, seat: RoomSeat?) -> some View {
        if let outgoing {
            // Not on the Mac yet: its words, sent again, or taken off the phone.
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = m.text }
            if outgoing.state == .notSent { Button("Retry", systemImage: "arrow.clockwise") { rooms?.retry(outgoing.cid) } }
            if outgoing.canEdit, let edit { Button("Edit", systemImage: "pencil") { edit(outgoing) } }
            Button("Delete", systemImage: "trash", role: .destructive) { rooms?.outbox.remove(outgoing.cid) }
        } else {
            if !m.deleted, let reply { Button("Reply", systemImage: "arrowshape.turn.up.left") { reply() } }
            // Its talk on a page of its own (the Mac's #568): the topic it is in, or one hanging from it.
            if !m.deleted, let openTopic { Button("在话题里回复", systemImage: "bubble.left.and.text.bubble.right") { openTopic(topicOf?(m) ?? m.topic ?? m.seq) } }
            if m.from != RoomSeat.you, seat?.here == true { Button("Mention", systemImage: "at") { mention(m.from) } }
            if let only { Button(m.from == RoomSeat.you ? "只看我的消息" : "只看 TA 的消息", systemImage: "line.3.horizontal.decrease.circle") { only(m.from) } }
            if !m.deleted {
                Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = m.text }
                if let select { Button("Select", systemImage: "checkmark.circle") { select(m) } }
                if let delete {
                    Divider()
                    Button("删除消息…", systemImage: "trash", role: .destructive) { delete(m) }
                }
            }
        }
    }

    /// A line across with the day in it: `今天`, `昨天`, `11月24日`.
    private func day(_ date: Date) -> some View { RoomDayLine(date: date) }

    /// Who and when, nothing more (2026-11-22, user: 聊天中的信息展示能不能精简一些): the agent is the picture beside the
    /// name; the model, the folder and the mode are on the card.
    private func head(_ m: RoomMessage, _ seat: RoomSeat?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Button { openCard(m.from) } label: {
                Text(RoomWords.who(m.from)).font(.system(size: look.isClassic ? 15 : 14, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(nameColor(seat)).lineLimit(1)
            }
            .buttonStyle(.plain)
            if let agent = seat?.card?.agent, !agent.isEmpty { RoomAgentMark(agent: agent) }
            // Its answer beside its turn (`/btw`, docs/chatroom-v0.md §13).
            if m.aside { asideTag }
            // Not posted by it: the last thing it said in its terminal, posted for it (user #586).
            if m.relayed { relayedTag }
            if inRoom { roomTag }
            if let openTopic, let about = detail.statusTopic(of: m) { statusTag(about, open: openTopic) }
            Text(RoomWords.time(m.date)).mono(11.5).foregroundStyle(Theme.inkDim)
        }
    }

    private var asideTag: some View { tag("Aside") }

    /// `Channel` (user #725, #5333): on a topic's page, this one is in the channel's talk as well.
    private var roomTag: some View { tag(RoomTopicList.channelBadge) }

    /// 「转自终端」: its turn ended with nothing said in the room, and this is what it last said in its terminal (the Mac's).
    private var relayedTag: some View { tag("转自终端") }

    /// A word beside a name, in the look of `Aside`.
    private func tag(_ word: String) -> some View {
        Group {
            if look.isClassic {
                Text(word).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondaryInk)
                    .padding(.horizontal, 6).padding(.vertical, 1.5).background(Theme.panel, in: Capsule())
            } else {
                Text("[\(word)]").mono(10.5, weight: .medium).foregroundStyle(Theme.secondaryInk)
            }
        }
        .fixedSize()
        .accessibilityLabel(word)
    }

    /// The name in the face's colour in the classic look (as a chat's names are); ink in the pixel one.
    private func nameColor(_ seat: RoomSeat?) -> Color {
        guard look.isClassic else { return Theme.ink }
        // The ground of its chosen emoji, else its face's.
        if let classic = seat?.avatar?.classic { return Color(light: classic.rgb(dark: false), dark: classic.rgb(dark: true)) }
        guard let face = seat?.face else { return Theme.ink }
        return Color(light: face.rgb(dark: false), dark: face.rgb(dark: true))
    }

    /// Said in the room about a topic with a status (user #837): `↗ 标题`; a tap opens that topic.
    private func statusTag(_ about: (n: Int, title: String), open: @escaping (Int) -> Void) -> some View {
        Button { open(about.n) } label: {
            Text("↗ " + about.title).font(.system(size: 11, weight: .medium, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(Theme.secondaryInk).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: 150, alignment: .leading)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .grounded(look.isClassic ? Theme.panel : Color.clear, radius: 4)
                .framed(Theme.line, radius: look.isClassic ? 4 : 0)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel("打开话题 " + about.title)
    }

    /// What it answers in one line: its author and its first words, as Markdown, a size under the message's own (user
    /// #789: the words had no size of their own and were drawn at the body's 17, bigger than the message); a tap
    /// brings it into view.
    private static let quoteSize: CGFloat = 14
    private func quote(_ n: Int) -> some View {
        Button { jump(n) } label: {
            HStack(spacing: 6) {
                if look.isClassic { Theme.line.frame(width: 2, height: 14) } else { Text("┌").font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.inkDim) }
                if let quoted, quoted.deleted {
                    (Text(RoomWords.who(quoted.from) + "：").font(.system(size: Self.quoteSize, weight: .semibold)) + Text("已删除").font(.system(size: Self.quoteSize)).italic())
                        .foregroundStyle(.secondary).lineLimit(1)
                } else if let quoted {
                    (Text(RoomWords.who(quoted.from) + "：").font(.system(size: Self.quoteSize, weight: .semibold)) + Text(RoomWords.preview(RoomRow.quoteLine(quoted.text), size: Self.quoteSize)).font(.system(size: Self.quoteSize)))
                        .foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(verbatim: "#\(n)").mono(12).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("回复 \(quoted.map { RoomWords.who($0.from) } ?? "#\(n)")")
    }

    /// On the user's own message for others: `2/3 已读`, at its foot on the right; a long press says who has and who
    /// has not, and where the message stands for each.
    @ViewBuilder private func readers(_ m: RoomMessage) -> some View {
        let who = RoomReaders.of(m, in: detail)
        if who.total > 0 {
            let lines = Dictionary(RoomReceiptLine.lines(m, in: detail).map { ($0.handle, $0) }, uniquingKeysWith: { a, _ in a })
            let failed = who.unread.contains { lines[$0]?.failed == true }
            let waiting = m.from == RoomSeat.you
                ? (detail.receipts[m.seq] ?? [:]).filter { $0.value == .sent || $0.value == .queued }.keys.sorted() : []
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if !waiting.isEmpty {
                    Button { poke(waiting) } label: {
                        Text("戳一下").mono(11).foregroundStyle(Theme.signal)
                            .padding(.vertical, 2).padding(.horizontal, 6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("戳一下 " + waiting.map { "@\($0)" }.joined(separator: " "))
                }
                Text(who.word).mono(11).foregroundStyle(failed ? Theme.failed : who.unread.isEmpty ? Theme.inkDim : Theme.secondaryInk)
                    .padding(.vertical, 2).padding(.leading, 12)
                    .contentShape(Rectangle())
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
                    .contextMenu {
                        ForEach(who.read, id: \.self) { h in Text("✓ \(h) 已读") }
                        ForEach(who.unread, id: \.self) { h in
                            if let line = lines[h] { Text("\(line.tick) \(h) · \(ClassicWords.word(line.word, in: look))") } else { Text("○ \(h) 未读") }
                        }
                    }
                    .accessibilityLabel(who.word)
            }
        }
    }
}

/// The box the user writes in: the `@name` being typed offers the members, a reply says what it answers. Beside it
/// `+` (`RoomAttachMenu`, as the terminal's simple view has it, user #924); what is picked waits above the box.
private struct RoomWriter: View {
    let model: RoomPageModel
    let seats: [RoomSeat]
    @Binding var writing: Bool
    @State private var pending: [String] = []
    let send: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var model = model
        let offers = RoomMention.query(model.draft).map { RoomMention.offers($0, seats: seats) } ?? []
        VStack(alignment: .leading, spacing: 6) {
            if !offers.isEmpty { RoomMentionPicker(offers: offers, seats: seats) { model.draft = RoomMention.complete(model.draft, with: $0) } }
            if let n = model.replyTo { replying(n).transition(.move(edge: .bottom).combined(with: .opacity)) }
            if model.sendError != nil { ErrorText(message: $model.sendError) }
            RoomAttachmentStrip(model: model)
            HStack(alignment: .bottom, spacing: 6) {
                RoomAttachMenu(model: model, room: model.id, seats: seats, writing: $writing)
                // UIKit's text view, as the terminal's reply box has: its Paste takes a picture off the clipboard, which
                // becomes one of the message's files (user #458: 群聊消息框手机上不能直接粘贴图).
                ReplyTextView(prompt: placeholder, text: $model.draft, pending: $pending, focused: $writing, lines: 1...6,
                              onImages: model.attachmentRoom == 0 ? nil : { images in model.attach(pasted: images) })
                    .padding(.vertical, 7)
                Button(action: send) {
                    if look.isClassic {
                        Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
                    } else {
                        PixelIconView(icon: .send, tier: .bar)
                    }
                }
                .buttonStyle(SquareIconButtonStyle(active: model.canSend, side: 34))
                .disabled(!model.canSend)
                .accessibilityLabel("Send")
            }
            .padding(.leading, 4)
            .padding(.trailing, 3)
            .padding(.vertical, 3)
            .grounded(look.isClassic ? Theme.panel : Color.clear, radius: look.isClassic ? 21 : 0)
            .christmasSnowdrift(radius: 21, compact: true)
            .framed(Theme.line, radius: look.isClassic ? 21 : 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.vertical, Theme.Space.s)
        // 回复 … slides in over the box (user #995).
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.8), value: model.replyTo)
        .background(alignment: .top) {
            VStack(spacing: 0) { Theme.line.frame(height: 1); Theme.base }.ignoresSafeArea(.container, edges: .bottom)
        }
    }

    /// Where what is written goes: `发消息到 T3 登录接口…`, or to the room.
    private var placeholder: String {
        // The dispatch desk: what the user says is for the dispatch, with no `@`.
        if model.detail?.room.desk == true { return "跟调度说要做什么…" }
        return "发消息到 \(model.detail?.room.name ?? "房间")…"
    }

    private func replying(_ n: Int) -> some View {
        HStack(spacing: 8) {
            if look.isClassic { Image(systemName: "arrowshape.turn.up.left").font(.system(size: 12)) } else { PixelIconView(icon: .reply, tier: .inline, color: Theme.secondaryInk) }
            Text(verbatim: "回复 \(RoomWords.who(model.message(n)?.from ?? "#\(n)"))").mono(12).lineLimit(1)
            Spacer(minLength: 0)
            Button { model.replyTo = nil } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 15) }
                .buttonStyle(.plain).accessibilityLabel("Close")
        }
        .foregroundStyle(.secondary)
    }
}

/// The timeline opens at its end and stays there as rows come. With more below what is drawn it stays where it is read:
/// kept at the bottom, reaching it would draw the next ones, and the next, down to the newest.
private struct TimelineAnchor: ViewModifier {
    let newest: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.defaultScrollAnchor(.bottom).defaultScrollAnchor(newest ? .bottom : .top, for: .sizeChanges)
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

/// The top of what is drawn, or its bottom, as the sentinel there sees it: where it is on screen (the scroll view's space) while
/// it is near, nothing while it is not; and the batches put back and whether the page had settled, when it was drawn,
/// so that either changing is a change.
private struct TopNear: Equatable {
    var y: CGFloat?
    var batches: Int
    var settled: Bool
}

/// The row that was first, and where its top (or its foot) is to be put back once a batch drawn above it is laid out,
/// how many times that was tried, and the batch it is for; whether the user's finger is on the timeline, and a batch
/// waits for it to be lifted.
private final class TimelineMarks {
    var keep: (row: Int, y: CGFloat, foot: Bool)?
    var tries = 0
    var round = 0
    /// All drawn, the first row and where its foot is on screen.
    var foot: (row: Int, y: CGFloat)?
    var held = false
    var waits = false
    /// The top is near (the sentinel's last word on it).
    var near = false
    /// A message jumped to is being brought to the middle until then.
    var quietUntil = Date.distantPast

    /// A row put back, counted on the next turn.
    var landing = false

    /// Nothing is being put back or landing, and no jump is landing.
    var drawsNow: Bool { keep == nil && !landing && Date() >= quietUntil }
}

/// The page above the top being read, or not read: a small capsule over the timeline's top.
private struct ReadingAbove: View {
    let failed: Bool

    var body: some View {
        HStack(spacing: 6) {
            if failed {
                PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.failed)
            } else {
                PixelSpinner(color: Theme.secondaryInk, classicSmall: true)
            }
            Text(failed ? Self.notRead : "更早的消息").font(.system(size: 13)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(failed ? Self.notRead : "正在读更早的消息")
    }

    static let notRead = "没能读到更早的消息，稍后再往上滑"
}

/// Whether the user's finger is on the scroll view (iOS 18; never known before).
private struct FingerOnScroll: ViewModifier {
    let held: (Bool) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in held(phase == .tracking || phase == .interacting) }
        } else {
            content
        }
    }
}

/// The window as the room's bar has it: how wide, and how far its controls reach into its top leading corner.
private struct TitleBar: Equatable {
    var width: CGFloat = 0
    var corner: CGFloat = 0

    init() {}

    init(_ window: GeometryProxy) {
        width = window.size.width
        if #available(iOS 26.0, *) { corner = window.containerCornerInsets.topLeading.width }
    }
}

/// Its one view no wider than `most`, also where it is asked how wide it would be (lead #3321): a menu's label is.
private struct WidthCap: Layout {
    let most: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        guard let most else { return view.sizeThatFits(proposal) }
        let size = view.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? most, most), height: proposal.height))
        return CGSize(width: min(size.width, most), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

/// The name as the room's menu's button (Title Menu): in a glass capsule like the bar's buttons beside it (iOS 26).
private struct TitleCapsule: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            if #available(iOS 26.0, *) {
                content.padding(.horizontal, 16).padding(.vertical, 4).glassEffect(.regular.interactive(), in: Capsule())
            } else {
                content
            }
        } else {
            content
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.panel)
                .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
        }
    }
}

extension EnvironmentValues {
    /// The room's timeline's height on the screen, for a row to tell how much of it is in sight.
    @Entry var roomTimelineHeight: CGFloat = 0
}

/// When the reply swipe was last let go, kept where changing it draws nothing.
private final class PullSeen {
    var endedAt: Date?
}

/// Calls `seen` once the view has been on the screen `seconds` running, the app in front (user #991, review #1064):
/// half of it in sight in the timeline — half of what fits, for one taller than the screen. Scrolled away or the app
/// put aside, the count starts again.
private struct SeenAfter: ViewModifier {
    let on: Bool
    let seconds: Double
    let seen: () -> Void
    @Environment(\.scenePhase) private var phase
    /// The timeline's height on the screen.
    @Environment(\.roomTimelineHeight) private var screen
    @State private var inSight = false

    func body(content: Content) -> some View {
        // Seen: in front and unlocked (review #2969: under the lock the @ stays amber).
        let going = on && inSight && Seen.of(phase) == .seen
        content
            .onGeometryChange(for: Bool.self) { [screen] g in
                guard on, screen > 0 else { return false }
                let f = g.frame(in: .named("roomTimeline"))
                let shown = min(f.maxY, screen) - max(f.minY, 0)
                let half = min(f.height, screen) / 2
                return half > 0 && shown >= half
            } action: { inSight = $0 }
            .task(id: going) {
                guard going else { return }
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { seen() }
            }
    }
}

/// The members the `@name` being typed may become, the newest-seated last, then `all`: over the room's box, and over a
/// topic's (lead #2656) — only those named are woken there too.
struct RoomMentionPicker: View {
    let offers: [String]
    let seats: [RoomSeat]
    let pick: (String) -> Void
    @Environment(\.interfaceLook) private var look

    /// More than five rows scrolls in a ~5.5-row window (peeking the next row) so a long room stays above the keyboard (user #4995).
    private static let maxUnscrolledRows = 5
    private static let maxListHeight: CGFloat = 220

    var body: some View {
        VStack(spacing: 0) {
            Text("只有被 @ 的成员会被唤醒").mono(11).foregroundStyle(Theme.inkDim)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.top, 7).padding(.bottom, 5)
            HairRule()
            if offers.count > Self.maxUnscrolledRows {
                ScrollView {
                    rows
                }
                .defaultScrollAnchor(.bottom)
                .scrollIndicators(.visible)
                .frame(height: Self.maxListHeight)
            } else {
                rows
            }
        }
        .grounded(Theme.panel, radius: Theme.Radius.card)
        .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Theme.Radius.card : 0, style: .continuous))
        .framed(look.isClassic ? Theme.line : Theme.ink, radius: Theme.Radius.card)
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(offers, id: \.self) { handle in
                row(handle)
                if handle != offers.last { HairRule() }
            }
        }
    }

    private func row(_ handle: String) -> some View {
        let seat = seats.first { $0.handle == handle }
        return Button { pick(handle) } label: {
            HStack(spacing: 10) {
                if handle == RoomSeat.all { Color.clear.frame(width: 10, height: 10) } else { SeatStateMark(state: seat?.state, mark: seat?.mark).frame(width: 10) }
                if handle == RoomSeat.all { Color.clear.frame(width: 20, height: 20) } else { RoomFaceView(seat: seat, handle: handle, side: 20) }
                Text("@\(handle)").font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.ink)
                about(seat, all: handle == RoomSeat.all)
                    .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if let color = seat?.card?.color { ProfileDot(color: color) }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Its agent and state; before the agent, why a message would wait (its reason alone, amber where it is the user's to
    /// see to): the line is one, its end is what is cut.
    private func about(_ seat: RoomSeat?, all: Bool) -> Text {
        if all { return Text("全体，只有你能用") }
        let agent = seat?.card.map { RoomArt.agentName($0.agent) }
        guard let seat, seat.blockedSays != nil, let why = seat.sayBlocked else {
            return Text([agent, seat?.state?.word(in: look)].compactMap { $0 }.joined(separator: " · "))
        }
        let state = seat.waitingSays == nil ? seat.state.map { $0.word(in: look) + " · " } ?? "" : ""
        let reason = Text(why).foregroundStyle(seat.mark == .amber ? Theme.waiting : Theme.secondaryInk)
        return Text("\(state)\(reason)\(agent.map { " · " + $0 } ?? "")")
    }
}

/// A message the Mac has not said back yet, under it (batch2-send.md): `Sending…` while it goes or waits to go again;
/// `Not Sent · Tap to Retry` in amber, a tap giving Retry and Delete, and the Mac's reason under it when it gave one.
struct RoomOutgoingFoot: View {
    let outgoing: RoomOutgoing
    /// Retry goes through the store: the time behind is asked for again.
    let rooms: RoomsStore?
    var edit: ((RoomOutgoing) -> Void)? = nil

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                switch outgoing.state {
                case .sending:
                    BrailleSpinner(color: Theme.inkDim)
                    Text("Sending…").mono(11).foregroundStyle(Theme.inkDim)
                case .notSent:
                    Menu {
                        Button("Retry", systemImage: "arrow.clockwise") { rooms?.retry(outgoing.cid) }
                        if outgoing.canEdit, let edit { Button("Edit", systemImage: "pencil") { edit(outgoing) } }
                        Button("Delete", systemImage: "trash", role: .destructive) { rooms?.outbox.remove(outgoing.cid) }
                    } label: {
                        Text("Not Sent · Tap to Retry").mono(11).foregroundStyle(Theme.waiting)
                            .padding(.vertical, 2).contentShape(Rectangle())
                    }
                    .accessibilityLabel("没有发出，点按重试或删除")
                }
            }
            if outgoing.state == .notSent, let why = outgoing.why {
                Text(why).font(.system(size: 12)).foregroundStyle(Theme.failed).multilineTextAlignment(.trailing)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}
