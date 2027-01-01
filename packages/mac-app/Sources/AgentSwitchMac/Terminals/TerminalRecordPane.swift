import AgentSwitchMacCore
import AppKit
import SwiftUI

// A pane's simple view (docs/simple-view-v0.md §5.2; demo `concepts/simple-view.html`, Mac): the record of the
// terminal's session in a reading column — what you said on the right, the agent's answers as Markdown, each run of
// work on one line that opens into its steps —, then what it is doing now and what waits for you; under it the reply
// box. It draws no terminal: the pane's screen is put away and holds no size, so the terminal can be in use on the
// phone meanwhile. It takes the system's light or dark (the terminal view is always dark).

struct TerminalRecordPane: View {
    /// Agents whose daemon `changes()` / `subagentChanges()` endpoints expose per-turn file diffs (`#8221`).
    static let changesAgents: Set<String> = ["claude-code", "codex", "grok"]

    let state: TerminalPaneState
    let model: TerminalsModel
    let focused: Bool
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @State private var changes: ChangesRequest?
    /// The reader is at the record's end (`RecordEnd`): `↓ Latest` is away.
    @State private var atEnd = true
    /// Where the record's end and its foot are as last laid out; out of the view's state, which a scroll would
    /// otherwise change on every frame.
    @State private var place = RecordPlace()
    @State private var dropping = false
    /// The side beside the record (its task list, the files it changed), where the pane is wide enough for one: out
    /// unless the user hid it (the reply box's menu, `Hide Side Pane`). Out by default since 2026-11-26 (user #475:
    /// it was there, and nobody found it).
    @AppStorage("terminals.recordSide") private var sideShown = true
    /// The browser tabs of this terminal's agent, for the side (read only while there is room for one and it is seen).
    @State private var browser = RecordBrowserWatch()
    @Environment(\.onScreen) private var onScreen

    /// The reading column at its widest (a pane with room to spare puts a side beside it, `RecordLayout`).
    static let column = CGFloat(RecordLayout.column)
    private static let end = "end"
    /// The pane, and the record in it: the end's place is read in both.
    private static let space = "pane"
    private static let inside = "record"

    struct ChangesRequest: Identifiable {
        let id = UUID()
        let harness: String
        let session: String
        var subagentId: String? = nil
        let work: String?
    }

