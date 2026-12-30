import AgentSwitchMacCore
import AppKit
import SwiftUI

// What the Terminals page does when asked (the web page's `select`, `focusOn`, `splitFocused`, `start`, `resume`,
// `closeTerminal` …, natively): showing a terminal, the panes, a new terminal, going on with a session, names, closing.

extension TerminalsModel {
    // MARK: showing a terminal

    /// Terminal `id` on screen: out in a window of its own, that window comes forward; shown in a pane already, that
    /// pane takes the focus; else it goes in the pane in focus. `loading`: a line over the screen until the agent draws.
    func select(_ id: String, loading: String? = nil) {
        guard terminal(id) != nil else { return }
        guard here(id) else { return onRaise(id) }
        if let shown = TerminalPanes.paneShowing(layout, id) {
            focusPane = shown.id
            readOnlyPanes.removeValue(forKey: shown.id)
            readOnlyPollGen[shown.id, default: 0] += 1
            setLayout(layout)
        } else {
            readOnlyPanes.removeValue(forKey: focusPane)
            readOnlyPollGen[focusPane, default: 0] += 1
            setLayout(TerminalPanes.show(layout, focusPane, id))
        }
        creating = false
        createError = ""
        syncPanes()
        focused?.say(loading)
        defaults?.set(id, forKey: Keys.last)
        onFocusScreen(focusPane)
    }

    /// Clicking a sidebar subagent row selects its parent terminal, ensures Simple View is active,
    /// and opens the Option A subagent viewer in `running` scope directly on `subagentId` (`#5887`, `#5984`).
    func openSubagent(_ subagentId: String, in terminalId: String) {
        select(terminalId)
        guard here(terminalId) else { return }
        if !simpleMode {
            setSimple(true, pane: focusPane)
        }
        focused?.record.openRunningSubagent(subagentId)
    }

    /// The focus to pane `id`: its terminal has the keyboard, the bar and the status bar; an empty pane says what to do.
    func focus(pane id: Int, force: Bool = false) {
        guard TerminalPanes.pane(layout, id) != nil else { return }
        guard force || id != focusPane || creating else { return }
        focusPane = id
        creating = false
        setLayout(layout)
        syncPanes()
        onFocusScreen(id)
    }

    // MARK: the panes

    /// ⌘D, ⌘⇧D, the bar's buttons: the pane in focus split, the new half empty and in focus.
    @discardableResult
    func split(_ side: PaneSide) -> Bool {
        guard paneList.count < TerminalPanes.maxPanes else { say("最多 \(TerminalPanes.maxPanes) 个分屏。"); return false }
        guard !zoomed else { say("先按 ⌘⇧↩ 还原，再分屏。"); return false }
        let rect = placed(in: area).panes.first { $0.id == focusPane }?.rect
        let across = side == .left || side == .right
        let room = rect.map { across ? $0.width >= 2 * TerminalPanes.minWidth + TerminalPanes.gap : $0.height >= 2 * TerminalPanes.minHeight + TerminalPanes.gap } ?? false
        guard room, let made = TerminalPanes.split(layout, focusPane, side) else { say("这一块太小，无法再分。"); return false }
        // Split off a record (or off a pane waiting as one): the new pane is the simple view too — the window keeps
        // its look, and what lands there is shown as its record (2026-10-07, user: 简略模式下我点击分屏会切回暗黑终端模式).
        setLayout(made.root)
        focus(pane: made.pane, force: true)
        return true
    }

    func closePane(_ id: Int) {
        guard many else { return }
        readOnlyPanes.removeValue(forKey: id)
        readOnlyActing.remove(id)
        readOnlyPollGen.removeValue(forKey: id)
        setLayout(TerminalPanes.close(layout, id))
        focus(pane: focusPane, force: true)
    }

    /// ⌘⇧↩: the pane in focus alone, or all of them again.
    func toggleZoom() {
        guard many else { return }
        zoomed.toggle()
        onFocusScreen(focusPane)
    }

    /// ⌘⌥ arrows: the focus to the pane next door.
    func focusNeighbor(dx: Int, dy: Int) {
        guard many, !zoomed, let next = TerminalPanes.neighbor(placed(in: area).panes, of: focusPane, dx: dx, dy: dy) else { return }
        focus(pane: next)
    }

    /// A line between panes dragged to `at` (points along its split's axis, from the split's start).
    func dragLine(_ line: TerminalPanes.Line, to at: CGFloat) {
        sizing = true
        layout = TerminalPanes.resize(layout, line.id, TerminalPanes.ratio(layout, line: line.id, in: line.box, at: at))
    }

    func endLineDrag() {
        sizing = false
        setLayout(layout)
    }

    /// A double click on a line: half each.
    func evenLine(_ id: Int) { setLayout(TerminalPanes.resize(layout, id, 0.5)) }

    // MARK: rows

    /// The terminal a session is already continued in, if any.
    func openedAs(_ session: SessionSummary) -> TerminalInfo? {
        terminals.first { $0.running && ($0.resumedFrom == session.sessionId || $0.agentSessionId == session.sessionId) }
    }

    /// A row clicked: its terminal in the pane in focus (a session goes on there); with ⌘, in a new pane to the right.
    func open(_ item: TerminalRowItem, beside: Bool = false) {
        if beside { return openBeside(item) }
        switch item {
        case .terminal(let id): select(id)
        case .session(let session): resume(session)
        }
    }

    private func openBeside(_ item: TerminalRowItem) {
        let term: String? = switch item {
        case .terminal(let id): id
        case .session(let session): openedAs(session)?.id
        }
        if let term, TerminalPanes.paneShowing(layout, term) != nil || !here(term) { return select(term) }
        guard split(.right) else { return }
        if let term { select(term) } else if case .session(let session) = item { resume(session) }
    }

