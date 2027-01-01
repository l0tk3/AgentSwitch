import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

/// Onboarding until a Mac is paired, then the tabs; the Face ID cover sits on top of both when enabled, in a window of
/// its own (LockCover).
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var lock
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Only web links open from model output (Markdown.inline also drops other schemes): an agentswitch:// link
        // in a result must not start pairing with a Mac someone else chose. They open in the Mac's shared browser, the
        // page over where the link was (browser-v0 §1 入口, 2026-10-03; LinkOpener); without it, in Safari as before,
        // with why.
        content.environment(\.openURL, OpenURLAction { url in
            guard Markdown.isWebLink(url) else { return .discarded }
            Task { if let said = await model.open(.web(url.absoluteString)) { model.banner = said } }
            return .handled
        })
        .background(SceneHook { [lock] scene in LockCover.shared.attach(scene, lock: lock) })
        // Said once a Mac is paired: over whatever is on the screen (BannerWindow). Before, on the pairing page. Nil
        // while not paired, so that the same words said again once paired are a change (review #3588: the list not
        // saved on the pairing page, and again as the Mac is paired, was not said). What the pairing page said goes as
        // the first Mac is saved (AppModel.save).
        .onChange(of: model.isPaired ? model.banner : nil, initial: true) { _, said in shout(said) }
    }

    private func shout(_ said: String?) {
        guard let said else { return BannerWindow.shared.hide() }
        BannerWindow.shared.show(said) { [model] in if model.banner == said { model.banner = nil } }
    }

    /// `-uiDemoScreen widgets` or `widgetslock`: the Channels widget's views alone (ChannelsWidgetDemo); `island`: the
    /// Live Activity's (LiveIslandDemoView).
    private static var widgetsDemo: String? {
        #if DEBUG
        let s = UserDefaults.standard.string(forKey: "uiDemoScreen")
        return UserDefaults.standard.bool(forKey: "uiDemo") && (s == "widgets" || s == "widgetslock" || s == "island") ? s : nil
        #else
        return nil
        #endif
    }

    @ViewBuilder
    private var content: some View {
        @Bindable var model = model
        @Bindable var edge = model.edge
        // Locked: the app stays as it is under the lock's window (LockCover, lead #2859), sheets and boxes too.
        if Self.widgetsDemo != nil {
            #if DEBUG
            if Self.widgetsDemo == "island" { LiveIslandDemoView() } else { ChannelsWidgetDemo(lock: Self.widgetsDemo == "widgetslock") }
            #endif
        } else {
            Group {
                if model.isPaired {
                    MainTabs()
                        .overlay {
                            if edge.jobFeedbackPill?.isExpanded == true {
                                EdgeJobFeedbackBackdrop {
                                    edge.collapseJobFeedbackPill()
                                }
                                .transition(.opacity)
                            }
                        }
                        .overlay(alignment: .top) {
                            if let pill = edge.jobFeedbackPill {
                                let hasTopBanner = !edge.tunnelSnapshot.activeTunnels.isEmpty || edge.tunnelNotice != nil
                                EdgeJobFeedbackPill(
                                    state: pill,
                                    onToggleExpand: {
                                        edge.toggleJobFeedbackPillExpanded()
                                    },
                                    onOpenAllRecords: {
                                        model.filesShown = false
                                        model.sheet = nil
                                        model.tab = .settings
                                        model.openEdgeToolsRequest += 1
                                        edge.requestFocusRecentActivity()
                                        edge.dismissJobFeedbackPill()
                                    },
                                    onDismiss: {
                                        edge.dismissJobFeedbackPill()
                                    }
                                )
                                .padding(.horizontal, Theme.Space.l)
                                .padding(.top, hasTopBanner ? 10 : 50)
                                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                            }
                        }
                        .animation(reduceMotion ? .easeInOut(duration: 0.18) : .spring(response: 0.30, dampingFraction: 0.86), value: edge.jobFeedbackPill)
                } else {
                    OnboardingView()
                }
            }
            // Drawn in the look kept in the settings (docs/ui-v0.md §8), and built again when it changes. The sheets
            // hang outside that, so Settings — where the look is changed — stays open across the change; each sheet's
            // content follows the look itself.
            .followsLook()
            .sheet(item: Binding(get: { model.incomingPairingLink.map(PendingLink.init) },
                                 set: { model.incomingPairingLink = $0?.text })) { pending in
                PairConfirmView(link: pending.text).followsLook()
            }
            .sheet(item: $model.sheet) { sheet in
                HomeSheetContent(sheet: sheet).followsLook().linkedPageCover(model, inSheet: true)
            }
            .sheet(item: $edge.presentedApproval) { job in
                EdgeApprovalSheet(job: job).followsLook()
            }
            .sheet(item: $edge.presentedTunnelApproval) { req in
                EdgeTunnelApprovalSheet(request: req).followsLook()
            }
            .sheet(item: $edge.presentedRemoteLocalApproval) { item in
                EdgeRemoteLocalApprovalSheet(
                    item: item,
                    nodeName: edge.remoteLocalNodeName ?? model.profile?.name ?? "Mac",
                    originBindingGen: edge.currentRemoteLocalBindingGen,
                    originFingerprint: edge.remoteLocalNodeFingerprint
                ).followsLook()
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if !edge.tunnelSnapshot.activeTunnels.isEmpty {
                        EdgeTunnelBanner(tunnels: edge.tunnelSnapshot.activeTunnels) {
                            Task { await edge.stopAllTunnels() }
                        }
                    }
                    if let notice = edge.tunnelNotice {
                        EdgeTunnelNoticeBanner(message: notice) {
                            edge.dismissTunnelNotice()
                        }
                    }
                }
            }
            .task(id: EdgeSyncKey(
                fingerprint: model.profile?.fingerprint,
                deviceId: model.profile?.deviceId,
                endpoint: model.connection.endpoint,
                activeNodeEnabled: edge.isNodeEnabled(model.profile),
                pairedPorts: Set(model.macs.servers.map(\.port))
            )) {
                edge.updateLifecycle(foreground: model.inFront, appLocked: lock.locked)
                edge.syncConnection(
                    profile: model.profile,
                    api: model.api,
                    endpoint: model.connection.endpoint,
                    allPairedPorts: Set(model.macs.servers.map(\.port))
                )
            }
            .onChange(of: model.inFront) { _, front in
                edge.updateLifecycle(foreground: front, appLocked: lock.locked)
            }
            .onChange(of: lock.locked) { _, locked in
                edge.updateLifecycle(foreground: model.inFront, appLocked: locked)
            }
            // A tapped link's page, over where the link was (LinkOpener).
            .linkedPageCover(model, inSheet: false)
        }
    }
}

