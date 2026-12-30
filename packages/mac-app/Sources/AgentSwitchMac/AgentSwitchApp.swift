import AgentSwitchMacCore
import AppKit
import OSLog
import SwiftUI

private let presentationLog = Logger(subsystem: "com.agentswitch.mac", category: "presentation")

@main
struct AgentSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        SoftType.apply()
        // Every scroll view in the app: a thin bar over the content, there while scrolling — the app's own answer to
        // the system's "Show scroll bars", so that "Always" does not put a wide grey track beside every list
        // (user #487: 全都更改到简洁模式中的那种样式). Read by AppKit when a scroll view is made.
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    var body: some Scene {
        // Hidden while this copy only waits on a newly installed one (AppModel.installUpdate).
        MenuBarExtra(isInserted: Binding(get: { !delegate.model.updating && !AppDelegate.previewOnly && !AppDelegate.liveDemoOnly && !AppDelegate.probeOnly }, set: { _ in })) {
            MenuContentView()
                .environment(delegate.model)
                .environment(\.showSettings, ShowSettingsAction { [delegate] tab in delegate.settings.show(tab) })
                .environment(\.showMainWindow, ShowMainWindowAction { [delegate] page in delegate.mainWindows.show(page) })
                .environment(\.quitApp, QuitAction { [delegate] in delegate.quit() })
                // The mark stops while the panel is closed (ui-v0 §7.4).
                .followsWindow()
        } label: {
            MenuBarIcon(level: delegate.model.overallLevel, waiting: delegate.model.waitingCount)
        }
        .menuBarExtraStyle(.window)
        // The menus across the top of the screen (AppMenus.swift, user #584).
        .commands { AppMenus(delegate: delegate) }
    }
}

/// The app's text is drawn without the system's font smoothing — the thickening of strokes macOS adds to text —, as
/// a browser's `antialiased` text is, which is how both agents' own desktop apps (Electron) look: lighter, softer
/// (docs/ui-v0.md §8, 2026-10-07; user, of Codex's conversation: 字体看上去比我们的app柔和). Measured on a specimen of
/// the same paragraph: the size and the leading are a small part of it, this is most of it. The system reads the
/// setting (`AppleFontSmoothing`, this app's own) once, when it first draws text: it is written as the app starts,
/// before anything is drawn. A value someone set by hand (`defaults write`) is left as it is.
enum SoftType {
    static let key = "AppleFontSmoothing"

    static func apply(_ defaults: UserDefaults = .standard) {
        if defaults.object(forKey: key) == nil { defaults.set(0, forKey: key) }
    }
}