    /// A row let go on a pane: its middle shows it there, an edge splits that side for it.
    func drop(_ item: TerminalRowItem, on pane: Int, _ zone: PaneZone) {
        zoomed = false
        let term: String? = switch item {
        case .terminal(let id): id
        case .session(let session): openedAs(session)?.id
        }
        if let term {
            guard here(term), let done = TerminalPanes.drop(layout, term, on: pane, zone) else { return }
            focusPane = done.pane
            setLayout(done.root)
            return select(term)
        }
        guard case .session(let session) = item else { return }
        var target = pane
        if case .side(let side) = zone {
            guard let made = TerminalPanes.split(layout, pane, side) else { return }
            setLayout(made.root)
            target = made.pane
        }
        focus(pane: target, force: true)
        resume(session)
    }

    func toggleFolder(_ cwd: String) {
        collapsed = collapsed.contains(cwd) ? collapsed.subtracting([cwd]) : collapsed.union([cwd])
    }

    func toggleMore(_ cwd: String) {
        expanded = expanded.contains(cwd) ? expanded.subtracting([cwd]) : expanded.union([cwd])
    }

    /// A terminal just started or continued shows in the list: its folder and every folder above it open.
    private func unfold(_ cwd: String) {
        let above = Set(TerminalTree.foldersAbove(cwd))
        if !collapsed.isDisjoint(with: above) { collapsed = collapsed.subtracting(above) }
    }

    // MARK: the list's side

    func toggleList() { sideClosed.toggle() }

    /// The list's edge dragged to `x`: its width within its limits; past the left edge it closes.
    func dragSide(to x: CGFloat, pageWidth: CGFloat) {
        if x < Side.closeBelow { sideClosed = true; return }
        sideClosed = false
        sideWidth = Swift.max(Side.min, Swift.min(x, Side.max, pageWidth - Side.room)).rounded()
    }

    func focusSearch() {
        if sideClosed { sideClosed = false }
        searchFocus += 1
    }

    func leaveSearch() {
        query = ""
        onFocusScreen(focusPane)
    }

    // MARK: a new terminal

    /// One can leave the panel: there is a terminal or read-only session to go back to.
    var canLeaveCreate: Bool {
        TerminalPanes.pane(layout, focusPane)?.term != nil || paneList.contains { $0.term != nil } || !readOnlyPanes.isEmpty || many
    }

    /// The new-terminal panel in the pane in focus; `folder`: started from a folder's `+`.
    func showCreate(folder: String? = nil) {
        creating = true
        createError = ""
        if !agents.contains(pickedAgent), let first = agents.first { pickedAgent = first }
        if !TerminalListText.modes.contains(where: { $0.id == pickedMode }) { pickedMode = "manual" }
        if let folder { folderText = TerminalTree.tilde(folder) } else if folderText.isEmpty { folderText = "~" }
        // The profiles to choose between, as they are now; the panel offers the one last chosen until another is.
        pickedProfiles = [:]
        Task { await refreshProfiles() }
    }

    /// Each agent's profiles (docs/profiles-v0.md §3.3): what the new-terminal panel and `Resume As` choose between.
    func refreshProfiles() async {
        profilesFetchGen += 1
        let gen = profilesFetchGen
        guard let all = try? await client().profiles(), gen == profilesFetchGen else { return }
        if profiles != all {
            profiles = all
            for (agent, id) in pickedProfiles where all[agent]?.profiles.contains(where: { $0.id == id }) != true {
                pickedProfiles.removeValue(forKey: agent)
            }
        }
    }

    /// The profile the panel has chosen for the agent picked: nil when the agent has only the Mac's own.
    var pickedProfile: AgentProfile? {
        guard let list = profiles[pickedAgent], list.several else { return nil }
        return pickedProfiles[pickedAgent].flatMap { id in list.profiles.first { $0.id == id } } ?? list.offered
    }

    func cancelCreate() {
        guard creating, canLeaveCreate else { return }
        creating = false
        createError = ""
        focus(pane: focusPane, force: true)
    }

    /// The folders offered under the panel's field: where the terminals and the sessions are.
    var knownFolders: [String] {
        var seen: Set<String> = []
        return (terminals.map(\.cwd) + sessions.map(\.cwd)).map(TerminalTree.tilde).filter { seen.insert($0).inserted }.prefix(30).map { $0 }
    }

    func start() {
        guard creating, !starting else { return }
        let cwd = folderText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cwd.isEmpty else { createError = "请填写文件夹。"; return }
        starting = true
        createError = ""
        let agent = pickedAgent
        let model = pickedModel
        let body = NewTerminalRequest(harness: agent, cwd: cwd, model: model, effort: pickedEffort, mode: pickedMode, cols: gridHere?.cols, rows: gridHere?.rows, profile: pickedProfile?.id)
        let c = client()
        Task {
            defer { starting = false }
            // A folder not yet trusted is asked about here once, before the agent asks in its own words (user #463).
            // This Mac's own list: not asked for another node's folder, nor for an agent that has no such question.
            if !c.isRemote, TrustChoice.asks(agent), let state = try? await c.trustCheck(cwd), !state.trusted, state.allowed {
                let answer = await ask(TerminalSheet(title: "信任这个文件夹？", body: cwd, confirm: "", choices: TrustChoice.allCases.map(\.title)))
                guard answer.ok, let choice = answer.choice.flatMap(TrustChoice.init(rawValue:)), creating else { return }
                if choice != .no {
                    do { try await c.trustFolder(cwd, alone: choice == .folder) } catch { createError = Self.reason(error); return }
                }
            }
            do {
                let made = try await c.createTerminal(body)
                defaults?.set(cwd, forKey: Keys.folder)
                unfold(made.cwd)
                await refresh()
                select(made.id, loading: "Starting \(TerminalListText.agentName(agent))")
            } catch {
                createError = Self.reason(error)
            }
        }
    }

    // MARK: going on with a session

