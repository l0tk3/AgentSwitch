import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

/// Where the terminals tab leads by value: one terminal, one of the Mac's other sessions (read only, with resume or
/// live externally-occupied viewing & takeover, `#6312`).
enum TerminalRoute: Hashable {
    case terminal(TerminalInfo)
    /// With the Mac whose list it was opened from: what its page asks is asked of that one.
    case session(SessionSummary, MacCall?, elsewhere: SessionElsewhereState? = nil, mode: String? = nil)
}

/// The terminals tab (docs/terminal-v0.md §1): a directory tree of the Mac's terminals and its earlier sessions, as the
/// web page's sidebar — each project folder with its running terminals (status mark, name, agent), then its sessions
/// (resume), then the folders under it (TerminalTree has the rules). A folder's line folds and unfolds (remembered); `▸ N
/// more` lists all of a folder's sessions, the rows drawn line by line; a long press on a session opens its menu
/// (resume, delete — a deleted row is wiped out). A terminal that needs you or exits glitches once. Menus and confirm
/// boxes are the desktop's pixel boxes; the list has its scanlines and a rule under the bar. `new` starts one.
/// In the classic look (docs/ui-v0.md §8) the tree is drawn by indentation: a chevron and a folder for a folder's line,
/// dots for the terminals' states, a clock before a session; the search line is a round field.
struct TerminalsTab: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @State private var path: [TerminalRoute] = []
    @State private var creating = false
    @State private var opening: String?
    /// Folded folders and parents, by path, one per line.
    @AppStorage("terminals.folded") private var foldedRaw = ""
    /// Folders showing all their sessions (this visit).
    @State private var showingAll: Set<String> = []
    @State private var deletingSession: SessionBatch?
    /// Sessions are being picked to delete together (docs/terminal-v0.md §5 批量删除): a tap on a session's row takes it
    /// in or out. `picked`: their rows' ids; `deletingMany`: the ones the question is about.
    @State private var selecting = false
    @State private var picked: Set<String> = []
    @State private var deletingMany: SessionBatch?
    /// After several were deleted: what the Mac left, and why.
    @State private var leftSaid: String?
    /// The session whose menu is open (a long press), and where its row is.
    @State private var menuFor: SessionMenu?
    /// `Resume As…` was picked for this session: the profiles to choose from, in a menu of their own.
    @State private var resumeAsFor: SessionMenu?
    /// The folder just unfolded: its rows are drawn line by line.
    @State private var revealed: Reveal?
    /// Sessions being wiped out, and those gone from the list until the next one comes without them.
    @State private var wiping: Set<String> = []
    @State private var gone: Set<String> = []
    /// A session last run in bypass, asked about before it goes on.
    @State private var bypassResume: Resuming?
    @State private var contextTransfer: ContextTransfer?
    @State private var continueTarget: ContinueTarget?
    /// The Mac's turn (`MacTurn`) what is open here belongs to.
    @State private var settled: Int?
    /// Restart on New Version, asked for one terminal or all on an older build (user #4059).
    @State private var restartAsk: RestartAsk?
    /// Why continuing or deleting a session failed: a box over whatever page is open.
    @State private var failure: String?
    /// A session to continue whose folder is gone: a folder is picked for it (docs/terminal-v0.md §5).
    @State private var movedFolder: MovedFolder?
    /// The search line (docs/terminal-v0.md §1 搜索); the Mac's answer for the words said in sessions, and what it was
    /// asked.
    @State private var query = ""
    @State private var said: [String: String] = [:]
    @State private var saidFor = ""

    static let pollInterval: Duration = .seconds(4)
    /// The sessions are read every this many rounds (20 s, as the web page).
    static let sessionsEvery = 5
    /// Sessions shown per folder before `▸ N more`.
    static let sessionsShown = 3

    var body: some View {
        let store = model.terminals
        let folders = store.folders
        NavigationStack(path: $path) { recordQuestions(resumeQuestions(page(store, folders))) }
        .modifier(RestartFlow(ask: $restartAsk))
        .pixelBox(item: $leftSaid) { message in
            PixelBox(head: "Not Deleted", tone: .amber, message: message, cancel: nil, actions: [.init(label: "OK", role: .primary) {}])
        }
        .pixelBox(item: $failure) { message in
            PixelBox(head: "Error", tone: .red, message: message, cancel: nil, actions: [.init(label: "OK", role: .primary) {}])
        }
    }

    /// The list with its bar and what it reads while it shows. Its questions are apart (`resumeQuestions`,
    /// `recordQuestions`): as one expression the compiler checked them too slowly (lead #1604).
    private func page(_ store: TerminalsStore, _ folders: [TerminalTree.Folder]) -> some View {
        ScrollView {
            // Not a lazy stack: a top folder is one item holding all the rows under it (a home folder, everything),
            // and with the list scrolled into such an item a line above it going away — a failed read's line, the
            // connection's — left the lazy stack drawing nothing at all until the list was emptied (2026-10-17,
            // user: 有的时候手机终端会白屏; TerminalsListProbe). Laziness bought nothing there: the item is built whole.
            VStack(alignment: .leading, spacing: 0) {
                if model.showsConnectionLine {
                    ConnectionBanner(kept: store.keptAt).padding(.bottom, Theme.Space.m)
                }
                if let error = store.error {
                    Text(error).font(.footnote).foregroundStyle(Theme.failed).padding(.bottom, Theme.Space.m)
                }
                if store.list != nil && folders.isEmpty && query.isEmpty {
                    Text("尚无终端。点 New 在 Mac 上启动 agent。").font(.footnote).foregroundStyle(.secondary).padding(.top, 40)
                }
                if !store.outdated.isEmpty && query.isEmpty { restartAllLine(store.outdated.count) }
                if store.list != nil && !(folders.isEmpty && query.isEmpty) { searchLine }
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ForEach(folders) { f in folderView(f, depth: 0, at: 0, above: []) }
                } else {
                    searchResults(TerminalSearch.run(folders, query: query, said: saidFor == query ? said : [:]))
                }
            }
            // The page's width whatever is in it: a vertical scroll view is as wide as what it holds.
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.m)
        }
        .background { ChristmasPageBackground(fireworks: false) }
        .christmasTopAtmosphere()
        .safeAreaInset(edge: .top, spacing: 0) { HairRule() }
        .navigationTitle("Terminals")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Which Mac's terminals these are, to switch by when more than one is paired (docs/mesh-v0.md §5.1).
            ToolbarItem(placement: .principal) { MacTabTitle(title: "Terminals") }
            // `Select` where there are sessions to pick from; while picking, `Done` leaves it.
            if selecting || folders.contains(where: { !$0.allSessions.isEmpty }) {
                ToolbarItem(placement: .topBarLeading) {
                    Button { if selecting { endSelecting() } else { selecting = true } } label: {
                        Text(selecting ? "Done" : "Select").font(look.isClassic ? .body : .system(size: 15, weight: .medium, design: .monospaced))
                    }
                }
            }
            // The Mac's files, up from the foot (docs/chatroom-v0.md §10, 2026-11-22: Files left the tab bar).
            if !selecting {
                ToolbarItem(placement: .primaryAction) {
                    Button { model.filesShown = true } label: {
                        if look.isClassic { Image(systemName: "folder") } else { PixelIconView(icon: .folder, tier: .bar, color: Theme.ink) }
                    }
                    .accessibilityLabel("Files")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if selecting {
                    let chosen = pickedSessions(folders)
                    // Those picked and the Mac they are on, as drawn (review #4365).
                    let call = model.macCall
                    Button { if live(call) { deletingMany = SessionBatch(sessions: chosen, call: call) } } label: {
                        Text(chosen.isEmpty ? "Delete" : "Delete \(chosen.count)").font(look.isClassic ? .body : .system(size: 15, weight: .medium, design: .monospaced))
                    }
                    .tint(Theme.failed)
                    .disabled(chosen.isEmpty)
                } else {
                    Button { creating = true } label: {
                        if look.isClassic { Image(systemName: "plus") } else { Text("New").mono(15, weight: .medium) }
                    }
                    .accessibilityLabel("New")
                    .disabled(store.list == nil)
                }
            }
        }
        .navigationDestination(for: TerminalRoute.self) { route in
            switch route {
            case .terminal(let t): TerminalPage(terminal: t)
            case .session(let s, let call, let initialElsewhere, let mode):
                SessionTranscriptView(
                    session: s,
                    call: call,
                    initialElsewhere: initialElsewhere,
                    resolvedMode: mode,
                    resuming: opening == s.id,
                    resume: initialElsewhere == nil ? { resume(s, on: call) } : nil,
                    onSwitchToTerminal: { t in replaceTopWithTerminal(t) }
                )
            }
        }
        .refreshable { await model.refreshTerminals(sessions: true) }
        // The words said in sessions, once typing pauses; an answer to an older query is not kept.
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty, let api = model.api else { said = [:]; saidFor = ""; return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let hits = try? await api.searchSessions(q), !Task.isCancelled else { return }
            said = Dictionary(hits.map { ("\($0.harness):\($0.id)", $0.excerpt) }, uniquingKeysWith: { a, _ in a })
            saidFor = query
        }
        .onAppear {
            openRequested()
            #if DEBUG
            // The session menu and the delete box, as a long press and its delete would open them.
            if let first = folders.flatMap(\.allSessions).first {
                switch UserDefaults.standard.string(forKey: "uiDemoScreen") {
                case "terminalmenu": menuFor = SessionMenu(session: first, call: model.macCall, anchor: CGRect(x: 16, y: 210, width: 360, height: 36))
                // A Claude Code session where the agent has more than the Mac's own sign-in: `Resume As`.
                case "terminalmenuprofile":
                    if let one = folders.flatMap(\.allSessions).first(where: { $0.harness == "claude-code" }) { menuFor = SessionMenu(session: one, call: model.macCall, anchor: CGRect(x: 16, y: 210, width: 360, height: 36)) }
                case "terminalsearch": query = "终端"
                case "terminaldelete": deletingSession = SessionBatch(sessions: [first], call: model.macCall)
                // Sessions being picked, two of them in.
                case "terminalselect":
                    selecting = true
                    picked = Set(folders.flatMap(\.allSessions).prefix(3).dropFirst().map(\.recordID))
                case "terminaldeletemany": deletingMany = SessionBatch(sessions: Array(folders.flatMap(\.allSessions).prefix(5)), call: model.macCall)
                case "sessionelsewhere":
                    let target = folders.flatMap(\.allSessions).first(where: { $0.harness == "codex" }) ?? first
                    if path.isEmpty {
                        path = [.session(target, model.macCall, elsewhere: .locked(app: "ChatGPT", forkable: true, unsupported: false), mode: target.mode)]
                    }
                case "sessiontakeover":
                    let target = folders.flatMap(\.allSessions).first(where: { $0.harness == "codex" }) ?? first
                    if path.isEmpty {
                        path = [.session(target, model.macCall, elsewhere: .available(forkable: true), mode: target.mode)]
                    }
                default: break
                }
            }
            #endif
        }
        .onChange(of: model.openTerminalRequest) { openRequested() }
        // A cold start from the Live Activity: the request is there before the list.
        .onChange(of: store.list == nil) { openRequested() }
        // The list itself is followed from every tab (MainTabs); the folders' git and the sessions while this tab
        // is on screen — the sessions, all of them now (docs/terminal-v0.md §4), every fifth time: they change
        // slowly, and the whole list is the larger read (pull to refresh reads them at once).
        .task(id: model.connection.endpoint) {
            var round = 0
            while !Task.isCancelled {
                if round % Self.sessionsEvery == 0 { await store.refreshSessions(model.api) }
                await store.refreshGit(model.api)
                round += 1
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
        .sheet(isPresented: $creating) {
            NewTerminalSheet { terminal in
                store.add(terminal)
                unfold(terminal.cwd)
                path.append(TerminalRoute.terminal(terminal))
            }
        }
    }

    /// What going on with a session or a terminal asks on the way.
    private func resumeQuestions(_ content: some View) -> some View {
        content
            .confirmationDialog("Continue As \(continueTarget?.profile ?? "")?", isPresented: Binding(get: { continueTarget != nil }, set: { if !$0 { continueTarget = nil } }), titleVisibility: .visible, presenting: continueTarget) { target in
                Button("Continue") { Task { await continueAs(target) } }
            } message: { _ in
                Text(Self.contextGoesAlong + " This terminal ends, and what it is doing now is cut off. A Bypass session goes on in Auto.")
            }
            .confirmationDialog("Resume As \(contextTransfer?.profile ?? "")?", isPresented: Binding(get: { contextTransfer != nil }, set: { if !$0 { contextTransfer = nil } }), titleVisibility: .visible, presenting: contextTransfer) { target in
                Button("Continue") { askMode(target.resuming) }
            } message: { _ in
                Text(Self.contextGoesAlong)
            }
            .onChange(of: model.rooms.turn.ticket) { settle() }
            .sheet(item: $movedFolder) { m in
                MovedFolderSheet(gone: m) { folder in Task { await goOn(Resuming(session: m.session, going: m.going.inFolder(folder)), after: m) } }
            }
            .pixelBox(item: $menuFor) { m in
                var items: [PixelBox.Action] = []
                if TerminalsTab.resumable.contains(m.session.harness) {
                    items.append(.init(label: "Resume") { resume(m.session, on: m.call) })
                    // Under another profile than the one it last ran under (docs/profiles-v0.md §3.3), where the agent has more than the Mac's own.
                    // One row, then the profiles in a menu of their own: a row a profile made this menu as long as the
                    // profiles were many (2026-11-22, user: 配置太多了不爆炸了吗).
                    if let choices = model.terminals.profiles[m.session.harness], choices.several {
                        items.append(.init(label: "Resume As…") { DispatchQueue.main.async { resumeAsFor = m } })
                    }
                }
                // Its folder on the Files tab, as on the Mac's list (docs/files-v0.md §12.4).
                if !m.session.cwd.isEmpty { items.append(.init(label: "Show in Files") { model.showInFiles(m.session.cwd) }) }
                if TerminalsTab.deletable.contains(m.session.harness) {
                    items.append(.init(label: "Select") { selecting = true; picked = [m.session.recordID] })
                    items.append(.init(label: "Delete", role: .destructive) { deletingSession = SessionBatch(sessions: [m.session], call: m.call) })
                }
                return PixelBox(cancel: nil, actions: items, anchor: m.anchor)
            }
            .pixelBox(item: $resumeAsFor) { m in
                let profiles = (model.terminals.profiles[m.session.harness]?.profiles ?? []).filter { $0.id != (m.session.profile ?? "default") }
                return PixelBox(head: "Resume As", cancel: nil, actions: profiles.map { p in .init(label: p.name) { resume(m.session, as: p.id, on: m.call) } }, anchor: m.anchor, width: 260)
            }
            .pixelBox(item: $bypassResume) { r in
                PixelBox(head: "Bypass", tone: .amber, message: "「\(r.session.displayTitle)」上次以 Bypass 运行。\(NewTerminalSheet.bypassNote)",
                         actions: [.init(label: "Auto") { Task { await goOn(Resuming(session: r.session, going: r.going.inMode("auto"))) } },
                                   .init(label: "Bypass", role: .primary) { Task { await goOn(r) } }])
            }
    }

    /// Before records are deleted.
    private func recordQuestions(_ content: some View) -> some View {
        content
            .pixelBox(item: $deletingSession) { one in
                PixelBox(head: "Delete Record", tone: .red, message: "删除会话记录「\(one.sessions.first?.displayTitle ?? "")」？Mac 上这段会话的记录将被删除，无法恢复，也无法再继续。",
                         actions: [.init(label: "Delete", role: .primary) { Task { if let s = one.sessions.first { await deleteSession(s, on: one.call) } } }])
            }
            .pixelBox(item: $deletingMany) { batch in
                PixelBox(head: "Delete Records", tone: .red, message: SessionDeleteWords.question(titles: batch.sessions.map(\.displayTitle)),
                         actions: [.init(label: "Delete", role: .primary) { Task { await deleteSessions(batch.sessions, on: batch.call) } }])
            }
    }

    /// What a row, a menu or a button drawn on `call`'s Mac was tapped for may go on: that Mac is still the one. A tap
    /// that comes after another was chosen opens nothing and asks nothing (review #4365). Nil: none was connected (what
    /// sends stops there by itself).
    private func live(_ call: MacCall?) -> Bool { call?.isNow ?? true }

    private func open(_ route: TerminalRoute, on call: MacCall?) {
        if live(call) { path.append(route) }
    }

    private var folded: Set<String> { Set(foldedRaw.split(separator: "\n").map(String.init)) }

    /// A terminal just started or continued shows in the list: its folder and every folder above it open
    /// (docs/terminal-v0.md §1, as the web page).
    private func unfold(_ cwd: String) {
        let set = folded.subtracting(TerminalTree.foldersAbove(cwd))
        if set.count != folded.count { foldedRaw = set.sorted().joined(separator: "\n") }
    }

    private func toggleFold(_ key: String) {
        var set = folded
        if set.remove(key) == nil { set.insert(key) } else { revealed = Reveal(key: key) }
        foldedRaw = set.sorted().joined(separator: "\n")
    }

    /// A folder a line sits in, and where that folder's own line falls.
    private struct Within {
        let key: String
        let at: Int
    }

    /// A line that came with the unfold of one of the folders it sits in just now draws at its turn after that
    /// folder's line.
    private func stepIn(_ at: Int, within: [Within]) -> StepIn {
        guard let r = revealed, Date.now.timeIntervalSince(r.at) < 0.4, let w = within.first(where: { $0.key == r.key }) else {
            return StepIn(index: 0, active: false)
        }
        return StepIn(index: max(0, at - w.at), active: true)
    }

    /// "2 · 5": terminals · sessions in the folder and the folders under it, for a folded line.
    private func count(_ f: TerminalTree.Folder) -> String {
        let terminals = f.allTerminals.count, sessions = f.allSessions.count
        return terminals > 0 ? "\(terminals) · \(sessions)" : "\(sessions)"
    }

    /// The sessions a folder lists: those not deleted just now, the first few unless all are asked for.
    private func listed(_ f: TerminalTree.Folder) -> (sessions: [SessionSummary], more: Int, foot: Bool) {
        let kept = f.sessions.filter { !gone.contains($0.id) }
        let all = showingAll.contains(f.cwd)
        let sessions = all ? kept : Array(kept.prefix(Self.sessionsShown))
        return (sessions, kept.count - sessions.count, kept.count > Self.sessionsShown)
    }

    /// A folder's own rows while it is open: its terminals, its sessions, `▸ N More`.
    private func ownRows(_ f: TerminalTree.Folder) -> Int {
        let l = listed(f)
        return f.terminals.count + l.sessions.count + (l.foot ? 1 : 0)
    }

    /// The lines under a folder's own line while it is open: its rows, then the folders under it with theirs.
    private func drawn(_ f: TerminalTree.Folder) -> Int {
        guard !folded.contains(f.cwd) else { return 0 }
        return ownRows(f) + f.children.reduce(0) { $0 + 1 + drawn($1) }
    }

    /// A folder's line, its own terminals and sessions, then the folders under it one step further in. `at` is where
    /// its line falls among the lines its top folder draws; `above`, the folders it sits in. A folder that only gathers
    /// others has the quieter line.
    private func folderView(_ f: TerminalTree.Folder, depth: Int, at: Int, above: [Within]) -> AnyView {
        let isFolded = folded.contains(f.cwd)
        let all = showingAll.contains(f.cwd)
        let (sessions, more, foot) = listed(f)
        let rows = isFolded ? 0 : ownRows(f)
        let within = [Within(key: f.cwd, at: at)] + above
        // As drawn: what is tapped in these rows is asked of the Mac they are on (lead #4187).
        let call = model.macCall
        let line = "\(String(repeating: "  ", count: depth))\(isFolded ? "▸" : "▾") \(TerminalTree.slashed(f.name))"
        return AnyView(VStack(alignment: .leading, spacing: 0) {
            Button { toggleFold(f.cwd) } label: {
                HStack(spacing: 6) {
                    if look.isClassic {
                        ClassicFolderLine(name: f.name, folded: isFolded, depth: depth, own: f.holdsOwn)
                    } else if f.holdsOwn {
                        Text(line).mono(13, weight: .semibold)
                    } else {
                        Text(line).mono(12).foregroundStyle(Theme.inkDim)
                    }
                    if let git = f.git {
                        Text(git.said).mono(11).foregroundStyle(.tertiary).lineLimit(1)
                            .accessibilityLabel("git \(git.said)")
                    }
                    if isFolded { Text(count(f)).mono(11).foregroundStyle(.tertiary) }
                    Spacer(minLength: 0)
                }
                .padding(.top, depth == 0 ? Theme.Space.m : Theme.Space.s)
                .padding(.bottom, f.holdsOwn ? 4 : 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // Its own sessions, all at once (those a folder under it has are that folder's).
            .contextMenu {
                let own = f.sessions.filter { !gone.contains($0.id) && TerminalsTab.deletable.contains($0.harness) }
                if !f.cwd.isEmpty { Button("Show in Files", systemImage: "folder") { model.showInFiles(f.cwd) } }
                if own.count > 1 { Button(SessionDeleteWords.all(own.count), systemImage: "trash", role: .destructive) { if live(call) { deletingMany = SessionBatch(sessions: own, call: call) } } }
            }
            .accessibilityHint(isFolded ? "展开" : "收起")
            .modifier(stepIn(at, within: above))
            if !isFolded {
                ForEach(Array(f.terminals.enumerated()), id: \.element.id) { i, t in
                    Button { open(.terminal(t), on: call) } label: { terminalRow(t, last: i == rows - 1, depth: depth) }
                        .buttonStyle(.plain)
                        // Its folder on the Files tab (docs/files-v0.md §5).
                        .contextMenu {
                            Button("Show in Files", systemImage: "folder") { model.showInFiles(t.workdir) }
                            if t.restartPending {
                                Button("Cancel Restart", systemImage: "xmark") { Task { await cancelRestart(t, on: call) } }
                            } else if t.isRunning && t.outdated {
                                Button("Restart on New Version", systemImage: "arrow.clockwise") { if live(call) { restartAsk = RestartAsk(ids: [t.id], call: call) } }
                            }
                            if ["claude-code", "codex", "agy"].contains(t.harness), t.agentSessionId != nil,
                               let choices = model.terminals.profiles[t.harness], choices.several {
                                Menu("Continue As") {
                                    ForEach(choices.profiles.filter { $0.id != (t.profile?.id ?? "default") }) { p in
                                        Button(p.name) { if live(call) { continueTarget = ContinueTarget(t, as: p, on: call) } }
                                    }
                                }
                            }
                        }
                        .modifier(stepIn(at + 1 + i, within: within))
                    // Its sub-agents, one level under it; a tap opens the terminal.
                    if t.isRunning {
                        ForEach(Array(t.subagents.enumerated()), id: \.element.id) { k, agent in
                            Button { open(.terminal(t), on: call) } label: {
                                SubagentRow(agent: agent, underLast: i == rows - 1, last: k == t.subagents.count - 1, depth: depth)
                            }
                            .buttonStyle(.plain)
                            .modifier(stepIn(at + 1 + i, within: within))
                        }
                    }
                }
                ForEach(Array(sessions.enumerated()), id: \.element.recordID) { i, s in
                    let index = f.terminals.count + i
                    SessionRow(session: s, last: index == rows - 1, depth: depth, opening: opening,
                               open: { open(.session(s, call), on: call) },
                               resume: { resume(s, on: call) },
                               menu: { anchor in if live(call) { menuFor = SessionMenu(session: s, call: call, anchor: anchor) } },
                               delete: { if live(call) { deletingSession = SessionBatch(sessions: [s], call: call) } },
                               picking: selecting ? picked.contains(s.recordID) : nil, pick: { picked.formSymmetricDifference([s.recordID]) })
                        .modifier(WipeOut(on: wiping.contains(s.id)))
                        // Those "more" brings are drawn from the first of them.
                        .modifier(stepIn(at + 1 + (all && i >= Self.sessionsShown ? index - Self.sessionsShown : index), within: within))
                }
                // ▸ opens the rest under it; ▴ folds them back up (2026-10-03, user: 这个图标也有问题吧，有点误导人 — ▾ under
                // the list read as a folder still to open).
                if foot {
                    Button {
                        if all { showingAll.remove(f.cwd) } else { showingAll.insert(f.cwd); revealed = Reveal(key: f.cwd) }
                    } label: {
                        HStack(spacing: 6) {
                            TreeLine(last: true, depth: depth)
                            if look.isClassic {
                                Image(systemName: all ? "chevron.up" : "chevron.down").font(.system(size: 10, weight: .semibold)).frame(width: 16)
                                Text(all ? "Less" : "\(more) More").mono(13)
                            } else {
                                Text(all ? "▴ Less" : "▸ \(more) More").mono(12)
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(stepIn(at + rows, within: within))
                }
                ForEach(Array(f.children.enumerated()), id: \.element.id) { i, child in
                    folderView(child, depth: depth + 1, at: at + 1 + rows + f.children.prefix(i).reduce(0) { $0 + 1 + drawn($1) }, above: within)
                }
            }
        })
    }

    private func terminalRow(_ t: TerminalInfo, last: Bool, depth: Int, title: Text? = nil) -> some View {
        let status = t.permissions.isEmpty ? t.status : .waiting
        return HStack(spacing: 8) {
            TreeLine(last: last, depth: depth)
            TerminalStatusMark(status: status).frame(width: look.isClassic ? 16 : nil)
            (title ?? Text(t.name)).font(.subheadline).foregroundStyle(t.isRunning ? Theme.ink : .secondary).lineLimit(1)
            Spacer(minLength: 6)
            // On an older build of its agent, or to restart on the new one once it rests (user #4059).
            if let mark = restartMark(t) { Text(mark).mono(11).foregroundStyle(Theme.waiting).lineLimit(1).layoutPriority(1) }
            // The classic look says what its dot means (the pixel look's square blinks).
            if look.isClassic && status == .waiting { NeedsYouPill() }
            // Under a profile other than the Mac's own, while it runs: that profile's lit dot.
            if t.isRunning, let profile = t.profile, let color = profile.color { ProfileDot(color: color).accessibilityLabel("配置 \(profile.name)") }
            PixelSprite(rows: PixelArt.agents[t.harness] ?? PixelArt.square, pixel: 2, color: .secondary, strength: 0.8, shadow: false)
            LookGlyph(glyph: "›", symbol: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        // Now and then while it works (2026-10-01, user: 正在运行中的都改成这个效果); the full burst once, as it comes to
        // need you or exits.
        .runningGlitch(status == .working)
        .glitch(on: status, when: { $0 == .waiting || $0 == .exited })
    }

    /// What a row says of Restart on New Version: being restarted, waiting to, or on an older build.
    private func restartMark(_ t: TerminalInfo) -> String? {
        guard t.isRunning else { return nil }
        if model.terminals.restarting.contains(t.id) { return "Restarting" }
        if t.restartPending { return "Restarts when idle" }
        return t.outdated ? "Old Version" : nil
    }

    /// Over the list while some run an older build of their agent: how many, and all of them restarted on the new one.
    /// Side by side where both fit on a line, else one over the other (large text).
    private func restartAllLine(_ count: Int) -> some View {
        // As drawn: the ones counted, and the Mac they are on.
        let ids = model.terminals.outdated.map(\.id), call = model.macCall
        let words = Text(count == 1 ? "1 terminal runs an older version" : "\(count) terminals run an older version")
            .font(.footnote).foregroundStyle(.secondary)
        let button = Button("Restart All on New Version") { if live(call) { restartAsk = RestartAsk(ids: ids, call: call, all: true) } }
            .font(look.isClassic ? .footnote.weight(.semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
            .tint(Theme.signal)
            .disabled(!model.terminals.restarting.isEmpty)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { words.lineLimit(1); Spacer(minLength: 6); button.lineLimit(1) }
            VStack(alignment: .leading, spacing: 6) { words; button.multilineTextAlignment(.leading) }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6)
    }

    /// A wait to restart once it rests, given up.
    private func cancelRestart(_ t: TerminalInfo, on call: MacCall?) async {
        guard let answer = await call?.ask({ try await $0.cancelRestart(t.id) }) else { return }
        if case .failure(let error) = answer { failure = error.localizedDescription }
        await model.refreshTerminals()
    }

    // MARK: search

    /// A prompt line over the list: `/` as less and vim search, then what is typed; × clears it.
    private var searchLine: some View {
        HStack(spacing: 6) {
            if look.isClassic {
                Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Theme.inkDim)
            } else {
                Text("/").mono(14, weight: .bold).foregroundStyle(Theme.signal)
            }
            TextField("", text: $query, prompt: Text("Search").foregroundStyle(Theme.inkDim))
                .mono(look.isClassic ? 15 : 14)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .tint(Theme.signal)
                .accessibilityLabel("搜索文件夹和会话")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Group {
                        if look.isClassic { Image(systemName: "xmark.circle.fill").font(.system(size: 15)) } else { Text("×").mono(15) }
                    }
                    .foregroundStyle(.secondary).frame(minWidth: 24, minHeight: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, look.isClassic ? 7 : 6)
        // A framed prompt line; a round field on a quiet ground in the classic look.
        .grounded(look.isClassic ? Theme.raised : Color.clear, radius: 10)
        .framed(look.isClassic ? Color.clear : Theme.line, radius: 10)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    /// What matched, in the tree's order and shape, the match marked; a match in the words shows them under the row.
    @ViewBuilder
    private func searchResults(_ result: TerminalSearch.Result) -> some View {
        if result.folders.isEmpty {
            Text("没有找到与“\(query.trimmingCharacters(in: .whitespaces))”相关的文件夹或会话。")
                .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 18)
        } else {
            // As drawn, like the folders' rows (review #4365).
            let call = model.macCall
            Text(result.summary).mono(11).foregroundStyle(.tertiary).padding(.top, 8)
            ForEach(result.folders) { folder in
                HStack(spacing: 6) {
                    if look.isClassic {
                        ClassicFolderLine(name: folder.name, folded: false, depth: 0, own: true, title: marked(folder.name.hasSuffix("/") ? String(folder.name.dropLast()) : folder.name))
                    } else {
                        (Text("▾ ") + marked(folder.name) + Text(folder.name.hasSuffix("/") ? "" : "/")).mono(13, weight: .semibold)
                    }
                    if let git = folder.git { Text(git.said).mono(11).foregroundStyle(.tertiary).lineLimit(1) }
                    Spacer(minLength: 0)
                }
                .padding(.top, Theme.Space.m)
                .padding(.bottom, 4)
                ForEach(Array(folder.rows.enumerated()), id: \.element.id) { i, row in
                    let last = i == folder.rows.count - 1
                    switch row.item {
                    case .terminal(let t):
                        Button { open(.terminal(t), on: call) } label: {
                            terminalRow(t, last: last, depth: 0, title: row.titleHit ? marked(t.name) : nil)
                        }
                        .buttonStyle(.plain)
                        if let words = row.said { hitLine(words, last: last) { open(.terminal(t), on: call) } }
                    case .session(let s):
                        SessionRow(session: s, last: last, depth: 0, opening: opening, title: row.titleHit ? marked(s.displayTitle) : nil,
                                   open: { open(.session(s, call), on: call) },
                                   resume: { resume(s, on: call) },
                                   menu: { anchor in if live(call) { menuFor = SessionMenu(session: s, call: call, anchor: anchor) } },
                                   delete: { if live(call) { deletingSession = SessionBatch(sessions: [s], call: call) } })
                        if let words = row.said { hitLine(words, last: last) { open(.session(s, call), on: call) } }
                    }
                }
            }
        }
    }

    /// A line of the words where a session matched, quiet, under its row.
    private func hitLine(_ words: String, last: Bool, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: 8) {
                if look.isClassic {
                    Color.clear.frame(width: ClassicTree.lead + ClassicTree.step, height: 1)
                } else {
                    Text("\(last ? "  " : "│ ")└─").mono(13).foregroundStyle(Theme.inkDim)
                }
                marked(TerminalSearch.near(query, in: words)).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// `text` with the match on the signal colour, as the web list marks it.
    private func marked(_ text: String) -> Text {
        var attributed = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty, let range = attributed.range(of: q, options: [.caseInsensitive]) {
            // On the signal colour, in black; a wash of the accent in the classic look.
            attributed[range].backgroundColor = look.isClassic ? Theme.signal.opacity(0.3) : Theme.signal
            if !look.isClassic { attributed[range].foregroundColor = .black }
        }
        return Text(attributed)
    }

    /// Sessions whose record the Mac can delete: every agent's (docs/terminal-v0.md §5; OpenCode, through its own command,
    /// and pi since 2026-10-01, user: opencode、pi 都加上删除支持).
    static let deletable: Set<String> = ["claude-code", "codex", "opencode", "pi", "grok", "agy"]

    /// The row is wiped out while the Mac deletes the record; it comes back if that fails.
    /// `call`: the Mac it was listed on as it was asked about — another chosen since, nothing is sent (review #4278).
    private func deleteSession(_ s: SessionSummary, on call: MacCall?) async {
        guard let call, call.isNow else { return }
        wiping.insert(s.id)
        async let deleted: Void = call.api.deleteSession(harness: s.harness, id: s.sessionId)
        try? await Task.sleep(for: .milliseconds(210))
        if call.isNow { gone.insert(s.id); wiping.remove(s.id) }
        do {
            try await deleted
            if call.isNow { await model.refreshTerminals(sessions: true) }
        } catch {
            guard call.isNow else { return }
            gone.remove(s.id)
            failure = error.localizedDescription
        }
    }

    /// The sessions picked that the list still has, in the list's order.
    private func pickedSessions(_ folders: [TerminalTree.Folder]) -> [SessionSummary] {
        folders.flatMap(\.allSessions).filter { picked.contains($0.recordID) && !gone.contains($0.id) && TerminalsTab.deletable.contains($0.harness) }
    }

    private func endSelecting() {
        selecting = false
        picked = []
    }

    /// Several at once: their rows are wiped out while the Mac deletes the records; one it left (in use) comes back, and
    /// the tab says how many.
    private func deleteSessions(_ list: [SessionSummary], on call: MacCall?) async {
        guard let call, call.isNow, !list.isEmpty else { return }
        let ids = Set(list.map(\.id))
        endSelecting()
        wiping.formUnion(ids)
        async let removed = call.api.deleteSessions(list)
        try? await Task.sleep(for: .milliseconds(210))
        if call.isNow { gone.formUnion(ids); wiping.subtract(ids) }
        do {
            let removal = try await removed
            guard call.isNow else { return }
            gone.subtract(removal.kept)
            await model.refreshTerminals(sessions: true)
            guard call.isNow else { return }
            leftSaid = SessionDeleteWords.left(removal)
        } catch {
            guard call.isNow else { return }
            gone.subtract(ids)
            failure = error.localizedDescription
        }
    }

    /// The agents whose sessions can be gone on with (pi's since 2026-10-11, Grok's since 2026-11-11, docs/terminal-v0.md §5).
    static let resumable: Set<String> = ["claude-code", "codex", "opencode", "pi", "grok", "agy"]

    /// `new`, or a terminal (from the Live Activity) in place of the page open now; one closed since is not found.
    private func openRequested() {
        settle()
        guard let id = model.openTerminalRequest else { return }
        if id == "new" { model.openTerminalRequest = nil; creating = true; return }
        guard let list = model.terminals.list else { return }
        model.openTerminalRequest = nil
        if let t = list.terminals.first(where: { $0.id == id }) { path = [.terminal(t)] }
    }

    /// Seamlessly swaps the active read-only live session route with a live writable terminal (`#6312`).
    private func replaceTopWithTerminal(_ t: TerminalInfo) {
        model.terminals.add(t)
        unfold(t.cwd)
        if !path.isEmpty {
            path[path.count - 1] = .terminal(t)
        } else {
            path.append(.terminal(t))
        }
    }

    /// What going on under another profile takes along (lead #4187: the same words on both phones).
    private static let contextGoesAlong = "The old context goes along: messages, code, paths and tool output. The session may get a new ID. Your work files are not touched."

    /// A running terminal goes on under another profile: asked first, then as `goOn`, the old one let go.
    private func continueAs(_ target: ContinueTarget) async {
        guard opening == nil, target.going.call.isNow else { return }
        opening = target.terminal.agentSessionId
        guard let answer = await target.going.run() else { return }
        opening = nil
        switch answer {
        case .success(.started(let next)), .success(.existing(let next)):
            model.terminals.remove(target.terminal.id)
            model.terminals.add(next)
            path.append(TerminalRoute.terminal(next))
        case .success(.elsewhere): failure = "会话正在其他程序中运行，请先退出。"
        case .success(.folderGone): failure = "会话文件夹已不存在，请从历史会话选择目录后恢复。"
        case .failure(let error): failure = error.localizedDescription
        }
    }

    /// Continue a session in place (one record, one writer): the terminal that has it already, a new one, or — open in
    /// another program — the choice to fork. It goes on in the mode it last had; bypass is asked about first. Its folder
    /// gone, a folder is picked and it goes on in that one. Under another profile (`Resume As`) it is asked first.
    /// `call`: the Mac whose list it was tapped in; the whole of it stays with that one (lead #4187).
    private func resume(_ s: SessionSummary, as profile: String? = nil, on call: MacCall?) {
        guard let call, call.isNow else { return }
        let going = Resuming(session: s, going: ResumeOperation(call: call, request: ResumeTerminalRequest(
            harness: s.harness, cwd: s.cwd, agentSessionId: s.sessionId, title: s.title.isEmpty ? nil : s.title, mode: s.mode,
            profile: profile, allowContextTransfer: profile != nil ? true : nil)))
        if let profile { contextTransfer = ContextTransfer(resuming: going, profile: profileName(profile, of: s.harness)) } else { askMode(going) }
    }

    /// A session last run in bypass is asked about before it goes on.
    private func askMode(_ r: Resuming) {
        if r.session.mode == "bypass" { bypassResume = r } else { Task { await goOn(r) } }
    }

    /// `picking`: the box its folder was picked in, for one that is missing too.
    private func goOn(_ r: Resuming, after picking: MovedFolder? = nil) async {
        guard r.going.call.isNow else { return }
        opening = r.session.id
        // Another Mac now: nothing was sent, or its answer is let go; what is being opened is the new one's to say.
        guard let answer = await r.going.run() else { return }
        opening = nil
        switch answer {
        case .success(.started(let t)), .success(.existing(let t)):
            model.terminals.add(t)
            unfold(t.cwd)
            if case .session(let current, _, _, _) = path.last, current.id == r.session.id {
                path[path.count - 1] = .terminal(t)
            } else {
                path.append(.terminal(t))
            }
        case .success(.elsewhere(let app, _, let forkable)):
            // Externally occupied (`#6312`): open Read-Only Live View immediately instead of a blocking modal dialog.
            let state = SessionElsewhereState.fromConflict(app: app, forkable: forkable, harness: r.session.harness)
            let route = TerminalRoute.session(r.session, r.going.call, elsewhere: state, mode: r.going.request.mode)
            if case .session(let current, _, _, _) = path.last, current.id == r.session.id {
                path[path.count - 1] = route
            } else {
                path.append(route)
            }
        case .success(.folderGone(let cwd, let alike, let near)):
            if let picking { movedFolder = picking.picked(r.going.request.cwd) }
            else { movedFolder = MovedFolder(session: r.session, cwd: cwd, alike: alike, near: near, going: r.going) }
        case .failure(let error): failure = error.localizedDescription
        }
    }

    private func profileName(_ id: String, of harness: String) -> String {
        model.terminals.profiles[harness]?.profiles.first { $0.id == id }?.name ?? id
    }

    /// Another Mac chosen: what was open or asked here was the one before's (lead #4187) — its questions, its pages, the
    /// sessions picked, the rows being deleted.
    /// Done once a change, and before a terminal asked for on the new Mac is opened (a notification may switch the Mac and
    /// ask for one at once: its page is not let go with the others).
    private func settle() {
        let turn = model.rooms.turn.ticket
        guard settled != turn else { return }
        settled = turn
        contextTransfer = nil; continueTarget = nil; bypassResume = nil; movedFolder = nil
        menuFor = nil; resumeAsFor = nil; deletingSession = nil; deletingMany = nil
        restartAsk = nil; failure = nil; leftSaid = nil
        opening = nil
        wiping = []; gone = []
        endSelecting()
        path = []
    }
}

/// A session being continued: whose, and how it goes on so far.
private struct Resuming: Equatable {
    let session: SessionSummary
    let going: ResumeOperation
}

/// `Resume As` another profile, by its name, asked first: its old context goes along.
private struct ContextTransfer: Equatable {
    let resuming: Resuming
    let profile: String
}

/// `Continue As`: a running terminal to go on under another profile, asked first.
private struct ContinueTarget: Equatable {
    let terminal: TerminalInfo
    let profile: String
    let going: ResumeOperation

    /// Nil for a terminal without a session yet.
    @MainActor init?(_ t: TerminalInfo, as profile: ProfileChoice, on call: MacCall?) {
        guard let call, let session = t.agentSessionId else { return nil }
        terminal = t
        self.profile = profile.name
        going = ResumeOperation(call: call, request: ResumeTerminalRequest(harness: t.harness, cwd: t.cwd, agentSessionId: session, title: t.name,
            mode: t.mode == "bypass" ? "auto" : t.mode, profile: profile.id, switchFrom: t.id, allowContextTransfer: true))
    }
}

/// The sessions one question is about, and the Mac they were listed on.
private struct SessionBatch: Identifiable, Equatable {
    let id = UUID()
    let sessions: [SessionSummary]
    let call: MacCall?
}

private struct SessionMenu: Equatable {
    let session: SessionSummary
    /// The Mac whose list it was opened in.
    let call: MacCall?
    let anchor: CGRect
}

private struct Reveal {
    let key: String
    var at = Date.now
}

/// Where a view is on the screen, kept without redrawing anything as it scrolls (read when its menu opens).
private final class FrameRef {
    var rect: CGRect = .zero
}

/// One of the Mac's earlier sessions under its folder: a tap reads it, `resume` goes on with it, a long press opens
/// its menu by the row (the row is lit while held).
private struct SessionRow: View {
    let session: SessionSummary
    let last: Bool
    /// How many folders it sits in under the top one.
    let depth: Int
    let opening: String?
    /// Its title as a search marks it; else as it is.
    var title: Text? = nil
    let open: () -> Void
    let resume: () -> Void
    let menu: (CGRect) -> Void
    let delete: () -> Void
    /// While sessions are being picked: whether this one is in (nil: not picking). A tap takes it in or out.
    var picking: Bool? = nil
    var pick: () -> Void = {}
    @State private var held = false
    @State private var frame = FrameRef()
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let resumable = TerminalsTab.resumable.contains(session.harness)
        let deletable = TerminalsTab.deletable.contains(session.harness)
        HStack(spacing: 8) {
            TreeLine(last: last, depth: depth)
            // The classic look: a clock where a terminal has its dot (an earlier session, to go on with).
            if let picking, deletable {
                // The row's box while sessions are picked from.
                if look.isClassic {
                    Image(systemName: picking ? "checkmark.circle.fill" : "circle").font(.system(size: 15)).foregroundStyle(picking ? Theme.signal : Theme.inkDim).frame(width: 16)
                } else {
                    Text(picking ? "■" : "□").mono(13).foregroundStyle(picking ? Theme.signal : Theme.inkDim)
                }
            } else if look.isClassic { Image(systemName: "clock").font(.system(size: 12)).foregroundStyle(Theme.inkDim).frame(width: 16) }
            HStack(spacing: 8) {
                (title ?? Text(session.displayTitle)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 6)
                // Which agent wrote it, before its time (as on the Mac): the mark a running terminal has, dimmed.
                PixelSprite(rows: PixelArt.agents[session.harness] ?? PixelArt.square, pixel: 2, color: Theme.inkDim, strength: 0.55, shadow: false)
                    .accessibilityLabel(NewTerminalSheet.agents.first { $0.id == session.harness }?.name ?? session.harness)
                Text(session.updated.relative).mono(11).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
            .onTapGesture { if picking == nil { open() } else if deletable { pick() } }
            .onLongPressGesture(minimumDuration: 0.45) {
                guard picking == nil, resumable || deletable else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                menu(frame.rect)
            } onPressingChanged: { held = $0 }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: "delete") { if deletable { delete() } }
            .accessibilityAddTraits(picking == true ? .isSelected : [])
            if resumable, picking == nil {
                Button(action: resume) {
                    if opening == session.id { BrailleSpinner(color: .secondary) } else { Text("Resume").mono(12) }
                }
                .buttonStyle(.plain)
                .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                .disabled(opening != nil)
            }
        }
        .padding(.vertical, 8)
        .background(held || picking == true ? Theme.raised : Color.clear)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.rect = $0 }
    }
}

/// `├─` / `└─` in front of a row, indented once more for each folder it sits in under the top one. In the classic look
/// only the indentation: the row starts under its folder's name.
private struct TreeLine: View {
    let last: Bool
    var depth = 0
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Color.clear.frame(width: ClassicTree.lead + CGFloat(depth) * ClassicTree.step - 8, height: 1)
        } else {
            Text("\(String(repeating: "  ", count: depth))\(last ? "└─" : "├─")").mono(13).foregroundStyle(Theme.inkDim)
        }
    }
}

/// The classic look's tree: how far a folder's rows sit in from its line, and each level from the one above.
private enum ClassicTree {
    /// A chevron and the gap after it: a row's mark sits under its folder's icon.
    static let lead: CGFloat = 20
    static let step: CGFloat = 16
}

/// A folder's line in the classic look: a chevron (down while open), a folder, its name without the slash. A folder
/// that only gathers others is quieter.
private struct ClassicFolderLine: View {
    let name: String
    let folded: Bool
    let depth: Int
    let own: Bool
    /// The name as a search marks it.
    var title: Text? = nil

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: folded ? "chevron.right" : "chevron.down").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.inkDim).frame(width: 12)
            Image(systemName: "folder").font(.system(size: 14)).foregroundStyle(Theme.secondaryInk)
            (title ?? Text(name.hasSuffix("/") ? String(name.dropLast()) : name))
                .font(.system(size: 13.5, weight: own ? .semibold : .regular))
                .foregroundStyle(own ? Theme.ink : Theme.secondaryInk)
                .lineLimit(1)
        }
        .padding(.leading, CGFloat(depth) * ClassicTree.step)
    }
}

/// `Needs You` on a terminal's row in the classic look: the amber dot said in words.
private struct NeedsYouPill: View {
    var body: some View {
        LookWord("Waiting")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.waiting)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Theme.waiting.opacity(0.18), in: Capsule())
    }
}

