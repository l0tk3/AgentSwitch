import AgentSwitchMacCore
import AppKit
import Foundation
import Observation
import SystemConfiguration

/// App state and the runtime: the supervised daemon, a poll loop, Bonjour, environment checks.
/// Everything the views show lives here; every mutation replaces whole values.
@MainActor
@Observable
final class AppModel {
    // MARK: configuration

    let paths: AppPaths
    /// Keeps the shared browser from taking the front when the service starts it (BrowserFront.swift).
    let browserFront: BrowserFrontKeeper
    let options: DaemonOptions
    let computerName: String
    private(set) var ports: PortSettings
    /// 通用 › 允许 iPhone 连接 (RemoteAccess): the daemon's remote listener and the Bonjour advertisement.
    private(set) var remoteEnabled: Bool
    /// 通用 › Keep Terminals Running (HoldTerminals): chosen; it applies when the service next starts.
    private(set) var holdTerminals: Bool
    /// Whether the running service was started holding its terminals (`AGENTSWITCH_HOLD_TERMINALS=1`): what a restart,
    /// an update or a quit does to them now.
    private(set) var holdApplied = false
    /// Per-folder Files & Folders status probed by the user in this session for `AgentSwitch Keeper` (#5546).
    private(set) var keeperFolderAccess: [PtySpawnerService.ProtectedFolder: PtySpawnerService.FolderAccessStatus] = [:]
    /// Folders currently awaiting an interactive macOS Files & Folders consent probe (#5546).
    private(set) var requestingKeeperFolders: Set<PtySpawnerService.ProtectedFolder> = []
    let baseEnvironment: [String: String]

    // MARK: runtime state

    private(set) var daemonState = SupervisorState.initial
    private(set) var daemonReady = false
    #if DEBUG
    /// A preview (`-designPreviewOnly holdterminals`): Keep Terminals Running as chosen and as the service runs it, kept
    /// in memory only.
    func previewHold(applied: Bool, chosen: Bool, folders: [PtySpawnerService.ProtectedFolder: PtySpawnerService.FolderAccessStatus] = [:]) {
        holdApplied = applied
        holdTerminals = chosen
        keeperFolderAccess = folders
        requestingKeeperFolders = []
    }
    /// A probe: a service this app does not supervise is up (the probe's `-localPort`).
    func probeServiceUp() { daemonReady = true }
    func setHarnessesForTest(_ reports: [HarnessReport]) { harnesses = reports }
    #endif
    private(set) var remote: RemoteInfo?
    private(set) var remoteProblem: String?
    private(set) var devices: [Device] = []
    private(set) var loginPath: LoginShellPath.Resolution?
    private(set) var harnesses: [HarnessReport] = []
    private(set) var tailscale: TailscaleStatus?
    private(set) var bonjourStatus = StatusLine("Off", .off)
    private(set) var detecting = false
    /// The build time of a newer AgentSwitch.app staged next to this one (assistant-v0 §5), if any.
    private(set) var stagedUpdate: String?
    /// `GET /quota` (docs/ui-v0.md §4.2): nil until the daemon first answers, empty from one without the route.
    private(set) var quota: [QuotaReading]?
    /// A forced re-read (模型 › 用量 › 刷新) is under way.
    private(set) var usageRefreshing = false
    @ObservationIgnored private var usageLoading = false
    /// An install is being checked or started: a second request waits for its outcome.
    @ObservationIgnored private var installing = false
    var errorMessage: String?

    // MARK: agents (docs/agents-v0.md); written by AppModel+Agents.swift

    /// Every install of the four agent CLIs found on this Mac, with versions and sizes as they come in.
    var agents: [AgentReport] = []
    /// Per-node profile mutation counter (`""` for this Mac) bumped by `AgentSettingsState` so Terminals and Rooms
    /// refresh profiles immediately when a profile is added, renamed, edited, or deleted (`#5881`).
    private(set) var profilesRevisions: [String: Int] = [:]

    func profilesRevision(for node: String?) -> Int {
        profilesRevisions[node ?? "", default: 0]
    }

    func notifyProfilesChanged(node: String?) {
        profilesRevisions[node ?? "", default: 0] += 1
    }
    /// What the vendors published when last asked: the saved answer until the first check of this launch.
    var agentReleases: AgentReleaseInfo?
    var agentsChecking = false
    /// 设置 › Agents: which install AgentSwitch runs, the agent's raw value → the install's key.
    var agentUse: [String: String] = [:]
    /// The programs the running service was started with; a choice made since applies when it restarts.
    var agentsApplied: [AgentCLI: String] = [:]
    @ObservationIgnored var agentsScanning = false
    @ObservationIgnored var agentsScanned: Date?
    /// Asked to read again while a read was under way: done once that one ends.
    @ObservationIgnored var agentsRescan = false
    /// An install, update or delete under way, by the agent's raw value: one at a time per agent.
    var agentJobs: [String: AgentJob] = [:]
    @ObservationIgnored var agentTasks: [String: Task<Void, Never>] = [:]
    /// Grok and Antigravity (docs/agents-v0.md §13): what their own programs say of themselves, and whose updater is
    /// at work.
    var agentExtras: [AgentExtra] = []
    var agentExtraJobs: [String: AgentExtraJob] = [:]
    var agentExtraChecking: Set<String> = []
    @ObservationIgnored var agentExtraTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var agentExtrasChecked: Date?
    @ObservationIgnored var agentWatch: Task<Void, Never>?
    /// This Mac's board handed to its service for the other nodes' screens, and what they ask taken from it.
    @ObservationIgnored var agentsShare: Task<Void, Never>?
    @ObservationIgnored var agentsShared: Data?

