import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Settings › Agents › an agent › one of its profiles: how it signs in, set in place; its way out; its name and colour;
/// what only Claude Code or Codex has; its terminals. `Default` has the same page.
struct ProfilePage: View {
    @Environment(AppModel.self) private var model
    let state: AgentSettingsState
    let agent: ProfileAgent
    let list: AgentProfiles
    let profile: AgentProfile

    private enum Sheet: String, Identifiable { case proxy, rename, sessionKey, auth, isolate; var id: String { rawValue } }
    /// One `.confirmationDialog` on the page, outside `Form`: a dialog inside a section's subviews is dropped by
    /// `PixelSettingsFormStyle`, and of several chained on one view SwiftUI keeps only the last.
    private enum Question { case remove, reset, useOwn(() -> Void) }
    @State private var sheet: Sheet?
    @State private var continuing: ProfileContinueAsTarget?
    @State private var question: Question?
    @State private var running: Int?

    private var own: Bool { !profile.isDefault }

    var body: some View {
        Form {
            ProfileSignInSection(state: state, agent: agent, list: list, profile: profile, importAuth: { sheet = .auth }, confirmOwn: { question = .useOwn($0) })
            // `Default` of the others runs as the Mac's own does: there is no proxy to give it.
            if own || agent.isClaude || agent.isCodex || agent.isAgy {
                Section {
                    SettingsActionRow("Proxy", way) { Button("Change…") { sheet = .proxy } }
                } header: { SectionLabel("Network") }
            }
            if own { identity }
            if agent.isClaude, own || !profile.paysByKey || state.node == nil { claude }
            if agent.isCodex, own, profile.isolated != true {
                Section {
                    SettingsActionRow("Make Independent", "Gives this profile a Codex folder of its own") { Button("Make Independent…") { sheet = .isolate } }
                } header: { SectionLabel("Codex Only") }
            }
            // This Mac's only (review #3729/#3730): another node's service does not pass the route on, and a batch can
            // outlast the 120 s a node's answer is waited for.
            if agent.isClaude || agent.isCodex || agent.isAgy, state.node == nil, list.profiles.count > 1 { terminals }
            if let problem = state.changeProblem[agent.id] { Section { SettingsProblem(problem) } }
        }
        .settingsForm()
        .sheet(item: $sheet) { which in
            switch which {
            case .proxy: ProfileProxySheet(agent: agent, profile: profile) { state.take($0) }
            case .rename: ProfileRenameSheet(agent: agent, profile: profile) { state.take($0) }
            case .sessionKey: ProfileSessionKeySheet(agent: agent, profile: profile) { state.take($0) }
            case .auth: CodexAuthSheet(profile: profile) { state.take($0) }
            case .isolate: CodexIsolateSheet(profile: profile) { state.take($0) }
            }
        }
        .sheet(item: $continuing, onDismiss: { Task { await count() } }) { ProfileContinueAsSheet(target: $0) }
        .confirmationDialog(questionCopy?.title ?? "", isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }), presenting: question) { asked in
            switch asked {
            case .remove:
                Button("Delete Profile", role: .destructive) { state.change(agent.id, model.client(on: state.node)) { try await $0.deleteProfile(agent: agent.id, id: profile.id) } }
            case .reset:
                Button("Reset Identity", role: .destructive) { state.change(agent.id, model.client(on: state.node)) { try await $0.resetDefaultClaudeIdentity() } }
            case .useOwn(let confirm):
                Button("Use Agent’s Own", role: .destructive, action: confirm)
            }
        } message: { _ in
            Text(questionCopy?.message ?? "")
        }
    }

    private var questionCopy: (title: String, message: String)? {
        switch question {
        case .remove:
            return ("Delete \(profile.name)?", "Its sign-in, API key and own folder are deleted, with the sessions, memory, skill copies and files in it. Back up what you want to keep first. Project folders elsewhere and sessions shared by older versions stay.")
        case .reset:
            return ("Reset Default’s Identity?", "Removes userID, machineID and oauthAccount from ~/.claude.json and Default’s sign-in from the keychain. Other settings and history stay. You sign in to Claude Code again afterwards. Quit any Claude Code using Default first.")
        case .useOwn:
            return ("Go Back to \(agent.title)’s Own Sign-In?", "The API key, address and model saved for Default are deleted from AgentSwitch. To use them again, you’ll have to enter them again. Terminals already open change after they are reopened.")
        case nil:
            return nil
        }
    }

    private var way: String {
        if profile.proxy == nil { return state.node == nil ? "This Mac’s Connection" : "This Node’s Connection" }
        return profile.way
    }

    // MARK: its name and colour

    private var identity: some View {
        Section {
            SettingsActionRow("Name") {
                Text(profile.name).settingsDetail().lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Button("Rename…") { sheet = .rename }
            }
            SettingsActionRow("Color") {
                Menu {
                    Picker("Color", selection: Binding(get: { profile.tint }, set: { to in
                        if let to { state.change(agent.id, model.client(on: state.node)) { try await $0.setProfileColor(agent: agent.id, id: profile.id, color: to) } }
                    })) {
                        ForEach(ProfileColor.allCases) { choice in
                            Label { Text(choice.title) } icon: { Image(nsImage: ProfileSwatch.image(choice)) }.tag(ProfileColor?.some(choice))
                        }
                    }
                    .pickerStyle(.inline).menuItemStyle()
                } label: {
                    // A menu's button draws a picture, not a view of ours.
                    if let tint = profile.tint { Image(nsImage: ProfileSwatch.image(tint, side: 12)) } else { Text("None") }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Color").accessibilityLabel("Color: \(profile.tint?.title ?? "None")")
            }
            SettingsActionRow("Delete Profile") { SettingsDeleteButton("Delete…") { question = .remove } }
        } header: { SectionLabel("Profile") }
    }

    // MARK: what one agent alone has

    private var claude: some View {
        Section {
            // The key signs its own browser in to claude.ai (§3.4); one that pays by a key has nobody to sign in.
            if !profile.paysByKey {
                SettingsActionRow("claude.ai Session Key", profile.hasSessionKey ? "Saved" : "Not Set") { Button("Set…") { sheet = .sessionKey } }
            }
            if own {
                Toggle(isOn: Binding(get: { !profile.telemetryOff }, set: { on in
                    state.change(agent.id, model.client(on: state.node)) { try await $0.setProfileTelemetry(agent: agent.id, id: profile.id, on: on) }
                })) { Text("Telemetry") }
                    .help("Off: Claude Code sends no usage statistics from terminals opened under this profile from now on")
            } else if state.node == nil {
                SettingsActionRow("Reset Identity") { SettingsDeleteButton("Reset…") { question = .reset } }
            }
            if let device = profile.device { SettingsActionRow("Device", device) { EmptyView() }.help(DeviceID.help(device)) }
        } header: { SectionLabel("Claude Code Only") }
    }

    // MARK: its terminals

    private var terminals: some View {
        Section {
            SettingsActionRow("Continue Terminals As", running.map { $0 == 0 ? "None Running" : "\($0) Running" }) {
                SettingsMenu("Choose…") {
                    ForEach(list.profiles.filter { $0.id != profile.id }) { to in
                        Button(ProfileWords.line(to)) { continuing = ProfileContinueAsTarget(agent: agent, from: profile, to: to) }
                    }
                }
                .disabled(running == 0)
            }
            .help("Moves this profile’s terminals to another profile, one by one. You see which ones first")
        } header: { SectionLabel("Terminals") }
        .task { await count() }
    }

    private func count() async {
        guard let all = try? await model.client.terminals().terminals else { return }
        running = all.filter { $0.harness == agent.id && $0.status != "exited" && ($0.profileId ?? "default") == profile.id }.count
    }
}

