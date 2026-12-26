import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Settings › Agents (docs/agents-v0.md §8, docs/profiles-v0.md): the six agents on one page; one agent's profiles, add-ons,
/// versions and options; one profile's sign-in and the rest of it. The node is picked once, on the first two, and goes along.
struct AgentsSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.interfaceLook) private var look
    @Environment(\.onScreen) private var onScreen
    private var state: AgentSettingsState { navigation.agents }

    /// What the profiles are read again for: another node, another page, the window seen again, the service up.
    private struct Moment: Hashable { let node: String?, place: AgentPlace, onScreen: Bool, ready: Bool }

    var body: some View {
        Group {
            switch state.place {
            case .list: AgentsListPage(state: state)
            case .agent(let id): AgentPage(state: state, agent: .named(id))
            case .addons(let id): AddonsView(agent: .named(id))
            case .profile(let agent, let id):
                if let profile = state.profile(agent, id), let list = state.profiles[agent] {
                    ProfilePage(state: state, agent: .named(agent), list: list, profile: profile)
                } else if let problem = state.profilesProblem {
                    EmptyPage(title: "Profile: Unavailable", symbol: "exclamationmark.triangle", message: SettingsSaid(problem).text) {
                        Button("Retry") { Task { await state.loadProfiles(model.client(on: state.node)) } }
                    }
                } else if look.isClassic {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    BrailleSpinner().foregroundStyle(Look.ink2).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // Each page begins at its top, with nothing left typed from another.
        .id(state.place)
        .environment(\.profileNodeID, state.node)
        .environment(\.agentsAct, AgentsAct(local: state.node == nil) { state.act($0, model) })
        .toolbar {
            if look.isClassic, let back = state.backTitle {
                ToolbarItem(placement: .navigation) {
                    Button { state.back() } label: { Label(back, systemImage: "chevron.left").labelStyle(.titleAndIcon) }.help("Back to \(back)")
                }
            }
            if look.isClassic, state.showsNode {
                ToolbarItem(placement: .primaryAction) { AgentsNodePicker(state: state) }
            }
            if look.isClassic, state.place == .list {
                ToolbarItem(placement: .primaryAction) { AgentsCheckButton(state: state) }
            }
        }
        .task { await model.nodes.refresh(model) }
        .task(id: state.node) { await state.follow(model) }
        .task(id: Moment(node: state.node, place: state.place, onScreen: onScreen, ready: model.daemonReady)) {
            // A service not up yet is not a profile's problem; it is read as it comes up.
            if onScreen, model.daemonReady || state.node != nil { await state.loadProfiles(model.client(on: state.node)) }
        }
        .task {
            model.refreshAgents()
            if state.node == nil { model.checkAgentUpdates() }
        }
    }
}

extension AgentSettingsState {
    /// The node is picked on the first page and on an agent's; further in it is the one picked.
    var showsNode: Bool {
        switch place {
        case .list, .agent: true
        case .profile, .addons: false
        }
    }
}

/// `Check Now`: the vendors asked for their newest versions.
struct AgentsCheckButton: View {
    @Environment(AppModel.self) private var model
    let state: AgentSettingsState

    var body: some View {
        let board = state.board(model)
        Button(board.checking ? "Checking…" : "Check Now") {
            state.act(AgentsAction(.check), model)
            Task { await state.loadProfiles(model.client(on: state.node)) }
        }
        .disabled(board.checking)
        .help(AgentText.checked(board.releases, checking: board.checking))
    }
}

/// The first page: a row for each agent, and where AgentSwitch keeps the versions of its own.
struct AgentsListPage: View {
    @Environment(AppModel.self) private var model
    let state: AgentSettingsState
    @State private var confirmRestart = false

    private var signedIn: [String: Bool] {
        guard state.node == nil else { return [:] }
        return Dictionary(uniqueKeysWithValues: model.harnesses.filter { $0.state != .missing }.map { ($0.harness.agent.rawValue, $0.state == .ready) })
    }

    var body: some View {
        let board = state.board(model)
        let problems = [state.boardProblem, state.profilesProblem, AgentText.failed(board.releases)].compactMap { $0 }
        Form {
            if board.needsRestart || !problems.isEmpty {
                Section {
                    if board.needsRestart { RestartRow(detail: "AgentSwitch uses the versions you chose after its service restarts") { confirmRestart = true } }
                    ForEach(problems, id: \.self) { SettingsProblem($0) }
                }
            }
            Section {
                ForEach(AgentOverview.rows(ProfileAgent.shown.map { ($0.id, $0.title) }, board: board, profiles: state.profiles, signedIn: signedIn)) { row in
                    AgentOverviewRow(row: row, board: board, open: { state.go(.agent(row.id)) }, update: { state.act($0, model) })
                }
            }
            Section {
                SettingsActionRow("Beta & Pinned", board.store.isEmpty ? nil : board.short(board.store)) {
                    Text(AgentText.size(storeBytes(board))).mono(12).foregroundStyle(.secondary)
                    // Another node's folder is not on this Mac to be shown; with nothing stored there is none (agents-v0 §6).
                    if state.node == nil {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: board.store)]) }
                            .disabled(storeBytes(board) == 0 && !board.storeExists)
                    }
                }
                ForEach(board.pathNotes, id: \.self) { note in
                    AgentPathNoteRow(note: note)
                }
            } header: {
                SectionLabel("Store")
            }
        }
        .settingsForm()
        .restartService(isPresented: $confirmRestart)
    }

    /// What the store holds: the betas and the pinned versions.
    private func storeBytes(_ board: AgentsBoard) -> Int64 {
        board.agents.flatMap(\.installs).filter { $0.source == .beta || $0.source == .pinned }.reduce(0) { $0 + ($1.bytes ?? 0) }
    }
}