    var body: some View {
        let record = state.record
        let info = state.session?.info
        let readOnly = info == nil ? state.readOnly : nil
        let working = info?.status == "working"
        let requests = state.session?.requests ?? []
        let source = record.sessionId.map { RecordSource(harness: record.agent, session: $0, client: model.client) }
        let files = RecordDisplay.changedFiles(record.items)
        GeometryReader { geo in
            // With room for both, the task list and the changed files stand beside the record (nothing to put there:
            // no side, the column alone).
            let room = sideShown ? RecordLayout.side(pane: geo.size.width) : nil
            let side = !record.plan.isEmpty || !files.isEmpty || !browser.tabs.tabs.isEmpty ? room : nil
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ScrollViewReader { scroller in
                        ScrollView {
                            // Not a lazy stack: one lays out only the rows on screen and guesses the height of the
                            // rest — for a record, whose rows run from a line to a screenful, by half or double —
                            // so its height moved with every change and its place with it, to where nothing is drawn
                            // (2026-10-13). The record shows few enough items to lay them all out (`PaneRecord.shown`).
                            VStack(alignment: .leading, spacing: 14) {
                                if let info { header(info, record) }
                                else if let readOnly { readOnlyHeader(readOnly, record) }
                                if record.earlierWaits {
                                    Button { record.earlier() } label: {
                                        HStack(spacing: 6) {
                                            if record.loadingEarlier { BrailleSpinner() }
                                            Text("Earlier").mono(Look.size(12, look), weight: .medium)
                                        }
                                        .frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(.plain).foregroundStyle(Color.signal)
                                }
                                if let setup = record.notices.first(where: { $0.id == "setup" }) {
                                    // Claude Code setting itself up on its screen (an isolated profile's first run): its
                                    // steps are there alone, so it is said, with the way there (user #486/#487, #490).
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(setup.text).font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.ink2)
                                        Button { model.setSimple(false, pane: state.id) } label: { BracketLabel(word: "Open Terminal", key: "⌘⇧E") }.buttonStyle(.plain)
                                    }
                                    .padding(.top, 12)
                                } else if !record.loaded {
                                    BrailleSpinner().foregroundStyle(Look.ink2).frame(maxWidth: .infinity).padding(.top, 24)
                                } else if record.items.isEmpty, record.sent.isEmpty, record.notices.isEmpty, !working, requests.isEmpty, record.choices == nil {
                                    if !record.hasSession, info?.status == "exited" {
                                        // It ended before it had a session: it did not start (a sign-in that timed out, a
                                        // missing program). What it said is on its own screen.
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text("没有启动起来就结束了。它最后说了什么在终端视图里。").font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.ink2)
                                            Button { model.setSimple(false, pane: state.id) } label: { BracketLabel(word: "Open Terminal", key: "⌘⇧E") }.buttonStyle(.plain)
                                        }
                                    } else {
                                        // A terminal seconds old with no session yet is still starting: said so, as a
                                        // record being read is (2026-10-08, user: cc进入的时候会有转圈加载的画面，codex没有).
                                        TimelineView(.periodic(from: .now, by: 1)) { context in
                                            let starting = !record.hasSession && (info.map { context.date.timeIntervalSince1970 * 1000 - Double($0.createdAt) < RecordDisplay.startingMs } ?? false)
                                            if starting {
                                                VStack(spacing: 8) {
                                                    BrailleSpinner().foregroundStyle(Look.ink2)
                                                    Text("Starting…").mono(Look.size(11, look)).foregroundStyle(Look.faint)
                                                }
                                                .frame(maxWidth: .infinity).padding(.top, 24)
                                            } else {
                                                Text(record.hasSession ? "还没有记录。" : "还没有开始对话。在下面回复，或切到终端视图。")
                                                    .font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.faint)
                                            }
                                        }
                                    }
                                }
                                let shownItems = record.shown(working: working)
                                let latestErrorId = RecordNoteDisplay.latestUnrecoveredErrorId(in: shownItems)
                                let canRetryTurn = readOnly == nil && info != nil && info?.status != "exited" && !working && record.retry == nil && requests.isEmpty
                                let allSubagents = record.allSubagents
                                ForEach(shownItems) { item in
                                    RecordRow(
                                        item: item,
                                        verbose: record.verbose,
                                        running: working && item.id == record.items.last?.id && item.kind == .work,
                                        isLatestUnrecoveredError: item.id == latestErrorId,
                                        retrying: record.sending,
                                        onRetry: canRetryTurn ? { record.answer("continue") } : nil,
                                        source: source,
                                        subagents: allSubagents,
                                        onOpenSubagent: { subId, itemIds in record.openTurnSubagent(subId, itemSubagentIds: itemIds) },
                                        own: { place.own = Date() },
                                        showFile: { model.files?.show(file: $0.path) }
                                    ) {
                                        if let session = record.sessionId { changes = ChangesRequest(harness: record.agent, session: session, work: item.id) }
                                    }
                                }
                                // What it is writing now (docs/simple-view-v0.md §5.14), as its answer will read.
                                if let writing = record.writing { RecordWriting(writing: writing) }
                                if working, requests.isEmpty {
                                    // Running subagents are pinned in `RecordDock` above the composer (`#5887`),
                                    // so skip duplicating them in `RecordNowLine`.
                                    RecordNowLine(activity: record.activity, subagents: [], since: record.activitySince, progress: record.progress, retry: record.retry)
                                }
                                if let session = state.session {
                                    ForEach(requests) { request in
                                        Group {
                                            if request.isQuestion {
                                                TerminalQuestionCard(request: request, model: session, keys: focused && request.id == session.first?.id)
                                            } else {
                                                TerminalApprovalCard(request: request, model: session, keys: focused && request.id == session.first?.id)
                                            }
                                        }
                                        .frame(maxWidth: 480, alignment: .leading)
                                    }
                                }
                                // A list of its own on its screen (Codex's `/model`, a question of its own): the same rows here.
                                if let choices = record.choices, requests.isEmpty {
                                    RecordChoiceCard(said: choices.said, rows: choices.options.map { ($0.label, $0.detail, $0.key) }, selected: choices.selected,
                                                     foot: "这是它自己屏幕上的列表：点一行，等于在终端里选中并回车。", openTerminal: { model.setSimple(false, pane: state.id) }) { record.choose($0) }
                                } else if info?.status == "waiting", requests.isEmpty {
                                    RecordPromptNote(openTerminal: { model.setSimple(false, pane: state.id) })
                                } else if !working, requests.isEmpty {
                                    // What its last message asks, with the answers it offers (Codex): one of them as your reply.
                                    ForEach(Array(record.openQuestions.enumerated()), id: \.offset) { _, question in
                                        RecordChoiceCard(said: ScreenChoices.said(title: question.title, text: nil), rows: question.options.map { ($0, nil, nil) }, selected: nil,
                                                         foot: "点一个作为回复发出；也可以在下面自己写。", openTerminal: nil) { record.answer(question.options[$0]) }
                                    }
                                }
                                if info?.status == "exited" {
                                    Text("Exited").mono(Look.size(11, look)).foregroundStyle(Look.faint).frame(maxWidth: .infinity)
                                }
                                Color.clear.frame(height: 1).id(Self.end)
                                    .background(GeometryReader { g in
                                        Color.clear.preference(key: RecordEndEdge.self, value: [g.frame(in: .named(Self.space)).maxY, g.frame(in: .named(Self.inside)).maxY])
                                    })
                            }
                            .coordinateSpace(name: Self.inside)
                            .frame(maxWidth: Self.column, alignment: .leading)
                            .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 14)
                            .frame(maxWidth: .infinity)
                            .background(ThinScrollers())
                        }
                        // The end is what matters: there when it opens, and following it while the reader is there.
                        // A record already read when its view comes up (the window opened again, a pane switched back
                        // to it) has no change to hear of: it starts at its end, and is put there once laid out
                        // (2026-10-10, user: 打开窗口之后简略视图都会自动拉到最上面).
                        .defaultScrollAnchor(.bottom)
                        .onAppear {
                            guard record.loaded else { return }
                            DispatchQueue.main.async { scroller.scrollTo(Self.end, anchor: .bottom) }
                        }
                        .onChange(of: record.loaded) { scroller.scrollTo(Self.end, anchor: .bottom) }
                        .onChange(of: requests.count) { scroller.scrollTo(Self.end, anchor: .bottom) }
                        // What floats over the record's end; the record scrolls under it, and ends above it.
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            VStack(spacing: 0) {
                                // Over the record, just above the foot: it takes no room of its own, so the record's
                                // end is where it was whether it shows or not.
                                Color.clear.frame(height: 0).overlay(alignment: .bottom) {
                                    if !atEnd {
                                        Button { withAnimation(.snappy(duration: 0.2)) { scroller.scrollTo(Self.end, anchor: .bottom) } } label: {
                                            Text("↓ Latest").mono(Look.size(11.5, look), weight: .medium).foregroundStyle(Look.ink)
                                                .padding(.horizontal, 10).padding(.vertical, 5)
                                                .grounded(Look.panel, radius: look.isClassic ? 13 : 0)
                                                .framed(Look.line, radius: look.isClassic ? 13 : 0)
                                                .lifted()
                                        }
                                        .buttonStyle(.plain)
                                        .fixedSize()
                                    }
                                }
                                // The sealed reply (⌘⇧V, the status bar's lock) and the page's word about it, as over a terminal's screen.
                                if focused, let session = state.session, session.composing || session.notice != nil {
                                    VStack(spacing: 8) {
                                        if let notice = session.notice { NoticeLine(text: notice) }
                                        if session.composing { SealBox(model: session) }
                                    }
                                    .frame(maxWidth: Self.column)
                                    .padding(.horizontal, 24).padding(.top, 8)
                                }
                                if let readOnly {
                                    ReadOnlyRecordDock(readOnly: readOnly, paneId: state.id, record: record, model: model, sideShown: $sideShown) {
                                        if let session = record.sessionId { changes = ChangesRequest(harness: record.agent, session: session, work: nil) }
                                    }
                                } else {
                                    RecordDock(state: state, model: model, focused: focused, working: working, waiting: !requests.isEmpty || info?.status == "waiting",
                                               beside: side != nil, sideShown: $sideShown) {
                                        if let session = record.sessionId { changes = ChangesRequest(harness: record.agent, session: session, work: nil) }
                                    }
                                }
                            }
                            .background(GeometryReader { g in Color.clear.preference(key: RecordFootEdge.self, value: g.frame(in: .named(Self.space)).minY) })
                        }
                        .coordinateSpace(name: Self.space)
                        // Where the end is: a reader there follows what the record does (`RecordEnd`).
                        .onPreferenceChange(RecordEndEdge.self) { edge in
                            guard edge.count == 2 else { return }
                            if laidOut(end: edge[0], length: edge[1]) { scroller.scrollTo(Self.end, anchor: .bottom) }
                        }
                        .onPreferenceChange(RecordFootEdge.self) { if laidOut(foot: $0) { scroller.scrollTo(Self.end, anchor: .bottom) } }
                    }
                }
                if let side {
                    // The classic look: the side pane is a card as the page's own columns are (§8.1).
                    if look.isClassic { HairRule(color: .clear, vertical: true) }
                    RecordSidePane(record: record, files: files, browser: browser, openTab: { key, tab in model.onShowTab(key, tab) })
                        .frame(width: max(0, side - Look.panelGap))
                        .clipped()
                        .sideCard(leading: 0, trailing: Look.panelGap, bottom: Look.panelGap)
                        .padding(.top, Look.panelGap)
                        .contextMenu { Button("Hide Side Pane") { sideShown = false } }
                }
            }
            // The agent's tabs are asked for while a side could stand here and the pane is seen.
            .task(id: "\(info?.id ?? "")|\(room != nil && onScreen)") { browser.follow(terminal: info?.id, client: model.client, on: room != nil && onScreen) }
            // Read-only live record polling (`#6312`): ETag 304 every ~2s strictly while visible on screen.
            .task(id: readOnly.map { "rec|\($0.summary.harness)|\($0.summary.sessionId)|\(onScreen)" } ?? "") {
                guard readOnly != nil, onScreen, !record.isStaged else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    await record.refreshReadOnlyIfChanged()
                }
            }
            // External lock-release polling (`#6312`): `/elsewhere` every ~2.5s strictly while visible on screen.
            .task(id: readOnly.map { "lock|\($0.summary.harness)|\($0.summary.sessionId)|\(onScreen)" } ?? "") {
                guard readOnly != nil, onScreen, !record.isStaged else { return }
                while !Task.isCancelled {
                    let keepPolling = await model.pollReadOnlyElsewhere(pane: state.id)
                    guard keepPolling, !Task.isCancelled else { return }
                    try? await Task.sleep(for: .milliseconds(2500))
                }
            }
        }
        .onDisappear { browser.stop() }
        .background {
            ZStack(alignment: .top) {
                Look.ground
                if holidayTheme.isChristmas {
                    // MainBar owns the top sky gradient; keep only particles here so single and split panes never show a hard tint step.
                    ChristmasSnowfallBand(height: 96, density: 28, includeSky: false)
                } else if holidayTheme.isNewYear {
                    ChristmasSnowfallBand(height: 156, density: 28, backdropSoft: true, includeSky: false)
                }
            }
        }
        // Files dropped anywhere on the record are the reply's (on a terminal's screen they are typed at once).
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            guard readOnly == nil, info != nil, info?.status != "exited" else { return false }
            RecordPage.load(providers) { urls in
                model.focus(pane: state.id)
                record.attach(urls: urls)
            }
            return true
        }
        .overlay { if dropping { Rectangle().strokeBorder(Color.signal, lineWidth: 1).allowsHitTesting(false) } }
        .overlay {
            if let subId = record.openSubagentId, let sessionId = record.sessionId {
                SubagentViewerModal(
                    initialSubId: subId,
                    scope: record.openSubagentScope,
                    harness: record.agent,
                    sessionId: sessionId,
                    subagents: record.allSubagents,
                    parentRequests: requests,
                    client: model.client,
                    stagedRecords: stagedSubagentRecords(of: record),
                    onSelectSubagent: { record.selectOpenSubagent($0) },
                    onShowFile: { model.files?.show(file: $0.path) },
                    onClose: { record.closeSubagent() }
                )
            }
        }
        .sheet(item: $changes) { request in
            RecordChangesSheet(request: request, client: model.client)
        }
    }

    private func stagedSubagentRecords(of record: PaneRecord) -> [String: SubagentRecordResponse] {
        #if DEBUG
        record.stagedSubagentRecords
        #else
        [:]
        #endif
    }

    /// The end or the foot laid out anew: whether the reader is at the end now — said to the record too, which lets go
    /// of its earlier items only under a reader who is there — and (true) whether the record is to be put at its end.
    private func laidOut(end: CGFloat? = nil, length: CGFloat? = nil, foot: CGFloat? = nil) -> Bool {
        // A part the reader opened a moment ago is their own doing: once.
        let own = place.own.map { Date().timeIntervalSince($0) < 0.5 } ?? false
        if own, length != nil { place.own = nil }
        let follow = place.end.laidOut(end: end.map(Double.init), length: length.map(Double.init), foot: foot.map(Double.init), own: own)
        let now = place.end.atEnd
        if state.record.atEnd != now { state.record.atEnd = now }
        if atEnd != now { atEnd = now }
        return follow
    }

    private func header(_ info: TerminalInfo, _ record: PaneRecord) -> some View {
        let baseModels = model.profileModels[info.harness]?[info.profileId ?? "default"]?.models ?? model.models[info.harness] ?? []
        let modelName = RecordDisplay.modelLabel(RecordDisplay.model(now: record.modelNow ?? info.modelNow, record: record.usage?.model, started: info.model), in: baseModels)
        let canHandoff = model.canHandOffToChatGPT(info)
        return HStack(alignment: .top, spacing: 12) {
            // The mark alone, no frame round it (user #535).
            AgentLogo(harness: info.harness, size: 34, bare: true).padding(.top, 4)
            VStack(alignment: .leading, spacing: 5) {
                Text(info.name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Look.ink).textSelection(.enabled).lineLimit(2)
                Text([TerminalListText.agentName(info.harness), modelName, state.session?.gitWords].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .mono(Look.size(11.5, look)).foregroundStyle(Look.ink2).lineLimit(1)
                Text(DisplayPath.short(info.workdir, home: NSHomeDirectory())).font(.system(size: Look.size(11.5, look), design: .monospaced)).foregroundStyle(Look.ink2)
                    .lineLimit(1).truncationMode(.middle)
            }
            if canHandoff {
                Spacer(minLength: 8)
                MenuButton(entries: {
                    [
                        MenuEntry(title: "Hand off to ChatGPT", symbol: "arrow.up.forward.app", action: { model.handOffToChatGPT(info) }),
                        .separator,
                        MenuEntry(title: record.verbose ? "Transcript: Normal" : "Transcript: Verbose", action: { record.verbose.toggle() }),
                        MenuEntry(title: sideShown ? "Hide Side Pane" : "Show Side Pane", action: { sideShown.toggle() }),
                    ]
                }, help: "Session Actions") {
                    LookGlyph(glyph: "⋯", symbol: "ellipsis", size: 13)
                        .foregroundStyle(Look.ink2)
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isHandingOff(terminal: info))
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
    }

    private func readOnlyHeader(_ readOnly: ReadOnlySession, _ record: PaneRecord) -> some View {
        let summary = readOnly.summary
        let baseModels = model.models[summary.harness] ?? []
        let modelName = RecordDisplay.modelLabel(record.usage?.model, in: baseModels)
        let title = summary.title.isEmpty ? "(Untitled)" : summary.title
        let canHandoff = model.canHandOffToChatGPT(summary)
        return HStack(alignment: .top, spacing: 12) {
            AgentLogo(harness: summary.harness, size: 34, bare: true).padding(.top, 4)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Look.ink).textSelection(.enabled).lineLimit(2)
                Text([TerminalListText.agentName(summary.harness), modelName, "Read-only"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .mono(Look.size(11.5, look)).foregroundStyle(Look.ink2).lineLimit(1)
                Text(DisplayPath.short(summary.cwd, home: NSHomeDirectory())).font(.system(size: Look.size(11.5, look), design: .monospaced)).foregroundStyle(Look.ink2)
                    .lineLimit(1).truncationMode(.middle)
            }
            if canHandoff {
                Spacer(minLength: 8)
                MenuButton(entries: {
                    [
                        MenuEntry(title: "Hand off to ChatGPT", symbol: "arrow.up.forward.app", action: { model.handOffToChatGPT(summary) }),
                        .separator,
                        MenuEntry(title: record.verbose ? "Transcript: Normal" : "Transcript: Verbose", action: { record.verbose.toggle() }),
                    ]
                }, help: "Session Actions") {
                    LookGlyph(glyph: "⋯", symbol: "ellipsis", size: 13)
                        .foregroundStyle(Look.ink2)
                        .frame(width: 26, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isHandingOff(sessionId: summary.sessionId))
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 2)
    }
}

/// Where a pane's record is as last laid out.
private final class RecordPlace {
    var end = RecordEnd()
    /// When the reader last opened or closed a part of the record.
    var own: Date?
}

/// The record's end: its place in the pane, and in the record (how long the record is). Empty: not laid out.
private struct RecordEndEdge: PreferenceKey {
    static let defaultValue: [CGFloat] = []
    static func reduce(value: inout [CGFloat], nextValue: () -> [CGFloat]) { if value.isEmpty { value = nextValue() } }
}

/// The top of what floats at the record's foot, in the pane (`.infinity`: not laid out).
private struct RecordFootEdge: PreferenceKey {
    static let defaultValue: CGFloat = .infinity
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = min(value, nextValue()) }
}

/// One item of the record.
struct RecordRow: View {
    let item: RecordItem
    let verbose: Bool
    let running: Bool
    let isLatestUnrecoveredError: Bool
    let retrying: Bool
    let onRetry: (() -> Void)?
    /// Where a message's pictures and a step whole are asked for (absent before the session is known).
    let source: RecordSource?
    /// Known subagent summaries for matching `.agent` steps into clickable drill-down rows (`#5887`).
    var subagents: [SubagentSummary] = []
    /// Opens a matched subagent id in the Option A modal viewer along with all subagent IDs from this `RecordItem` (`#5984`).
    var onOpenSubagent: ((String, Set<String>) -> Void)? = nil
    /// The reader is opening or closing a part of it: the record's length changes by their doing.
    let own: () -> Void
    /// An answer's file (docs/simple-view-v0.md §5.16): the Files column at it.
    let showFile: (RecordFile) -> Void
    let showChanges: () -> Void
    @State private var open = false
    @State private var whole = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        switch item.kind {
        case .user where item.from != nil:
            // Another session's message (docs/talk-v0.md §10.5): not yours, so not your bubble — on the agent's side,
            // under who sent it.
            VStack(alignment: .leading, spacing: 3) {
                Text("From \(item.from?.isEmpty == false ? item.from! : "Another Session") · \(TerminalListText.age(since: item.at, classic: look.isClassic))")
                    .mono(Look.size(10.5, look)).foregroundStyle(Look.faint)
                TypedText(text: item.text, size: Look.typed, lineSpacing: 5)
                    .foregroundStyle(Look.ink)
                    .padding(.leading, 11).padding(.trailing, 13).padding(.vertical, look.isClassic ? 8 : 9)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.signal).frame(width: look.isClassic ? 3 : 2) }
                    .grounded(Look.panel, radius: look.isClassic ? 10 : 0)
                    .framed(look.isClassic ? Color.clear : Look.line, radius: look.isClassic ? 10 : 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        case .user:
            VStack(alignment: .trailing, spacing: 3) {
                // Typed while it worked: it has not read it yet.
                // In the classic look only `Queued` stands over it; when it was said is under the pointer (2026-11-11:
                // a time over every message was one more small grey line between each two turns).
                if item.queued || !look.isClassic {
                    Text(item.queued ? "Queued" : TerminalListText.age(since: item.at, classic: look.isClassic)).mono(Look.size(10.5, look)).foregroundStyle(Look.faint)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if !item.text.isEmpty { UserBox(text: item.text, faded: item.queued).help(item.queued ? "" : TerminalListText.age(since: item.at, classic: look.isClassic)) }
                if item.images > 0 {
                    if let source, source.supportsPictures { RecordPictures(source: source, item: item.id, count: item.images) }
                    else { Text(item.images == 1 ? "1 image" : "\(item.images) images").mono(Look.size(10.5, look)).foregroundStyle(Look.ink2) }
                }
            }
            .padding(.top, 4)
        case .answer:
            let head = whole ? nil : RecordDisplay.preview(item.text)
            VStack(alignment: .leading, spacing: 6) {
                // Process summary (`thinking`) sits behind a subtle left guide rail and slight indent so it
                // reads cleanly distinct from both the Worked bar above and the full-contrast final reply below (#6951).
                if !item.text.isEmpty {
                    if item.thinking {
                        MarkdownBlocks(
                            text: head ?? item.text,
                            size: max(11.5, Look.prose(look).size - 0.5),
                            color: Look.ink2,
                            lineSpacing: Look.prose(look).lineSpacing,
                            blockSpacing: Look.prose(look).blockSpacing
                        )
                        .padding(.leading, 11)
                        .padding(.vertical, 2)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(Look.line)
                                .frame(width: 1.5)
                        }
                    } else {
                        MarkdownBlocks(
                            text: head ?? item.text,
                            size: Look.prose(look).size,
                            color: Look.ink,
                            lineSpacing: Look.prose(look).lineSpacing,
                            blockSpacing: Look.prose(look).blockSpacing
                        )
                    }
                }
                if !item.files.isEmpty { RecordFileChips(files: item.files, show: showFile) }
                if head != nil {
                    Button { own(); whole = true } label: { Text("Show More").mono(Look.size(12, look), weight: .medium) }.buttonStyle(.plain).foregroundStyle(Color.signal)
                } else if item.clipped {
                    Text("这条回答很长，只读入了开头。").font(.system(size: Look.size(11.5, look))).foregroundStyle(Look.faint)
                }
            }
        case .work:
            work
        case .note:
            RecordNoteView(
                item: item,
                isLatestUnrecovered: isLatestUnrecoveredError,
                retrying: retrying,
                onRetry: onRetry,
                own: own
            )
        }
    }

    /// A run of work: one line (`Worked 1m 12s · Read 1 · Ran 2 · Edited 1`) with the lines it added and took away
    /// beside it; opened, each step on a line.
    private var work: some View {
        // Each with its place among the run's steps: that is how one is asked for whole.
        let steps = Array(item.steps.enumerated()).filter { verbose || $0.element.kind != .think }
        let agentSteps = steps.filter { $0.element.kind == .agent }
        let itemAgentIds: Set<String> = Set(agentSteps.compactMap { entry in
            SubagentTree.match(step: entry.element, in: subagents)?.id ?? entry.element.subagentId
        }.filter { !$0.isEmpty })
        let clickableAgents = agentSteps.compactMap { entry -> (offset: Int, row: SubagentInlineRow)? in
            guard let row = clickableSubagentStep(entry.element, itemAgentIds: itemAgentIds) else { return nil }
            return (entry.offset, row)
        }
        let onlyAgents = !steps.isEmpty && agentSteps.count == steps.count && clickableAgents.count == agentSteps.count && onOpenSubagent != nil
        let shown = open || verbose || PaneRecord.previewOpenStep?.hasPrefix("\(item.id)/") == true
        return VStack(alignment: .leading, spacing: 6) {
            if !onlyAgents {
                HStack(spacing: 8) {
                    RecordWorkSummaryPill(
                        summary: RecordDisplay.summary(item, running: running),
                        open: shown,
                        running: running,
                        expandable: !verbose && !steps.isEmpty
                    ) {
                        own()
                        open.toggle()
                    }
                    if let stat = RecordDisplay.stat(item.steps) {
                        Button(action: showChanges) { RecordDiffStat(added: stat.added, removed: stat.removed) }
                            .buttonStyle(.plain)
                            .help("Changes")
                    }
                    Spacer(minLength: 0)
                }
            }
            if onlyAgents {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(clickableAgents, id: \.offset) { entry in
                        entry.row
                    }
                }
            } else if shown {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(steps, id: \.offset) { index, step in
                        if step.kind == .agent, let row = clickableSubagentStep(step, itemAgentIds: itemAgentIds) {
                            row
                        } else {
                            RecordStepLine(
                                step: step,
                                verbose: verbose,
                                source: source,
                                work: item.id,
                                index: index,
                                opened: PaneRecord.previewOpenStep == "\(item.id)/\(index)",
                                indented: false,
                                own: own,
                                onOpenSubagent: step.kind == .agent ? subagentTapAction(for: step, itemAgentIds: itemAgentIds) : nil
                            )
                        }
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Look.panel.opacity(look.isClassic ? 0.55 : 0.75))
                .overlay(alignment: .leading) {
                    Rectangle().fill(Look.line).frame(width: 1.5)
                }
                .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                        .strokeBorder(Look.line.opacity(look.isClassic ? 0.65 : 1), lineWidth: 1)
                )
                .padding(.leading, 4)
            } else if !clickableAgents.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(clickableAgents, id: \.offset) { entry in
                        entry.row
                    }
                }
            }
        }
    }

    private func subagentTapAction(for step: RecordStep, itemAgentIds: Set<String>) -> ((RecordStep) -> Void)? {
        guard let onOpenSubagent else { return nil }
        let targetId = SubagentTree.match(step: step, in: subagents)?.id ?? step.subagentId
        guard let targetId, !targetId.isEmpty else { return nil }
        return { _ in onOpenSubagent(targetId, itemAgentIds.union([targetId])) }
    }

    private func clickableSubagentStep(_ step: RecordStep, itemAgentIds: Set<String>) -> SubagentInlineRow? {
        guard let onOpenSubagent else { return nil }
        if let matched = SubagentTree.match(step: step, in: subagents) {
            return SubagentInlineRow(summary: matched, fallbackNote: step.note) { onOpenSubagent(matched.id, itemAgentIds.union([matched.id])) }
        }
        if let sid = step.subagentId, !sid.isEmpty {
            return SubagentInlineRow(step: step) { onOpenSubagent(sid, itemAgentIds.union([sid])) }
        }
        return nil
    }
}

