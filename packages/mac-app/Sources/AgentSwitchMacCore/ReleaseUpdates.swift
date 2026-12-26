import Foundation
import Observation

/// The newest GitHub release and this Mac's way to it, one for Settings › General › App Updates, the main window's
/// strip and the menu bar (lead #3512, user #3522): this Mac's service looks when the app starts and every six hours
/// (`ReleaseOffer`), downloads and verifies on `Update…`, and installs once the user confirms. `Skip This Version`
/// keeps that version quiet; `Don't Remind Me` turns the looking off, as the toggle in Settings does.
@MainActor @Observable
public final class ReleaseUpdates {
    /// What this Mac's service last said (`/update/release`).
    public private(set) var state: NodeReleaseUpdate?
    /// A call of the user's is on its way.
    public private(set) var busy = false
    /// What a call of the user's got back, when it was refused; gone once a later answer comes.
    public private(set) var problem: String?
    /// The last look that got an answer.
    public private(set) var checkedAt: Date?
    public private(set) var skipped: String?
    public var autoCheck: Bool {
        didSet {
            guard autoCheck != oldValue else { return }
            defaults?.set(autoCheck, forKey: ReleaseOffer.autoCheckKey)
            if started { watch() }
        }
    }

    /// This Mac's service; nil before the app has one.
    @ObservationIgnored public var client: @MainActor () -> DaemonClient? = { nil }
    /// The service answers: the first look waits for it.
    @ObservationIgnored public var ready: @MainActor () -> Bool = { false }
    /// Asks before installing `version`; true: install. The app's asks with an alert.
    @ObservationIgnored public var confirm: @MainActor (String) -> Bool = { _ in false }
    /// The app is in front: `Update…` asks to install as soon as the package is verified. Else the strip and the
    /// menu say `Install…` and wait for the user.
    @ObservationIgnored public var inFront: @MainActor () -> Bool = { false }
    /// Off for the design preview's made-up service (`loadDemo`): nothing is offered.
    @ObservationIgnored public var offers = true

    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    /// `Update…` started this download: the first answer taken that says it ended asks to install, once (`settle`).
    @ObservationIgnored private var askWhenReady: String?
    /// The calls sent, numbered; the last whose answer was taken, and the last such of a check, a download or an
    /// install (`call`).
    @ObservationIgnored private var sent = 0
    @ObservationIgnored private var taken = 0
    @ObservationIgnored private var takenAction = 0
    /// Checks, downloads and installs on their way (the looks too).
    @ObservationIgnored private var acting = 0
    /// The call `problem` is of.
    @ObservationIgnored private var problemOf = 0