    func continueAs(_ terminal: TerminalInfo, profile: AgentProfile) {
        guard let session = terminal.agentSessionId, opening == nil else { return }
        let c = client()
        Task {
            let answer = await ask(TerminalSheet(title: "以 \(profile.name) 继续？", body: "会传递旧上下文，包括原会话里的消息、代码、路径和工具输出。会话记录移到目标 Profile 并换新的会话 ID，工作文件不动。当前进程将结束，正在执行的操作会中断。", confirm: "Continue"))
            guard answer.ok, opening == nil else { return }
            select(terminal.id)
            let previousLayout = layout
            let previousPane = focusPane
            opening = session
            defer { opening = nil }
            do {
                let request = ResumeTerminalRequest(harness: terminal.harness, cwd: terminal.cwd, agentSessionId: session,
                    title: terminal.name, mode: terminal.resumeMode, cols: gridHere?.cols, rows: gridHere?.rows,
                    profile: profile.id, switchFrom: terminal.id, allowContextTransfer: true)
                switch try await c.resumeTerminal(request) {
                case .started(let next), .existing(let next):
                    await refresh()
                    focusPane = previousPane
                    setLayout(TerminalPanes.show(previousLayout, previousPane, next.id))
                    select(next.id)
                case .elsewhere: say("会话正在其他程序中运行，请先退出后再续接。")
                case .folderGone: say("会话文件夹已不存在，请从历史会话选择新目录后恢复。")
                }
            } catch { say("切换配置失败：\(Self.reason(error))") }
        }
    }

    /// Continues a session in the pane in focus. Open here already: that terminal. Open in another program: asked
    /// whether to fork (one writer at a time). Its folder gone: asked where to go on (docs/terminal-v0.md §5).
    /// `profile`: `Resume As` — under that one; nil: under the one it last ran under.
    func resume(_ session: SessionSummary, as profile: String? = nil) {
        guard TerminalListText.resumable.contains(session.harness), opening == nil else { return }
        if let open = openedAs(session) {
            if let profile, profile != (open.profileId ?? "default"), let target = profiles[session.harness]?.profiles.first(where: { $0.id == profile }) {
                return continueAs(open, profile: target)
            }
            return select(open.id)
        }
        let name = TerminalListText.brief(session.title)
        let c = client()
        Task {
            if profile != nil {
                let answer = await ask(TerminalSheet(title: "以所选 Profile 继续？", body: "会传递旧上下文，包括消息、代码、路径和工具输出。会话记录移到目标 Profile 并换新的会话 ID，工作文件不动。", confirm: "Continue"))
                guard answer.ok else { return }
            }
            if !TerminalListText.checked.contains(session.harness), session.active {
                let answer = await ask(TerminalSheet(title: "继续「\(name)」？", body: TerminalListText.mayBeOpen(session.harness), confirm: "Resume"))
                guard answer.ok else { return }
            }
            opening = session.sessionId
            creating = false
            focused?.say("Opening 「\(name)」")
            defer { opening = nil }
            do {
                // How it asks: as its record says; a record that does not say (pi's, OpenCode's) as last picked for a new
                // terminal, and with nothing picked yet — the panel was never opened on this page — the service's own
                // choice. An empty mode was sent then, and refused (2026-10-11: 无法继续「你好」：mode: Invalid option).
                let picked = TerminalListText.modes.contains { $0.id == pickedMode } ? pickedMode : nil
                var body = ResumeTerminalRequest(harness: session.harness, cwd: session.cwd, agentSessionId: session.sessionId,
                                                 title: session.title.isEmpty ? nil : session.title, mode: session.mode ?? picked,
                                                 cols: gridHere?.cols, rows: gridHere?.rows, profile: profile, allowContextTransfer: profile != nil ? true : nil)
                var first: (cwd: String, alike: [String], near: String?)?
                while true {
                    switch try await c.resumeTerminal(body) {
                    case .started(let terminal):
                        unfold(terminal.cwd)
                        await refresh()
                        return select(terminal.id, loading: "Opening 「\(name)」")
                    case .existing(let terminal):
                        unfold(terminal.cwd)
                        await refresh()
                        return select(terminal.id)
                    case .elsewhere(let app, let pid, let forkable):
                        openReadOnly(session, app: app, pid: pid, forkable: forkable, profile: profile, in: focusPane)
                        return
                    case .folderGone(let cwd, let alike, let near):
                        let was = first ?? (cwd, alike, near)
                        first = was
                        let again = cwd != was.cwd
                        let offers = was.alike + (was.near.map { [$0] } ?? [])
                        let answer = await ask(TerminalSheet(title: "「\(name)」的文件夹已不存在",
                                                             body: "这段会话原来在 \(TerminalTree.tilde(was.cwd))，该文件夹可能已被移动、改名或删除。\(again ? "所选的 \(TerminalTree.tilde(cwd)) 也不存在。" : "")请选择一个文件夹，会话将在那里继续。",
                                                             confirm: "Resume", offers: offers), folder: again ? cwd : was.alike.first ?? "")
                        guard answer.ok, !answer.folder.isEmpty else { return left() }
                        body = body.continuing(in: answer.folder)
                    }
                }
            } catch {
                say("无法继续「\(name)」：\(Self.reason(error))")
                left()
            }
        }
    }

    /// Going on was left or failed: the pane shows what it held, else the first terminal, else the panel.
    private func left() {
        focused?.say(nil)
        if TerminalPanes.pane(layout, focusPane)?.term != nil || readOnlyPanes[focusPane] != nil || many { return focus(pane: focusPane, force: true) }
        if let first = order.first(where: here) { select(first) } else { showCreate() }
    }

    // MARK: read-only live view & external lock release (`#6312`)