/// A part that folds: `▸ ▾`, the system's chevrons in the classic look.
struct RecordFold: View {
    let open: Bool
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Group {
            if look.isClassic { Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold)) }
            else { PixelIconView(icon: open ? .chevronDown : .chevronRight) }
        }
        .foregroundStyle(Look.faint)
        .frame(width: 11)
    }
}

/// Lines in and out: `+14 −2`.
struct RecordDiffStat: View {
    let added: Int
    let removed: Int
    /// Without its ground (inside a row that has one).
    var plain = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 5) {
            Text("+\(added)").foregroundStyle(Color.ok)
            Text("−\(removed)").foregroundStyle(Color.failed)
        }
        .font(.system(size: Look.size(11, look), weight: .medium, design: .monospaced))
        // Its own width always: squeezed by a long file name, it stood one digit to a line (user #916).
        .fixedSize()
        .padding(.horizontal, plain ? 0 : 6).padding(.vertical, plain ? 0 : 2)
        .background(plain ? Color.clear : Look.code, in: RoundedRectangle(cornerRadius: look.isClassic ? 5 : 0, style: .continuous))
    }
}

/// What it is doing now: the tool, what on, and for how long; each sub-agent on a line of its own under it.
private struct RecordNowLine: View {
    @Environment(\.interfaceLook) private var look
    let activity: TerminalActivity?
    let subagents: [TerminalSubagent]
    let since: Date?
    /// How far the turn has come, as the agent's own screen counts it: the number moves while it thinks, which a
    /// clock alone does not say (2026-10-08, user: working 建议加上token数量，不然都不知道是不是卡死了).
    var progress: TurnProgress? = nil
    /// What it waits for before it tries its service again: said in place of the tool, with the countdown, in the
    /// waiting colour (user #943: 只看到它在转、不知道卡在网络重试).
    var retry: TerminalRetry? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let retry { retryRow(retry) } else { workRow }
            ForEach(subagents) { agent in
                HStack(spacing: 7) {
                    if look.isClassic {
                        Image(systemName: RecordDisplay.symbol(.agent)).font(.system(size: 11.5)).foregroundStyle(Look.ink2).frame(width: 16, alignment: .center)
                    }
                    HStack(spacing: 7) {
                        Text(agent.name).mono(Look.size(11.5, look), weight: .medium).lineLimit(1)
                        Text(agent.doing).font(.system(size: Look.size(11.5, look), design: .monospaced)).lineLimit(1)
                    }
                    .foregroundStyle(Look.ink2)
                    .shimmer()
                    Spacer(minLength: 0)
                }
                .padding(.leading, 17)
            }
        }
    }

    private var workRow: some View {
        HStack(spacing: 7) {

            // Still going: its words are quiet, a band of light running across them — and that says it, so no
            // spinner turns beside them (2026-10-07, user: 加载图标实际上转圈圈可以去掉了，有流光特效的话). The classic
            // look has the small picture a step of that kind has; the pixel look, its words alone.
            if look.isClassic, let symbol = RecordDisplay.toolSymbol(activity?.tool) {
                Image(systemName: symbol).font(.system(size: 11.5)).foregroundStyle(Look.ink2).frame(width: 16, alignment: .center)
            }
            HStack(spacing: 7) {
                if let activity {
                    Text(RecordDisplay.toolWord(activity.tool)).mono(Look.size(11.5, look), weight: .semibold).lineLimit(1)
                    if let note = activity.note, !note.isEmpty {
                        Text(note).font(.system(size: Look.size(12.5, look))).lineLimit(1)
                    } else {
                        Text(activity.target).font(.system(size: Look.size(11.5, look), design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    }
                } else {
                    Text("Working").mono(Look.size(11.5, look), weight: .semibold)
                }
            }
            .foregroundStyle(Look.ink2)
            .shimmer()
            Spacer(minLength: 4)
            if let tokens = RecordDisplay.turnTokens(progress) {
                Text(tokens).mono(Look.size(10.5, look)).foregroundStyle(Look.faint).monospacedDigit().lineLimit(1).fixedSize()
                    .contentTransition(.numericText())
            }
            if let since {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(RecordDisplay.clock(Int(context.date.timeIntervalSince(since)))).mono(Look.size(10.5, look)).foregroundStyle(Look.faint).monospacedDigit()
                }
            }
        }
    }

    private func retryRow(_ retry: TerminalRetry) -> some View {
        HStack(spacing: 7) {
            if look.isClassic {
                Image(systemName: "arrow.clockwise").font(.system(size: 11.5)).frame(width: 16, alignment: .center)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(retry.line(at: context.date)).mono(Look.size(11.5, look), weight: .semibold).lineLimit(1).truncationMode(.middle).monospacedDigit()
            }
            Spacer(minLength: 4)
            if let since {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(RecordDisplay.clock(Int(context.date.timeIntervalSince(since)))).mono(Look.size(10.5, look)).foregroundStyle(Look.faint).monospacedDigit()
                }
            }
        }
        .foregroundStyle(Color.waiting)
        .accessibilityElement(children: .combine)
    }
}

