import AgentSwitchKit
import AgentSwitchLive
import SwiftUI
import UIKit

/// The entries (docs/terminal-v0.md §1, browser-v0 §1): terminals, the dispatch desk (a Chat Room), the rooms, the
/// browser on the Mac, and the settings.
enum MainTab: Hashable {
    case terminals, dispatch, rooms, browser, settings
}

/// The one sheet shown over the tabs at a time.
enum HomeSheet: String, Identifiable {
    case addMac
    var id: String { rawValue }
}

/// App-wide state: the paired Macs and the current one, the live connection, the terminals, rooms and browser. Views read it from the
/// environment; everything network-bound goes through `api`, which is pinned to the paired certificate.
@MainActor
@Observable
final class AppModel {
    /// Every paired Mac; the app talks to the current one only (app-v0 §5 多台 Mac).
    private(set) var macs = PairedMacs()
    var profile: ServerProfile? { macs.current }
    private(set) var connection: ConnectionState = .idle
    /// How the attempts went since the last connection: when Connecting becomes Mac Not Found (control-v0 §5).
    private(set) var connectionProgress = ConnectionProgress()
    /// Answers from the Mac come late, or one was lost (LinkHealth): Settings › Mac says Slow.
    private(set) var connectionSlow = false
    /// The address in use has answered nothing yet since it was chosen, confirmed or got back: the line says Updating.
    private(set) var connectionUpdating = false
    /// What the connection line says now (ConnectionLine); nil for no line.
    private(set) var connectionLine: ConnectionPhase?
    @ObservationIgnored private var lineClock = ConnectionLine()
    @ObservationIgnored private var lineDue: Task<Void, Never>?
    /// The manager's state last heard, apart from what the app set itself (a 401 seen by a request).
    @ObservationIgnored private var heard: ConnectionState?
    private(set) var api: AgentSwitchAPI?
    /// `api` for the Browser tab: its browser routes are those of the browser the tab shows (docs/profiles-v0.md §5.4).
    var browserAPI: AgentSwitchAPI? { browser.scoped(api) }
    private(set) var me: Me?
    /// How each address fared in the last route choice (settings › Mac), for "why can't it connect".
    private(set) var routeReport: (at: Date, reports: [ProbeReport])?
    let speaker = Speaker()
    let feedback = Feedback()
    let live = LiveActivities()
    /// What Apple's push service knows the phone by, for the Mac to push to it (Live/PushTokens.swift).
    let push = PushTokens()
    /// What each paired Mac was told of how to push to the phone, and its answer (Live/PushRegistrar.swift).
    let pushRegistrar = PushRegistrar()
    /// Syncs one after another: two at once could each start an activity.
    @ObservationIgnored private var liveSync: Task<Void, Never>?
    private var terminalCues = TerminalCueTracker()
    private var terminalDone = TerminalDoneTracker()
    /// The phone's own notifications (Live/Notifier.swift).
    let notifier = Notifier()
    /// The terminal whose page is on screen: nothing is notified of it while the app is in front and unlocked. Its
    /// notifications go as it opens — opened under the lock, as the lock goes (review #3007).
    var viewedTerminal: String? { didSet { if let viewedTerminal, !LockCover.shared.locked { notifier.clear(terminal: viewedTerminal) } } }
    /// The room whose page is on screen: its messages do not pop up in the Live Activity.
    var viewedRoom: String?
    /// `GET /live`'s rooms and each terminal's room (user #418); nil before it is read, or from a service without it.
    @ObservationIgnored private var liveFeed: LiveFeed?
    @ObservationIgnored private var liveUnsupported = false
    @ObservationIgnored private var liveMessages = LiveMessages()
    /// A room's new message for you, on show by itself in the activity until `liveMessageUntil`.
    @ObservationIgnored private var liveMessage: LiveFeed.Room?
    @ObservationIgnored private var liveMessageUntil: Date?
    @ObservationIgnored private var liveResults = LiveResults()
    /// A terminal whose turn's end is on show by itself in the activity until `liveResultUntil` (lead #2017).
    @ObservationIgnored private var liveResult: String?
    @ObservationIgnored private var liveResultUntil: Date?
    /// The card's pictures kept past the feed that wanted them (lead #2224).
    @ObservationIgnored private var livePictures = LivePictureKeeping()
    /// The read of `GET /live` again once the last minute's ends are over: the card then ends (user #2012).
    @ObservationIgnored private var liveEndsOver: Task<Void, Never>?
    /// The app kept awake behind till the current Mac keeps the card it started (`holdForCard`, lead #2145).
    @ObservationIgnored var cardHold: Task<Void, Never>?
    /// The Mac last told the app is in front (`tellFront`, lead #2238), by its fingerprint, and when to tell it again;
    /// the next telling; one on its way, and another asked for meanwhile; the Macs from before, that do not take it; the
    /// time asked of the system to say `false` behind.
    @ObservationIgnored var frontTold: (mac: String, again: Date)?
    @ObservationIgnored var frontAgain: Task<Void, Never>?
    @ObservationIgnored var frontTelling = false
    @ObservationIgnored var frontAsked = false
    @ObservationIgnored var frontUnknown: Set<String> = []
    @ObservationIgnored var frontHold: BackgroundHold?
    /// The scene went to the background and has not come to the front since.
    @ObservationIgnored var sceneBehind = false
    /// Gone to the background since `resume` last ran (true at launch: the first time in front counts as back).
    @ObservationIgnored var wentBehind = true
    /// The app is in front (the scene is active).
    var inFront = true { didSet { if inFront && !oldValue { frontTimes += 1 } } }
    /// What the app shows is seen: in front and unlocked (review #2969, #3007). Under the lock in front, a terminal
    /// that newly waits or ends its turn, or a room's message, is told as if the app were behind.
    var looking: Bool { inFront && !LockCover.shared.locked }
    /// Each time the app came to the front: a turn's end waited on behind is not told once the app was in front since.
    @ObservationIgnored private var frontTimes = 0
    var sheet: HomeSheet?
    /// The app opens on the terminals (2026-10-07, user: 手机默认进入 terminal 页吧): what the phone is used for most.
    var tab: MainTab = .terminals
    /// The terminals tab (its list, the Mac's other sessions, the colours).
    let terminals = TerminalsStore()
    /// A terminal to open on the terminals tab (a demo screen); the tab takes it.
    var openTerminalRequest: String?
    /// The Browser tab (the Mac's tabs, its local servers, the addresses typed here).
    let browser = BrowserStore()
    /// The Files page across its visits (docs/files-v0.md §5).
    let files = FilesStore()
    /// The Files page is up: a sheet from the Terminals page's top bar (docs/chatroom-v0.md §10, 2026-11-22: Files left
    /// the tab bar for Rooms), over whatever tab is shown.
    var filesShown = false
    /// The Rooms tab (docs/chatroom-v0.md): the rooms on the Mac shown.
    let rooms = RoomsStore()
    /// Edge Capability Layer Phase 1 coordinator (`#6592`): isolated field stack, TN3179 gate, foreground approvals.
    let edge = EdgeCoordinator()
    /// Incremented when an APNs `edge_job` notification asks Settings to push `.edgeTools` (#6735 P1).
    var openEdgeToolsRequest = 0
    /// A room to open on the Rooms tab (a demo screen, a terminal's room); the tab takes it.
    var openRoomRequest: String?
    /// Where in that room (a notification of 等你处理): the task, the message, the member's card.
    var openRoomAt: RoomRoute.Open?
    /// Where the Mac's files are read from: the API, or the demo screens' made-up disk.
    var fileSource: (any MacFileSource)? { api ?? demoFiles }
    /// The demo screens' made-up disk (`-uiDemo YES`); nil otherwise.
    var demoFiles: (any MacFileSource)?
    /// A browser tab to open (a demo screen), or "new"; the Browser tab takes it.
    var openBrowserRequest: String?
    /// The page of a link tapped outside the Browser tab, shown over where the link was until `Done` (LinkOpener,
    /// `LinkedPage`); it is one of the Browser tab's tabs too, and stays one.
    var linkedPage: BrowserTabInfo?
    /// A pairing link from a tap or a scan, waiting for the user to confirm.
    var incomingPairingLink: String?
    var banner: String?
    /// A tapped notification's opening, waiting for the Mac it came from: that Mac's fingerprint (`openPushed`).
    @ObservationIgnored private var pushedOpen: (mac: String, open: @MainActor () -> Void)?
    /// An install asked of a Mac, by its fingerprint, until the Mac tells how it ended (review #994): kept here, not on
    /// the settings page, which goes when the link drops.
    var macInstalls: [String: InstallWait] = [:]

