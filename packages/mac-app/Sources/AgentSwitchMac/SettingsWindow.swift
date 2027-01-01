import AgentSwitchMacCore
import AppKit
import SwiftUI

/// Opens the settings window on a page, from anywhere in the app.
@MainActor enum SettingsOpener {
    static var show: (SettingsTab) -> Void = { _ in }
    /// Opens Settings › Dispatch on a specific node (`nil`: this Mac).
    static var showDesk: (String?) -> Void = { _ in }
}

/// Logical sidebar groups in Settings (Batch 1B): App / Workspace / Connect / Privacy & System.
enum SettingsGroup: String, CaseIterable, Identifiable {
    case app, workspace, connect, privacyAndSystem

    var id: String { rawValue }

    var title: String {
        switch self {
        case .app: return "App"
        case .workspace: return "Workspace"
        case .connect: return "Connect"
        case .privacyAndSystem: return "Privacy & System"
        }
    }

    var tabs: [SettingsTab] {
        switch self {
        case .app: return [.general, .appearance]
        case .workspace: return [.agents, .desk, .channels, .terminals]
        case .connect: return [.pairing, .nodes, .edgeTools, .network]
        case .privacyAndSystem: return [.redaction, .storage, .environment]
        }
    }
}

/// The settings window's pages; the raw value is what `-openSettings <page>` takes.
enum SettingsTab: String, CaseIterable, Identifiable {
    // App
    case general, appearance
    // Workspace
    case agents, desk, channels, terminals
    // Connect
    case pairing, nodes, edgeTools = "edge", network
    // Privacy & System
    case redaction, storage, environment

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .agents: return "Agents & Profiles"
        case .desk: return "Dispatch"
        case .channels: return "Channels"
        case .terminals: return "Terminals"
        case .pairing: return "Pairing"
        case .nodes: return "Nodes"
        case .edgeTools: return "Edge Tools"
        case .network: return "Network"
        case .redaction: return "Redaction"
        case .storage: return "Storage"
        case .environment: return "Environment"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "circle.lefthalf.filled"
        case .agents: return "shippingbox"
        case .desk: return "person.crop.circle.badge.checkmark"
        case .channels: return "bubble.left.and.bubble.right"
        case .terminals: return "terminal"
        case .pairing: return "qrcode"
        case .nodes: return "point.3.connected.trianglepath.dotted"
        case .edgeTools: return "cpu"
        case .network: return "network"
        case .redaction: return "eye.slash"
        case .storage: return "internaldrive"
        case .environment: return "checklist"
        }
    }

    var pixelIcon: PixelIcon {
        switch self {
        case .general: return .settingsGeneral
        case .appearance: return .settingsAppearance
        case .agents: return .settingsAgents
        case .desk: return .settingsDesk
        case .channels: return .settingsChannels
        case .terminals: return .settingsTerminals
        case .pairing: return .settingsPairing
        case .nodes: return .settingsNodes
        case .edgeTools: return .sparkle
        case .network: return .settingsNetwork
        case .redaction: return .settingsRedaction
        case .storage: return .settingsStorage
        case .environment: return .settingsEnv
        }
    }
}

/// Opens the settings window from a view (the window is AppKit-owned, not a SwiftUI scene).
struct ShowSettingsAction {
    let action: @MainActor (SettingsTab?) -> Void

    @MainActor func callAsFunction(_ tab: SettingsTab?) { action(tab) }
}

/// Opens the main window (docs/dispatch-v0.md §1), on a page or on the one it showed last.
struct ShowMainWindowAction {
    let action: @MainActor (MainPage?) -> Void

    @MainActor func callAsFunction(_ page: MainPage? = nil) { action(page) }
}

struct QuitAction {
    let action: @MainActor () -> Void

    @MainActor func callAsFunction() { action() }
}

extension EnvironmentValues {
    @Entry var showSettings = ShowSettingsAction { _ in }
    @Entry var showMainWindow = ShowMainWindowAction { _ in }
    @Entry var quitApp = QuitAction { NSApp.terminate(nil) }
}

@MainActor
@Observable
final class SettingsNavigation {
    enum AppearanceSubpage: Equatable {
        case root
        case holidays
    }

