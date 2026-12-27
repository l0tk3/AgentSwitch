import AgentSwitchMacCore
import AppKit
import Observation

/// The browser's identity and engine on the Browser page (docs/browser-v0.md §7.2 第 5、6 条; design page
/// `docs/design/implemented/browser-window.html`, states identity / update / missing): what the status bar's right end
/// says and what its box changes — the fingerprint (a restart), the proxy (at once; its password sealed under
/// the vault key before anything is sent) and the engine (download, update, cancel).
@MainActor
@Observable
final class BrowserIdentityModel {
    enum Work: Equatable { case fingerprint, proxy, restart, engine }

    private(set) var identity: BrowserIdentity?
    private(set) var engine: BrowserEngine?
    /// The engine the service runs its browser with now (`camoufox`; `chrome` until Camoufox is installed).
    private(set) var engineInUse = "chrome"
    /// The box is open.
    var open = false { didSet { if open != oldValue { openChanged() } } }
    private(set) var working: Work?
    private(set) var checking = false
    private(set) var problem: String?
    /// The proxy's fields as typed.
    var draft = BrowserProxyDraft()
    /// The version table, as last read (camoufox-versions/brief.md); its sheet is open.
    private(set) var versions: BrowserEngineVersions?
    private(set) var loadingVersions = false
    private(set) var versionsProblem: String?
    /// Whether prerelease / Beta Camoufox builds are shown & checked (`#6027`; default off).
    private(set) var includePrerelease = false
    private(set) var savingSettings = false
    private(set) var pruningCache = false
    var versionsOpen = false

    @ObservationIgnored private let service: () -> (any BrowserIdentityService)?
    @ObservationIgnored private let sealer: BrowserSealer?
    @ObservationIgnored private var followTask: Task<Void, Never>?
    @ObservationIgnored private var settingsGen = 0
    @ObservationIgnored private var versionsGen = 0
    /// How often an update under way is read.
    private static let followInterval: Duration = .seconds(1)

    init(service: @escaping () -> (any BrowserIdentityService)?, sealer: BrowserSealer?) {
        self.service = service
        self.sealer = sealer
    }

    /// Camoufox runs: there is an identity to show and change.
    var hasIdentity: Bool { engineInUse == "camoufox" }
    var statusWord: String { BrowserIdentityText.status(identity, engine: engineInUse) }
    var engineWord: String? { BrowserEngineText.status(engine) }
    var updating: Bool { engine?.update.running == true }
    var canSeal: Bool { sealer != nil }

    /// The tab list said which engine runs; a change (Camoufox just installed) is read again.
    func engineChanged(_ name: String) {
        guard name != engineInUse else { return }
        engineInUse = name
        Task { await refresh() }
    }

    /// One read of both. A service without them (an older one) shows nothing.
    func refresh() async {
        guard let service = service() else { return }
        if let fresh = try? await service.browserEngine(check: false) { take(fresh) }
        guard hasIdentity, let fresh = try? await service.browserIdentity() else { return }
        take(fresh, resetDraft: !open)
    }

    private func take(_ fresh: BrowserIdentity, resetDraft: Bool) {
        if identity != fresh { identity = fresh }
        if resetDraft { draft = BrowserProxyDraft(fresh.proxy) }
    }

    private func take(_ fresh: BrowserEngine) {
        if engine != fresh { engine = fresh }
        if let settings = fresh.settings, includePrerelease != settings.includePrerelease {
            includePrerelease = settings.includePrerelease
        }
        if fresh.update.running { follow() }
    }

    private func openChanged() {
        problem = nil
        guard open else { return }
        draft = BrowserProxyDraft(identity?.proxy)
        Task {
            await refresh()
            draft = BrowserProxyDraft(identity?.proxy)
            // Not installed yet: what there is to download, and how large.
            if engine?.camoufox == nil, engine?.available == nil, !updating { await check() }
        }
    }

    // MARK: fingerprint

    func newFingerprint() {
        run(.fingerprint) { [self] service in take(try await service.newFingerprint(), resetDraft: false) }
    }