/// Rows to take one of: a list the agent's own screen shows, or the answers its last message offers. As the question
/// card of a Claude Code question reads: what is asked, the rows numbered, a line on what taking one does.
private struct RecordChoiceCard: View {
    /// What is asked, over the rows: the question, and with a list off the agent's screen whatever else it says there
    /// (which folder, what trusting it allows — docs/simple-view-v0.md §5.17).
    let said: [ScreenChoices.Line]
    let rows: [(label: String, detail: String?, key: String?)]
    /// Where the selection stands on its screen (nil: nothing is selected, the rows are answers to send).
    let selected: Int?
    let foot: String
    let openTerminal: (() -> Void)?
    let take: (Int) -> Void
    @Environment(\.interfaceLook) private var look
    @State private var hovered: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !said.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(said) { line in
                        Text(line.text)
                            .font(.system(size: Look.size(line.asks ? 12.5 : 12, look), weight: line.asks ? .semibold : .regular))
                            .foregroundStyle(line.asks ? Look.ink : Look.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    Button { take(index) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            let badge = row.key.flatMap { $0.isEmpty ? nil : $0 } ?? "\(index + 1)"
                            Text(badge).mono(Look.size(11, look), weight: .medium).foregroundStyle(index == selected ? Color.signal : Look.faint).frame(width: 18, alignment: .trailing)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.label).font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.ink).fixedSize(horizontal: false, vertical: true)
                                if let detail = row.detail, !detail.isEmpty {
                                    Text(detail).font(.system(size: Look.size(11, look))).foregroundStyle(Look.ink2).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(hovered == index || index == selected ? Look.code : Color.clear, in: RoundedRectangle(cornerRadius: look.isClassic ? 6 : 0, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovered = $0 ? index : (hovered == index ? nil : hovered) }
                }
            }
            HStack(spacing: 10) {
                Text(foot).font(.system(size: Look.size(11, look))).foregroundStyle(Look.faint).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if let openTerminal { Button(action: openTerminal) { BracketLabel(word: "Open Terminal", key: "⌘⇧E") }.buttonStyle(.plain) }
            }
        }
        .padding(12)
        .frame(maxWidth: 520, alignment: .leading)
        .grounded(Look.panel, radius: Look.cardRadius)
        .framed(look.isClassic ? Look.line : Look.ink2, radius: Look.cardRadius)
        .lifted()
    }
}