/// Adding a Mac (pairing again), opened as a sheet over the tabs.
private struct HomeSheetContent: View {
    let sheet: HomeSheet

    var body: some View {
        switch sheet {
        case .addMac:
            AddMacSheet()
        }
    }
}

/// The entries side by side (docs/terminal-v0.md §1, browser-v0 §1): `Terminals`, `Dispatch` (the dispatch desk, a Chat
/// Room), `Rooms`, `Browser` and `Settings`; their icons are pixel marks (§7.3: the app's mark for the dispatch, a
/// framed terminal window for terminals — `>_` alone means Codex — and a globe for the browser).
///
/// No push: while the app is open the terminals are followed from every tab and page (the badge, the waiting cue, the
/// Live Activity). The rooms and the browser's tabs are read from every tab too (their badges), more often on their own.
struct MainTabs: View {
    @Environment(AppModel.self) private var model
    /// The classic look's tabs: line icons (the system's; the app's mark drawn as lines), the one in use in the accent.
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @Environment(\.colorScheme) private var scheme

    private struct Watch: Equatable {
        let endpoint: APIEndpoint?
        let tab: MainTab
    }

    var body: some View {
        @Bindable var model = model
        TabView(selection: $model.tab) {
            // The pixel look's tabs are the shaded pictures (docs/ui-v0.md §9: tones of the ink, no hue), whole for the
            // tab in use, fainter for the others.
            // Terminals first (2026-11-11, user: 应该把dispatch的图标放在终端后面): the app opens on it, and it is used more.
            TerminalsTab()
                .tabItem { Label { Text("Terminals") } icon: { look.isClassic ? Image(systemName: "terminal") : Image(uiImage: TabIcons.pixel(.terminals, on: model.tab == .terminals, dark: scheme == .dark, signature: paletteSignature)) } }
                .badge(model.terminals.waiting)
                .tag(MainTab.terminals)
            // The dispatch: the dispatch desk's room (DispatchDeskTab). The badge: the desk's unseen messages while one of
            // them names the user.
            DispatchDeskTab()
                .tabItem { Label { Text("Dispatch") } icon: { look.isClassic ? Image(uiImage: TabIcons.classicTasks) : Image(uiImage: TabIcons.pixel(.dispatch, on: model.tab == .dispatch, dark: scheme == .dark, signature: paletteSignature)) } }
                .badge(model.rooms.rooms.first(where: \.desk).map { $0.forYou ? max($0.unread, 1) : 0 } ?? 0)
                .tag(MainTab.dispatch)
            // Chat Room (docs/chatroom-v0.md §10; 2026-11-22, user: iPhone/安卓上的file图标放到terminal顶栏，做成弹出式的……
            // 空出来的放这个chatroom): Files left the bar for the Terminals page's top bar, where it comes up as a sheet.
            // The badge: messages not seen yet.
            RoomsTab()
                .tabItem { Label { Text("Rooms") } icon: { look.isClassic ? Image(systemName: "text.bubble") : Image(uiImage: TabIcons.pixel(.rooms, on: model.tab == .rooms, dark: scheme == .dark, signature: paletteSignature)) } }
                .badge(model.rooms.unread)
                .tag(MainTab.rooms)
            BrowserTab()
                .tabItem { Label { Text("Browser") } icon: { look.isClassic ? Image(systemName: "globe") : Image(uiImage: TabIcons.pixel(.browser, on: model.tab == .browser, dark: scheme == .dark, signature: paletteSignature)) } }
                .badge(model.browser.waiting)
                .tag(MainTab.browser)
            // Settings is a place of the app like the other three, in the bar with them (2026-10-07, user: 设置也放到下面的
            // 液态玻璃面板里): it was a sheet behind a gear on the Dispatch page only.
            SettingsView()
                .tabItem { Label { Text("Settings") } icon: { look.isClassic ? Image(systemName: "gearshape") : Image(uiImage: TabIcons.pixel(.settings, on: model.tab == .settings, dark: scheme == .dark, signature: paletteSignature)) } }
                .tag(MainTab.settings)
        }
        .tint(look.isClassic ? Theme.signal : Theme.ink)
        .minimizesTabBarOnScroll()
        // The Mac's files (docs/files-v0.md §5), up from the foot over whatever tab is shown: `Done` or a swipe down
        // puts it away.
        .sheet(isPresented: $model.filesShown) { FilesTab(inSheet: true).followsLook() }
        // The rooms, from every tab (the badge); often while the Rooms tab is on screen, seldom from a Mac without them.
        .task(id: Watch(endpoint: model.connection.endpoint, tab: model.tab)) {
            while !Task.isCancelled {
                await model.rooms.refresh(model.api)
                let every = model.rooms.unsupported ? RoomsStore.unsupportedInterval
                    : model.tab == .rooms || (model.tab == .dispatch && !model.rooms.rooms.contains(where: \.desk))
                    ? RoomsStore.pollInterval : RoomsStore.backgroundInterval
                try? await Task.sleep(for: every)
            }
        }
        .task(id: model.connection.endpoint) {
            while !Task.isCancelled {
                await model.refreshTerminals()
                try? await Task.sleep(for: TerminalsTab.pollInterval)
            }
        }
        // Where the Mac is now, asked again now and then for as long as this connection lasts (the connection itself
        // asked once when it was made).
        .task(id: model.connection.endpoint) {
            guard model.connection.endpoint != nil else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: AppModel.addressRefreshInterval)
                guard !Task.isCancelled else { break }
                await model.refreshAddresses()
            }
        }
        .task(id: Watch(endpoint: model.connection.endpoint, tab: model.tab)) {
            while !Task.isCancelled {
                await model.browser.refreshList(model.browserAPI)
                let every = model.browser.unsupported ? BrowserStore.unsupportedInterval
                    : model.tab == .browser ? BrowserStore.pollInterval : BrowserStore.backgroundInterval
                try? await Task.sleep(for: every)
            }
        }
    }
}