    /// Opens an externally-occupied session in Read-Only Live Record View instead of blocking with a modal dialog (`#6312`).
    func openReadOnly(_ session: SessionSummary, app: String?, pid: Int?, forkable: Bool, profile: String? = nil, in paneId: Int) {
        let next = ReadOnlySession(
            summary: session,
            state: .locked(app: app, pid: pid, forkable: forkable, unsupported: false),
            profile: profile
        )
        if let existing = readOnlyPanes.first(where: { $0.value.summary.recordID == session.recordID })?.key {
            focusPane = existing
            readOnlyPanes[existing] = next
            readOnlyPollGen[existing, default: 0] += 1
        } else {
            focusPane = paneId
            setLayout(TerminalPanes.show(layout, paneId, nil))
            readOnlyPanes[paneId] = next
            readOnlyPollGen[paneId, default: 0] += 1
        }
        creating = false
        createError = ""
        focused?.say(nil)
        syncPanes()
    }

    /// Polls `GET /sessions/:harness/:id/elsewhere` for a read-only pane while visible.
    /// Returns `false` when polling should stop (e.g. older daemon 404, pane switched away, or live terminal adopted).
    @discardableResult
    func pollReadOnlyElsewhere(pane id: Int) async -> Bool {
        guard !stopped, let ro = readOnlyPanes[id] else { return false }
        let gen = (readOnlyPollGen[id] ?? 0) + 1
        readOnlyPollGen[id] = gen
        let c = client()
        do {
            let status = try await c.sessionElsewhere(harness: ro.summary.harness, id: ro.summary.sessionId)
            guard !Task.isCancelled, !stopped, readOnlyPollGen[id] == gen,
                  let current = readOnlyPanes[id], current.summary.recordID == ro.summary.recordID else { return false }
            guard let status else {
                // Older daemon (HTTP 404): gracefully keep read-only viewing with manual Try Take Over / Fork.
                let degraded = current.state.applying(nil)
                if degraded != current.state {
                    readOnlyPanes[id]?.state = degraded
                    syncPanes()
                }
                return false
            }
            if let openId = status.openTerminalId {
                await adoptOpenTerminal(openId, replacingReadOnlyIn: id)
                return false
            }
            let updated = current.state.applying(status)
            if updated != current.state {
                readOnlyPanes[id]?.state = updated
                syncPanes()
            }
            return true
        } catch {
            // Transient network errors do not show an error banner during background lock polling.
            return !Task.isCancelled && !stopped && readOnlyPanes[id]?.summary.recordID == ro.summary.recordID
        }
    }

    /// Seamlessly replaces a read-only pane with an already-open live AgentSwitch terminal (`openTerminalId`, `#6312`).
    func adoptOpenTerminal(_ terminalId: String, replacingReadOnlyIn paneId: Int) async {
        guard !stopped else { return }
        await refresh()
        guard !stopped, terminal(terminalId) != nil else { return }
        readOnlyPanes.removeValue(forKey: paneId)
        readOnlyPollGen[paneId, default: 0] += 1
        guard here(terminalId) else {
            syncPanes()
            onRaise(terminalId)
            return
        }
        focusPane = paneId
        if let shown = TerminalPanes.paneShowing(layout, terminalId), shown.id != paneId {
            focusPane = shown.id
            setLayout(layout)
        } else {
            setLayout(TerminalPanes.show(layout, paneId, terminalId))
        }
        creating = false
        createError = ""
        syncPanes()
        defaults?.set(terminalId, forKey: Keys.last)
        onFocusScreen(focusPane)
    }

    /// Takes over a read-only session once its external lock is released (or manually retried on older daemons, `#6312`).
    func takeOverReadOnly(pane id: Int) {
        resumeReadOnly(pane: id, fork: false)
    }

    /// Forks a read-only session into a new writable terminal (`#6312`).
    func forkReadOnly(pane id: Int) {
        resumeReadOnly(pane: id, fork: true)
    }

    private func resumeReadOnly(pane id: Int, fork: Bool) {
        guard !stopped, let ro = readOnlyPanes[id], !readOnlyActing.contains(id), opening == nil else { return }
        if fork, !ro.state.canFork { return }
        let session = ro.summary
        let name = TerminalListText.brief(session.title)
        let c = client()
        readOnlyActing.insert(id)
        opening = session.sessionId
        panes[id]?.record.setError(nil)
        Task {
            defer {
                readOnlyActing.remove(id)
                opening = nil
            }
            do {
                let picked = TerminalListText.modes.contains { $0.id == pickedMode } ? pickedMode : nil
                var body = ResumeTerminalRequest(
                    harness: session.harness,
                    cwd: session.cwd,
                    agentSessionId: session.sessionId,
                    title: session.title.isEmpty ? nil : session.title,
                    mode: session.mode ?? picked,
                    fork: fork ? true : nil,
                    cols: gridHere?.cols,
                    rows: gridHere?.rows,
                    profile: ro.profile,
                    allowContextTransfer: ro.profile != nil ? true : nil
                )
                var first: (cwd: String, alike: [String], near: String?)?
                while true {
                    switch try await c.resumeTerminal(body) {
                    case .started(let terminal):
                        unfold(terminal.cwd)
                        readOnlyPanes.removeValue(forKey: id)
                        readOnlyPollGen[id, default: 0] += 1
                        await refresh()
                        guard !stopped else { return }
                        focusPane = id
                        setLayout(TerminalPanes.show(layout, id, terminal.id))
                        syncPanes()
                        focused?.say("Opening 「\(name)」")
                        defaults?.set(terminal.id, forKey: Keys.last)
                        onFocusScreen(focusPane)
                        return
                    case .existing(let terminal):
                        unfold(terminal.cwd)
                        readOnlyPanes.removeValue(forKey: id)
                        readOnlyPollGen[id, default: 0] += 1
                        await refresh()
                        guard !stopped else { return }
                        focusPane = id
                        setLayout(TerminalPanes.show(layout, id, terminal.id))
                        syncPanes()
                        defaults?.set(terminal.id, forKey: Keys.last)
                        onFocusScreen(focusPane)
                        return
                    case .elsewhere(let app, let pid, let forkable):
                        // External app still holds or re-acquired the lock: revert to State A while preserving
                        // `unsupported` on older daemons where `/elsewhere` 404 stopped lock polling (`#6331`).
                        if let current = readOnlyPanes[id], current.summary.recordID == session.recordID {
                            readOnlyPanes[id]?.state = .locked(app: app, pid: pid, forkable: forkable, unsupported: current.state.isUnsupported)
                            syncPanes()
                        }
                        say("Still running in \(app ?? "another app")")
                        return
                    case .folderGone(let cwd, let alike, let near):
                        let was = first ?? (cwd, alike, near)
                        first = was
                        let again = cwd != was.cwd
                        let offers = was.alike + (was.near.map { [$0] } ?? [])
                        let answer = await ask(TerminalSheet(
                            title: "「\(name)」的文件夹已不存在",
                            body: "这段会话原来在 \(TerminalTree.tilde(was.cwd))，该文件夹可能已被移动、改名或删除。\(again ? "所选的 \(TerminalTree.tilde(cwd)) 也不存在。" : "")请选择一个文件夹，会话将在那里继续。",
                            confirm: "Resume", offers: offers
                        ), folder: again ? cwd : was.alike.first ?? "")
                        guard answer.ok, !answer.folder.isEmpty else { return }
                        body = body.continuing(in: answer.folder)
                    }
                }
            } catch {
                panes[id]?.record.setError(Self.reason(error))
            }
        }
    }