    /// `defaults` nil: the two choices are kept only while the app runs (probes, tests).
    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        autoCheck = defaults?.object(forKey: ReleaseOffer.autoCheckKey) as? Bool ?? true
        skipped = defaults?.string(forKey: ReleaseOffer.skippedKey)
    }

    /// The version the window and the menu offer, nil: nothing to say.
    public var offer: String? { offers && autoCheck ? ReleaseOffer.offered(state, skipped: skipped) : nil }

    /// What the strip and the menu say of `offer`.
    public var line: ReleaseOffer.Line? { offer.map { ReleaseOffer.line(state, offered: $0, problem: problem) } }

    /// Downloaded and verified: `Update…` asks to install at once.
    public var readyToInstall: Bool { offer != nil && state?.phase == "ready" && state?.staged == offer }

    public static let confirmText = "AgentSwitch 将退出并换成新版本，正在运行的任务会中断，新版本 \(AppUpdate.healthWait) 秒内未启动时，自动恢复当前版本，macOS 请求文件夹访问权限时，请选择允许"

    // MARK: looking

    /// From the app's launch: the first look once the service answers, then every six hours while `autoCheck` is on.
    public func start() {
        started = true
        watch()
    }

    private func watch() {
        looking?.cancel()
        looking = nil
        guard autoCheck else { return }
        looking = Task { [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.lookWhenReady() else { return }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    /// Seconds until the next try.
    private func lookWhenReady() async -> TimeInterval {
        guard ready(), client() != nil else { return 5 }
        // A call of the user's is on its way: it says what the service has.
        if busy { return 60 }
        do {
            _ = try await call("check")
            return ReleaseOffer.interval
        } catch {
            return ReleaseOffer.retry
        }
    }

    // MARK: the user's

    public func refresh() async {
        // A check, a download or an install on its way says what the service has when it comes back (review #3554).
        guard acting == 0 else { return }
        // The service is not up yet: the buttons say what they can.
        _ = try? await call(nil)
        // The service started anew and has not looked since (`idle`): it looks now, for the strip not to go with it.
        if state?.phase == "idle", offers, autoCheck, ready(), !busy { _ = try? await call("check") }
    }

    public func check() { run("check") }

    /// Settings' `Download`: the package is fetched and verified; Settings' `Install…` asks.
    public func prepare(_ version: String) { run("prepare", version: version) }

    public func install(_ version: String) { run("install", version: version) }

    /// The strip's and the menu's `Update…`: asks to install what is downloaded; else downloads and verifies (the
    /// service is asked again first, for the release it offers since it last started), then asks. Skipped or turned
    /// off on the way, it stops where it is (review #3545).
    public func update() {
        guard let version = offer, !busy else { return }
        if readyToInstall {
            askWhenReady = nil
            return askToInstall(version)
        }
        busy = true
        problem = nil
        Task {
            let downloaded = await download(version)
            busy = false
            // Downloaded and verified already (Settings, or another node's update sheet): asked now, while it is still
            // offered and the app is in front; else `Install…` waits on the strip.
            if downloaded, offer == version, inFront() { askToInstall(version) }
        }
    }

    /// True: `version` is downloaded and verified already; else its download is under way, or `problem` says why not.
    private func download(_ version: String) async -> Bool {
        do {
            _ = try await call("check", reports: true)
            // Skipped or turned off meanwhile, or a newer one found (the strip offers that one now): nothing more.
            guard offer == version, let looked = state else { return false }
            if looked.phase == "ready", looked.staged == version { return true }
            // Before the download is asked for: an answer that it ended asks, whichever call it comes with.
            askWhenReady = version
            if looked.phase != "downloading" {
                _ = try await call("prepare", version: version, reports: true)
            }
        } catch {
            // `call` said what went wrong; nothing is downloading for `Update…`.
            askWhenReady = nil
        }
        return false
    }

    public func skip() {
        guard let version = offer else { return }
        skipped = version
        defaults?.set(version, forKey: ReleaseOffer.skippedKey)
    }

    public func dontRemind() { autoCheck = false }

    public func askToInstall(_ version: String) {
        if confirm(version) { install(version) }
    }

    private func run(_ action: String, version: String? = nil) {
        busy = true
        problem = nil
        Task {
            _ = try? await call(action, version: version, reports: true)
            busy = false
        }
    }

    /// One call to the service; nil: its answer was not taken. A check, a download or an install (`action`) changes
    /// what the service has and waits on it (a check on GitHub): its answer is taken unless one of such a call sent
    /// after it was taken first. `GET` only reads what the service has: its answer is taken only while no such call is
    /// on its way and none sent after it was answered (review #3546: a slow `GET` back after a check put the older
    /// version back; #3554: a `GET` sent while a check waited on GitHub came back first, and the check's newer answer
    /// was dropped for it). A check's, download's or install's answer clears a problem a call sent before it left.
    /// `reports`: the call's refusal is the user's to see in `problem`, unless an answer of a later one is in already.
    private func call(_ action: String?, version: String? = nil, reports: Bool = false) async throws -> NodeReleaseUpdate? {
        sent += 1
        let number = sent
        if action != nil { acting += 1 }
        defer { if action != nil { acting -= 1 } }
        do {
            guard let client = client() else { throw DaemonError.unreachable("服务还没有启动") }
            let answer = try await client.nodeReleaseUpdate(action, version: version)
            if action == nil {
                guard number > taken, acting == 0 else { return nil }
            } else {
                guard number > takenAction else { return nil }
                takenAction = number
                if number > problemOf { problem = nil }
                if action == "check" { checkedAt = Date() }
            }
            taken = max(taken, number)
            state = answer
            settle()
            followIfDownloading()
            return answer
        } catch {
            if reports, number > takenAction {
                problem = (error as? DaemonError)?.reason ?? error.localizedDescription
                problemOf = number
            }
            throw error
        }
    }

    /// Every 0.5 s while the package is being downloaded and verified so progress bars update smoothly (#5406).
    private func followIfDownloading() {
        guard state?.phase == "downloading", following == nil else { return }
        following = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard await self?.followed() == true else { return }
            }
        }
    }

    /// True: still downloading.
    private func followed() async -> Bool {
        // A check, a download or an install on its way says it when it comes back.
        if acting == 0 { _ = try? await call(nil) }
        guard let now = state, now.phase != "downloading" else { return true }
        following = nil
        return false
    }

    /// The download `Update…` started has ended, said by whichever answer is taken first (the follow-up's, Settings',
    /// a look's): asked once, while it is still offered (not skipped, not turned off meanwhile) and the app is in
    /// front; else, or cancelled, the strip says it is ready and `Install…` asks (review #3558: Settings read `ready`
    /// first, `Install…` was cancelled, and the follow-up asked again).
    private func settle() {
        guard let asked = askWhenReady, let now = state, now.phase != "downloading" else { return }
        askWhenReady = nil
        if now.phase == "ready", now.staged == asked, offer == asked, inFront() { askToInstall(asked) }
    }

    #if DEBUG
    /// Stages a release state for previews and UI tests without touching a live daemon (`#5920`).
    public func stage(_ next: NodeReleaseUpdate?, checkedAt: Date? = nil) {
        client = { nil }
        state = next
        self.checkedAt = checkedAt
    }
    #endif
}