/// How a profile signs in, set in place: its account; or the address, key and model it pays by. `Default` has a choice
/// of the two where the service can keep a key for it.
private struct ProfileSignInSection: View {
    @Environment(AppModel.self) private var model
    let state: AgentSettingsState
    let agent: ProfileAgent
    let list: AgentProfiles
    let profile: AgentProfile
    let importAuth: () -> Void
    let confirmOwn: (@escaping () -> Void) -> Void

    @State private var draft: ApiKeyDraft
    /// `Default` turned to API Key here, and not saved yet.
    @State private var choosingKey = false
    @State private var busy = false
    @State private var problem: String?
    @State private var saved = false

    init(state: AgentSettingsState, agent: ProfileAgent, list: AgentProfiles, profile: AgentProfile, importAuth: @escaping () -> Void, confirmOwn: @escaping (@escaping () -> Void) -> Void) {
        self.state = state
        self.agent = agent
        self.list = list
        self.profile = profile
        self.importAuth = importAuth
        self.confirmOwn = confirmOwn
        _draft = State(initialValue: ApiKeyDraft(profile.api))
    }

    private var byKey: Bool { profile.paysByKey || choosingKey }
    /// The site the key it has was sealed for; nil: it has none.
    private var keptSite: String? { profile.paysByKey ? ApiKeyDraft(profile.api).site(agent: agent.id) : nil }
    private var healthKey: String { AgentSettingsState.healthKey(agent.id, profile.id) }
    /// This Mac's own check of the agent's own sign-in.
    private var harness: HarnessReport? { profile.isDefault && state.node == nil ? model.harnesses.first { $0.harness.agent.rawValue == agent.id } : nil }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                if profile.isDefault, list.defaultKey == true {
                    SettingsField("Use") {
                        // Closure form (not bound method ref `set: use`): Swift 6.3.3 / Xcode 26.6 crashes in IRGen emitting the @isolated(any) reabstraction thunk for `Binding(get:set:)` (#5068).
                        SettingsSegments(name: "Use", options: [("Agent’s Own", false), ("API Key", true)],
                                         selection: Binding(get: { byKey }, set: { use($0) }))
                            .disabled(busy)
                    }
                }
                if byKey {
                    ApiKeyFields(agent: agent, draft: $draft, kept: profile.paysByKey, profileID: profile.paysByKey ? profile.id : nil, inPlace: true)
                        .disabled(busy)
                } else {
                    SettingsField("Account") {
                        HStack(spacing: 8) {
                            Text(account).settingsDetail().textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            if let harness, harness.state == .notLoggedIn { Button("Sign In") { model.login(harness.harness) }.controlSize(.small) }
                        }
                    }
                }
                if let said = (byKey ? draft.problem(agent: agent.id, keptSite: keptSite) : nil) ?? problem { SettingsProblem(said) }
                if saved { Text("Saved. Terminals already open use the new settings after they are reopened.").settingsDetail().fixedSize(horizontal: false, vertical: true) }
                HStack(alignment: .top, spacing: 8) {
                    health
                    Spacer(minLength: 12)
                    if busy { ProgressView().controlSize(.small) }
                    if agent.isCodex { Button("auth.json…", action: importAuth).disabled(busy) }
                    let checking = state.checkingHealth.contains(healthKey)
                    Button(checking ? "Checking…" : "Check Health") { state.checkHealth(agent.id, profile.id, model.client(on: state.node)) }
                        .disabled(checking || busy || choosingKey)
                        .help(profile.paysByKey ? "Asks the address for its models. Nothing is generated" : "Reads the plan’s usage. For Claude it sends one small request, which may use a little of it")
                    if byKey { saveButton }
                }
                .controlSize(.small)
            }
            .padding(.vertical, 3)
        } header: {
            SectionLabel("Sign-In")
        }
        // The service has another address or model than was here: changed by this page or elsewhere.
        .onChange(of: profile.api) { reset() }
        .onChange(of: draft) { if draft.differs(from: profile.api) { saved = false; problem = nil } }
    }

    private var account: String {
        if let account = profile.account { return account }
        switch harness?.state {
        case .ready: return "Signed In"
        case .notLoggedIn: return "Signed Out"
        case .missing: return "Not Installed"
        case nil: return profile.isDefault ? "\(agent.title)’s Own Settings" : "Not Signed In"
        }
    }

    @ViewBuilder private var health: some View {
        if let result = state.health[healthKey], !choosingKey, !byKey || !draft.differs(from: profile.api) {
            VStack(alignment: .leading, spacing: 2) {
                let said = SettingsSaid(result.message)
                Text("\(result.title) · \(said.text)").foregroundStyle(ProfileHealthWord.color(result)).help(said.original ?? "")
                ForEach(result.windows, id: \.label) { Text($0.summary) }
                Text("Checked " + Date(timeIntervalSince1970: result.checkedAt / 1000).formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
            }
            .font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var saveButton: some View {
        let can = !busy && draft.canSave(agent: agent.id, new: false, keptSite: keptSite) && draft.differs(from: profile.paysByKey ? profile.api : nil)
        SettingsProminentButton("Save", action: save).disabled(!can)
    }

    private func use(_ key: Bool) {
        problem = nil
        saved = false
        if key { choosingKey = !profile.paysByKey }
        else if profile.paysByKey { confirmOwn(useOwn) }
        else { choosingKey = false; draft = ApiKeyDraft() }
    }

    private func reset() {
        draft = ApiKeyDraft(profile.api)
        choosingKey = false
    }

    private func save() {
        let agent = agent.id, id = profile.id, draft = draft
        run {
            var ciphertext: String?
            if !draft.cleanKey.isEmpty, let site = draft.site(agent: agent) {
                ciphertext = try await model.sealProfile(GateSealRequest(label: "profile/api-key", sites: site, value: draft.cleanKey), on: state.node)
            }
            return try await $0.setProfileApi(agent: agent, id: id, ciphertext: ciphertext, baseUrl: draft.cleanBaseUrl, model: draft.cleanModel, wire: draft.wire(for: agent))
        }
    }

    private func useOwn() {
        let agent = agent.id
        run { try await $0.clearDefaultApi(agent: agent) }
    }

    /// The change made and shown; not taken because it was changed elsewhere meanwhile (409): said so, and read again.
    private func run(_ call: @escaping (DaemonClient) async throws -> [String: AgentProfiles]) {
        let node = state.node, client = model.client(on: node)
        busy = true
        problem = nil
        saved = false
        Task {
            defer { busy = false }
            do {
                let agents = try await call(client)
                guard state.node == node else { return }
                state.take(agents)
                draft = ApiKeyDraft(agents[agent.id]?.profiles.first { $0.id == profile.id }?.api)
                choosingKey = false
                saved = true
                // A wrong key or an address that is not there is saved as well: asked at once, so that it is said here.
                state.forgetHealth(agent.id, profile.id)
                if agents[agent.id]?.profiles.first(where: { $0.id == profile.id })?.paysByKey == true { state.checkHealth(agent.id, profile.id, client) }
            } catch {
                problem = AgentSettingsState.why(error)
                if case DaemonError.http(status: 409, _) = error {
                    let said = problem
                    await state.loadProfiles(model.client(on: state.node))
                    draft = ApiKeyDraft(state.profile(agent.id, profile.id)?.api)
                    choosingKey = false
                    problem = said
                }
            }
        }
    }
}

/// The one button that saves: the system's filled one, or a solid square one.
struct SettingsProminentButton: View {
    let title: String
    let action: () -> Void
    @Environment(\.interfaceLook) private var look
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }

    var body: some View {
        if look.isClassic { Button(title, action: action).buttonStyle(.borderedProminent) }
        else { Button(title, action: action).buttonStyle(PixelSettingsButtonStyle(prominent: true)) }
    }
}
