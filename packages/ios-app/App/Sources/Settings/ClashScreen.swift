import AgentSwitchKit
import SwiftUI
import UniformTypeIdentifiers

/// What the Clash page has read and is doing (docs/clash-v0.md §9): one of these per page, handed to the pages
/// behind it (a service's nodes, a template's text) so that they change the same thing.
@MainActor
@Observable
final class ClashModel {
    var view: ClashView?
    var loaded = false
    /// What went wrong, by what was asked, the latest last: each is let go by its own next success only — a slow test's
    /// answer does not take away that a save failed meanwhile (review #4570).
    private var said: [(of: Asked, words: String)] = []
    enum Asked: Hashable { case read, save, test(ClashService), testAll, check }
    var error: String? {
        get { said.last?.words }
        set { if newValue == nil { said = [] } }
    }
    /// A call that fetches from the subscription service is under way.
    var fetching = false
    /// Live TUN toggle is in flight (`POST /clash/tun`), and any inline error if the core refused it (v1.5.36).
    var togglingTun = false
    var tunError: String?
    var delays: [ClashService: [String: Int?]] = [:]
    var testing: Set<ClashService> = []
    var checked: [ClashCheckRow]?
    var checking = false
    /// How long every node took when all were tried, whatever they are used for; and that they are being tried.
    var allDelays: [String: Int?] = [:]
    var testingAll = false
    /// Per-service optimistic node-order previews while `PUT /clash/settings` is in flight (`#8595`, `#8597`).
    private var orderBuffer = ClashNodeOrderBuffer()
    /// The Mac the page was opened on: all it asks goes there, and what an earlier one answers late is let go (lead #4402).
    @ObservationIgnored var call: MacCall?
    @ObservationIgnored var failed: (Error, MacCall) -> Void = { _, _ in }
    /// Reads and changes alike go one at a time: a change sends the settings whole, from what the one before it left.
    @ObservationIgnored private let line = OneAtATime()

    func nodes(for service: ClashService) -> [String] {
        orderBuffer.displayed(for: service, committed: view?.settings[service].nodes ?? [])
    }

    @discardableResult
    func moveNodes(for service: ClashService, from: IndexSet, to: Int, in shown: [String]) -> Bool {
        let moved = RowsMoved(from, to: to, in: shown)
        var preview = shown
        moved.apply(to: &preview)
        guard preview != shown else { return false }
        guard let call else {
            #if DEBUG
            if var next = view?.settings {
                moved.apply(to: &next[service].nodes)
                view = DemoData.clash(with: next)
            }
            #endif
            return true
        }
        guard let pending = orderBuffer.beginMove(for: service, from: from, to: to, in: shown) else { return false }
        Task {
            await line.run { [self] in
                defer { orderBuffer.finish(for: service, token: pending.token) }
                guard let now = view?.settings else { return }
                var next = now
                pending.moved.apply(to: &next[service].nodes)
                guard next != now else { return }
                let asked = next
                take(await call.ask { try await $0.saveClash(asked) }, from: call)
            }
        }
        return true
    }

    @discardableResult
    func moveNodeStep(for service: ClashService, node: String, delta: Int, in shown: [String]) -> Bool {
        guard let step = ClashNodeOrderBuffer.stepMoveOffsets(of: node, delta: delta, in: shown) else { return false }
        return moveNodes(for: service, from: step.from, to: step.to, in: shown)
    }

    func removeNodes(for service: ClashService, at offsets: IndexSet, in shown: [String]) {
        let gone = offsets.filter(shown.indices.contains).map { shown[$0] }
        guard !gone.isEmpty else { return }
        guard let call else {
            #if DEBUG
            if var next = view?.settings {
                next[service].nodes.removeAll(where: gone.contains)
                view = DemoData.clash(with: next)
            }
            #endif
            return
        }
        guard let pending = orderBuffer.beginRemove(for: service, removing: gone, in: shown) else { return }
        Task {
            await line.run { [self] in
                defer { orderBuffer.finish(for: service, token: pending.token) }
                guard let now = view?.settings else { return }
                var next = now
                next[service].nodes.removeAll(where: gone.contains)
                guard next != now else { return }
                let asked = next
                take(await call.ask { try await $0.saveClash(asked) }, from: call)
            }
        }
    }

    func toggleNode(for service: ClashService, node: String, in shown: [String]) {
        let shouldInclude = !shown.contains(node)
        guard let call else {
            #if DEBUG
            if var next = view?.settings {
                if shouldInclude {
                    if !next[service].nodes.contains(node) { next[service].nodes.append(node) }
                } else {
                    next[service].nodes.removeAll { $0 == node }
                }
                view = DemoData.clash(with: next)
            }
            #endif
            return
        }
        let pending = orderBuffer.beginToggle(for: service, node: node, in: shown)
        Task {
            await line.run { [self] in
                defer { orderBuffer.finish(for: service, token: pending.token) }
                guard let now = view?.settings else { return }
                var next = now
                if shouldInclude {
                    if !next[service].nodes.contains(node) { next[service].nodes.append(node) }
                } else {
                    next[service].nodes.removeAll { $0 == node }
                }
                guard next != now else { return }
                let asked = next
                take(await call.ask { try await $0.saveClash(asked) }, from: call)
            }
        }
    }

    func load() async {
        guard let call else {
            #if DEBUG
            view = DemoData.clash
            delays = DemoData.clashDelays
            allDelays = DemoData.clashDelays[.claude] ?? [:]
            checked = DemoData.clashChecked
            loaded = true
            #endif
            return
        }
        await line.run { [self] in
            switch await call.ask({ try await $0.clash() }) {
            case .success(let now)?: view = now; tunError = nil; done(.read)
            case .failure(let error)?: if view == nil { say(error, of: call, asking: .read) }
            case nil: return
            }
            loaded = true
        }
    }

    /// One call to the Mac; what it has afterwards is shown.
    func run(_ work: @escaping (AgentSwitchAPI) async throws -> ClashView) {
        guard let call else { return }
        Task { await line.run { [self] in take(await call.ask(work), from: call) } }
    }

    /// The same for a call that fetches from the subscription service: said to be under way meanwhile.
    func fetch(_ work: @escaping (AgentSwitchAPI) async throws -> ClashView) {
        guard let call, !fetching else { return }
        fetching = true
        Task {
            await line.run { [self] in take(await call.ask(work), from: call) }
            fetching = false
        }
    }

    private func take(_ answer: Result<ClashView, any Error>?, from call: MacCall) {
        switch answer {
        case .success(let now)?: view = now; done(.read); done(.save)
        case .failure(let error)?: say(error, of: call, asking: .save)
        case nil: break
        }
    }

    /// The settings with one thing changed, kept by the Mac at once: changed as they are when its turn comes.
    func change(_ edit: @escaping (inout ClashSettings) -> Void) {
        guard let call else {
            #if DEBUG
            if var next = view?.settings { edit(&next); view = DemoData.clash(with: next) }
            #endif
            return
        }
        Task {
            await line.run { [self] in
                guard let now = view?.settings else { return }
                var next = now
                edit(&next)
                guard next != now else { return }
                let asked = next
                take(await call.ask { try await $0.saveClash(asked) }, from: call)
            }
        }
    }

    func select(_ service: ClashService, node: String?) { run { try await $0.selectClash(service, node: node) } }

