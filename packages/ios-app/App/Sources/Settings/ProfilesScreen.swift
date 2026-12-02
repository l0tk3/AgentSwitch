import AgentSwitchKit
import SwiftUI

// 设置 › Profiles (docs/profiles-v0.md; user #888: 在移动设备上管理配置): what Settings › Profiles and Settings ›
// Add-Ons do on the Mac, from the phone. The list of each agent's profiles with how each was last found; a profile's
// page — the one new terminals start under, its name and colour, its key, its proxy, what it has installed, a Codex
// profile given a folder of its own, deleting it. A key is sealed by the Mac (`vaultSeal`) before it is sent, and
// never shown. Installing an MCP server stays on the Mac. No footer explains a row (docs/design-rules.md §5.2).

/// The agents in the order the Mac lists them.
private let AGENTS = ["claude-code", "codex", "opencode", "pi", "grok", "agy"]

/// The list: a section an agent, a row a profile.
struct ProfilesView: View {
    @Environment(AppModel.self) private var model
    @State private var profiles: [String: ProfileChoices] = [:]
    @State private var health: [String: ProfileHealth] = [:]
    @State private var error: String?
    @State private var creating: String?

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            ForEach(AGENTS.filter { profiles[$0] != nil }, id: \.self) { agent in
                let list = profiles[agent]!
                Section {
                    ForEach(list.profiles) { profile in
                        NavigationLink(value: SettingsRoute.profile(agent: agent, id: profile.id)) {
                            ProfileRow(profile: profile, current: list.current == profile.id && list.several, health: health["\(agent).\(profile.id)"])
                        }
                    }
                    if list.creatable { Button("New Profile…") { creating = agent } }
                } header: {
                    SectionLabel(ModelName.harness(agent))
                }
            }
        }
        .navigationTitle("Profiles")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .sheet(item: Binding(get: { creating.map(AgentRef.init) }, set: { creating = $0?.id })) { ref in
            NewProfileSheet(agent: ref.id, kinds: profiles[ref.id]?.kinds ?? []) { profiles = $0 }
        }
    }

    private func load() async {
        guard let api = model.api else {
            #if DEBUG
            profiles = DemoData.profiles
            #endif
            return
        }
        do {
            async let all = api.profiles()
            async let found = api.profileHealth()
            profiles = try await all
            health = (try? await found) ?? health
        } catch {
            model.handle(error)
            self.error = error.localizedDescription
        }
    }
}

private struct AgentRef: Identifiable { let id: String }

/// A profile's row: its dot, its name, who signs in to it, and how it was last found.
private struct ProfileRow: View {
    let profile: ProfileChoice
    let current: Bool
    let health: ProfileHealth?

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            if let color = profile.color { ProfileDot(color: color) }
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).lineLimit(1)
                Text([profile.who, profile.isolated ? "Isolated" : nil, current ? "New Terminals" : nil].compactMap { $0 }.joined(separator: " · "))
                    .mono(12).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            if let health, health.status != "unknown" { HealthWord(health: health) }
        }
    }
}

private struct HealthWord: View {
    let health: ProfileHealth
    var body: some View {
        Text(health.word).mono(12)
            .foregroundStyle(health.status == "healthy" ? Color.secondary : health.status == "warning" ? Theme.waiting : Theme.failed)
    }
}

// MARK: - A profile

/// One profile's page: what is done to it, each a row; the dangerous ones asked once more.
struct ProfileDetailView: View {
    let agent: String
    let id: String
    @Environment(AppModel.self) private var model
    @State private var all: [String: ProfileChoices] = [:]
    @State private var health: ProfileHealth?
    @State private var name = ""
    @State private var baseUrl = ""
    @State private var modelName = ""
    @State private var key = ""
    @State private var busy = false
    @State private var error: String?
    @State private var confirmDelete = false
    @State private var isolating = false
    @Environment(\.dismiss) private var dismiss