/// A terminal's sub-agent at work, one level under it (docs/terminal-v0.md §1): what it was sent to do and what it is
/// doing now, its kind at the end; the spinner while it works.
private struct SubagentRow: View {
    let agent: TerminalSubagent
    /// Its terminal is the folder's last row: no line runs on under it.
    let underLast: Bool
    let last: Bool
    let depth: Int
    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(spacing: 8) {
            if look.isClassic {
                Color.clear.frame(width: ClassicTree.lead + CGFloat(depth + 1) * ClassicTree.step - 8, height: 1)
            } else {
                Text("\(String(repeating: "  ", count: depth))\(underLast ? "  " : "│ ")\(last ? "└─" : "├─")").mono(13).foregroundStyle(Theme.inkDim)
            }
            BrailleSpinner()
            (Text(agent.name).foregroundStyle(.secondary) + Text(agent.doing.isEmpty ? "" : "  \(agent.doing)").foregroundStyle(.tertiary))
                .font(.footnote).lineLimit(1)
            Spacer(minLength: 6)
            Text(agent.type).mono(10).foregroundStyle(.tertiary).lineLimit(1)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("子代理 \(agent.name)，\(agent.type)\(agent.doing.isEmpty ? "" : "，\(agent.doing)")")
    }
}

/// A terminal's state in pixels (§7.2.5: only running terminals carry one): the spinner while busy, a square while
/// waiting (blinking) or idle, hollow once exited.
/// In the classic look: the system's spinner, a dot (its ring breathing while it waits), a ring once exited.
/// A profile's mark (docs/profiles-v0.md §3.2, ui-v0 §7.2.11): a small lit dot in the profile's colour on what runs
/// under it. Told from a state's mark by more than its colour: it is smaller, flat, has a glow, and sits at the
/// row's end beside the agent, where a state's mark leads the row. A square in the pixel look.
struct ProfileDot: View {
    let color: ProfileColor
    var side: CGFloat = 7
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let fill = Theme.profile(color)
        if look.isClassic {
            Circle().fill(fill)
                .frame(width: side, height: side)
                .shadow(color: fill.opacity(0.8), radius: side * 0.45)
        } else {
            let sq = min(side, 6)
            Rectangle().fill(fill).frame(width: sq, height: sq)
        }
    }
}