    /// A JSON file of Camoufox's properties, picked by the person.
    func importFingerprint() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = "选择一份指纹（Camoufox 属性的 JSON）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), data.count <= 256 * 1024 else { problem = "无法读取所选文件，或文件过大。"; return }
        run(.fingerprint) { [self] service in take(try await service.importFingerprint(json: data), resetDraft: false) }
    }

    /// The browser again, so the exit's time zone is in force.
    func restartBrowser() {
        run(.restart) { [self] service in take(try await service.restartBrowser(), resetDraft: false) }
    }

    // MARK: proxy

    /// `Apply`: a typed password is sealed under the node's vault key, and what stands for it sent.
    func applyProxy() {
        guard draft.canApply, let site = BrowserIdentityText.proxySite(draft.server) else { return }
        let draft = draft, current = identity?.proxy, sealer = sealer
        run(.proxy) { [self] service in
            var ciphertext: String?
            if !draft.password.isEmpty {
                guard let sealer else { throw CommandError("此处无法保存代理密码。") }
                ciphertext = try await sealer(GateSealRequest(label: BrowserIdentityText.proxyLabel, sites: site, value: draft.password))
            }
            take(try await service.setProxy(draft.request(ciphertext: ciphertext, current: current)), resetDraft: true)
        }
    }

    /// `Direct`: no proxy from now on.
    func direct() {
        run(.proxy) { [self] service in take(try await service.setProxy(nil), resetDraft: true) }
    }

    // MARK: engine

    /// Asks what could be installed.
    func check() async {
        guard let service = service(), !checking else { return }
        checking = true
        defer { checking = false }
        do { take(try await service.browserEngine(check: true)) } catch { problem = BrowserPageModel.describe(error) }
    }

    /// `Download` / `Update`: installs `available` (including paired `availablePlaywright` when present, `#6027`),
    /// falling back to `"latest"` when no offer has been fetched yet.
    func updateEngine() {
        let offer = engine?.available
        let playwright = engine?.availablePlaywright?.version
        run(.engine) { [self] service in
            if let offer, let playwright {
                try await service.installEngine(camoufox: offer.version, playwright: playwright)
            } else if let offer {
                try await service.installEngine(camoufox: offer.version, playwright: nil)
            } else {
                try await service.updateEngine(camoufox: "latest")
            }
            take(try await service.browserEngine(check: false))
        }
    }

    /// Reads the version table (GitHub and npm are asked: a moment).
    func loadVersions() async {
        guard let service = service() else { return }
        versionsGen += 1
        let gen = versionsGen
        loadingVersions = true
        versionsProblem = nil
        defer { if gen == versionsGen { loadingVersions = false } }
        do {
            let fresh = try await service.engineVersions()
            guard gen == versionsGen else { return }
            versions = fresh
            if let flag = fresh.includePrerelease, includePrerelease != flag {
                includePrerelease = flag
            }
        } catch {
            guard gen == versionsGen else { return }
            versionsProblem = BrowserPageModel.describe(error)
        }
    }

    /// Toggles `includePrerelease`, persists via `PUT /browser/engine/settings` (gracefully tolerating older daemons),
    /// then refreshes available update + version table (`#6027`).
    func setIncludePrerelease(_ on: Bool) {
        guard includePrerelease != on else { return }
        let previous = includePrerelease
        includePrerelease = on
        guard let service = service() else { return }
        settingsGen += 1
        let gen = settingsGen
        savingSettings = true
        problem = nil
        versionsProblem = nil
        Task { [weak self] in
            defer {
                if let self, gen == self.settingsGen { self.savingSettings = false }
            }
            do {
                try await service.setEngineSettings(includePrerelease: on)
            } catch DaemonError.notSupported(_) {
                // Older daemon without `/browser/engine/settings`: keep client-side filter toggle working.
                return
            } catch {
                guard let self, gen == self.settingsGen else { return }
                self.includePrerelease = previous
                let reason = BrowserPageModel.describe(error)
                self.problem = reason
                self.versionsProblem = reason
                return
            }
            guard let self, gen == self.settingsGen else { return }
            if let freshEngine = try? await service.browserEngine(check: true), gen == self.settingsGen {
                self.take(freshEngine)
            }
            if gen == self.settingsGen, self.versions != nil || self.versionsOpen {
                await self.loadVersions()
            }
        }
    }

    /// Removes unused cached engine versions via `POST /browser/engine/prune` without touching Cookie/Fingerprint/Profile (`#6027`).
    func pruneCache() {
        guard !pruningCache, working == nil, let service = service() else { return }
        pruningCache = true
        problem = nil
        versionsProblem = nil
        Task { [weak self] in
            defer { self?.pruningCache = false }
            do {
                try await service.pruneEngineCache()
                if let freshEngine = try? await service.browserEngine(check: false) {
                    self?.take(freshEngine)
                }
                if self?.versions != nil {
                    await self?.loadVersions()
                }
            } catch {
                let reason = BrowserPageModel.describe(error)
                self?.problem = reason
                self?.versionsProblem = reason
            }
        }
    }

    /// `Install…` confirmed: the pair of that row, through the update the box shows; the sheet closes for it.
    func install(_ row: BrowserEngineVersions.Row) {
        guard row.installable else { return }
        let playwright: String? = if case .version(let v) = row.playwright { v } else { nil }
        versionsOpen = false
        run(.engine) { [self] service in
            try await service.installEngine(camoufox: row.version, playwright: playwright)
            take(try await service.browserEngine(check: false))
        }
    }

    /// `Switch Now`: the build that waits for the tabs to be closed is switched to at once.
    func switchNow() {
        run(.engine) { [self] service in
            try await service.switchEngineNow()
            take(try await service.browserEngine(check: false))
        }
    }

    func cancelUpdate() {
        run(.engine) { [self] service in
            try await service.cancelEngineUpdate()
            take(try await service.browserEngine(check: false))
        }
    }

    /// Reads an update under way until it is over, then what the browser now is.
    private func follow() {
        guard followTask == nil else { return }
        followTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.followInterval)
                guard let self, let service = self.service() else { break }
                guard let fresh = try? await service.browserEngine(check: false) else { continue }
                if self.engine != fresh { self.engine = fresh }
                if !fresh.update.running { break }
            }
            self?.followTask = nil
            await self?.refresh()
        }
    }

    private func run(_ work: Work, _ body: @escaping @MainActor (any BrowserIdentityService) async throws -> Void) {
        guard working == nil, let service = service() else { return }
        working = work
        problem = nil
        Task {
            defer { working = nil }
            do { try await body(service) } catch { problem = BrowserPageModel.describe(error) }
        }
    }

    /// The design preview: what the box shows, without a service.
    func preview(identity: BrowserIdentity?, engine: BrowserEngine?, inUse: String, open: Bool, versions: BrowserEngineVersions? = nil, includePrerelease: Bool? = nil) {
        self.versions = versions
        self.identity = identity
        self.engine = engine
        self.includePrerelease = includePrerelease ?? versions?.includePrerelease ?? engine?.includePrerelease ?? false
        engineInUse = inUse
        draft = BrowserProxyDraft(identity?.proxy)
        self.open = open
    }
}