/// The program drew something of its own and waits (a menu, a login): the record does not show it.
private struct RecordPromptNote: View {
    let openTerminal: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Waiting").mono(Look.size(12, look), weight: .semibold).foregroundStyle(Color.waiting)
            Text("程序在等你操作。这是它自己画的界面，记录里没有：切到终端视图回答。").font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: openTerminal) { BracketLabel(word: "Open Terminal", key: "⌘⇧E") }.buttonStyle(.plain)
        }
        .padding(12)
        .frame(maxWidth: 480, alignment: .leading)
        .grounded(Look.panel, radius: Look.cardRadius)
        .framed(look.isClassic ? Look.line : Look.ink2, radius: Look.cardRadius)
        .lifted()
    }
}

/// Over the record's end: the reply in a box of its own, floating — the record runs out under it, no bar across the
/// pane (2026-10-07, user: 下面这个对话框横跨了一整条太突兀了，官方app都是悬浮的). In the box: the agent's task list
/// on a line (while the pane has no side for it), the reply's files, the reply, and a foot with `+`, how it asks, its
/// model, how full its context is and the send key. ↩ sends, ⇧↩ starts a new line; while it works and nothing is
/// typed, the key stops it.
/// Under the reply box (docs/simple-view-v0.md §5.25; user #599): how full the context is (`Context 28%`) and the
/// account's allowances (`5h 12% · 7d 40%`), one near its end in the colour of what needs you; the pointer on one says
/// how full in tokens, or when it starts afresh.
private struct UsageFoot: View {
    let line: UsageLine
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if !line.isEmpty {
            HStack(spacing: 0) {
                if let context = line.context { part(context, near: false, help: line.contextHelp) }
                ForEach(Array(line.limits.enumerated()), id: \.offset) { i, limit in
                    if i > 0 || line.context != nil { Text(" · ").mono(Look.size(10.5, look)).foregroundStyle(Look.faint) }
                    part(limit.text, near: limit.near, help: limit.help)
                }
            }
            .lineLimit(1)
        }
    }

    @ViewBuilder private func part(_ text: String, near: Bool, help: String?) -> some View {
        let label = Text(text).mono(Look.size(10.5, look)).foregroundStyle(near ? Color.waiting : Look.faint)
        if let help { label.help(help) } else { label }
    }
}