struct TerminalStatusMark: View {
    let status: TerminalStatus
    @Environment(\.interfaceLook) private var look

    var body: some View {
        switch status {
        case .working: BrailleSpinner()
        case .waiting:
            if look.isClassic { ClassicWaitingDot() } else { PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.waiting).waitingBlink() }
        case .exited: PixelSprite(rows: PixelArt.hollow, pixel: 2, color: Theme.inkDim)
        default: PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.done)
        }
    }
}

/// What `Restart on New Version` is asked for: these terminals — for `all`, those the list counts as on an older
/// build and not waiting already (review #4112).
struct RestartAsk: Equatable {
    let id = UUID()
    let ids: [String]
    /// The Mac they were listed on.
    let call: MacCall?
    var all = false
}

/// Restart on New Version (user #4059, docs/terminal-v0.md agent 更新后重启到新版本): the Mac is asked what it would do
/// first — those restarted at once, those that wait to rest, those left — and its answer is the question; confirmed,
/// the same ones restart, each going on with its session on the new build. A busy one waits (`Restarts when idle`, to
/// cancel). `restarted`: an old terminal's id and the new one's, for a page to follow it.
struct RestartFlow: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var ask: RestartAsk?
    var restarted: (_ old: String, _ new: String) -> Void = { _, _ in }
    @State private var plan: Planned?
    @State private var said: String?

    struct Planned: Equatable {
        let id = UUID()
        let plan: RestartPlan
        let call: MacCall
        let all: Bool
    }

    func body(content: Content) -> some View {
        content
            // Not a task by the ask: letting the ask go would cancel the question on its way.
            .onChange(of: ask) {
                guard let asked = ask else { return }
                ask = nil
                Task { await askMac(asked) }
            }
            // Another Mac chosen: the question and what was said were the one before's (lead #4187).
            .onChange(of: model.rooms.turn.ticket) { plan = nil; said = nil }
            .pixelBox(item: $plan) { p in
                PixelBox(head: p.all ? "Restart All on New Version" : "Restart on New Version", tone: .amber, message: RestartWords.question(p.plan),
                         actions: [.init(label: "Restart", role: .primary) { Task { await restart(p.plan, on: p.call) } }])
            }
            .pixelBox(item: $said) { message in
                PixelBox(head: "Restart on New Version", tone: .amber, message: message, cancel: nil, actions: [.init(label: "OK", role: .primary) {}])
            }
    }

    private func askMac(_ asked: RestartAsk) async {
        // Only what was asked about: the Mac may list more (one queued since), and those are not sent again.
        guard let call = asked.call, let answer = await call.ask({ try await $0.restartPlan(asked.ids).within(asked.ids) }) else { return }
        switch answer {
        case .success(let plan) where plan.ids.isEmpty: said = RestartWords.nothing(plan)
        case .success(let plan): self.plan = Planned(plan: plan, call: call, all: asked.all)
        case .failure(let error): said = error.localizedDescription
        }
    }

    /// On the Mac that was asked: with another chosen meanwhile nothing is sent, and what comes back late is let go.
    private func restart(_ plan: RestartPlan, on call: MacCall) async {
        guard call.isNow else { return }
        let store = model.terminals
        let now = Set(plan.restarts.map(\.id))
        store.restarting.formUnion(now)
        // Another Mac's marks are not this one's to take off: its list was cleared of these as it was chosen (review #4214).
        defer { if call.isNow { store.restarting.subtract(now) } }
        guard let answer = await call.ask({ try await $0.restartTerminals(plan.ids) }) else { return }
        var moved: [(String, String)] = []
        if case .success(let results) = answer {
            for r in results { if case .restarted(let next) = r.outcome { store.remove(r.id); moved.append((r.id, next)) } }
        }
        await model.refreshTerminals()
        guard call.isNow else { return }
        for (old, next) in moved { restarted(old, next) }
        switch answer {
        case .success(let results): if let failed = RestartWords.failed(results) { said = failed }
        case .failure(let error): said = error.localizedDescription
        }
    }
}