    // MARK: AS -> ChatGPT handoff (`#6312`, `#7228`, Mac-only)

    /// True only for local Mac, default-profile `codex` terminals with a valid session id and installed `codex://` app.
    func canHandOffToChatGPT(_ terminal: TerminalInfo) -> Bool {
        ChatGPTHandoff.isEligible(terminal: terminal, isRemote: client().isRemote, isAppInstalled: isCodexAppInstalled)
    }

    /// True only for local Mac, default-profile `codex` history sessions with a valid session id and installed `codex://` app,
    /// and not currently running under a keyed/non-default live terminal (`#7338`).
    func canHandOffToChatGPT(_ session: SessionSummary) -> Bool {
        guard ChatGPTHandoff.isEligible(session: session, isRemote: client().isRemote, isAppInstalled: isCodexAppInstalled) else {
            return false
        }
        if let sessionId = ChatGPTHandoff.normalizedSessionId(session.sessionId),
           let existing = terminals.first(where: {
               $0.harness == "codex" && $0.status != "exited" && ChatGPTHandoff.normalizedSessionId($0.agentSessionId) == sessionId
           }),
           !canHandOffToChatGPT(existing) {
            return false
        }
        return true
    }

    func isHandingOff(terminal: TerminalInfo) -> Bool {
        handingOff.contains(terminal.id) || isHandingOff(sessionId: terminal.agentSessionId)
    }

    func isHandingOff(sessionId: String?) -> Bool {
        guard let normalized = ChatGPTHandoff.normalizedSessionId(sessionId) else { return false }
        return handingOffSessions.contains(normalized)
    }

    /// Confirms per-session read-only conversion, re-verifies terminal identity/state after confirmation (`#7336`),
    /// closes the terminal preserving its record (`?wait=1` when running), prepares the Codex thread via
    /// `POST /sessions/codex/:id/handoff-chatgpt`, and opens it in ChatGPT (`codex://threads/<id>`).
    func handOffToChatGPT(_ terminal: TerminalInfo) {
        guard !stopped, canHandOffToChatGPT(terminal),
              let sessionId = ChatGPTHandoff.normalizedSessionId(terminal.agentSessionId),
              let url = ChatGPTHandoff.url(sessionId: sessionId) else { return }
        guard !handingOff.contains(terminal.id), !handingOffSessions.contains(sessionId) else { return }
        let c = client()
        guard !c.isRemote else { return }
        let terminalId = terminal.id
        let terminalName = terminal.name
        let profileId = terminal.profileId ?? "default"
        let activeTurn = ChatGPTHandoff.isActiveTurn(status: terminal.status)
        var wait = terminal.status != "exited"

        handingOff.insert(terminalId)
        handingOffSessions.insert(sessionId)
        Task {
            defer {
                handingOff.remove(terminalId)
                handingOffSessions.remove(sessionId)
            }
            guard !stopped else { return }
            let answer = await ask(TerminalSheet(
                title: "Hand off 「\(terminalName)」 to ChatGPT?",
                body: ChatGPTHandoff.confirmationBody(activeTurn: activeTurn),
                confirm: "Hand off"
            ))
            guard answer.ok, !stopped else {
                if !stopped { onFocusScreen(focusPane) }
                return
            }
            // Re-verify live terminal identity, profile, and active-turn state after user confirmation (#7336):
            // if the terminal rebound to another thread, changed profile, vanished, or escalated from idle -> active
            // while the confirmation sheet was open, abort cleanly before sending DELETE.
            if let live = terminals.first(where: { $0.id == terminalId }) {
                guard live.harness == "codex",
                      ChatGPTHandoff.normalizedSessionId(live.agentSessionId) == sessionId,
                      (live.profileId ?? "default") == profileId,
                      canHandOffToChatGPT(live) else {
                    say("Terminal session changed before handoff; please try again.")
                    return
                }
                if !activeTurn, ChatGPTHandoff.isActiveTurn(status: live.status) {
                    say("Session started an active turn before handoff; please confirm again.")
                    return
                }
                wait = live.status != "exited"
            } else if settled {
                say("Terminal is no longer open; you can retry handoff from session history.")
                return
            }
            do {
                try await c.closeTerminal(id: terminalId, deleteRecord: false, wait: wait, expectedSessionId: sessionId)
            } catch {
                guard !stopped else { return }
                say("Hand off failed: \(Self.reason(error))")
                return
            }
            guard !stopped else { return }
            let prepared: CodexHandoffResult
            do {
                prepared = try await c.prepareCodexChatGPTHandoff(sessionId: sessionId)
            } catch {
                guard !stopped else { return }
                await refresh()
                await refreshSessions()
                afterRemoval()
                guard !stopped else { return }
                say(ChatGPTHandoff.failureNotice(for: error, fallbackReason: Self.reason(error), afterClosingTerminal: true))
                return
            }
            guard !stopped else { return }
            await refresh()
            await refreshSessions()
            afterRemoval()
            guard !stopped else { return }
            if !openExternalURL(url) {
                say(ChatGPTHandoff.openFailureNotice(permissionChanged: prepared.permissionChanged))
            }
        }
    }