    private var list: ProfileChoices? { all[agent] }
    private var profile: ProfileChoice? { list?.profiles.first { $0.id == id } }

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            if let profile {
                Section {
                    LabeledContent("Account") { Text(profile.who).mono(13).foregroundStyle(.secondary).lineLimit(1) }
                    LabeledContent("Health") {
                        if let health { HealthWord(health: health) } else { Text("Unknown").mono(12).foregroundStyle(.secondary) }
                    }
                    if let health, !health.message.isEmpty, health.status != "healthy" { Text(health.message).font(.footnote).foregroundStyle(Theme.waiting) }
                    Button("Check Now") { run { api in health = try await api.checkProfileHealth(agent: agent, id: id) } }.disabled(busy)
                    if let list, list.several, list.current != id {
                        Button("Use for New Terminals") { run { all = try await $0.setCurrentProfile(agent: agent, id: id) } }.disabled(busy)
                    }
                }
                if !profile.isDefault {
                    Section {
                        LabeledContent("Name") {
                            TextField("Name", text: $name).multilineTextAlignment(.trailing).onSubmit(rename)
                        }
                        Picker("Color", selection: Binding(get: { profile.color ?? .violet }, set: { color in run { all = try await $0.setProfileColor(agent: agent, id: id, color: color) } })) {
                            ForEach(ProfileColor.allCases, id: \.self) { color in Text(color.rawValue.capitalized).tag(color) }
                        }
                        if name.trimmingCharacters(in: .whitespaces) != profile.name { Button("Rename", action: rename).disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty) }
                    } header: { SectionLabel("Profile") }
                }
                if profile.paysByKey {
                    Section {
                        LabeledContent("Base URL") {
                            TextField("Base URL", text: $baseUrl, prompt: Text("Vendor’s Own")).code(13).multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        }
                        LabeledContent("Model") {
                            TextField("Model", text: $modelName, prompt: Text("Default")).code(13).multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                        }
                        LabeledContent("API Key") {
                            SecureField("API Key", text: $key, prompt: Text("Kept")).multilineTextAlignment(.trailing)
                        }
                        Button("Save") { saveApi() }.disabled(busy)
                    } header: { SectionLabel("API Key") }
                }
                Section {
                    if !profile.isDefault {
                        NavigationLink(value: SettingsRoute.proxy(.profile(agent: agent, profile: profile))) {
                            LabeledContent("Proxy") { Text(profile.way).mono(13).lineLimit(1) }
                        }
                    }
                    NavigationLink(value: SettingsRoute.addons(agent: agent, id: id)) { Text("Add-Ons") }
                }
                if !profile.isDefault {
                    Section {
                        if agent == "codex", !profile.isolated { Button("Make Independent…") { isolating = true }.disabled(busy) }
                        Button("Delete…", role: .destructive) { confirmDelete = true }.disabled(busy)
                    }
                }
            }
        }
        .navigationTitle(profile?.name ?? "Profile")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if busy { ToolbarItem(placement: .topBarTrailing) { ProgressView() } } }
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("删除「\(profile?.name ?? "")」？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { run { all = try await $0.deleteProfile(agent: agent, id: id); dismiss() } }
        }
        .sheet(isPresented: $isolating) {
            CodexIsolateSheet(id: id, name: profile?.name ?? "") { all = $0 }
        }
    }

    private func load() async {
        guard let api = model.api else {
            #if DEBUG
            show(DemoData.profiles)
            #endif
            return
        }
        do {
            show(try await api.profiles())
            health = (try? await api.profileHealth())?["\(agent).\(id)"] ?? health
        } catch {
            model.handle(error)
            self.error = error.localizedDescription
        }
    }

    private func show(_ agents: [String: ProfileChoices]) {
        all = agents
        guard let profile else { return }
        name = profile.name
        baseUrl = profile.baseUrl ?? ""
        modelName = profile.model ?? ""
    }

    private func rename() {
        let said = name.trimmingCharacters(in: .whitespaces)
        guard !said.isEmpty, said != profile?.name else { return }
        run { all = try await $0.renameProfile(agent: agent, id: id, name: said) }
    }

    private func saveApi() {
        let typedKey = key.trimmingCharacters(in: .whitespacesAndNewlines), base = baseUrl.trimmingCharacters(in: .whitespaces), chosen = modelName.trimmingCharacters(in: .whitespaces)
        run { api in
            // A new key is sealed by the Mac under its own vault key: the ciphertext is what is sent and kept.
            let sealed = typedKey.isEmpty ? nil : try await api.vaultSeal(typedKey)
            all = try await api.setProfileApi(agent: agent, id: id, key: sealed, baseUrl: base.isEmpty ? nil : base, model: chosen.isEmpty ? nil : chosen)
            key = ""
            show(all)
        }
    }

    /// One call to the Mac; what went wrong is said.
    private func run(_ work: @escaping (AgentSwitchAPI) async throws -> Void) {
        guard !busy, let api = model.api else { return }
        busy = true
        Task {
            do { try await work(api); error = nil }
            catch APIError.http(status: 404, message: _) { error = "这台 Mac 上的 AgentSwitch 还不能从手机管理配置：在 Mac 上更新 AgentSwitch。" }
            catch { model.handle(error); self.error = error.localizedDescription }
            busy = false
        }
    }
}