extension View {
    /// The tab bar gets out of the way of a list being read (2026-10-07, user: 是不是应该弄一个自动隐藏？你找一下 Apple 的自动
    /// 隐藏逻辑规范). Apple's own behaviour for it, not one of ours:
    /// - `tabBarMinimizeBehavior(.onScrollDown)` (iOS 26): "Minimize the tab bar when downwards scrolling starts", on
    ///   iPhone only; it "becomes smaller so that the content behind it has more room" and is restored on scrolling back
    ///   up. The default (`automatic`) on iOS is that it "does not minimize".
    /// - Human Interface Guidelines, Tab bars: "A person can exit the minimized state by tapping a tab or scrolling to
    ///   the top of the view", and "Make sure the tab bar is visible when people navigate to different sections of your
    ///   app. If you hide the tab bar, people can forget which area of the app they're in" — so it is made smaller, never
    ///   taken away, and a page of one thing (a terminal, a task) still hides it as before.
    /// Before iOS 26 the bar has no such state and stays as it is.
    @ViewBuilder func minimizesTabBarOnScroll() -> some View {
        if #available(iOS 26.0, *) { tabBarMinimizeBehavior(.onScrollDown) } else { self }
    }
}

/// The tab icons: pixel sprites as template images (the tab bar tints them), whole points per cell.
enum TabIcons {
    static let tasks = image(PixelArt.markRows, pixel: 2)
    static let terminals = image(PixelArt.terminalWindow, pixel: 3)
    static let browser = image(PixelArt.globe, pixel: 2)
    /// The Dispatch tab's lanes as lines, for the classic look's tab bar.
    @MainActor static let classicTasks = ClassicLanes.image(height: 22)