    private let store: LocalStore?
    private let vault: any TokenVault
    private var manager: ConnectionManager?
    /// Bumped whenever the current Mac changes: an answer that arrives later from the one before is dropped.
    private var session = 0
    private var watcher: Task<Void, Never>?

    init(store: LocalStore?, vault: any TokenVault) {
        self.store = store
        self.vault = vault
        loadSaved()
        TerminalFolders().adopt(profile?.fingerprint)
        rooms.newAttention = { [weak self] items in self?.tellAttention(items) }
        // The outbox sends with the API of the Mac in use when each message goes.
        rooms.apiNow = { [weak self] in self?.api }
        rooms.notice = { [weak self] in self?.banner = $0 }
        rooms.clearedNotices = { [weak self] room, upTo in self?.notifier.clear(room: room, upTo: upTo, mac: self?.profile?.fingerprint) }
        let push = push
        live.tokens = { id, token in Task { @MainActor in push.received(activity: id, token: token) } }
        live.startToken = { token in Task { @MainActor in push.received(start: token) } }
        push.changed = { [weak self] in self?.registerPush() }
        // Nothing pops up of the terminal or the room on screen: a push from the Mac about it included. Under the lock
        // nothing is on screen (review #2969).
        notifier.onScreen = { [weak self] in
            guard let self, self.looking else { return (nil, nil) }
            return (self.viewedTerminal, self.viewedRoom)
        }
        // Unlocked: the terminal on screen is seen now, its notifications gone as when it opened.
        LockCover.shared.unlocked = { [weak self] in
            if let self, let terminal = self.viewedTerminal { self.notifier.clear(terminal: terminal) }
        }
    }