// MARK: - A new profile

/// A new profile: its name and how it signs in. One that pays by a key is given the key here (sealed by the Mac); one
/// that signs in with an account is signed in where a terminal is first opened under it.
struct NewProfileSheet: View {
    let agent: String
    let kinds: [String]
    let done: ([String: ProfileChoices]) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var kind = "subscription"
    @State private var key = ""
    @State private var baseUrl = ""
    @State private var modelName = ""
    @State private var copyOptions: [String] = []
    @State private var copies: Set<String> = []
    @State private var busy = false
    @State private var error: String?

    private var byKey: Bool { kind == "api" }

    var body: some View {
        NavigationStack {
            LookForm {
                if let error { Section { ErrorText(message: $error).id(error) } }
                Section {
                    TextField("Name", text: $name)
                    if kinds.count > 1 {
                        Picker("Sign In With", selection: $kind) {
                            Text("Account").tag("subscription")
                            Text("API Key").tag("api")
                        }
                        .pickerStyle(.segmented)
                    }
                }
                if byKey {
                    Section {
                        SecureField("API Key", text: $key)
                        TextField("Base URL", text: $baseUrl, prompt: Text("Vendor’s Own")).code(13).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        TextField("Model", text: $modelName, prompt: Text("Default")).code(13).textInputAutocapitalization(.never).autocorrectionDisabled()
                    } header: { SectionLabel("API Key") }
                }
                if agent == "codex", !copyOptions.isEmpty {
                    Section {
                        ForEach(copyOptions, id: \.self) { item in
                            Toggle(item, isOn: Binding(get: { copies.contains(item) }, set: { if $0 { copies.insert(item) } else { copies.remove(item) } }))
                        }
                    } header: { SectionLabel("Copy from Default") }
                }
            }
            .navigationTitle("New Profile · \(ModelName.harness(agent))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else { Button("Create", action: create).disabled(!ready) }
                }
            }
            .task {
                if kinds.count == 1 { kind = kinds[0] }
                if agent == "codex", let api = model.api { copyOptions = (try? await api.codexCopyOptions()) ?? [] }
            }
        }
    }

    private var ready: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && (!byKey || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func create() {
        guard let api = model.api, ready else { return }
        busy = true
        let typed = (name: name.trimmingCharacters(in: .whitespaces), key: key.trimmingCharacters(in: .whitespacesAndNewlines),
                     base: baseUrl.trimmingCharacters(in: .whitespaces), model: modelName.trimmingCharacters(in: .whitespaces))
        let chosen = agent == "codex" ? copyOptions.filter(copies.contains) : nil
        Task {
            do {
                let sealed = byKey ? try await api.vaultSeal(typed.key) : nil
                done(try await api.createProfile(agent: agent, name: typed.name, key: sealed, baseUrl: typed.base.isEmpty ? nil : typed.base, model: typed.model.isEmpty ? nil : typed.model, copyCodex: chosen))
                dismiss()
            } catch { model.handle(error); self.error = error.localizedDescription }
            busy = false
        }
    }
}

// MARK: - Make Independent

/// A Codex profile given a folder of its own: what of the Mac's own Codex it takes a copy of — all of it unless
/// unticked, so nothing it uses goes missing. While terminals run under it, they can be ended with it.
struct CodexIsolateSheet: View {
    let id: String
    let name: String
    let done: ([String: ProfileChoices]) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var options: [String]?
    @State private var carry: Set<String> = []
    @State private var busy = false
    @State private var error: String?
    @State private var inUse = false

