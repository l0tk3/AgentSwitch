import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import PhotosUI
import SwiftUI

/// One terminal on the phone (docs/terminal-v0.md §1): the live screen (drag to scroll — the wheel notches sent show at
/// its right; pinch for the text size; tap to put the keyboard away; a tap on a link — an address, a path of the Mac's —
/// opens it in the Mac's browser, a long press on one offers that, copying it and Safari), drawn in top down with a
/// scanline as it comes,
/// permission requests as cards over its top, the key bar and the reply box under it. A reply goes as typed (checked
/// for secret-looking text first) or, from the lock, through the Mac's sealer in the sealed box; `/` lists the agent's
/// commands; keys go by name. The menu renames or closes it (asked first; the record may go too). What needs you — a
/// permission, the exit, an error — glitches once; the questions are pixel boxes.
struct TerminalPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @AppStorage("terminal.fontSize") private var fontSize: Double = 10
    @AppStorage(RecordTextSize.key) private var textStep = 0
    @State private var page: TerminalPageModel
    @State private var renaming = false
    @State private var choosingEffort = false
    @State private var newName = ""
    @State private var confirmClose = false
    /// The sealed box is open (the lock): the reply goes through the sealer.
    @State private var sealing = false
    /// The "+" menu, as the task composer's: camera, photos, files, a pasted image — sent as soon as they are chosen.
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var pickingFiles = false
    @State private var takingPhoto = false
    /// `+` › Files on Mac (docs/files-v0.md §5), the Mac's files over this page, and where: the terminal's folder, or a
    /// path tapped on the screen (its folder, and the file).
    /// One value, given to the sheet as its item: a flag and a place set together reached the sheet with the old place.
    @State private var browsing: MacBrowse?
    /// A direct reply that looks like it holds a secret, asked about before it goes.
    @State private var secretCheck: String?
    /// The reply box has the keyboard (UIKit's text view under it says so, and is told).
    @State private var replying = false
    /// Wheel notches sent in this drag (up positive), shown at the screen's right while it goes on.
    @State private var wheeled = 0
    @State private var wheelChipHides: Task<Void, Never>?
    /// A link held: its menu (terminal-v0 §1 iPhone 链接, 2026-10-03).
    @State private var linkMenu: LinkMenu?
    /// Said over the screen for a moment (`Link Copied`).
    @State private var said: String?
    @State private var saidHides: Task<Void, Never>?
    /// What the last turn changed, opened from the menu.
    @State private var lastTurnChanges = false
    /// Restart on New Version asked from the menu (user #4059).
    @State private var restartAsk: RestartAsk?
    /// Its wait to restart on the new build: gone after it, it was restarted (the Mac did it as it rested) and the page
    /// follows the new terminal.
    @State private var restartWait = RestartWait()
    /// The Mac the page was opened on: a restart, giving it up and following it are that one's (review #4280).
    @State private var call: MacCall?

    /// The terminal as it was opened: where its agent worked until the list says otherwise.
    private let opened: TerminalInfo

    /// The session's record (the simple view) or the program's own screen: what this terminal was last shown as here.
    @State private var viewMode: TerminalViewMode
    @State private var record = SessionRecordModel()
    @State private var subagentsModel = SessionSubagentsModel()
    @State private var viewingSubagent: SubagentPresentation?
    /// The transcript in full: every run of work open, thinking shown.
    @AppStorage("record.verbose") private var verbose = false
    /// The key bar under the record (the simple view keeps it away until it is wanted).
    @State private var showKeys = false

    init(terminal: TerminalInfo) {
        opened = terminal
        let size = UserDefaults.standard.object(forKey: "terminal.fontSize") as? Double ?? 10
        let mode = TerminalViewMode.saved(for: terminal.id)
        _viewMode = State(initialValue: mode)
        _page = State(initialValue: TerminalPageModel(terminal: terminal, fontSize: CGFloat(size), showsScreen: mode == .terminal))
    }

    /// The reply being written: this terminal's, as the page was last left (2026-10-08, user: 我切过去切回来聊天框内容就
    /// 没了), and the same in every page of it (review #3310).
    private var reply: String {
        get { page.draft.text }
        nonmutating set { page.draft.text = newValue }
    }

    private var simple: Bool { viewMode == .simple }
    /// The terminal in the list of the Mac in use; nil once it is not there (closed, or another Mac chosen).
    private var now: TerminalInfo? { call?.isNow == false ? nil : model.terminals.terminals.first { $0.id == page.id } }
    /// The terminal as the list has it now (its folder, its session once the agent has said which).
    private var listed: TerminalInfo { now ?? opened }
    /// The session whose record the page shows: as the record's stream last said, else as the list says.
    private var recordSession: String? { page.recordSession ?? listed.agentSessionId }
    /// Live sub-agents from SSE or terminal list.
    private var liveSubagents: [TerminalSubagent] { page.activityKnown ? page.subagents : listed.subagents }
    /// Merged disk + live sub-agents for inline timeline rows, pinned bar, and Option A sheet (`#5887`).
    private var mergedSubagents: [SubagentSummary] {
        SubagentResolver.merged(disk: subagentsModel.subagents, live: liveSubagents, parentSessionId: recordSession ?? "")
    }
    /// Pinned bottom running-subagents banner (nil when none are running).
    private var runningSubagentsBanner: SubagentResolver.RunningBanner? {
        SubagentResolver.runningBanner(live: liveSubagents, all: mergedSubagents)
    }
    /// The program waits on something it drew itself: the keys come out on their own.
    private var prompting: Bool { page.status == .waiting && page.permissions.isEmpty }

    private func show(_ mode: TerminalViewMode) {
        guard mode != viewMode else { return }
        replying = false
        viewMode = mode
        mode.save(for: page.id)
        page.show(screen: mode == .terminal)
    }

    /// Steps text size from the `⋯` menu (aligns with Android's menu for one-handed use without pinch).
    private func stepTextSize(by delta: Int) {
        if simple {
            textStep = min(max(textStep + delta, RecordTextSize.steps.lowerBound), RecordTextSize.steps.upperBound)
        } else {
            let next = min(max(CGFloat(fontSize) + CGFloat(delta), TerminalScreenController.fontRange.lowerBound), TerminalScreenController.fontRange.upperBound)
            fontSize = Double(next)
            page.screen.setFontSize(next)
        }
    }

    var body: some View { chrome(bars) }

    /// The page with its bar, its sheet, and the record read while it shows.
    private var bars: some View {
        framed
        .toolbar { items }
        .sheet(isPresented: $lastTurnChanges) {
            if let session = recordSession { ChangesSheet(harness: listed.harness, session: session, work: nil) }
        }
        .background {
            Color.clear.sheet(item: $viewingSubagent) { presentation in
                if let session = recordSession {
                    SubagentSheet(
                        harness: listed.harness,
                        sessionId: session,
                        initialSubagentId: presentation.subagentId,
                        scope: presentation.scope,
                        subagentsModel: subagentsModel,
                        liveSubagents: liveSubagents,
                        verbose: verbose
                    )
                    .followsLook()
                }
            }
        }
        // The record of the terminal's session: read when the page opens in the simple view and when the agent says
        // which session it is; again whenever the Mac says it changed, and on a timer besides (OpenCode's sessions
        // share one database, and an older Mac says nothing).
        .task(id: "\(listed.harness)|\(recordSession ?? "")|\(simple)") {
            guard simple else { return }
            record.follow(harness: listed.harness, session: recordSession)
            subagentsModel.follow(harness: listed.harness, session: recordSession)
            await record.refresh(model.api)
            await subagentsModel.refresh(model.api)
            while !Task.isCancelled {
                let hasRunningSub = !liveSubagents.isEmpty || subagentsModel.subagents.contains(where: \.isRunning)
                let delay: Duration = hasRunningSub ? .seconds(3) : (page.recordRev == nil ? (page.status == .working ? .seconds(3) : .seconds(10)) : .seconds(20))
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { break }
                await record.refresh(model.api)
                await subagentsModel.refresh(model.api)
            }
        }
        .onChange(of: page.recordRev) {
            Task {
                await record.refresh(model.api)
                await subagentsModel.refresh(model.api)
            }
        }
        .onChange(of: page.status) {
            if simple {
                Task {
                    await record.refresh(model.api)
                    await subagentsModel.refresh(model.api)
                }
            }
        }
        .onChange(of: page.subagents) {
            if simple { Task { await subagentsModel.refresh(model.api) } }
        }
    }

    /// The record or the screen, under the page's bar and over its controls.
    private var framed: some View {
        Group {
            if simple {
                TerminalRecordView(
                    page: page,
                    record: record,
                    terminal: listed,
                    git: model.terminals.git[workdir]?.said,
                    verbose: verbose,
                    subagents: mergedSubagents,
                    onOpenSubagent: recordSession != nil ? { subId, scope in viewingSubagent = SubagentPresentation(id: subId, scope: scope) } : nil
                ) { show(.terminal) }
                    // An answer's file: this page's Files browser over it, the file's preview on top (§5.16).
                    .environment(\.openMacFile) { file in browsing = MacBrowse(start: file.folder, file: file.path) }
                    .recordTextSize(textStep)
            } else {
                screen
            }
        }
        #if DEBUG
        .onAppear {
            if page.error == nil, let demo = UserDefaults.standard.string(forKey: "uiDemoScreen") {
                if demo == "simpleerror" || demo == "simpleerrorpixel" {
                    page.error = "Attachment skipped: screenshot-4k.png exceeds 25 MB limit"
                } else if demo == "simpleerrorrate" || demo == "simpleerrorauth" {
                    page.error = "Failed to switch model — wait for current turn to finish"
                }
            }
        }
        #endif
        .background { (simple ? Theme.base : Color.black).ignoresSafeArea() }
        // The connection, under the terminal's title as on the lists (lead #2490): once it has not been well for a second.
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.showsConnectionLine {
                ConnectionBanner()
                    .padding(.horizontal, Theme.Space.l).padding(.vertical, Theme.Space.xs)
                    .background(simple ? Theme.base : Color.black)
                    .modifier(DarkBlock(on: !simple))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        // The whole height for the screen; back returns to the tabs.
        .hidesTabBarWhenPushed()
        // The screen keeps the Mac's (dark) terminal colours in light mode too: the bar over it reads light on dark. The
        // record follows the phone's appearance.
        .toolbarColorScheme(simple ? nil : .dark, for: .navigationBar)
        .toolbarBackground(simple ? Theme.base : Color.black, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The bar's items: where the agent works and its state, the other view, the page's menu. Apart from the page's
    /// modifiers, which the compiler checked too slowly as one expression (lead #1604).
    @ToolbarContentBuilder private var items: some ToolbarContent {
        ToolbarItem(placement: .principal) { title }
        // The other view of the same session (simple-view-v0 §1).
        ToolbarItem(placement: .topBarTrailing) {
            Button { show(simple ? .terminal : .simple) } label: {
                // The terminal as the tab bar draws it (a framed prompt), not the characters `>_`, whose underscore runs long.
                if look.isClassic { Image(systemName: simple ? "terminal" : "text.alignleft") }
                else { PixelIconView(icon: simple ? .terminalInline : .record, tier: .bar, color: Theme.ink) }
            }
            .tint(look.isClassic ? Theme.signal : Theme.ink)
            .accessibilityLabel(simple ? "terminal view" : "simple view")
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button(simple ? "Terminal View" : "Simple View", systemImage: simple ? "terminal" : "text.alignleft") { show(simple ? .terminal : .simple) }
                if simple {
                    Button(verbose ? "Transcript: Normal" : "Transcript: Verbose", systemImage: "list.bullet.indent") { verbose.toggle() }
                    if !mergedSubagents.isEmpty, recordSession != nil {
                        Button("Subagents (\(mergedSubagents.count))", systemImage: "arrow.triangle.branch") {
                            if let first = runningSubagentsBanner?.firstId ?? mergedSubagents.first?.id {
                                viewingSubagent = SubagentPresentation(id: first, scope: .all)
                            }
                        }
                    }
                    if record.hasSession, page.harness == "claude-code" || page.harness == "codex" {
                        Button("Changes", systemImage: "plusminus") { lastTurnChanges = true }
                    }
                }
                Button("Larger Text", systemImage: "textformat.size.larger") { stepTextSize(by: 1) }
                    .disabled(simple ? textStep >= RecordTextSize.steps.upperBound : CGFloat(fontSize) >= TerminalScreenController.fontRange.upperBound)
                Button("Smaller Text", systemImage: "textformat.size.smaller") { stepTextSize(by: -1) }
                    .disabled(simple ? textStep <= RecordTextSize.steps.lowerBound : CGFloat(fontSize) <= TerminalScreenController.fontRange.lowerBound)
                Divider()
                // Its folder, over this page, where the agent works now; `Done` back (docs/files-v0.md §12.4.1): the
                // `+` › Files on Mac sheet, what is picked there landing in this reply box.
                Button("Show in Files", systemImage: "folder") { browsing = MacBrowse(start: workdir) }
                Divider()
                // On an older build of its agent: the same session on the new one (user #4059); waiting to, given up.
                if now?.restartPending == true {
                    Button("Cancel Restart", systemImage: "xmark") { Task { await cancelRestart() } }
                } else if now?.outdated == true && page.status != .exited {
                    Button("Restart on New Version", systemImage: "arrow.clockwise") { restartAsk = RestartAsk(ids: [page.id], call: call) }
                }
                Button("Rename", systemImage: "pencil") { newName = page.name; renaming = true }
                Button("Close", systemImage: "xmark", role: .destructive) { if page.status == .exited && !canDeleteRecord { Task { await close() } } else { confirmClose = true } }
            } label: { LookGlyph.more }
            .accessibilityLabel("More")
            .tint(look.isClassic ? Theme.signal : Theme.ink)
        }
    }

    /// The bar's middle: the folder the agent works in, its git, and the terminal's state.
    private var title: some View {
        let status: TerminalStatus = page.permissions.isEmpty ? page.status : .waiting
        return VStack(spacing: 1) {
            folderLine
            stateLine(status)
        }
        .glitch(on: status, when: Self.glitches)
    }

    /// The states the title flickers into.
    private static func glitches(_ status: TerminalStatus) -> Bool { status == .waiting || status == .exited }

    /// The folder the agent works in now and its git, as the Mac window's title (terminal-v0 §1, 2026-10-01, user:
    /// 手机上的标题栏没变); the terminal's name stays on its row in the list.
    private var folderLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(TerminalTree.lastComponent(workdir)).font(.headline).lineLimit(1)
            if let git = model.terminals.git[workdir]?.said { Text(git).mono(12).foregroundStyle(.secondary).lineLimit(1) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint(page.name)
    }

    private func stateLine(_ status: TerminalStatus) -> some View {
        HStack(spacing: 5) {
            TerminalStatusMark(status: status)
            LookWord(page.permissions.isEmpty ? page.status.label : "Waiting").mono(11).foregroundStyle(.secondary)
            if page.status != .exited, let mark = restartMark { Text("· " + mark).mono(11).foregroundStyle(Theme.waiting).lineLimit(1) }
        }
    }

    /// Restart on New Version, as its row in the list says it.
    private var restartMark: String? {
        if model.terminals.restarting.contains(page.id) { return "Restarting" }
        if now?.restartPending == true { return "Restarts when idle" }
        return now?.outdated == true ? "Old Version" : nil
    }

    /// The terminal that took this one's session when the Mac restarted it once it rested.
    private func followRestart() async {
        guard let call, call.isNow else { return }
        let wait = restartWait
        await model.refreshTerminals()
        guard call.isNow, let next = wait.next(in: model.terminals.terminals) else { return }
        model.openTerminal(next.id)
    }

    private func cancelRestart() async {
        guard let answer = await call?.ask({ [id = page.id] in try await $0.cancelRestart(id) }) else { return }
        switch answer {
        case .success: restartWait.givenUp()
        case .failure(let error): say(error.localizedDescription)
        }
        // The one now still: checked as it answered.
        await model.refreshTerminals()
    }

    /// The program's own screen, with what floats over it.
    private var screen: some View {
        ZStack(alignment: .top) {
            TerminalScreen(controller: page.screen, onPinchEnded: { size in fontSize = Double(size) },
                           onWheel: { up, count in wheel(up: up, count: count) }, onTap: { point in tapped(point) },
                           onHold: { point in held(point) })
                .padding(.horizontal, 6)
                .background(page.ground)
                .screenRefresh(on: page.snapshots, ground: page.ground)
                .overlay(alignment: .trailing) { if wheeled != 0 { wheelChip } }
                .overlay(alignment: .bottom) { if let said { chip(said).padding(.bottom, 10) } }
                .overlay { if let place = page.away { TerminalAwayCover(page: page, place: place) } }
            if !page.drawn && page.away == nil {
                HStack(spacing: 6) {
                    BrailleSpinner(color: .secondary)
                    Text("Connecting").mono(12).foregroundStyle(.secondary)
                }
                .padding(.top, 60)
            }
            VStack(spacing: 10) {
                ForEach(page.permissions) { p in
                    if p.isQuestion { TerminalQuestionCard(page: page, permission: p) } else { TerminalPermissionCard(page: page, permission: p) }
                }
            }
            .padding(.horizontal, Theme.Space.m)
            .padding(.top, Theme.Space.s)
        }
    }

    /// The page's boxes, pickers and what it watches: the same in either view.
    private func chrome(_ content: some View) -> some View {
        content
        .alert("Rename", isPresented: $renaming) {
            TextField("名称（留空恢复自动命名）", text: $newName)
            Button("Save") { Task { await page.rename(newName) } }
            Button("Cancel", role: .cancel) {}
        }
        // Restarted: the new terminal takes this page's place (the old one is gone, and the page with it).
        .modifier(RestartFlow(ask: $restartAsk) { old, next in if old == page.id { model.openTerminal(next) } })
        .pixelBox(isPresented: $confirmClose) {
            var actions: [PixelBox.Action] = []
            if canDeleteRecord { actions.append(.init(label: "Delete Record", role: .destructive) { Task { await close(deleteRecord: true) } }) }
            actions.append(.init(label: "Close", role: .primary) { Task { await close() } })
            return PixelBox(head: "Close", tone: .red,
                            message: "关闭「\(page.name)」？" + (canDeleteRecord ? "程序将结束并从列表移除。会话记录默认保留，之后可继续；删除记录后无法恢复。"
                                                                               : "程序将结束并从列表移除；会话记录保留，之后可继续。"),
                            actions: actions)
        }
        .pixelBox(item: $linkMenu) { menu in
            let link = menu.hit.link
            return PixelBox(head: link.text, cancel: nil,
                            actions: link.actions.map { action in .init(label: action.label(for: link)) { run(action, on: menu.hit) } },
                            anchor: menu.anchor, width: 264)
        }
        // Either way is an answer; a tap outside keeps the reply in the box.
        .pixelBox(item: $secretCheck) { text in
            PixelBox(head: "这段文字可能包含密码或令牌", tone: .amber, message: "加密发送时，Mac 会先把其中的凭据换成密文，再交给 agent。", cancel: nil,
                     actions: [.init(label: "Send as Typed") { Task { await send(text, sealed: false) } },
                               .init(label: "Sealed", role: .primary) { Task { await send(text, sealed: true) } }])
        }
        .onAppear {
            if call == nil { call = model.macCall }
            // Opened under the lock (a notification tapped): no stream and no size taken until it is seen.
            page.start(model.api, style: model.terminals.style, seen: !LockCover.shared.locked)
            #if DEBUG
            switch UserDefaults.standard.string(forKey: "uiDemoScreen") {
            case "terminalsealed":
                reply = "my password is hunter2"
                // After the page has slid in, as a tap on the lock would: the box glitches open.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { sealing = true }
            case "terminalslash": reply = "/co"
            // What the last turn changed, as the menu's Changes would open it.
            case "simplechanges": DispatchQueue.main.asyncAfter(deadline: .now() + 2) { lastTurnChanges = true }
            case "simplesubagentssheet": DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                viewingSubagent = SubagentPresentation(id: "sub-api-auditor", scope: .running(initialIds: ["sub-api-auditor", "sub-ui-reviewer"]))
            }
            case "simpleeffort": DispatchQueue.main.asyncAfter(deadline: .now() + 2) { choosingEffort = true }
            case "terminalkeyboard": DispatchQueue.main.asyncAfter(deadline: .now() + 2) { replying = true }
            case "terminalclose": DispatchQueue.main.asyncAfter(deadline: .now() + 2) { confirmClose = true }
            // `+` › Files on Mac, as the menu would open it; the Mac's files in the reply box (docs/files-v0.md §5).
            case "filessheet": DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { browsing = MacBrowse(start: workdir) }
            // A link held, as a long press on the address in the demo's screen would open its menu.
            case "terminallink": DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { holdFirstLink() }
            // The rest of the path cut over two lines tapped (`gn/concepts/split.html`): the Files browser over the page, at
            // the whole path's folder with its preview on top (files-v0 §12.4.2).
            case "terminalpath": DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if let hit = page.screen.links(workdir: workdir).last(where: { if case .file = $0.link { true } else { false } }) { page.screen.flash(hit); run(hit.link.actions[0], on: hit) }
            }
            default: break
            }
            #endif
        }
        .onDisappear { page.stop() }
        // The title's git: the list (read from every tab) follows a `cd`; the folders' git is otherwise read only on the
        // terminals tab.
        .task {
            while !Task.isCancelled {
                await model.terminals.refreshGit(model.api)
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoItems, maxSelectionCount: 5, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            reading { addFiles(await PickedFiles.photos(items)) }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                reading {
                    let (files, skipped) = await Task.detached(priority: .userInitiated) { PickedFiles.read(urls) }.value
                    if !skipped.isEmpty { page.error = "未发送：\(skipped.joined(separator: "、"))（超过 50 MB 或无法读取）" }
                    if !files.isEmpty { addFiles(files) }
                }
            case .failure(let failure): page.error = failure.localizedDescription
            }
        }
        .sheet(item: $browsing) { at in
            MacFilesSheet(terminal: page.id, start: at.start, file: at.file) { picks in
                browsing = nil
                addMacFiles(picks)
            }
            .followsLook()
        }
        // Files picked on the Files tab for this terminal (`Add to Reply…`): into the reply box as it opens.
        .onAppear { takeHandoff() }
        .onChange(of: model.files.handoff) { takeHandoff() }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { data in
                takingPhoto = false
                if let data { addFiles([UploadFile(name: "photo.jpg", type: "image/jpeg", data: data)]) }
            }
            .ignoresSafeArea()
        }
        // The reply box is for this phone: the size is its own.
        .onChange(of: replying) { if replying { page.userActed() } }
        // In the background the stream ends and the size goes back to the Mac; in front again and unlocked, it is this
        // phone's (review #2969: not under the lock).
        .onChange(of: Seen.of(scenePhase)) { _, seen in
            switch seen {
            case .behind: page.suspend()
            case .seen: page.resume()
            case .between: break
            }
        }
        .onAppear { model.viewedTerminal = page.id; model.notifier.prepare() }
        .onDisappear { if model.viewedTerminal == page.id { model.viewedTerminal = nil } }
        .onChange(of: page.removed) {
            guard page.removed else { return }
            TerminalViewMode.forget(page.id)
            if call?.isNow != false { model.terminals.remove(page.id) }
            dismiss()
            if restartWait.ended() { Task { await followRestart() } }
        }
        // From the page's opening: it may have been waiting already. Its session may change while it waits.
        .onChange(of: now.map { [String($0.restartPending), $0.agentSessionId ?? ""] }, initial: true) { restartWait.saw(now) }
        .onChange(of: fontSize) { page.screen.setFontSize(CGFloat(fontSize)) }
        // Files handed over from the Files tab while a reply was on its way: taken once it went.
        .onChange(of: page.sending) { if !page.sending { takeHandoff() } }
    }

    /// Where the agent is now, from the list as last read (it follows a `cd`).
    private var workdir: String { model.terminals.terminals.first { $0.id == page.id }?.workdir ?? opened.workdir }

    // MARK: the screen's taps (the cards over it are in TerminalCards.swift)

    /// A tap on the screen: on a link (or within a finger's slop of one), it opens in the Mac's browser — also when the
    /// program tracks the mouse, which would only get a click it has no use for. Else a click there when the program
    /// tracks the mouse (Claude Code's full screen: its options), the keyboard staying as it is; else the keyboard goes
    /// away.
    private func tapped(_ point: CGPoint) {
        page.userActed()
        if let hit = page.screen.link(at: point, workdir: workdir, tap: true) {
            page.screen.flash(hit)
            run(hit.link.actions[0], on: hit)
        } else if let cell = page.screen.clickCell(at: point) {
            Task { await page.click(col: cell.col, row: cell.row) }
        } else {
            replying = false
        }
    }

    /// A press held on a link: its menu by it (its whole address, then Open in Browser, Copy Link, Open in Safari).
    private func held(_ point: CGPoint) {
        guard let hit = page.screen.link(at: point, workdir: workdir) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        page.screen.flash(hit)
        linkMenu = LinkMenu(hit: hit, anchor: page.screen.frame(of: hit))
    }

    /// One of a link's actions. A copy is said on the screen for a moment; a link that did not open in the Mac's
    /// browser says why in the page's line.
    private func run(_ action: LinkAction, on hit: ScreenLink) {
        if action == .showInFiles { showInFiles(hit); return }
        Task {
            guard let words = await model.perform(action, on: hit.link, alternates: hit.alternates) else { return }
            if action == .copy { say(words) } else { page.error = words }
        }
    }

    /// A path on the screen in the Files browser over this page (docs/files-v0.md §12.4.2): of its readings (a path may
    /// or may not go on over the next line) the first the Mac has; a folder opens as itself, a file as its folder with
    /// its preview on top; none there, its nearest level, saying so.
    private func showInFiles(_ hit: ScreenLink) {
        // `~/…` as the Mac's home, when its last listing said where that is (the Mac takes `~` too).
        let home = model.files.home
        let paths = ([hit.link] + hit.alternates).compactMap { link -> String? in
            guard case .file(let p) = link else { return nil }
            guard let home, p == "~" || p.hasPrefix("~/") else { return p }
            return home + p.dropFirst()
        }
        guard let first = paths.first else { return }
        // Asked of this page's Mac, whichever is shown once the task runs.
        let source = model.fileSource, turn = model.rooms.turn, ticket = turn.ticket
        Task {
            var at = MacBrowse(start: first)
            for path in paths {
                guard turn.isNow(ticket) else { return }
                guard let d = try? await source?.fileDetails(path) else { continue }
                at = d.isFolder ? MacBrowse(start: path) : MacBrowse(start: MacPath.parent(path) ?? "/", file: path)
                break
            }
            if turn.isNow(ticket) { browsing = at }
        }
    }

    private func say(_ words: String) {
        said = words
        saidHides?.cancel()
        saidHides = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1400))
            if !Task.isCancelled { said = nil }
        }
    }

    #if DEBUG
    /// The demo's long press: the first address on the screen.
    private func holdFirstLink() {
        let links = page.screen.links(workdir: workdir)
        guard let hit = links.first(where: { if case .web = $0.link { true } else { false } }) ?? links.first else { return }
        page.screen.flash(hit)
        linkMenu = LinkMenu(hit: hit, anchor: page.screen.frame(of: hit))
    }
    #endif

    /// Where `+` › Files on Mac opens (docs/files-v0.md §12.4.2): a folder, and a file to show on top of it.
    private struct MacBrowse: Identifiable {
        let id = UUID()
        let start: String
        var file: String? = nil
    }

    private struct LinkMenu: Equatable {
        let hit: ScreenLink
        let anchor: CGRect
    }

    /// `Wheel ↑ 3`: what this drag has sent, gone 0.7 s after the last notch.
    private var wheelChip: some View {
        chip("Wheel \(wheeled > 0 ? "↑" : "↓") \(abs(wheeled))").padding(.trailing, 8).accessibilityHidden(true)
    }

    /// A few words over the screen for a moment: the wheel's notches, `Link Copied`.
    private func chip(_ words: String) -> some View {
        Text(words)
            .mono(11)
            .foregroundStyle(Color(white: 0.91))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.black)
            .overlay(Rectangle().strokeBorder(Color(white: 0.91), lineWidth: 1))
            .allowsHitTesting(false)
    }

    private func wheel(up: Bool, count: Int) {
        page.wheel(up: up, count: count)
        guard page.wheelWorks else { return }
        wheeled += up ? count : -count
        wheelChipHides?.cancel()
        wheelChipHides = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            wheeled = 0
        }
    }

    // MARK: keys and reply

    /// What an option needs first, within one screen: ⏎ (the one solid cap) and ⌫, the arrows, the numbers (terminal-v0 §1,
    /// 2026-10-01, user: 回车应该更靠前更显眼，有选项时需要用它选；要加一个退格，不然按上去的 1 2 3 删不掉).
    static let keys: [(TerminalKey, String)] = [(.enter, "⏎"), (.backspace, "⌫"), (.up, "↑"), (.down, "↓"), (.one, "1"), (.two, "2"),
                                                (.three, "3"), (.y, "y"), (.n, "n"), (.esc, "esc"), (.tab, "tab"), (.shiftTab, "⇧tab"),
                                                (.left, "←"), (.right, "→"), (.pageUp, "pgup"), (.pageDown, "pgdn"), (.ctrlC, "^C")]

    private var controls: some View {
        let _ = paletteSignature
        return VStack(spacing: 0) {
            if !suggestions.isEmpty { suggestionList }
            if let offered { offeredRow(offered) }
            if commandsMissing {
                Text("命令补全需要更新 Mac 上的 AgentSwitch。").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.l).padding(.vertical, 8)
                    .background(Theme.raised)
            }
            if !simple {
                HairRule()
            } else {
                Color.clear.frame(height: 8)
            }
            if let error = page.error {
                DockErrorBanner(message: error) { page.error = nil }
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.bottom, 6)
                    .glitch(on: error, onAppear: true)
            }
            if simple { TasksRow(plan: record.plan) }
            if simple, let banner = runningSubagentsBanner, recordSession != nil {
                PinnedSubagentsRow(banner: banner, showsTopHairline: RecordDisplay.plan(record.plan) != nil) {
                    viewingSubagent = SubagentPresentation(id: banner.firstId, scope: .running(initialIds: banner.ids))
                }
            }
            if !simple || showKeys || prompting {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        if replying {
                            Button { replying = false } label: { LookGlyph(icon: .keyboardHide, symbol: "keyboard.chevron.compact.down", size: 14, tier: .inline) }
                                .buttonStyle(KeyCapStyle())
                                .accessibilityLabel("hide keyboard")
                        }
                        ForEach(Self.keys, id: \.0) { key, label in
                            Button { Task { await page.press(key) } } label: { Text(label).mono(13, weight: key == .enter ? .semibold : .regular) }
                                .buttonStyle(KeyCapStyle(solid: key == .enter))
                                .disabled(page.status == .exited)
                        }
                    }
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, 8)
                }
            }
            composer
            if let note = page.sealedNote {
                Text(note).mono(11).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.l).padding(.bottom, 6)
            }
            // Codex's Daybreak switch and the model it is on do not go together: its next turn would not start, and
            // only its own screen would say so (docs/simple-view-v0.md §5.8).
            if simple, let clash = daybreakClash {
                Text(clash).font(.footnote).foregroundStyle(Theme.waiting).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.l).padding(.bottom, 6)
            }
            if simple { sessionLine }
        }
        // Down to the screen's bottom edge, under the keyboard too: its rounded corners and the gap above it would
        // otherwise show the window's light ground. In Simple View, fade softly at the top edge instead of a hard rule.
        .background {
            if simple {
                VStack(spacing: 0) {
                    LinearGradient(colors: [Theme.base.opacity(0), Theme.base], startPoint: .top, endPoint: .bottom)
                        .frame(height: 10)
                    Theme.base
                }
                .ignoresSafeArea(edges: .bottom)
            } else {
                page.ground.ignoresSafeArea(edges: .bottom)
            }
        }
        // One dark block with the screen whatever the phone's appearance (ui-v0 §7): the keys, the reply box, the
        // sealed box and its keyboard take the dark palette. Under the record they follow the phone.
        .modifier(DarkBlock(on: !simple))
    }

    /// Under the reply box in the simple view: how it asks, the model, how full its context is.
    private var sessionLine: some View {
        let mode = RecordDisplay.mode(record.mode) ?? RecordDisplay.mode(listed.mode) ?? listed.mode.capitalized
        let usage = RecordDisplay.usageLine(record.usage, meter: page.meter, now: Int64(Date().timeIntervalSince1970 * 1000))
        let session = HStack(spacing: 6) {
            // Skipping every permission is said in the colour of a warning (2026-10-07, as on the Mac).
            Text(mode).lineLimit(1).fixedSize().layoutPriority(1).foregroundStyle(mode == "Bypass" ? AnyShapeStyle(Theme.failed) : AnyShapeStyle(Theme.inkDim))
            Text("·").foregroundStyle(Theme.inkDim.opacity(0.65))
            modelMenu.layoutPriority(0)
            effortButton.layoutPriority(1)
            daybreakMenu.layoutPriority(1)
        }
        // How full the context is and the allowances (§5.25): at the row's end where they fit, else a row of their own
        // under it, at its end.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { session; Spacer(minLength: 8); usageWords(usage) }
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 6) { session; Spacer(minLength: 0) }
                usageWords(usage)
            }
        }
        .mono(11).foregroundStyle(Theme.inkDim)
        .padding(.horizontal, Theme.Space.l + 4).padding(.bottom, 6)
    }

    /// `Context 28% · 5h 12% · 7d 84%`: an allowance at 80% or over in the colour of what needs you. A long press says
    /// how full in tokens and when each starts afresh (a phone has no pointer to hover with).
    @ViewBuilder private func usageWords(_ line: UsageLine) -> some View {
        if !line.isEmpty {
            let parts: [(String, Bool)] = (line.context.map { [("Context \($0)", false)] } ?? []) + line.limits.map { ($0.text, $0.near) }
            parts.enumerated().reduce(Text("")) { text, part in
                let (i, (words, near)) = part
                let word = Text(words).foregroundColor(near ? Theme.waiting : nil)
                return i == 0 ? word : text + Text(" · ") + word
            }
            .lineLimit(1)
            .contextMenu {
                if let help = line.contextHelp { Text("Context \(help)") }
                ForEach(line.limits, id: \.text) { l in Text(l.help.map { "\(l.text) · \($0)" } ?? l.text) }
            }
        }
    }

    /// The model it is on, as far as anything says: what the agent last reported, the model of its last answer, the one
    /// it was started with.
    private var currentModel: String? {
        RecordDisplay.model(now: page.modelNow ?? listed.modelNow, record: record.usage?.model, started: listed.model)
    }

    /// How hard it thinks now: the level just asked for here, the last turn's in the record, the one it was started at.
    private var currentEffort: String? {
        EffortDisplay.level(asked: page.effortAsked, record: record.usage?.effort, started: listed.effort)
    }

    /// The level is chosen on a slider of its own beside the model, for an agent whose level the Mac can set (Claude
    /// Code; another where the terminal says so). The others choose theirs on their screen.
    private var slidesEffort: Bool {
        TerminalModelMenu.levelTakenWhileWorking(harness: page.harness, sets: listed.sets) != nil && page.status != .exited
            && !EffortDisplay.levels(model.terminals.list, harness: page.harness, current: currentModel, profile: listed.profile?.id).isEmpty
    }

    /// How hard it thinks, and a slider to change it (2026-10-07, user: 思考强度改成滑块调节): it takes a new level
    /// while it works too (the next request of the turn runs at it), not while it waits for an answer.
    @ViewBuilder private var effortButton: some View {
        if slidesEffort {
            let levels = EffortDisplay.levels(model.terminals.list, harness: page.harness, current: currentModel, profile: listed.profile?.id)
            let answering = page.status == .waiting || !page.permissions.isEmpty
            // Claude Code takes a level while it works; the others only at rest.
            let whileWorking = TerminalModelMenu.levelTakenWhileWorking(harness: page.harness, sets: listed.sets) ?? false
            let locked: String? = answering ? "它正在等待回答，回答后再调整。" : !whileWorking && page.status != .idle ? "它正在工作，结束后再调整。" : nil
            Text("·")
            Button { choosingEffort = true } label: {
                HStack(spacing: 3) {
                    Text(currentEffort.map(EffortDisplay.name) ?? EffortDisplay.word(page.harness)).lineLimit(1)
                    LookGlyph(glyph: "▾", symbol: "chevron.down", size: 10)
                }
                .mono(12, weight: .medium).foregroundStyle(.secondary)
                .padding(.vertical, 8).padding(.horizontal, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -8)
            .accessibilityLabel(EffortDisplay.word(page.harness).lowercased())
            .popover(isPresented: $choosingEffort, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                EffortPicker(levels: levels, level: currentEffort, enabled: locked == nil,
                             note: locked ?? EffortDisplay.persistenceNote(page.harness),
                             choose: { level in Task { await page.setEffort(level) } }) {
                    LookWord(EffortDisplay.word(page.harness)).mono(13, weight: .semibold).foregroundStyle(Theme.ink)
                }
                .frame(width: 200)
                .padding(.horizontal, 14).padding(.vertical, 12)
                .presentationCompactAdaptation(.popover)
                .followsLook()
            }
        }
    }

    /// Codex's Daybreak switch as it stands, where this terminal has one.
    private var daybreak: Bool? { page.daybreakNow ?? listed.daybreak }

    /// Why the model it is on cannot run as the switch stands (nil: it can, or there is no switch).
    private var daybreakClash: String? {
        guard let on = daybreak, page.status != .exited else { return nil }
        let options = model.terminals.list?.offeredModels(for: page.harness, profile: listed.profile?.id) ?? []
        let option = options.first { RecordDisplay.isCurrent($0, model: currentModel) }
        return TerminalDaybreak.clash(model: option, on: on, name: RecordDisplay.modelLabel(currentModel, in: options))
    }

    /// `Daybreak On ▾`: on, off — the one it stands at checked — and what turning it does beyond this session. Codex
    /// takes it while it works too (it holds from the next turn); not while it waits for an answer.
    @ViewBuilder private var daybreakMenu: some View {
        if let on = daybreak, page.status != .exited {
            let answering = page.status == .waiting || !page.permissions.isEmpty
            Text("·")
            Menu {
                Section(TerminalDaybreak.note) {
                    if answering {
                        Button("它正在等待回答，回答后再调整") {}.disabled(true)
                    } else {
                        ForEach([true, false], id: \.self) { want in
                            Button { Task { await page.setDaybreak(want) } } label: {
                                if want == on { Label(want ? "On" : "Off", systemImage: "checkmark") } else { Text(want ? "On" : "Off") }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(TerminalDaybreak.word(on)).lineLimit(1)
                    LookGlyph(glyph: "▾", symbol: "chevron.down", size: 10)
                }
                .mono(12, weight: .medium).foregroundStyle(.secondary)
                .padding(.vertical, 8).padding(.horizontal, 2)
                .contentShape(Rectangle())
            }
            .padding(.vertical, -8)
            .accessibilityLabel("daybreak")
        }
    }

    /// The model and how hard it thinks, and a menu to change either (docs/simple-view-v0.md §5.4, terminal-v0 §1
    /// 思考强度). Claude Code takes `/model <id>` and `/effort <level>` as commands: the Mac types them. The other agents
    /// choose in a picker of their own: the menu opens it in the terminal view.
    private var modelMenu: some View {
        let resting = page.status == .idle && page.permissions.isEmpty
        let word = EffortDisplay.word(page.harness)
        let options = model.terminals.list?.offeredModels(for: page.harness, profile: listed.profile?.id) ?? []
        let offer = TerminalModelMenu.offer(harness: page.harness, sets: listed.sets, exited: page.status == .exited, resting: resting,
                                            options: options, daybreak: daybreak)
        let label = RecordDisplay.modelLabel(currentModel, in: options) ?? "Model"
        return Menu {
            switch offer {
            case .ended:
                Button("终端已结束") {}.disabled(true)
            case .models(let options):
                Section(page.harness == "claude-code" ? "Model · Claude Code 会把它记成新会话的默认模型" : page.harness == "grok" ? "Model · Grok 会把它记成新会话的默认模型" : page.harness == "agy" ? "Model · Antigravity 会把它记成新会话的默认模型" : "Model") {
                    ForEach(options.filter { !$0.older }) { option in modelButton(option) }
                    let older = options.filter(\.older)
                    if !older.isEmpty { Menu("Older", systemImage: "clock") { ForEach(older) { option in modelButton(option) } } }
                }
            case .busy:
                Section("Model") { Button("它正在工作或等待回答，结束后再切换") {}.disabled(true) }
            case .picker:
                // Its own picker, on its own screen (Codex chooses the reasoning with the model there).
                Button(page.harness == "codex" ? "Model and Reasoning in Terminal…" : "Choose in Terminal…", systemImage: "terminal") {
                    show(.terminal)
                    Task { _ = await page.send(RecordDisplay.modelPicker(page.harness), sealed: false) }
                }
                .disabled(!resting)
                if let picker = EffortDisplay.picker(page.harness) {
                    Button("\(word) in Terminal…", systemImage: "terminal") {
                        show(.terminal)
                        Task { _ = await page.send(picker, sealed: false) }
                    }
                    .disabled(!resting)
                }
            }
        } label: {
            HStack(spacing: 3) {
                if page.changingModel { BrailleSpinner(color: .secondary) }
                Text([label, slidesEffort ? nil : currentEffort.map(EffortDisplay.name)].compactMap { $0 }.joined(separator: " · ")).lineLimit(1)
                LookGlyph(glyph: "▾", symbol: "chevron.down", size: 10)
            }
            .mono(12, weight: .medium)
            .foregroundStyle(.secondary)
            // A line of small words is hard to hit: the menu takes the room around its own.
            .padding(.vertical, 8).padding(.horizontal, 2)
            .contentShape(Rectangle())
        }
        .padding(.vertical, -8)
        .accessibilityLabel("model and \(word.lowercased())")
    }

    private func modelButton(_ option: TerminalModelOption) -> some View {
        Button {
            Task {
                guard await page.setModel(option.id) != nil else { return }
                // The list says which model it is on once the agent has said (the stream does at once, where it can).
                try? await Task.sleep(for: .seconds(1))
                await model.terminals.refreshList(model.api)
            }
        } label: {
            if RecordDisplay.isCurrent(option, model: currentModel) { Label(option.name, systemImage: "checkmark") } else { Text(option.name) }
        }
    }

    /// While it works and nothing is typed, the send key stops it (esc).
    private var stops: Bool {
        simple && page.status == .working && page.permissions.isEmpty && reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !page.sending
    }

    /// One box for both ways of replying, so switching keeps the text and the keyboard as they were (one text field,
    /// never swapped): a unified floating capsule (aligned with Mac's RecordDock) with `+` and send/stop nestled inside,
    /// or, from the lock, the desktop's sealed composer (ui-v0 §7.4).
    private var composer: some View {
        let capsuleRadius: CGFloat = look.isClassic ? (page.draftFiles.isEmpty ? 22 : 18) : 0
        let boxRadius: CGFloat = sealing ? (look.isClassic ? 14 : 0) : capsuleRadius
        return VStack(alignment: .leading, spacing: 0) {
            if !page.draftFiles.isEmpty {
                draftStrip
                if !sealing {
                    Theme.line.opacity(0.6).frame(height: 1)
                }
            }
            if sealing {
                // The head: black on the signal colour; in the classic look the lock in the accent and plain words.
                HStack(spacing: 8) {
                    PixelSprite(rows: PixelArt.lock, pixel: 2, color: look.isClassic ? Theme.signal : .black, strength: 1, shadow: false, picture: .lockSmall, onDark: false)
                    Text("Sealed → \(page.name)").mono(12, weight: look.isClassic ? .semibold : .regular).lineLimit(1)
                    Spacer(minLength: 4)
                    Button { toggleSealing() } label: { LookGlyph(glyph: "×", symbol: "xmark", size: 15).frame(width: 28, height: 26) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("cancel")
                }
                .foregroundStyle(look.isClassic ? Theme.ink : .black)
                .padding(.leading, look.isClassic ? 12 : 8)
                .frame(height: look.isClassic ? 34 : 26)
                .background(look.isClassic ? Color.clear : Theme.signal)
            }
            HStack(alignment: .bottom, spacing: 8) {
                if !sealing {
                    attachMenu
                }
                // The system's Paste takes a picture here (not into a sealed reply, which is text).
                replyText
                    .padding(.horizontal, sealing ? 12 : 2)
                    .padding(.vertical, sealing ? 9 : 6)
                if !sealing {
                    capsuleSendButton
                }
            }
            .padding(.horizontal, sealing ? 0 : 8)
            .padding(.vertical, sealing ? 4 : 6)
            if sealing {
                HStack(spacing: Theme.Space.s) {
                    Text("凭据在 Mac 上换成密文后再交给 agent").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    Button { Task { await send(reply, sealed: true) } } label: {
                        if page.sending { BrailleSpinner(color: Theme.base) } else { ButtonWord("Send") }
                    }
                    .buttonStyle(SquareButtonStyle(prominent: true))
                    .fixedSize()
                    .disabled(!canSend)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .grounded(sealing ? (look.isClassic ? Theme.panel : Theme.base) : Theme.panel, radius: boxRadius)
        .framed(sealing ? (look.isClassic ? Theme.line : Theme.ink) : Theme.line, radius: boxRadius)
        .shadow(color: !sealing && look.isClassic && simple ? .black.opacity(0.05) : .clear, radius: 4, y: 1)
        .background(DitherShadow().offset(x: 6, y: 6).opacity(sealing ? 1 : 0))
        .glitch(on: sealing)
        .padding(.leading, Theme.Space.l)
        .padding(.trailing, sealing ? Theme.Space.l + 6 : Theme.Space.l)
        .padding(.bottom, sealing ? Theme.Space.m + 6 : 6)
    }

    /// `+` menu nestled inside the composer capsule: camera, photos, files, Files on Mac, paste image, and keys toggle.
    private var attachMenu: some View {
        Menu {
            Button("Camera", systemImage: "camera") { replying = false; takingPhoto = true }
                .disabled(!CameraPicker.isAvailable)
            Button("Photos", systemImage: "photo.on.rectangle") { replying = false; pickingPhotos = true }
            Button("Files", systemImage: "folder") { replying = false; pickingFiles = true }
            Button("Files on Mac", systemImage: "laptopcomputer") { replying = false; browsing = MacBrowse(start: workdir) }
            Button("Paste Image", systemImage: "doc.on.clipboard") { pasteImages() }
            // The keys are out of the way under the record until they are wanted.
            if simple { Button(showKeys ? "Hide Keys" : "Keys", systemImage: "keyboard") { showKeys.toggle() } }
        } label: {
            Group {
                if look.isClassic {
                    Image(systemName: "plus").font(.system(size: 17, weight: .medium))
                } else {
                    Text("+").font(.system(size: 18, weight: .medium, design: .monospaced))
                }
            }
            .foregroundStyle(Theme.secondaryInk)
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
        }
        .tint(Theme.ink)
        .disabled(page.sending || page.status == .exited)
        .accessibilityLabel("attach")
    }

    /// Compact send / stop disc (or square in Pixel) nestled inside the trailing edge of the composer capsule.
    private var capsuleSendButton: some View {
        let active = canSend || page.sending || stops
        return Button { Task { if stops { await page.press(.esc) } else { await sendDirect() } } } label: {
            sendLabel
                .foregroundStyle(active ? (look.isClassic ? Theme.onFill : Theme.base) : Theme.inkDim)
                .frame(width: 30, height: 30)
                .background {
                    if look.isClassic {
                        Circle().fill(active ? Theme.fill : Theme.raised)
                    } else {
                        Rectangle()
                            .fill(active ? Theme.fill : Color.clear)
                            .overlay(Rectangle().strokeBorder(active ? Color.clear : Theme.line, lineWidth: 1))
                    }
                }
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend && !stops)
        .accessibilityLabel(stops ? "stop" : "send")
    }

    private var replyText: ReplyTextView {
        // The terminal's reply: its words, and the placeholders of files added for the box to put where its caret is.
        let draft = Bindable(page.draft)
        var field = ReplyTextView(prompt: sealing ? "Message" : "回复", text: draft.text, pending: draft.pending, focused: $replying, monospaced: sealing,
                                  lines: sealing ? 2...6 : 1...5, onImages: sealing ? nil : { pasted($0) })
        #if DEBUG
        if UserDefaults.standard.string(forKey: "uiDemoScreen") == "simplepaste" { field.demoBoard = DemoData.pasteBoard }
        #endif
        return field
    }

    /// `+` › Paste Image. While a reply is on its way no picture is taken (lead #3277), and the clipboard is not read.
    private func pasteImages() {
        if let why = page.refusal { page.error = why; return }
        let images = PickedFiles.pastedImages()
        guard !images.isEmpty else { page.error = "剪贴板中无图片"; return }
        addFiles(images)
    }

    /// Pictures from the box's own Paste (a long press, the keyboard's): not while a reply is on its way.
    private func pasted(_ images: [UIImage]) {
        if let why = page.refusal { page.error = why; return }
        addFiles(PickedFiles.files(from: images))
    }

    /// The Mac's files and folders picked in Files: their placeholders put where the caret is; their paths go with the
    /// reply. Not while a reply is on its way.
    private func addMacFiles(_ picks: [MacPick]) {
        if let why = page.refusal { page.error = why; return }
        if !page.addMacFiles(picks).isEmpty { replying = true }
    }

    /// Files handed over from the Files tab; while a reply is on its way they wait for it.
    private func takeHandoff() {
        guard let handoff = model.files.handoff, handoff.terminal == page.id, !page.sending else { return }
        model.files.handoff = nil
        addMacFiles(handoff.picks)
    }

    /// Picked files: kept for the reply, their placeholders put where the caret is; nothing is sent yet. Not while a
    /// reply is on its way: said instead (lead #3277).
    private func addFiles(_ files: [UploadFile]) {
        if let why = page.refusal { page.error = why; return }
        if !page.addDraftFiles(files).isEmpty { replying = true }
    }

    /// Files given that take a while to read (Photos, the Files app): no reply goes from the pick until they are in,
    /// and none is read while a reply is on its way (lead #3277).
    private func reading(_ read: @escaping @MainActor () async -> Void) {
        if page.draft.whileReading(read) == nil { page.error = page.refusal }
    }

    /// The reply's files above the box: the picture (or the file's name), its number as the placeholder says, × to take
    /// it out (its placeholder goes too).
    private var draftStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(page.draftFiles) { d in
                    ZStack(alignment: .topTrailing) {
                        VStack(alignment: .leading, spacing: 3) {
                            Group {
                                if let thumbnail = d.thumbnail {
                                    Image(uiImage: thumbnail).resizable().scaledToFill()
                                } else {
                                    LookGlyph(icon: d.isFolder ? .folder : .doc, symbol: d.isFolder ? "folder" : d.macPath != nil ? FileIcon.symbol(for: d.name) : "doc", size: 18, weight: .regular, tier: .bar)
                                        .foregroundStyle(Theme.ink.opacity(0.75))
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                            .frame(width: 48, height: 48)
                            .clipped()
                            .overlay(Rectangle().strokeBorder(d.sensitive ? Theme.waiting : Theme.line, lineWidth: 1))
                            // A file of the Mac's: `on Mac` (not sent, its path goes); one that may hold a password, the
                            // amber mark (docs/files-v0.md §4).
                            HStack(spacing: 3) {
                                if d.sensitive {
                                    LookGlyph(glyph: "!", symbol: "exclamationmark.triangle.fill", size: 10, weight: .bold, scale: 0.95).foregroundStyle(Theme.waiting)
                                        .accessibilityLabel("可能含有密码或密钥")
                                }
                                Text(verbatim: d.isImage ? "#\(d.number)" : "#\(d.number) \(d.name)").mono(10).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: 96, alignment: .leading)
                            if d.macPath != nil { Text("on Mac").mono(9).foregroundStyle(.tertiary) }
                        }
                        Button {
                            reply = TerminalDraft.remove(d.token, from: reply)
                            page.removeDraftFile(d)
                        } label: {
                            LookGlyph(glyph: "×", symbol: "xmark", size: 12).foregroundStyle(Theme.base).frame(width: 18, height: 18)
                                .grounded(Theme.ink, radius: 9)
                        }
                        .buttonStyle(.plain)
                        .offset(x: 6, y: -6)
                        .accessibilityLabel("remove \(d.token)")
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
    }

    /// Between the two ways; the keyboard stays as it was.
    private func toggleSealing() {
        withAnimation(.snappy(duration: 0.18)) { sealing.toggle() }
    }

    @ViewBuilder
    private var sendLabel: some View {
        if page.sending {
            BrailleSpinner(color: look.isClassic ? Theme.onFill : Theme.base)
        } else if stops {
            if look.isClassic { Image(systemName: "stop.fill").font(.system(size: 11, weight: .bold)) } else { PixelIconView(icon: .stop, tier: .bar) }
        } else if look.isClassic {
            Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
        } else {
            PixelIconView(icon: .send, tier: .bar)
        }
    }

    // MARK: what it offers as the next message

    /// Claude Code's prompt suggestion, while it rests and the reply box is empty (docs/simple-view-v0.md §5.6).
    private var offered: String? {
        guard !sealing, reply.isEmpty, page.status == .idle, let text = page.suggestion, !text.isEmpty else { return nil }
        return text
    }

    /// One line over the reply box: a tap writes it in, yours to change or send.
    private func offeredRow(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Theme.line.frame(height: 1)
            Button { reply = text; replying = true } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    LookWord("Use").mono(11).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("use suggestion")
        }
        .background(Theme.raised)
    }

    // MARK: slash commands

    private var suggestions: [SlashCommand] { sealing ? [] : SlashCommand.matching(reply, in: page.commands) }

    /// `/` typed on a Mac that cannot list the commands: say so instead of showing nothing.
    private var commandsMissing: Bool {
        !sealing && page.commandsUnavailable && reply.hasPrefix("/") && !reply.contains(where: \.isWhitespace)
    }

    /// What `/` may be: tap one to put it in the box (a space after it, ready for arguments).
    private var suggestionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Theme.line.frame(height: 1)
            ForEach(suggestions) { c in
                Button { reply = "/\(c.name) " } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("/\(c.name)").mono(13, weight: .medium).foregroundStyle(Theme.ink).lineLimit(1).fixedSize()
                        Text(c.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        if c.source != "builtin" { Text(c.source).mono(10).foregroundStyle(.tertiary) }
                    }
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(Theme.raised)
    }

    private var canSend: Bool {
        // Nor while a picture read is still to be put in the box (review #3346).
        !page.sending && page.reading == 0 && page.draft.pending.isEmpty && page.status != .exited
            && !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Typed straight in, unless it looks like a secret: then asked which way.
    private func sendDirect() async {
        guard canSend else { return }
        // (No question about text that looks like a secret: a terminal's reply is typed as written, 2026-10-08.)
        await send(reply, sealed: false)
    }

    /// What went leaves the box with its placeholders; what was typed on meanwhile stays (lead #3277).
    private func send(_ text: String, sealed: Bool) async {
        let went = await page.send(text, sealed: sealed, fromBox: true)
        if went, sealed { toggleSealing() }
    }

    /// It wrote a session of its own that the Mac can delete (one continued in place stays: the Mac refuses).
    /// Closing deletes the record with it only for Claude Code (the record it reported starting; the service deletes no
    /// other agent's on close), as the web page offers it; other sessions are deleted from the list.
    private var canDeleteRecord: Bool { page.ownsRecord && page.harness == "claude-code" }

    private func close(deleteRecord: Bool = false) async {
        if await page.close(deleteRecord: deleteRecord) {
            if call?.isNow != false { model.terminals.remove(page.id) }
            dismiss()
        }
    }
}

/// The dark palette for what sits with a terminal's screen; nothing under the record, which follows the phone.
private struct DarkBlock: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on { content.environment(\.colorScheme, .dark) } else { content }
    }
}

/// The reply being written to each terminal, kept while its page is closed (for as long as the app runs): its words,
/// and the pictures and files standing in them (lead #3215, as Android's 3153069d), so the page opened again has them
/// and numbers the next one on. One for each terminal, which every page of it shares (review #3310).
@MainActor enum ReplyDrafts {
    static let shared = TerminalReplies<TerminalPageModel.DraftFile>()
}

/// The conversation's text size on this iPhone (Settings › Appearance › Text Size): steps up or down from the size
/// iOS is set to. The terminal's own size is its pinch.
enum RecordTextSize {
    static let key = "record.textStep"
    static let steps = -3...4

    static func shifted(_ system: DynamicTypeSize, by step: Int) -> DynamicTypeSize {
        let all = DynamicTypeSize.allCases
        let at = all.firstIndex(of: system) ?? 3
        return all[min(max(at + step, 0), all.count - 1)]
    }
}

private struct RecordTextSizeModifier: ViewModifier {
    let step: Int
    @Environment(\.dynamicTypeSize) private var system

    func body(content: Content) -> some View { content.dynamicTypeSize(RecordTextSize.shifted(system, by: step)) }
}

extension View {
    func recordTextSize(_ step: Int) -> some View { modifier(RecordTextSizeModifier(step: step)) }
}