    /// Pushes, where the build may receive them: the phone's end-to-end key made once (push-v2-plan.md §2.1), the
    /// device's token asked for, the start token watched.
    func startPush() {
        guard PushTokens.enabled else { return }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "uiDemo") { return }
        // A known key for a push sealed by hand in the simulator: `-pushTestKey <64 hex digits>`.
        if let hex = UserDefaults.standard.string(forKey: "pushTestKey"), hex.count == 64 {
            let bytes = stride(from: 0, to: 64, by: 2).compactMap { i -> UInt8? in
                UInt8(hex[hex.index(hex.startIndex, offsetBy: i) ..< hex.index(hex.startIndex, offsetBy: i + 2)], radix: 16)
            }
            if bytes.count == 32 { PushKeyStore.save(PushKeys(current: Data(bytes))) }
        }
        if UserDefaults.standard.bool(forKey: "notifyQuietly") { notifier.prepare() }
        #endif
        _ = PushKeyStore.ensure()
        push.register()
        live.watchStart()
        registerPush()
    }

    static func live() -> AppModel {
        let store = try? LocalStore.standard()
        let model = AppModel(store: store, vault: KeychainTokenVault())
        if store == nil { model.banner = "无法打开本地存储，配对信息将无法保存。" }
        return model
    }

    var isPaired: Bool { !macs.isEmpty }
    /// The Mac in use, for an action to go through from its first step to its last (`MacCall`, lead #4187).
    var macCall: MacCall? { api.map { MacCall($0, turn: rooms.turn) } }
    /// The same for the browser shown (`browserAPI`).
    var browserCall: MacCall? { browserAPI.map { MacCall($0, turn: rooms.turn) } }

    // MARK: - pairing

    func receivePairingLink(_ text: String) {
        incomingPairingLink = text
    }

    /// Pairs with the Mac in `payload` and makes it the current one: a Mac paired before is renewed in place, a new
    /// one is added. Nothing saved changes unless the pairing succeeded.
    func pair(_ payload: PairingPayload, deviceName: String) async throws {
        let transport = PinnedSessionTransport(fingerprint: payload.fp)
        let outcome = try await PairingService(transport: transport, discovery: BonjourDiscovery()).pair(payload, deviceName: deviceName)
        try vault.save(outcome.token, account: outcome.profile.tokenAccount)
        stopConnection()
        resetSession()
        save(macs.adding(outcome.profile))
        // A Mac paired anew knows nothing the phone told it before: told all once connected.
        pushRegistrar.again(outcome.profile.fingerprint)
        connect(token: outcome.token, transport: transport)
        registerPush()
    }

    /// Talk to another paired Mac: what came from the current one goes.
    func switchTo(_ fingerprint: String) {
        guard fingerprint != profile?.fingerprint, macs.server(fingerprint) != nil else { return }
        // A notification waiting for another Mac is not opened on this one (review #1694).
        if pushedOpen?.mac != fingerprint { pushedOpen = nil }
        stopConnection()
        resetSession()
        save(macs.activating(fingerprint))
        connectCurrent()
        // The one before drops the card's handles; this one is told them once connected.
        registerPush()
    }

    /// A tapped notification opened on the Mac it came from (its certificate's fingerprint, lead #1662): at once where
    /// that is the current one, or it names none (a Mac before); where it is another paired one, once switched to it
    /// and connected — not if another Mac is chosen, or another notification tapped, meanwhile; where it is not paired
    /// (removed, or not a fingerprint), not at all: said so (review #1694).
    func openPushed(from mac: String?, _ open: @escaping @MainActor () -> Void) {
        pushedOpen = nil
        // Another tapped since one not yet opened: that one let go of (review #1711).
        dropOpenRequests()
        guard let mac else { open(); return }
        guard let fp = CertificatePin.normalize(mac), macs.server(fp) != nil else {
            banner = "这条通知来自一台已不再配对的 Mac，没有打开"
            return
        }
        if fp == profile?.fingerprint { open(); return }
        switchTo(fp)
        pushedOpen = (fp, open)
        if connection.endpoint != nil { openPushedNow() }
    }

    /// The notification's opening waiting for its Mac, once that is the current one, connected.
    private func openPushedNow() {
        guard let (mac, open) = pushedOpen, mac == profile?.fingerprint, connection.endpoint != nil else { return }
        pushedOpen = nil
        open()
    }

    /// Open a pending Edge approval request from an APNs wakeup after `openPushed` verified `nodeFingerprint`.
    /// Never routes to another active Mac and never grants execution from notification tap alone (`#6592`).
    func openEdgeJob(_ jobId: String, from nodeFingerprint: String) {
        guard let expectedFp = CertificatePin.normalize(nodeFingerprint),
              profile?.fingerprint == expectedFp else {
            banner = "该端侧任务通知与当前配对 Mac 不匹配，已拦截"
            return
        }
        sheet = nil
        tab = .settings
        openEdgeToolsRequest += 1
        edge.openFromNotification(jobId: jobId, nodeFingerprint: expectedFp)
    }

    /// Removes the current Mac (its token, its details and everything fetched from it) and moves to the next one, or
    /// back to pairing when none is left.
    func forget() {
        guard let old = profile else { return }
        pushedOpen = nil
        stopConnection()
        resetSession()
        try? vault.delete(account: old.tokenAccount)
        ResponseCache(fingerprint: old.fingerprint)?.clear()
        edge.clearNodeStorage(fingerprint: old.fingerprint)
        macInstalls[old.fingerprint] = nil
        TerminalFolders().forget(old.fingerprint)
        save(macs.removing(old.fingerprint))
        sheet = nil
        connectCurrent()
        pushForgot(old.fingerprint)
    }

    /// The Mac no longer knows this phone: scan its QR code again (pairing renews it in place).
    func pairAgain() {
        sheet = .addMac
    }

    /// `body`'s answer, or nil when the current Mac changed while waiting for it (or it failed: `handle` then).
    private func fetch<T>(_ body: (AgentSwitchAPI) async throws -> T, quiet: Bool = false) async -> T? {
        guard let api else { return nil }
        let asked = session
        do {
            let value = try await body(api)
            return asked == session ? value : nil
        } catch {
            if asked == session && !quiet { say(MacFailure(error)) }
            return nil
        }
    }

    private func save(_ next: PairedMacs) {
        // The first Mac paired: what the pairing page said is done with; the list not saved now is said anew (review
        // #3583, #3588).
        if macs.isEmpty, !next.isEmpty { banner = nil }
        macs = next
        do { try store?.saveMacs(next) } catch { banner = error.localizedDescription }
    }

    /// Clears what was fetched from the current Mac, before switching or removing it.
    /// How the Channels widget reaches this Mac by itself (WidgetLink): its addresses, the one in use first, its
    /// fingerprint, the token and the look, in the keychain group the widget shares.
    private func shareWidgetLink() {
        guard let profile, let token = try? vault.load(account: profile.tokenAccount) else { return }
        ChannelsWidgetFeed.link(WidgetLink(fingerprint: profile.fingerprint, endpoints: WidgetLink.endpoints(of: profile, inUse: connection.endpoint),
                                           token: token, classic: InterfaceLook.current.isClassic))
    }

    /// Files let go with the Mac they were for (lead #4494).
    static func uploadsStopped(_ n: Int) -> String { "\(n) 个没传完的文件已停止上传" }

    private func resetSession() {
        session += 1
        ChannelsWidgetFeed.unlink()
        connection = .idle
        connectionProgress = ConnectionProgress()
        connectionUpdating = false
        heard = nil
        lineChanged()
        routeReport = nil
        api = nil
        me = nil
        terminalCues = TerminalCueTracker()
        terminalDone = TerminalDoneTracker()
        terminals.reset()
        browser.reset()
        rooms.reset()
        edge.resetSession()
        // A folder of the Mac before's not opened yet is not one of the next.
        if files.openRequest != nil { files.openRequest = nil; filesShown = false }
        let left = files.uploads.anotherMac()
        if left > 0 { banner = Self.uploadsStopped(left) }
        YourName.show(nil)
        liveFeed = nil
        liveUnsupported = false
        liveMessages = LiveMessages()
        liveMessage = nil
        liveResults = LiveResults()
        liveResult = nil
        liveEndsOver?.cancel()
        // What a notification asked to open was the Mac before's (review #1711): not opened on this one.
        dropOpenRequests()
        syncLive()
    }

    /// The terminal, room, and pending Edge notification asked to be opened, not yet opened, let go of (#6958).
    private func dropOpenRequests() {
        openTerminalRequest = nil
        openRoomRequest = nil
        openRoomAt = nil
        edge.clearPendingNotification()
    }

    // MARK: - connection

    private func loadSaved() {
        do { macs = try store?.loadMacs() ?? PairedMacs() } catch { banner = error.localizedDescription }
        connectCurrent()
    }

    /// The paired Macs other than the one in use: where a room can be moved (chatroom-v0 §13.5, user #328).
    var otherMacs: [ServerProfile] { macs.servers.filter { $0.fingerprint != profile?.fingerprint } }

    /// One errand on another paired Mac (a room moved there), over its own connection pinned to that Mac's certificate,
    /// closed when it is done; the Mac in use stays the one in use.
    func onOtherMac<T: Sendable>(_ fingerprint: String, _ errand: (AgentSwitchAPI) async throws -> T) async throws -> T {
        guard let mac = macs.server(fingerprint) else { throw APIError.unreachable }
        guard let token = try? vault.load(account: mac.tokenAccount) else { throw APIError.unauthorized }
        let transport = PinnedSessionTransport(fingerprint: mac.fingerprint)
        let manager = ConnectionManager(book: mac, token: token, discovery: BonjourDiscovery(), prober: HTTPEndpointProber(transport: transport))
        defer { Task { await manager.stop() } }
        return try await errand(AgentSwitchAPI(endpoints: manager, transport: transport, token: token))
    }

    /// Connects to the current Mac with its saved token; without one it is shown as no longer paired.
    private func connectCurrent() {
        guard let current = profile else { return }
        guard let token = try? vault.load(account: current.tokenAccount) else {
            connection = .unauthorized
            lineChanged()
            return
        }
        connect(token: token, transport: PinnedSessionTransport(fingerprint: current.fingerprint))
    }

    private func connect(token: String, transport: PinnedSessionTransport) {
        guard let profile else { return }
        stopConnection()
        // A connection of its own: the first address it finds wakes what waits.
        outboxWakes.reset()
        // The network followed from the start: nothing asks the Mac before its first reading is in (review #2557).
        let manager = ConnectionManager(book: profile, token: token, discovery: BonjourDiscovery(),
                                        prober: HTTPEndpointProber(transport: transport), paths: NetworkPathMonitor())
        self.manager = manager
        var api = AgentSwitchAPI(endpoints: manager, transport: transport, token: token)
        // The pages' first reads kept for the next start and for no network; the same read asked twice shares one.
        api.cache = ResponseCache(fingerprint: profile.fingerprint)
        api.coalescer = ReadCoalescer()
        // One order per Mac, as its cache: an answer to a read the API before sent is not taken over a later one.
        api.order = readOrders[profile.fingerprint, default: ReadsInOrder()]
        readOrders[profile.fingerprint] = api.order
        self.api = api
        // The name the user goes by, and the widget's copy, are this Mac's (review #1037).
        YourName.show(profile.fingerprint)
        rooms.mac = profile.fingerprint
        watcher = Task { [weak self] in
            for await status in await manager.statuses() {
                self?.connectionChanged(status)
            }
        }
        Task { await manager.reselect() }
    }

    private func stopConnection() {
        watcher?.cancel()
        watcher = nil
        connectionSlow = false
        connectionUpdating = false
        if let manager { Task { await manager.stop() } }
        manager = nil
    }

    private func connectionChanged(_ status: ConnectionStatus) {
        connectionSlow = status.slow
        connectionUpdating = status.updating
        // All of it before the line looks: a state without its own Updating would be a moment of normal.
        defer { lineChanged() }
        let state = status.state
        guard state != heard else { return }
        heard = state
        let wasConnected = connection.endpoint != nil
        connection = state
        // An address where there was none, or another — the same Wi-Fi back too (review #2689): what waits goes.
        if outboxWakes.connection(state.endpoint) { rooms.outbox.connected() }
        connectionProgress = connectionProgress.after(state)
        if state != .selecting, let manager { Task { self.routeReport = await manager.lastReport } }
        if state.endpoint != nil && !wasConnected {
            // A tapped notification of this Mac, waiting for it (review #1694).
            openPushedNow()
            Task {
                await refreshAddresses()
                shareWidgetLink()
                // Told how to push to the phone: what changed, or all again where it did not know pushes before.
                // Asked again each time (review #1613): whether it pushes may have changed while away.
                if let mac = profile?.fingerprint { registerPush(again: mac) }
                tellFront()
                if let who = await fetch({ try await $0.me() }, quiet: true) { me = who }
            }
        }
    }

    /// The connection line is shown (ConnectionLine: the passing ones after a second).
    var showsConnectionLine: Bool { connectionLine != nil }

    /// How the connection is now, said at once (Settings › Mac); the line says it only as ConnectionLine lets it.
    var connectionPhase: ConnectionPhase { connectionProgress.phase(connection, slow: connectionSlow, updating: connectionUpdating) }

    /// The line looks again: from the moment the connection left normal, a second for what passes by itself; looked at
    /// again when that second is over.
    func lineChanged() {
        let phase = connectionPhase
        let now = Date()
        lineClock.saw(phase, at: now)
        let shown = lineClock.shown(phase, at: now)
        if shown != connectionLine { connectionLine = shown }
        lineDue?.cancel()
        lineDue = nil
        guard shown == nil, let due = lineClock.due(phase) else { return }
        lineDue = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.lineChanged()
        }
    }

    #if DEBUG
    /// The screenshots' line, shown as if it had been there a while.
    func showLineNow() {
        lineClock = ConnectionLine(troubleSince: .distantPast)
        lineChanged()
    }
    #endif

    /// Back in the foreground (control-v0 §5): the address in use is checked at once, since it may have gone while the
    /// phone slept (another Wi-Fi, Tailscale off), and a new one chosen if it does not answer. A connection that comes
    /// back reads the Mac's addresses by itself (connectionChanged).
    func resume() {
        // Only back from behind (lead #2224): a moment inactive in front — Notification Center pulled down, Face ID, an
        // alert — told the Macs all again each time, and checked the address that had not gone.
        guard wentBehind else { return }
        wentBehind = false
        // The current Mac asked again: whether it pushes may have changed while the phone slept (review #1613); with
        // no Mac left, the permits put aside still tried with their relays (review #1629).
        registerPush(again: profile?.fingerprint)
        rooms.outbox.front()
        guard let manager, connection != .unauthorized else { return }
        let before = connection.endpoint
        fronts += 1
        let front = fronts
        Task {
            let state = await manager.verify()
            // Still in front from this same return, on the same Mac's connection (review #2638): a check that ends
            // after the app went behind again, or came forward anew, reads nothing.
            guard front == fronts, !wentBehind, manager === self.manager else { return }
            // Checked in front: what waited behind goes now (batch2-ios.md §4).
            if state.endpoint != nil { rooms.outbox.connected() }
            if let endpoint = state.endpoint, endpoint == before { await refreshAddresses() }
        }
    }

    /// Returns to the front, and goes behind: a check begun on one return sees by it whether it is still that one.
    @ObservationIgnored private var fronts = 0
    /// The connection's address as the outbox last heard it: one where there was none, or another, wakes it.
    @ObservationIgnored private var outboxWakes = OutboxWakes()
    /// Each Mac's reads in the order they went out (ReadsInOrder), kept across its connections.
    @ObservationIgnored private var readOrders: [String: ReadsInOrder] = [:]

    func reconnect() {
        guard let manager else { return }
        Task { await manager.reselect() }
    }

    /// The app went behind: no timed retries till it is in front again (`resume` checks then, the count from one).
    func wentBackground() {
        fronts += 1
        // Behind, nothing goes again on a timer; what is on its way goes on in the time asked for (RoomsStore).
        rooms.outbox.leave()
        guard let manager else { return }
        Task { await manager.background() }
    }

    // MARK: - data

    /// The Live Activity follows the terminals at work and the ones waiting for you (assistant-v0 §4).
    /// With the rooms (user #418): up to three rooms with something going on, and a room's new message for you shown by
    /// itself for a few seconds — the island expands for it while the app is not in front (`alert`).
    func syncLive(alert: LiveActivities.Alert? = nil) {
        if let until = liveMessageUntil, until <= Date() { liveMessage = nil; liveMessageUntil = nil }
        if let until = liveResultUntil, until <= Date() { liveResult = nil; liveResultUntil = nil }
        // The members' chosen avatars as pictures, drawn before the state that names them (user #432) — and kept past
        // the feed that wanted them, so the Macs are told anew only of a new one (lead #2224).
        let classic = InterfaceLook.current.isClassic
        let wanted = LiveSummary.pictures(liveFeed, classic: classic)
        let kept = livePictures.keep(Set(wanted.keys), classic: classic)
        // Only those kept drawn (review #2242): past `most` wanted at once, the rest not written.
        let drawn = LivePictureDrawer.draw(wanted.filter { kept.contains($0.key) }, classic: classic, kept: kept)
        let state = LiveSummary.state(terminals: terminals.terminals, feed: liveFeed, message: liveMessage, result: liveResult, classic: classic, drawn: drawn)
        // The Macs draw the card the same way when they push it (200 names at most, as they take).
        let look = PushRegister.Look(classic: classic, pictures: Array(drawn.sorted().prefix(200)))
        if look != pushRegistrar.look { pushRegistrar.look = look; registerPush() }
        let mac = profile?.name ?? "Mac"
        let live = live
        let previous = liveSync
        // The card the current Mac said it keeps it ends itself, a minute after the last turn ended (lead #2017): the
        // app does not end that one before — whatever is said of the notifications (review #2023, #2036).
        // Who keeps the card and whether the app is behind, read as the sync runs — not as it was queued (review #2164):
        // one queued in front may run behind, or after the Mac took the card.
        let asked = session
        // None once the connection changed (review #2170): the sync stops at its next look, not going on for another Mac.
        let owner: @Sendable () async -> LiveActivities.Owner? = { [weak self] in
            await MainActor.run {
                guard let self, asked == self.session else { return nil }
                return LiveActivities.Owner(kept: self.profile.flatMap { self.pushRegistrar.keepsCard($0.fingerprint) }, behind: !self.inFront)
            }
        }
        liveSync = Task { [weak self] in
            await previous?.value
            guard let self, asked == self.session else { return }
            await live.sync(state, macName: mac, alert: state?.message != nil ? alert : nil, owner: owner)
        }
    }

    /// `GET /live` for the rooms: what each terminal's room is, the rooms with something going on, and a room's new
    /// message for you (not of the room on screen). A service without it is not asked again on this connection.
    func refreshLive() async {
        guard let api, !liveUnsupported else { return }
        let asked = session
        do {
            let feed = try await api.live()
            guard asked == session else { return }
            liveFeed = feed
            endsOver(feed)
            // A turn's end by itself (lead #2017), as a message is, with no alert of the app's: where the Mac pushes, its
            // push opens the island. Told as a notification only where there is no card to show it (lead #2052).
            if let end = liveResults.receive(feed, watching: looking ? viewedTerminal : nil) {
                if liveMessage == nil {
                    liveResult = end.id
                    liveResultUntil = Date().addingTimeInterval(LiveResults.shown)
                    syncLive()
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(LiveResults.shown))
                        guard let self, asked == self.session, self.liveResult == end.id else { return }
                        self.syncLive()
                    }
                }
                // Told as a notification only behind, with no card on show, and none pushed by the Mac with it in a
                // few seconds (`LiveEndNotice`): in front the app shows it (user #2065).
                let synced = liveSync, live = live
                let name = terminals.terminals.first { $0.id == end.id }?.noticeName ?? end.title
                // Both times by what the cards on show say (review #2083): a card that does not carry the end, there
                // already, does not stop it.
                // Only the user's own turns, with a sound (user #2235); none where the Mac tells them itself: one that
                // says so (lead #2267), or one whose card is on show — it alerts for them on it (review #2247).
                let fronted = frontTimes
                let macTells = { [weak self] () -> Bool in
                    guard let self, let mac = self.profile?.fingerprint else { return false }
                    if self.pushRegistrar.tellsResults(mac) { return true }
                    return self.pushRegistrar.keepsCard(mac).map { live.cardIDs.contains($0) } ?? false
                }
                Task { [weak self] in
                    await synced?.value
                    guard let self, asked == self.session, LiveEndNotice.tells(end, inFront: self.looking, cards: live.states, macTells: macTells()) else { return }
                    try? await Task.sleep(for: .seconds(LiveEndNotice.wait))
                    guard asked == self.session, self.frontTimes == fronted,
                          LiveEndNotice.tells(end, inFront: self.looking, cards: live.states, macTells: macTells()) else { return }
                    self.notifier.post(terminal: end.id, title: "\(name) · " + (end.ok ? "Done" : "Incomplete"), body: end.ok ? "这一轮结束了" : "这一轮出错了")
                }
            }
            guard let said = liveMessages.receive(feed, watching: looking ? viewedRoom : nil) else {
                if let shown = liveMessage { liveMessage = feed.rooms.first { $0.id == shown.id } ?? shown }
                return
            }
            liveMessage = said
            liveMessageUntil = Date().addingTimeInterval(LiveMessages.shown)
            // Where the Mac pushes, it opens the island for the message itself (lead #1947, user #1941): the app, alive
            // behind, shows it without an alert of its own — not twice.
            let alert = inFront || macPushes ? nil : LiveActivities.Alert(title: said.name, body: "\(said.last.map { "@\($0.from)：\($0.text)" } ?? "")")
            syncLive(alert: alert)
            // Then back to the list; a suspended app leaves it until the next update.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(LiveMessages.shown))
                guard let self, asked == self.session, self.liveMessage?.id == said.id else { return }
                self.syncLive()
            }
        } catch APIError.http(let status, _) where status == 404 || status == 403 {
            liveUnsupported = true
        } catch {
            // Not answering now: the rooms on show stay until the next read.
        }
    }

    /// The service read again just after the last of its ends is a minute old (`LiveSummary.endedFor`, by its clock):
    /// the card then says what is on now, or ends.
    private func endsOver(_ feed: LiveFeed) {
        liveEndsOver?.cancel()
        guard let latest = feed.ended.map(\.at).max() else { return }
        let wait = latest.addingTimeInterval(LiveSummary.endedFor).timeIntervalSince(feed.now) + 0.5
        guard wait > 0 else { return }
        let asked = session
        liveEndsOver = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, asked == self.session else { return }
            await self.refreshLive()
            self.syncLive()
        }
    }

    /// A folder on the Files page (a terminal row's `Show in Files`): the sheet comes up at it.
    /// `ticket`: the Mac's as it was asked for, where a sheet closes in between (review #4620); nil: now.
    func showInFiles(_ path: String, ticket: Int? = nil) {
        let ticket = ticket ?? rooms.turn.ticket
        guard rooms.turn.isNow(ticket) else { return }
        sheet = nil
        files.openRequest = .init(path: path, ticket: ticket)
        filesShown = true
    }

    /// What newly waits in a room (等你处理), told while the app is not in front, or locked: one notification each.
    private func tellAttention(_ items: [RoomAttentionItem]) {
        guard !looking else { return }
        for item in items where !(macPushes && pushedByMac(item)) {
            let at = RoomAttentionPage.where(item)
            notifier.post(room: item.room, id: item.id, title: item.roomName.isEmpty ? "等你处理" : item.roomName,
                          body: "等你处理：" + item.noticeLine, topic: at.topic, seq: at.seq, card: at.card, mac: profile?.fingerprint)
        }
    }

    /// Where the Mac pushes (§2.8), what it told already: a question to the user, and a member waiting on them in a
    /// terminal of its own (`GET /terminals` is its own; one on another node it does not push, lead #1542, #6229).
    private func pushedByMac(_ item: RoomAttentionItem) -> Bool {
        item.pushedByLocalMac(localTerminalIds: Set(terminals.terminals.map(\.id)))
    }

    /// The current Mac pushes this phone's notifications through its relay (its answer to `POST /push/register`).
    private var macPushes: Bool { profile.map { pushRegistrar.pushes($0.fingerprint) } ?? false }

    /// From a notification: the Rooms tab opens the room, at the task, the message or the member's card.
    func openRoom(_ id: String, at: RoomRoute.Open? = nil) {
        sheet = nil
        filesShown = false
        tab = .rooms
        openRoomAt = at
        openRoomRequest = id
    }

    /// From a Live Activity: the terminals tab opens the terminal.
    func openTerminal(_ id: String) {
        sheet = nil
        filesShown = false
        tab = .terminals
        openTerminalRequest = id
    }

    /// The terminals' list, from any tab (terminal-v0 §1): the tab's badge, the Live Activity, and the "needs you" cue
    /// for a terminal that newly waits (read aloud in voice mode). `sessions`:
    /// the Mac's other sessions too (the tab's own refresh).
    func refreshTerminals(sessions: Bool = false) async {
        guard let api else { return }
        let asked = session
        // After each: another Mac chosen meanwhile, the rest is not read from this one into its lists (review #4278).
        await terminals.refreshList(api)
        guard asked == session else { return }
        if sessions {
            await terminals.refreshSessions(api)
            guard asked == session else { return }
            await terminals.refreshGit(api)
            guard asked == session else { return }
        }
        let fresh = terminalCues.newlyWaiting(terminals.terminals)
        if !fresh.isEmpty {
            feedback.play(.needsYou, speaking: speaker.isSpeaking)
            if feedback.settings.voiceMode { speaker.say(fresh.map(\.spokenWait).joined(separator: "。"), key: "terminals:" + fresh.map(\.id).joined(separator: ",")) }
        }
        // A notification for each that newly waits and each whose turn ended — not for the one on screen in front.
        let seen = looking ? viewedTerminal : nil
        // Where the Mac pushes, it told of those that wait already (push-v2-plan.md §2.8); the turns ended are told here.
        for terminal in fresh where terminal.id != seen && !macPushes { notifier.post(terminal: terminal.id, title: "\(terminal.noticeName) · Needs You", body: terminal.noticeWait) }
        // A turn's end is told from `/live`'s ends (refreshLive, lead #2052): a turn a room's message started that ended
        // well is not one. From a working terminal gone idle only where the Mac has no `/live`.
        let done = terminalDone.newlyDone(terminals.terminals)
        if liveUnsupported {
            for terminal in done where terminal.id != seen && !looking { notifier.post(terminal: terminal.id, title: "\(terminal.noticeName) · Done", body: "这一轮结束了", ring: false) }
        }
        await refreshLive()
        guard asked == session else { return }
        syncLive()
    }

    /// While connected the Mac is asked for its addresses again this often (app-v0 §5): it may move to another network
    /// while the phone stays connected over Tailscale, and the phone should hold the new address before it next has
    /// to find the Mac without it.
    static let addressRefreshInterval: Duration = .seconds(300)

    /// The Mac's current addresses into the saved profile and the address choice, so a phone paired while Tailscale was
    /// off (or before the Mac's LAN address changed) still finds it elsewhere next time. Asked when a connection is
    /// made, when the app comes back to the front, and every `addressRefreshInterval` while connected.
    func refreshAddresses() async {
        guard let api, let profile, let now = try? await api.addresses(), let updated = profile.updated(with: now),
              updated.fingerprint == self.profile?.fingerprint else { return }
        save(macs.updating(updated))
        await manager?.update(book: updated)
    }

    /// Central error funnel: a 401 anywhere means this phone is no longer paired. `call`: the Mac it was asked of; once
    /// another is chosen its failures are nobody's (`MacCall.failure`).
    func handle(_ error: Error, of call: MacCall) { say(call.failure(error)) }

    private func say(_ failure: MacFailure?) {
        switch failure {
        case .unpaired(let words):
            connection = .unauthorized
            lineChanged()
            banner = words
        case .said(let words): banner = words
        case nil: break
        }
    }

}