    func selectManual(node: String?) {
        guard call != nil else {
            #if DEBUG
            view = DemoData.clash(manualNow: node)
            #endif
            return
        }
        run { try await $0.selectClashManual(node: node) }
    }

    func selectGroup(_ group: String, choice: String) {
        guard call != nil else {
            #if DEBUG
            view = DemoData.clash(group: group, choice: choice)
            #endif
            return
        }
        run { try await $0.selectClashGroup(group, choice: choice) }
    }

    func setPhone(on: Bool) {
        guard call != nil else {
            #if DEBUG
            view = DemoData.clash(phoneOn: on)
            #endif
            return
        }
        run { try await $0.setClashPhone(on: on) }
    }

    func renewPhone() { run { try await $0.setClashPhone(renew: true) } }

    func setTun(on: Bool) {
        guard !togglingTun else { return }
        tunError = nil
        guard let call else {
            #if DEBUG
            view = DemoData.clash(tun: on)
            #endif
            return
        }
        togglingTun = true
        Task {
            await line.run { [self] in
                switch await call.ask({ try await $0.clashSetTun(on: on) }) {
                case .success(let now)?:
                    view = now
                    tunError = nil
                    done(.read)
                    done(.save)
                case .failure(let error)?:
                    failed(error, call)
                    tunError = error.localizedDescription
                case nil:
                    break
                }
            }
            togglingTun = false
        }
    }

    func test(_ service: ClashService, all: Bool) {
        guard let call, !testing.contains(service) else { return }
        testing.insert(service)
        Task {
            switch await call.ask({ try await $0.clashDelays(service, all: all) }) {
            case .success(let tried)?:
                delays[service] = (delays[service] ?? [:]).merging(tried) { _, new in new }
                done(.test(service))
            case .failure(let error)?: say(error, of: call, asking: .test(service))
            case nil: break
            }
            testing.remove(service)
        }
    }

    func testAll() {
        guard let call, !testingAll else { return }
        testingAll = true
        Task {
            switch await call.ask({ try await $0.clashDelays() }) {
            case .success(let tried)?: allDelays = tried; done(.testAll)
            case .failure(let error)?: say(error, of: call, asking: .testAll)
            case nil: break
            }
            testingAll = false
        }
    }

    func check() {
        guard let call, !checking else { return }
        checking = true
        Task {
            switch await call.ask({ try await $0.checkClash() }) {
            case .success(let rows)?: checked = rows; done(.check)
            case .failure(let error)?: say(error, of: call, asking: .check)
            case nil: break
            }
            checking = false
        }
    }

    /// What was edited is kept — a rule template's own rules, or the DNS template's own text (`template` nil);
    /// `text` nil: the built-in one again. What the Mac says is wrong with it is the answer.
    func keep(_ template: ClashTemplate?, text: String?) async -> String? {
        guard let call else { return "还没有读到设置" }
        return await line.run { [self] in
            guard var next = view?.settings else { return "还没有读到设置" }
            if let template { next.templates[template].rules = text.map(ClashText.lines) } else { next.dns.text = text }
            let asked = next
            switch await call.ask({ try await $0.saveClash(asked) }) {
            case .success(let now)?: view = now; return nil
            case .failure(let error)?: failed(error, call); return error.localizedDescription
            case nil: return "已经换了一台 Mac"
            }
        }
    }

    private func done(_ asked: Asked) { said.removeAll { $0.of == asked } }

    private func say(_ error: Error, of call: MacCall, asking asked: Asked) {
        failed(error, call)
        done(asked)
        said.append((asked, error.localizedDescription))
    }
}

/// 设置 › Proxies › Clash (docs/clash-v0.md §9): the Mac's Clash page on the phone — what was found of Clash Verge,
/// the subscription worked from, the nodes for Claude and for OpenAI with what each group uses now, the rule
/// templates and DNS, the addresses that go direct, and the routing check. The one thing that stays on the Mac is
/// adding AgentSwitch's subscription to Clash Verge.
struct ClashScreen: View {
    @Environment(AppModel.self) private var model
    @State private var clash = ClashModel()
    @State private var adding = false
    @State private var showingHelp = false
    @State private var helpLanguage: ClashHowItWorks.Language = ClashHowItWorks.defaultLanguage
    @State private var confirmRemove = false
    @State private var confirmRenewPhone = false
    @State private var showOtherPhoneLinks = false
    @State private var newDirect = ""
    #if DEBUG
    @State private var demoService = false
    @State private var demoNodes = false
    @State private var demoText = false
    @State private var demoSubscription = false
    @State private var demoAllNodes = false
    #endif

    var body: some View {
        ScrollViewReader { reader in
        LookForm {
            if let error = clash.error { Section { ErrorText(message: Binding(get: { clash.error }, set: { clash.error = $0 })).id(error) } }
            if let view = clash.view {
                status(view)
                // A Mac that keeps several subscriptions (§10) lists them; one that does not has its one, as before.
                if view.keepsSeveral { subscriptions(view) } else { subscription(view) }
                if view.source != nil {
                    proxyGroups(view)
                    rules(view)
                    direct(view)
                    delivery(view)
                    if let phone = view.phone { onPhone(phone) }
                    routing(view)
                }
            } else if clash.loaded {
                Section { Text("这台 Mac 上的 AgentSwitch 还不能从手机管理 Clash：在 Mac 上更新 AgentSwitch").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Clash")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if clash.fetching { ToolbarItem(placement: .topBarTrailing) { ProgressView() } }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    helpLanguage = ClashHowItWorks.defaultLanguage
                    showingHelp = true
                } label: {
                    LookGlyph(glyph: "?", symbol: "questionmark.circle", size: 16, weight: .regular)
                }
                .accessibilityLabel("How It Works")
            }
        }
        .task {
            clash.call = clash.call ?? model.macCall
            clash.failed = { [model] in model.handle($0, of: $1) }
            await clash.load()
            #if DEBUG
            await demo(reader)
            #endif
        }
        #if DEBUG
        .navigationDestination(isPresented: $demoService) { ClashServiceScreen(clash: clash, service: .claude) }
        .navigationDestination(isPresented: $demoNodes) { ClashNodesScreen(clash: clash, service: .claude) }
        .navigationDestination(isPresented: $demoText) { ClashTextScreen(clash: clash, template: .domestic) }
        .navigationDestination(isPresented: $demoSubscription) { ClashSubscriptionScreen(clash: clash, id: clash.view?.subscriptions?.first?.id ?? "") }
        .navigationDestination(isPresented: $demoAllNodes) { ClashAllNodesScreen(clash: clash) }
        #endif
        }
        .refreshable { await clash.load() }
        .sheet(isPresented: $adding) { ClashSourceSheet(clash: clash) }
        .sheet(isPresented: $showingHelp) {
            ClashHowItWorksSheet(language: $helpLanguage)
        }
        .confirmationDialog("移除这个订阅？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { clash.run { try await $0.removeClashSource() } }
        } message: {
            Text("\(clash.view?.clientName ?? "Clash 客户端") 会继续用它上次取到的那一份，直到你在那里切走或删掉 AgentSwitch 订阅")
        }
        .confirmationDialog("New Link", isPresented: $confirmRenewPhone, titleVisibility: .visible) {
            Button("New Link", role: .destructive) { clash.renewPhone() }
        } message: {
            Text("原来的链接立即失效，已导入的手机需要重新导入")
        }
    }