    var body: some View {
        NavigationStack {
            LookForm {
                if let error { Section { ErrorText(message: $error).id(error) } }
                Section {
                    if let options {
                        ForEach(options, id: \.self) { item in
                            Toggle(item, isOn: Binding(get: { carry.contains(item) }, set: { if $0 { carry.insert(item) } else { carry.remove(item) } }))
                        }
                    } else {
                        ProgressView()
                    }
                } header: { SectionLabel("Copy from Default") }
                if inUse { Section { Button("End Terminals and Make Independent") { go(endTerminals: true) }.disabled(busy) } }
            }
            .navigationTitle("Make Independent · \(name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else { Button("Make Independent") { go(endTerminals: false) }.disabled(options == nil) }
                }
            }
            .task {
                guard let api = model.api else { options = ["config.toml", "AGENTS.md", "skills", "rules", "prompts", "plugins"]; carry = Set(options!); return }
                let got = (try? await api.codexCopyOptions()) ?? []
                options = got
                carry = Set(got)
            }
        }
    }

    private func go(endTerminals: Bool) {
        guard let api = model.api else { return }
        let chosen = (options ?? []).filter(carry.contains)
        busy = true
        Task {
            do { done(try await api.isolateCodexProfile(id: id, carry: chosen, endTerminals: endTerminals)); dismiss() }
            catch {
                if case APIError.http(status: 409, message: _) = error { inUse = true }
                model.handle(error)
                self.error = error.localizedDescription
            }
            busy = false
        }
    }
}

// MARK: - Add-Ons

/// What a profile has installed, a section a kind: an MCP server switched on and off, a server or a skill removed
/// (asked once). One that is `Default`'s, linked, is changed there; a plugin by the agent's own `/plugin`.
struct ProfileAddonsView: View {
    let agent: String
    let id: String
    @Environment(AppModel.self) private var model
    @State private var data: ProfileAddons?
    @State private var busy = false
    @State private var error: String?
    @State private var removing: ProfileAddon?

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            if let data {
                ForEach(data.kinds, id: \.self) { kind in
                    let rows = data.items(of: id).filter { $0.kind == kind }
                    Section {
                        if rows.isEmpty { Text("None").foregroundStyle(.secondary) }
                        ForEach(rows) { item in row(item) }
                    } header: {
                        SectionLabel(ProfileAddons.title(kind))
                    }
                }
            } else {
                Section { ProgressView() }
            }
        }
        .navigationTitle("Add-Ons")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if busy { ToolbarItem(placement: .topBarTrailing) { ProgressView() } } }
        .task { await load() }
        .refreshable { await load() }
        .confirmationDialog("移除「\(removing?.name ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) { if let item = removing { remove(item) } }
        }
    }

    @ViewBuilder
    private func row(_ item: ProfileAddon) -> some View {
        let changeable = !item.shared && item.kind != "plugins"
        HStack(spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).code(14).strikethrough(!item.isOn).lineLimit(1)
                if let line = item.about ?? item.command, !line.isEmpty { Text(line).font(.footnote).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: Theme.Space.s)
            if item.shared { Text("Shared").mono(12).foregroundStyle(Theme.waiting) }
            if item.kind == "mcp", !item.shared {
                Toggle("On", isOn: Binding(get: { item.isOn }, set: { on in run { try await $0.switchAddonServer(agent: agent, name: item.name, on: on, profiles: [id]) } }))
                    .labelsHidden().disabled(busy)
            }
        }
        .swipeActions {
            if changeable { Button("Remove", role: .destructive) { removing = item } }
        }
    }

    private func load() async {
        guard let api = model.api else { return }
        do { data = try await api.profileAddons(agent: agent) }
        catch APIError.http(status: 404, message: _) { error = "这台 Mac 上的 AgentSwitch 还不能从手机看 Add-Ons：在 Mac 上更新 AgentSwitch。" }
        catch { model.handle(error); self.error = error.localizedDescription }
    }

    private func remove(_ item: ProfileAddon) {
        removing = nil
        run { api in
            item.kind == "mcp" ? try await api.removeAddonServer(agent: agent, name: item.name, profiles: [id])
                : try await api.removeAddonFile(agent: agent, kind: item.kind, name: item.name, profiles: [id])
        }
    }

    /// A change under this profile; a refusal there is said, and the list read again.
    private func run(_ work: @escaping (AgentSwitchAPI) async throws -> [AddonResult]) {
        guard !busy, let api = model.api else { return }
        busy = true
        Task {
            do {
                let results = try await work(api)
                error = results.first { !$0.ok }.map { $0.said.isEmpty ? "没有改成。" : $0.said }
            } catch { model.handle(error); self.error = error.localizedDescription }
            await load()
            busy = false
        }
    }
}