    let pairingSession = PairingSession()
    /// The nodes this Mac uses (docs/mesh-v0.md).
    let nodes = NodesStore()
    /// Local-only Edge Capability Layer providers, paired phone switches, active grants, and pending approvals (docs/edge-tools-v0.md).
    let edgeTools = EdgeToolsStore()
    /// The daemon-side setting of control-v0 §2: the default work dir.
    let control = ControlSettings()
    /// The rooms' settings of the node Settings › Channels shows (lead #2493), kept past the page: a change on its way
    /// is still known when the page is made anew.
    let roomSettings = RoomSettingsHolder()
    /// Each node's Auto-Allow in Bypass (Settings › Agents), kept past the page as those are (review #4687).
    let bypassAllow = BypassAllowHolder()
    /// The newest release, looked for every six hours and offered in the window and the menu (lead #3512).
    let releases = ReleaseUpdates(defaults: .standard)
    /// The device list has been read at least once; until then the checklist and the first-run wizard do not know
    /// whether a phone is paired.
    private(set) var devicesKnown = false
    /// Logins opened in Terminal (control-v0 §6): the environment is checked again when the app comes back to the front.
    private(set) var loginWatch = LoginWatch()
    @ObservationIgnored private var lastDetected: Date?
    /// Sample data for `-designPreview` (debug builds, docs/ui-v0.md §5): nothing is started, polled or probed.
    @ObservationIgnored private(set) var isDemo = false
    #if DEBUG
    @ObservationIgnored private var demoTransport: HTTPTransport?
    /// What DemoTransport answers from; the preview changes it between renders.
    @ObservationIgnored private(set) var demoBackend: DemoBackend?
    #endif

    // MARK: plumbing

    @ObservationIgnored let config: Locked<RuntimeConfig>
    /// The config the service now starting was checked with, the one it is started with (review #4070: not the config
    /// as it is when its pid comes back).
    @ObservationIgnored let launchedConfig = Locked<RuntimeConfig?>(nil)
    /// Save & Restart of the ports, one at a time for the app, whichever settings page started it (review #4099, #4103).
    let portSave = PortSave()
    @ObservationIgnored private(set) var daemon: ProcessSupervisor!
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private let bonjour = BonjourAdvertiser()
    @ObservationIgnored private var daemonMisses = 0
    static let pollInterval: Duration = .seconds(3)
    /// Consecutive failed checks before the running daemon is restarted (after its start-up grace).
    static let daemonMissLimit = 10
    /// The daemon discovers models before it listens; a Claude CLI that waits on a Keychain prompt takes its full
    /// 30 s discovery timeout, so the grace must cover that plus start-up.
    static let startupGrace: TimeInterval = 120

    /// `-runtimeRoot` / `AGENTSWITCH_APP_RUNTIME` point a development build (`swift run`, Xcode Debug) at a runtime
    /// outside the bundle. A Release build ignores both and runs only the runtime it was signed with (AppPaths).
    #if DEBUG
    static let allowsRuntimeOverride = true
    #else
    static let allowsRuntimeOverride = false
    #endif

