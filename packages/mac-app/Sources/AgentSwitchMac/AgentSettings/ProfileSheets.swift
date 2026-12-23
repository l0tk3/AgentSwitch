import AgentSwitchMacCore
import AppKit
import SwiftUI

/// An agent as Settings knows it (docs/profiles-v0.md §3): the four CLIs 设置 › Agents installs and updates
/// (`AgentCLI`, agents-v0), and Grok — which runs in AgentSwitch's terminals and so has profiles, but is not one of the
/// four this page installs. The raw value (`id`) is the daemon's name for it.
struct ProfileAgent: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    init(id: String, title: String) { self.id = id; self.title = title }
    init(_ cli: AgentCLI) { self.init(id: cli.rawValue, title: cli.title) }
    var isClaude: Bool { id == "claude-code" }
    var isCodex: Bool { id == "codex" }
    var isAgy: Bool { id == "agy" }
    static let claude = ProfileAgent(AgentCLI.claude)
    static let codex = ProfileAgent(AgentCLI.codex)
    static let opencode = ProfileAgent(AgentCLI.opencode)
    static let pi = ProfileAgent(AgentCLI.pi)
    /// Grok runs in AgentSwitch's terminals (docs/terminal-v0.md §3) but is not installed or updated by Agents.
    static let grok = ProfileAgent(id: "grok", title: "Grok")
    /// Antigravity CLI: its Google sign-in is in the Mac's keychain, one for the Mac, so `Default` is the only account;
    /// more profiles pay by a Gemini API key (the daemon's `kinds` is `api` alone: no Account / API Key choice).
    /// Whether New Profile… is offered is the daemon's `creatable`, as for every agent (user #562).
    static let agy = ProfileAgent(id: "agy", title: "Antigravity")
    /// The page's agents, in order: the ones Agents looks after, then Grok and agy.
    static let shown: [ProfileAgent] = AgentCLI.allCases.map(ProfileAgent.init) + [.grok, .agy]
    static func named(_ id: String) -> ProfileAgent { shown.first { $0.id == id } ?? ProfileAgent(id: id, title: id) }
}

struct CodexAuthSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.dismiss) private var dismiss
    let profile: AgentProfile
    let done: ([String: AgentProfiles]) -> Void
    @State private var content = ""
    @State private var problem: String?
    @State private var busy = false
    /// The service refused it while Codex terminals run under the profile: they can be ended with the save.
    @State private var inUse = false

    private func save(endTerminals: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do { let result = try await profileClient.setCodexAuth(id: profile.id, content: content, endTerminals: endTerminals); content = ""; done(result); dismiss() }
            catch {
                if case DaemonError.http(status: 409, _) = error { inUse = true }
                problem = error.localizedDescription
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("auth.json · \(profile.name)").font(.headline)
            Text(profile.isDefault ? "Replaces ~/.codex/auth.json. New terminals sign in with what is in the file" : "Replaces auth.json in this profile’s own folder. It then signs in with what is in the file, not with an API key it had")
                .font(.callout).foregroundStyle(.secondary)
            TextEditor(text: $content).font(.system(.body, design: .monospaced))
                .frame(height: 230).border(Color.secondary.opacity(0.3))
                .accessibilityLabel("auth.json content")
            if let problem { SaidText(problem).foregroundStyle(.red).font(.callout) }
            HStack {
                Button("Cancel") { content = ""; dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Spacer()
                let empty = content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if inUse { Button("End Terminals and Save") { save(endTerminals: true) }.disabled(busy || empty) }
                Button(busy ? "Saving…" : "Save") { save(endTerminals: false) }.keyboardShortcut(.defaultAction).disabled(busy || empty)
            }
        }.padding(20).frame(width: 580)
    }
}

