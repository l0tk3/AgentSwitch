import AgentSwitchMacCore
import SwiftUI

/// Settings › Agents › one agent: its profiles, its add-ons, the versions of it there are, and its options. What an
/// agent does not have is not shown.
struct AgentPage: View {
    @Environment(AppModel.self) private var model
    let state: AgentSettingsState
    let agent: ProfileAgent

    @State private var naming = false
    /// A profile whose copies of `Default`'s are being changed (docs/profiles-v0.md §3.8).
    @State private var copying: AgentProfile?
    /// The question waiting for a yes: only one `.confirmationDialog` on the page, outside `Form` (of several chained on
    /// one view SwiftUI keeps only the last, and one inside a section's subviews is dropped by `PixelSettingsFormStyle`).
    private enum Question { case restart, delete(AgentInstall), clean }
    @State private var question: Question?
    @State private var pinning = false

    var body: some View {
        let board = state.board(model), list = state.profiles[agent.id]
        Form {
            if let problem = state.boardProblem { Section { SettingsProblem(problem) } }
            profiles(list)
            AgentAddonsSection(state: state, agent: agent, copy: { copying = $0 })
            if let report = board.agents.first(where: { $0.agent.rawValue == agent.id }) {
                AgentVersionSection(board: board, report: report, delete: { question = .delete($0) }, clean: { question = .clean }, pin: { pinning = true },
                                    restart: { question = .restart })
            } else if let extra = board.extras?.first(where: { $0.id == agent.id }) {
                AgentExtraSection(extra: extra, home: board.home, job: board.extraJobs?[extra.id],
                                  checking: board.isCheckingExtra(extra.id),
                                  check: { state.act(AgentsAction(.check, extra: extra.id), model) },
                                  install: { state.act(AgentsAction(.install, extra: extra.id), model) },
                                  update: { state.act(AgentsAction(.update, extra: extra.id), model) })
            }
            if AcpRow.agents.contains(agent.id) || agent.isClaude {
                Section {
                    if AcpRow.agents.contains(agent.id) { AcpRow(agent: agent.id).id(state.node) }
                    if agent.isClaude { BypassAllowRows() }
                } header: {
                    SectionLabel("Options")
                }
            }
        }
        .settingsForm()
        .sheet(isPresented: $naming) {
            ProfileNewSheet(agent: agent, kinds: list?.newKinds ?? ["subscription"]) { state.take($0) }
        }
        .sheet(item: $copying) { ProfileCopiesSheet(profile: $0) }
        .sheet(isPresented: $pinning) {
            if let cli = AgentCLI(rawValue: agent.id) {
                PinSheet(agent: cli) { version in
                    state.act(AgentsAction(.install, agent: cli, source: .pinned, version: version, row: AgentInstall.pinnedKey(version)), model)
                }
            }
        }
        .confirmationDialog(questionCopy(board)?.title ?? "", isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }), presenting: question) { asked in
            switch asked {
            case .restart:
                Button("Restart Service") { state.act(AgentsAction(.restart), model) }
            case .delete(let install):
                Button(install.source == .stable ? "Uninstall" : "Delete", role: .destructive) { state.act(AgentsAction(.delete, agent: install.agent, key: install.key), model) }
            case .clean:
                Button("Clean Up", role: .destructive) { state.act(AgentsAction(.clean, agent: AgentCLI(rawValue: agent.id)), model) }
            }
        } message: { _ in
            Text(questionCopy(board)?.message ?? "")
        }
        // Read again whenever the window is seen again: it may have been changed from another node.
        .modifier(BypassAllowReading(on: agent.isClaude))
    }

    // MARK: the profiles

    @ViewBuilder private func profiles(_ list: AgentProfiles?) -> some View {
        Section {
            if let list {
                ForEach(list.profiles) { profile in
                    Button { state.go(.profile(agent: agent.id, id: profile.id)) } label: { row(profile) }.buttonStyle(.plain)
                        .contextMenu { Group { Button("Copy Name") { copy(profile.name) }; if let account = profile.account { Button("Copy Account") { copy(account) } } }.menuItemStyle() }
                }
                if list.creatable { Button("New Profile…") { naming = true } }
            } else if state.profilesProblem == nil {
                ProgressView().controlSize(.small)
            }
            if let problem = state.changeProblem[agent.id] ?? state.profilesProblem { SettingsProblem(problem) }
        } header: {
            SectionLabel("Profiles")
        }
    }

    private func row(_ profile: AgentProfile) -> some View {
        let key = AgentSettingsState.healthKey(agent.id, profile.id)
        return HStack(spacing: 10) {
            AddonDot(profile: profile)
            SettingsTwoLines(profile.name, ProfileWords.detail(profile, agent: agent.title, onNode: state.node != nil))
            Spacer(minLength: 12)
            if state.checkingHealth.contains(key) { Text("Checking").mono(12).foregroundStyle(.secondary) }
            else if let health = state.health[key] { ProfileHealthWord(health: health) }
            SettingsChevron()
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: the questions

    /// What the dialog asks: restart, deleting an install, or cleaning old versions.
    private func questionCopy(_ board: AgentsBoard) -> (title: String, message: String)? {
        switch question {
        case .restart:
            return ("Restart the Service?", "AgentSwitch uses the newly chosen version after the restart. Running tasks and open terminals are interrupted.")
        case .delete(let install):
            return deleteQuestion(board, install)
        case .clean:
            return cleanQuestion(board)
        case nil:
            return nil
        }
    }

    /// What the dialog asks about the install being deleted: is it the one in use, and what is used after it.
    private func deleteQuestion(_ board: AgentsBoard, _ install: AgentInstall) -> (title: String, message: String)? {
        guard let report = board.agents.first(where: { $0.agent == install.agent }) else { return nil }
        let inUse = board.inUse(report)?.key == install.key
        var without = report
        without.installs.removeAll { $0.key == install.key }
        let next = AgentSelection.fallback(without)
        guard install.source == .stable else { return AgentText.deleteQuestion(install, inUse: inUse, next: next, home: board.home) }
        // The vendor's install goes whole, the versions it keeps beside the current one with it.
        let bytes = install.bytes.map { $0 + (report.leftovers?.bytes ?? 0) }
        return AgentText.uninstallQuestion(install, paths: board.uninstallPaths[install.agent.rawValue] ?? [], bytes: bytes, inUse: inUse, next: next, home: board.home)
    }

    private func cleanQuestion(_ board: AgentsBoard) -> (title: String, message: String)? {
        guard let report = board.agents.first(where: { $0.agent.rawValue == agent.id }), let leftovers = report.leftovers else { return nil }
        return AgentText.cleanQuestion(report.agent, leftovers: leftovers, current: report.install("stable")?.version, home: board.home)
    }
}

/// `Skills, Prompts, Extensions` over `8 Installed`, opening the add-ons' own page; and what a Claude Code profile with a
/// folder of its own copied from `Default`.
private struct AgentAddonsSection: View {
    @Environment(AppModel.self) private var model
    let state: AgentSettingsState
    let agent: ProfileAgent
    let copy: (AgentProfile) -> Void
    @State private var addons: ProfileAddons?
    @State private var problem: String?

    private var isolated: [AgentProfile] { agent.isClaude ? (state.profiles[agent.id]?.profiles ?? []).filter { !$0.isDefault && $0.isolated == true } : [] }

    var body: some View {
        Section {
            if state.node != nil {
                // The service passes no other node's on yet.
                SettingsActionRow("Skills, MCP Servers and More", "Only This Mac’s can be managed here") { EmptyView() }
            } else {
                SettingsActionRow(addons.map { $0.kinds.map(AddonWords.kind).joined(separator: ", ") } ?? "Add-Ons", problem.map { SettingsSaid($0).text } ?? addons.map(count) ?? "Checking") {
                    Button("Manage…") { state.go(.addons(agent.id)) }
                }
            }
            if !isolated.isEmpty {
                SettingsActionRow("Copied from Default", "What a profile with its own folder took from Default") {
                    SettingsMenu("Choose…") { ForEach(isolated) { profile in Button(profile.name) { copy(profile) } } }
                }
            }
        } header: {
            SectionLabel("Add-Ons")
        }
        .task(id: "\(state.node ?? "")/\(model.daemonReady)") {
            guard state.node == nil, model.daemonReady else { return }
            do { addons = try await model.client.profileAddons(agent: agent.id); problem = nil }
            catch { if !Task.isCancelled { problem = AgentSettingsState.why(error) } }
        }
    }

    private func count(_ addons: ProfileAddons) -> String {
        let count = addons.all(in: addons.profiles.map(\.id)).count
        return count == 0 ? "None Installed" : "\(count) Installed"
    }
}