/// Warning row for an off-PATH agent bin directory (#5635): separates the `export PATH=...` snippet into a
/// monospaced, text-selectable code bar with a one-click Copy button; falls back to plain text when unparsed.
struct AgentPathNoteRow: View {
    let note: String
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        let parts = AgentText.pathNoteParts(note)
        if let command = parts.command {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusDot(level: .warning)
                    Text(parts.message).settingsDetail().fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        commandLine(command)
                        HorizontalPassthroughScroll(showsIndicators: false) {
                            commandLine(command)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(copied ? "Copied" : "Copy") { copy(command) }
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityIdentifier("agent-path-note-copy")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .grounded(Look.code, radius: Look.controlRadius)
                .framed(Look.line, radius: Look.controlRadius)
            }
            .onDisappear { resetTask?.cancel() }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                StatusDot(level: .warning)
                Text(note).settingsDetail().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func commandLine(_ command: String) -> some View {
        Text(command)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(Look.ink)
            .textSelection(.enabled)
            .fixedSize()
    }

    private func copy(_ command: String) {
        Clipboard.copy(command)
        copied = true
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

/// `■ Codex` over `0.160.1 · 2 Profiles`; at its end how it signs in, or the update there is.
private struct AgentOverviewRow: View {
    let row: AgentOverview
    let board: AgentsBoard
    let open: () -> Void
    let update: (AgentsAction) -> Void
    @Environment(\.interfaceLook) private var look

    /// What is being done with it, and whether that stopped.
    private var job: (says: String, failed: Bool)? {
        if let job = AgentCLI(rawValue: row.id).flatMap(board.job) {
            return (job.failed ? "Failed" : AgentText.status(phase: job.phase, detail: job.detail, fraction: job.fraction), job.failed)
        }
        return board.extraJobs?[row.id].map {
            ($0.failed ? "Failed" : AgentText.status(phase: $0.phase, detail: $0.detail, fraction: $0.fraction), $0.failed)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            // The row opens the agent; its update is a button of its own beside it, not one inside another.
            Button(action: open) {
                HStack(spacing: 10) {
                    StatusDot(level: row.level)
                    SettingsTwoLines(row.title, row.detail)
                    Spacer(minLength: 12)
                    if let job {
                        Text(job.says).mono(12).foregroundStyle(job.failed ? Color.failed : Color.secondary)
                            .lineLimit(1).truncationMode(.tail)
                        if !job.failed {
                            if look.isClassic { ProgressView().controlSize(.small) }
                            else { BrailleSpinner().foregroundStyle(Look.ink2) }
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if job == nil, let offered = row.update {
                Button("Update → \(offered.version)") { update(offered.action) }.controlSize(.small)
            }
            Button(action: open) { SettingsChevron().frame(width: 14, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityHidden(true)
        }
        .padding(.vertical, 2)
    }
}

/// A choice of version the service does not run yet, and the way to make it so.
struct RestartRow: View {
    let detail: String
    let restart: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            StatusDot(level: .warning)
            SettingsTwoLines("Applies After Restart", detail)
            Spacer(minLength: 12)
            Button("Restart Service…", action: restart).controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

extension View {
    func restartService(isPresented: Binding<Bool>) -> some View { modifier(RestartServiceQuestion(shown: isPresented)) }
}

private struct RestartServiceQuestion: ViewModifier {
    @Environment(\.agentsAct) private var act
    @Binding var shown: Bool
    func body(content: Content) -> some View {
        content.confirmationDialog("Restart the Service?", isPresented: $shown) {
            Button("Restart Service") { act.run(AgentsAction(.restart)) }
        } message: {
            Text("AgentSwitch uses the newly chosen version after the restart. Running tasks and open terminals are interrupted.")
        }
    }
}