    var tab: SettingsTab = .general
    /// Subpage inside Settings › Appearance (`root` or `Holiday Themes`).
    var appearanceSubpage: AppearanceSubpage = .root
    /// Where in Agents one is, and of which node.
    let agents = AgentSettingsState()
    /// Which node Settings › Dispatch is showing (`nil`: this Mac).
    var deskNode: String?
    /// Which node Settings › Channels is showing (`nil`: this Mac).
    var channelsNode: String?
    /// The first-run wizard's current step while it is open over the window (docs/control-v0.md §6).
    var wizardStep: SetupStep?
    @ObservationIgnored let wizardStore: SetupWizardStore

    init(wizardStore: SetupWizardStore = SetupWizardStore(defaults: .standard)) {
        self.wizardStore = wizardStore
    }

    /// A page from its beginning: Agents and Appearance reset to their roots when selected.
    func select(_ next: SettingsTab) {
        if next == .agents, agents.place != .list { agents.go(.list) }
        if next == .appearance, appearanceSubpage != .root { appearanceSubpage = .root }
        if next != tab { tab = next }
    }

    /// One agent's page, of this Mac.
    func openAgent(_ id: String) {
        agents.pick(nil)
        agents.go(.agent(id))
        tab = .agents
    }

    /// Settings › Dispatch for `node` (`nil`: this Mac).
    func openDesk(node: String?) {
        deskNode = node
        select(.desk)
    }

    /// The header's words: the page's name, or the active drill-in subpage.
    var title: String {
        if tab == .agents { return agents.title }
        if tab == .appearance, appearanceSubpage == .holidays { return "Holiday Themes" }
        return tab.title
    }

    func openWizard(at step: SetupStep = .executors) { wizardStep = step }

    /// 继续 / 跳过此步: the step counts as passed either way, and the progress is saved before the next one shows.
    func advanceWizard(from step: SetupStep) {
        wizardStore.save((wizardStore.load() ?? .fresh).completing(step))
        wizardStep = step.next
    }

    func backWizard(from step: SetupStep) { wizardStep = step.previous ?? step }

    /// 完成 or 跳过引导: recorded, never opened by itself again.
    func closeWizard(_ outcome: SetupWizardState.Outcome, at step: SetupStep) {
        let state = wizardStore.load() ?? .fresh
        let passed = outcome == .completed ? state.completing(step) : state
        wizardStore.save(passed.closing(outcome, at: Date()))
        wizardStep = nil
    }
}

/// The settings window, hosted in AppKit so it can be opened from anywhere (menu, first run, launch arguments)
/// and brought to the front of an LSUIElement app.
@MainActor
final class SettingsWindowController {
    let navigation = SettingsNavigation()
    private let model: AppModel
    private(set) var window: NSWindow?
    /// Told when the window opens (true) or closes (false), for the Dock icon.
    var onVisibilityChange: (Bool) -> Void = { _ in }
    private var closeObserver: NSObjectProtocol?
    private var pageObserver: NSObjectProtocol?
    private var keyMonitor: Any?

    init(model: AppModel) {
        self.model = model
        navigation.agents.onProfilesChanged = { [weak model] node in
            model?.notifyProfilesChanged(node: node)
        }
        pageObserver = NotificationCenter.default.addObserver(forName: Self.pageRequest, object: nil, queue: .main) { [weak self] note in
            let tab = (note.userInfo?["tab"] as? String).flatMap(SettingsTab.init(rawValue:))
            MainActor.assumeIsolated { self?.show(tab) }
        }
    }