/// A Codex profile given a folder of its own (docs/profiles-v0.md, user #858): what of the Mac's own Codex it takes a
/// copy of (all, unless unticked: nothing it uses now goes missing), its threads moved into its own sessions. Asked
/// once; while terminals run under it, they can be ended with it.
struct CodexIsolateSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.dismiss) private var dismiss
    let profile: AgentProfile
    let done: ([String: AgentProfiles]) -> Void
    @State private var options: [String]?
    @State private var carry: Set<String> = []
    @State private var problem: String?
    @State private var busy = false
    @State private var inUse = false

    private func go(endTerminals: Bool) {
        let client = profileClient, chosen = (options ?? []).filter(carry.contains)
        busy = true
        problem = nil
        Task {
            defer { busy = false }
            do { done(try await client.isolateCodexProfile(id: profile.id, carry: chosen, endTerminals: endTerminals).agents); dismiss() }
            catch {
                if case DaemonError.http(status: 409, _) = error { inUse = true }
                problem = (error as? DaemonError)?.reason ?? error.localizedDescription
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Make Independent · \(profile.name)").font(.headline)
            Text("Copy from Default").font(.callout.weight(.semibold))
            if let options {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(options, id: \.self) { item in
                        Toggle(item, isOn: Binding(get: { carry.contains(item) }, set: { if $0 { carry.insert(item) } else { carry.remove(item) } }))
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if let problem { SaidText(problem).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                if inUse { Button("End Terminals and Make Independent") { go(endTerminals: true) }.disabled(busy || options == nil) }
                Button("Make Independent") { go(endTerminals: false) }.keyboardShortcut(.defaultAction).disabled(busy || options == nil)
            }
        }
        .padding(20).frame(width: 520)
        .task {
            let got = (try? await profileClient.codexProfileCopyOptions()) ?? []
            options = got
            carry = Set(got)
        }
    }
}

/// The profile whose proxy is being set.
/// `Continue Terminals As`: the agent, the profile its terminals are under now, the one they go on under.
struct ProfileContinueAsTarget: Identifiable {
    let agent: ProfileAgent
    let from: AgentProfile
    let to: AgentProfile
    var id: String { "\(agent.id)/\(from.id)/\(to.id)" }
}

struct ProfileProxyTarget: Identifiable {
    let agent: ProfileAgent
    let profile: AgentProfile
    var id: String { "\(agent.id)/\(profile.id)" }
}

/// A profile's own proxy (docs/profiles-v0.md §4): its address, a user name, a password — sealed by this Mac's gate for
/// the proxy's own host before anything is sent, as the browser's is. Applied, it is checked at once: where it lets
/// traffic out is shown, or why it let nothing out (it is kept all the same: it may be down for now).
struct ProfileProxySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.dismiss) private var dismiss
    let agent: ProfileAgent
    let profile: AgentProfile
    let done: ([String: AgentProfiles]) -> Void
    @State private var draft: BrowserProxyDraft
    @State private var exit: ProfileExit?
    @State private var problem: String?
    @State private var busy = false
    /// Its `Direct` rules (docs/profiles-v0.md §4.3), saved as each one is added or removed; the one being typed.
    @State private var direct: [String]
    @State private var adding = ""
    @State private var directProblem: String?

    init(agent: ProfileAgent, profile: AgentProfile, problem: String? = nil, done: @escaping ([String: AgentProfiles]) -> Void) {
        self.agent = agent
        self.profile = profile
        self.done = done
        _direct = State(initialValue: profile.direct ?? ProfileDirect.defaults)
        _draft = State(initialValue: BrowserProxyDraft(profile.proxy))
        _exit = State(initialValue: profile.exit)
        _problem = State(initialValue: problem)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(profile.name) · Proxy").font(.headline)
            Text("Terminals under this profile, the commands run in them and its own browser go out through this proxy. This Mac’s own addresses do not. The proxy is checked before a terminal opens: if it is down the terminal does not open, and nothing goes out directly instead. You can paste a whole address (http://user:pass@host:port) into Server. The password is encrypted before it is saved")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Server", text: $draft.server, prompt: Text("http://user:pass@host:port"))
                    // A whole proxy pasted in is taken apart at once: its name and password go to their own fields.
                    // (Typed letter by letter it is left alone until `Apply`, so nothing moves under the cursor.)
                    .onChange(of: draft.server) { old, new in
                        let parted = draft.split()
                        if new.count - old.count > 1, parted != draft, parted.username != draft.username || parted.password != draft.password { draft = parted }
                    }
                TextField("User Name", text: $draft.username)
                SecureField("Password", text: $draft.password, prompt: Text(profile.proxy?.sealed == true ? "Kept" : ""))
                if let exit { LabeledContent("Exit") { Text(exit.text).monospacedDigit().textSelection(.enabled) } }
            }
            .formStyle(.columns)
            if let said = draft.split().problem ?? problem { SaidText(said).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if profile.direct != nil { directRules }
            HStack {
                Button("No Proxy") { apply(nil) }.disabled(busy || profile.proxy == nil)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply & Check") { draft = draft.split(); apply(draft) }.keyboardShortcut(.defaultAction).disabled(busy || !draft.split().canApply)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// `Direct`: what is reached straight, past the proxy — one rule a line, each removable; a new one added with Return
    /// or `Add`; `Reset` brings back the default (NetBird).
    private var directRules: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Direct").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Reset") { saveDirect(nil) }.controlSize(.small).disabled(busy || direct == ProfileDirect.defaults)
            }
            VStack(spacing: 0) {
                ForEach(Array(direct.enumerated()), id: \.element) { index, rule in
                    if index > 0 { Divider() }
                    HStack {
                        Text(rule).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Spacer()
                        Button { saveDirect(direct.filter { $0 != rule }) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove").disabled(busy)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                }
                if !direct.isEmpty { Divider() }
                HStack {
                    TextField("Add", text: $adding, prompt: Text("*.example.com, 10.0.0.0/8")).textFieldStyle(.plain)
                        .onSubmit(addDirect)
                    Button("Add", action: addDirect).controlSize(.small).disabled(busy || ProfileDirect.rule(adding) == nil)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
            if let said = directProblem { SaidText(said).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func addDirect() {
        guard let rule = ProfileDirect.rule(adding) else {
            if !adding.trimmingCharacters(in: .whitespaces).isEmpty { directProblem = "Not a rule for Direct: \(adding.trimmingCharacters(in: .whitespaces))" }
            return
        }
        guard !direct.contains(rule) else { adding = ""; return }
        saveDirect(direct + [rule]) { adding = "" }
    }

    /// The rules from now on (nil: the default); they count at the browser's and the terminals' next request.
    private func saveDirect(_ rules: [String]?, then: @escaping () -> Void = {}) {
        let client = profileClient, agent = agent.id, id = profile.id
        busy = true
        directProblem = nil
        Task {
            do {
                let agents = try await client.setProfileDirect(agent: agent, id: id, rules: rules)
                done(agents)
                direct = agents[agent]?.profiles.first { $0.id == id }?.direct ?? rules ?? ProfileDirect.defaults
                then()
            } catch { directProblem = ProfileDirect.problem(error) ?? (error as? DaemonError)?.reason ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            busy = false
        }
    }

    /// The proxy set (nil: none) and checked. With a problem the sheet stays, saying it; without, the exit is shown and
    /// the sheet stays for it to be read (nil closes).
    private func apply(_ draft: BrowserProxyDraft?) {
        let client = profileClient, agent = agent.id, id = profile.id, current = profile.proxy
        busy = true
        problem = nil
        Task {
            do {
                var request: BrowserProxyRequest?
                if let draft, let site = BrowserIdentityText.proxySite(draft.server) {
                    var ciphertext: String?
                    if !draft.password.isEmpty { ciphertext = try await model.sealProfile(GateSealRequest(label: "profile/proxy", sites: site, value: draft.password), on: profileNodeID) }
                    request = draft.request(ciphertext: ciphertext, current: current)
                }
                let reply = try await client.setProfileProxy(agent: agent, id: id, proxy: request)
                done(reply.agents)
                exit = reply.agents[agent]?.profiles.first { $0.id == id }?.exit
                problem = reply.problem
                self.draft.password = ""
                if request == nil { dismiss() }
            } catch { problem = (error as? DaemonError)?.reason ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            busy = false
        }
    }
}

/// A profile's claude.ai session key (docs/profiles-v0.md §3.4): sealed by this Mac's gate for claude.ai before anything
/// is sent, kept by the service as a ciphertext, and put into the profile's own browser as claude.ai's sign-in cookie.
struct ProfileSessionKeySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.dismiss) private var dismiss
    let agent: ProfileAgent
    let profile: AgentProfile
    let done: ([String: AgentProfiles]) -> Void
    @State private var key = ""
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(profile.name) · Session Key").font(.headline)
            Text("The sign-in of the claude.ai website (it starts with sk-ant-sid). It is put into this profile’s own browser, which is then signed in to claude.ai. /login in a terminal under this profile opens there too, so one click authorizes it. The key is encrypted before it is saved and is not shown again. A sign-in the browser already has is not replaced")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                SecureField("Session Key", text: $key, prompt: Text(profile.hasSessionKey ? "Kept" : "sk-ant-sid…"))
            }
            .formStyle(.columns)
            if let said = SessionKeyText.problem(key) ?? problem { SaidText(said).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Remove") { apply(nil) }.disabled(busy || !profile.hasSessionKey)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { apply(SessionKeyText.cleaned(key)) }.keyboardShortcut(.defaultAction).disabled(busy || !SessionKeyText.valid(key))
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// The key sealed and kept (nil: forgotten). The sheet closes when the service has taken it; it stays, saying why,
    /// when it has not.
    private func apply(_ value: String?) {
        let client = profileClient, agent = agent.id, id = profile.id
        busy = true
        problem = nil
        Task {
            do {
                var ciphertext: String?
                if let value { ciphertext = try await model.sealProfile(GateSealRequest(label: "profile/session-key", sites: SessionKeyText.site, value: value), on: profileNodeID) }
                done(try await client.setProfileSessionKey(agent: agent, id: id, ciphertext: ciphertext))
                key = ""
                dismiss()
            } catch { problem = (error as? DaemonError)?.reason ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            busy = false
        }
    }
}

/// A profile's name, changed (docs/profiles-v0.md §3.3): the same rules as when it is made.
struct ProfileRenameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.dismiss) private var dismiss
    let agent: ProfileAgent
    let profile: AgentProfile
    let done: ([String: AgentProfiles]) -> Void
    @State private var name: String
    @State private var problem: String?
    @State private var busy = false

    init(agent: ProfileAgent, profile: AgentProfile, done: @escaping ([String: AgentProfiles]) -> Void) {
        self.agent = agent
        self.profile = profile
        self.done = done
        _name = State(initialValue: profile.name)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }
    private var ready: Bool { !trimmed.isEmpty && trimmed != profile.name }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename \(profile.name)").font(.headline)
            Form { TextField("Name", text: $name) }.formStyle(.columns)
            if let problem { SaidText(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename", action: save).keyboardShortcut(.defaultAction).disabled(busy || !ready)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func save() {
        let client = profileClient, agent = agent.id, id = profile.id, name = trimmed
        busy = true
        problem = nil
        Task {
            do { done(try await client.renameProfile(agent: agent, id: id, name: name)); dismiss() }
            catch { problem = (error as? DaemonError)?.reason ?? error.localizedDescription }
            busy = false
        }
    }
}

/// A new profile (docs/profiles-v0.md §3, §3.6): its name, and how it signs in — with an account (it starts at the
/// agent's own sign-in), or by a key, which is sealed by this Mac's gate for the address it is sent to before anything
/// is sent. Only the ways the service offers for this agent are shown.
struct ProfileNewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    private var profileClient: DaemonClient { model.client(on: profileNodeID) }
    @Environment(\.dismiss) private var dismiss
    let agent: ProfileAgent
    let kinds: [String]
    let done: ([String: AgentProfiles]) -> Void
    @State private var kind: String
    @State private var draft = ApiKeyDraft()
    @State private var problem: String?
    @State private var busy = false
    /// Claude Code's telemetry under it (docs/profiles-v0.md §3.7); off unless asked for (2026-11-22).
    @State private var telemetry = false
    @State private var copies = ClaudeProfileCopies()
    /// A Codex account profile (it has a folder all its own): what of `Default` there is to copy, and what was picked.
    @State private var codexOptions: [String] = []
    @State private var codexCopies: Set<String> = []
    @State private var copyOptions: ClaudeProfileCopyOptions?
    @State private var copyProblem: String?
    @State private var loadingCopies = false

    init(agent: ProfileAgent, kinds: [String], done: @escaping ([String: AgentProfiles]) -> Void) {
        self.agent = agent
        self.kinds = kinds
        self.done = done
        _kind = State(initialValue: kinds.first ?? "subscription")
    }

    private var byKey: Bool { kind == "api" }
    private var ready: Bool {
        if agent.isClaude && copyOptions == nil { return false }
        return byKey ? draft.canSave(agent: agent.id, new: true) : !draft.name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New \(agent.title) Profile").font(.headline)
            Form {
                TextField("Name", text: $draft.name)
                if kinds.count > 1 {
                    Picker("Sign In With", selection: $kind) {
                        Text("Account").tag("subscription")
                        Text("API Key").tag("api")
                    }
                    .pickerStyle(.segmented)
                }
                if byKey { ApiKeyFields(agent: agent, draft: $draft, kept: false) }
                if agent.isClaude {
                    Toggle("Telemetry", isOn: $telemetry)
                        .help("Off: terminals under this profile are opened with DISABLE_TELEMETRY=1, and Claude Code sends no usage statistics. You can change it later on the profile’s page")
                }
            }
            .formStyle(.columns)
            if agent.isClaude { copyChoices }
            // Codex's profiles that pay by a key have a folder of their own too (user #858): the same choices.
            if agent.isCodex, !codexOptions.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Copy from Default").font(.callout.weight(.semibold))
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(codexOptions, id: \.self) { item in
                            Toggle(item, isOn: Binding(get: { codexCopies.contains(item) }, set: { if $0 { codexCopies.insert(item) } else { codexCopies.remove(item) } }))
                        }
                    }
                }
            }
            if let said = (byKey ? draft.problem(agent: agent.id) : nil) ?? problem { SaidText(said).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create", action: create).keyboardShortcut(.defaultAction).disabled(busy || !ready)
            }
        }
        .padding(20)
        .frame(width: 540)
        .task {
            if agent.isClaude { await loadCopies() }
            if agent.isCodex { codexOptions = (try? await profileClient.codexProfileCopyOptions()) ?? [] }
        }
    }

    private var copyChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Copy from Default").font(.callout.weight(.semibold))
            if let options = copyOptions {
                ProfileCopyChoices(options: options, selection: $copies)
                if !copies.mcpServers.isEmpty { ProfileCopyMCPNote() }
            } else if let copyProblem {
                SaidText(copyProblem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                Button("Retry") { Task { await loadCopies() } }.disabled(loadingCopies)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func loadCopies() async {
        loadingCopies = true
        copyProblem = nil
        defer { loadingCopies = false }
        do { copyOptions = try await profileClient.claudeProfileCopyOptions() }
        catch { copyProblem = "Couldn’t read what can be copied from Default: " + ((error as? DaemonError)?.reason ?? error.localizedDescription) }
    }

    private func create() {
        let client = profileClient, agent = agent.id, draft = draft, byKey = byKey, telemetry = telemetry
        let name = draft.name.trimmingCharacters(in: .whitespaces)
        // Only Claude Code's telemetry is the service's to turn off; another agent is sent no word of it (its own, left
        // as the agent has it).
        let asked = agent == "claude-code" ? telemetry : nil
        let selection = agent == "claude-code" ? copies : nil
        busy = true
        problem = nil
        Task {
            do {
                if byKey, let site = draft.site(agent: agent) {
                    let ciphertext = try await model.sealProfile(GateSealRequest(label: "profile/api-key", sites: site, value: draft.cleanKey), on: profileNodeID)
                    done(try await client.createKeyProfile(agent: agent, name: name, ciphertext: ciphertext, baseUrl: draft.cleanBaseUrl, model: draft.cleanModel, wire: draft.wire(for: agent), telemetry: asked, copyFromDefault: selection,
                                                           copyCodex: agent == "codex" ? codexOptions.filter(codexCopies.contains) : nil))
                } else {
                    done(try await client.createProfile(agent: agent, name: name, telemetry: asked, copyFromDefault: selection, copyCodex: agent == "codex" ? codexOptions.filter(codexCopies.contains) : nil))
                }
                dismiss()
            } catch { problem = (error as? DaemonError)?.reason ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            busy = false
        }
    }
}

/// The fields of a profile that pays by a key: the API its address speaks (the agents that speak any), the address, the
/// key, the model. In a sheet's form; `inPlace`, on the profile's own page.
struct ApiKeyFields: View {
    let agent: ProfileAgent
    @Binding var draft: ApiKeyDraft
    /// It has a key already: the field may stay empty.
    let kept: Bool
    /// The profile whose key is kept (`API Key…`); nil for a new one.
    var profileID: String? = nil
    var inPlace = false
    @Environment(AppModel.self) private var model
    @Environment(\.profileNodeID) private var profileNodeID
    @Environment(\.interfaceLook) private var look
    /// What `POST /profiles/models` offered for what is typed; nil until asked.
    @State private var offered: [String]?
    @State private var listing = false
    @State private var listProblem: String?
    /// It has a list, or keeps none: a model can be typed. False: it did not take the key, or is not there.
    @State private var listFailed = false
    /// The address was corrected to the one the list came from (`/v1` added, user #836): said once, beside the list.
    @State private var corrected = false
    /// The address is being set from the answer: the change is not a new address to clear the list for.
    @State private var settingAddress = false

    /// Antigravity takes its own model ids under a key (`gemini-4-neon-high`), not the address's names.
    private var modelPrompt: String { ApiKeyDraft.needsModel(agent.id) ? "Required" : agent.id == "agy" ? "Optional · An Antigravity Model ID" : "Optional" }
    private var addressPrompt: String { ApiKeyDraft.home(agent.id) ?? "https://relay.example.com/v1" }
    /// Something to ask the address with: a key typed, or the one kept while the site stays.
    private var canList: Bool {
        guard draft.problem(agent: agent.id) == nil, draft.site(agent: agent.id) != nil else { return false }
        return !draft.cleanKey.isEmpty || profileID != nil
    }

    var body: some View {
        Group {
            if inPlace {
                VStack(alignment: .leading, spacing: 8) {
                    if ApiWire.asked(agent.id) { SettingsField("API Type") { wires } }
                    SettingsField("Base URL") { address.settingsFieldBox() }
                    SettingsField("API Key") { key.settingsFieldBox() }
                    SettingsField("Model") { models }
                }
            } else {
                if ApiWire.asked(agent.id) { LabeledContent("API Type") { wires } }
                address
                key
                LabeledContent("Model") { models }
            }
        }
        .onChange(of: draft.baseUrl) { if settingAddress { settingAddress = false } else { forget(); corrected = false } }
        .onChange(of: draft.key) { forget() }
        .onChange(of: draft.wire) { forget() }
    }

    /// What was listed was for another address, key or API.
    private func forget() { offered = nil; listProblem = nil }

    private var wires: some View {
        SettingsSegments(name: "API Type", options: ApiWire.allCases.map { ($0.title, $0) }, selection: $draft.wire)
    }

    private var address: some View {
        TextField("Base URL", text: $draft.baseUrl, prompt: Text(addressPrompt))
            .help(agent.id == "agy" ? "An address that speaks the Gemini API. Empty: Google’s own" : "")
    }

    private var key: some View { SecureField("API Key", text: $draft.key, prompt: Text(kept ? "Kept" : "")) }

    @ViewBuilder private var modelField: some View {
        let field = TextField("Model", text: $draft.model, prompt: Text(modelPrompt))
        if inPlace { field.settingsFieldBox() } else { field.labelsHidden() }
    }

    private var models: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                modelField
                if let offered, !offered.isEmpty {
                    Menu {
                        ForEach(offered, id: \.self) { id in Button(id) { draft.model = id } }.menuItemStyle()
                    } label: {
                        if look.isClassic || !inPlace { Image(systemName: "chevron.up.chevron.down") } else { PixelMenuLabel(icon: .chevronDown, size: NSSize(width: 22, height: 22)) }
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Choose Model").accessibilityLabel("Choose Model")
                }
                Button(listing ? "Listing…" : "List Models", action: list).controlSize(.small).disabled(listing || !canList)
                    .help(agent.id == "agy" ? "Asks the address once with this key, and lists the model IDs Antigravity takes with a key" : "Asks the address once with this key which models it has. Nothing is generated")
            }
            if let listProblem { SaidText(listProblem).font(.caption).foregroundStyle(listFailed ? Color.failed : Color.secondary).fixedSize(horizontal: false, vertical: true) }
            else if let offered, !offered.isEmpty { Text("\(offered.count) Listed\(corrected ? " · /v1 Added" : "")").font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func list() {
        let client = model.client(on: profileNodeID), agent = agent.id, draft = draft, id = profileID, node = profileNodeID
        listing = true
        listProblem = nil
        Task {
            do {
                var ciphertext: String?
                if !draft.cleanKey.isEmpty, let site = draft.site(agent: agent) {
                    ciphertext = try await model.sealProfile(GateSealRequest(label: "profile/api-key", sites: site, value: draft.cleanKey), on: node)
                }
                let answer = try await client.profileModels(agent: agent, id: id, ciphertext: ciphertext, baseUrl: draft.cleanBaseUrl, wire: draft.wire(for: agent))
                // Something else was typed while it was asked: the answer is not to that.
                guard self.draft.key == draft.key, self.draft.baseUrl == draft.baseUrl, self.draft.wire == draft.wire else { listing = false; return }
                // The list came from the address with `/v1` added: that is the address from now on.
                if let to = answer.corrected, to != draft.cleanBaseUrl { settingAddress = true; self.draft.baseUrl = to; corrected = true }
                offered = answer.models
                listProblem = answer.problem
                listFailed = answer.failed
            } catch { listFailed = true; listProblem = (error as? DaemonError)?.reason ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
            listing = false
        }
    }
}

/// A colour's swatch for a menu (a menu draws pictures, not views): a filled dot, in the colour as this appearance has it.
enum ProfileSwatch {
    static func image(_ color: ProfileColor, side: CGFloat = 10, classic: Bool = InterfaceLook.current.isClassic) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor(Color.profile(color)).setFill()
            if classic {
                NSBezierPath(ovalIn: rect).fill()
            } else {
                let inset = max(1, (side - 8) / 2)
                NSBezierPath(rect: rect.insetBy(dx: inset, dy: inset)).fill()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
