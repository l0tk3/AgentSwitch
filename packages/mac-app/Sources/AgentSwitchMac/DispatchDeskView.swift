import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Settings › Dispatch (the new one, 2026-11-24, design-dispatch-admin.md §7): which agent, profile and model run as
/// the dispatch, the permission mode it and the sessions it starts run in, how many sessions it may start, its
/// working instructions, and a new one in its place. Saved, it runs: started, or the same conversation resumed.
struct DispatchDeskView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.interfaceLook) private var look
    @Environment(\.onScreen) private var onScreen
    @State private var desk: DispatchDesk?
    @State private var draft: DispatchDesk.Settings?
    @State private var models: RoomModels?
    /// The remote node's user home folder (derived from `GET /settings/workdir` when `/dispatch/desk` omits `home`).
    @State private var remoteHome: String?
    @State private var problem: String?
    @State private var saving = false
    @State private var editing = false

    private struct Moment: Hashable { let node: String?, ready: Bool, onScreen: Bool }

    private var node: String? { navigation.deskNode }
    private var nodeName: String? { node.flatMap { id in model.nodes.node(id)?.name ?? id } }
    private static let agents: [(String, String)] = [("claude-code", "Claude Code"), ("codex", "Codex"), ("opencode", "OpenCode"), ("pi", "pi"), ("grok", "Grok"), ("agy", "Antigravity")]

    var body: some View {
        Form {
            if let draft, let desk {
                Section {
                    Toggle("Dispatch", isOn: binding(\.on))
                    LabeledContent("Status") { Text(desk.state).foregroundStyle(desk.problem == nil ? Color.secondary : Color.red).textSelection(.enabled) }
                } header: {
                    SectionLabel("Dispatch")
                } footer: {
                    Footer("调度是一个普通会话，在「调度台」房间里等你说话：你说要做什么，它开房间、拉人或开新会话、写任务表、向你汇报，它不写代码，打开后一直在，结束了会自动恢复成同一个对话")
                }
                Section {
                    if look.isClassic {
                        Picker("Agent", selection: Binding(get: { draft.agent }, set: { v in update { $0.agent = v; $0.profile = nil; $0.model = nil } })) {
                            ForEach(Self.agents, id: \.0) { Text($0.1).tag($0.0) }
                        }
                        Picker("Profile", selection: Binding(get: { draft.profile ?? "" }, set: { v in update { $0.profile = v.isEmpty ? nil : v; $0.model = nil } })) {
                            Text("Current").tag("")
                            ForEach(profiles, id: \.id) { Text($0.elsewhere ? "\($0.name) · \($0.host ?? "")" : $0.name).tag($0.id) }
                        }
                        Picker("Model", selection: Binding(get: { draft.model ?? "" }, set: { v in update { $0.model = v.isEmpty ? nil : v } })) {
                            Text("Default").tag("")
                            ForEach(modelChoices) { Text($0.name).tag($0.id) }
                        }
                    } else {
                        LabeledContent("Agent") {
                            PixelDropdownMenu(
                                options: Self.agents.map { ($0.1, $0.0) },
                                selection: Binding(get: { draft.agent }, set: { v in update { $0.agent = v; $0.profile = nil; $0.model = nil } }),
                                minWidth: 180
                            )
                        }
                        LabeledContent("Profile") {
                            let choices = [("Current", "")] + profiles.map { ($0.elsewhere ? "\($0.name) · \($0.host ?? "")" : $0.name, $0.id) }
                            PixelDropdownMenu(
                                options: choices,
                                selection: Binding(get: { draft.profile ?? "" }, set: { v in update { $0.profile = v.isEmpty ? nil : v; $0.model = nil } }),
                                minWidth: 180
                            )
                        }
                        LabeledContent("Model") {
                            let choices = [("Default", "")] + modelChoices.map { ($0.name, $0.id) }
                            PixelDropdownMenu(
                                options: choices,
                                selection: Binding(get: { draft.model ?? "" }, set: { v in update { $0.model = v.isEmpty ? nil : v } }),
                                minWidth: 180
                            )
                        }
                    }
                } header: {
                    SectionLabel("Who Dispatches")
                } footer: {
                    Footer("换了 agent、配置或模型，保存后正在跑的调度不受影响；点「Replace」让它先写交接，再按新的设置开一个新的")
                }
                Section {
                    if look.isClassic {
                        Picker("Permissions", selection: binding(\.mode)) {
                            Text("Bypass").tag("bypass")
                            Text("Auto").tag("auto")
                            Text("Ask").tag("manual")
                        }
                        Stepper("Sessions It May Start: \(draft.maxStarted)", value: binding(\.maxStarted), in: 1...16)
                    } else {
                        LabeledContent("Permissions") {
                            PixelDropdownMenu(
                                options: [("Bypass", "bypass"), ("Auto", "auto"), ("Ask", "manual")],
                                selection: binding(\.mode),
                                minWidth: 180
                            )
                        }
                        LabeledContent("Sessions It May Start") {
                            PixelStepper(value: binding(\.maxStarted), range: 1...16)
                        }
                    }
                } header: {
                    SectionLabel("What It May Do")
                } footer: {
                    Footer("权限模式同时用于调度自己和它开的会话，它开出来、还在房间里的会话不超过这个数，哪些模型能用，在聊天室的 Models 里按配置管")
                }
                Section {
                    let folder = desk.shortFolder(nodeHome: node == nil ? model.paths.userHome.path : remoteHome)
                    LabeledContent("Folder") { Text(folder).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(desk.folder) }
                    HStack {
                        Button("Edit Instructions…") { editing = true }
                        if node == nil {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: desk.instructions)]) }
                        }
                        Spacer()
                        Button("Replace…") { replace() }.disabled(!desk.settings.on || desk.replacing || saving)
                            .help("旧调度先把交接写进 handoff.md，再按现在的设置开一个新的调度，从交接开始")
                    }
                } header: {
                    SectionLabel("Instructions")
                } footer: {
                    Footer("工作说明是调度文件夹里的 AGENTS.md：它的职责、什么事必须先问你，改了下次叫醒它时生效")
                }
                if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
                HStack {
                    Spacer()
                    Button("Revert") { self.draft = desk.settings }.disabled(draft == desk.settings || saving)
                    if look.isClassic {
                        Button("Save") { save() }.keyboardShortcut(.defaultAction).disabled(draft == desk.settings || saving)
                    } else {
                        Button("Save") { save() }
                            .buttonStyle(PixelSettingsButtonStyle(prominent: true))
                            .keyboardShortcut(.defaultAction)
                            .disabled(draft == desk.settings || saving)
                    }
                }
            } else {
                Text(problem ?? (model.daemonReady ? "Loading" : "Service Not Ready")).foregroundStyle(problem == nil ? Color.secondary : Color.red)
            }
        }
        .settingsForm()
        .toolbar {
            if look.isClassic {
                ToolbarItem(placement: .primaryAction) { SettingsNodePicker(node: Bindable(navigation).deskNode) }
            }
        }
        .task { await model.nodes.refresh(model) }
        .onChange(of: navigation.deskNode) {
            desk = nil
            draft = nil
            models = nil
            remoteHome = nil
            problem = nil
            saving = false
            editing = false
        }
        .onChange(of: model.nodes.nodes.map(\.id)) { _, listed in
            if let current = navigation.deskNode, !listed.contains(current) { navigation.deskNode = nil }
        }
        .task(id: Moment(node: node, ready: model.daemonReady, onScreen: onScreen)) {
            guard model.daemonReady, onScreen else { return }
            let target = node
            while !Task.isCancelled, node == target {
                await load(on: target)
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .sheet(isPresented: $editing) { DispatchInstructionsSheet(node: node, nodeName: nodeName) }
    }

    private var profiles: [RoomModels.Profile] { models?.agents[draft?.agent ?? ""]?.profiles ?? [] }

    private var modelChoices: [RoomModels.Model] {
        guard let draft, let agent = models?.agents[draft.agent] else { return [] }
        let profile = agent.profiles.first { $0.id == (draft.profile ?? agent.current ?? "default") }
        return (profile?.models(agent) ?? agent.models).filter { !$0.isOlder }
    }

    private func binding<T>(_ path: WritableKeyPath<DispatchDesk.Settings, T>) -> Binding<T> {
        Binding(get: { draft![keyPath: path] }, set: { v in update { $0[keyPath: path] = v } })
    }

    private func update(_ change: (inout DispatchDesk.Settings) -> Void) {
        guard var next = draft else { return }
        change(&next)
        draft = next
    }

    private func load(on target: String?) async {
        let client = model.client(on: target)
        do {
            let now = try await client.dispatchDesk()
            guard node == target else { return }
            // What the user is changing stays as it is while the page is read again.
            if draft == nil || draft == desk?.settings { draft = now.settings }
            desk = now
            if models == nil {
                if let got = try? await client.roomModels(), node == target { models = got }
            }
            if target != nil, now.home == nil, remoteHome == nil {
                if let wd = try? await client.workDir(), node == target {
                    remoteHome = DispatchDesk.home(fromDefaultWorkdir: wd.defaultPath)
                }
            }
            if problem != nil, !saving { problem = nil }
        } catch {
            guard node == target, !Task.isCancelled else { return }
            problem = Self.why(error, remote: target != nil)
        }
    }

    private func save() {
        guard let body = draft else { return }
        let target = node
        let client = model.client(on: target)
        saving = true
        Task {
            defer { if node == target { saving = false } }
            do {
                let updated = try await client.setDispatchDesk(body)
                guard node == target else { return }
                desk = updated
                draft = updated.settings
                problem = nil
            } catch {
                guard node == target else { return }
                problem = Self.why(error, remote: target != nil)
            }
        }
    }

    private func replace() {
        let target = node
        let client = model.client(on: target)
        Task {
            do {
                try await client.replaceDispatch()
                guard node == target else { return }
                await load(on: target)
            } catch {
                guard node == target else { return }
                problem = Self.why(error, remote: target != nil)
            }
        }
    }

    fileprivate static func why(_ error: Error, remote: Bool) -> String {
        if remote, case DaemonError.http(status: 404, _) = error {
            return "这台节点的服务版本较旧，更新后才能在这里配置调度"
        }
        return (error as? DaemonError)?.reason ?? error.localizedDescription
    }
}

/// The dispatch's working instructions (`AGENTS.md` in its folder), edited in place.
private struct DispatchInstructionsSheet: View {
    let node: String?
    let nodeName: String?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loaded = false
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(nodeName.map { "Dispatch Instructions · \($0)" } ?? "Dispatch Instructions").font(.headline)
            TextEditor(text: $text).font(.system(size: 12.5, design: .monospaced)).frame(minWidth: 620, minHeight: 420).disabled(!loaded || saving)
            if let problem { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    saving = true
                    let target = node
                    let client = model.client(on: target)
                    Task {
                        defer { saving = false }
                        do { try await client.setDispatchInstructions(text); dismiss() }
                        catch { problem = DispatchDeskView.why(error, remote: target != nil) }
                    }
                }
                .keyboardShortcut(.defaultAction).disabled(!loaded || saving)
            }
        }
        .padding(18)
        .task {
            let target = node
            let client = model.client(on: target)
            do { text = try await client.dispatchInstructions(); loaded = true }
            catch { problem = DispatchDeskView.why(error, remote: target != nil) }
        }
    }
}
