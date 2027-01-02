import AgentSwitchMacCore
import SwiftUI
import UniformTypeIdentifiers

/// The main window's Clash page (docs/clash-v0.md §6, redesigned Option B v2 in v1.5.36):
/// streamlined 6-item sidebar with live TUN Mode toggle + focused right-side Proxy Groups / Settings panes.
struct ClashPage: View {
    let state: MainWindowState
    /// A made-up Clash for the design preview: shown as it is, the service never asked.
    var demo: ClashView?

    var body: some View {
        // On another node the page is that node's Clash (docs/mesh-v0.md §5.2).
        ClashIntegrationView(shown: demo == nil && state.page == .clash && state.windowVisible, demo: demo, node: state.nodeId)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Look.ground)
            .tint(.brand)
            .followsWindow()
    }
}

/// The page shows another node's Clash: its words say "that Mac", and what only that Mac can do is not offered.
private struct ClashOnNodeKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var clashOnNode: Bool {
        get { self[ClashOnNodeKey.self] }
        set { self[ClashOnNodeKey.self] = newValue }
    }
}

/// The 6 clean navigation sections of the v1.5.36 Clash sidebar (Option B v2).
enum ClashSection: String, CaseIterable, Identifiable, Sendable {
    case proxyGroups
    case nodes
    case diagnostics
    case subscriptions
    case rules
    case phones

    var id: String { rawValue }

    var title: String {
        switch self {
        case .proxyGroups: "Proxy Groups"
        case .nodes: "All Nodes"
        case .diagnostics: "Diagnostics"
        case .subscriptions: "Subscriptions"
        case .rules: "Routing & Rules"
        case .phones: "Phones"
        }
    }

    var symbol: String {
        switch self {
        case .proxyGroups: "arrow.left.arrow.right"
        case .nodes: "circle.grid.2x2"
        case .diagnostics: "checkmark.shield"
        case .subscriptions: "arrow.triangle.2.circlepath"
        case .rules: "slider.horizontal.3"
        case .phones: "iphone"
        }
    }

    var pixelIcon: PixelIcon {
        switch self {
        case .proxyGroups: .clash
        case .nodes: .list
        case .diagnostics: .check
        case .subscriptions: .refresh
        case .rules: .settingsNetwork
        case .phones: .settingsPairing
        }
    }

    static let routing: [ClashSection] = [.proxyGroups, .nodes, .diagnostics]
    static let settings: [ClashSection] = [.subscriptions, .rules, .phones]
}

/// What the page's parts ask for; each is one call to the service, and what it answers is shown.
struct ClashActions {
    /// Queues a partial `ClashSettings` edit intent (applied FIFO onto the latest confirmed settings; #8610).
    var change: (@escaping @Sendable (inout ClashSettings) -> Void) -> Void = { _ in }
    var useLink: (String) -> Void = { _ in }
    var chooseFile: () -> Void = {}
    var importFrom: (String) -> Void = { _ in }
    var update: (String) -> Void = { _ in }
    var remove: (String) -> Void = { _ in }
    var rename: (String, String) -> Void = { _, _ in }
    var setHours: (String, Int) -> Void = { _, _ in }
    var setNodeOff: (String, Bool) -> Void = { _, _ in }
    var testAll: () -> Void = {}
    var select: (ClashService, String?) -> Void = { _, _ in }
    var selectManual: (String?) -> Void = { _ in }
    var selectGroup: (String, String) -> Void = { _, _ in }
    var test: (ClashService, Bool) -> Void = { _, _ in }
    var edit: (ClashTemplate) -> Void = { _ in }
    var editDNS: () -> Void = {}
    var check: () -> Void = {}
    var setPhone: (Bool) -> Void = { _ in }
    var renewPhone: () -> Void = {}
    var setTun: (Bool) -> Void = { _ in }
    var setController: (String?, String??) async -> Bool = { _, _ in false }
}

/// Node-scoped transient state for `ClashIntegrationView`, reset atomically on node switch with a monotonic
/// generation counter so stale in-flight tasks from a previous node (including A -> B -> A switches) cannot
/// overwrite state or leave/clear active in-flight flags (#5327).
struct ClashNodeSessionState {
    var activeNode: String?
    private(set) var generation: Int = 0
    var loaded: ClashView?
    var error: String?
    var tunError: String?
    var controllerError: String?
    var togglingTun = false
    var savingController = false
    var fetching = false
    var delays: [ClashService: [String: Int?]] = [:]
    var testing: Set<ClashService> = []
    var allDelays: [String: Int?] = [:]
    var testingAll = false
    var checked: [ClashCheckRow]?
    var checking = false
    /// Pending `ClashSettings` edit intents for optimistic display + FIFO server merge (#8595, #8610, #8611).
    var editQueue = ClashSettingsEditQueue()
    /// FIFO tail for serialized `ClashView`-returning writes (`settings`, `select`, `fetch`, `tun`, `controller`; #8595, #8628).
    var saveTail: Task<Void, Never>?
    /// Count of serialized mutations currently queued or in flight (blocks concurrent `load()` polls from clobbering `loaded`).
    var inFlightMutations: Int = 0
    /// Monotonic counter bumped whenever any mutation is queued or finishes, preventing stale polls from clobbering writes.
    var mutationSeq: UInt64 = 0

