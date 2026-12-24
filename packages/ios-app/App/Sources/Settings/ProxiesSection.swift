import AgentSwitchKit
import SwiftUI

/// Whose proxy a form sets, as a place to go to from 设置.
enum ProxyTarget: Hashable {
    /// The browser everything shares.
    case browser
    /// One of an agent's profiles (including Default, audit #15).
    case profile(agent: String, profile: ProfileChoice)

    var title: String {
        switch self {
        case .browser: return "Shared Browser"
        case .profile(let agent, let profile): return profile.isDefault ? "\(ModelName.harness(agent)) · \(profile.name)" : profile.name
        }
    }
}

/// What the Mac has of proxies (docs/clash-v0.md §9, docs/profiles-v0.md §4.2, docs/browser-v0.md §7.6): Clash
/// Integration, the shared browser's proxy, and each profile's own. Nil or empty for what an older Mac keeps to
/// itself; with nothing at all the section is not shown.
struct ProxiesOverview: Equatable {
    struct Owned: Hashable, Identifiable {
        let agent: String
        let profile: ProfileChoice
        var id: String { "\(agent).\(profile.id)" }
    }

    var clash: ClashView?
    var browser: BrowserProxyState?
    var profiles: [String: ProfileChoices] = [:]

    /// Every profile (including Default, audit #15), agents in a fixed order.
    var owned: [Owned] {
        let fixed = ["claude-code", "codex", "opencode", "pi", "grok", "agy"]
        let ordered = fixed.filter { profiles[$0] != nil } + profiles.keys.filter { !fixed.contains($0) }.sorted()
        return ordered.flatMap { agent in (profiles[agent]?.profiles ?? []).map { Owned(agent: agent, profile: $0) } }
    }

    var isEmpty: Bool { clash == nil && browser == nil && owned.isEmpty }

    /// Compact summary shown on the Settings › This Mac › Proxies row.
    var summary: String {
        if let clash { return clash.word }
        if browser != nil || !owned.isEmpty { return "\(owned.count + (browser == nil ? 0 : 1))" }
        return ""
    }

    /// Read again; what does not answer keeps what was last read.
    static func load(_ api: AgentSwitchAPI, keeping last: ProxiesOverview) async -> ProxiesOverview {
        async let clash = try? api.clash()
        async let browser = try? api.browserProxy()
        async let profiles = try? api.profiles()
        let (c, b, p) = await (clash, browser, profiles)
        return ProxiesOverview(clash: c ?? last.clash, browser: b ?? last.browser, profiles: p ?? last.profiles)
    }
}

/// 设置 › Proxies: one row for Clash, one for the shared browser, one for each profile — each with where it stands
/// in a word, and behind each the page that changes it.
struct ProxiesSection: View {
    let overview: ProxiesOverview

