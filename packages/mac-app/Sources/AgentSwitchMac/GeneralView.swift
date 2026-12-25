import AgentSwitchMacCore
import AppKit
import ServiceManagement
import SwiftUI

/// General: app updates, Live Activity, power, launch behaviour, logs/data and runtime versions.
struct GeneralView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    /// On by default: the Dock icon opens the main window, Dispatch and Terminals (AgentSwitchApp registers the default).
    @AppStorage(DockPresence.alwaysShowKey) private var alwaysShowInDock = true
    @AppStorage(AppDelegate.quitWithoutAskingKey) private var quitWithoutAsking = false
    @AppStorage(LiveActivity.enabledKey) private var liveActivity = true
    @AppStorage(LiveActivity.soundKey) private var liveSound = true
    @AppStorage(SleepGuard.enabledKey) private var keepAwake = true

    var body: some View {
        Form {
            ReleaseUpdateSection()

            Section {
                Toggle("Show in Menu Bar", isOn: $liveActivity)
                Toggle("Sounds", isOn: $liveSound)
                    .disabled(!liveActivity)
            } header: {
                SectionLabel("Live Activity")
            }

            Section {
                Toggle("Stay Awake While Working", isOn: $keepAwake)
            } header: {
                SectionLabel("Power")
            }

            Section {
                LoginItemRows()
                Toggle("Show in Dock", isOn: $alwaysShowInDock)
                    // This window is open while the toggle is used, so the icon stays until the window closes.
                    .onChange(of: alwaysShowInDock) { _, always in
                        guard !model.updating else { return }
                        NSApp.setActivationPolicy(DockPresence.showsInDock(alwaysShow: always, settingsWindowOpen: true) ? .regular : .accessory)
                    }
                // ⌘Q stops the service with the app: asked first unless the user said not to.
                Toggle("Confirm Quit", isOn: Binding(get: { !quitWithoutAsking }, set: { quitWithoutAsking = !$0 }))
                LabeledContent("Setup Guide") {
                    Button("Run Again") { navigation.openWizard() }
                }
            } header: {
                SectionLabel("Launch")
            }

            Section {
                LabeledContent("Logs") {
                    HStack(spacing: 8) {
                        Button("daemon.log") { open(model.paths.daemonLog) }
                        Button("Open Folder") { open(model.paths.logsDir) }
                    }
                }
                .help(model.shortPath(model.paths.logsDir))
                LabeledContent("Data") {
                    Button("Open Folder") { open(model.paths.agentswitchHome) }
                }
                .help(model.shortPath(model.paths.agentswitchHome))
            } header: {
                SectionLabel("Logs & Data")
            }

            Section {
                let versions = model.runtimeVersions
                if versions.isEmpty {
                    Text(RuntimePlan.missingRuntime(model.paths.runtime.missing()) ?? "No Version Info").foregroundStyle(.secondary)
                } else {
                    if let built = versions["built"] {
                        LabeledContent("Built", value: TimeText.build(built)).help(built)
                    }
                    ForEach(VersionRow.order(versions.keys.filter { $0 != "built" }), id: \.self) { key in
                        LabeledContent(VersionRow.label(key), value: versions[key] ?? "").textSelection(.enabled)
                    }
                }
                if model.options != .standard {
                    HStack(spacing: 6) {
                        StatusDot(level: .warning)
                        Text("Dev Mode · executors=\(model.options.executors) router=\(model.options.router ?? "default")").foregroundStyle(.secondary)
                    }
                }
            } header: {
                SectionLabel("Version")
            }
        }
        .settingsForm()
    }

    private func open(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            model.errorMessage = "\(model.shortPath(url)) does not exist"
        }
    }
}

/// Settings › Appearance: visual look (`Pixel` / `Classic`), theme (`System` / `Light` / `Dark` / `Christmas`), and conversation text size.
struct AppearanceSettingsView: View {
    @Environment(\.interfaceLook) private var look
    @AppStorage(InterfaceLook.key) private var appearance = InterfaceLook.classic.rawValue
    @AppStorage(AppTheme.key) private var themeRaw = ""

    private var themeBinding: Binding<AppTheme> {
        Binding(
            get: { AppTheme.load(themeRaw.isEmpty ? nil : themeRaw) },
            set: { next in
                ChristmasSchedule.userChose(next)
                themeRaw = next.rawValue
                NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            }
        )
    }