    #if DEBUG
    /// The demo screens of this page: a part of it in view, or one of the pages behind it open.
    private func demo(_ reader: ScrollViewProxy) async {
        let screen = UserDefaults.standard.string(forKey: "uiDemoScreen")
        try? await Task.sleep(for: .milliseconds(300))
        switch screen {
        case "clashservice": demoService = true
        case "clashrules": reader.scrollTo("clash-direct", anchor: .bottom)
        case "clashcheck": reader.scrollTo("clash-check", anchor: .bottom)
        case "clashnodes": demoNodes = true
        case "clashtext": demoText = true
        case "clashsource": adding = true
        case "clashsubscription": demoSubscription = true
        case "clashallnodes": demoAllNodes = true
        case "clashhelp": helpLanguage = .en; showingHelp = true
        case "clashhelpzh": helpLanguage = .zh; showingHelp = true
        default: break
        }
    }
    #endif

    // MARK: Clash Client Status & TUN

    private func status(_ view: ClashView) -> some View {
        Section {
            LabeledContent(view.clientName) {
                Text(view.word).mono(13).foregroundStyle(!view.found || !view.running ? Theme.failed : view.todo.isEmpty ? Theme.done : Theme.waiting)
            }
            if let version = view.version { LabeledContent("Core") { Text(version).mono(13) } }
            if view.found || view.tun != nil {
                Toggle(isOn: Binding(get: { view.tun == true }, set: { clash.setTun(on: $0) })) {
                    HStack(spacing: Theme.Space.s) {
                        Text("TUN Mode")
                        if clash.togglingTun { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(!view.running || clash.togglingTun)
                if let tunError = clash.tunError {
                    Text(tunError).font(.footnote).foregroundStyle(Theme.failed)
                }
            }
            ForEach(view.todo, id: \.self) { Text($0).font(.footnote).foregroundStyle(Theme.waiting) }
        } header: {
            SectionLabel("Status")
        }
    }

    // MARK: the subscription

    @ViewBuilder
    private func subscription(_ view: ClashView) -> some View {
        Section {
            if let source = view.source {
                LabeledContent("From") { Text(ClashText.origin(source)).mono(13).lineLimit(1) }
                LabeledContent("Nodes") { Text("\(source.nodes)").mono(13) }
                if let traffic = source.traffic { LabeledContent("Traffic") { Text(ClashText.traffic(traffic)).mono(13) } }
                LabeledContent("Updated") { Text(Date(timeIntervalSince1970: source.updatedAt / 1000).relative).mono(13) }
                if let error = source.error { Text("上次更新没有成功，用的还是之前那一份：\(error)").font(.footnote).foregroundStyle(Theme.waiting) }
                ForEach(source.providers.filter { $0.error != nil }, id: \.name) { provider in
                    Text("节点集 \(provider.name) 没有取到：\(provider.error ?? "")").font(.footnote).foregroundStyle(Theme.waiting)
                }
                Picker("Auto Update", selection: Binding(get: { view.settings.autoUpdateHours }, set: { hours in clash.change { $0.autoUpdateHours = hours } })) {
                    ForEach(ClashSettings.updateHours, id: \.self) { Text(ClashText.interval(hours: $0)).tag($0) }
                }
                Button("Update Now") { clash.fetch { try await $0.updateClash() } }.disabled(clash.fetching || source.kind != "link" && source.providers.isEmpty)
                Button("Replace…") { adding = true }.disabled(clash.fetching)
                Button("Remove", role: .destructive) { confirmRemove = true }.disabled(clash.fetching)
            } else {
                Button("Add Subscription…") { adding = true }.disabled(clash.fetching)
            }
        } header: {
            SectionLabel("Subscription")
        } footer: {
            Text(view.source == nil ? "AgentSwitch 从这个订阅出发，加上给 Claude、OpenAI 等 AI 服务的分组，再交给 \(view.clientName)，链接由 Mac 保管，这里只显示它的主机名"
                                    : "换一个订阅会忘掉为 Claude 和 OpenAI 选过的节点")
        }
    }

    /// How what is made of the subscriptions reaches the Clash client (docs/clash-v0.md §7.12): when it last fetched
    /// it and whether AgentSwitch loads a change into the running core itself.
    private func delivery(_ view: ClashView) -> some View {
        Section {
            if let fetched = view.fetchedAt {
                LabeledContent("Last Fetched") { Text(Date(timeIntervalSince1970: fetched / 1000).relative).mono(13) }
            }
            Toggle("Apply Changes at Once", isOn: Binding(get: { view.settings.applyNow }, set: { on in clash.change { $0.applyNow = on } }))
            if let problem = view.applyProblem {
                Text("内核没有接受新的订阅：\(problem)").font(.footnote).foregroundStyle(Theme.waiting)
            }
        } header: {
            SectionLabel("Clash Core")
        } footer: {
            Text("订阅有改动时由 AgentSwitch 直接让内核载入，不等 \(view.clientName) 每小时来取")
        }
    }

    /// Unified `Proxy Groups` card (#5186): `Manual` (when present) → per-service groups (`Claude`, `OpenAI`, `Grok`,
    /// `Antigravity`) → remaining live `Selector` groups, each a compact single-line row leading to its picker screen.
    private func proxyGroups(_ view: ClashView) -> some View {
        Section {
            if let manual = view.manual {
                let summary = ClashText.manualSummary(manual, running: view.running)
                NavigationLink { ClashManualScreen(clash: clash) } label: {
                    LabeledContent("Manual") {
                        Text(summary.text).mono(13).foregroundStyle(summary.warning ? Theme.waiting : Color.secondary).lineLimit(1)
                    }
                }
            }
            ForEach(ClashService.allCases, id: \.self) { service in
                let summary = ClashText.serviceSummary(view, service)
                NavigationLink { ClashServiceScreen(clash: clash, service: service) } label: {
                    LabeledContent(service.title) {
                        Text(summary.text).mono(13).foregroundStyle(summary.warning ? Theme.waiting : Color.secondary).lineLimit(1)
                    }
                }
            }
            ForEach(view.groups) { group in
                NavigationLink { ClashGroupScreen(clash: clash, name: group.name) } label: {
                    LabeledContent(group.name) {
                        Text(group.now ?? "").mono(13).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        } header: {
            SectionLabel("Proxy Groups")
        } footer: {
            Text("点一行查看或切换该分组的当前节点")
        }
    }

    /// The subscription for phones' own Stash or Clash (§12, #5210): auto-picks the link matching the phone's current
    /// connection to this Mac, folding any other addresses behind `Other Addresses`.
    private func onPhone(_ phone: ClashPhone) -> some View {
        let primary = phone.preferredLink(for: model.connection.endpoint)
        let others = phone.otherLinks(excluding: primary)
        return Section {
            Toggle("Serve to Stash and Clash", isOn: Binding(get: { phone.on }, set: { clash.setPhone(on: $0) }))
            if let problem = phone.problem { Text(problem).font(.footnote).foregroundStyle(Theme.waiting) }
            if let primary {
                Button {
                    if let url = primary.install { UIApplication.shared.open(url) }
                } label: {
                    LabeledContent("Add to Stash") {
                        Text(primary.title).mono(13).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .foregroundStyle(Theme.ink)
                .contextMenu { Button("Copy Link") { UIPasteboard.general.string = primary.url } }
            }
            if !others.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showOtherPhoneLinks.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text("Other Addresses").foregroundStyle(.secondary)
                        Spacer()
                        Text("\(others.count)").mono(12).foregroundStyle(.secondary)
                        LookGlyph(glyph: showOtherPhoneLinks ? "▾" : "▸", symbol: showOtherPhoneLinks ? "chevron.down" : "chevron.right", size: 11)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showOtherPhoneLinks {
                    ForEach(others) { link in
                        Button {
                            if let url = link.install { UIApplication.shared.open(url) }
                        } label: {
                            LabeledContent("Add to Stash · \(link.title)") {
                                if !link.host.isEmpty { Text(link.host).mono(12).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                        .foregroundStyle(Theme.ink)
                        .contextMenu { Button("Copy Link") { UIPasteboard.general.string = link.url } }
                    }
                }
            }
            if phone.on, phone.listening {
                Button("New Link…") { confirmRenewPhone = true }
            }
        } header: {
            SectionLabel("Phones")
        } footer: {
            Text(phone.on ? "已按当前连接网络自动匹配地址，点 Add to Stash 直接导入，长按可复制链接" : "打开后可把这份订阅提供给手机上的 Stash 或 Clash 使用")
        }
    }

    /// Every subscription a row that opens it, one to add another, and the table of all their nodes (§10).
    private func subscriptions(_ view: ClashView) -> some View {
        Section {
            ForEach(view.subscriptions ?? []) { subscription in
                NavigationLink { ClashSubscriptionScreen(clash: clash, id: subscription.id) } label: {
                    LabeledContent {
                        Text(subscription.error == nil ? ClashText.nodes(subscription.nodes) : "Not Updated").mono(13).foregroundStyle(subscription.error == nil ? Color.secondary : Theme.waiting)
                    } label: { Text(subscription.name).lineLimit(1) }
                }
            }
            Button("Add Subscription…") { adding = true }.disabled(clash.fetching)
            if let table = view.table, !table.isEmpty {
                NavigationLink { ClashAllNodesScreen(clash: clash) } label: {
                    LabeledContent("All Nodes") { Text(ClashText.nodeCount(shown: table.count, off: table.filter(\.off).count)).mono(13) }
                }
            }
        } header: {
            SectionLabel("Subscriptions")
        } footer: {
            Text((view.subscriptions ?? []).count > 1 ? "有多份订阅时，所有节点合在一起，分组和规则都由 AgentSwitch 生成，链接由 Mac 保管，这里只显示它的主机名"
                 : "AgentSwitch 从订阅出发，加上给 Claude、OpenAI 等 AI 服务的分组，再交给 \(view.clientName)，可以再加几份，节点合在一起用，链接由 Mac 保管，这里只显示它的主机名")
        }
    }

    // MARK: rules and DNS

    private func rules(_ view: ClashView) -> some View {
        Section {
            // With several subscriptions the groups and rules are AgentSwitch's alone (§10): on, and not to be turned off.
            Toggle("Only My Rules", isOn: Binding(get: { view.ownRules }, set: { on in clash.change { $0.ownRules = on } })).disabled(view.together == true)
            ForEach(ClashTemplate.allCases, id: \.self) { template in
                // The domestic template is on while only these rules are: without it everything at home goes by Manual.
                let held = template == .domestic && view.ownRules
                Toggle(isOn: Binding(get: { held || view.settings.templates[template].on }, set: { on in clash.change { $0.templates[template].on = on } })) {
                    Text(template.title)
                }
                .disabled(held)
                NavigationLink { ClashTextScreen(clash: clash, template: template) } label: {
                    LabeledContent("Edit") { Text(detail(view, template)).mono(13) }
                }
            }
            Toggle("DNS", isOn: Binding(get: { view.settings.dns.on }, set: { on in clash.change { $0.dns.on = on } }))
            NavigationLink { ClashTextScreen(clash: clash, template: nil) } label: {
                LabeledContent("Edit") { Text(view.dns.custom ? "Edited" : "Template").mono(13) }
            }
            if view.dns.on, view.dns.overridden {
                Text("\(view.clientName) 自己的“DNS 覆写”开着：内核用的是它那一份，这里的 DNS 不起作用").font(.footnote).foregroundStyle(Theme.waiting)
            }
            if let group = view.defaultGroup, !view.ownRules {
                Toggle("Rename \(group) to Manual", isOn: Binding(get: { view.settings.renameDefault }, set: { on in clash.change { $0.renameDefault = on } }))
            }
        } header: {
            SectionLabel("Rules")
        } footer: {
            Text("Only My Rules：订阅的分组和规则都不要，只留它的节点，其余走 Manual；国内模版跟着打开，规则模版打开就加进 Clash，关掉就拿走，都立刻生效，Only My Rules 和 DNS 改的是订阅正文，要 \(view.clientName) 重新取一次才生效")
        }
    }

    private func detail(_ view: ClashView, _ template: ClashTemplate) -> String {
        guard let state = view.state(template) else { return "" }
        return ClashText.rules(state.count) + (state.custom ? " · Edited" : "")
    }

    // MARK: go direct

    private func direct(_ view: ClashView) -> some View {
        Section {
            ForEach(view.settings.direct, id: \.self) { Text($0).code(14) }
                .onDelete { offsets in
                    let gone = offsets.map { view.settings.direct[$0] }
                    clash.change { $0.direct.removeAll(where: gone.contains) }
                }
            HStack {
                TextField("Address", text: $newDirect, prompt: Text("host or IP"))
                    .code(14).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .onSubmit(addDirect)
                Button("Add", action: addDirect).disabled(newDirect.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .id("clash-direct")
        } header: {
            SectionLabel("Go Direct")
        } footer: {
            Text("这些地址不经任何节点，直接连出去，向左滑删除")
        }
    }

    private func addDirect() {
        let address = newDirect.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return }
        clash.change { if !$0.direct.contains(address) { $0.direct.append(address) } }
        newDirect = ""
    }

    // MARK: the routing check

    private func routing(_ view: ClashView) -> some View {
        Section {
            ForEach(clash.checked ?? []) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(row.title)
                        Spacer()
                        if let ok = row.ok { Text(ok ? "OK" : "Wrong").mono(12).foregroundStyle(ok ? Theme.done : Theme.failed) }
                    }
                    Text(row.host).code(12).foregroundStyle(.secondary)
                    Text(row.route).font(.footnote).foregroundStyle(.secondary)
                    if let seen = row.seen { Text(seen).mono(12).foregroundStyle(.secondary) }
                    if let problem = row.problem { Text(problem).font(.footnote).foregroundStyle(Theme.failed) }
                }
                .padding(.vertical, 2)
            }
            HStack {
                Button(clash.checked == nil ? "Run Check" : "Run Again") { clash.check() }.disabled(clash.checking || !view.running)
                Spacer()
                if clash.checking { ProgressView() }
            }
            .id("clash-check")
        } header: {
            SectionLabel("Routing Check")
        } footer: {
            Text("每一类流量各发一条连接，看 Mac 上的内核把它送去了哪里")
        }
    }
}

/// One service's proxy group (`Claude`, `OpenAI`, `Grok`, `Antigravity`; #5186, #8595, #8597): pick `Automatic`
/// (pinned at top) or one of its prioritized nodes, long-press drag or tap `Edit` to reorder priority directly here,
/// swipe to remove, test delays from the toolbar, or jump into `Manage Nodes`.
private struct ClashServiceScreen: View {
    let clash: ClashModel
    let service: ClashService
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @State private var editing: EditMode = .inactive
    @State private var reorderTick = 0

    private var view: ClashView? { clash.view }
    private var state: ClashServiceState? { view?.state(service) }
    private var nodes: [String] { clash.nodes(for: service) }
    private var live: Bool { state?.live ?? false }
    private var delays: [String: Int?] { clash.delays[service] ?? [:] }
    private var allGone: Bool { !nodes.isEmpty && (state.map { s in nodes.allSatisfy(s.missing.contains) } ?? false) }

    var body: some View {
        let _ = paletteSignature
        let nodes = nodes
        let rankByNode = Dictionary(nodes.enumerated().map { ($0.element, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
        LookForm {
            if let error = clash.error {
                Section { ClashErrorBanner(message: error) { clash.error = nil } }
            }
            if allGone {
                Section {
                    Text("选的节点在现在这个订阅里都没有了（标着 Gone）：\(service.title) 的流量将被拒绝，请在 Manage Nodes 里重新选几个；用不着的向左滑拿掉")
                        .font(.footnote).foregroundStyle(Theme.waiting)
                }
            } else if nodes.isEmpty {
                Section {
                    Text("没有选节点：\(service.title) 的流量照订阅里原有的规则走，点下方 Manage Nodes 选几个")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let state, state.live {
                Section {
                    ClashRadioRow(title: "Automatic", detail: state.autoNow.map { "→ \($0)" } ?? "", chosen: state.automatic, disabled: editing.isEditing) {
                        clash.select(service, node: nil)
                    }
                    .moveDisabled(true)
                    .deleteDisabled(true)
                }
            }
            if !nodes.isEmpty {
                Section {
                    ForEach(nodes, id: \.self) { node in
                        let rank = rankByNode[node] ?? 1
                        serviceNodeRow(node, rank: rank, in: nodes)
                            .moveDisabled(nodes.count < 2)
                    }
                    .onMove { from, to in
                        if clash.moveNodes(for: service, from: from, to: to, in: nodes) {
                            reorderTick &+= 1
                        }
                    }
                    .onDelete { offsets in
                        clash.removeNodes(for: service, at: offsets, in: nodes)
                    }
                } header: {
                    SectionLabel("Priority")
                } footer: {
                    if let note = footer(count: nodes.count) { Text(note) }
                }
            }
            Section {
                NavigationLink { ClashNodesScreen(clash: clash, service: service) } label: {
                    LabeledContent("Manage Nodes") { Text(nodes.isEmpty ? "None" : "\(nodes.count)").mono(13) }
                }
            }
        }
        .navigationTitle(service.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if clash.testing.contains(service) { ProgressView() } else {
                    Button("Test") { clash.test(service, all: false) }.disabled(nodes.isEmpty || view?.running != true)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if nodes.count > 1 || editing.isEditing {
                    Button(editing.isEditing ? "Done" : "Edit") {
                        withAnimation { editing = editing.isEditing ? .inactive : .active }
                    }
                }
            }
        }
        .environment(\.editMode, $editing)
        .sensoryFeedback(.selection, trigger: reorderTick)
        .onChange(of: nodes.isEmpty) { _, empty in
            if empty && editing.isEditing { editing = .inactive }
        }
    }

    @ViewBuilder
    private func serviceNodeRow(_ node: String, rank: Int, in shown: [String]) -> some View {
        let gone = state?.missing.contains(node) ?? false
        let chosen: Bool? = live ? state?.now == node : nil
        let detail = ClashText.delay(delays[node])
        let rowContent = HStack(spacing: Theme.Space.s) {
            if let chosen {
                if look.isClassic {
                    Image(systemName: chosen ? "largecircle.fill.circle" : "circle").font(.system(size: 17)).foregroundStyle(chosen ? Theme.signal : Color.secondary)
                } else {
                    Text(chosen ? "<x>" : "< >").mono(13).foregroundStyle(chosen ? Theme.ink : Color.secondary)
                }
            }
            ClashPriorityBadge(rank: rank)
            Text(node).lineLimit(1).foregroundStyle(gone ? Color.secondary : Theme.ink)
            Spacer(minLength: Theme.Space.s)
            if gone { Text("Gone").mono(12).foregroundStyle(Theme.waiting) }
            Text(detail).mono(12).foregroundStyle(detail == "Timeout" ? Theme.waiting : Color.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())

        Group {
            if chosen != nil && !gone && !editing.isEditing {
                Button { clash.select(service, node: node) } label: { rowContent }
            } else {
                rowContent
            }
        }
        .modifier(ClashPriorityReorderAccessibility(rank: rank, total: shown.count, moveUp: {
            if clash.moveNodeStep(for: service, node: node, delta: -1, in: shown) {
                reorderTick &+= 1
            }
        }, moveDown: {
            if clash.moveNodeStep(for: service, node: node, delta: 1, in: shown) {
                reorderTick &+= 1
            }
        }))
    }

    private func footer(count: Int) -> String? {
        guard let state, count > 0, !allGone else { return nil }
        let groups = "Clash 里是两组：\(state.auto) 按从上到下的顺序用第一个连得上的节点；\(state.group) 决定 \(service.title) 的流量走哪里"
        if count > 1 {
            return live
                ? groups + "，点一行切换节点，长按拖动或点 Edit 拖柄调整优先级"
                : groups + "，长按拖动或点 Edit 拖柄调整优先级；\(view?.clientName ?? "Clash 客户端") 用上 AgentSwitch 订阅后可点选节点"
        }
        return live
            ? groups + "，点一行就改用那一个"
            : groups + "，\(view?.clientName ?? "Clash 客户端") 用上 AgentSwitch 订阅之后，可以在这里点选用哪一个"
    }
}

/// Compact `#1/#2` priority rank chip adapting cleanly to both Classic and Pixel looks (`#8595`, `#8597`).
private struct ClashPriorityBadge: View {
    let rank: Int
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        let isTop = rank == 1
        Text(ClashText.priorityLabel(rank: rank))
            .mono(11, weight: isTop ? .semibold : .medium)
            .monospacedDigit()
            .foregroundStyle(isTop ? (look.isClassic ? Theme.signal : Theme.ink) : Theme.secondaryInk)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .frame(minWidth: 26)
            .background {
                if look.isClassic {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isTop ? Theme.signal.opacity(0.14) : Theme.raised)
                } else {
                    Rectangle()
                        .fill(Theme.raised)
                        .overlay(Rectangle().strokeBorder(isTop ? Theme.ink : Theme.line, lineWidth: 1))
                }
            }
            .fixedSize()
            .accessibilityLabel("Priority \(rank)")
    }
}

/// Inline dismissible error banner using a plain closure callback instead of a custom get/set binding.
private struct ClashErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            PixelSprite(rows: PixelArt.square, pixel: 2, color: Theme.failed).padding(.top, 4)
            Text(message).font(.footnote)
            Spacer()
            Button(action: dismiss) { LookGlyph(glyph: "×", symbol: "xmark", size: 15) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("close")
        }
    }
}

/// Exposes priority rank and boundary-aware VoiceOver reorder actions (`Move Up` / `Move Down`) only when valid.
private struct ClashPriorityReorderAccessibility: ViewModifier {
    let rank: Int
    let total: Int
    let moveUp: () -> Void
    let moveDown: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityValue("Priority \(rank) of \(total)")
            .modifier(OptionalAccessibilityAction(enabled: rank > 1, name: "Move Up", action: moveUp))
            .modifier(OptionalAccessibilityAction(enabled: rank < total, name: "Move Down", action: moveDown))
    }
}

private struct OptionalAccessibilityAction: ViewModifier {
    let enabled: Bool
    let name: String
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityAction(named: name, action)
        } else {
            content
        }
    }
}

/// Shared radio choice row for Clash service, `Manual`, and live `Selector` groups.
private struct ClashRadioRow: View {
    let title: String
    let detail: String
    let chosen: Bool
    let disabled: Bool
    let pick: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Button(action: pick) {
            HStack(spacing: Theme.Space.s) {
                if look.isClassic {
                    Image(systemName: chosen ? "largecircle.fill.circle" : "circle").font(.system(size: 17)).foregroundStyle(chosen ? Theme.signal : Color.secondary)
                } else {
                    Text(chosen ? "<x>" : "< >").mono(13).foregroundStyle(chosen ? Theme.ink : Color.secondary)
                }
                Text(title).lineLimit(1).foregroundStyle(Theme.ink)
                Spacer(minLength: Theme.Space.s)
                Text(detail).mono(12).foregroundStyle(detail == "Timeout" ? Theme.waiting : Color.secondary).lineLimit(1)
            }
        }
        .disabled(disabled)
    }
}

/// Full picker for AgentSwitch's `Manual` group: Automatic + node list (searchable when >8 items) + toolbar `Test All`.
private struct ClashManualScreen: View {
    let clash: ClashModel
    @State private var query = ""

    private var manual: ClashManual? { clash.view?.manual }
    private var searchable: Bool { (manual?.nodes.count ?? 0) > 8 }
    private var shown: [String] {
        let nodes = manual?.nodes ?? []
        let asked = searchable ? query.trimmingCharacters(in: .whitespaces) : ""
        return asked.isEmpty ? nodes : nodes.filter { $0.localizedCaseInsensitiveContains(asked) }
    }

    var body: some View {
        form
            .navigationTitle("Manual")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if clash.testingAll { ProgressView() } else {
                        Button("Test All") { clash.testAll() }.disabled(clash.view?.running != true)
                    }
                }
            }
    }

    @ViewBuilder
    private var form: some View {
        let list = LookForm {
            if let manual {
                if !manual.live {
                    Section {
                        Text(clash.view?.running == true ? "\(clash.view?.clientName ?? "Clash 客户端") 还没用上 AgentSwitch 的 Manual 分组：在其中更新一次 AgentSwitch 订阅后就能在这里选" : "Clash 客户端没有在运行")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Section {
                        ClashRadioRow(title: "Automatic", detail: manual.autoNow.map { "→ \($0)" } ?? "", chosen: manual.automatic, disabled: false) {
                            clash.selectManual(node: nil)
                        }
                    }
                    Section {
                        ForEach(shown, id: \.self) { node in
                            ClashRadioRow(title: node, detail: ClashText.delay(clash.allDelays[node]), chosen: manual.now == node, disabled: false) {
                                clash.selectManual(node: node)
                            }
                        }
                    } header: {
                        SectionLabel(ClashText.nodes(shown.count))
                    }
                }
            }
        }
        if searchable { list.searchable(text: $query, prompt: "Search") } else { list }
    }
}

/// Picker for any live `Selector` group in Clash (`POST /clash/group`; #5045): searchable members + delay testing.
private struct ClashGroupScreen: View {
    let clash: ClashModel
    let name: String
    @State private var query = ""

    private var group: ClashGroup? { clash.view?.groups.first { $0.name == name } }
    private var shown: [String] {
        let members = group?.members ?? []
        let asked = query.trimmingCharacters(in: .whitespaces)
        return asked.isEmpty ? members : members.filter { $0.localizedCaseInsensitiveContains(asked) }
    }

    var body: some View {
        LookForm {
            if let group {
                Section {
                    ForEach(shown, id: \.self) { member in
                        ClashRadioRow(title: member, detail: ClashText.delay(clash.allDelays[member]), chosen: group.now == member, disabled: clash.view?.running != true) {
                            clash.selectGroup(name, choice: member)
                        }
                    }
                } header: {
                    SectionLabel(ClashText.nodes(shown.count))
                }
            }
        }
        .searchable(text: $query, prompt: "Search")
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if clash.testingAll { ProgressView() } else {
                    Button("Test All") { clash.testAll() }.disabled(clash.view?.running != true)
                }
            }
        }
    }
}

/// A service's nodes: the ones chosen, in their priority order (`#1/#2`, long-press drag or drag handles in `Edit`),
/// and every node of the subscription to take in or leave out with a tap. `Test All` says how long each takes.
private struct ClashNodesScreen: View {
    let clash: ClashModel
    let service: ClashService
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @State private var query = ""
    @State private var editing: EditMode = .inactive
    @State private var reorderTick = 0

    private var chosen: [String] { clash.nodes(for: service) }
    private var delays: [String: Int?] { clash.delays[service] ?? [:] }
    private var all: [String] {
        let nodes = clash.view?.nodes ?? []
        let asked = query.trimmingCharacters(in: .whitespaces)
        return asked.isEmpty ? nodes : nodes.filter { $0.localizedCaseInsensitiveContains(asked) }
    }

    var body: some View {
        let _ = paletteSignature
        // The rows as drawn, for what is done to them too: by the time it is, the list may be another (review #4570).
        let chosen = chosen
        let rankByNode = Dictionary(chosen.enumerated().map { ($0.element, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
        LookForm {
            if let error = clash.error {
                Section { ClashErrorBanner(message: error) { clash.error = nil } }
            }
            if !chosen.isEmpty {
                Section {
                    ForEach(chosen, id: \.self) { node in
                        let rank = rankByNode[node] ?? 1
                        let gone = clash.view?.state(service)?.missing.contains(node) == true
                        let detail = ClashText.delay(delays[node])
                        HStack(spacing: Theme.Space.s) {
                            ClashPriorityBadge(rank: rank)
                            Text(node).lineLimit(1).foregroundStyle(gone ? Color.secondary : Theme.ink)
                            Spacer(minLength: Theme.Space.s)
                            if gone { Text("Gone").mono(12).foregroundStyle(Theme.waiting) }
                            Text(detail).mono(12).foregroundStyle(detail == "Timeout" ? Theme.waiting : Color.secondary).lineLimit(1)
                        }
                        .contentShape(Rectangle())
                        .moveDisabled(chosen.count < 2)
                        .modifier(ClashPriorityReorderAccessibility(rank: rank, total: chosen.count, moveUp: {
                            if clash.moveNodeStep(for: service, node: node, delta: -1, in: chosen) {
                                reorderTick &+= 1
                            }
                        }, moveDown: {
                            if clash.moveNodeStep(for: service, node: node, delta: 1, in: chosen) {
                                reorderTick &+= 1
                            }
                        }))
                    }
                    .onMove { from, to in
                        if clash.moveNodes(for: service, from: from, to: to, in: chosen) {
                            reorderTick &+= 1
                        }
                    }
                    .onDelete { offsets in
                        clash.removeNodes(for: service, at: offsets, in: chosen)
                    }
                } header: {
                    SectionLabel("Chosen")
                } footer: {
                    Text(chosen.count > 1 ? "从上到下优先用第一个连得上的节点，长按拖动或点 Edit 拖柄调整优先级" : "从上到下，用第一个连得上的")
                }
            }
            Section {
                ForEach(all, id: \.self) { node in
                    let on = chosen.contains(node)
                    Button {
                        clash.toggleNode(for: service, node: node, in: chosen)
                    } label: {
                        HStack(spacing: Theme.Space.s) {
                            if look.isClassic {
                                Image(systemName: on ? "checkmark.square.fill" : "square").font(.system(size: 17)).foregroundStyle(on ? Theme.signal : Color.secondary)
                            } else {
                                Text(on ? "[x]" : "[ ]").mono(13).foregroundStyle(on ? Theme.ink : Color.secondary)
                            }
                            Text(node).lineLimit(1).foregroundStyle(Theme.ink)
                            Spacer(minLength: Theme.Space.s)
                            let detail = ClashText.delay(delays[node])
                            Text(detail).mono(12).foregroundStyle(detail == "Timeout" ? Theme.waiting : Color.secondary)
                        }
                    }
                }
            } header: {
                SectionLabel("All Nodes")
            }
        }
        .searchable(text: $query, prompt: "Search")
        .navigationTitle("\(service.title) Nodes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if clash.testing.contains(service) { ProgressView() } else {
                    Button("Test All") { clash.test(service, all: true) }.disabled(clash.view?.running != true)
                }
            }
            // The system's own button says it in the phone's language; this one in the app's words.
            ToolbarItem(placement: .topBarTrailing) {
                if chosen.count > 1 || editing.isEditing {
                    Button(editing.isEditing ? "Done" : "Edit") { withAnimation { editing = editing.isEditing ? .inactive : .active } }
                }
            }
        }
        .environment(\.editMode, $editing)
        .sensoryFeedback(.selection, trigger: reorderTick)
        .onChange(of: chosen.isEmpty) { _, empty in
            if empty && editing.isEditing { editing = .inactive }
        }
    }
}

/// One subscription (docs/clash-v0.md §10): where it comes from, what it holds, when it was fetched and how often it
/// is fetched again; renamed and removed from here.
private struct ClashSubscriptionScreen: View {
    let clash: ClashModel
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmRemove = false

    private var subscription: ClashSubscription? { clash.view?.subscriptions?.first { $0.id == id } }

    var body: some View {
        LookForm {
            if let subscription {
                Section {
                    LabeledContent("From") { Text(subscription.origin).mono(13).lineLimit(1) }
                    LabeledContent("Nodes") { Text("\(subscription.nodes)").mono(13) }
                    if let traffic = subscription.traffic { LabeledContent("Traffic") { Text(ClashText.traffic(traffic)).mono(13) } }
                    LabeledContent("Updated") { Text(Date(timeIntervalSince1970: subscription.updatedAt / 1000).relative).mono(13) }
                    if let error = subscription.error { Text("上次更新没有成功，用的还是之前那一份：\(error)").font(.footnote).foregroundStyle(Theme.waiting) }
                    ForEach(subscription.providers.filter { $0.error != nil }, id: \.name) { provider in
                        Text("节点集 \(provider.name) 没有取到：\(provider.error ?? "")").font(.footnote).foregroundStyle(Theme.waiting)
                    }
                    Picker("Auto Update", selection: Binding(get: { subscription.hours }, set: { hours in clash.run { try await $0.editClashSubscription(id, hours: hours) } })) {
                        ForEach(ClashSettings.updateHours, id: \.self) { Text(ClashText.interval(hours: $0)).tag($0) }
                    }
                    HStack {
                        Button("Update Now") { clash.fetch { try await $0.updateClashSubscription(id) } }.disabled(clash.fetching || subscription.kind != "link" && subscription.providers.isEmpty)
                        Spacer()
                        if clash.fetching { ProgressView() }
                    }
                }
                Section {
                    Button("Rename…") { name = subscription.name; renaming = true }
                    Button("Remove", role: .destructive) { confirmRemove = true }.disabled(clash.fetching)
                } footer: {
                    Text("移除后，它的节点从 Clash 的分组里拿掉；为 Claude、OpenAI 选的节点里属于它的也一并去掉")
                }
            }
        }
        .navigationTitle(subscription?.name ?? "Subscription")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Rename Subscription", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Rename") {
                let next = name.trimmingCharacters(in: .whitespaces)
                if !next.isEmpty, next != subscription?.name { clash.run { try await $0.editClashSubscription(id, name: next) } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("移除这份订阅？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                clash.run { try await $0.removeClashSubscription(id) }
                dismiss()
            }
        }
    }
}

/// Every node of every subscription (docs/clash-v0.md §10): the subscription each is of, how long it takes to answer,
/// and a mark that leaves it out of everything when it is cleared. One subscription's alone from the menu.
private struct ClashAllNodesScreen: View {
    let clash: ClashModel
    @Environment(\.interfaceLook) private var look
    @State private var query = ""
    /// The subscription shown alone; nil: all of them.
    @State private var only: String?

    private var subscriptions: [ClashSubscription] { clash.view?.subscriptions ?? [] }
    private var table: [ClashNode] { clash.view?.table ?? [] }
    private var shown: [ClashNode] { ClashText.filtered(table, subscription: subscriptions.contains { $0.id == only } ? only : nil, search: query) }
    /// A node can be left out: the groups are AgentSwitch's (with one subscription that takes `Only My Rules`).
    private var canLeaveOut: Bool { clash.view?.ownRules ?? false }

    var body: some View {
        LookForm {
            Section {
                ForEach(shown) { node in
                    Button { clash.run { try await $0.setClashNode(node.name, off: !node.off) } } label: {
                        HStack(spacing: Theme.Space.s) {
                            if look.isClassic {
                                Image(systemName: node.off ? "square" : "checkmark.square.fill").font(.system(size: 17)).foregroundStyle(node.off ? Color.secondary : Theme.signal)
                            } else {
                                Text(node.off ? "[ ]" : "[x]").mono(13).foregroundStyle(node.off ? Color.secondary : Theme.ink)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(node.name).lineLimit(1).foregroundStyle(node.off ? Color.secondary : Theme.ink)
                                Text(([subscriptions.count > 1 ? subscriptions.first { $0.id == node.sub }?.name : nil, node.type].compactMap { $0 }).joined(separator: " · "))
                                    .mono(11).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: Theme.Space.s)
                            let delay = ClashText.delay(clash.allDelays[node.name])
                            Text(delay).mono(12).foregroundStyle(delay == "Timeout" ? Theme.waiting : Color.secondary)
                        }
                    }
                    .disabled(!canLeaveOut && !node.off)
                }
            } header: {
                SectionLabel(ClashText.nodeCount(shown: shown.count, off: table.filter(\.off).count))
            } footer: {
                Text(canLeaveOut ? "点一行停用或恢复这个节点，停用的节点不进任何分组，也不会被 Claude、OpenAI 用到"
                                 : "停用单个节点需要先打开 Only My Rules：订阅自带的分组里去不掉单个节点")
            }
        }
        .searchable(text: $query, prompt: "Search")
        .navigationTitle("All Nodes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if clash.testingAll { ProgressView() } else { Button("Test All") { clash.testAll() }.disabled(clash.view?.running != true) }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if subscriptions.count > 1 {
                    Menu {
                        Picker("Subscription", selection: $only) {
                            Text("All Subscriptions").tag(String?.none)
                            ForEach(subscriptions) { Text($0.name).tag(String?.some($0.id)) }
                        }
                    } label: {
                        if look.isClassic {
                            Image(systemName: only == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                        } else {
                            LookGlyph(icon: .filter, symbol: only == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill", size: 15, weight: .regular, tier: .bar)
                                .foregroundStyle(only == nil ? Theme.ink : Theme.signal)
                        }
                    }
                    .accessibilityLabel("Subscription")
                }
            }
        }
    }
}

/// A template's text, edited: a rule template's rules, a line each (docs/clash-v0.md §7.7), or the DNS template's
/// text (§7.8, `template` nil). What the Mac says is wrong with it is shown; the page stays open on it.
private struct ClashTextScreen: View {
    let clash: ClashModel
    let template: ClashTemplate?
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var initial = ""
    @State private var custom = false
    @State private var loaded = false
    @State private var saving = false
    @State private var problem: String?

    private var help: String {
        switch template {
        case .domestic?: return "一行一条规则，写成“类型,内容”，例如 DOMAIN-SUFFIX,cn 或 PROCESS-NAME,WeChat；不写去向（这里的都直连），空行和 # 开头的行不算"
        case .block?: return "一行一条规则，写成“类型,内容”，例如 DOMAIN-SUFFIX,doubleclick.net；不写去向（这里的都拦截），空行和 # 开头的行不算"
        case nil: return "这是订阅里 dns: 下面的整段内容（YAML，不含 dns: 这一行），打开开关后它会替换掉订阅自带的那一段，改完要等 \(clash.view?.clientName ?? "Clash 客户端") 重新取一次订阅才生效"
        }
    }

    var body: some View {
        LookForm {
            if let problem { Section { Text(problem).font(.footnote).foregroundStyle(Theme.failed) } }
            Section {
                TextEditor(text: $text)
                    .code(13).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .frame(minHeight: 320)
            } footer: {
                Text(help)
            }
            if custom {
                Section {
                    Button("Use Built-In", role: .destructive) { keep(nil) }.disabled(saving)
                } footer: {
                    Text("丢掉你自己改的这一份，用回内置的模版")
                }
            }
        }
        .navigationTitle(template?.title ?? "DNS")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if saving { ProgressView() } else { Button("Save") { keep(text) }.disabled(!loaded || text == initial) }
            }
        }
        .task { await load() }
    }

    private func load() async {
        guard !loaded else { return }
        guard let call = clash.call else {
            #if DEBUG
            text = DemoData.clashRules
            initial = text
            loaded = true
            #endif
            return
        }
        let template = template
        switch await call.ask({ api -> (String, Bool) in
            if let template {
                let rules = try await api.clashTemplate(template)
                return (rules.rules.joined(separator: "\n"), rules.custom)
            }
            let dns = try await api.clashDNS()
            return (dns.text, dns.custom)
        }) {
        case .success(let got)?:
            (text, custom) = got
            initial = text
            loaded = true
        case .failure(let error)?: problem = error.localizedDescription
        case nil: break
        }
    }

    private func keep(_ edited: String?) {
        saving = true
        Task {
            problem = await clash.keep(template, text: edited)
            saving = false
            if problem == nil { dismiss() }
        }
    }
}

/// Where the subscription comes from: a link pasted in, one of Clash Verge's own subscriptions, or a file.
private struct ClashSourceSheet: View {
    let clash: ClashModel
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var picking = false
    @State private var problem: String?

    /// The Mac keeps several subscriptions (§10): this one is added; else it takes the place of the one there is.
    private var several: Bool { clash.view?.keepsSeveral ?? false }

    var body: some View {
        NavigationStack {
            LookForm {
                if let problem { Section { Text(problem).font(.footnote).foregroundStyle(Theme.failed) } }
                Section {
                    TextField("Link", text: $link, prompt: Text("https://…"), axis: .vertical)
                        .code(13).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).lineLimit(1...4)
                    Button(several ? "Add Link" : "Use Link") {
                        let link = link.trimmingCharacters(in: .whitespacesAndNewlines), several = several
                        use { several ? try await $0.addClashSubscription(link: link) : try await $0.setClashSource(link: link) }
                    }
                        .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).count < 8)
                } header: {
                    SectionLabel("Link")
                } footer: {
                    Text("Mac 现在就去取一次，之后按这份订阅自己的 Auto Update 间隔再取，链接经这条加密的连接发给 Mac，由它保管，不留在这台 iPhone 上")
                }
                if let profiles = clash.view?.profiles, !profiles.isEmpty {
                    Section {
                        ForEach(profiles) { profile in
                            Button { let several = several; use { several ? try await $0.addClashSubscription(verge: profile.uid) : try await $0.setClashSource(verge: profile.uid) } } label: {
                                LabeledContent(profile.name) { Text(profile.type).mono(12) }
                            }
                            .foregroundStyle(Theme.ink)
                        }
                    } header: {
                        SectionLabel("From Clash Verge")
                    } footer: {
                        Text("Mac 的 Clash Verge 里已有的订阅：点一个拿过来用")
                    }
                }
                Section {
                    Button("Choose File…") { picking = true }
                } footer: {
                    Text("一份 Clash 的 yaml 配置，文件不会自己更新")
                }
            }
            .navigationTitle("Subscription")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.yaml, .plainText, .data]) { result in
                switch result {
                case .success(let url): take(url)
                case .failure(let failure): problem = failure.localizedDescription
                }
            }
        }
    }

    private func use(_ work: @escaping (AgentSwitchAPI) async throws -> ClashView) {
        clash.fetch(work)
        dismiss()
    }

    private func take(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count <= 8_000_000, let yaml = String(data: data, encoding: .utf8), !yaml.isEmpty else {
            problem = "读不了这个文件，或者它超过 8 MB、不是文本"
            return
        }
        let name = url.lastPathComponent
        let several = several
        use { several ? try await $0.addClashSubscription(yaml: yaml, name: name) : try await $0.setClashSource(yaml: yaml, name: name) }
    }
}