/// Owns the model, stops the children before the app quits, and turns SIGTERM/SIGINT into a normal quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    // Only the app supplies the real Keychain reader. Each daemon launch reads it after preflight.
    let model = AppModel(vaultKey: { VaultKey.hex() })
    lazy var settings = SettingsWindowController(model: model)
    lazy var passwords = PasswordsWindowController(model: model)
    lazy var edgeApproval = EdgeApprovalPanelController(model: model, openSettings: { [weak self] in self?.settings.show(.edgeTools) })
    /// The main window, Dispatch and Terminals (docs/dispatch-v0.md §1), and one more for each node opened in a window
    /// of its own (docs/mesh-v0.md §9 B 2).
    lazy var mainWindows = MainWindows(model: model)
    var main: MainWindowController { mainWindows.main }
    /// Terminals in windows of their own, beside the main window (docs/dispatch-v0.md §1 单独的窗口).
    lazy var windows = TerminalWindows(client: { [model] in model.client })
    /// The menu bar's Live Activity (assistant-v0 §4): its own status item, left of the app's. A terminal opens on the
    /// main window's Terminals page; what is on screen there in the window in use needs no telling.
    lazy var live = LiveActivity(model: model, openTerminal: { [weak self] id, node in self?.mainWindows.show(terminal: id, node: node) },
                                 watching: { [weak self] in (self?.mainWindows.watchingTerminals ?? []).union(self?.windows.watching ?? []) },
                                 openRoom: { [weak self] id, node in self?.mainWindows.show(room: id, node: node) },
                                 watchingRooms: { [weak self] in self?.mainWindows.watchingRooms ?? [] })
    /// Which of our windows are open: the Dock icon shows while any is.
    private var openWindows: Set<String> = []
    /// The last of our windows that had the keyboard (a node's main window, a terminal's own, Settings…): what the Dock
    /// icon brings forward (user #357: 点 Dock 图标应该把最后一次活跃的窗口带到台前，不是本机的窗口).
    private weak var lastActive: NSWindow?
    private var keyObserver: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private var lookObserver: NSObjectProtocol?
    private var themeObserver: NSObjectProtocol?
    private var christmasTimer: Timer?
    private var christmasObservers: [NSObjectProtocol] = []
    /// The last page shown in a profile's browser that its window was brought forward for (`LiveSnapshot.Shown.at`).
    private var lastShownAt: Double?
    private var shutdownDone = false
    private var quitting = false
    /// This copy holds the lock and started the runtime (a second copy that hands over never does).
    private var running = false
    /// Held until the process exits: this copy is the one that looks after the children of its AGENTSWITCH_HOME.
    private var instanceLock: InstanceLock?
    /// Posted by a second copy that found the lock taken; the object is the lock file's path, so only the copy
    /// holding that lock reacts. It carries no payload, and all it does is bring up the settings window.
    static let anotherCopyOpened = Notification.Name("com.agentswitch.mac.anotherCopyOpened")

    /// `-designPreview <dir>`: draw the UI with sample data and quit (DesignPreview); no menu bar item, nothing started.
    static var previewOnly: Bool {
        #if DEBUG
        return DesignPreview.directory != nil
        #else
        return false
        #endif
    }

    /// `-terminalProbe <dir>` / `-browserProbe <dir>`: the main window on one page alone against a running service
    /// (TerminalProbe.swift, BrowserProbe.swift).
    static var probeOnly: Bool {
        #if DEBUG
        return TerminalProbe.directory != nil || BrowserProbe.directory != nil || PerfProbe.directory != nil || NodesProbe.directory != nil || FilesProbe.directory != nil
        #else
        return false
        #endif
    }

    /// `-liveDemo YES`: the menu bar's Live Activity alone, from made-up work (LiveDemo.swift); nothing else starts.
    static var liveDemoOnly: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "liveDemo")
        #else
        return false
        #endif
    }

    /// A folder dropped on the app's icon (user #472): the new-terminal panel, in that folder. A file: in its folder.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: \.isFileURL) else { return }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return }
        main.newTerminal(in: isFolder.boolValue ? url.path : url.deletingLastPathComponent().path)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        watchKeyWindows()
        #if DEBUG
        if let directory = DesignPreview.directory {
            DesignPreview.run(model: model, into: directory)
            return
        }
        if Self.liveDemoOnly {
            NSApp.setActivationPolicy(.accessory)
            live.startDemo()
            return
        }
        if let dir = TerminalProbe.directory {
            NSApp.setActivationPolicy(.accessory)
            wireWindows()
            TerminalProbe.run(main, into: dir)
            return
        }
        if let dir = FilesProbe.directory {
            NSApp.setActivationPolicy(.accessory)
            FilesProbe.run(main, model: model, into: dir)
            return
        }
        if let dir = BrowserProbe.directory {
            NSApp.setActivationPolicy(.accessory)
            BrowserProbe.run(main, model: model, into: dir)
            return
        }
        if let dir = NodesProbe.directory {
            NSApp.setActivationPolicy(.accessory)
            NodesProbe.run(mainWindows, model: model, into: dir)
            return
        }
        if let dir = PerfProbe.directory {
            NSApp.setActivationPolicy(.accessory)
            PerfProbe.run(main, model: model, into: dir)
            return
        }
        #endif
        guard claimInstance() else { return }
        running = true
        model.browserFront.start()
        // The app has a main window (Dispatch, Terminals): the Dock icon is there by default (settings can take it away).
        UserDefaults.standard.register(defaults: [DockPresence.alwaysShowKey: true])
        let atLogin = Self.launchedAtLogin
        // The bundle has LSUIElement; `swift run` has no bundle, so decide the Dock presence here in both cases.
        settings.onVisibilityChange = { [weak self] open in self?.windowVisibility("settings", open) }
        mainWindows.onVisibilityChange = { [weak self] name, open in self?.windowVisibility(name, open) }
        mainWindows.openSettings = { [weak self] in self?.settings.show(nil) }
        mainWindows.openNodes = { [weak self] in self?.settings.show(.nodes) }
        SettingsOpener.show = { [weak self] tab in self?.settings.show(tab) }
        SettingsOpener.showDesk = { [weak self] node in self?.settings.showDesk(node: node) }
        passwords.onVisibilityChange = { [weak self] open in self?.windowVisibility("passwords", open) }
        edgeApproval.onVisibilityChange = { [weak self] open in self?.windowVisibility("edge-approval", open) }
        model.edgeTools.onPendingArrived = { [weak self] in
            guard !Self.previewOnly, !Self.probeOnly else { return }
            self?.edgeApproval.show()
        }
        PasswordsOpener.show = { [weak self] node in self?.passwords.show(node: node) }
        PasswordsOpener.showRoom = { [weak self] node, id, name in self?.passwords.show(node: node, room: .init(id: id, name: name)) }
        wireWindows()
        windows.onVisibilityChange = { [weak self] open in self?.windowVisibility("terminal-windows", open) }
        live.onSnapshot = { [weak self] snapshot in
            self?.mainWindows.liveChanged(snapshot)
            self?.bringForward(snapshot?.shown, now: snapshot?.now ?? Date())
        }
        updateDockPresence(settingsWindowOpen: false)
        // The Dock's icon is the look's (DockIcon): now, and whenever the setting changes.
        DockIcon.follow()
        lookObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DockIcon.follow() }
        }
        // One-time migration from legacy `appTheme == "christmas"`, then reconcile holiday schedule & apply Appearance.
        HolidaySchedule.migrateLegacyTheme()
        reconcileHoliday(post: false)
        startHolidaySchedule()
        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(forName: AppTheme.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyTheme() }
        }
        for name in [PaletteStore.changed, HolidayTheme.changed] {
            christmasObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshWindowsForPalette() }
            })
        }
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in self?.quit() }
            source.resume()
            signalSources.append(source)
        }
        model.releaseInstance = { [weak self] in
            self?.instanceLock?.release()
            self?.instanceLock = nil
        }
        model.keepWindows = { [weak self] in
            guard let self else { return }
            UpdateWindows.write(UpdateWindows(nodes: self.mainWindows.nodeWindows, terminals: Array(self.windows.ids)), home: self.model.paths.agentswitchHome)
        }
        model.exitApp = { [weak self] in
            self?.shutdownDone = true   // the children were stopped before the switch
            NSApp.terminate(nil)
        }
        model.hideForUpdate = {
            for window in NSApp.windows { window.orderOut(nil) }
            NSApp.setActivationPolicy(.accessory)
        }
        model.restoreForAlert = {
            NSApp.setActivationPolicy(.regular)
        }
        model.launch()
        live.start()
        let defaults = UserDefaults.standard
        if let tab = defaults.string(forKey: "openSettings").flatMap(SettingsTab.init(rawValue:)) {
            settings.show(tab)
        } else if !SetupWizardLaunch.truthy(defaults.volatileDomain(forName: UserDefaults.argumentDomain)["onboarded"]) {
            offerSetupWizard()
        }
        // A snapshot run (debug builds, and only as a launch argument: a default that persists could be written by any
        // process of the user, and the run draws Settings › Pairing with a live code; review #1069 §6).
        #if DEBUG
        let snapshotDir = defaults.volatileDomain(forName: UserDefaults.argumentDomain)["snapshotDir"] as? String
        if let dir = snapshotDir {
            SnapshotRunner(model: model, settings: settings, directory: URL(fileURLWithPath: dir), quit: { [weak self] in self?.quit() }).start()
        }
        #else
        let snapshotDir: String? = nil
        #endif
        // Opened by the user, the app opens its main window; not at login, and not over a settings tab asked for,
        // the first-run wizard (until it has been through) or a snapshot run.
        if !atLogin, defaults.string(forKey: "openSettings") == nil, snapshotDir == nil,
           settings.navigation.wizardStore.load()?.isClosed == true {
            showMainWhenReady()
        }
        reopenAfterUpdate()
    }

    /// Started by an update (`AppModel.installUpdate`): the windows the copy before it had open on other nodes, and the
    /// terminals out in windows of their own, open again once the service answers and knows the nodes (2026-10-16,
    /// user: 帮我装上…然后重新打开现有窗口). The main window opens as at any start.
    private func reopenAfterUpdate() {
        guard let kept = UpdateWindows.take(home: model.paths.agentswitchHome) else { return }
        Task { [weak self] in
            for _ in 0..<120 {
                guard let self else { return }
                if self.model.daemonReady { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard let self, self.model.daemonReady else { return }
            for _ in 0..<20 where kept.nodes.contains(where: { self.model.nodes.node($0) == nil }) {
                await self.model.nodes.refresh(self.model)
                try? await Task.sleep(for: .seconds(1))
            }
            for id in kept.nodes { if let node = self.model.nodes.node(id) { self.mainWindows.open(node) } }
            for id in kept.terminals { self.windows.show(id) }
        }
    }

    /// Applies Appearance (System / Light / Dark) to `NSApp.appearance` so Settings, Passwords, Menu Bar and Main Window follow.
    private func applyTheme() {
        guard !Self.previewOnly else { return }
        switch AppTheme.current {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        refreshWindowsForPalette()
    }

    private func refreshWindowsForPalette() {
        guard !Self.previewOnly else { return }
        PaletteColorTokens.shared.syncIfNeeded()
        for window in NSApp.windows {
            window.contentView?.needsDisplay = true
            window.viewsNeedDisplay = true
        }
    }

    private func startHolidaySchedule() {
        guard !Self.previewOnly else { return }
        scheduleHolidayTimer()
        let onCheck: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileHoliday(post: true)
                self?.scheduleHolidayTimer()
            }
        }
        christmasObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: onCheck))
        christmasObservers.append(NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main, using: onCheck))
        christmasObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: onCheck))
    }

    private func reconcileHoliday(post: Bool) {
        guard !Self.previewOnly else { return }
        if HolidaySchedule.reconcile(), post {
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
    }

    private func scheduleHolidayTimer() {
        christmasTimer?.invalidate()
        let next = HolidaySchedule.nextBoundary(after: Date())
        let fireAt = max(next.addingTimeInterval(0.5), Date().addingTimeInterval(1))
        let timer = Timer(fire: fireAt, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileHoliday(post: true)
                self?.scheduleHolidayTimer()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        christmasTimer = timer
    }

    /// Started by macOS at login (the open-application event says so), not by the user.
    private static var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    /// The main window once the service answers (its Terminals page signs in to it); a minute at most.
    private func showMainWhenReady() {
        Task { [weak self] in
            for _ in 0..<120 {
                guard let self else { return }
                if self.model.daemonReady { self.main.show(); return }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// The first-run wizard (docs/control-v0.md §6), once: shown to someone without a paired phone, recorded as done
    /// without showing for someone who has one. Waits for the daemon's device list, at most SetupWizardLaunch.deviceWait.
    /// `-onboarded YES` on the command line skips it for that launch.
    private func offerSetupWizard() {
        let store = settings.navigation.wizardStore
        let started = Date()
        Task { [weak self] in
            while let self {
                let known = self.model.devicesKnown ? self.model.activeDevices.count : nil
                let waited = Date().timeIntervalSince(started) > SetupWizardLaunch.deviceWait
                switch SetupWizardLaunch.decide(state: store.load(), pairedDevices: known, gaveUpWaiting: waited) {
                case .wait:
                    try? await Task.sleep(for: .seconds(1))
                    continue
                case .show(let step):
                    self.settings.showWizard(at: step)
                case .markAlreadySetUp:
                    store.save((store.load() ?? .fresh).closing(.alreadySetUp, at: Date()))
                case .nothing:
                    break
                }
                return
            }
        }
    }

    /// The look at the app's presentation options under way (watchPresentation).
    private var presentationTask: Task<Void, Never>?

    /// Back from Terminal after 登录, or from installing something: check the environment again (AppModel).
    func applicationDidBecomeActive(_ notification: Notification) {
        guard running else { return }
        model.appBecameActive()
        watchPresentation()
    }

    /// A request to hide the menu bar that outlived full screen is taken back (StalePresentation): looked at twice, a
    /// moment apart, each time the app comes to the front.
    private func watchPresentation() {
        presentationTask?.cancel()
        presentationTask = Task { @MainActor in
            var watch = StalePresentation.Watch()
            for _ in 0..<2 {
                try? await Task.sleep(for: .seconds(StalePresentation.interval))
                guard !Task.isCancelled, NSApp.isActive else { return }
                let options = NSApp.presentationOptions
                let fullScreen = NSApp.windows.contains { $0.styleMask.contains(.fullScreen) }
                if let left = watch.reset(options: options.rawValue, anyWindowFullScreen: fullScreen) {
                    presentationLog.error("presentation options \(options.rawValue, privacy: .public) with no window full screen (system: \(NSApp.currentSystemPresentationOptions.rawValue, privacy: .public)); taken back to \(left, privacy: .public)")
                    NSApp.presentationOptions = NSApplication.PresentationOptions(rawValue: left)
                }
            }
        }
    }

    /// One copy per AGENTSWITCH_HOME (InstanceLock), taken before any pid file, port or child is touched. A second
    /// copy wakes the first (which opens its settings window and says what happened) and quits.
    private func claimInstance() -> Bool {
        let lockFile = model.paths.appLockFile
        switch InstanceLock.acquire(at: lockFile) {
        case .acquired(let lock):
            instanceLock = lock
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(heardFromAnotherCopy(_:)),
                                                                name: AppDelegate.anotherCopyOpened, object: lockFile.path,
                                                                suspensionBehavior: .deliverImmediately)
            return true
        case .held(let pid):
            handOver(to: pid, lockFile: lockFile)
            return false
        case .failed(let why):
            model.errorMessage = "无法确认是否只有一个 AgentSwitch 在运行：\(why)。如有两个 AgentSwitch 同时运行，请退出其中一个。"
            return true
        }
    }

    private func handOver(to pid: Int32?, lockFile: URL) {
        let holder = pid.map { "pid \($0)" } ?? "pid unknown"
        FileHandle.standardError.write(Data("AgentSwitch is already running for \(model.paths.agentswitchHome.path) (\(holder)); this copy quits.\n".utf8))
        if let pid, let first = NSRunningApplication(processIdentifier: pid) {
            NSApp.yieldActivation(to: first)
            first.activate()
        }
        DistributedNotificationCenter.default().postNotificationName(AppDelegate.anotherCopyOpened, object: lockFile.path,
                                                                     userInfo: nil, deliverImmediately: true)
        shutdownDone = true   // nothing was started
        NSApp.terminate(nil)
    }

    @objc private func heardFromAnotherCopy(_ note: Notification) {
        model.errorMessage = "AgentSwitch 已在运行（\(DisplayPath.short(Bundle.main.bundlePath, home: NSHomeDirectory()))），新打开的副本已自动退出：每个数据目录只能由一个 AgentSwitch 管理。如需改用另一个副本，请从菜单栏退出当前副本后再打开。"
        settings.show(nil)
    }

    /// The main window and the terminals' own windows, each told of the other (docs/dispatch-v0.md §1 单独的窗口).
    /// A terminal had a page opened in its profile's own browser for the person to act on — its sign-in (docs/
    /// profiles-v0.md §5.3): that browser's window comes to the front, once for each such page. The person asked for
    /// it (they ran the sign-in in a terminal here), so the keeper leaves it in front. A browser just started takes a
    /// moment to be there: tried again for a few seconds.
    private func bringForward(_ shown: LiveSnapshot.Shown?, now: Date) {
        guard let shown, shown.fresh(after: lastShownAt, now: now) else { return }
        lastShownAt = shown.at
        model.browserFront.asked()
        let home = model.paths.agentswitchHome
        // The service says so before it starts the browser: the browser may not be there yet, and one just started
        // comes forward and is in front only a moment later. Asked until it is in front, for some seconds; once it
        // has been, whatever comes in front after that is the person's own doing.
        Task { @MainActor [model] in
            for _ in 0..<50 {
                model.browserFront.asked()
                if BrowserFront.isFront(agentswitchHome: home, browser: shown.browser) { return }
                if BrowserFront.running(agentswitchHome: home, browser: shown.browser) != nil { BrowserFront.activate(agentswitchHome: home, browser: shown.browser) }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func wireWindows() {
        mainWindows.windows = windows
        windows.onChange = { [weak self] ids in self?.mainWindows.detachedChanged(ids) }
        windows.mainFrame = { [weak self] in self?.main.window?.frame }
        windows.newTerminal = { [weak self] in self?.main.newTerminal() }
        windows.onError = { [weak self] message in self?.model.errorMessage = message }
    }

    private func windowVisibility(_ name: String, _ open: Bool) {
        if open { openWindows.insert(name) } else { openWindows.remove(name) }
        updateDockPresence(settingsWindowOpen: !openWindows.isEmpty)
    }

    /// Dock icon: while the settings or main window is open, or always when the user asked for it (DockPresence).
    func updateDockPresence(settingsWindowOpen: Bool) {
        guard !model.updating else { return }
        let always = UserDefaults.standard.bool(forKey: DockPresence.alwaysShowKey)
        NSApp.setActivationPolicy(DockPresence.showsInDock(alwaysShow: always, settingsWindowOpen: settingsWindowOpen) ? .regular : .accessory)
    }

    /// Clicking the Dock icon (or opening the app again from Finder) brings up the main window on the page it showed
    /// last (Dispatch the first time); the settings window while the service is not up.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !model.updating else { return false }
        if let window = lastActive, Self.reopens(window), window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return true
        }
        if model.daemonReady { mainWindows.show() } else { settings.show(nil) }
        return true
    }

    /// A window the Dock icon brings back: a real one, not a panel (the island, the Live Activity's card) or a sheet.
    static func reopens(_ window: NSWindow) -> Bool {
        !(window is NSPanel) && window.canBecomeKey && window.sheetParent == nil && window.styleMask.contains(.titled)
    }

    /// Follows which of our windows has the keyboard.
    private func watchKeyWindows() {
        guard keyObserver == nil else { return }
        keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            let number = (note.object as? NSWindow)?.windowNumber
            MainActor.assumeIsolated {
                guard let number, let window = NSApp.window(withWindowNumber: number), Self.reopens(window) else { return }
                self?.lastActive = window
            }
        }
    }

    /// Our own quit (menu, signals): stop the children first, then terminate with nothing left to wait for.
    /// Calling `terminate` from a main-queue block and answering `.terminateLater` would deadlock: AppKit's
    /// modal wait runs inside that block, so the MainActor task doing the shutdown could never run.
    func quit() {
        guard !quitting else { return }
        quitting = true
        christmasTimer?.invalidate()
        christmasTimer = nil
        Task {
            await model.shutdown()
            shutdownDone = true
            NSApp.terminate(nil)
        }
    }

    /// Quits AppKit starts itself (logout, restart, Dock): same shutdown, answered later.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shutdownDone { return .terminateNow }
        guard !quitting else { return .terminateCancel }
        if Self.userAskedToQuit && !confirmQuit() { return .terminateCancel }
        quitting = true
        Task {
            await model.shutdown()
            shutdownDone = true
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

extension AppDelegate {
    /// ⌘Q or the Dock's Quit: no reason comes with it, unlike logout, restart or shutdown (which are not asked about).
    static var userAskedToQuit: Bool {
        NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) == nil
    }

    static let quitWithoutAskingKey = "quitWithoutAsking"

    /// The app is also the service: say what stops before it does (a Dock app is quit out of habit to close a window).
    func confirmQuit() -> Bool {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: Self.quitWithoutAskingKey) { return true }
        let alert = NSAlert()
        alert.messageText = "退出 AgentSwitch？"
        alert.informativeText = HoldTerminals.quitText(holding: model.holdApplied && model.holdTerminals)
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "不再询问"
        NSApp.activate(ignoringOtherApps: true)
        let quit = alert.runModal() == .alertFirstButtonReturn
        if quit, alert.suppressionButton?.state == .on { defaults.set(true, forKey: Self.quitWithoutAskingKey) }
        return quit
    }
}

struct MenuBarIcon: View {
    let level: StatusLevel
    /// Things waiting for the user: the mark shows it, as the menu's header does.
    var waiting = 0
    /// The look kept in the settings: the mark is drawn smooth in the classic one, and again when the look changes.
    @AppStorage(InterfaceLook.key) private var appearance = InterfaceLook.classic.rawValue

    var body: some View {
        Image(nsImage: MenuBarGlyph.image(level, waiting: waiting, look: InterfaceLook.load(appearance)))
    }
}

/// The windows an update found open (beside the main window, which opens at every start): written by the copy that
/// installs, read once by the copy it starts — no older than a quarter of an hour (`update-windows.json` in the app's
/// home).
struct UpdateWindows: Codable {
    var nodes: [String]
    var terminals: [String]
    var at: Double = Date().timeIntervalSince1970

    static func file(_ home: URL) -> URL { home.appendingPathComponent("update-windows.json") }

    static func write(_ windows: UpdateWindows, home: URL) {
        guard let data = try? JSONEncoder().encode(windows) else { return }
        try? data.write(to: file(home), options: .atomic)
    }

    static func take(home: URL) -> UpdateWindows? {
        let url = file(home)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let data = try? Data(contentsOf: url), let kept = try? JSONDecoder().decode(UpdateWindows.self, from: data),
              Date().timeIntervalSince1970 - kept.at < 15 * 60 else { return nil }
        return kept
    }
}