    init(node: String? = nil) {
        self.activeNode = node
    }

    @discardableResult
    mutating func syncNode(_ next: String?) -> Bool {
        guard activeNode != next else { return false }
        activeNode = next
        generation &+= 1
        saveTail?.cancel()
        saveTail = nil
        editQueue.clear()
        inFlightMutations = 0
        mutationSeq &+= 1
        loaded = nil
        error = nil
        tunError = nil
        controllerError = nil
        togglingTun = false
        savingController = false
        fetching = false
        delays = [:]
        testing = []
        allDelays = [:]
        testingAll = false
        checked = nil
        checking = false
        return true
    }

    func isCurrent(_ gen: Int) -> Bool {
        generation == gen
    }
}

/// What is being edited in the sheet — a rule template's rules or the DNS template's text — as it was when the sheet
/// opened.
private struct ClashEditing: Identifiable {
    /// nil: the DNS template.
    let template: ClashTemplate?
    let text: String
    let custom: Bool
    var id: String { template?.rawValue ?? "dns" }

    var title: String { template?.title ?? "DNS" }

    var help: String {
        switch template {
        case .domestic?: "一行一条规则，写成“类型,内容”，例如 DOMAIN-SUFFIX,cn 或 PROCESS-NAME,WeChat；不写去向（这里的都直连）。从 Clash 的 yaml 里整行粘过来也可以，多余的部分会去掉；空行和 # 开头的行不算。"
        case .block?: "一行一条规则，写成“类型,内容”，例如 DOMAIN-SUFFIX,doubleclick.net；不写去向（这里的都拦截）。从 Clash 的 yaml 里整行粘过来也可以，多余的部分会去掉；空行和 # 开头的行不算。"
        case nil: "这是订阅里 dns: 下面的整段内容（YAML，不含 dns: 这一行），打开开关后它会替换掉订阅自带的那一段。开启 Apply Changes at Once 后会立即生效，否则等 Clash 客户端刷新订阅。"
        }
    }
}

