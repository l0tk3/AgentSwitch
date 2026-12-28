import AgentSwitchKit
import SwiftUI
import UIKit

/// One coding session, read only (control-v0 §3; terminal-v0 §1 second round; simple-view-v0 §0; `#6312` live
/// externally-occupied read-only view): its record, oldest first — what you wrote on the right under its time, the
/// agent's answers laid out as Markdown, each run of work on one line that opens into its steps, with what it changed
/// beside it. When held by an external app (`elsewhereState != nil`), polls `/record` (ETag 304) and `/elsewhere` while
/// visible on screen, showing a restrained bottom action bar (`Running in <app> · Read-only` / `Available to take over`
/// + `Take Over` / `Fork`) and automatically switching into the live writable terminal when `openTerminalId` appears.
struct SessionTranscriptView: View {
    let session: SessionSummary
    /// The Mac this session was opened from (`nil` in Settings › Coding Sessions or demo).
    var call: MacCall? = nil
    /// Non-nil when opened from a `409 elsewhere` resume conflict (`#6312`).
    var initialElsewhere: SessionElsewhereState? = nil
    /// Permission mode resolved before entering live read-only view (e.g. after Bypass prompt).
    var resolvedMode: String? = nil
    /// Opening it in a terminal is under way (the legacy normal-transcript Resume button).
    var resuming = false
    var resume: (() -> Void)?
    /// Seamlessly replaces this read-only route with a live writable `TerminalPage` (`Take Over`, `Fork`, or State C).
    var onSwitchToTerminal: ((TerminalInfo) -> Void)? = nil

    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.paletteSignature) private var paletteSignature
    /// `Show in Files`: the session's folder over this page.
    @State private var showingFiles = false
    @State private var record = SessionRecordModel()
    @State private var subagentsModel = SessionSubagentsModel()
    @State private var viewingSubagent: SubagentPresentation?
    @State private var changes: Changes?
    /// Current externally-occupied read-only live state (`nil` = regular historical transcript).
    @State private var elsewhereState: SessionElsewhereState?
    @State private var onScreen = false
    @State private var actionBusy = false
    @State private var actionError: String?
    @State private var isSwitched = false
    @State private var pollGeneration = 0

    init(session: SessionSummary, call: MacCall? = nil, initialElsewhere: SessionElsewhereState? = nil,
         resolvedMode: String? = nil, resuming: Bool = false, resume: (() -> Void)? = nil,
         onSwitchToTerminal: ((TerminalInfo) -> Void)? = nil) {
        self.session = session
        self.call = call
        self.initialElsewhere = initialElsewhere
        self.resolvedMode = resolvedMode
        self.resuming = resuming
        self.resume = resume
        self.onSwitchToTerminal = onSwitchToTerminal
        _elsewhereState = State(initialValue: initialElsewhere)
    }

    private struct Changes: Identifiable {
        let id = UUID()
        let work: String
    }

    /// The reader is at the record's end: `↓ Latest` is away (as on a terminal's record).
    @State private var atEnd = true

    private var shown: SessionSummary { record.session ?? session }
    private var hasChanges: Bool { session.harness == "claude-code" || session.harness == "codex" }
    private var isLiveReadOnly: Bool { elsewhereState != nil }
    private var isLivePollingActive: Bool { onScreen && scenePhase == .active && elsewhereState != nil && !isSwitched }
    private var shouldPollElsewhere: Bool {
        guard isLivePollingActive else { return false }
        if case .locked(_, _, let unsupported) = elsewhereState, unsupported { return false }
        return true
    }

    private static let liveRecordPoll: Duration = .seconds(2)
    private static let liveElsewherePoll: Duration = .milliseconds(2500)

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.l) {
                    header(shown)
                    if let error = record.error { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
                    if record.loaded {
                        if record.items.isEmpty && record.error == nil {
                            Text("无记录。会话可能已被删除。").font(.footnote).foregroundStyle(.tertiary)
                        }
                        if record.more {
                            Button { Task { await record.earlier(activeAPI) } } label: {
                                HStack(spacing: 6) {
                                    if record.loadingEarlier { BrailleSpinner(color: .secondary) }
                                    Text("Earlier").mono(13, weight: .medium)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain).foregroundStyle(Theme.signal)
                            .disabled(record.loadingEarlier)
                        }
                        ForEach(record.items) { item in
                            RecordItemRow(
                                item: item,
                                changes: hasChanges ? { changes = Changes(work: item.id) } : nil,
                                pictures: RecordPictureSource(harness: session.harness, session: session.sessionId),
                                subagents: subagentsModel.subagents,
                                onOpenSubagent: { subId, scope in viewingSubagent = SubagentPresentation(id: subId, scope: scope) }
                            )
                        }
                    } else if record.error == nil {
                        BrailleSpinner(color: .secondary).frame(maxWidth: .infinity).padding(.top, Theme.Space.xl)
                    }
                    Color.clear.frame(height: 1).id(Self.end)
                        .onAppear { atEnd = true }
                        .onDisappear { atEnd = false }
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.m)
            }
            // The latest is what matters: opened at the end, and following it as it grows. (Not
            // defaultScrollAnchor(.bottom), which also pushes a short record down to the bottom of the screen.)
            .onChange(of: record.items.last) { scroller.scrollTo(Self.end, anchor: .bottom) }
            .overlay(alignment: .bottom) {
                if !atEnd && record.loaded && !record.items.isEmpty {
                    LatestButton(unseen: false) { withAnimation(.snappy(duration: 0.2)) { scroller.scrollTo(Self.end, anchor: .bottom) } }
                }
            }
        }
        .background(Theme.base)
        .safeAreaInset(edge: .bottom) {
            if let state = elsewhereState {
                SessionElsewhereBar(
                    state: state,
                    busy: actionBusy,
                    error: actionError,
                    pulsing: isLivePollingActive && !reduceMotion && !Self.isDemo,
                    colorScheme: colorScheme,
                    paletteSignature: paletteSignature,
                    onTakeOver: { Task { await takeOver() } },
                    onFork: { Task { await forkSession() } }
                )
            } else if let resume, TerminalsTab.resumable.contains(session.harness) {
                Button(action: resume) {
                    if resuming { BrailleSpinner(color: Theme.base) } else { ButtonWord("Resume") }
                }
                    .buttonStyle(SquareButtonStyle(prominent: true))
                    .disabled(resuming)
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, Theme.Space.s)
                    .background(Theme.base)
            }
        }
        .navigationTitle(MessageDisplay.readable(shown.displayTitle))
        .navigationBarTitleDisplayMode(.inline)
        // The session's folder over this page, `Done` back (docs/files-v0.md §12.4.1); gone, its nearest level still
        // there.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Show in Files", systemImage: "folder") { showingFiles = true }
                } label: { LookGlyph.more }
                .accessibilityLabel("More")
                .tint(look.isClassic ? Theme.signal : Theme.ink)
                .disabled(shown.cwd.isEmpty)
            }
        }
        .sheet(isPresented: $showingFiles) { MacFilesOverSheet(start: shown.cwd).followsLook() }
        #if DEBUG
        // `transcriptfiles`: ⋯ › Show in Files, as a tap would open it.
        .task { if UserDefaults.standard.string(forKey: "uiDemoScreen") == "transcriptfiles" { try? await Task.sleep(for: .milliseconds(800)); showingFiles = true } }
        #endif
        .sheet(item: $changes) { ChangesSheet(harness: session.harness, session: session.sessionId, work: $0.work) }
        .background {
            Color.clear.sheet(item: $viewingSubagent) { presentation in
                SubagentSheet(
                    harness: session.harness,
                    sessionId: session.sessionId,
                    initialSubagentId: presentation.subagentId,
                    scope: presentation.scope,
                    subagentsModel: subagentsModel
                )
                .followsLook()
            }
        }
        .refreshable {
            await load()
            if elsewhereState != nil { await pollElsewhereOnce(generation: pollGeneration) }
        }
        .onAppear {
            onScreen = true
            pollGeneration += 1
        }
        .onDisappear {
            onScreen = false
            pollGeneration += 1
        }
        .onChange(of: session.id) {
            pollGeneration += 1
            elsewhereState = initialElsewhere
            actionError = nil
            isSwitched = false
        }
        .onChange(of: initialElsewhere) { _, next in
            if let next, elsewhereState == nil { elsewhereState = next }
        }
        // Record + subagents polling: 2s ETag/304 while live read-only & visible; 10s when active normal transcript;
        // cancelled immediately when off-screen or backgrounded.
        .task(id: recordPollKey) {
            await load()
            // If opened directly onto an active session from TerminalsTab, check `/elsewhere` once so externally-occupied
            // sessions enter Read-Only Live View automatically (#6312).
            if elsewhereState == nil, onScreen, scenePhase == .active, session.active, onSwitchToTerminal != nil, !Self.isDemo {
                await detectInitialElsewhere(generation: pollGeneration)
            }
            guard onScreen, scenePhase == .active, !isSwitched else { return }
            while !Task.isCancelled {
                let live = elsewhereState != nil
                guard live || shown.active else { break }
                try? await Task.sleep(for: live ? Self.liveRecordPoll : SessionsView.activePoll)
                guard !Task.isCancelled, onScreen, scenePhase == .active, !isSwitched else { break }
                await load()
            }
        }
        // External lock/ownership polling every ~2.5s strictly while live read-only & visible on screen (#6312).
        // Stops automatically if an older daemon returns 404 (`unsupported == true`).
        .task(id: elsewherePollKey) {
            guard shouldPollElsewhere, !Self.isDemo else { return }
            let gen = pollGeneration
            while !Task.isCancelled, shouldPollElsewhere, gen == pollGeneration {
                await pollElsewhereOnce(generation: gen)
                guard !Task.isCancelled, shouldPollElsewhere, gen == pollGeneration else { break }
                try? await Task.sleep(for: Self.liveElsewherePoll)
            }
        }
    }

    private static let end = "end"

    private static var isDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "uiDemo")
        #else
        false
        #endif
    }

    private var activeCall: MacCall? {
        if let call { return call.isNow ? call : nil }
        return model.macCall
    }

    private var activeAPI: AgentSwitchAPI? {
        if let call { return call.isNow ? call.api : nil }
        return model.api
    }

    private var endpointKey: String {
        model.connection.endpoint.map { "\($0.host):\($0.port)" } ?? ""
    }

    private var recordPollKey: String {
        "\(session.id)|\(onScreen ? 1 : 0)|\(scenePhase == .active ? 1 : 0)|\(isLiveReadOnly ? 1 : 0)|\(endpointKey)"
    }

    private var elsewherePollKey: String {
        "\(session.id)|\(shouldPollElsewhere ? 1 : 0)|\(endpointKey)"
    }

    private func header(_ s: SessionSummary) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(MessageDisplay.readable(s.displayTitle)).font(.title3.weight(.semibold)).textSelection(.enabled)
            HStack(spacing: 6) {
                if s.active && !isLiveReadOnly {
                    BrailleSpinner()
                    Text("Busy").foregroundStyle(Theme.busy).fontWeight(.medium)
                    Text("·").foregroundStyle(.tertiary)
                }
                Text(meta(s)).foregroundStyle(.secondary).lineLimit(1)
            }
            .mono(12)
            if !s.cwd.isEmpty {
                Text(PathDisplay.short(s.cwd))
                    .mono(12).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func meta(_ s: SessionSummary) -> String {
        [s.harnessName, s.model.map(ModelName.display), s.branch, s.updated.relative].compactMap { $0 }.joined(separator: " · ")
    }

    private func load() async {
        record.follow(harness: session.harness, session: session.sessionId)
        subagentsModel.follow(harness: session.harness, session: session.sessionId)
        await record.refresh(activeAPI)
        await subagentsModel.refresh(activeAPI)
    }

    private func detectInitialElsewhere(generation gen: Int) async {
        guard let targetCall = activeCall else { return }
        guard let result = await targetCall.ask({ try await $0.sessionElsewhere(harness: session.harness, id: session.sessionId) }) else { return }
        guard !Task.isCancelled, gen == pollGeneration, targetCall.isNow, elsewhereState == nil else { return }
        guard case .success(let status?) = result else { return }
        if let tid = status.openTerminalId, !tid.isEmpty {
            elsewhereState = .openedInApp(terminalId: tid)
            await switchToExistingTerminal(tid, on: targetCall, generation: gen)
        } else if let place = status.elsewhere {
            elsewhereState = .locked(app: place.app, forkable: status.forkable, unsupported: false)
        }
    }

    private func pollElsewhereOnce(generation gen: Int) async {
        guard let targetCall = activeCall else { return }
        guard let result = await targetCall.ask({ try await $0.sessionElsewhere(harness: session.harness, id: session.sessionId) }) else { return }
        guard !Task.isCancelled, gen == pollGeneration, targetCall.isNow, !isSwitched else { return }
        guard case .success(let status) = result else { return }
        let base = elsewhereState ?? .fromConflict(app: nil, forkable: nil, harness: session.harness)
        let next = base.applying(status, harness: session.harness)
        elsewhereState = next
        if case .openedInApp(let terminalId) = next {
            await switchToExistingTerminal(terminalId, on: targetCall, generation: gen)
        }
    }

    private func switchToExistingTerminal(_ terminalId: String, on targetCall: MacCall, generation gen: Int) async {
        guard !isSwitched else { return }
        await model.refreshTerminals()
        guard !Task.isCancelled, gen == pollGeneration, targetCall.isNow, !isSwitched else { return }
        if let found = model.terminals.terminals.first(where: { $0.id == terminalId }) {
            isSwitched = true
            onSwitchToTerminal?(found)
            return
        }
        if case .success(let fetched)? = await targetCall.ask({ try await $0.terminal(terminalId) }),
           !Task.isCancelled, gen == pollGeneration, targetCall.isNow, !isSwitched {
            isSwitched = true
            onSwitchToTerminal?(fetched)
        }
    }

    private func takeOver() async {
        await runResumeAction(fork: false)
    }

    private func forkSession() async {
        await runResumeAction(fork: true)
    }

    private func runResumeAction(fork: Bool) async {
        guard !actionBusy, !isSwitched else { return }
        guard let targetCall = activeCall else { return }
        let gen = pollGeneration
        actionBusy = true
        actionError = nil
        defer { actionBusy = false }
        let req = ResumeTerminalRequest(
            harness: session.harness,
            cwd: session.cwd,
            agentSessionId: session.sessionId,
            title: session.title.isEmpty ? nil : session.title,
            mode: resolvedMode ?? session.mode,
            fork: fork ? true : nil,
            profile: session.profile
        )
        let op = ResumeOperation(call: targetCall, request: req)
        guard let answer = await op.run() else { return }
        guard !Task.isCancelled, gen == pollGeneration, targetCall.isNow, !isSwitched else { return }
        switch answer {
        case .success(.started(let t)), .success(.existing(let t)):
            isSwitched = true
            onSwitchToTerminal?(t)
        case .success(.elsewhere(let app, _, let forkable)):
            // External app re-acquired the lock during Take Over: smoothly revert to State A with reported app.
            elsewhereState = .fromConflict(app: app, forkable: forkable, harness: session.harness)
        case .success(.folderGone(let cwd, _, _)):
            actionError = "Folder not found: \(PathDisplay.short(cwd))"
        case .failure(let error):
            actionError = error.localizedDescription
        }
    }
}