    init() {
        // The daemon's vault key from the Keychain, on its stdin (VaultKey.swift); read when the daemon starts.
        RuntimePlan.vaultKey = { VaultKey.hex() }
        let defaults = UserDefaults.standard
        let env = ProcessInfo.processInfo.environment
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let paths = AppPaths.resolve(environment: env, userHome: home, bundleResources: Bundle.main.resourceURL,
                                     runtimeRoot: defaults.string(forKey: "runtimeRoot"),
                                     allowRuntimeOverride: AppModel.allowsRuntimeOverride)
        let options = DaemonOptions.load { defaults.string(forKey: $0) }
        let ports = PortSettings.load { defaults.object(forKey: $0) == nil ? nil : defaults.integer(forKey: $0) }
        let remoteEnabled = RemoteAccess.load { defaults.object(forKey: $0) == nil ? nil : defaults.bool(forKey: $0) }
        let holdTerminals = HoldTerminals.load { defaults.object(forKey: $0) == nil ? nil : defaults.bool(forKey: $0) }
        // The Finder name, what the daemon itself would pick (`scutil --get ComputerName`).
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
        let base = ChildEnvironment.base(from: env, userHome: home)
        self.paths = paths
        browserFront = BrowserFrontKeeper(agentswitchHome: paths.agentswitchHome, daemonPidFile: paths.daemonPidFile)
        self.options = options
        self.ports = ports
        self.remoteEnabled = remoteEnabled
        self.holdTerminals = holdTerminals
        computerName = name
        baseEnvironment = base
        agentUse = defaults.dictionary(forKey: AgentSelection.defaultsKey) as? [String: String] ?? [:]
        config = Locked(RuntimeConfig(paths: paths, ports: ports, options: options, path: LoginShellPath.merge(shellPath: nil, home: home.path),
                                      baseEnvironment: base, remoteName: name, remoteEnabled: remoteEnabled,
                                      holdTerminals: holdTerminals))
        let box = config, launched = launchedConfig
        daemon = ProcessSupervisor(name: "daemon", preflight: {
            var c = box.get()
            if c.holdTerminals {
                let endpoint = await PtySpawnerService.ensureRunning(paths: c.paths)
                c = c.with(ptySpawner: endpoint)
            } else if PtySpawnerService.plistExists(paths: c.paths) {
                await PtySpawnerService.stopAndRemove(paths: c.paths)
            }
            launched.set(c)
            return await RuntimePreflight.daemon(c)
        }, observer: { [weak self] s in Task { @MainActor in self?.daemonChanged(s) } })
        bonjour.onStatus = { [weak self] line in self?.bonjourStatus = line }
        releases.client = { [weak self] in self?.client }
        releases.ready = { [weak self] in self?.daemonReady ?? false }
        releases.confirm = { AppModel.confirmRelease($0) }
        releases.inFront = { NSApp.isActive }
    }

    var client: DaemonClient {
        #if DEBUG
        if let demoTransport { return DaemonClient(port: ports.local, transport: demoTransport) }
        #endif
        return DaemonClient(port: ports.local, tokenFile: paths.agentswitchHome.appendingPathComponent(DaemonClient.tokenFileName))
    }
    /// The service of node `id` through this Mac's own (docs/mesh-v0.md §5.2); nil: this Mac's.
    func client(on id: String?) -> DaemonClient { client.onNode(id, as: nodes.node(id)?.deviceId) }

    // MARK: status lines

    var daemonLine: StatusLine { StatusText.daemon(daemonState, ready: daemonReady, port: ports.local) }
    var remoteLine: StatusLine { StatusText.remote(remote, problem: remoteProblem, daemonReady: daemonReady, enabled: remoteEnabled) }
    var devicesLine: StatusLine { StatusText.devices(devices, online: remote?.onlineDevices) }
    var bonjourLine: StatusLine { StatusText.bonjour(bonjourStatus, remoteEnabled: remoteEnabled) }
    var overallLevel: StatusLevel { StatusText.overall([daemonLine]) }
    var lanAddresses: [String] { remote?.lan.isEmpty == false ? remote!.lan : NetworkAddresses.lanIPv4() }
    var tailnetAddresses: [String] { remote?.tailnet ?? [] }
    var activeDevices: [Device] { devices.filter { !$0.isRevoked } }
    /// Claude Code, Codex, OpenCode; none while the daemon is not up or has no readings.
    var usageRows: [UsageRow] { daemonReady ? Usage.rows(quota ?? []) : [] }
    var usageReadAt: Date? { quota.flatMap(Usage.readAt) }

    // MARK: lifecycle

    /// First run and every launch: login PATH, then the daemon, then polling.
    func launch() {
        Task {
            do {
                try paths.prepareDirectories()
            } catch {
                errorMessage = "无法创建目录：\(error.localizedDescription)"
            }
            let resolution = await LoginShellPath.resolve(shell: baseEnvironment["SHELL"], home: paths.userHome.path,
                                                          base: baseEnvironment)
            loginPath = resolution
            config.set(makeConfig(ports: ports, path: resolution.path))
            sweepAgentStore()
            await daemon.start()
            startPolling()
            releases.start()
            detectEnvironment()
            watchAgentUpdates()
            shareAgents()
        }
    }

    func shutdown() async {
        pollTask?.cancel()
        agentWatch?.cancel()
        bonjour.update(nil)
        // Turned off since the service started holding: its terminals end with it, as they would have without holding
        // (a stopping service only lets go of held ones). Before an update or a restart too: the next service, not
        // holding, would end them at its start anyway.
        // Whenever the process runs, answering or not yet (review #4070): a failed ask leaves them to the next service.
        if HoldTerminals.endsHeldAtStop(applied: holdApplied, chosen: holdTerminals) {
            if daemonState.isRunning {
                do { try await client.endHeldTerminals() } catch { LogFiles.appendLine(paths.daemonLog, "app: ending the held terminals: \(error.localizedDescription)") }
            }
            await daemon.stop()
            if !isDemo { await PtySpawnerService.stopAndRemove(paths: paths) }
        } else {
            await daemon.stop()
        }
    }