/// Clash Integration (Option B v2, v1.5.36): compact sidebar with live TUN Mode toggle and 6 focused sections,
/// defaulting to the horizontal Proxy Groups workspace.
struct ClashIntegrationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    /// The page is on screen: what the Clash core runs is asked for only then.
    var shown = true
    var demo: ClashView?
    /// The node whose Clash this is; nil: this Mac's.
    var node: String?

    private var client: DaemonClient { model.client(on: node) }
    @State private var session: ClashNodeSessionState
    @State private var editing: ClashEditing?
    @State private var section: ClashSection
    @State private var selectedGroup: ClashGroupTab?
    @State private var showingHowItWorks: Bool

    init(
        shown: Bool = true,
        demo: ClashView? = nil,
        node: String? = nil,
        initialSection: ClashSection = .proxyGroups,
        initialGroup: ClashGroupTab? = nil,
        initialHowItWorks: Bool = false
    ) {
        self.shown = shown
        self.demo = demo
        self.node = node
        _session = State(initialValue: ClashNodeSessionState(node: node))
        _section = State(initialValue: initialSection)
        _selectedGroup = State(initialValue: initialGroup)
        _showingHowItWorks = State(initialValue: initialHowItWorks)
    }

    private var view: ClashView? {
        guard let base = session.loaded ?? demo else { return nil }
        guard !session.editQueue.isEmpty else { return base }
        return base.withSettings(session.editQueue.optimisticSettings(base: base.settings))
    }

    var body: some View {
        Group {
            if let view {
                HStack(spacing: 0) {
                    sidebar(view: view)
                        .frame(width: 224)
                        .clipped()
                        .sideCard(trailing: Look.panelGap)
                    detailPane(view: view)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 10) {
                    if session.error == nil { ClashInlineSpinner() }
                    Text(session.error ?? "Reading Clash status…")
                        .font(.system(size: 13))
                        .foregroundStyle(session.error == nil ? Look.ink2 : Color.failed)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .tint(Color.signal)
        .environment(\.clashOnNode, node != nil)
        .sheet(item: $editing) { item in
            ClashTextEditor(title: item.title, help: item.help, initial: item.text, custom: item.custom) { text in
                await saveEdited(item.template, text: text)
            }
            .environment(\.interfaceLook, look)
        }
        .onChange(of: node) { _, _ in
            syncNodeIfChanged()
        }
        .task(id: "\(shown)|\(node ?? "")") {
            syncNodeIfChanged()
            while shown, !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func syncNodeIfChanged() {
        if session.syncNode(node) {
            editing = nil
            selectedGroup = nil
        }
    }

    // MARK: - Streamlined Sidebar (Option B v2)

    private func sidebar(view: ClashView) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            statusCard(view: view)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if let err = session.tunError ?? session.error {
                HStack(alignment: .top, spacing: 6) {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.failed)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        session.tunError = nil
                        session.error = nil
                    } label: {
                        LookGlyph(icon: .close, symbol: "xmark", size: 9).foregroundStyle(Color.failed)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .grounded(Color.failed.opacity(0.08), radius: Look.controlRadius)
                .framed(Color.failed.opacity(0.35), radius: Look.controlRadius)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    sidebarGroupLabel("ROUTING")
                    ForEach(ClashSection.routing) { item in
                        sidebarRow(item, view: view)
                    }
                    sidebarGroupLabel("SETTINGS")
                        .padding(.top, 12)
                    ForEach(ClashSection.settings) { item in
                        sidebarRow(item, view: view)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }

            Spacer(minLength: 8)
            HairRule(color: Look.line)
            sidebarFooter(view: view)
        }
        .background(Look.sidebar)
    }

    private func statusCard(view: ClashView) -> some View {
        let tunOn = view.tun == true
        let dotColor: Color = !view.running ? .failed : (view.active && view.upToDate ? .ok : .waiting)
        let syncWord: String? = {
            guard view.running, view.source != nil else { return nil }
            if !view.active { return "Not Installed" }
            return view.upToDate ? "Synced" : "Sync Needed"
        }()

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("TUN Mode")
                    .font(.system(size: 13, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(Look.ink)
                Spacer(minLength: 4)
                if session.togglingTun { ClashInlineSpinner() }
                Toggle("", isOn: Binding(get: { tunOn }, set: { actions.setTun($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Color.ok)
                    .disabled(!view.running || session.togglingTun)
            }

            HStack(spacing: 5) {
                Group {
                    if look.isClassic { Circle().fill(dotColor) } else { Rectangle().fill(dotColor) }
                }
                .frame(width: 6, height: 6)
                Text(view.clientDisplayName)
                    .font(.system(size: 11.5, weight: .medium, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(Look.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let syncWord {
                    Text(syncWord)
                        .font(.system(size: 10.5, weight: .medium, design: look.isClassic ? .default : .monospaced))
                        .foregroundStyle(view.active && view.upToDate ? Color.ok : Color.waiting)
                        .fixedSize()
                }
            }

            let modeLabel = view.running ? (view.modeDisplayName ?? "Running") : "Stopped"
            let metaLine = ([modeLabel, view.version.map { "mihomo \($0)" }].compactMap { $0 }).joined(separator: " · ")
            Text(metaLine)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Look.faint)
                .lineLimit(1)
                .truncationMode(.tail)

            if view.source != nil, !view.active {
                if node != nil {
                    Text("Install on remote Mac")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.waiting)
                } else if let url = URL(string: view.install), !view.install.isEmpty {
                    Button { NSWorkspace.shared.open(url) } label: {
                        BracketLabel(word: "Install Profile")
                    }
                    .buttonStyle(BracketButtonStyle(role: .primary, size: 11.5, fill: true))
                }
            } else if view.source != nil, view.active, !view.upToDate {
                Button { section = .rules } label: {
                    HStack(spacing: 5) {
                        LookGlyph(icon: .warning, symbol: "exclamationmark.triangle", size: 10)
                        Text(view.applyProblem != nil ? "Reload Failed" : "Sync Needed")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.waiting)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .grounded(Color.waiting.opacity(0.10), radius: Look.controlRadius)
                    .framed(Color.waiting.opacity(0.35), radius: Look.controlRadius)
                }
                .buttonStyle(.plain)
                .help(view.applyProblem ?? "Refresh the AgentSwitch profile in \(view.clientDisplayName) or enable Apply Changes at Once.")
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .grounded(Look.panel)
        .framed(Look.line)
    }

    private func sidebarGroupLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold, design: look.isClassic ? .default : .monospaced))
            .tracking(0.8)
            .foregroundStyle(Look.faint)
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 3)
    }

    private func sidebarRow(_ item: ClashSection, view: ClashView) -> some View {
        let selected = section == item
        let badge = sidebarBadge(for: item, view: view)
        return Button { section = item } label: {
            HStack(spacing: 8) {
                LookGlyph(icon: item.pixelIcon, symbol: item.symbol, size: 12)
                    .foregroundStyle(selected ? (look.isClassic ? Color.signal : Look.ground) : Look.ink2)
                    .frame(width: 16, alignment: .center)
                Text(item.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(selected ? (look.isClassic ? Color.signal : Look.ground) : Look.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge.text)
                        .font(.system(size: 11, weight: badge.accent ? .semibold : .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(selected && !look.isClassic ? Look.ground.opacity(0.9) : badge.color)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Group {
                    if selected {
                        if look.isClassic {
                            RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous)
                                .fill(Color.signal.opacity(0.18))
                        } else {
                            Rectangle().fill(Look.ink)
                        }
                    } else {
                        Color.clear
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sidebarBadge(for item: ClashSection, view: ClashView) -> (text: String, color: Color, accent: Bool)? {
        switch item {
        case .proxyGroups:
            let count = view.proxyGroupCount
            return count > 0 ? ("\(count)", Look.faint, false) : nil
        case .nodes:
            let count = view.table?.count ?? view.nodes.count
            return count > 0 ? ("\(count)", Look.faint, false) : nil
        case .diagnostics:
            let rows = effectiveCheckRows
            guard let rows else { return nil }
            let checkedOnly = rows.filter { $0.ok != nil }
            guard !checkedOnly.isEmpty else { return nil }
            let passed = checkedOnly.filter { $0.ok == true }.count
            let allGood = passed == checkedOnly.count
            return ("\(passed)/\(checkedOnly.count)", allGood ? .ok : .failed, !allGood)
        case .subscriptions:
            let count = view.listed.count
            return count > 0 ? ("\(count)", Look.faint, false) : nil
        case .rules:
            return nil
        case .phones:
            return view.phone?.on == true ? ("On", .ok, false) : nil
        }
    }

    private func sidebarFooter(view: ClashView) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let fetched = view.fetchedAt {
                Text("Synced \(TimeText.moment(Date(timeIntervalSince1970: fetched / 1000)))")
                    .font(.system(size: 10.5, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(Look.faint)
                    .lineLimit(1)
            }
            Button { showingHowItWorks.toggle() } label: {
                HStack(spacing: 6) {
                    if look.isClassic {
                        Image(systemName: "questionmark.circle").font(.system(size: 12))
                    } else {
                        Text("[?]").font(.system(size: 11, weight: .bold, design: .monospaced))
                    }
                    Text("How It Works")
                        .font(.system(size: 12, weight: .medium, design: look.isClassic ? .default : .monospaced))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Look.ink2)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showingHowItWorks, arrowEdge: .trailing) {
                ClashHowItWorksPopover()
                    .environment(\.interfaceLook, look)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Right Detail Pane

    @ViewBuilder
    private func detailPane(view: ClashView) -> some View {
        switch section {
        case .proxyGroups:
            ClashProxyGroupsPane(
                view: view,
                delays: effectiveServiceDelays,
                allDelays: effectiveAllDelays,
                testing: session.testing,
                testingAll: session.testingAll,
                checkRows: effectiveCheckRows,
                checking: session.checking,
                actions: actions,
                openSubscriptions: { section = .subscriptions },
                openDiagnostics: { section = .diagnostics },
                selectedTab: $selectedGroup
            )
        case .nodes:
            sectionScroll(title: "All Nodes") {
                if view.source != nil, view.table != nil {
                    ClashNodesCard(view: view, delays: effectiveAllDelays, testing: session.testingAll, actions: actions)
                } else {
                    sectionPlaceholder("Add a subscription first to browse and enable/disable individual nodes.") {
                        section = .subscriptions
                    }
                }
            }
        case .diagnostics:
            sectionScroll(title: "Diagnostics") {
                if view.running {
                    ClashCheckCard(rows: effectiveCheckRows, checking: session.checking, actions: actions)
                } else {
                    ClashStatusLines(view: view, error: nil)
                }
                ClashControllerCard(
                    view: view,
                    saving: session.savingController,
                    error: session.controllerError,
                    onSave: actions.setController
                )
                .id(node ?? "")
            }
        case .subscriptions:
            sectionScroll(title: view.keepsSeveral ? "Subscriptions" : "Subscription") {
                if !view.todo.isEmpty || session.error != nil {
                    ClashStatusLines(view: view, error: session.error)
                }
                ForEach(view.listed) { sub in
                    ClashSubscriptionCard(subscription: sub, view: view, fetching: session.fetching, actions: actions)
                }
                ClashAddCard(view: view, fetching: session.fetching, actions: actions)
            }
        case .rules:
            sectionScroll(title: "Routing & Rules") {
                if view.source != nil {
                    ClashRulesCard(view: view, actions: actions)
                    ClashDeliveryCard(view: view, actions: actions)
                    ClashDirectCard(view: view, actions: actions)
                } else {
                    sectionPlaceholder("Add a subscription first to configure routing rules, DNS, and direct hosts.") {
                        section = .subscriptions
                    }
                }
            }
        case .phones:
            sectionScroll(title: "Phones") {
                if view.source != nil, let phone = view.phone {
                    ClashPhoneCard(phone: phone, actions: actions)
                } else {
                    sectionPlaceholder("Add a subscription first to share AgentSwitch routing with Clash or Stash on your phone.") {
                        section = .subscriptions
                    }
                }
            }
        }
    }

    private func sectionScroll<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(look.isClassic ? title : title.uppercased())
                    .font(.system(size: look.isClassic ? 17 : 13.5, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .tracking(look.isClassic ? 0 : 1.2)
                    .foregroundStyle(Look.ink)
                content()
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 32)
            .frame(maxWidth: 740, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sectionPlaceholder(_ message: String, goSubscriptions: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(Look.ink2)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: goSubscriptions) { BracketLabel(word: "Go to Subscriptions") }
                .buttonStyle(BracketButtonStyle(role: .primary))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .grounded(Look.panel)
        .framed(Look.line)
    }

    // MARK: - Demo & Live Data Helpers

    private var effectiveCheckRows: [ClashCheckRow]? {
        if let checked = session.checked { return checked }
        #if DEBUG
        return demo == nil ? nil : ClashView.demoCheck
        #else
        return nil
        #endif
    }

    private var effectiveAllDelays: [String: Int?] {
        if !session.allDelays.isEmpty { return session.allDelays }
        #if DEBUG
        return demo == nil ? [:] : ClashView.demoDelays
        #else
        return [:]
        #endif
    }

    private var effectiveServiceDelays: [ClashService: [String: Int?]] {
        if !session.delays.isEmpty { return session.delays }
        #if DEBUG
        guard demo != nil else { return [:] }
        return Dictionary(uniqueKeysWithValues: ClashService.allCases.map { ($0, ClashView.demoDelays) })
        #else
        return [:]
        #endif
    }

    // MARK: - Actions

    private var actions: ClashActions {
        let useSeveral = several
        return ClashActions(
            change: { edit in changeSettings(edit) },
            useLink: { link in fetch { useSeveral ? try await $0.addClashSubscription(link: link) : try await $0.setClashSource(link: link) } },
            chooseFile: chooseFile,
            importFrom: { uid in fetch { useSeveral ? try await $0.addClashSubscription(verge: uid) : try await $0.setClashSource(verge: uid) } },
            update: { id in fetch { useSeveral ? try await $0.updateClashSubscription(id) : try await $0.updateClash() } },
            remove: { id in run { useSeveral ? try await $0.removeClashSubscription(id) : try await $0.removeClashSource() } },
            rename: { id, name in run { try await $0.editClashSubscription(id, name: name) } },
            setHours: setHours,
            setNodeOff: { name, off in run { try await $0.setClashNode(name, off: off) } },
            testAll: testAll,
            select: { service, node in run { try await $0.selectClash(service, node: node) } },
            selectManual: { node in run { try await $0.selectClashManual(node: node) } },
            selectGroup: { group, choice in run { try await $0.selectClashGroup(group, choice: choice) } },
            test: test,
            edit: edit,
            editDNS: editDNS,
            check: check,
            setPhone: { on in run { try await $0.setClashPhone(on: on) } },
            renewPhone: { run { try await $0.setClashPhone(renew: true) } },
            setTun: setTun,
            setController: setController
        )
    }

    private var several: Bool { view?.keepsSeveral ?? false }

    private func setTun(_ on: Bool) {
        guard !session.togglingTun, demo == nil else { return }
        session.togglingTun = true
        session.tunError = nil
        let gen = session.generation
        let api = client
        ClashSettingsMutationRunner.enqueueViewAction(
            { try await api.setClashTun(on) },
            hooks: mutationHooks(for: gen),
            onSuccess: { session.tunError = nil },
            onError: { session.tunError = said($0) },
            onFinally: { session.togglingTun = false }
        )
    }

    private func setController(_ address: String?, _ secret: String??) async -> Bool {
        guard !session.savingController, demo == nil else { return false }
        session.savingController = true
        session.controllerError = nil
        let gen = session.generation
        let api = client
        defer {
            if session.isCurrent(gen) {
                session.savingController = false
            }
        }
        do {
            let updated = try await ClashSettingsMutationRunner.runViewActionAfterPending(
                { try await api.setClashController(address: address, secret: secret) },
                hooks: mutationHooks(for: gen)
            )
            guard updated != nil, session.isCurrent(gen) else { return false }
            session.controllerError = nil
            return true
        } catch {
            guard session.isCurrent(gen) else { return false }
            session.controllerError = said(error)
            return false
        }
    }

    private func setHours(_ id: String, _ hours: Int) {
        if several { run { try await $0.editClashSubscription(id, hours: hours) }; return }
        changeSettings { $0.autoUpdateHours = hours }
    }

    private func testAll() {
        guard !session.testingAll, demo == nil else { return }
        session.testingAll = true
        let gen = session.generation
        let api = client
        Task {
            do {
                let got = try await api.clashDelays()
                guard session.isCurrent(gen) else { return }
                session.allDelays = got
                session.error = nil
            } catch {
                guard session.isCurrent(gen) else { return }
                session.error = said(error)
            }
            session.testingAll = false
        }
    }

    private func check() {
        guard !session.checking, demo == nil else { return }
        session.checking = true
        let gen = session.generation
        let api = client
        Task {
            do {
                let rows = try await api.checkClash()
                guard session.isCurrent(gen) else { return }
                session.checked = rows
                session.error = nil
            } catch {
                guard session.isCurrent(gen) else { return }
                session.error = said(error)
            }
            session.checking = false
        }
    }

    private func edit(_ template: ClashTemplate) {
        let gen = session.generation
        let api = client
        Task {
            do {
                let rules = try await api.clashTemplate(template)
                guard session.isCurrent(gen) else { return }
                editing = ClashEditing(template: template, text: rules.rules.joined(separator: "\n"), custom: rules.custom)
                session.error = nil
            } catch {
                guard session.isCurrent(gen) else { return }
                session.error = said(error)
            }
        }
    }

    private func editDNS() {
        let gen = session.generation
        let api = client
        Task {
            do {
                let dns = try await api.clashDNS()
                guard session.isCurrent(gen) else { return }
                editing = ClashEditing(template: nil, text: dns.text, custom: dns.custom)
                session.error = nil
            } catch {
                guard session.isCurrent(gen) else { return }
                session.error = said(error)
            }
        }
    }

    private func saveEdited(_ template: ClashTemplate?, text: String?) async -> String? {
        guard view != nil else { return "还没有读到设置。" }
        let edit: @Sendable (inout ClashSettings) -> Void = { settings in
            if let template {
                settings.templates[template].rules = text.map(ClashText.lines)
            } else {
                settings.dns.text = text
            }
        }
        if demo != nil {
            session.editQueue.enqueue(edit)
            return nil
        }
        let gen = session.generation
        let api = client
        do {
            try await ClashSettingsMutationRunner.saveAfterPending(
                edit,
                hooks: mutationHooks(for: gen),
                save: { next in try await api.saveClash(next) }
            )
            return nil
        } catch {
            guard session.isCurrent(gen) else { return nil }
            return said(error)
        }
    }

    private func load() async {
        let gen = session.generation
        let rev = session.mutationSeq
        let api = client
        do {
            let got = try await api.clash()
            guard session.isCurrent(gen),
                  session.mutationSeq == rev,
                  session.inFlightMutations == 0,
                  session.editQueue.isEmpty else { return }
            session.loaded = got
            session.error = nil
        } catch {
            if session.isCurrent(gen), session.loaded == nil { session.error = said(error) }
        }
    }

    private func mutationHooks(for gen: Int) -> ClashSettingsMutationRunner.Hooks {
        ClashSettingsMutationRunner.Hooks(
            isCurrent: { session.isCurrent(gen) },
            readLoaded: { session.loaded },
            writeLoaded: { session.loaded = $0 },
            enqueueEdit: { session.editQueue.enqueue($0) },
            completeEdit: { session.editQueue.complete(id: $0) },
            readTail: { session.saveTail },
            writeTail: { session.saveTail = $0 },
            bumpMutationSeq: { session.mutationSeq &+= 1 },
            adjustInFlight: { delta in session.inFlightMutations = max(0, session.inFlightMutations + delta) },
            clearError: { session.error = nil },
            recordError: { session.error = said($0) }
        )
    }

    private func changeSettings(_ edit: @escaping @Sendable (inout ClashSettings) -> Void) {
        if demo != nil {
            session.editQueue.enqueue(edit)
            return
        }
        let gen = session.generation
        let api = client
        ClashSettingsMutationRunner.enqueue(
            edit,
            hooks: mutationHooks(for: gen),
            save: { next in try await api.saveClash(next) }
        )
    }

    private func run(_ work: @escaping @Sendable (DaemonClient) async throws -> ClashView) {
        guard demo == nil else { return }
        let gen = session.generation
        let api = client
        ClashSettingsMutationRunner.enqueueViewAction(
            { try await work(api) },
            hooks: mutationHooks(for: gen)
        )
    }

    private func fetch(_ work: @escaping @Sendable (DaemonClient) async throws -> ClashView) {
        guard !session.fetching, demo == nil else { return }
        session.fetching = true
        let gen = session.generation
        let api = client
        ClashSettingsMutationRunner.enqueueViewAction(
            { try await work(api) },
            hooks: mutationHooks(for: gen),
            onFinally: { session.fetching = false }
        )
    }

    private func test(_ service: ClashService, all: Bool) {
        guard !session.testing.contains(service), demo == nil else { return }
        session.testing.insert(service)
        let gen = session.generation
        let api = client
        Task {
            do {
                let tried = try await api.clashDelays(service, all: all)
                guard session.isCurrent(gen) else { return }
                session.delays[service] = (session.delays[service] ?? [:]).merging(tried) { _, new in new }
                session.error = nil
            } catch {
                guard session.isCurrent(gen) else { return }
                session.error = said(error)
            }
            session.testing.remove(service)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.yaml, .plainText]
        panel.allowsMultipleSelection = false
        panel.message = "A Clash subscription file (YAML)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.utf8.count < 8_000_000 else {
            session.error = "这个文件读不了，或者太大了。"
            return
        }
        let name = url.lastPathComponent, useSeveral = several
        fetch { useSeveral ? try await $0.addClashSubscription(yaml: text, name: name) : try await $0.setClashSource(yaml: text, name: name) }
    }

    private func said(_ error: Error) -> String { (error as? DaemonError)?.reason ?? error.localizedDescription }
}

/// The sheet a template is edited in: a rule template's rules, a line each (docs/clash-v0.md §7.7), or the DNS
/// template's text (§7.8).
struct ClashTextEditor: View {
    let title: String
    let help: String
    let custom: Bool
    let save: (String?) async -> String?
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var problem: String?
    @State private var saving = false

    init(title: String, help: String, initial: String, custom: Bool, problem: String? = nil, save: @escaping (String?) async -> String?) {
        self.title = title
        self.help = help
        self.custom = custom
        self.save = save
        _problem = State(initialValue: problem)
        _text = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(help).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .frame(minWidth: 520, minHeight: 360)
                .overlay(RoundedRectangle(cornerRadius: Look.controlRadius).stroke(.quaternary))
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Reset to Template") { commit(nil) }.disabled(saving || !custom)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { commit(text) }.keyboardShortcut(.defaultAction).disabled(saving)
            }
        }
        .padding(20)
        .frame(width: 600)
    }

    private func commit(_ edited: String?) {
        saving = true
        Task {
            problem = await save(edited)
            saving = false
            if problem == nil { dismiss() }
        }
    }
}

#if DEBUG
extension ClashView {
    /// Rich Clash demo for Option B v2 previews (Classic & Pixel, Light & Dark).
    static let demo: ClashView = try! JSONDecoder().decode(ClashView.self, from: Data("""
    {"found":true,"running":true,"version":"v1.19.31","mode":"rule","tun":true,"client":"Clash Verge",
     "controller":{"custom":false,"address":"http://127.0.0.1:9097","hasSecret":false},
     "active":true,"upToDate":true,"fetchedAt":1791463123000,
     "source":{"kind":"link","name":"sub.example.com","host":"sub.example.com","updatedAt":1791462000000,"nodes":42,
               "providers":[],"traffic":{"used":13207024435,"total":107374182400,"expire":1798675200000}},
     "nodes":["US Los Angeles 01","US Seattle 02","US Home 01","US Home 02","JP Tokyo 01","JP Tokyo 02","SG Singapore 01","HK Hong Kong 03"],
     "together":true,
     "subscriptions":[{"id":"0","kind":"link","name":"Main","host":"sub.example.com","updatedAt":1791462000000,"nodes":6,"providers":[],"hours":24,
                       "traffic":{"used":13207024435,"total":107374182400,"expire":1798675200000}},
                      {"id":"3f9a12c0","kind":"file","name":"spare.yaml","updatedAt":1791202800000,"nodes":2,"providers":[],"hours":0}],
     "table":[{"name":"US Los Angeles 01","sub":"0","type":"vless","off":false},{"name":"US Seattle 02","sub":"0","type":"vless","off":false},
              {"name":"US Home 01","sub":"0","type":"trojan","off":false},{"name":"US Home 02","sub":"0","type":"trojan","off":false},
              {"name":"JP Tokyo 01","sub":"0","type":"vless","off":false},{"name":"SG Singapore 01","sub":"0","type":"trojan","off":false},
              {"name":"JP Tokyo 02","sub":"3f9a12c0","type":"anytls","off":false},{"name":"HK Hong Kong 03","sub":"3f9a12c0","type":"ss","off":false},
              {"name":"JP Tokyo 01 · spare.yaml","sub":"3f9a12c0","type":"ss","off":true}],
     "profiles":[{"uid":"Lbw7BJYzpand","name":"my-subscription.yaml","type":"local"}],
     "settings":{"claude":{"nodes":["SG Singapore 01","JP Tokyo 01","US Seattle 02"]},
                 "openai":{"nodes":["US Los Angeles 01","JP Tokyo 02"]},
                 "grok":{"nodes":[]},
                 "agy":{"nodes":["US Los Angeles 01","US Seattle 02","US Home 01","US Home 02","JP Tokyo 01","JP Tokyo 02"]},
                 "direct":["203.0.113.7"],"autoUpdateHours":24,"renameDefault":true,"dns":{"on":true,"text":null},
                 "templates":{"domestic":{"on":true,"rules":null},"block":{"on":false,"rules":["DOMAIN-SUFFIX,doubleclick.net"]}}},
     "services":{"claude":{"group":"Claude","auto":"Claude自动选择","live":true,"now":"SG Singapore 01","autoNow":"JP Tokyo 01","missing":[]},
                 "openai":{"group":"OpenAI","auto":"OpenAI自动选择","live":true,"now":"US Los Angeles 01","autoNow":"US Los Angeles 01","missing":[]},
                 "grok":{"group":"Grok","auto":"Grok自动选择","live":false,"now":null,"autoNow":null,"missing":[]},
                 "agy":{"group":"Antigravity","auto":"Antigravity自动选择","live":true,"now":"Antigravity自动选择","autoNow":"US Los Angeles 01","missing":[]}},
     "templates":{"domestic":{"on":true,"custom":false,"count":169},"block":{"on":false,"custom":true,"count":31}},"defaultGroup":"Candy",
     "dns":{"on":true,"custom":false,"overridden":false},
     "manual":{"live":true,"now":"JP Tokyo 01","autoNow":"JP Tokyo 01","auto":"自动选择","members":["自动选择","JP Tokyo 01","SG Singapore 01","US Los Angeles 01","US Seattle 02"]},
     "groups":[{"name":"Streaming","now":"JP Tokyo 01","members":["JP Tokyo 01","SG Singapore 01","US Los Angeles 01","DIRECT"]},
               {"name":"Media","now":"SG Singapore 01","members":["SG Singapore 01","US Los Angeles 01"]}],
     "install":"clash://install-config?url=x",
     "phone":{"on":true,"listening":true,"problem":null,"links":[{"kind":"lan","url":"http://192.168.1.20:4714/clash/phone.yaml?k=demo"},{"kind":"tailnet","url":"http://100.64.0.2:4714/clash/phone.yaml?k=demo"}]}}
    """.utf8))

    static let demoDelays: [String: Int?] = [
        "US Los Angeles 01": 176,
        "US Seattle 02": 214,
        "US Home 01": 342,
        "US Home 02": 368,
        "JP Tokyo 01": 142,
        "JP Tokyo 02": nil,
        "SG Singapore 01": 168,
        "HK Hong Kong 03": 512,
    ]

    static let demoCheck: [ClashCheckRow] = try! JSONDecoder().decode([ClashCheckRow].self, from: Data("""
    [{"id":"claude","title":"Claude","host":"claude.ai","expect":{"kind":"group","group":"Claude"},"ok":true,
      "observed":{"outcome":"proxied","rule":"RuleSet as-claude","path":["Claude","SG Singapore 01"],"exit":{"ip":"203.0.113.9","loc":"SG"},"ms":168}},
     {"id":"openai","title":"OpenAI","host":"chatgpt.com","expect":{"kind":"group","group":"OpenAI"},"ok":false,
      "observed":{"outcome":"proxied","rule":"Match","path":["Manual","HK Hong Kong 03"],"exit":{"ip":"198.51.100.4","loc":"HK"},"ms":512}},
     {"id":"agy","title":"Antigravity","host":"daily-cloudcode-pa.googleapis.com","expect":{"kind":"group","group":"Antigravity"},"ok":true,
      "observed":{"outcome":"proxied","rule":"RuleSet as-agy","path":["Antigravity","Antigravity自动选择","US Los Angeles 01"],"exit":{"ip":"198.51.100.8","loc":"US"},"ms":176}},
     {"id":"domestic","title":"Domestic","host":"www.baidu.com","expect":{"kind":"direct"},"ok":true,"observed":{"outcome":"direct","rule":"RuleSet as-domestic","path":["DIRECT"]}},
     {"id":"block","title":"Ads","host":"ad.doubleclick.net","expect":null,"ok":null,"observed":{"outcome":"proxied","rule":"Match","path":["Manual","HK Hong Kong 03"]}}]
    """.utf8))
}
#endif