    func show(_ tab: SettingsTab? = nil) {
        if let tab { navigation.select(tab) }
        let window = self.window ?? makeWindow()
        self.window = window
        onVisibilityChange(true)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens Settings › Dispatch pre-selected to `node` (`nil`: this Mac).
    func showDesk(node: String?) {
        navigation.openDesk(node: node)
        show(nil)
    }

    /// Opens the settings window on `tab` from a view that has no hold of the controller.
    nonisolated static func request(_ tab: SettingsTab) {
        NotificationCenter.default.post(name: pageRequest, object: nil, userInfo: ["tab": tab.rawValue])
    }

    private nonisolated static let pageRequest = Notification.Name("AgentSwitchShowSettingsPage")

    /// The first-run wizard over the window (docs/control-v0.md §6), on 环境 so the checklist is behind it.
    func showWizard(at step: SetupStep) {
        show(.environment)
        navigation.openWizard(at: step)
    }

    /// The window, not yet on screen; `-designPreview` draws the same one off-screen. System Settings style: a sidebar
    /// under a unified toolbar that carries the page title and the page's own actions (SwiftUI bridges both).
    static func makeWindow(model: AppModel, navigation: SettingsNavigation, windowClass: NSWindow.Type = NSWindow.self,
                           appearance: NSAppearance? = nil) -> NSWindow {
        let base = SettingsView().environment(model).environment(navigation).followsWindow()
        #if DEBUG
        let root = DesignPreview.wrapSettings(base)
        #else
        let root = base
        #endif
        let window = windowClass.init(contentRect: NSRect(origin: .zero, size: contentSize),
                                      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                      backing: .buffered, defer: false)
        window.appearance = appearance
        let classic = InterfaceLook.current.isClassic
        let controller = SettingsHosting(rootView: root)
        controller.bridge(classic: classic)
        if classic {
            window.toolbar = NSToolbar(identifier: "settings")
            window.toolbarStyle = .unified
            window.titlebarAppearsTransparent = false
            window.titleVisibility = .visible
        } else {
            window.toolbar = nil
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
        window.contentViewController = controller
        window.title = "AgentSwitch Settings"
        window.setContentSize(contentSize)
        window.isReleasedWhenClosed = false
        return window
    }

    static let contentSize = NSSize(width: 780, height: 560)

    private func makeWindow() -> NSWindow {
        let window = SettingsWindowController.makeWindow(model: model, navigation: navigation)
        window.center()
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onVisibilityChange(false) }
        }
        watchEditKeys()
        return window
    }