    /// 重启服务: the daemon.
    func restartAll() {
        Task { await daemon.restart() }
    }

    func restartDaemon() {
        daemonReady = false
        Task { await daemon.restart() }
    }

    /// New ports take effect by restarting the daemon.
    func applyPorts(_ next: PortSettings) {
        storePorts(next)
        restartAll()
    }

    /// Saved and put in the config for the next launches; nothing restarts here.
    func storePorts(_ next: PortSettings) {
        let defaults = UserDefaults.standard
        for (key, value) in next.keyed { defaults.set(value, forKey: key) }
        ports = next
        config.set(makeConfig(ports: next, path: config.get().path))
        remote = nil
    }

    /// The daemon is about to restart: its remote listener is read again on the next poll.
    func forgetRemote() { remote = nil }

    /// 允许 iPhone 连接: persisted, then the daemon restarts with `AGENTSWITCH_REMOTE` set to match. Bonjour stops at
    /// once when turned off; it comes back on the first poll after the daemon reports its remote listener.
    func setRemoteAccess(_ on: Bool) {
        guard on != remoteEnabled else { return }
        UserDefaults.standard.set(on, forKey: RemoteAccess.key)
        remoteEnabled = on
        config.set(makeConfig(ports: ports, path: config.get().path))
        remote = nil
        remoteProblem = nil
        bonjour.update(nil)
        pairingSession.reset()
        restartDaemon()
    }

    func makeConfig(ports: PortSettings, path: String) -> RuntimeConfig {
        // Each agent's program is the install chosen in 设置 › Agents (docs/agents-v0.md §3): the vendor's own when
        // nothing was chosen, as before. One the scan finds none of is left for the daemon to look for.
        let chosen = AgentSelection.binaries(AgentInventory.scan(layout: agentLayout, path: path), saved: agentUse)
        return RuntimeConfig(paths: paths, ports: ports, options: options, path: path, baseEnvironment: baseEnvironment,
                             remoteName: computerName, opencodeBinary: chosen[.opencode], claudeBinary: chosen[.claude],
                             codexBinary: chosen[.codex], piBinary: chosen[.pi], remoteEnabled: remoteEnabled,
                             holdTerminals: holdTerminals)
    }

    /// Keep Terminals Running: persisted and put in the config, the service left running. It applies at its next
    /// start: restarting now to turn it on would end the terminals open now, the very ones it is meant to keep.
    func setHoldTerminals(_ on: Bool) {
        guard on != holdTerminals else { return }
        UserDefaults.standard.set(on, forKey: HoldTerminals.key)
        holdTerminals = on
        config.set(makeConfig(ports: ports, path: config.get().path))
        guard !isDemo else { return }
        let homePaths = paths
        if on {
            Task.detached { _ = await PtySpawnerService.prepareRevealTarget(paths: homePaths) }
        } else {
            keeperFolderAccess.removeAll()
            requestingKeeperFolders.removeAll()
            if !holdApplied && PtySpawnerService.plistExists(paths: homePaths) {
                Task.detached { await PtySpawnerService.stopAndRemove(paths: homePaths) }
            }
        }
    }

    /// Manually pre-authorizes a protected folder (`Desktop` / `Documents` / `Downloads`) for `AgentSwitch Keeper`
    /// via `launchd` `probe-folder:<name>`, falling back to `--probe-folder` if the spawner is unavailable (#5546).
    func requestKeeperFolderAccess(_ folder: PtySpawnerService.ProtectedFolder) {
        guard !isDemo, holdTerminals, !requestingKeeperFolders.contains(folder) else { return }
        requestingKeeperFolders.insert(folder)
        let homePaths = paths
        Task {
            defer { requestingKeeperFolders.remove(folder) }
            let status = await PtySpawnerService.requestFolderAccess(folder, paths: homePaths)
            if status == .unavailable, FileManager.default.fileExists(atPath: homePaths.stableKeeperApp.path) {
                let openConfig = NSWorkspace.OpenConfiguration()
                openConfig.arguments = ["--probe-folder", folder.rawValue]
                openConfig.activates = false
                openConfig.createsNewApplicationInstance = true
                _ = try? await NSWorkspace.shared.openApplication(at: homePaths.stableKeeperApp, configuration: openConfig)
            }
            guard holdTerminals else { return }
            if status != .unavailable {
                keeperFolderAccess[folder] = status
            }
        }
    }

    /// Re-checks ONLY folders the user has already probed in this session (never triggers unsolicited prompts) (#5546).
    func recheckKnownKeeperFolders() {
        guard !isDemo, holdTerminals else { return }
        let known = Array(keeperFolderAccess.keys)
        guard !known.isEmpty else { return }
        let homePaths = paths
        Task {
            for folder in known {
                guard holdTerminals else { return }
                let status = await PtySpawnerService.recheckKnownFolderAccess(folder, paths: homePaths)
                guard holdTerminals else { return }
                if status != .unavailable {
                    keeperFolderAccess[folder] = status
                }
            }
        }
    }