    var body: some View {
        Form {
            Section {
                if look.isClassic {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(InterfaceLook.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Theme", selection: themeBinding) {
                        ForEach(AppTheme.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Text Size") {
                        HStack(spacing: 8) {
                            Text("A").font(.system(size: 11)).foregroundStyle(.secondary)
                            Slider(value: Binding(get: { Double(TextScale.shared.step) }, set: { TextScale.shared.set(Int($0.rounded())) }),
                                   in: Double(TextSize.steps.lowerBound)...Double(TextSize.steps.upperBound), step: 1)
                                .frame(width: 170)
                                .accessibilityLabel("Text Size")
                            Text("A").font(.system(size: 17)).foregroundStyle(.secondary)
                            Text(TextSize.label(prose: Double(Look.proseBase(InterfaceLook.load(appearance))), step: TextScale.shared.step))
                                .monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                            Button("Reset") { TextScale.shared.set(0) }.disabled(TextScale.shared.step == 0)
                        }
                    }
                } else {
                    LabeledContent("Appearance") {
                        PixelSegmentedSwitch(
                            options: InterfaceLook.allCases.map { ($0.label, $0.rawValue) },
                            selection: $appearance,
                            segmentWidth: 90
                        )
                    }
                    LabeledContent("Theme") {
                        PixelSegmentedSwitch(
                            options: AppTheme.allCases.map { ($0.label, $0) },
                            selection: themeBinding,
                            segmentWidth: 78
                        )
                    }
                    LabeledContent("Text Size") {
                        HStack(spacing: 8) {
                            Text("A").font(.system(size: 10, design: .monospaced)).foregroundStyle(Look.faint).fixedSize()
                            PixelTickSlider(
                                range: TextSize.steps,
                                value: Binding(get: { TextScale.shared.step }, set: { TextScale.shared.set($0) }),
                                width: 112
                            )
                            Text("A").font(.system(size: 14, design: .monospaced)).foregroundStyle(Look.ink2).fixedSize()
                            Text(TextSize.label(prose: Double(Look.proseBase(InterfaceLook.load(appearance))), step: TextScale.shared.step))
                                .font(.system(size: 11.5, design: .monospaced))
                                .monospacedDigit().foregroundStyle(Look.ink2).frame(width: 56, alignment: .trailing)
                            Button("Reset") { TextScale.shared.set(0) }.disabled(TextScale.shared.step == 0)
                        }
                        .fixedSize()
                    }
                }
            } header: {
                SectionLabel("Appearance")
            }
        }
        .settingsForm()
    }
}

/// Settings › Terminals: external code editor, update persistence, default work folder, and trusted folders.
struct TerminalsSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @AppStorage(CodeEditor.key) private var editor = CodeEditor.vscode.rawValue