/// Restrained bottom action bar replacing the composer in externally-occupied Read-Only Live View (`#6312`).
private struct SessionElsewhereBar: View {
    let state: SessionElsewhereState
    let busy: Bool
    let error: String?
    let pulsing: Bool
    let colorScheme: ColorScheme
    let paletteSignature: String
    let onTakeOver: () -> Void
    let onFork: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let _ = (colorScheme, paletteSignature)
        let classic = look.isClassic
        VStack(alignment: .leading, spacing: 6) {
            if let error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            HStack(spacing: 10) {
                indicator
                statusText
                Spacer(minLength: 8)
                actions
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background {
                if classic {
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Theme.panel)
                } else {
                    Rectangle().fill(Theme.panel)
                }
            }
            .overlay {
                if classic {
                    RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).strokeBorder(Theme.line, lineWidth: 0.5)
                } else {
                    Rectangle().strokeBorder(Theme.line, lineWidth: 1)
                }
            }
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, 10)
        .padding(.bottom, Theme.Space.s)
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [Theme.base.opacity(0), Theme.base], startPoint: .top, endPoint: .bottom)
                    .frame(height: 10)
                Theme.base
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }

    @ViewBuilder private var indicator: some View {
        let side: CGFloat = look.isClassic ? 7 : 6
        switch state {
        case .locked:
            LiveDotView(color: UIColor(Theme.busy), circular: look.isClassic, pulsing: pulsing)
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        case .available, .openedInApp:
            LiveDotView(color: UIColor(Theme.done), circular: look.isClassic, pulsing: false)
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var statusText: some View {
        let label: String = switch state {
        case .locked: "Running in \(state.displayApp) · Read-only"
        case .available: "Available to take over"
        case .openedInApp: "Opening in AgentSwitch…"
        }
        Group {
            if look.isClassic {
                Text(label).font(.system(size: 13.5, weight: .medium))
            } else {
                Text(label).mono(12, weight: .medium)
            }
        }
        .foregroundStyle(Theme.ink)
        .lineLimit(2)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var actions: some View {
        switch state {
        case .locked(_, let forkable, let unsupported):
            HStack(spacing: 8) {
                if unsupported {
                    secondaryButton("Try Take Over", action: onTakeOver)
                }
                if forkable {
                    secondaryButton("Fork", action: onFork)
                }
            }
        case .available(let forkable):
            HStack(spacing: 8) {
                if forkable {
                    secondaryButton("Fork", action: onFork)
                }
                primaryButton("Take Over", action: onTakeOver)
            }
        case .openedInApp:
            EmptyView()
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if look.isClassic {
                Text(busy ? "…" : title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.signal, in: Capsule())
            } else {
                Text(busy ? "[…]" : "[\(title)]")
                    .mono(12, weight: .semibold)
                    .foregroundStyle(Theme.base)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Theme.ink)
            }
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if look.isClassic {
                Text(busy ? "…" : title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.raised, in: Capsule())
            } else {
                Text(busy ? "[…]" : "[\(title)]")
                    .mono(12, weight: .medium)
                    .foregroundStyle(Theme.secondaryInk)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .overlay { Rectangle().strokeBorder(Theme.line, lineWidth: 1) }
            }
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// GPU-only pulsing dot backed by `CABasicAnimation` on `CALayer` (zero SwiftUI 120Hz animation loops, `#6312`).
private struct LiveDotView: UIViewRepresentable {
    let color: UIColor
    let circular: Bool
    let pulsing: Bool

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let dot = CALayer()
        dot.name = "dot"
        view.layer.addSublayer(dot)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let dot = uiView.layer.sublayers?.first(where: { $0.name == "dot" }) else { return }
        let side: CGFloat = circular ? 7 : 6
        dot.frame = CGRect(x: 0, y: 0, width: side, height: side)
        dot.cornerRadius = circular ? side / 2 : 0
        dot.backgroundColor = color.resolvedColor(with: uiView.traitCollection).cgColor
        if pulsing {
            if dot.animation(forKey: "pulse") == nil {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1.0
                anim.toValue = 0.35
                anim.duration = 1.35
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                dot.add(anim, forKey: "pulse")
            }
        } else {
            dot.removeAnimation(forKey: "pulse")
            dot.opacity = 1.0
        }
    }
}