    /// Opens System Settings › Privacy & Security › Files & Folders (#5546).
    func openFilesAndFoldersSettings() {
        NSWorkspace.shared.open(PtySpawnerService.filesAndFoldersURL)
    }

    private func daemonChanged(_ s: SupervisorState) {
        // A new process: it was started with the programs the config named just now.
        if let pid = s.pid, pid != daemonState.pid {
            agentsApplied = config.get().agentBinaries
            holdApplied = (launchedConfig.get() ?? config.get()).holdTerminals
            edgeTools.resetUnsupported()
        }
        if !s.isRunning {
            daemonReady = false
            remote = nil
            bonjour.update(nil)
            pairingSession.reset()
        }
        daemonState = s
    }

    // MARK: polling

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollOnce()
                try? await Task.sleep(for: AppModel.pollInterval)
            }
        }
    }

    func pollOnce() async {
        guard !isDemo else { return }
        await pollDaemon()
        if daemonReady {
            await edgeTools.pollPending(client: client)
        }
        pollUpdate()
    }

    // MARK: - updates (assistant-v0 §5)

    /// A staged newer bundle, and the phone's go-ahead to install it (the daemon leaves a request file).
    private func pollUpdate() {
        guard let app = paths.runtime.appBundle else { return }
        stagedUpdate = AppUpdate.newerStaged(than: app)
        removePrevious(app)
        let request = paths.agentswitchHome.appendingPathComponent(AppUpdate.requestFile)
        guard FileManager.default.fileExists(atPath: request.path) else { return }
        try? FileManager.default.removeItem(at: request)
        if stagedUpdate != nil { Task { await installUpdate() } }
    }

    /// The bundle the last switch set aside, gone once this copy's daemon answers and the old copy has quit (user #926:
    /// it showed as a second app, "prev-AgentSwitch"). Off the main thread with a deadline, as every move of a bundle:
    /// a removal macOS holds for a permission is left to finish whenever someone answers, and not tried again.
    @ObservationIgnored private var previousGone = false
    private func removePrevious(_ app: URL) {
        guard !previousGone, !installing, !updating, daemonReady else { return }
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        let previous = app.deletingLastPathComponent().appendingPathComponent(AppUpdate.previousName)
        guard FileManager.default.fileExists(atPath: previous.path) else { previousGone = true; return }
        if running.contains(where: { $0.standardizedFileURL.path == previous.standardizedFileURL.path }) { return }
        previousGone = true
        // Only the bundle looked at here goes: an install started meanwhile sets aside another one under the same name
        // (review #945), and waits for this removal before it does.
        let identity = AppUpdate.identity(previous)
        let going = removing
        going.start()
        previousRemoval = Task {
            _ = await AppUpdate.offMain(wait: AppUpdate.accessWait) {
                defer { going.done() }
                try AppUpdate.removePrevious(nextTo: app, running: running, identity: identity)
            }
        }
    }
    @ObservationIgnored private var previousRemoval: Task<Void, Never>?
    /// On until the removal's thread is done, also past the wait for it (review #953): no install starts meanwhile.
    @ObservationIgnored private let removing = StillGoing()

    /// Asks, then installs the build waiting in `build/next` (the menu bar and Settings › General, user #638).
    func askToInstallUpdate(_ built: String) {
        let alert = NSAlert()
        alert.messageText = "安装新版本？"
        alert.informativeText = "AgentSwitch 将退出并替换为构建于 \(TimeText.build(built)) 的版本，正在运行的任务将中断。新版本 \(AppUpdate.healthWait) 秒内未启动时，自动恢复当前版本。macOS 请求文件夹访问权限时，请选择允许。"
        alert.addButton(withTitle: "Install & Restart")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { Task { await installUpdate() } }
    }

    /// Asks before a release downloaded by this Mac's service is installed (the window's strip, the menu bar).
    static func confirmRelease(_ version: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "安装 AgentSwitch \(version)？"
        alert.informativeText = ReleaseUpdates.confirmText
        alert.addButton(withTitle: "Install & Restart")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The switch, all done by this app (macOS lets it touch its own folder; a helper left behind after it quit was held
    /// by the privacy checks): stop the children, swap the bundles, start the new copy and wait, hidden, for its daemon.
    /// It answers: this copy quits. It does not: this copy stops it, puts itself back and starts again. Nothing changes
    /// when the folder check fails; the reason goes to the menu and, through the daemon, to the conversation.
    func installUpdate() async {
        guard let app = paths.runtime.appBundle, let staged = stagedUpdate, !installing else { return }
        installing = true
        defer { installing = false }
        await previousRemoval?.value
        if removing.isOn {
            let said = "AgentSwitch 正在删除上一次更新留下的旧版本（macOS 可能在等待授权），请稍后再安装。"
            errorMessage = said
            writeUpdateResult(ok: false, reverted: false, from: AppUpdate.built(app), to: staged, reason: said)
            return
        }
        let from = AppUpdate.built(app)
        let running = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        if let problem = AppUpdate.previousProblem(nextTo: app, running: running) {
            errorMessage = problem
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: problem)
            return
        }
        // Verify staged bundle identity & code signature before stopping the running daemon/terminals (H-6).
        let stageProblem = await Task.detached(priority: .userInitiated) { AppUpdate.stagedProblem(nextTo: app) }.value
        if let problem = stageProblem {
            errorMessage = problem
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: problem)
            return
        }
        if let problem = await AppUpdate.folderAccessProblem(app: app) {
            errorMessage = problem
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: problem)
            return
        }
        // The windows open now, for the new copy to open again (`UpdateWindows`).
        keepWindows()
        await shutdown()
        releaseInstance()
        // Off the main thread with a deadline: a move macOS holds must not freeze the app with the services stopped.
        let giveUp = GiveUp()
        // Looked at again just before the swap: a copy may have started from the set-aside bundle since (review #986).
        let runningNow = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        switch await AppUpdate.offMain(wait: AppUpdate.accessWait * 4, { try AppUpdate.swapIn(app: app, running: runningNow, proceed: { giveUp.proceed }) }) {
        case .done: break
        case .failed(let error):
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: "安装新版本失败：\(error.localizedDescription)")
            return await restart(app)
        case .timedOut:
            giveUp.now()
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: "macOS 未允许替换 App。请检查「App 管理」权限。")
            return await restart(app)
        }
        updating = true
        hideForUpdate()
        let started = try? await launchCopy(of: app)
        if started != nil, await newDaemonAnswers() {
            writeUpdateResult(ok: true, reverted: false, from: from, to: staged, reason: "")
            return exitApp()
        }
        if let started { await stopCopy(started, bundle: app) }
        let giveUpBack = GiveUp()
        let kept = FoundPath()
        let back = await AppUpdate.offMain(wait: AppUpdate.accessWait * 4, { kept.set(try AppUpdate.swapBack(app: app, proceed: { giveUpBack.proceed })) })
        if case .timedOut = back { giveUpBack.now() }
        switch back {
        case .done:
            writeUpdateResult(ok: false, reverted: true, from: from, to: staged,
                              reason: "新版本 \(AppUpdate.healthWait) 秒内未启动（本机端口 \(ports.local)），已保留为 \(kept.value?.lastPathComponent ?? AppUpdate.failedName)")
        case .failed(let error):
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: "新版本未启动，恢复原版本失败：\(error.localizedDescription)")
        case .timedOut:
            writeUpdateResult(ok: false, reverted: false, from: from, to: staged, reason: "新版本未启动，macOS 未允许恢复原版本")
        }
        await restart(app)
    }

    /// Set by the app delegate: frees the single-instance lock for the copy about to start, and quits once the
    /// children are already stopped.
    @ObservationIgnored var releaseInstance: @MainActor () -> Void = {}
    /// Set by the app delegate: writes down the windows open now, before an update stops this copy.
    @ObservationIgnored var keepWindows: @MainActor () -> Void = {}
    @ObservationIgnored var exitApp: @MainActor () -> Void = {}
    /// Set by the app delegate: orders out all windows and drops Dock presence while waiting on the new copy (#5471).
    @ObservationIgnored var hideForUpdate: @MainActor () -> Void = {}
    /// Set by the app delegate: restores `.regular` activation policy before showing a critical update alert (#5471).
    @ObservationIgnored var restoreForAlert: @MainActor () -> Void = {}
    /// Hides the menu bar item while this copy only waits on the new one.
    private(set) var updating = false

    /// What the last update result said, for the alert when even the way back cannot start.
    @ObservationIgnored private var lastUpdateReason: String?

    private func writeUpdateResult(ok: Bool, reverted: Bool, from: String?, to: String?, reason: String) {
        lastUpdateReason = reason.isEmpty ? nil : reason
        try? AppUpdate.result(ok: ok, reverted: reverted, from: from, to: to, reason: reason)
            .write(to: paths.agentswitchHome.appendingPathComponent(AppUpdate.resultFile), options: .atomic)
    }

    /// A second copy of the app at `bundle`, while this one still runs (same bundle id: a new instance).
    private func launchCopy(of bundle: URL) async throws -> NSRunningApplication {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        return try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
    }

    private func newDaemonAnswers() async -> Bool {
        let client = client
        let deadline = Date().addingTimeInterval(TimeInterval(AppUpdate.healthWait))
        while Date() < deadline {
            if (try? await client.health())?.ok == true { return true }
            try? await Task.sleep(for: .seconds(2))
        }
        return false
    }

    /// The new copy's orderly quit (it stops its children), then force; then anything still running from its bundle.
    private func stopCopy(_ copy: NSRunningApplication, bundle: URL) async {
        copy.terminate()
        for _ in 0..<20 where !copy.isTerminated { try? await Task.sleep(for: .milliseconds(500)) }
        if !copy.isTerminated { copy.forceTerminate() }
        // What it started from the bundle, but not the terminals held for the next service (review #4069): this copy,
        // put back, takes them up again.
        for pid in UpdateCleanup.victims(UpdateCleanup.table(), bundle: bundle.path, own: getpid()) { kill(pid, SIGKILL) }
    }

    /// Whatever is at `bundle` now starts afresh; this copy leaves.
    private func restart(_ bundle: URL) async {
        do {
            _ = try await launchCopy(of: bundle)
        } catch {
            // Nothing would say what happened once this copy is gone (review #1109): said on this Mac first.
            restoreForAlert()
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "AgentSwitch 没能重新启动"
            alert.informativeText = [lastUpdateReason, error.localizedDescription].compactMap { $0 }.joined(separator: "\n\n")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        exitApp()
    }

    private func pollDaemon() async {
        guard case .running(_, let since) = daemonState.phase else { return }
        let client = client
        let healthy = (try? await client.health())?.ok == true
        daemonReady = healthy
        daemonMisses = healthy ? 0 : daemonMisses + 1
        if !healthy {
            if daemonMisses >= AppModel.daemonMissLimit && Date().timeIntervalSince(since) > AppModel.startupGrace {
                daemonMisses = 0
                await daemon.reportUnhealthy("健康检查连续失败")
            }
            return
        }
        do {
            let info = try await client.remoteInfo()
            remote = info
            remoteProblem = nil
        } catch {
            remote = nil
            remoteProblem = error.localizedDescription
        }
        await refreshDevices()
        await nodes.refreshIfDue(self)
        await control.refreshWorkDirIfStale(client)
        bonjour.update(remoteEnabled ? BonjourRecord.advertisement(info: remote, fallbackPort: ports.remote, computerName: computerName) : nil)
    }

    /// The panel opening and 模型 take the daemon's cached readings (it reads again once they are a minute old);
    /// `force` (模型 › 刷新) has every provider read now. Quiet on failure: the last readings stay, and a daemon without
    /// the route shows no usage at all.
    func refreshUsage(force: Bool = false) async {
        guard daemonReady, force || !usageLoading else { return }
        usageLoading = true
        if force { usageRefreshing = true }
        defer {
            usageLoading = false
            if force { usageRefreshing = false }
        }
        do {
            quota = try await client.quota(refresh: force)
        } catch DaemonError.notSupported {
            quota = []
        } catch {
            // Not running, timed out: keep what was read last.
        }
    }

    func refreshDevices(quiet: Bool = false) async {
        guard daemonReady else { return }
        do {
            let fresh = try await client.devices()
            if fresh != devices { devices = fresh }
            devicesKnown = true
        } catch DaemonError.notSupported {
            if !devices.isEmpty { devices = [] }
            devicesKnown = true
        } catch {
            if !quiet { errorMessage = error.localizedDescription }
        }
    }

    // MARK: environment

    /// The login shell asked for its PATH again: a vendor's installer may just have added its folder to the profile.
    /// The service gets it at its next start.
    func reloadLoginPath() async {
        guard !isDemo else { return }
        let resolution = await LoginShellPath.resolve(shell: baseEnvironment["SHELL"], home: paths.userHome.path, base: baseEnvironment)
        loginPath = resolution
        config.set(makeConfig(ports: ports, path: resolution.path))
    }

    #if DEBUG
    /// `-designPreview`: the PATH the login shell is taken to have said.
    func setDemoShellPath(_ shell: String) {
        loginPath = LoginShellPath.Resolution(path: LoginShellPath.merge(shellPath: shell, home: paths.userHome.path), source: .loginShell, note: nil, shell: shell)
    }
    #endif

    func detectEnvironment() {
        guard !detecting, !isDemo else { return }
        refreshAgents()
        detecting = true
        let path = config.get().path
        let home = paths.userHome.path
        let env = baseEnvironment
        Task {
            async let reports = HarnessDetector(path: path, home: home, environment: env).detectAll()
            async let ts = Tailscale.detect(path: path, environment: env)
            harnesses = await reports
            loginWatch = loginWatch.settled(by: harnesses, now: Date())
            tailscale = await ts
            lastDetected = Date()
            detecting = false
        }
    }

    // MARK: login and the setup checklist (control-v0 §6)

    /// 登录: the harness's own login command in a new Terminal window, under the PATH the daemon gets. The environment is
    /// checked again when the user comes back to the app (`appBecameActive`) or taps 重新检测.
    func login(_ harness: Harness) {
        guard !isDemo else { return }
        let binary = harnesses.first { $0.harness == harness }?.binary
        let command = HarnessLogin.shellCommand(harness, binary: binary, path: config.get().path)
        loginWatch = loginWatch.starting(harness, at: Date())
        Task {
            // macOS asks once whether AgentSwitch may control Terminal; osascript waits for that answer.
            let result = try? await ProcessRunner.run(HarnessLogin.osascript, HarnessLogin.terminalScriptArguments(command: command),
                                                      timeout: 120)
            if let problem = HarnessLogin.problem(harness, result: result) {
                loginWatch = loginWatch.dropping(harness)
                errorMessage = problem
            }
        }
    }

    /// Back from Terminal: a login may have finished, or something was installed.
    func appBecameActive() {
        guard loginWatch.recheckDue(now: Date(), unmet: setupUnmet, lastDetected: lastDetected) else { return }
        detectEnvironment()
    }

    /// 环境 › 设置清单, from what the app already knows.
    var setupItems: [SetupItem] {
        SetupChecklist.items(SetupFacts(harnesses: harnesses, devices: devicesKnown ? devices : nil, tailscale: tailscale,
                                        tailnet: tailnetAddresses, workDir: control.workDir, home: paths.userHome.path,
                                        installJobs: harnessInstallJobs,
                                        agentUpdates: agentUpdateCount))
    }

    /// The job installing a harness's own (the vendor's) version in 设置 › Agents, if there is one.
    private func stableInstallJob(_ harness: Harness) -> AgentJob? {
        guard let job = agentJobs[harness.agent.rawValue], job.source == .stable, job.row == AgentRow.missing(.stable, available: nil).id else { return nil }
        return job
    }

    /// Active or failed `.stable` install jobs for each harness, with live phase/fraction/cancellable/error (`#5855`).
    var harnessInstallJobs: [Harness: AgentJob] {
        Dictionary(uniqueKeysWithValues: Harness.allCases.compactMap { harness in
            stableInstallJob(harness).map { (harness, $0) }
        })
    }

    /// The harnesses being installed right now, and why the last install of one stopped.
    var harnessesInstalling: Set<Harness> { Set(Harness.allCases.filter { stableInstallJob($0)?.failed == false }) }
    var harnessInstallsFailed: [Harness: String] {
        Dictionary(uniqueKeysWithValues: Harness.allCases.compactMap { harness in stableInstallJob(harness)?.error.map { (harness, $0) } })
    }

    var setupUnmet: Int { SetupChecklist.unmet(setupItems) }

    /// `name=version` of the bundled runtime (VERSIONS).
    var runtimeVersions: [String: String] {
        #if DEBUG
        if isDemo { return DemoData.versions }
        #endif
        return paths.runtime.versions()
    }

    #if DEBUG
    /// Injects a fake HTTP transport for unit tests without touching the real daemon.
    func stageTransportForTests(_ transport: HTTPTransport, ready: Bool = true) {
        demoTransport = transport
        daemonReady = ready
    }

    /// `-designPreview`: this Mac with other nodes paired (docs/mesh-v0.md), after `loadDemo()`.
    func loadDemoNodes() {
        demoBackend?.set(nodes: true)
        devices = DemoData.nodeDevices(now: Date())
        nodes.loadDemo(DemoData.nodeList)
    }

    /// `-designPreview`: every piece of state a view reads, from DemoData; the daemon API answers from DemoTransport.
    /// `fresh`: a Mac on its first run (no phone paired, Codex missing, OpenCode logged out, Tailscale stopped).
    func loadDemo(fresh: Bool = false) {
        isDemo = true
        let backend = demoBackend ?? DemoBackend(home: paths.userHome.path)
        backend.set(pairedDevices: !fresh)
        demoBackend = backend
        demoTransport = DemoTransport(backend: backend)
        let now = Date()
        daemonState = SupervisorState(phase: .running(pid: 51240, since: now.addingTimeInterval(-3 * 3600)), wanted: true,
                                      failures: 0, restarts: 0, lastExit: nil)
        daemonReady = true
        remote = DemoData.remote(fresh: fresh)
        remoteProblem = nil
        devices = fresh ? [] : DemoData.devices(now: now)
        devicesKnown = true
        loginPath = LoginShellPath.Resolution(path: DemoData.path(home: paths.userHome.path), source: .loginShell, note: nil,
                                              shell: DemoData.path(home: paths.userHome.path))
        harnesses = fresh ? DemoData.freshHarnesses(home: paths.userHome.path) : DemoData.harnesses(home: paths.userHome.path)
        loadDemoAgents(fresh: fresh)
        tailscale = fresh ? DemoData.tailscaleStopped : DemoData.tailscale
        bonjourStatus = StatusLine("Published · Port 4713", .ok)
        stagedUpdate = fresh ? nil : DemoData.stagedBuild
        // Settings shows the made-up release; the window and the menu keep their usual look.
        releases.offers = false
        quota = DemoData.quota(now: now, fresh: fresh)
    }
    #endif
}