    /// Hands off a Codex history session (or read-only session) to ChatGPT. If a matching non-exited live terminal
    /// exists on this Mac, routes through the live-terminal path so it closes cleanly before converting (`#7228`, `#7336`).
    func handOffToChatGPT(_ session: SessionSummary) {
        guard !stopped, canHandOffToChatGPT(session),
              let sessionId = ChatGPTHandoff.normalizedSessionId(session.sessionId),
              let url = ChatGPTHandoff.url(sessionId: sessionId) else { return }
        if let existing = terminals.first(where: {
            $0.harness == "codex" && $0.status != "exited" && ChatGPTHandoff.normalizedSessionId($0.agentSessionId) == sessionId
        }) {
            guard canHandOffToChatGPT(existing) else { return }
            handOffToChatGPT(existing)
            return
        }
        guard !handingOffSessions.contains(sessionId) else { return }
        let c = client()
        guard !c.isRemote else { return }
        let title = session.title.isEmpty ? "(Untitled)" : session.title

        handingOffSessions.insert(sessionId)
        Task {
            defer { handingOffSessions.remove(sessionId) }
            guard !stopped else { return }
            let answer = await ask(TerminalSheet(
                title: "Hand off 「\(title)」 to ChatGPT?",
                body: ChatGPTHandoff.confirmationBody(activeTurn: false),
                confirm: "Hand off"
            ))
            guard answer.ok, !stopped else {
                if !stopped { onFocusScreen(focusPane) }
                return
            }
            if terminals.contains(where: {
                $0.harness == "codex" && $0.status != "exited" && ChatGPTHandoff.normalizedSessionId($0.agentSessionId) == sessionId
            }) {
                say("Session is now open in an active terminal; please hand off from the terminal.")
                return
            }
            let prepared: CodexHandoffResult
            do {
                prepared = try await c.prepareCodexChatGPTHandoff(sessionId: sessionId)
            } catch {
                guard !stopped else { return }
                say(ChatGPTHandoff.failureNotice(for: error, fallbackReason: Self.reason(error), afterClosingTerminal: false))
                return
            }
            guard !stopped else { return }
            await refreshSessions()
            guard !stopped else { return }
            if !openExternalURL(url) {
                say(ChatGPTHandoff.openFailureNotice(permissionChanged: prepared.permissionChanged))
            }
        }
    }

    // MARK: restarted on the new version

    /// The terminals the list's line counts, and `Restart All` asks for.
    var outdated: [TerminalInfo] { terminals.toRestart }

    /// Restart on New Version: the service says what it would do with these, the user confirms, and just those are
    /// restarted. All of it on the one client the terminals were listed by; a page left for another node meanwhile
    /// (`stopped`) sends nothing and says nothing.
    func restart(_ list: [TerminalInfo], all: Bool = false) {
        let ids = list.toRestart.map(\.id)
        guard !ids.isEmpty, !askingRestart, !stopped else { return }
        askingRestart = true
        let c = client()
        let title = all ? RestartWords.allWord(ids.count) : RestartWords.one
        Task {
            let plan: RestartPlan
            do {
                defer { askingRestart = false }
                plan = try await c.restartPlan(ids)
            } catch {
                return tell(title, RestartWords.refused(error, confirmed: false))
            }
            guard !stopped, sheet == nil else { return }
            guard !plan.ids.isEmpty else {
                await refresh()
                return tell(title, RestartWords.nothing(plan))
            }
            let answer = await ask(TerminalSheet(title: "\(title)?", body: RestartWords.question(plan), confirm: "Restart", long: true))
            guard !stopped else { return }
            onFocusScreen(focusPane)
            guard answer.ok else { return }
            let now = Set(plan.restarts.map(\.id))
            restarting.formUnion(now)
            defer { restarting.subtract(now) }
            do {
                let results = try await c.restartTerminals(plan.ids)
                await refresh()
                if let failed = RestartWords.failed(results) { tell("Not Restarted", failed) }
            } catch {
                await refresh()
                tell(title, RestartWords.refused(error, confirmed: true))
            }
        }
    }

    /// `Cancel` on one that waits to rest. Refused (409: it is being restarted already), its pane still follows it.
    func cancelRestart(_ terminal: TerminalInfo) {
        guard !stopped else { return }
        let c = client()
        Task {
            do { try await c.cancelRestart(terminal.id) } catch { tell(RestartWords.cancel, RestartWords.refused(error, confirmed: false)) }
            await refresh()
        }
    }

    /// Said in a box of its own, read at leisure; at the foot of the page while the box is taken by a question.
    private func tell(_ title: String, _ text: String) {
        guard !stopped else { return }
        guard sheet == nil else { return say(text) }
        Task {
            _ = await ask(TerminalSheet(title: title, body: text, confirm: "OK", told: true, long: true))
            if !stopped { onFocusScreen(focusPane) }
        }
    }

    // MARK: names, closing, deleting

    func startRename(_ id: String) {
        guard let terminal = terminal(id) else { return }
        renameText = terminal.name
        renaming = id
        renameFocus += 1
    }