/// The words of Restart on New Version, in English as the rest of its buttons (lead #4062).
enum RestartWords {
    static func question(_ plan: RestartPlan) -> String {
        var lines: [String] = []
        if !plan.restarts.isEmpty { lines.append("Restarts now: " + plan.restarts.map(\.name).joined(separator: ", ")) }
        if !plan.waits.isEmpty { lines.append("Restarts when idle: " + plan.waits.map(named).joined(separator: ", ")) }
        if !plan.skipped.isEmpty { lines.append("Left as is: " + plan.skipped.map(named).joined(separator: ", ")) }
        lines.append(plan.confirm.map { $0 + "." } ?? "Each one goes on with the same conversation on the version installed now.")
        return lines.joined(separator: "\n")
    }

    /// Nothing to restart: why each asked for is left, or that none runs an older version.
    static func nothing(_ plan: RestartPlan) -> String {
        plan.skipped.isEmpty ? "No terminal runs an older version." : "Not restarted: " + plan.skipped.map(named).joined(separator: ", ")
    }

    /// Those that did not restart, each with the Mac's reason (which says what became of the old one); nil when none failed.
    static func failed(_ results: [RestartResult]) -> String? {
        let lines = results.compactMap { r -> String? in if case .failed(let why) = r.outcome { return "\(r.name): \(why)" } else { return nil } }
        return lines.isEmpty ? nil : "Not restarted:\n" + lines.joined(separator: "\n")
    }

    private static func named(_ e: RestartPlan.Entry) -> String { e.reason.map { "\(e.name) (\($0))" } ?? e.name }
}