    /// ⌘C ⌘V ⌘X ⌘A ⌘Z ⇧⌘Z in the window's fields and editors and in its sheets: a menu bar app has no Edit menu to send
    /// them (the main window does the same, MainWindowController.edit).
    private func watchEditKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let key = event
            let taken = MainActor.assumeIsolated { self?.edit(key) ?? false }
            return taken ? nil : event
        }
    }

    private func edit(_ event: NSEvent) -> Bool {
        guard let window, let target = event.window, target === window || target.sheetParent === window,
              target.firstResponder is NSText else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else { return false }
        let action: Selector? = switch (event.charactersIgnoringModifiers?.lowercased() ?? "", flags.contains(.shift)) {
        case ("c", false): #selector(NSText.copy(_:))
        case ("v", false): #selector(NSText.paste(_:))
        case ("x", false): #selector(NSText.cut(_:))
        case ("a", false): #selector(NSText.selectAll(_:))
        case ("z", false): Selector(("undo:"))
        case ("z", true): Selector(("redo:"))
        default: nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: target)
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.paletteStamp) private var paletteStamp
    @State private var pixelBar = SettingsPixelBar()

    var body: some View {
        let _ = paletteStamp
        Group {
            if look.isClassic {
                classicBody
            } else {
                pixelBody
            }
        }
        .background(WindowTitle(title: navigation.title, classic: look.isClassic))
        .frame(minWidth: 720, minHeight: 480)
        .tint(.brand)
        .sheet(isPresented: wizardShown) {
            SetupWizardView().environment(model).environment(navigation)
        }
    }

    private var classicBody: some View {
        NavigationSplitView {
            List(selection: selection) {
                ForEach(SettingsGroup.allCases) { group in
                    Section(group.title) {
                        ForEach(group.tabs) { tab in
                            // Agents / Edge Tools: show compact count without SwiftUI `.badge`'s wide trailing
                            // reservation that clips "Edge Tools" in the sidebar (`#6709`). Keep `.tag` last so
                            // macOS 27 list selection hits every row.
                            let count = sidebarBadge(for: tab)
                            HStack(spacing: 4) {
                                Label(tab.title, systemImage: tab.symbol)
                                    .lineLimit(1)
                                if count > 0 {
                                    Spacer(minLength: 2)
                                    Text(verbatim: "\(count)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                }
                            }
                            .tag(tab)
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 228, ideal: 238, max: 264)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    if holidayTheme.decorationsActive {
                        Color.clear.frame(height: ChristmasFairyLightsStrip.height(classic: true))
                    }
                    ErrorBanner()
                    page(navigation.tab)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if holidayTheme.decorationsActive {
                    // Single continuous sky wash + particles across the garland into the form top inset (zero seam below the garland).
                    ChristmasSnowfallBand(height: holidayTheme.isNewYear ? 54 : 50, density: 20)
                    ChristmasFairyLightsStrip()
                }
            }
            // Every page has something in the toolbar: a page with nothing there had a lower bar, with the window's
            // lights and its title somewhere else than on the pages with a button (user #401).
            .toolbar { ToolbarKeeper() }
        }
        .navigationTitle(navigation.title)
    }

    private var pixelBody: some View {
        HStack(spacing: 0) {
            // The page's refresh is its own to take away as it goes (review #2815): cleared here on every click, a click
            // on the page already shown took it away for good.
            PixelSettingsSidebar(selected: navigation.tab, agentUpdates: model.agentUpdateCount, edgePending: model.edgeTools.pending.count) { navigation.select($0) }
            HairRule(color: Look.line, vertical: true)
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    ZStack {
                        WindowDragArea()
                        HStack(spacing: 8) {
                            if navigation.tab == .agents, let back = navigation.agents.backTitle {
                                PixelSettingsBackButton(title: back) { navigation.agents.back() }
                                Text("/").foregroundStyle(Look.faint)
                            }
                            if navigation.tab == .appearance, navigation.appearanceSubpage == .holidays {
                                PixelSettingsBackButton(title: "Appearance") { navigation.appearanceSubpage = .root }
                                Text("/").foregroundStyle(Look.faint)
                            }
                            Text(navigation.title)
                                .foregroundStyle(Look.ink)
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            if navigation.tab == .agents {
                                if navigation.agents.showsNode { AgentsNodePicker(state: navigation.agents) }
                                if navigation.agents.place == .list { AgentsCheckButton(state: navigation.agents).buttonStyle(PixelSettingsButtonStyle()) }
                            }
                            if navigation.tab == .desk {
                                SettingsNodePicker(node: Bindable(navigation).deskNode)
                            }
                            if navigation.tab == .channels {
                                SettingsNodePicker(node: Bindable(navigation).channelsNode)
                            }
                            if let action = pixelBar.refreshAction {
                                PixelSettingsRefreshButton(action: action)
                            }
                        }
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 24)
                    }
                    .frame(height: 44)
                    if holidayTheme.decorationsActive {
                        ChristmasFairyLightsStrip()
                    }
                }
                .background(alignment: .top) {
                    if holidayTheme.decorationsActive {
                        ChristmasWinterSky(height: 44 + ChristmasFairyLightsStrip.height(classic: false))
                    }
                }
                HairRule(color: Look.line)
                ErrorBanner()
                page(navigation.tab)
                    .id(navigation.tab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(alignment: .top) {
                        if holidayTheme.decorationsActive {
                            ChristmasSnowfallBand(height: holidayTheme.isNewYear ? 104 : 72, density: 22, includeSky: false)
                        }
                    }
            }
            .background(Look.ground)
        }
        .ignoresSafeArea(.container, edges: .top)
        .environment(\.settingsPixelBar, pixelBar)
    }

    private var wizardShown: Binding<Bool> {
        Binding(get: { navigation.wizardStep != nil }, set: { if !$0 { navigation.wizardStep = nil } })
    }

    private var selection: Binding<SettingsTab?> {
        Binding(get: { navigation.tab }, set: { if let tab = $0 { navigation.select(tab) } })
    }

    private func sidebarBadge(for tab: SettingsTab) -> Int {
        switch tab {
        case .agents: return model.agentUpdateCount
        case .edgeTools: return model.edgeTools.pending.count
        default: return 0
        }
    }

    @ViewBuilder
    private func page(_ tab: SettingsTab) -> some View {
        switch tab {
        case .general: GeneralView()
        case .appearance: AppearanceSettingsView()
        case .agents: AgentsSettingsView()
        case .desk: DispatchDeskView()
        case .channels: RoomSettingsView()
        case .terminals: TerminalsSettingsView()
        case .pairing: PairingView()
        case .nodes: NodesView()
        case .edgeTools: EdgeToolsSettingsView()
        case .network: NetworkSettingsView()
        case .redaction: RedactionSettingsView()
        case .storage: StorageSettingsView()
        case .environment: EnvironmentView()
        }
    }
}

/// Something in the toolbar that is not seen, so that the window keeps its toolbar on every page.
private struct ToolbarKeeper: ToolbarContent {
    var body: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { nothing }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) { nothing }
        }
    }

    private var nothing: some View { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
}