/// Bilingual `How It Works & Good to Know` sheet for Clash Integration (v1.5.36, #5263): compact `EN | 中文`
/// segmented toggle defaulting to English, rendering v3 copy cleanly in both Classic and Pixel themes.
private struct ClashHowItWorksSheet: View {
    @Binding var language: ClashHowItWorks.Language
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look

    var body: some View {
        NavigationStack {
            LookForm {
                ForEach(ClashHowItWorks.sections(for: language)) { section in
                    Section {
                        ForEach(section.items) { item in
                            helpItemRow(item)
                        }
                    } header: {
                        SectionLabel(section.title)
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                languageBar
            }
            .navigationTitle(language.navTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .followsLook()
    }

    private var languageBar: some View {
        Group {
            if look.isClassic {
                Picker("Language", selection: $language) {
                    ForEach(ClashHowItWorks.Language.allCases) { lang in
                        Text(lang.label).tag(lang)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            } else {
                PixelSegmentedSwitch(
                    options: ClashHowItWorks.Language.allCases.map { ($0.label, $0) },
                    selection: $language
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(look.isClassic ? Color(uiColor: .systemGroupedBackground) : Theme.base)
    }

    private func helpItemRow(_ item: ClashHowItWorks.Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title)
                .font(.system(size: 14, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            renderedBody(item.body)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func renderedBody(_ markdown: String) -> Text {
        if let attributed = try? AttributedString(markdown: markdown) {
            return Text(attributed)
        }
        return Text(markdown)
    }
}