    /// A shaded picture in its own tones (not tinted), for a dark or a light tab bar: each cell a whole number of
    /// pixels (5 on a 3× screen), fainter when its tab is not the one in use.
    @MainActor static func shaded(_ sprite: ShadedSprite, on: Bool, dark: Bool) -> UIImage {
        let key = "\(sprite.rows.joined())|\(on)|\(dark)"
        if let made = shadedMade[key] { return made }
        let scale = UITraitCollection.current.displayScale
        let cell = max(1, (1.6 * scale).rounded()) / scale
        let size = CGSize(width: (CGFloat(sprite.width) * cell).rounded(.up), height: (CGFloat(sprite.height) * cell).rounded(.up))
        let image = UIGraphicsImageRenderer(size: size).image { context in
            for c in sprite.cells(dark: dark) {
                UIColor(rgb: c.rgb).withAlphaComponent(on ? 1 : 0.55).setFill()
                context.fill(CGRect(x: CGFloat(c.x) * cell, y: CGFloat(c.y) * cell, width: cell, height: cell))
            }
        }
        .withRenderingMode(.alwaysOriginal)
        shadedMade[key] = image
        return image
    }

    /// Flat 1–2 tone Pixel Design System v3 tab icon rendered on exact physical pixels (`tier: .nav`).
    @MainActor static func pixel(_ icon: PixelIcon, on: Bool, dark: Bool, signature: String = "") -> UIImage {
        let palette = ResolvedPalette.current(dark: dark, look: .pixel)
        let rgb = on ? palette.ink.hex : palette.ink2.hex
        let key = "v3|\(icon.rawValue)|\(on)|\(dark)|\(rgb)"
        if let made = shadedMade[key] { return made }
        let scale = UITraitCollection.current.displayScale
        let image = icon.uiImage(tier: .nav, color: UIColor(rgb: rgb), scale: scale)
        shadedMade[key] = image
        return image
    }

    @MainActor private static var shadedMade: [String: UIImage] = [:]

    static func image(_ rows: [String], pixel: CGFloat) -> UIImage {
        let lit = PixelArt.sprite(rows.map { row in String(row.map { $0 == "." ? Character(".") : Character("#") }) })
        let size = CGSize(width: CGFloat(rows.first?.count ?? 0) * pixel, height: CGFloat(rows.count) * pixel)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor.black.setFill()
            for cell in lit { context.fill(CGRect(x: CGFloat(cell.x) * pixel, y: CGFloat(cell.y) * pixel, width: pixel, height: pixel)) }
        }
        .withRenderingMode(.alwaysTemplate)
    }
}

private struct PendingLink: Identifiable {
    let text: String
    var id: String { text }
}

private struct EdgeSyncKey: Equatable {
    let fingerprint: String?
    let deviceId: String?
    let endpoint: APIEndpoint?
    let activeNodeEnabled: Bool
    let pairedPorts: Set<Int>
}

/// What the app says in passing (`AppModel.banner`) once a Mac is paired, in a window of its own over the pages, the
/// sheets and what is shown full screen; under the lock's and a box's (PixelBoxWindow) windows. Set from a room page or
/// a link's page it was shown only on the pairing page, not on the screen then (lead #3507). Away when tapped or after
/// a few seconds; only the strip takes a touch, the page under it the rest, and it never takes the keyboard.
@MainActor
final class BannerWindow {
    static let shared = BannerWindow()
    private var window: PassWindow?
    private var shown = 0

