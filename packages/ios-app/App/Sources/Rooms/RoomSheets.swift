import AgentSwitchKit
import SwiftUI

// What comes up over a room (docs/chatroom-v0.md §10): its members and a member's card, the sessions to bring in (and
// a new room's name with them), and its name and topic.

/// The members, by the node they run on: face with the state at its corner, `@name`, the state's word, the agent's
/// mark, the profile's dot. A tap opens the card. `Add` brings in sessions that run on the Mac.
struct RoomMembersSheet: View {
    let model: RoomPageModel
    /// A member whose card is shown first (a tap on a face or a name in the timeline).
    let opening: String?
    let add: () -> Void
    /// Nil: no box to put it in.
    let mention: ((String) -> Void)?
    /// A member's messages alone (user #4742); nil: they are already.
    let only: ((RoomMember) -> Void)?
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var path: [String]
    @State private var detent: PresentationDetent = .medium

    init(model: RoomPageModel, opening: String?, add: @escaping () -> Void, mention: ((String) -> Void)?, only: ((RoomMember) -> Void)? = nil) {
        self.only = only
        self.model = model
        self.opening = opening
        self.add = add
        self.mention = mention
        _path = State(initialValue: opening.map { [$0] } ?? [])
        #if DEBUG
        // The sample screens' card pulled up whole (`-uiDemoLarge YES`), for its end to be seen.
        if DemoRooms.isDemo, UserDefaults.standard.bool(forKey: "uiDemoLarge") { _detent = State(initialValue: .large) }
        #endif
    }

    var body: some View {
        let seats = model.detail?.sessions ?? []
        // The Mac shown first, then the other nodes by name (falling back to `from` when `card` is nil, #6152).
        let nodes = Dictionary(grouping: seats) { $0.card?.node ?? $0.from ?? "" }.sorted { $0.key < $1.key }
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if seats.isEmpty {
                        Text("房间里还没有会话。点 Add 把正在运行的会话拉进来。").font(.subheadline).foregroundStyle(.secondary).padding(Theme.Space.l)
                    }
                    ForEach(nodes, id: \.key) { node, seats in
                        SectionLabel(node.isEmpty ? (app.profile?.name ?? "Mac") : node)
                            .padding(.horizontal, Theme.Space.l).padding(.top, Theme.Space.l).padding(.bottom, 6)
                        ForEach(seats) { seat in
                            NavigationLink(value: seat.handle) { RoomMemberRow(seat: seat, claim: model.detail?.claim(of: seat.handle)) }.buttonStyle(.plain)
                        }
                    }
                }
            }
            .background { Theme.base.ignoresSafeArea() }
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { handle in
                SeatCardPage(model: model, handle: handle, mention: mention.map { say in { dismiss(); say($0) } }, only: only.map { show in { dismiss(); show($0) } }, close: { dismiss() })
            }
            .toolbar {
                ToolbarItem(placement: .principal) { Text("Members").font(.headline) }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Done") } else { Text("Done").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { dismiss(); add() } label: { if look.isClassic { Image(systemName: "plus") } else { Text("Add").mono(15, weight: .medium) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                        .accessibilityLabel("Add")
                }
            }
        }
        .presentationDetents([.medium, .large], selection: $detent)
        // Another Mac chosen: its members and cards are not that one's (review #1204).
        .onChange(of: app.profile?.fingerprint) { dismiss() }
    }
}

private struct RoomMemberRow: View {
    let seat: RoomSeat
    /// What it says it is changing (§9), while that holds.
    var claim: RoomClaim?
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday

    var body: some View {
        HStack(spacing: 12) {
            RoomFaceView(seat: seat, handle: seat.handle, side: 26)
                .overlay(alignment: .bottomTrailing) {
                    SeatStateMark(state: seat.state, mark: seat.mark).frame(width: 12, height: 12)
                        .background(Theme.base, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0))
                        .offset(x: 5, y: 5)
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(seat.isUser ? RoomSeat.youWord : "@\(seat.handle)")
                        .font(.system(size: 15, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if let node = seat.remoteNodeName {
                        Text("· \(node)")
                            .mono(11)
                            .foregroundStyle(Theme.inkDim)
                            .lineLimit(1)
                    }
                }
                statusLine
                    .mono(11.5).lineLimit(1).truncationMode(.tail)
                if let claim { RoomClaimLine(claim: claim) }
            }
            Spacer(minLength: 6)
            if let agent = seat.card?.agent, !agent.isEmpty { RoomAgentMark(agent: agent) }
            if let color = seat.card?.color { ProfileDot(color: color) }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, activeHoliday.decorationsActive ? 14 : 11)
        .padding(.bottom, 11)
        .overlay(alignment: .bottom) { HairRule().padding(.leading, look.isClassic ? 54 : 0) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var statusLine: Text {
        let wordColor: Color = seat.busyElsewhere ? Theme.secondaryInk : (seat.state?.wordColor ?? Theme.secondaryInk)
        var text = Text(seat.statusWord(in: look))
            .foregroundColor(wordColor)
        if seat.waitingSays == nil, seat.blockedSays != nil, let why = seat.sayBlocked {
            text = text + Text(" · \(why)").foregroundColor(seat.sayHeld ? Theme.waiting : Theme.secondaryInk)
        }
        if seat.canAdd { text = text + Text(" · Admin").foregroundColor(Theme.secondaryInk) }
        if seat.muted { text = text + Text(" · Muted").foregroundColor(Theme.waiting) }
        if seat.needsResume { text = text + Text(" · No Kit").foregroundColor(Theme.waiting) }
        return text
    }
}

/// A member's card (§1 名片): its agent, model, profile, node, folder, how it asks, its state and who seated it; the
/// Chatroom Kit's one switch (§6); and what can be done with it.
private struct SeatCardPage: View {
    let model: RoomPageModel
    let handle: String
    let mention: ((String) -> Void)?
    let only: ((RoomMember) -> Void)?
    let close: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.dismiss) private var dismiss
    /// Who was called what as the card opened (lead #4780): its name another's since, nothing is done from it.
    @State private var mark: Int?
    private var stands: Bool { mark == model.membersMoved }
    @State private var confirmRemove = false
    @State private var confirmEnd = false
    @State private var busy = false
    /// What became of the last 结束: it writes its handover note first.
    @State private var said: String?
    /// The avatar picker is up.
    @State private var pickingAvatar = false
    @State private var confirmResetAvatar = false
    /// 退代码 (user #290): what putting its own edits back would do, while that is being asked.
    @State private var filesBack: RewindFiles?
    /// Why they could not be shown or put back: under the button, until asked again. The card's error line is at its top,
    /// out of sight here, and the next reading of the room clears it.
    @State private var filesRefused: String?
    /// Model & effort catalog fetched via Host A proxy for a cross-node remote seat (`#6229`).
    @State private var remoteModels: RemoteSeatModels?

    var body: some View {
        let seat = model.detail?.seat(handle)
        LookForm {
            if let seat {
                Section {
                    HStack(spacing: 12) {
                        RoomFaceView(seat: seat, handle: seat.handle, side: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(seat.isUser ? RoomSeat.youWord : "@\(seat.handle)").font(.system(size: 17, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                            if let node = seat.remoteNodeName {
                                Text(node).mono(11).foregroundStyle(Theme.inkDim).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        SeatStateMark(state: seat.state, mark: seat.mark)
                        if let color = seat.card?.color { ProfileDot(color: color) }
                    }
                    .padding(.top, activeHoliday.decorationsActive ? 10 : 0)
                    if let error = model.error { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
                }
                // What it is at this turn (#1045, #6229 remote proxy): what it was asked, thought, did and said, read every
                // two seconds; a failed turn with Retry. Then what is done with it at once: @ it, its terminal.
                if seat.left == nil, !seat.carried, !seat.isUser, seat.terminal != nil, seat.state != .offline {
                    SeatTurnSection(model: model, seat: seat)
                }
                // One that left is still on what it said.
                if let only {
                    let member = RoomMember(handle, in: model.detail)
                    Section { Button("Show Messages") { if stands { only(member) } } }
                }
                if seat.left == nil {
                    Section {
                        if let mention { Button("Mention") { if stands { mention(handle) } } }
                        if !seat.isRemote, let terminal = seat.terminal, seat.state != .exited, app.terminals.terminals.contains(where: { $0.id == terminal }) {
                            Button("Open Terminal") { close(); app.openTerminal(terminal) }
                        }
                    }
                }
                // Brought with the room from another node (chatroom-v0 §13.5): no session here to resume; one of this
                // node's running sessions, not in the room yet, takes its seat.
                if seat.carried {
                    Section {
                        Text(RoomCarry.carriedSays(seat)).font(.footnote).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                        let seated = Set(model.detail?.seats.filter { !$0.isRemote }.compactMap(\.terminal) ?? [])
                        let free = app.terminals.terminals.filter { $0.status != .exited && !seated.contains($0.id) }
                        Menu {
                            ForEach(free) { t in
                                Button { Task { await act { _ = try await $0.takeSeat(handle, terminal: t.id, in: model.id) } } } label: {
                                    Text("\(t.name) · \(MacPath.tilde(t.cwd))")
                                }
                            }
                        } label: { Text("Give It a Session…") }
                        .disabled(busy || free.isEmpty)
                    } footer: {
                        if !app.terminals.terminals.contains(where: { $0.status != .exited }) { Text("这个节点上还没有正在运行的会话：先在 Terminals 里开一个。") }
                    }
                }
                Section {
                    if let card = seat.card {
                        line("Agent", RoomArt.agentName(card.agent))
                        seatModelAndEffortRows(seat, card: card)
                        line("Profile", card.profile ?? "Default")
                        line("Node", card.node ?? app.profile?.name ?? "Mac")
                        line("Folder", app.files.home.map { MacPath.short(card.cwd, home: $0) } ?? MacPath.tilde(card.cwd), code: true)
                        if let mode = card.mode { line("Mode", ClassicWords.word(mode, in: look)) }
                    }
                    LabeledContent("State") {
                        let color: Color = seat.left != nil || seat.busyElsewhere ? Theme.secondaryInk : (seat.state?.wordColor ?? Theme.secondaryInk)
                        Text(seat.statusWord(in: look)).foregroundStyle(color)
                    }
                    // A message for it waits: for what, in a line that shows it whole.
                    if seat.left == nil, let why = seat.blockedSays {
                        Text(why).font(.subheadline).foregroundStyle(seat.mark == .amber ? Theme.waiting : Theme.secondaryInk)
                    }
                    line("Seated By", RoomWords.who(seat.addedBy))
                    if seat.muted { line("禁言", "@" + (seat.mutedBy ?? "you") + " 禁的") }
                } footer: {
                    if seat.left == nil, let says = seat.state?.says { Text(says) }
                }
                // Which files it says it is changing (§9): a word to the others, not a lock.
                if seat.left == nil, let claim = model.detail?.claim(of: handle) {
                    Section {
                        ForEach(claim.paths, id: \.self) { path in Text(path).code(13).lineLimit(1).truncationMode(.middle) }
                    } header: {
                        SectionLabel("Changing · \(claim.untilWord())")
                    } footer: {
                        if let why = claim.why { Text(why) }
                    }
                }
                if seat.needsResume {
                    Section {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            SeatStateMark(state: .waiting)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("No Kit").font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced)).foregroundStyle(Theme.waiting)
                                Text(RoomSeat.noKitSays).font(.footnote).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                // Taken back to before a message (user #288, on the phone #888): what happened; its own edits put back to
                // that moment, asked first (Claude Code's: the others keep no record of them); the mark seen.
                if let r = seat.rewound {
                    Section {
                        Text(r.says).font(.footnote).foregroundStyle(r.marked ? Theme.waiting : Theme.secondaryInk).fixedSize(horizontal: false, vertical: true)
                        if !seat.isRemote, seat.card?.agent == "claude-code" {
                            Button("Rewind Files…") { Task { await lookAtFilesBack() } }.disabled(busy)
                            if let filesRefused { Text(filesRefused).font(.footnote).foregroundStyle(Theme.failed).fixedSize(horizontal: false, vertical: true) }
                        }
                        if r.marked {
                            Button("Got It") { Task { await act { try await $0.rewindSeen(handle, in: model.id) } } }.disabled(busy)
                        }
                    } header: {
                        SectionLabel("Rewound")
                    }
                }
                if seat.left == nil {
                    Section {
                        Toggle("Admin", isOn: Binding(get: { seat.canAdd }, set: { on in
                            guard seat.canSetAdmin else { return }
                            Task { busy = true; await run { try await $0.setSeat(handle, in: model.id, canAdd: on) }; busy = false }
                        }))
                        .disabled(busy || !seat.canSetAdmin)
                    } footer: {
                        if seat.isRemote {
                            Text("远端节点会话暂不支持设为管理员。")
                        }
                    }
                    // Its avatars (2026-11-24): one for each look, its session's in every room.
                    Section {
                        Button("Avatar") { pickingAvatar = true }
                        Button("Reset", role: .destructive) { confirmResetAvatar = true }
                            .disabled(busy || seat.avatar == nil || seat.avatar == RoomAvatar())
                    }
                    // What is done with a member (design v2, 缺口 4): bring its session back, keep it from posting, take
                    // it out of the room (its session goes on), or end it.
                    Section {
                        HStack(spacing: 8) {
                            // Not for one brought from another node or hosted on a remote peer.
                            if !seat.carried && !seat.isRemote {
                                Button { Task { await act { try await $0.resumeSeat(handle, in: model.id) } } } label: { Text("恢复") }
                                    .buttonStyle(SquareButtonStyle(prominent: seat.state == .exited))
                                    .disabled(busy || seat.state != .exited)
                            }
                            Button { Task { await act { try await $0.muteSeat(handle, in: model.id, muted: !seat.muted) } } } label: { Text(seat.muted ? "解除禁言" : "禁言") }
                                .buttonStyle(SquareButtonStyle())
                                .disabled(busy)
                            Button { confirmRemove = true } label: { Text("踢出") }
                                .buttonStyle(SquareButtonStyle(destructive: true))
                                .disabled(busy)
                            if !seat.isRemote {
                                Button { confirmEnd = true } label: { Text("结束") }
                                    .buttonStyle(SquareButtonStyle(destructive: true))
                                    .disabled(busy || seat.state == .exited)
                            }
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    } footer: {
                        if let said { Text(said).foregroundStyle(Theme.waiting) } else if seat.state == .exited, !seat.carried, !seat.isRemote { Text("会话已经结束。") }
                    }
                }
            } else {
                Text("这个成员已不在房间里。").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("@\(handle)")
        .onAppear { if mark == nil { mark = model.membersMoved } }
        .navigationBarTitleDisplayMode(.inline)
        // The node's running sessions, fresh, for one brought from another node or live model/effort menus (#5259, #6229).
        .task(id: remoteModelsKey) {
            let current = model.detail?.seat(handle)
            if current?.isRemote == true {
                if current?.here == true, current?.state != .offline {
                    await loadRemoteModels()
                } else {
                    remoteModels = nil
                }
            } else if current?.carried == true || app.terminals.list == nil {
                await app.refreshTerminals()
            }
        }
        .sheet(isPresented: Binding(get: { filesBack != nil }, set: { if !$0 { filesBack = nil } })) {
            if let shown = filesBack {
                FilesBackPage(handle: handle, files: shown.files, put: { force in
                    filesBack = nil
                    Task { await putFilesBack(shown, force: force) }
                }, cancel: { filesBack = nil })
                .followsLook()
            }
        }
        .sheet(isPresented: $pickingAvatar) {
            RoomAvatarPicker(model: model, handle: handle, initialLook: look).followsLook()
        }
        .confirmationDialog("把 @\(handle) 的头像恢复成默认？", isPresented: $confirmResetAvatar, titleVisibility: .visible) {
            Button("Reset", role: .destructive) {
                Task { await act { try await $0.setAvatar(handle, in: model.id, pixel: .reset, classic: .reset) } }
            }
        } message: {
            Text("像素风格回到它的方块脸，Classic 风格回到名字的首字母。")
        }
        #if DEBUG
        .onAppear {
            if DemoRooms.isDemo, DemoRooms.screen?.hasPrefix("roomavatar") == true {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { pickingAvatar = true }
            }
        }
        #endif
        .confirmationDialog("把 @\(handle) 移出房间？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task {
                    busy = true
                    let done = await run { try await $0.unseat(handle, in: model.id) }
                    busy = false
                    if done { dismiss() }
                }
            }
        } message: {
            Text("它的会话不受影响；还没交到它手上的消息不再投递。")
        }
        .confirmationDialog("结束 @\(handle)？", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("结束", role: .destructive) { Task { await end(now: false) } }
            Button("立即结束（不写交接）", role: .destructive) { Task { await end(now: true) } }
        } message: {
            Text("移出房间并关掉它的终端，对话记录留着，之后还能恢复。手上有没做完的话题时，它会先写交接，最多两分钟。")
        }
    }

    /// What putting its files back would do, read before anything is done. Whose they are is as the Mac says it now, not a
    /// copy kept on the phone: that may be of one before, and from before `member` (review #4850). The Mac updated while
    /// the page was open: the room read whole, then asked once more, of that same one (lead #4855).
    private func lookAtFilesBack() async {
        guard stands, model.here(app.api) != nil else { return }
        busy = true
        defer { busy = false }
        filesRefused = nil
        for turn in 0..<2 {
            if turn > 0 || model.confirmedAt == nil {
                let read = await model.readAllAnew(app.api)
                guard stands else { return filesSay(RoomMember.someMoved) }
                guard read, turn == 0 || RoomMember(handle, in: model.detail).member != nil else { return filesSay(RewindFiles.notYet) }
            }
            guard let api = model.here(app.api) else { return }
            do {
                let files = try await api.rewindFiles(handle, as: model.detail, in: model.id)
                guard stands else { return filesSay(RoomMember.someMoved) }
                if !files.unsure { return filesBack = files }
            } catch { return filesSay(error.localizedDescription) }
        }
        filesSay(RewindFiles.notYet)
    }

    /// Puts back what was shown. Shown by an older service, which goes by the name alone: the room is read whole first, and
    /// nothing is sent unless that very reading came and says the member is as it was (lead #4860, #4871).
    private func putFilesBack(_ shown: RewindFiles, force: Bool) async {
        guard model.here(app.api) != nil else { return }
        guard stands else { return filesSay(RoomMember.someMoved) }
        busy = true
        defer { busy = false }
        filesRefused = nil
        if shown.byNameAlone {
            let read = await model.readAllAnew(app.api)
            guard stands else { return filesSay(RoomMember.someMoved) }
            guard read else { return filesSay(RewindFiles.notYet) }
            if let refusal = shown.refusal(in: model.detail) { return filesSay(refusal) }
        }
        var why: String?
        await run { api in
            do { try await api.putRewindFiles(shown, in: model.id, force: force) } catch { why = error.localizedDescription }
        }
        if let why { filesSay(why) }
    }

    /// Why not: under the button; the name another's by now, this card has closed, and it is said over the page.
    private func filesSay(_ why: String) {
        guard model.here(app.api) != nil else { return }
        if stands { filesRefused = why } else { app.banner = why }
    }

    @discardableResult
    private func run(_ work: (AgentSwitchAPI) async throws -> Void) async -> Bool { stands ? await model.run(app.api, work) : false }

    /// Something done to the member, then the room read again.
    private func act(_ work: (AgentSwitchAPI) async throws -> Void) async {
        busy = true
        defer { busy = false }
        said = nil
        await run(work)
    }

    private var remoteModelsKey: String {
        let s = model.detail?.seat(handle)
        return "\(s?.isRemote == true ? "r" : "l")|\(s?.terminal ?? "")|\(s?.state == .offline ? "off" : "on")"
    }

    private func loadRemoteModels() async {
        #if DEBUG
        if DemoRooms.isDemo {
            remoteModels = DemoRooms.remoteModels(handle)
            return
        }
        #endif
        guard stands, let api = model.here(app.api) else { return }
        if let fetched = try? await api.remoteSeatModels(handle, in: model.id), stands, model.here(app.api) != nil {
            remoteModels = fetched
        }
    }

    /// Model & Effort rows on a seat card (#5259/#5260/#6229): display prefers matching `TerminalModelOption.name` (e.g.
    /// `Gemini 4 Neon`), and becomes an interactive menu calling local `/terminals/:id/*` or Host A remote seat proxy
    /// routes when `card.sets == true`.
    @ViewBuilder
    private func seatModelAndEffortRows(_ seat: RoomSeat, card: SeatCard) -> some View {
        let liveInfo = seat.isRemote
            ? remoteModels?.terminal
            : (seat.here ? seat.terminal.flatMap { id in app.terminals.terminals.first { $0.id == id } } : nil)
        let list = seat.isRemote ? remoteModels?.terminalList : app.terminals.list
        let profileId = card.profileId ?? liveInfo?.profile?.id
        let options = TerminalDaybreak.offered(list?.offeredModels(for: card.agent, profile: profileId) ?? [], on: liveInfo?.daybreak)
        let activeModel = card.model ?? liveInfo?.modelNow ?? liveInfo?.model
        let activeEffort = card.effort ?? liveInfo?.effort
        let modelDisplay = RecordDisplay.modelLabel(activeModel, in: options) ?? "Default"
        let levels = EffortDisplay.levels(list, harness: card.agent, current: activeModel, profile: profileId)
        let effortWord = EffortDisplay.word(card.agent)

        if seat.canSwitchModelLive, let terminalId = seat.terminal, !options.isEmpty {
            LabeledContent("Model") {
                Menu {
                    ForEach(options.filter { !$0.older }) { option in
                        seatModelChoice(option, current: activeModel, seat: seat, terminalId: terminalId)
                    }
                    let older = options.filter(\.older)
                    if !older.isEmpty {
                        Menu("Older", systemImage: "clock") {
                            ForEach(older) { option in seatModelChoice(option, current: activeModel, seat: seat, terminalId: terminalId) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(modelDisplay).lineLimit(1)
                        LookGlyph(glyph: "▾", symbol: "chevron.down", size: 10)
                    }
                    .foregroundStyle(seat.canPickModelNow && !busy ? (look.isClassic ? Theme.signal : Theme.ink) : Theme.secondaryInk)
                }
                .disabled(busy || !seat.canPickModelNow)
            }
        } else {
            line("Model", modelDisplay)
        }

        if seat.canSwitchModelLive, let terminalId = seat.terminal, !levels.isEmpty {
            LabeledContent(effortWord) {
                Menu {
                    ForEach(levels, id: \.self) { level in
                        Button {
                            Task {
                                await act { api in
                                    if seat.isRemote {
                                        try await api.setRemoteSeatEffort(handle, in: model.id, effort: level)
                                        await loadRemoteModels()
                                    } else {
                                        _ = try await api.setTerminalEffort(terminalId, effort: level)
                                        await app.refreshTerminals()
                                    }
                                }
                            }
                        } label: {
                            if activeEffort == level { Label(EffortDisplay.name(level), systemImage: "checkmark") }
                            else { Text(EffortDisplay.name(level)) }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(activeEffort.map(EffortDisplay.name) ?? "Default").lineLimit(1)
                        LookGlyph(glyph: "▾", symbol: "chevron.down", size: 10)
                    }
                    .foregroundStyle(seat.canPickEffortNow && !busy ? (look.isClassic ? Theme.signal : Theme.ink) : Theme.secondaryInk)
                }
                .disabled(busy || !seat.canPickEffortNow)
            }
        } else if let activeEffort {
            line(effortWord, EffortDisplay.name(activeEffort))
        }
    }

    private func seatModelChoice(_ option: TerminalModelOption, current: String?, seat: RoomSeat, terminalId: String) -> some View {
        Button {
            Task {
                await act { api in
                    if seat.isRemote {
                        try await api.setRemoteSeatModel(handle, in: model.id, model: option.id)
                        await loadRemoteModels()
                    } else {
                        _ = try await api.setTerminalModel(terminalId, model: option.id)
                        await app.refreshTerminals()
                    }
                }
            }
        } label: {
            if RecordDisplay.isCurrent(option, model: current) { Label(option.name, systemImage: "checkmark") }
            else { Text(option.name) }
        }
    }

    /// Out and its terminal closed; with work unfinished it is asked for its handover note first, unless `now`.
    private func end(now: Bool) async {
        busy = true
        defer { busy = false }
        var handingOver = false
        let done = await run { handingOver = try await $0.unseat(handle, in: model.id, close: .end, now: now).handingOver }
        guard done else { return }
        if handingOver { said = "正在等它写交接，最多两分钟。写完就结束。" } else { dismiss() }
    }

    private func line(_ label: String, _ value: String, code: Bool = false) -> some View {
        LabeledContent(label) {
            Group { if code { Text(value).code(13) } else { Text(value) } }
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

/// The sessions running on the Mac shown (or mutually paired remote peers, `#6064`), to seat: with a name and a topic
/// first for a new room (`New`), or the ones not seated yet for a room there is (`Add Sessions`).
struct RoomSessionsSheet: View {
    enum Purpose {
        case create
        case add(room: String, seated: Set<String>, seatedRemote: Set<String> = [])
    }

    /// Identifies one picked session on either the local Mac (`nodeId == nil`) or a remote peer (`nodeId != nil`).
    struct PickedSession: Hashable {
        let nodeId: String?
        let terminal: String
    }

    let purpose: Purpose
    /// The room's id, once made or added to.
    let done: (String) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var topic = ""
    @State private var picked: Set<PickedSession> = []
    /// Mutually paired remote peers returned by `GET /rooms/peers`; empty on older daemons or unpaired setups.
    @State private var peers: [RoomPeer] = []
    @State private var loadingPeers = false
    @State private var peersError: String? = nil
    @State private var peersGen = 0
    /// `nil` = local Mac; non-nil = selected online remote peer ID.
    @State private var selectedNodeId: String? = nil
    /// The search over the sessions to pick: by name, agent, model, profile and folder (RoomSessionSearch).
    @State private var query = ""
    @State private var working = false
    @State private var error: String?
    /// The Mac it was opened on: its sessions, folders and room; seated and started there or nowhere (review #4575).
    @State private var call: MacCall?
    /// Sessions to start and seat with it (user #504, as the Mac's sheet): where, which agent, under which profile.
    @State private var fresh: [NewSession] = []

    struct NewSession: Identifiable, Equatable {
        let id = UUID()
        var folder: String
        var agent: String
        var profile: String?
        /// `Trust This Folder` under its folder.
        var trust = FolderTrust()

        var asked: FolderTrust.Asked { .init(agent: agent, folder: folder) }
        /// As it is at the tap: the page goes on being typed in while the ones before it start.
        func request(profiles: [String: ProfileChoices]) -> NewTerminalRequest {
            NewTerminalRequest(harness: agent, cwd: asked.folder, mode: "bypass",
                               profile: profile ?? profiles[agent].flatMap { $0.several ? $0.offered?.id : nil }, trust: trust.request(asked))
        }
    }

    private var creating: Bool { if case .create = purpose { return true } else { return false } }

    private var selectedPeer: RoomPeer? {
        guard let selectedNodeId else { return nil }
        return peers.first { $0.id == selectedNodeId }
    }

    private var terminals: [TerminalInfo] {
        var seated: Set<String> = []
        if case .add(_, let already, _) = purpose { seated = already }
        return app.terminals.terminals.filter { $0.isRunning && !seated.contains($0.id) }
            .sorted { max($0.lastOutputAt, $0.createdAt) > max($1.lastOutputAt, $1.createdAt) }
    }

    private var seatedRemoteKeys: Set<String> {
        if case .add(_, _, let remote) = purpose { return remote }
        return []
    }

    private func availableRemoteTerminals(for peer: RoomPeer) -> [RoomPeerTerminal] {
        let seated = seatedRemoteKeys
        return peer.terminals.filter { !seated.contains("\(peer.name)|\($0.id)") }
    }

    /// The local sessions the search leaves; picked ones the search hides stay picked.
    private var shown: [TerminalInfo] { RoomSessionSearch.filter(terminals, query: query) }

    private var ready: Bool {
        !working && (creating ? !name.trimmingCharacters(in: .whitespaces).isEmpty : !picked.isEmpty || !starting.isEmpty)
            && !starting.contains { $0.trust.blocks($0.asked) }
    }

    var body: some View {
        let _ = paletteSignature
        return NavigationStack {
            LookForm {
                if creating {
                    Section(label: "Room") {
                        TextField("Name", text: $name).autocorrectionDisabled()
                        TextField("Topic", text: $topic, prompt: Text("一句话，进来的成员先读到"), axis: .vertical).lineLimit(1...3)
                    }
                }
                if !peers.isEmpty || loadingPeers || peersError != nil {
                    nodePickerSection
                }
                runningSessionsSection
                if selectedPeer == nil {
                    newSessions
                }
                if let error { Section { Text(error).font(.footnote).foregroundStyle(Theme.failed) } }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Text(creating ? "New Room" : "Add Sessions").font(.headline) }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Cancel") } else { Text("Cancel").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: go) {
                        let n = picked.count + starting.count
                        let word = creating ? "Create" : n > 1 ? "Add \(n)" : "Add"
                        if look.isClassic { Text(word).fontWeight(.semibold) } else { Text(word).mono(15, weight: .medium) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                    .disabled(!ready)
                }
            }
        }
        .presentationDetents(creating ? [.large] : [.medium, .large])
        .task(id: app.macCall?.ticket) {
            call = call ?? app.macCall
            async let refresh: Void = app.refreshTerminals()
            async let fetchPeers: Void = loadPeers()
            _ = await (refresh, fetchPeers)
        }
        // Its sessions, folders and room are of the Mac it was opened on.
        .onChange(of: app.rooms.turn.ticket) { dismiss() }
        #if DEBUG
        // `roomnew`: one new session asked for; `roomaddpeers`: select first online peer for screenshot verification.
        .onAppear {
            if DemoRooms.isDemo, DemoRooms.screen == "roomnew", fresh.isEmpty { addFresh() }
            if DemoRooms.isDemo, DemoRooms.screen == "roomaddpeers" {
                peers = DemoRooms.peers
                selectedNodeId = peers.first(where: \.online)?.id
            }
        }
        #endif
    }

    private func loadPeers() async {
        #if DEBUG
        if DemoRooms.isDemo {
            if DemoRooms.screen == "roomaddpeers" {
                peers = DemoRooms.peers
                if selectedNodeId == nil { selectedNodeId = peers.first(where: \.online)?.id }
            }
            return
        }
        #endif
        let activeCall = call ?? app.macCall
        if call == nil, let activeCall { call = activeCall }
        guard let activeCall else { return }
        peersGen += 1
        let gen = peersGen
        loadingPeers = true
        peersError = nil
        defer { if peersGen == gen { loadingPeers = false } }
        guard let result = await activeCall.ask({ try await $0.roomPeers() }),
              activeCall.isNow, peersGen == gen else { return }
        switch RoomPeersOutcome.from(result) {
        case .loaded(let list):
            peers = list
            peersError = nil
            if let selectedNodeId, !(peers.first(where: { $0.id == selectedNodeId })?.online ?? false) {
                self.selectedNodeId = nil
                picked.removeAll()
            }
        case .failed(let message):
            peersError = message
        case .cancelled:
            break
        }
    }

    /// Clean borderless node switcher shown when mutually paired peers exist, are loading, or failed to load (`#6064`, `#6564`).
    private var nodePickerSection: some View {
        Section {
            if !peers.isEmpty {
                nodeChoiceRow(
                    title: app.profile?.name ?? "This Mac",
                    subtitle: "本机",
                    selected: selectedNodeId == nil,
                    online: true
                ) {
                    guard selectedNodeId != nil else { return }
                    selectedNodeId = nil
                    picked.removeAll()
                    fresh.removeAll()
                    query = ""
                }
                ForEach(peers) { peer in
                    nodeChoiceRow(
                        title: peer.name,
                        subtitle: peer.online ? nil : "Offline",
                        selected: selectedNodeId == peer.id,
                        online: peer.online
                    ) {
                        guard peer.online, selectedNodeId != peer.id else { return }
                        selectedNodeId = peer.id
                        picked.removeAll()
                        fresh.removeAll()
                        query = ""
                    }
                }
            } else if loadingPeers {
                HStack(spacing: 8) {
                    if look.isClassic {
                        ProgressView().controlSize(.small)
                        Text("正在加载互配节点…").font(.footnote).foregroundStyle(Theme.inkDim)
                    } else {
                        BrailleSpinner(color: Theme.inkDim)
                        Text("正在加载互配节点…").mono(12).foregroundStyle(Theme.inkDim)
                    }
                }
            }
            if let peersError {
                HStack(spacing: 8) {
                    Text(peersError)
                        .font(.footnote)
                        .foregroundStyle(Theme.failed.opacity(0.9))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        Task { await loadPeers() }
                    } label: {
                        if look.isClassic {
                            Text("Retry").font(.footnote.weight(.medium))
                        } else {
                            Text("Retry").mono(12, weight: .medium)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                    .disabled(loadingPeers)
                }
            }
        } header: {
            HStack(spacing: 6) {
                SectionLabel("Node")
                if loadingPeers && !peers.isEmpty {
                    if look.isClassic {
                        ProgressView().controlSize(.mini)
                    } else {
                        BrailleSpinner(color: Theme.inkDim)
                    }
                }
            }
        }
    }

    private func nodeChoiceRow(title: String, subtitle: String?, selected: Bool, online: Bool, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 10) {
                if look.isClassic {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(selected ? Theme.signal : Theme.inkDim)
                } else {
                    Text(selected ? "[*]" : "[ ]")
                        .mono(13)
                        .foregroundStyle(selected ? Theme.ink : Theme.inkDim)
                }
                Text(title)
                    .font(.system(size: 15, weight: selected ? .semibold : .regular))
                    .foregroundStyle(online ? Theme.ink : Theme.inkDim)
                    .lineLimit(1)
                if let subtitle {
                    Text("· \(subtitle)")
                        .mono(11.5)
                        .foregroundStyle(Theme.inkDim)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
            }
            .opacity(online ? 1 : 0.55)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!online)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var runningSessionsSection: some View {
        Section {
            if let peer = selectedPeer {
                let peerTerminals = availableRemoteTerminals(for: peer)
                let filtered = RoomSessionSearch.filter(peerTerminals, query: query)
                if !peerTerminals.isEmpty { searchLine }
                if !peer.online {
                    Text("节点「\(peer.name)」当前离线，无法拉取运行中的会话。")
                        .font(.subheadline).foregroundStyle(Theme.inkDim)
                } else if filtered.isEmpty {
                    Text(!peerTerminals.isEmpty ? "没有找到匹配的会话。" : "节点「\(peer.name)」上没有可以拉进来的运行中会话。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(filtered) { t in
                    let key = PickedSession(nodeId: peer.id, terminal: t.id)
                    Button { if !picked.insert(key).inserted { picked.remove(key) } } label: { peerTerminalRow(t, picked: picked.contains(key)) }
                        .buttonStyle(.plain)
                }
            } else {
                if !terminals.isEmpty { searchLine }
                if shown.isEmpty {
                    Text(!terminals.isEmpty ? "没有找到匹配的会话。" : creating ? "没有开着的终端。可以先建房间，之后再拉会话。" : "没有可以拉进来的会话：开着的终端都已在房间里。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(shown) { t in
                    let key = PickedSession(nodeId: nil, terminal: t.id)
                    Button { if !picked.insert(key).inserted { picked.remove(key) } } label: { row(t, on: picked.contains(key)) }
                        .buttonStyle(.plain)
                }
            }
        } header: {
            SectionLabel(selectedPeer.map { "Running Sessions · \($0.name)" } ?? "Running Sessions")
        }
    }

    private func peerTerminalRow(_ t: RoomPeerTerminal, picked on: Bool) -> some View {
        HStack(spacing: 12) {
            if look.isClassic {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).foregroundStyle(on ? Theme.signal : Theme.inkDim)
            } else {
                Text(on ? "[x]" : "[ ]").font(.system(size: 14, design: .monospaced)).foregroundStyle(on ? Theme.ink : Theme.inkDim)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(t.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                let sub = [MacPath.tilde(t.workdir), t.model.map(ModelName.display)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !sub.isEmpty {
                    Text(sub).code(11.5).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 6)
            RoomAgentMark(agent: t.harness)
            TerminalStatusMark(status: t.status)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// The new sessions asked for that say where to start (local Mac only, never while a remote peer is selected, #6162).
    private var starting: [NewSession] {
        guard selectedPeer == nil else { return [] }
        return fresh.filter { !$0.folder.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Agents on the Mac, by the new terminal sheet's names and order.
    private var agents: [(id: String, name: String)] {
        let installed = Set(app.terminals.list?.agents ?? [])
        return NewTerminalSheet.agents.filter { installed.contains($0.id) }
    }

    /// `New Sessions`: each a folder, an agent and (where it has more than the Mac's own) a profile; started with
    /// permissions bypassed and seated here, as a session an admin brings in. `Add Another` asks for one more.
    @ViewBuilder private var newSessions: some View {
        Section {
            ForEach($fresh) { $one in
                VStack(alignment: .leading, spacing: 8) {
                    NewSessionFolder(folder: $one.folder) {
                        Button { fresh.removeAll { $0.id == one.id } } label: { LookGlyph(glyph: "×", symbol: "minus.circle.fill", size: 16) }
                            .buttonStyle(.plain).foregroundStyle(Theme.failed).accessibilityLabel("Remove")
                    }
                    TrustLine(trust: $one.trust, asked: one.asked, call: call ?? app.macCall)
                    HStack(spacing: 14) {
                        Menu {
                            ForEach(agents, id: \.id) { a in Button(a.name) { one.agent = a.id; one.profile = nil } }
                        } label: {
                            HStack(spacing: 6) {
                                AgentLogo(harness: one.agent, size: 16)
                                Text(agents.first { $0.id == one.agent }?.name ?? one.agent).foregroundStyle(Theme.ink)
                                LookGlyph(glyph: "▾", symbol: "chevron.up.chevron.down", size: 11).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("Agent")
                        if let choices = app.terminals.profiles[one.agent], choices.several {
                            let chosen = one.profile ?? choices.offered?.id
                            Menu {
                                ForEach(choices.profiles) { p in Button(p.name) { one.profile = p.id } }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(choices.profiles.first { $0.id == chosen }?.name ?? "Default").foregroundStyle(Theme.ink)
                                    LookGlyph(glyph: "▾", symbol: "chevron.up.chevron.down", size: 11).foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityLabel("Profile")
                        }
                        Spacer(minLength: 0)
                    }
                    .mono(13)
                }
                .padding(.vertical, 2)
            }
            Button { addFresh() } label: {
                if look.isClassic { Label("Add Another", systemImage: "plus.circle") } else { Text("+ Add Another").mono(14) }
            }
            .tint(look.isClassic ? Theme.signal : Theme.ink)
            .disabled(agents.isEmpty)
        } header: {
            SectionLabel("New Sessions")
        }
    }

    private func addFresh() {
        let agent = fresh.last?.agent ?? agents.first?.id ?? "claude-code"
        let folder = fresh.last?.folder ?? app.terminals.recentFolders.first.map(MacPath.tilde) ?? ""
        fresh.append(NewSession(folder: folder, agent: agent, profile: fresh.last?.agent == agent ? fresh.last?.profile : nil,
                                // The same folder again: its tick too, or taking it off for the one above would not hold.
                                trust: fresh.last?.trust ?? FolderTrust()))
    }

    /// The new sessions started and seated in `room`; what went wrong with any of them, in words. `asked`: as they were
    /// at the tap; another Mac chosen meanwhile, no more is started (review #1136).
    private func start(_ asked: [(id: UUID, request: NewTerminalRequest)], in room: String, on call: MacCall) async -> [String] {
        var problems: [String] = []
        for one in asked {
            guard call.isNow else { break }
            do {
                let made = try await call.api.createTerminal(one.request)
                guard call.isNow else { break }
                _ = try await call.api.seat(made.id, in: room)
                fresh.removeAll { $0.id == one.id }
            } catch { problems.append("\(one.request.cwd)：\(error.localizedDescription)") }
        }
        if !problems.isEmpty, call.isNow { await app.refreshTerminals() }
        return problems
    }

    /// `/ Search`, as on the Terminals page.
    private var searchLine: some View {
        HStack(spacing: 8) {
            if look.isClassic {
                Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Theme.inkDim)
            } else {
                Text("/").font(.system(size: 15, weight: .bold, design: .monospaced)).foregroundStyle(Theme.signal)
            }
            TextField("Search", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
            if !query.isEmpty {
                Button { query = "" } label: { LookGlyph(glyph: "×", symbol: "xmark.circle.fill", size: 15) }
                    .buttonStyle(.plain).foregroundStyle(Theme.inkDim).accessibilityLabel("Clear")
            }
        }
    }

    private func row(_ t: TerminalInfo, on: Bool) -> some View {
        HStack(spacing: 12) {
            if look.isClassic {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).foregroundStyle(on ? Theme.signal : Theme.inkDim)
            } else {
                Text(on ? "[x]" : "[ ]").font(.system(size: 14, design: .monospaced)).foregroundStyle(on ? Theme.ink : Theme.inkDim)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(t.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink).lineLimit(1)
                Text(app.files.home.map { MacPath.short(t.workdir, home: $0) } ?? MacPath.tilde(t.workdir)).code(11.5).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            RoomAgentMark(agent: t.harness)
            if let color = t.profile?.color { ProfileDot(color: color) }
            TerminalStatusMark(status: t.permissions.isEmpty ? t.status : .waiting)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Everything as it is at the tap: what is on the page, and the Mac it is of.
    private func go() {
        guard ready else { return }
        let activeCall = call ?? app.macCall
        if call == nil, let activeCall { call = activeCall }
        guard let activeCall else { error = "未连接 Mac。"; return }
        let profiles = app.terminals.profiles
        let asked = starting.map { (id: $0.id, request: $0.request(profiles: profiles)) }
        let localSeats = terminals.map(\.id).filter { picked.contains(PickedSession(nodeId: nil, terminal: $0)) }
        var remoteSeats: [PickedSession] = []
        for peer in peers {
            for t in peer.terminals {
                let key = PickedSession(nodeId: peer.id, terminal: t.id)
                if picked.contains(key) { remoteSeats.append(key) }
            }
        }
        let name = name.trimmingCharacters(in: .whitespaces), topic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        working = true
        Task {
            defer { working = false }
            switch purpose {
            case .create: await create(name, topic: topic, localSeats: localSeats, remoteSeats: remoteSeats, asked, on: activeCall)
            case .add(let room, _, _): await add(localSeats: localSeats, remoteSeats: remoteSeats, asked, to: room, on: activeCall)
            }
        }
    }

    private func create(_ name: String, topic: String, localSeats: [String], remoteSeats: [PickedSession],
                        _ asked: [(id: UUID, request: NewTerminalRequest)], on call: MacCall) async {
        switch await call.ask({ try await $0.createRoom(name: name, topic: topic, terminals: localSeats) }) {
        case .success(let made)?:
            var problems = made.problems
            for remote in remoteSeats {
                guard call.isNow else { break }
                do { try await call.api.seat(remote.terminal, in: made.room.id, nodeId: remote.nodeId); picked.remove(remote) }
                catch { problems.append(error.localizedDescription) }
            }
            problems += await start(asked, in: made.room.id, on: call)
            guard call.isNow else { dismiss(); return }
            await app.rooms.refresh(call.api, ticket: call.ticket)
            // Another Mac chosen while the list was read: nothing of this one is opened (review #1136).
            guard call.isNow else { dismiss(); return }
            // The room is made; a session that could not be seated is said on the Rooms page, not lost.
            if !problems.isEmpty { app.banner = problems.joined(separator: "\n") }
            dismiss()
            done(made.room.id)
        case .failure(let error)?: self.error = error.localizedDescription
        // Another Mac chosen: nothing of this one is opened nor said (review #1037 §5).
        case nil: dismiss()
        }
    }

    private func add(localSeats: [String], remoteSeats: [PickedSession], _ asked: [(id: UUID, request: NewTerminalRequest)], to room: String, on call: MacCall) async {
        var problems: [String] = []
        for id in localSeats {
            guard call.isNow else { break }
            do { try await call.api.seat(id, in: room); picked.remove(PickedSession(nodeId: nil, terminal: id)) }
            catch { problems.append(error.localizedDescription) }
        }
        for remote in remoteSeats {
            guard call.isNow else { break }
            do { try await call.api.seat(remote.terminal, in: room, nodeId: remote.nodeId); picked.remove(remote) }
            catch { problems.append(error.localizedDescription) }
        }
        problems += await start(asked, in: room, on: call)
        guard call.isNow else { dismiss(); return }
        done(room)
        if problems.isEmpty { dismiss() } else { error = problems.joined(separator: "\n") }
    }
}

/// A channel's name, topic, and per-channel Reduce Interruptions override (user #5424).
struct RoomEditSheet: View {
    @State private var name: String
    @State private var topic: String
    @State private var quiet: RoomQuietMode
    /// Snapshot captured when the sheet opens so only actually changed fields are sent on `PATCH /rooms/:id`.
    @State private var baseline: (name: String, topic: String, quiet: RoomQuietMode)
    let globalQuiet: Bool?
    /// Nil once saved on the Mac; error message otherwise.
    let save: (_ name: String?, _ topic: String?, _ quiet: RoomQuietMode?) async -> String?
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var saveError: String?

    init(name: String, topic: String, quiet: RoomQuietMode = .inherit, globalQuiet: Bool? = nil,
         save: @escaping (_ name: String?, _ topic: String?, _ quiet: RoomQuietMode?) async -> String?) {
        _name = State(initialValue: name)
        _topic = State(initialValue: topic)
        _quiet = State(initialValue: quiet)
        _baseline = State(initialValue: (name, topic, quiet))
        self.globalQuiet = globalQuiet
        self.save = save
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }
    private var trimmedTopic: String { topic.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasChanges: Bool {
        trimmedName != baseline.name || trimmedTopic != baseline.topic || quiet != baseline.quiet
    }

    var body: some View {
        NavigationStack {
            LookForm {
                Section(label: "Channel") {
                    TextField("Name", text: $name).autocorrectionDisabled()
                    TextField("Topic", text: $topic, prompt: Text("一句话，进来的成员先读到"), axis: .vertical).lineLimit(1...3)
                }
                quietSection
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Text("Channel Settings").font(.headline) }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { if look.isClassic { Text("Cancel") } else { Text("Cancel").mono(15) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { commit() } label: {
                        if look.isClassic { Text("Save").fontWeight(.semibold) } else { Text("Save").mono(15, weight: .medium) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                    .disabled(working || trimmedName.isEmpty || !hasChanges)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var quietSection: some View {
        Section {
            if look.isClassic {
                Picker("Reduce Interruptions", selection: $quiet) {
                    ForEach(RoomQuietMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
            } else {
                PixelSegmentedSwitch(
                    options: RoomQuietMode.allCases.map { ($0.label, $0) },
                    selection: $quiet
                )
            }
        } header: {
            SectionLabel("Reduce Interruptions")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(RoomSettings.channelQuietSays(quiet, global: globalQuiet))
                if let saveError { Text(saveError).foregroundStyle(Theme.failed) }
            }
        }
    }

    private func commit() {
        let nameOut: String? = trimmedName != baseline.name ? trimmedName : nil
        let topicOut: String? = trimmedTopic != baseline.topic ? trimmedTopic : nil
        let quietOut: RoomQuietMode? = quiet != baseline.quiet ? quiet : nil
        guard nameOut != nil || topicOut != nil || quietOut != nil else { dismiss(); return }
        saveError = nil
        working = true
        Task {
            let problem = await save(nameOut, topicOut, quietOut)
            working = false
            if let problem { saveError = problem } else { dismiss() }
        }
    }
}

/// The room's pinned notes (docs/chatroom-v0.md §9): one text every member reads and replaces whole — what was agreed.
/// Shown as written, with who wrote them last and when; `Edit` makes them a box to write in, `Save` puts the whole
/// text in place of what was there.
struct RoomNotesSheet: View {
    let notes: RoomNotes?
    /// True once the Mac has them.
    let save: (String) async -> Bool
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var editing = false
    @State private var working = false
    @FocusState private var writing: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    if let notes, !editing {
                        Text("\(RoomWords.who(notes.by)) · \(RoomWords.day(notes.date)) \(RoomWords.time(notes.date))").mono(11.5).foregroundStyle(.secondary)
                    }
                    if editing {
                        TextEditor(text: $text)
                            .font(.system(size: 14, design: .monospaced))
                            .scrollContentBackground(.hidden)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($writing)
                            .frame(minHeight: 260)
                            .padding(8)
                            .grounded(look.isClassic ? Theme.panel : Color.clear, radius: Theme.Radius.card)
                            .framed(Theme.line, radius: Theme.Radius.card)
                        Text("所有成员都能读、能改这份笔记。保存会用这里的全文替换原来的内容。").font(.footnote).foregroundStyle(.secondary)
                    } else if let notes {
                        Text(notes.text).font(.system(size: 14, design: .monospaced)).foregroundStyle(Theme.ink).lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    } else {
                        Text("这个房间还没有置顶笔记。可以把约定、接口、待办写在这里，所有成员都能读、能改。").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(Theme.Space.l)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background { Theme.base.ignoresSafeArea() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { Text("Notes").font(.headline) }
                ToolbarItem(placement: .cancellationAction) {
                    Button { if editing && notes != nil { editing = false } else { dismiss() } } label: {
                        let word = editing ? "Cancel" : "Done"
                        if look.isClassic { Text(word) } else { Text(word).mono(15) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if editing {
                        Button {
                            Task { working = true; let done = await save(text); working = false; if done { dismiss() } }
                        } label: { if look.isClassic { Text("Save").fontWeight(.semibold) } else { Text("Save").mono(15, weight: .medium) } }
                        .tint(look.isClassic ? Theme.signal : Theme.ink)
                        .disabled(working || text == (notes?.text ?? ""))
                    } else {
                        Button { text = notes?.text ?? ""; editing = true; writing = true } label: { if look.isClassic { Text("Edit") } else { Text("Edit").mono(15, weight: .medium) } }
                            .tint(look.isClassic ? Theme.signal : Theme.ink)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(editing && text != (notes?.text ?? ""))
    }
}

/// 退代码 (user #290; on the phone #888): what putting a member's own edits back to the moment it was taken back to
/// would do — each file restored or removed — asked before it is done. One changed since by someone else is left
/// unless the user chooses to put back all (the Mac's `FilesBackSheet`).
struct FilesBackPage: View {
    let handle: String
    let files: [RewindFile]
    let put: (Bool) -> Void
    let cancel: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        NavigationStack {
            LookForm {
                Section {
                    if files.isEmpty {
                        Text("它在那之后没有改过文件。").foregroundStyle(Theme.secondaryInk)
                    }
                    ForEach(files) { f in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(Self.word(f)).font(.system(size: 12, weight: .semibold)).foregroundStyle(Self.tint(f)).frame(width: 56, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.path).code(13).lineLimit(2).truncationMode(.middle)
                                if f.changed { Text("之后被改过").font(.system(size: 12)).foregroundStyle(Theme.waiting) }
                            }
                        }
                    }
                } header: {
                    SectionLabel("@\(handle)")
                }
                if files.contains(where: { $0.changed && $0.unknown != true }) {
                    Section {
                        Button("Restore All, Including Changed", role: .destructive) { put(true) }
                    }
                }
            }
            .navigationTitle("Rewind Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Restore") { put(false) }.disabled(files.allSatisfy { $0.changed || $0.unknown == true })
                }
            }
        }
    }

    private static func word(_ f: RewindFile) -> String { f.unknown == true ? "无法恢复" : f.action == "remove" ? "删除" : "恢复" }
    private static func tint(_ f: RewindFile) -> Color { f.unknown == true ? Theme.secondaryInk : f.action == "remove" ? Theme.failed : Theme.signal }
}

/// A new session's folder in a room's sheet: typed (with the folders it may go on into, as zsh offers them,
/// path-completion/brief.md) or one used before, from the menu.
private struct NewSessionFolder<Trailing: View>: View {
    @Binding var folder: String
    @ViewBuilder let trailing: () -> Trailing
    @Environment(AppModel.self) private var app
    @Environment(\.interfaceLook) private var look
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Folder", text: $folder, prompt: Text("~/Projects/app"))
                    .code(14).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .focused($typing)
                Menu {
                    ForEach(app.terminals.recentFolders.prefix(12).map(MacPath.tilde), id: \.self) { f in Button(f) { folder = f } }
                } label: { LookGlyph(glyph: "▾", symbol: "folder", size: 15).foregroundStyle(look.isClassic ? Theme.signal : Theme.ink) }
                .accessibilityLabel("Recent Folders")
                trailing()
            }
            FolderSuggestions(text: $folder, active: typing)
        }
    }
}