    var body: some View {
        Form {
            Section {
                if look.isClassic {
                    Picker("External Editor", selection: $editor) {
                        ForEach(CodeEditor.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
                    }
                } else {
                    LabeledContent("External Editor") {
                        PixelDropdownMenu(
                            options: CodeEditor.allCases.map { ($0.label, $0.rawValue) },
                            selection: $editor,
                            minWidth: 180
                        )
                    }
                }
                // Kept through a restart, an update and a quit (docs/terminal-v0.md §10, Mac 上的开关).
                Toggle("Keep Terminals Running Through Updates", isOn: Binding(get: { model.holdTerminals }, set: { model.setHoldTerminals($0) }))
                    .help("Agents in terminals keep running when the service restarts, the app updates or quits, and are taken up again when it starts; applies at the service's next start")
                if let note = HoldTerminals.pendingNote(applied: model.holdApplied, chosen: model.holdTerminals, running: model.daemonState.isRunning) {
                    HStack(spacing: 6) {
                        StatusDot(level: .warning)
                        Text(note).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.holdTerminals ? HoldTerminals.backgroundServiceNote : HoldTerminals.summaryNote)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.holdTerminals {
                        HStack(spacing: 8) {
                            ForEach(PtySpawnerService.ProtectedFolder.allCases, id: \.self) { folder in
                                let status = model.keeperFolderAccess[folder]
                                let busy = model.requestingKeeperFolders.contains(folder)
                                Button {
                                    model.requestKeeperFolderAccess(folder)
                                } label: {
                                    HStack(spacing: 5) {
                                        if busy {
                                            if look.isClassic { ProgressView().controlSize(.mini) } else { BrailleSpinner(size: 10) }
                                        } else if status == .granted {
                                            StatusDot(level: .ok)
                                        } else if status == .denied {
                                            StatusDot(level: .warning)
                                        }
                                        Text(folder.label)
                                    }
                                }
                                .disabled(busy)
                            }
                            Button("Files & Folders…") { model.openFilesAndFoldersSettings() }
                        }
                        .controlSize(.small)
                        if model.keeperFolderAccess.values.contains(.denied) {
                            Text(HoldTerminals.deniedFoldersNote)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            } header: {
                SectionLabel("Terminals")
            }

            WorkDirSection()

            TrustedFoldersSection()
        }
        .settingsForm()
        .task(id: model.daemonReady) {
            if model.daemonReady { await model.control.loadWorkDir(model.client) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.holdTerminals { model.recheckKnownKeeperFolders() }
        }
    }
}

/// Settings › Network: remote iPhone access, push relay, and local/remote/OpenCode service ports.
struct NetworkSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @State private var local = ""
    @State private var remote = ""
    @State private var opencode = ""

    private var draft: PortSettings? {
        guard let l = Int(local), let r = Int(remote), let o = Int(opencode) else { return nil }
        return PortSettings(local: l, remote: r, opencode: o)
    }

    var body: some View {
        Form {
            Section {
                Toggle("Allow iPhone", isOn: Binding(get: { model.remoteEnabled }, set: { model.setRemoteAccess($0) }))
                    .help("Disabling disconnects iPhone access while keeping paired devices; toggling restarts the service")
            } header: {
                SectionLabel("iPhone")
            }

            PushSection()

            Section {
                portField("Local", $local, help: "Used by the web console and this app")
                portField("Remote", $remote, help: "Used by paired iPhones over HTTPS; iPhones outside the LAN need re-pairing after a port change")
                portField("OpenCode", $opencode, help: "Used by the managed OpenCode daemon instance")
                ForEach(portProblems, id: \.self) { problem in
                    HStack(spacing: 6) {
                        StatusDot(level: .warning)
                        Text(problem).foregroundStyle(.secondary)
                    }
                }
            } header: {
                SectionLabel("Ports")
            } footer: {
                HStack(alignment: .center, spacing: 8) {
                    Spacer()
                    Button("Reset") { fill(.defaults) }
                    if look.isClassic {
                        Button("Save & Restart") { if let draft { save(draft) } }
                            .buttonStyle(.borderedProminent)
                            .disabled(!portProblems.isEmpty || draft == model.ports || model.portSave.busy)
                    } else {
                        Button("Save & Restart") { if let draft { save(draft) } }
                            .buttonStyle(PixelSettingsButtonStyle(prominent: true))
                            .disabled(!portProblems.isEmpty || draft == model.ports || model.portSave.busy)
                    }
                }
            }
        }
        .settingsForm()
        .onAppear { fill(model.ports) }
        .onChange(of: model.ports) { _, ports in fill(ports) }
    }

    private var portProblems: [String] { draft?.problems() ?? ["Ports must be numbers"] }

    private func save(_ next: PortSettings) {
        // The service the save began with, fixed now: what is counted and ended is on the old port (review #4099).
        let client = model.client, fromPort = model.ports.local
        Task {
            await model.portSave.save(to: next, held: model.holdApplied, PortSave.Steps(
                current: { PortSave.Source(ports: model.ports, service: model.daemonState.pid) },
                count: { try await client.heldTerminalsRunning() },
                confirm: { running in
                    let alert = NSAlert()
                    alert.messageText = HoldTerminals.portAlertTitle
                    alert.informativeText = HoldTerminals.portAlertText(running: running, from: fromPort, to: next.local)
                    alert.addButton(withTitle: HoldTerminals.portAlertEnd)
                    alert.addButton(withTitle: "Cancel")
                    return alert.runModal() == .alertFirstButtonReturn
                },
                end: { try await client.endHeldTerminals() },
                apply: { model.applyPorts($0) },
                failed: { model.errorMessage = $0 }))
        }
    }

    private func portField(_ label: String, _ text: Binding<String>, help: String) -> some View {
        TextField(label, text: text).monospacedDigit().help(help)
    }

    private func fill(_ p: PortSettings) {
        local = String(p.local)
        remote = String(p.remote)
        opencode = String(p.opencode)
    }
}

/// 默认工作目录 (docs/control-v0.md §2): `GET|PUT /settings/workdir`; the daemon checks the folder and says why not.
private struct WorkDirSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look

    private var control: ControlSettings { model.control }

    var body: some View {
        let settings = control.workDir.settings
        Section {
            LabeledContent("Location") {
                HStack(spacing: 8) {
                    if control.savingWorkDir {
                        if look.isClassic { ProgressView().controlSize(.small) } else { BrailleSpinner() }
                    }
                    Text(location).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .help(settings?.path ?? "")
                    Button("Choose…") { model.chooseWorkDir() }.disabled(settings == nil || control.savingWorkDir)
                    Button("Reset") {
                        if let settings { Task { await control.setWorkDir(settings.defaultToRestore(home: model.paths.userHome.path), model.client) } }
                    }
                    .disabled(settings == nil || settings?.isDefault == true || control.savingWorkDir)
                }
            }
            if let problem = settings?.problem {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StatusDot(level: .warning)
                    Text(problem).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let refused = control.workDirSaveProblem {
                Text(refused).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            SectionLabel("Work Folder")
        }
    }

    private var location: String {
        switch control.workDir {
        case .known(let s): return model.shortPath(s.path)
        case .unsupported: return "内置服务版本较旧，不支持此设置"
        case .unknown: return model.daemonReady ? "Loading" : "Service Not Ready"
        }
    }
}

/// Folders trusted once in AgentSwitch: `GET|PUT /settings/trusted-folders`. An agent started in one, or below one,
/// does not ask whether to trust it. The service refuses the home folder, one above it and `/`, and says so.
private struct TrustedFoldersSection: View {
    @Environment(AppModel.self) private var model
    @State private var list: TrustedFolders?
    @State private var problem: String?
    @State private var saving = false

    var body: some View {
        Section {
            if let list {
                if list.folders.isEmpty, list.only.isEmpty {
                    Text("None").foregroundStyle(.secondary)
                }
                ForEach(list.folders + list.only, id: \.self) { folder in
                    LabeledContent {
                        // Trusted by itself or with all below it: said on the row, changed there.
                        Picker("", selection: Binding(get: { list.only.contains(folder) }, set: { save($0 ? list.removing(folder).addingOnly(folder) : list.adding(folder)) })) {
                            Text("With Subfolders").tag(false)
                            Text("This Folder Only").tag(true)
                        }
                        .labelsHidden().fixedSize().disabled(saving)
                        Button("Remove") { save(list.removing(folder)) }.disabled(saving)
                    } label: {
                        Text(model.shortPath(folder)).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(folder)
                    }
                }
            } else {
                Text(model.daemonReady ? "Loading" : "Service Not Ready").foregroundStyle(.secondary)
            }
            if let problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            SectionLabel("Trusted Folders")
        } footer: {
            HStack(alignment: .top, spacing: 8) {
                Spacer()
                Button("Add…") {
                    guard let list, let url = FolderPanel.choose(message: "信任此文件夹及其所有子文件夹", startingAt: list.folders.last) else { return }
                    save(list.adding(url.path))
                }
                .disabled(list == nil || saving)
            }
        }
        .task(id: model.daemonReady) { await load() }
    }

    private func load() async {
        guard model.daemonReady else { return }
        do { list = try await model.client.trustedFolders() } catch { problem = (error as? DaemonError)?.reason ?? error.localizedDescription }
    }

    private func save(_ next: TrustedFolders) {
        saving = true
        Task {
            defer { saving = false }
            do {
                list = try await model.client.saveTrustedFolders(next)
                problem = nil
            } catch {
                problem = (error as? DaemonError)?.reason ?? error.localizedDescription
            }
        }
    }
}

/// 登录时启动, and the way to allow it when macOS holds it back. Also in the first-run wizard.
struct LoginItemRows: View {
    @State private var state = LoginItem.status()
    @State private var problem: String?

    var body: some View {
        Group {
            Toggle("Open at Login", isOn: Binding(get: { state == .enabled }, set: { set($0) }))
            if state == .requiresApproval {
                LabeledContent {
                    Button("Open System Settings") { SMAppService.openSystemSettingsLoginItems() }
                } label: {
                    HStack(spacing: 6) {
                        StatusDot(level: .warning)
                        Text("需在“登录项”中允许")
                    }
                }
            }
            if let problem {
                Text(problem).foregroundStyle(.red)
            }
        }
        .onAppear { state = LoginItem.status() }
    }

    private func set(_ on: Bool) {
        problem = LoginItem.set(on)
        state = LoginItem.status()
    }
}

/// `SMAppService.mainApp`: the app itself as a login item (macOS 13+).
enum LoginItem {
    enum State { case enabled, disabled, requiresApproval, unavailable }

    static func status() -> State {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .disabled
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    /// Nil on success, else what went wrong in words.
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return "无法\(on ? "打开" : "关闭")登录时启动：\(error.localizedDescription)"
        }
    }
}

/// The bundled components in a fixed order, with their product names.
enum VersionRow {
    static let known = ["daemon", "secret-gate", "mitmproxy", "node", "python"]

    static func order(_ keys: [String]) -> [String] {
        known.filter(keys.contains) + keys.filter { !known.contains($0) }.sorted()
    }

    static func label(_ key: String) -> String {
        switch key {
        case "daemon": return "Service"
        case "secret-gate": return "secret-gate"
        case "mitmproxy": return "mitmproxy"
        case "node": return "Node.js"
        case "python": return "Python"
        default: return key
        }
    }
}