    func finishRename(save: Bool) {
        guard let id = renaming else { return }
        renaming = nil
        let name = renameText
        onFocusScreen(focusPane)
        guard save, let terminal = terminal(id), name.trimmingCharacters(in: .whitespacesAndNewlines) != terminal.name else { return }
        let c = client()
        Task {
            do {
                try await c.renameTerminal(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name)
                await refresh()
            } catch {
                say(Self.reason(error))
            }
        }
    }

    /// The folder the terminal's agent works in now, opened in the code editor chosen in Settings › General
    /// (docs/terminal-v0.md §1 Mac "在编辑器中打开"): as it is on this Mac, over SSH on another node by the Host given for
    /// it in Settings › Nodes.
    func openInEditor(_ terminal: TerminalInfo) {
        let c = client()
        let editor = CodeEditor.load(.standard)
        let path = terminal.workdir.isEmpty ? terminal.cwd : terminal.workdir
        let host = c.nodeId.flatMap { UserDefaults.standard.string(forKey: EditorLink.sshHostKey(node: $0)) }
        guard let url = EditorLink.url(editor: editor, path: path, remote: c.isRemote, sshHost: host) else {
            return say(c.isRemote ? "要在 \(editor.short) 中打开另一个节点上的文件夹，请先在 设置 › Nodes 里填写这个节点的 SSH Host。" : "这个终端没有可以打开的文件夹。")
        }
        if !NSWorkspace.shared.open(url) { say("无法打开 \(editor.label)：这台 Mac 上似乎没有安装它。") }
    }

    /// Closing a terminal ends its program and takes it off the list; the agent's own record stays, so the session can
    /// be continued later. An ended one goes at once; a running one asks first.
    func close(_ terminal: TerminalInfo) {
        let c = client()
        Task {
            var record = false
            if terminal.running {
                // Only a record this terminal started can go with it; one it went on writing is the user's own session.
                let own = terminal.agentSessionId != nil && terminal.harness == "claude-code" && (terminal.resumedFrom == nil || terminal.forked)
                let answer = await ask(TerminalSheet(title: "关闭「\(terminal.name)」？",
                                                     body: "将结束 \(TerminalListText.agentName(terminal.harness)) 进程。会话记录保留，可稍后继续。",
                                                     confirm: "Close", destructive: true, check: own ? "同时删除会话记录（无法恢复）" : nil))
                guard answer.ok else { return onFocusScreen(focusPane) }
                record = answer.checked
            }
            do { try await c.closeTerminal(id: terminal.id, deleteRecord: record) } catch { say(Self.reason(error)) }
            await refresh()
            await refreshSessions()
            afterRemoval()
        }
    }

    /// Among several panes the one whose terminal went has closed; one pane alone shows the next terminal, or the panel.
    func afterRemoval() {
        guard !creating else { return }
        // A pane a batch Continue As is moving (review #3741): its new terminal takes it, nothing else meanwhile.
        if holding(TerminalPanes.pane(layout, focusPane)?.term) { return }
        if many || current != nil { return onFocusScreen(focusPane) }
        if let next = order.first(where: here) { select(next) } else { showCreate() }
    }

    /// Deletes the agent's own record of a session: it leaves the list and cannot be continued again.
    func delete(_ session: SessionSummary) {
        let c = client()
        Task {
            let answer = await ask(TerminalSheet(title: "删除会话「\(session.title.isEmpty ? "无标题" : TerminalListText.brief(session.title, columns: 60))」？",
                                                 body: "将删除 \(TerminalListText.agentName(session.harness)) 保存的会话记录，此操作无法撤销。", confirm: "Delete", destructive: true))
            guard answer.ok else { return }
            do {
                try await c.deleteSession(harness: session.harness, id: session.sessionId)
                await refreshSessions()
            } catch {
                say(Self.reason(error))
            }
        }
    }

    // MARK: several sessions

    /// The sessions picked that the list still has.
    var pickedSessions: [SessionSummary] { sessions.filter { picked.contains($0.recordID) } }

    /// A folder's own sessions as the list has them now (what a filter hides is not among them).
    func ownSessions(in cwd: String) -> [SessionSummary] {
        TerminalTree.flatten(TerminalTree.filtered(tree, by: filter)).first { $0.folder.cwd == cwd }?.folder.sessions ?? []
    }

    /// A running terminal's id among `picked` (a session's is its record's id).
    static func pickID(_ terminal: TerminalInfo) -> String { "terminal:\(terminal.id)" }

    /// The terminals picked that the list still has.
    var pickedTerminals: [TerminalInfo] { terminals.filter { picked.contains(Self.pickID($0)) } }

    /// `Select` on a terminal's row: the list's rows are picked from, this one first (user #491, #494: several
    /// terminals continued as another profile at once).
    func startSelecting(_ terminal: TerminalInfo) {
        selecting = true
        picked = [Self.pickID(terminal)]
        pickAnchor = Self.pickID(terminal)
    }

    /// A terminal's row clicked while picking: in or out; with ⇧, every terminal row from the one clicked before to it.
    func pick(_ terminal: TerminalInfo, range: Bool = false) {
        let order = rows.compactMap { row -> String? in if case .terminal(let t, _, _, _) = row { Self.pickID(t) } else { nil } }
        picked = SessionPick.clicked(Self.pickID(terminal), picked: picked, anchor: pickAnchor, order: order, range: range)
        pickAnchor = Self.pickID(terminal)
    }

    /// What `Continue As` can be given for the terminals picked: their agent's profiles, when they are all of one agent
    /// that has several and each has a session; nil otherwise.
    var pickedContinuable: (harness: String, terminals: [TerminalInfo], profiles: [AgentProfile])? {
        let list = pickedTerminals
        guard let harness = list.first?.harness, list.allSatisfy({ $0.harness == harness && $0.agentSessionId != nil }),
              ["claude-code", "codex", "agy"].contains(harness), let choices = profiles[harness], choices.several else { return nil }
        return (harness, list, choices.profiles)
    }