/// Bottom action bar replacing the composer while viewing an externally-occupied session in read-only live mode (`#6312`).
private struct ReadOnlyRecordDock: View {
    let readOnly: ReadOnlySession
    let paneId: Int
    let record: PaneRecord
    let model: TerminalsModel
    @Binding var sideShown: Bool
    let lastTurnChanges: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.onScreen) private var onScreen
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let state = readOnly.state
        let acting = model.readOnlyActing.contains(paneId)
        let cardRadius: CGFloat = look.isClassic ? Look.cardRadius : 0
        let btnRadius: CGFloat = look.isClassic ? Look.controlRadius : 0
        VStack(alignment: .leading, spacing: 6) {
            if let error = record.error {
                DockErrorBanner(message: error, onDismiss: { record.dismissError() })
            }
            if !record.runningSubagents.isEmpty {
                SubagentRunningBar(subagents: record.runningSubagents) { id in
                    record.openRunningSubagent(id)
                }
            }
            HStack(spacing: 10) {
                if state.isAvailable {
                    StatusMark(level: .ok)
                } else if look.isClassic {
                    PulsingDot(color: NSColor(Color.waiting), lineWidth: 1.1, pulsing: onScreen && !reduceMotion,
                               paletteVersion: PaletteColorTokens.shared.version)
                        .frame(width: 7, height: 7)
                } else {
                    StatusMark(level: .warning)
                }
                Text(state.statusText)
                    .font(look.isClassic ? .system(size: 12.5, weight: state.isAvailable ? .medium : .regular) : .system(size: 12, design: .monospaced))
                    .foregroundStyle(state.isAvailable ? Look.ink : Look.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if acting {
                    HStack(spacing: 6) {
                        BrailleSpinner(size: 12).foregroundStyle(Look.ink2)
                        Text("Opening…").mono(Look.size(11.5, look)).foregroundStyle(Look.faint)
                    }
                } else {
                    if state.canFork {
                        Button { model.forkReadOnly(pane: paneId) } label: {
                            Text(look.isClassic ? "Fork" : "[ Fork ]")
                                .font(look.isClassic ? .system(size: 12, weight: .medium) : .system(size: 11.5, design: .monospaced))
                                .foregroundStyle(state.isAvailable ? Look.ink2 : Look.ink)
                                .padding(.horizontal, look.isClassic ? 11 : 6)
                                .padding(.vertical, look.isClassic ? 5 : 4)
                                .background(RoundedRectangle(cornerRadius: btnRadius, style: .continuous).fill(look.isClassic && !state.isAvailable ? Look.raised : Color.clear))
                                .overlay(RoundedRectangle(cornerRadius: btnRadius, style: .continuous).strokeBorder(look.isClassic ? Look.line : Color.clear, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(model.opening != nil)
                    }
                    if state.canTakeOver {
                        Button { model.takeOverReadOnly(pane: paneId) } label: {
                            Text(look.isClassic ? state.takeOverLabel : "[ \(state.takeOverLabel) ]")
                                .font(look.isClassic ? .system(size: 12, weight: .semibold) : .system(size: 11.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(state.isAvailable ? (look.isClassic ? Color.white : Look.ground) : Look.ink)
                                .padding(.horizontal, look.isClassic ? 12 : 7)
                                .padding(.vertical, look.isClassic ? 5 : 4)
                                .background(RoundedRectangle(cornerRadius: btnRadius, style: .continuous)
                                    .fill(state.isAvailable ? (look.isClassic ? Color.signal : Look.ink) : (look.isClassic ? Look.raised : Color.clear)))
                                .overlay(RoundedRectangle(cornerRadius: btnRadius, style: .continuous)
                                    .strokeBorder(!state.isAvailable && look.isClassic ? Look.line : Color.clear, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(model.opening != nil)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .grounded(Look.panel, radius: cardRadius)
            .framed(Look.line, radius: cardRadius)
            .lifted()
            .shadow(color: .black.opacity(look.isClassic ? 0.05 : 0), radius: 3, y: 1)
        }
        .frame(maxWidth: TerminalRecordPane.column, alignment: .leading)
        .padding(.horizontal, 24).padding(.top, RecordDock.fade - 8).padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [Look.ground.opacity(0), Look.ground], startPoint: .top, endPoint: .bottom).frame(height: RecordDock.fade)
                Look.ground
            }
        }
        .contextMenu {
            Button(record.verbose ? "Transcript: Normal" : "Transcript: Verbose") { record.verbose.toggle() }
            if record.hasSession, TerminalRecordPane.changesAgents.contains(record.agent) { Button("Changes of the Last Turn", action: lastTurnChanges) }
            Button(sideShown ? "Hide Side Pane" : "Show Side Pane") { sideShown.toggle() }
        }
    }
}

private struct RecordDock: View {
    let state: TerminalPaneState
    let model: TerminalsModel
    /// The pane has the focus: its reply box takes the keyboard as it shows.
    let focused: Bool
    let working: Bool
    let waiting: Bool
    /// The pane has its side out: the task list and the context's fill are there, not here.
    let beside: Bool
    @Binding var sideShown: Bool
    let lastTurnChanges: () -> Void
    @State private var planOpen = false
    @State private var choosingEffort = false
    @Environment(\.interfaceLook) private var look

    /// The ground fades in over this much above the box.
    static let fade: CGFloat = 22

    /// What the line under the box says: the status line's numbers (this stream's, else the terminal's), else the
    /// record's.
    private func usageLine(_ info: TerminalInfo?, _ record: PaneRecord) -> UsageLine {
        RecordDisplay.usageLine(record.usage, meter: record.meter ?? info?.meter, beside: beside, now: Int64(Date().timeIntervalSince1970 * 1000))
    }

    var body: some View {
        @Bindable var record = state.record
        let info = state.session?.info
        let stops = working && !waiting && record.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !record.sending
        // A rounder box (2026-10-07, user: 回复的这个框体圆角可以更大): 20, as the agents' own apps round theirs.
        let radius: CGFloat = look.isClassic ? 20 : 0
        VStack(alignment: .leading, spacing: 6) {
            if let error = record.error {
                DockErrorBanner(message: error, onDismiss: { record.dismissError() })
            }
            // Codex's Daybreak switch and the model it is on do not go together: its next turn would not start, and
            // only its own screen would say so (docs/simple-view-v0.md §5.8).
            if let clash = daybreakClash(info, record) {
                Text(clash).font(.system(size: Look.size(12, look))).foregroundStyle(Color.attention).lineLimit(2).padding(.horizontal, 4)
            }
            // Files that may hold a password, asked about before they go in (docs/files-v0.md §4).
            if let ask = state.asking { FilesAskCard(ask: ask, answer: state.answer).frame(maxWidth: 460, alignment: .leading) }
            // Pinned running subagents bar right above the floating composer (`#5887`, `#5984`).
            if !record.runningSubagents.isEmpty {
                SubagentRunningBar(subagents: record.runningSubagents) { id in
                    record.openRunningSubagent(id)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                if !beside, let line = RecordDisplay.plan(record.plan) {
                    VStack(alignment: .leading, spacing: 5) {
                        Button { planOpen.toggle() } label: {
                            HStack(spacing: 6) {
                                RecordFold(open: planOpen)
                                Text("Tasks \(line.done)/\(line.total)").mono(Look.size(11.5, look), weight: .semibold).foregroundStyle(Look.ink)
                                Text(line.now).font(.system(size: Look.size(12, look))).foregroundStyle(Look.ink2).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if planOpen { RecordPlanRows(plan: record.plan).padding(.leading, 17) }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    HairRule(color: Look.line)
                }
                // What the box offers for what is being typed: commands after a `/`, files after an `@`.
                if record.hintsOpen {
                    ReplyHintList(record: record)
                    HairRule(color: Look.line)
                }
                if !record.draftFiles.isEmpty { RecordDraftStrip(record: record).padding(.horizontal, 10).padding(.top, 9) }
                if look.isClassic {
                    // One row (2026-11-11, user's picture of the box he wants): `+`, the reply, the key that sends.
                    // How it asks, its model and its context stand under the box, not in it.
                    HStack(alignment: .bottom, spacing: 6) {
                        MenuButton(entries: {
                            [MenuEntry(title: "Files…", symbol: "folder", action: { record.chooseFiles() }),
                             MenuEntry(title: "Paste Image", symbol: "doc.on.clipboard", key: "v", action: { record.pasteFromClipboard() })]
                        }, above: true, help: "Attach") {
                            LookGlyph(glyph: "+", symbol: "plus", size: 16).foregroundStyle(Look.ink2).frame(width: 26, height: 26).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(info?.status == "exited")
                    ComposeField(text: $record.draft, height: $record.draftHeight, focusRequests: record.focusRequests, insert: record.insert, active: info?.status != "exited",
                                 takesFocusAtFirst: focused, label: "Reply", placeholder: placeholder(stops: stops, offered: record.suggestion ?? info?.suggestion, resting: info?.status == "idle"),
                                 replace: record.replace, onKey: { record.hintKey($0) }, onCaret: { record.typing($0, caret: $1) },
                                 onSubmit: { record.send() }, onFiles: { record.attach(urls: $0) },
                                 onPasteAttachments: { record.pasteFromClipboard() }, onFocus: { on in if on { model.focus(pane: state.id) } })
                            .frame(height: min(max(record.draftHeight, ComposeField.minHeight), ComposeField.maxHeight))
                            .padding(.vertical, 4)
                        Button { if stops { record.interrupt() } else { record.send() } } label: {
                            Group {
                                if record.sending { BrailleSpinner() }
                                else if look.isClassic { Image(systemName: stops ? "stop.fill" : "arrow.up").font(.system(size: stops ? 9 : 12, weight: .bold)) }
                                else { PixelIconView(icon: stops ? .stop : .send) }
                            }
                            .foregroundStyle(record.canSend || stops ? (look.isClassic ? Color.white : Look.ground) : Look.faint)
                            .frame(width: look.isClassic ? 26 : 30, height: 26)
                            .background(sendGround(active: record.canSend || stops))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!record.canSend && !stops)
                        .help(stops ? "Stop esc" : "Send ↩ · New Line ⇧↩")
                    }
                    .padding(.horizontal, 9).padding(.vertical, 8)
                } else {
                    ComposeField(text: $record.draft, height: $record.draftHeight, focusRequests: record.focusRequests, insert: record.insert, active: info?.status != "exited",
                                 takesFocusAtFirst: focused, label: "Reply", placeholder: placeholder(stops: stops, offered: record.suggestion ?? info?.suggestion, resting: info?.status == "idle"),
                                 replace: record.replace, onKey: { record.hintKey($0) }, onCaret: { record.typing($0, caret: $1) },
                                 onSubmit: { record.send() }, onFiles: { record.attach(urls: $0) },
                                 onPasteAttachments: { record.pasteFromClipboard() }, onFocus: { on in if on { model.focus(pane: state.id) } })
                        .frame(height: min(max(record.draftHeight, ComposeField.minHeight), ComposeField.maxHeight))
                        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 7)
                    HStack(spacing: 8) {
                        MenuButton(entries: {
                            [MenuEntry(title: "Files…", symbol: "folder", action: { record.chooseFiles() }),
                             MenuEntry(title: "Paste Image", symbol: "doc.on.clipboard", key: "v", action: { record.pasteFromClipboard() })]
                        }, above: true, help: "Attach") {
                            LookGlyph(glyph: "+", symbol: "plus", size: 16).foregroundStyle(Look.ink2).frame(width: 26, height: 26).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(info?.status == "exited")
                        session(info, record)
                        Spacer(minLength: 8)
                        UsageFoot(line: usageLine(info, record))
                        Button { if stops { record.interrupt() } else { record.send() } } label: {
                            Group {
                                if record.sending { BrailleSpinner() }
                                else if look.isClassic { Image(systemName: stops ? "stop.fill" : "arrow.up").font(.system(size: stops ? 9 : 12, weight: .bold)) }
                                else { PixelIconView(icon: stops ? .stop : .send) }
                            }
                            .foregroundStyle(record.canSend || stops ? (look.isClassic ? Color.white : Look.ground) : Look.faint)
                            .frame(width: look.isClassic ? 26 : 30, height: 26)
                            .background(sendGround(active: record.canSend || stops))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!record.canSend && !stops)
                        .help(stops ? "Stop esc" : "Send ↩ · New Line ⇧↩")
                    }
                    .padding(.leading, 9).padding(.trailing, 9).padding(.bottom, 9)
                }
            }
            .grounded(Look.panel, radius: radius)
            .christmasSnowdrift(radius: radius)
            .framed(Look.line, radius: radius)
            .lifted()
            // A hairline and the faintest lift: a soft shadow all round before (2026-11-11).
            .shadow(color: .black.opacity(look.isClassic ? 0.05 : 0), radius: 3, y: 1)
            if look.isClassic {
                HStack(spacing: 8) {
                    Spacer(minLength: 8)
                    session(info, record)
                    UsageFoot(line: usageLine(info, record))
                }
                .padding(.horizontal, 12).padding(.top, 2)
            }
        }
        .frame(maxWidth: TerminalRecordPane.column, alignment: .leading)
        .padding(.horizontal, 24).padding(.top, Self.fade - 8).padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        // No bar: the record fades out under the box's top, and below that the pane's own ground.
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [Look.ground.opacity(0), Look.ground], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                Look.ground
            }
        }
        .onChange(of: record.draft) { record.keepDraftFiles() }
        .contextMenu {
            if let info, model.canHandOffToChatGPT(info) {
                Button(model.isHandingOff(terminal: info) ? "Handing off to ChatGPT…" : "Hand off to ChatGPT") {
                    model.handOffToChatGPT(info)
                }
                .disabled(model.isHandingOff(terminal: info))
                Divider()
            }
            Button(record.verbose ? "Transcript: Normal" : "Transcript: Verbose") { record.verbose.toggle() }
            if record.hasSession, TerminalRecordPane.changesAgents.contains(record.agent) { Button("Changes of the Last Turn", action: lastTurnChanges) }
            Button(sideShown ? "Hide Side Pane" : "Show Side Pane") { sideShown.toggle() }
        }
    }

    @ViewBuilder private func sendGround(active: Bool) -> some View {
        if look.isClassic { Circle().fill(active ? Color.signal : Look.raised) }
        else { Rectangle().fill(active ? Look.ink : Color.clear).overlay(Rectangle().strokeBorder(active ? Color.clear : Look.line, lineWidth: 1)) }
    }

    /// `Edits · Opus 5.5 ▾ · Medium ▾`: how it asks, then its model and how hard it thinks — each chosen there (2026-10-07,
    /// user: 简略模式的模型和思考强度怎么都动不了). Claude Code takes both from here: the model while it rests (a menu), the
    /// level on a slider. Another agent chooses on its own screen: the menu types its picker's command there.
    @ViewBuilder private func session(_ info: TerminalInfo?, _ record: PaneRecord) -> some View {
        let harness = info?.harness ?? record.agent
        // How it asks: what its stream or screen said last, else its record's word, else what it was started with.
        let raw = RecordDisplay.modeNow(now: record.modeNow ?? info?.modeNow, record: record.mode, started: info?.mode)
        let mode = RecordDisplay.mode(raw) ?? raw?.capitalized
        let current = RecordDisplay.model(now: record.modelNow ?? info?.modelNow, record: record.usage?.model, started: info?.model)
        let profileId = info?.profileId ?? "default"
        let baseModels = model.profileModels[harness]?[profileId]?.models ?? model.models[harness] ?? []
        let levels = TerminalEffort.levels(models: [harness: baseModels], any: model.efforts, harness: harness, current: current)
        let effort = TerminalEffort.level(asked: record.effortAsked, record: record.usage?.effort, started: info?.effort)
        // What cannot be changed from here now is said as plain words, not as something to press (2026-10-07, user:
        // 不能切换的话就让他点不动); resting the pointer on it says why.
        // Codex's Daybreak switch, where this terminal has one: its models are the ones that run as it stands.
        let daybreak = record.daybreakNow ?? info?.daybreak
        let options = TerminalDaybreak.offered(baseModels, on: daybreak)
        let modelLabel = RecordDisplay.modelLabel(current, in: options + baseModels) ?? "Model"
        let clashes = daybreakClash(info, record) != nil
        // Codex takes its command while it works too (it holds from the next turn); not while it waits for an answer.
        let daybreakLock = RecordDisplay.locked(harness: harness, status: info?.status, waiting: waiting, whileWorking: true, sets: true)
        let modeLock = harness == "claude-code" ? RecordDisplay.locked(harness: harness, status: info?.status, waiting: waiting) : "这个 agent 的权限方式在启动时选定。"
        let modelLock = RecordDisplay.locked(harness: harness, status: info?.status, waiting: waiting, sets: info?.sets) ?? (options.isEmpty ? "还没有读到它的模型列表。" : nil)
        // Claude Code takes a level while it works too (the next request of the turn runs at it); pi only at rest.
        let effortLock = RecordDisplay.locked(harness: harness, status: info?.status, waiting: waiting, whileWorking: harness == "claude-code", sets: info?.sets)
        HStack(spacing: 5) {
            if let mode, !mode.isEmpty {
                // Skipping every permission is said in the colour of a warning; Claude Code's mode is chosen here
                // (2026-10-07, user: Bypass权限那一块要可以调整，同时要标注出颜色).
                let tone = RecordDisplay.skipsPermissions(raw) ? Color.failed : Look.ink2
                if modeLock == nil {
                    MenuButton(entries: { modeEntries(current: raw) }, above: true, help: "Permissions") {
                        HStack(spacing: 3) {
                            Text(mode).lineLimit(1)
                            LookGlyph(glyph: "▾", symbol: "chevron.down", size: 9)
                        }
                        .foregroundStyle(tone)
                        .padding(.vertical, 5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(mode).foregroundStyle(RecordDisplay.skipsPermissions(raw) ? Color.failed : Look.faint).lineLimit(1).help(modeLock ?? "")
                }
                Text("·").foregroundStyle(Look.faint)
            }
            if modelLock == nil, !record.changing {
                MenuButton(entries: { modelEntries(harness: harness, options: options, current: current) }, above: true, help: "Model") {
                    HStack(spacing: 3) {
                        Text(modelLabel).lineLimit(1)
                        LookGlyph(glyph: "▾", symbol: "chevron.down", size: 9)
                    }
                    .foregroundStyle(clashes ? Color.attention : Look.ink2)
                    .padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 3) {
                    if record.changing { BrailleSpinner() }
                    Text(modelLabel).lineLimit(1)
                }
                .foregroundStyle(Look.faint)
                .help(modelLock ?? "")
            }
            if !levels.isEmpty, effortLock == nil {
                Text("·").foregroundStyle(Look.faint)
                Button { choosingEffort = true } label: {
                    HStack(spacing: 3) {
                        Text(effort.map(TerminalEffort.name) ?? TerminalEffort.word(harness)).lineLimit(1)
                        LookGlyph(glyph: "▾", symbol: "chevron.down", size: 9)
                    }
                    .foregroundStyle(Look.ink2)
                    .padding(.vertical, 5).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(TerminalEffort.word(harness))
                .popover(isPresented: $choosingEffort, arrowEdge: .top) {
                    EffortPicker(word: TerminalEffort.word(harness), levels: levels, level: effort,
                                 enabled: !record.changing,
                                 note: harness == "claude-code" ? "会记成这个模型的默认；Max 只用于这一次。" : harness == "grok" ? "Grok 会把它记成新会话的默认。" : harness == "agy" ? "Antigravity 会把它记成新会话的默认。" : nil,
                                 choose: { record.setEffort($0) })
                        .frame(width: 150)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(Look.panel)
                        // A popover is a window of its own: the look goes with it.
                        .environment(\.interfaceLook, look)
                }
            } else if let effort {
                Text("·").foregroundStyle(Look.faint)
                Text(TerminalEffort.name(effort)).foregroundStyle(Look.faint).lineLimit(1).help(effortLock ?? "")
            }
            if let daybreak {
                Text("·").foregroundStyle(Look.faint)
                if daybreakLock == nil, !record.changing {
                    MenuButton(entries: { daybreakEntries(on: daybreak) }, above: true, help: "Daybreak") {
                        HStack(spacing: 3) {
                            Text(TerminalDaybreak.word(daybreak)).lineLimit(1)
                            LookGlyph(glyph: "▾", symbol: "chevron.down", size: 9)
                        }
                        .foregroundStyle(Look.ink2)
                        .padding(.vertical, 5).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(TerminalDaybreak.word(daybreak)).foregroundStyle(Look.faint).lineLimit(1).help(daybreakLock ?? "")
                }
            }
        }
        .mono(Look.size(10.5, look))
    }

    /// Why the model it is on cannot run as Codex's Daybreak switch stands; nil when it can, or where there is no switch.
    private func daybreakClash(_ info: TerminalInfo?, _ record: PaneRecord) -> String? {
        guard let on = record.daybreakNow ?? info?.daybreak else { return nil }
        let current = RecordDisplay.model(now: record.modelNow ?? info?.modelNow, record: record.usage?.model, started: info?.model)
        let options = model.models[info?.harness ?? record.agent] ?? []
        let option = options.first { RecordDisplay.isCurrent($0, model: current) }
        return TerminalDaybreak.clash(model: option, on: on, name: RecordDisplay.modelLabel(current, in: options))
    }

    /// Codex's Daybreak switch: on, off — the one it stands at checked — and what turning it does beyond this session.
    private func daybreakEntries(on: Bool) -> [MenuEntry] {
        let record = state.record
        return [MenuEntry(title: "On", checked: on, action: { record.setDaybreak(true) }),
                MenuEntry(title: "Off", checked: !on, action: { record.setDaybreak(false) }),
                .separator, MenuEntry(title: TerminalDaybreak.note, enabled: false)]
    }

    /// Claude Code's ways of asking; the one it is in checked. It changes while it rests: the service presses its ⇧Tab
    /// until its screen names the mode chosen.
    /// What the empty box says: what Claude Code offers as your next message while it rests and offers one (tab writes
    /// it in), else the box's own word.
    private func placeholder(stops: Bool, offered: String?, resting: Bool) -> String {
        if resting, let offered, !offered.isEmpty { return "\(offered)  ·  tab" }
        return stops ? "Reply · esc to Stop" : "Reply"
    }

    private func modeEntries(current: String?) -> [MenuEntry] {
        let record = state.record
        let now = RecordDisplay.mode(current)
        return RecordDisplay.claudeModes.compactMap { raw in
            RecordDisplay.mode(raw).map { name in MenuEntry(title: name, checked: name == now, action: { record.setMode(raw, name: name) }) }
        }
    }

    /// The agent's models, the one it is on checked. Only for an agent that takes a model from here, while it rests
    /// (otherwise there is no menu: `RecordDisplay.locked`).
    private func modelEntries(harness: String, options: [TerminalModelOption], current: String?) -> [MenuEntry] {
        let record = state.record
        let entry = { (option: TerminalModelOption) in
            MenuEntry(title: option.name, checked: RecordDisplay.isCurrent(option, model: current), action: { record.setModel(option.id) })
        }
        let older = options.filter(\.older)
        return options.filter { !$0.older }.map(entry) + (older.isEmpty ? [] : [.separator, MenuEntry(title: "Older", symbol: "clock", children: older.map(entry))])
            + (harness == "claude-code" ? [.separator, MenuEntry(title: "Claude Code 会把它记成新会话的默认模型", enabled: false)]
                : harness == "grok" ? [.separator, MenuEntry(title: "Grok 会把它记成新会话的默认模型", enabled: false)]
                : harness == "agy" ? [.separator, MenuEntry(title: "Antigravity 会把它记成新会话的默认模型", enabled: false)] : [])
    }
}

/// What a run of work, or the last turn, changed: each file with its lines in and out, then its hunks.
struct RecordChangesSheet: View {
    let request: TerminalRecordPane.ChangesRequest
    let client: () -> DaemonClient
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @State private var files: [FileDiff]?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("Changes").font(.system(size: 14, weight: .semibold)).foregroundStyle(Look.ink)
                if let files, !files.isEmpty { RecordDiffStat(added: files.reduce(0) { $0 + $1.added }, removed: files.reduce(0) { $0 + $1.removed }) }
                Spacer()
                Button { dismiss() } label: { BracketLabel(word: "Done", key: "esc") }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            HairRule(color: Look.line)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let files {
                        if files.isEmpty { Text("没有记录到改动。").font(.system(size: Look.size(12.5, look))).foregroundStyle(Look.faint) }
                        ForEach(files) { file in RecordFileDiff(file: file) }
                    } else {
                        BrailleSpinner().foregroundStyle(Look.ink2).frame(maxWidth: .infinity).padding(.top, 20)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 720, height: 520)
        .background(Look.ground)
        .task {
            if let subId = request.subagentId {
                files = (try? await client().subagentChanges(harness: request.harness, id: request.session, subId: subId, work: request.work)) ?? []
            } else {
                files = (try? await client().sessionChanges(harness: request.harness, id: request.session, work: request.work)) ?? []
            }
        }
    }
}

struct RecordFileDiff: View {
    let file: FileDiff
    /// Its path and lines in and out above the hunks (not under a row that already says them).
    var header = true
    /// Long lines go on below, not off the side.
    var wraps = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if header {
                HStack(spacing: 8) {
                    Text(file.path).font(.system(size: Look.size(12, look), weight: .medium, design: .monospaced)).foregroundStyle(Look.ink).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 4)
                    RecordDiffStat(added: file.added, removed: file.removed, plain: true)
                }
                .padding(.horizontal, 10).padding(.vertical, 7)
                HairRule(color: Look.line)
            }
            // Code keeps its lines: a long one scrolls sideways, with the whole file's hunks. In the side pane, which is
            // narrow, a long line goes on below instead: sideways it showed a slice of each (user #477).
            if wraps { lines } else { HorizontalPassthroughScroll(showsIndicators: false) { lines } }
            if file.clipped {
                HairRule(color: Look.line)
                Text("改动很长，只显示开头。").font(.system(size: Look.size(11.5, look))).foregroundStyle(Look.faint).padding(.horizontal, 10).padding(.vertical, 5)
            }
        }
        .grounded(Look.panel, radius: Look.cardRadius)
        .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.cardRadius : 0, style: .continuous))
        .framed(Look.line, radius: Look.cardRadius)
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(file.hunks.enumerated()), id: \.offset) { _, hunk in
                if !hunk.header.isEmpty { line(hunk.header, color: Look.ink2, ground: Look.code) }
                ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, text in
                    line(text, color: text.hasPrefix("+") ? Color.ok : text.hasPrefix("-") ? Color.failed : Look.ink.opacity(0.78),
                         ground: text.hasPrefix("+") ? Color.ok.opacity(0.1) : text.hasPrefix("-") ? Color.failed.opacity(0.1) : .clear)
                }
            }
        }
    }

    private func line(_ text: String, color: Color, ground: Color) -> some View {
        Text(text.isEmpty ? " " : text).font(.system(size: Look.size(11.5, look), design: .monospaced)).foregroundStyle(color)
            .lineLimit(wraps ? nil : 1).fixedSize(horizontal: !wraps, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 1.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ground)
    }
}

/// The part of its answer it is writing now: the answer's own type, a caret at its end; what it thinks quieter
/// behind the same subtle left guide rail as finished `thinking` items (#6951).
struct RecordWriting: View {
    let writing: AgentWriting
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Group {
            if writing.thinking {
                MarkdownBlocks(
                    text: writing.text + " ▍",
                    size: max(11.5, Look.prose(look).size - 0.5),
                    color: Look.ink2,
                    lineSpacing: Look.prose(look).lineSpacing,
                    blockSpacing: Look.prose(look).blockSpacing
                )
                .padding(.leading, 11)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Look.line).frame(width: 1.5)
                }
            } else {
                MarkdownBlocks(
                    text: writing.text + " ▍",
                    size: Look.prose(look).size,
                    color: Look.ink,
                    lineSpacing: Look.prose(look).lineSpacing,
                    blockSpacing: Look.prose(look).blockSpacing
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel(writing.thinking ? "Thinking" : "Writing")
    }
}

/// Compact, restrained clickable bar for a `Worked ...` tool run (`#6951`): clearly separated from process summary
/// prose without heavy color fills (Classic: subtle rounded chip; Pixel: square hairline bar).
private struct RecordWorkSummaryPill: View {
    let summary: String
    let open: Bool
    let running: Bool
    let expandable: Bool
    let toggle: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                if !look.isClassic {
                    RecordFold(open: open)
                } else {
                    Image(systemName: running ? "gearshape" : "wrench.and.screwdriver")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(hovering && expandable ? Look.ink : Look.faint)
                }
                Text(summary)
                    .font(.system(size: Look.size(11.5, look), weight: .medium, design: .monospaced))
                    .foregroundStyle(hovering && expandable ? Look.ink : Look.ink2)
                    .lineLimit(1)
                    .shimmer(running)
                if look.isClassic, expandable {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(hovering ? Look.ink2 : Look.faint)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(hovering && expandable ? Look.hover : Look.panel)
            .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                    .strokeBorder(open ? Look.ink.opacity(look.isClassic ? 0.22 : 0.45) : Look.line, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!expandable)
        .onHover { hovering = $0 }
    }
}

/// The files an answer points at (docs/simple-view-v0.md §5.16; Codex's file citations): each a chip — the sheet mark,
/// its name, its kind in the agent's word — a click opening the Files column at it; the right click copies its path.
private struct RecordFileChips: View {
    let files: [RecordFile]
    let show: (RecordFile) -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(files) { file in
                Button { show(file) } label: {
                    HStack(spacing: 6) {
                        FileMark(state: .local)
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        if let kind = file.kindWord { Text(kind).foregroundStyle(Look.faint) }
                    }
                    .mono(Look.size(12, look))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .grounded(Look.panel, radius: look.isClassic ? 8 : 0)
                    .framed(Look.line, radius: look.isClassic ? 8 : 0)
                    .lifted()
                }
                .buttonStyle(.plain)
                .help(file.path)
                .contextMenu {
                    Button("Show in Files") { show(file) }
                    Button("Copy Path") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(file.path, forType: .string) }
                }
            }
        }
    }
}