#if DEBUG
extension AppModel {
    /// The sample screens (`-uiDemo YES`): a paired Mac, the demo terminals, rooms and browser, no network. `offline`: the
    /// Mac has not answered for three tries in a row, the last route choice found nothing.
    static func demo(offline: Bool = false) -> AppModel {
        let model = preview()
        YourName.show(model.profile?.fingerprint ?? "demo")
        model.rooms.mac = YourName.mac
        // `terminalprofiles`, `newterminalprofile`, `terminalmenuprofile`: Claude Code with more than the Mac's own
        // sign-in (docs/profiles-v0.md §3.3) — a `Profile` row in the new-terminal sheet, `Resume As` in a session's menu.
        let screen = UserDefaults.standard.string(forKey: "uiDemoScreen") ?? ""
        let profiles: [String: ProfileChoices] = screen.contains("profile") ? ["claude-code": ProfileChoices(current: "abc123def0", profiles: [
            ProfileChoice(id: "default", name: "Default", account: "me@example.com"), ProfileChoice(id: "abc123def0", name: "cwork1", account: "work@example.com", color: .violet),
            ProfileChoice(id: "abc123def1", name: "side", color: .sand)])] : [:]
        // `terminalsconnecting`: the first connection still being made, nothing read yet (the Terminals tab's one line).
        if screen != "terminalsconnecting" { model.terminals.setDemo(DemoData.terminalList, sessions: DemoData.sessions, git: DemoData.git, profiles: profiles) }
        model.rooms.show(DemoRooms.list, attention: DemoRooms.attention, topics: DemoRooms.followedTopics)
        model.browser.setDemo(DemoBrowser.list, servers: DemoBrowser.servers, recent: DemoBrowser.recent, zoom: DemoBrowser.zoom,
                              browsers: UserDefaults.standard.string(forKey: "uiDemoScreen") == "browserprofiles"
                                ? [.shared, BrowserChoice(key: "claude-code.abc123def0", name: "cwork1", exit: .init(ip: "203.0.113.9", place: "Tokyo"), running: true)] : nil)
        model.routeReport = (Date().addingTimeInterval(-40), DemoData.routeReport)
        model.demoFiles = DemoFiles(scope: screen == "filesscoped" ? DemoFiles.scopeFolder : nil)
        model.connectionProgress = ConnectionProgress().after(model.connection)
        if screen == "terminalsconnecting" {
            model.connection = .selecting
            model.connectionProgress = ConnectionProgress()
        }
        if offline {
            let start = Date().addingTimeInterval(-150)
            model.connection = .unreachable
            model.connectionProgress = (0..<3).reduce(model.connectionProgress) { p, i in p.after(.unreachable, at: start.addingTimeInterval(Double(i) * 30)) }
            model.routeReport = (Date().addingTimeInterval(-20), DemoData.routeReport.map { ProbeReport(endpoint: $0.endpoint, outcome: .unreachable("请求超时"), seconds: 4) })
        }
        // `-uiDemoLine waiting|connecting|updating|lost`: the connection line saying that, over any screen (lead #2490).
        switch UserDefaults.standard.string(forKey: "uiDemoLine") {
        case "waiting": model.connection = .waitingForNetwork
        case "connecting": model.connection = .selecting
        case "updating": model.connectionUpdating = true
        case "lost":
            model.connection = .unreachable
            model.connectionProgress = ConnectionProgress(failingSince: Date().addingTimeInterval(-ConnectionProgress.lostAfter - 60))
        default: break
        }
        // As if it had been there a while: the screens are taken at once.
        model.showLineNow()
        return model
    }
}
#endif

extension AppModel {
    /// Sample state for SwiftUI previews only.
    static func preview() -> AppModel {
        let model = AppModel(store: nil, vault: MemoryTokenVault())
        let payload = PairingPayload(name: "Mac mini", port: 4713, fp: String(repeating: "ab", count: 32), code: "7K3M-9QZX",
                                     lan: ["192.168.1.5"], tailnet: ["100.101.102.103"], bonjour: "AgentSwitch on Mac mini")
        model.macs = PairedMacs(servers: [ServerProfile(payload: payload, deviceId: "dev-preview"),
                                          ServerProfile(name: "MacBook Pro", port: 4713, fingerprint: String(repeating: "cd", count: 32),
                                                        lan: ["192.168.1.8"], tailnet: [], bonjour: "AgentSwitch on MacBook Pro",
                                                        deviceId: "dev-preview-2", pairedAt: Date())])
        model.connection = .connected(APIEndpoint(host: "192.168.1.5", port: 4713, kind: .bonjour))
        return model
    }
}