    var body: some View {
        if let clash = overview.clash {
            Section {
                NavigationLink(value: SettingsRoute.clash) {
                    LabeledContent("Clash") { Text(clash.word).mono(13).foregroundStyle(clash.todo.isEmpty ? Color.secondary : Theme.waiting) }
                }
            } header: {
                SectionLabel("Clash")
            }
        }
        if let browser = overview.browser {
            Section {
                NavigationLink(value: SettingsRoute.proxy(.browser)) {
                    LabeledContent("Shared Browser") { Text(browser.way).mono(13).lineLimit(1) }
                }
            } header: {
                SectionLabel("Shared Browser")
            }
        }
        if !overview.owned.isEmpty {
            Section {
                ForEach(overview.owned) { item in
                    NavigationLink(value: SettingsRoute.proxy(.profile(agent: item.agent, profile: item.profile))) {
                        HStack(spacing: Theme.Space.s) {
                            if let color = item.profile.color { ProfileDot(color: color) }
                            Text(item.profile.isDefault ? "\(ModelName.harness(item.agent)) · \(item.profile.name)" : item.profile.name).lineLimit(1)
                            Spacer(minLength: Theme.Space.s)
                            Text(item.profile.way).mono(13).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            } header: {
                SectionLabel("Agent Profiles")
            }
        }
    }
}

/// A proxy's form (the Mac's `Proxy…` sheet and the Browser page's identity box, in one): where it is, who asks, the
/// password — sealed on this phone before it is sent — and where it lets traffic out.
struct ProxyFormView: View {
    let target: ProxyTarget
    @Environment(AppModel.self) private var model
    /// The Mac this page was opened on: all it asks goes there (lead #4402).
    @State private var call: MacCall?
    @State private var current: ProxySetting?
    @State private var exit: String?
    @State private var problem: String?
    @State private var restartNeeded = false
    /// The shared browser's fingerprint in a line; a profile's form has none.
    @State private var fingerprint: String?
    @State private var draft = ProxyDraft()
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        LookForm {
            if let error { Section { ErrorText(message: $error).id(error) } }
            Section {
                LabeledContent("Exit") { Text(exit ?? none).mono(13).textSelection(.enabled) }
                if let fingerprint { LabeledContent("Fingerprint") { Text(fingerprint).mono(13) } }
                if let problem { Text(problem).font(.footnote).foregroundStyle(Theme.waiting) }
                if current != nil, case .profile = target { Button("Check Exit") { checkExit() }.disabled(busy) }
            } footer: {
                Text([current == nil ? (isBrowser ? "浏览器现在直接从这台 Mac 出去" : "这个配置现在从这台 Mac 自己的出口出去") : nil,
                      fingerprint == nil ? nil : "指纹在 Mac 上更换"].compactMap { $0 }.joined(separator: "，"))
            }
            Section {
                LabeledContent("Server") {
                    TextField("Server", text: $draft.server, prompt: Text("http://host:port"))
                        .code(13).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .multilineTextAlignment(.trailing)
                        .onSubmit { draft = draft.split() }
                }
                LabeledContent("User Name") {
                    TextField("User Name", text: $draft.username, prompt: Text("None"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().multilineTextAlignment(.trailing)
                }
                LabeledContent("Password") {
                    SecureField("Password", text: $draft.password, prompt: Text(current?.sealed == true ? "Kept" : "None")).multilineTextAlignment(.trailing)
                }
                if let said = draft.split().problem { Text(said).font(.footnote).foregroundStyle(Theme.failed) }
                Button(isBrowser ? "Apply" : "Apply & Check") { apply() }.disabled(busy || !draft.split().canApply)
                Button(isBrowser ? "Direct" : "No Proxy", role: .destructive) { clear() }.disabled(busy || current == nil)
            } header: {
                SectionLabel("Proxy")
            } footer: {
                Text(["可以把整条代理地址（http://用户名:密码@主机:端口）直接粘进 Server，用户名和密码会自己分到下面两栏",
                      isBrowser ? ProxyText.browserHint : ProxyText.profileHint,
                      ProxyText.passwordHint].joined(separator: "，"))
            }
            if restartNeeded {
                Section {
                    Button("Restart Browser") { run { .browser(try await $0.restartBrowser()) } }.disabled(busy)
                } footer: {
                    Text(ProxyText.restartHint + "，重新启动后已打开的标签按网址恢复")
                }
            }
        }
        .navigationTitle(target.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if busy { ToolbarItem(placement: .topBarTrailing) { ProgressView() } } }
        .task { call = call ?? model.macCall; await load() }
        .refreshable { await load() }
    }

    private var isBrowser: Bool { target == .browser }
    private var none: String { isBrowser ? "Direct" : "This Mac" }

    private func load() async {
        guard let call else {
            #if DEBUG
            show(DemoData.proxyState(target), resetDraft: true)
            #endif
            return
        }
        let target = target
        switch await call.ask({ api -> Answer in
            switch target {
            case .browser: .browser(try await api.browserProxy())
            case .profile(let agent, let profile): .profile(try await api.profiles()[agent]?.profiles.first { $0.id == profile.id }, problem: nil)
            }
        }) {
        case .success(let now)?: show(now, resetDraft: current == nil)
        case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
        case nil: break
        }
    }

    /// What the Mac has of this proxy.
    private enum Answer: Sendable {
        case browser(BrowserProxyState?)
        case profile(ProfileChoice?, problem: String?)
    }

    /// One call to the page's Mac; said to be under way meanwhile, what it has afterwards shown, and what went wrong said.
    private func run(resetDraft: Bool = false, _ work: @escaping (AgentSwitchAPI) async throws -> Answer) {
        guard !busy, let call else { return }
        busy = true
        Task {
            let answer = await call.ask(work)
            busy = false
            switch answer {
            case .success(let now)?: error = nil; show(now, resetDraft: resetDraft)
            // The Mac's listener for phones does not know the route: an AgentSwitch from before proxies were a phone's.
            case .failure(APIError.http(status: 404, message: "not found"))?: error = "这台 Mac 上的 AgentSwitch 还不能从手机设代理：在 Mac 上更新 AgentSwitch"
            case .failure(let failure)?: model.handle(failure, of: call); error = failure.localizedDescription
            case nil: break
            }
        }
    }

    private func apply() {
        let typed = draft.split()
        draft = typed
        let (target, current) = (target, current)
        run(resetDraft: true) { api in
            // A typed password is sealed by the Mac that keeps it, under its own vault key; the token is what is sent.
            var ciphertext: String?
            if let password = typed.passwordToSeal { ciphertext = try await api.vaultSeal(password) }
            return try await Self.set(typed.request(ciphertext: ciphertext, current: current), for: target, on: api)
        }
    }

    private func clear() {
        let target = target
        run(resetDraft: true) { try await Self.set(nil, for: target, on: $0) }
    }

    private static func set(_ request: ProxyRequest?, for target: ProxyTarget, on api: AgentSwitchAPI) async throws -> Answer {
        switch target {
        case .browser: return .browser(try await api.setBrowserProxy(request))
        case .profile(let agent, let profile):
            let reply = try await api.setProfileProxy(agent: agent, id: profile.id, proxy: request)
            return .profile(reply.agents[agent]?.profiles.first { $0.id == profile.id }, problem: reply.problem)
        }
    }

    private func checkExit() {
        guard case .profile(let agent, let profile) = target else { return }
        run { api in
            let reply = try await api.checkProfileExit(agent: agent, id: profile.id)
            return .profile(reply.agents[agent]?.profiles.first { $0.id == profile.id }, problem: reply.problem)
        }
    }

    private func show(_ now: Answer, resetDraft: Bool) {
        switch now {
        case .browser(let state): if let state { show(state, resetDraft: resetDraft) }
        case .profile(let profile, let problem): show(profile, problem: problem, resetDraft: resetDraft)
        }
    }

    private func show(_ state: BrowserProxyState, resetDraft: Bool) {
        current = state.proxy
        restartNeeded = state.restartNeeded
        fingerprint = state.fingerprint
        switch state.exit {
        case .found(let found)?: exit = found.text; problem = nil
        case .problem(let text)?: exit = nil; problem = text
        case nil: exit = nil; problem = nil
        }
        if exit == nil, let proxy = state.proxy { exit = ProxyText.site(proxy.server) }
        if resetDraft { draft = ProxyDraft(state.proxy) }
    }

    private func show(_ profile: ProfileChoice?, problem said: String?, resetDraft: Bool) {
        guard let profile else { return }
        current = profile.proxy
        exit = profile.proxy == nil ? nil : profile.way
        problem = said
        if resetDraft { draft = ProxyDraft(profile.proxy) }
    }
}