    static let seconds: Double = 4

    func show(_ text: String, gone: @escaping @MainActor () -> Void) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        shown += 1
        let mine = shown
        let away: @MainActor () -> Void = { [weak self] in
            guard let self, self.shown == mine else { return }
            self.hide()
            gone()
        }
        let w = window ?? PassWindow(windowScene: scene)
        w.windowLevel = .alert - 1
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: BannerStrip(text: text, close: away) { [weak w] rect in w?.strip = rect }
            .environment(\.interfaceLook, InterfaceLook.current))
        host.view.backgroundColor = .clear
        w.strip = .zero
        w.rootViewController = host
        // Locked: under the lock's window, and out of VoiceOver's way (as PixelBoxWindow).
        w.accessibilityElementsHidden = LockCover.shared.up
        w.isHidden = false
        window = w
        if !LockCover.shared.up { UIAccessibility.post(notification: .announcement, argument: text) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(BannerWindow.seconds))
            away()
        }
    }

    func hide() {
        shown += 1
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
    }

    /// Takes a touch only on the strip.
    final class PassWindow: UIWindow {
        var strip: CGRect = .zero

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            strip.contains(point) ? super.hitTest(point, with: event) : nil
        }
    }
}

/// The strip: the classic look's a rounded card of material, the pixel look's a square on the cell grid, an ink frame
/// and a dithered shadow; at the top, under the status bar.
private struct BannerStrip: View {
    let text: String
    let close: @MainActor () -> Void
    let placed: (CGRect) -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack {
            strip
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { placed($0) }
                .onTapGesture { close() }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(text)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { close() }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, 6)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private var strip: some View {
        let words = Text(text).font(.footnote).foregroundStyle(Theme.ink).multilineTextAlignment(.center)
            .lineLimit(4).fixedSize(horizontal: false, vertical: true)
        if look.isClassic {
            words.padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .floatingShadow()
        } else {
            words.padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.base)
                .overlay(Rectangle().strokeBorder(Theme.ink, lineWidth: 1))
                .background(DitherShadow().offset(x: 4, y: 4))
        }
    }
}

/// Hands over the window scene the root is in, once it is on the screen.
private struct SceneHook: UIViewRepresentable {
    let found: (UIWindowScene) -> Void

    func makeUIView(context: Context) -> Probe { Probe(found: found) }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        let found: (UIWindowScene) -> Void

        init(found: @escaping (UIWindowScene) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { found(scene) }
        }
    }
}

/// What the lock's window shows (LockCover). It asks for Face ID by itself when the app is in front (LockCover).
struct LockView: View {
    @Environment(AppLock.self) private var lock
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            VStack(spacing: 20) {
                PixelSprite(rows: PixelArt.lock, pixel: 6, color: .secondary, strength: 0.9, cell: 7.0 / 3)
                Text("AgentSwitch Locked").font(.title3.bold())
                Button { Task { await lock.unlock() } } label: { ButtonWord("Unlock with \(lock.biometryName)") }
                    .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
                if let error = lock.lastError {
                    Text(error).font(.footnote).foregroundStyle(Theme.failed).multilineTextAlignment(.center)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background)
        } else {
            ZStack {
                Theme.base.ignoresSafeArea()
                Scanlines().ignoresSafeArea()
                VStack(spacing: 18) {
                    HStack {
                        Text("// LOCKED").mono(11).foregroundStyle(Theme.inkDim)
                        Spacer()
                    }
                    PixelIconView(icon: .lock, tier: .hero, color: Theme.ink)
                        .padding(.top, 4)
                    Text("AgentSwitch Locked")
                        .mono(17, weight: .semibold)
                        .foregroundStyle(Theme.ink)
                    Button { Task { await lock.unlock() } } label: { ButtonWord("Unlock with \(lock.biometryName)") }
                        .buttonStyle(SquareButtonStyle(prominent: true, expand: false))
                    if let error = lock.lastError {
                        Text(error).font(.footnote).foregroundStyle(Theme.failed).multilineTextAlignment(.center)
                    }
                }
                .padding(24)
                .frame(maxWidth: 320)
                .background(Theme.panel)
                .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
                .background(DitherShadow().offset(x: 6, y: 6))
                .padding(.horizontal, 28)
            }
        }
    }
}

#Preview("Home") {
    RootView().environment(AppModel.preview()).environment(AppLock())
}