/// The Pixel Settings left navigation sidebar (`Look.deck`, 11×11 pixel icons, sharp signal selection bar, `[n]` badge).
private struct PixelSettingsSidebar: View {
    let selected: SettingsTab
    let agentUpdates: Int
    var edgePending: Int = 0
    let choose: (SettingsTab) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WindowDragArea().frame(height: 44)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(SettingsGroup.allCases.enumerated()), id: \.element.id) { idx, group in
                        Text("// \(group.title)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Look.faint)
                            .padding(.horizontal, 16)
                            .padding(.top, idx == 0 ? 6 : 12)
                            .padding(.bottom, 3)
                        ForEach(group.tabs) { tab in
                            PixelSettingsSidebarRow(
                                tab: tab,
                                current: tab == selected,
                                badge: tab == .agents ? agentUpdates : (tab == .edgeTools ? edgePending : 0)
                            ) { choose(tab) }
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 226)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Look.deck)
    }
}

private struct PixelSettingsSidebarRow: View {
    let tab: SettingsTab
    let current: Bool
    let badge: Int
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                PixelIconView(icon: tab.pixelIcon, color: current || hovering ? Look.ink : Look.ink2)
                    .frame(width: 14, alignment: .center)
                Text(tab.title)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(current || hovering ? Look.ink : Look.ink2)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if badge > 0 {
                    Text(verbatim: "[\(badge)]")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.waiting)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? Look.raised : hovering ? Look.hover : Color.clear)
            .overlay(alignment: .leading) {
                if current { Rectangle().fill(Color.signal).frame(width: 2) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// `‹ Agents`: the page before this one.
private struct PixelSettingsBackButton: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                PixelIconView(icon: .chevronLeft, color: hovering ? Look.ink : Look.ink2)
                Text(title).foregroundStyle(hovering ? Look.ink : Look.ink2).lineLimit(1)
            }
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
        .help("Back to \(title)")
    }
}

private struct PixelSettingsRefreshButton: View {
    let action: SettingsPixelBar.Action
    @State private var hovering = false

    var body: some View {
        Button(action: action.run) {
            PixelIconView(icon: .refresh, color: action.disabled ? Look.faint : hovering ? Look.ink : Look.ink2)
                .frame(width: 26, height: 24)
                .background(hovering && !action.disabled ? Look.hover : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action.disabled)
        .onHover { hovering = $0 }
        .help(action.help)
        .accessibilityLabel(action.help)
    }
}

/// The settings window's content: the classic look's toolbar is SwiftUI's, bridged into the window's; the pixel look
/// draws its own bar and bridges the title only. Set again as the look changes under an open window (review #2816: made
/// in the pixel look, the classic look's toolbar then stayed empty — its Refresh and Check Again gone).
@MainActor
private protocol SettingsBridging: AnyObject {
    func bridge(classic: Bool)
}

private final class SettingsHosting<Content: View>: NSHostingController<Content>, SettingsBridging {
    func bridge(classic: Bool) {
        let options: NSHostingSceneBridgingOptions = classic ? [.title, .toolbars] : [.title]
        if sceneBridgingOptions != options { sceneBridgingOptions = options }
    }
}

/// The page title in the toolbar, as System Settings does, and live chrome switch when toggling Pixel <-> Classic.
private struct WindowTitle: NSViewRepresentable {
    let title: String
    let classic: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let title = title
        let classic = classic
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.title = title
            (window.contentViewController as? SettingsBridging)?.bridge(classic: classic)
            if classic {
                if window.toolbar == nil {
                    window.toolbar = NSToolbar(identifier: "settings")
                    window.toolbarStyle = .unified
                }
                if window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = false }
                if window.titleVisibility != .visible { window.titleVisibility = .visible }
            } else {
                if window.toolbar != nil { window.toolbar = nil }
                if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
                if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            }
        }
    }
}

/// The model's last error, above any page until dismissed.
struct ErrorBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let message = model.errorMessage {
            VStack(spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    LookGlyph(icon: .warning, symbol: "exclamationmark.triangle.fill", size: 12).foregroundStyle(Color.attention)
                    Text(message).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Close") { model.errorMessage = nil }.controlSize(.small)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                Divider()
            }
        }
    }
}