    /// `Continue As` for several terminals at once: asked once, then each goes on under `profile` in turn, in the pane
    /// it was shown in. One already under that profile is left as it is.
    func continueAs(_ list: [TerminalInfo], profile: AgentProfile) {
        let targets = list.filter { $0.agentSessionId != nil && ($0.profileId ?? "default") != profile.id }
        guard !targets.isEmpty, opening == nil else { return }
        if targets.count == 1 { endSelecting(); return continueAs(targets[0], profile: profile) }
        let c = client()
        Task {
            let answer = await ask(TerminalSheet(title: "以 \(profile.name) 继续 \(targets.count) 个终端？", body: "每个终端都会传递旧上下文，包括原会话里的消息、代码、路径和工具输出。会话记录移到目标 Profile 并换新的会话 ID，工作文件不动。这些终端的当前进程将结束，正在执行的操作会中断。", confirm: "Continue"))
            guard answer.ok, opening == nil else { return }
            endSelecting()
            var failed: [String] = []
            for terminal in targets {
                guard let session = terminal.agentSessionId else { continue }
                opening = session
                do {
                    let request = ResumeTerminalRequest(harness: terminal.harness, cwd: terminal.cwd, agentSessionId: session,
                        title: terminal.name, mode: terminal.resumeMode, cols: gridHere?.cols, rows: gridHere?.rows,
                        profile: profile.id, switchFrom: terminal.id, allowContextTransfer: true)
                    switch try await c.resumeTerminal(request) {
                    case .started(let next), .existing(let next):
                        if let pane = TerminalPanes.paneShowing(layout, terminal.id) { setLayout(TerminalPanes.show(layout, pane.id, next.id)) }
                    case .elsewhere: failed.append("\(terminal.name)：正在其他程序中运行")
                    case .folderGone: failed.append("\(terminal.name)：文件夹已不存在")
                    }
                } catch { failed.append("\(terminal.name)：\(Self.reason(error))") }
                opening = nil
            }
            await refresh()
            if !failed.isEmpty { say("有 \(failed.count) 个没有切换：" + failed.joined(separator: "；")) }
        }
    }

    /// `Select`: the list's session rows are picked from, this one first.
    func startSelecting(_ session: SessionSummary) {
        selecting = true
        picked = [session.recordID]
        pickAnchor = session.recordID
    }

    func endSelecting() {
        selecting = false
        picked = []
        pickAnchor = nil
    }

    /// A session's row clicked while picking: in or out; with ⇧, every session row from the one clicked before to it.
    func pick(_ session: SessionSummary, range: Bool = false) {
        let order = rows.compactMap { row -> String? in if case .session(let s, _, _) = row { s.recordID } else { nil } }
        picked = SessionPick.clicked(session.recordID, picked: picked, anchor: pickAnchor, order: order, range: range)
        pickAnchor = session.recordID
    }

    /// A folder is shown in the list with everything under it (`show`), hidden with everything under it (`hide`), or
    /// nothing is said of it any more (`forget`); the list is read again.
    func sessionFolder(_ action: String, _ folder: String) {
        let c = client()
        Task {
            do {
                folders = try await c.sessionFolder(action, folder)
                await refreshSessions()
            } catch { say((error as? DaemonError)?.reason ?? error.localizedDescription) }
        }
    }

    /// The folder on this Mac's list of trusted folders: agents started in it, or below it, no longer ask whether to
    /// trust it. The service refuses the home folder and `/`, and says so.
    func trustFolder(_ folder: String) {
        let c = client()
        Task {
            do { try await c.trustFolder(folder) } catch { say((error as? DaemonError)?.reason ?? error.localizedDescription) }
        }
    }

    func deletePicked() { delete(pickedSessions) }
    func deleteAll(in cwd: String) { delete(ownSessions(in: cwd)) }

    /// Deletes the agents' own records of these sessions after one question; one in use is left, and said so.
    func delete(_ list: [SessionSummary]) {
        guard let first = list.first else { return }
        let c = client()
        Task {
            // One alone is asked about as one is from its own row.
            let one = TerminalSheet(title: "删除会话「\(first.title.isEmpty ? "无标题" : TerminalListText.brief(first.title, columns: 60))」？",
                                    body: "将删除 \(TerminalListText.agentName(first.harness)) 保存的会话记录，此操作无法撤销。", confirm: "Delete", destructive: true)
            let several = TerminalSheet(title: SessionDeleteWords.title(list.count), body: SessionDeleteWords.body(titles: list.map(\.title)), confirm: "Delete", destructive: true)
            let answer = await ask(list.count == 1 ? one : several)
            guard answer.ok else { return }
            do {
                let removal = try await c.deleteSessions(list)
                endSelecting()
                await refreshSessions()
                // One that went says nothing, as from its own row; one that stayed says why.
                if list.count == 1 { if let error = removal.results.first(where: { $0.outcome != "deleted" })?.error { say(error) } }
                else if let said = SessionDeleteWords.said(removal) { say(said) }
            } catch {
                say(Self.reason(error))
            }
        }
    }

    // MARK: keys

    /// A key of the page's, done; false when it is not for now (nothing to deny, no terminal to close).
    func perform(_ key: TerminalsPageKey) -> Bool {
        switch key {
        case .newTerminal: showCreate()
        case .closeTerminal:
            guard let current else { return true }
            close(current)
        case .toggleList: toggleList()
        case .search: focusSearch()
        case .split(let side): split(side)
        case .zoom: toggleZoom()
        case .toggleView: toggleSimple()
        case .neighbor(let dx, let dy): focusNeighbor(dx: dx, dy: dy)
        case .select(let number):
            guard order.indices.contains(number - 1) else { return true }
            select(order[number - 1])
        case .start: start()
        case .cancelCreate: cancelCreate()
        case .item: return false
        }
        return true
    }
}
