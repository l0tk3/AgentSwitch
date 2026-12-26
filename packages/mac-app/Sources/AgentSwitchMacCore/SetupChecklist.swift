import Foundation

/// What one checklist row asks the user to do; the app performs it.
public enum SetupAction: Equatable, Sendable {
    case login(Harness)
    /// 设置 › Agents, the vendor's own install started there (docs/agents-v0.md §8).
    case installAgent(Harness)
    /// 设置 › Agents, to see what is newer.
    case showAgents
    case pair
    case openTailscale
    case installTailscale
    case chooseWorkDir

    /// Verb first, in title case (docs/ui-v0.md §4, §7.2.7) where the product name allows.
    public var title: String {
        switch self {
        case .login: return "Sign In"
        case .installAgent: return "Install"
        case .showAgents: return "Show"
        case .pair: return "Pair"
        case .openTailscale: return "Open Tailscale"
        case .installTailscale: return "Get Tailscale"
        case .chooseWorkDir: return "Choose…"
        }
    }
}

/// Live progress of a harness's vendor install in `SetupChecklist` (`#5855`).
public struct SetupInstallProgress: Equatable, Sendable {
    public let harness: Harness
    public let status: String
    public let fraction: Double?
    public let cancellable: Bool

    public init(harness: Harness, status: String, fraction: Double? = nil, cancellable: Bool = false) {
        self.harness = harness
        self.status = status
        self.fraction = fraction
        self.cancellable = cancellable
    }

    public init(harness: Harness, job: AgentJob) {
        self.harness = harness
        self.status = AgentText.status(phase: job.phase, detail: job.detail, fraction: job.fraction)
        self.fraction = AgentText.effectiveFraction(phase: job.phase, fraction: job.fraction)
        self.cancellable = job.cancellable
    }
}

/// One row of 环境 › 设置清单 (docs/control-v0.md §6).
public struct SetupItem: Equatable, Sendable, Identifiable {
    /// `working`: something the user started is under way (an install); not counted as unmet.
    /// `failed`: an install failed; counted as unmet and surfaces explicit error + Show Log / Retry (`#5855`).
    public enum State: Equatable, Sendable { case done, todo, checking, working, failed }

    public let id: String
    public let title: String
    public let state: State
    /// One or two words: OK, Installed, Failed, Downloading 42 / 120 MB, 1 Paired, ~/AgentSwitch.
    public let status: String
    /// A second line when the row needs one: the folder's problem, what a missing piece costs.
    public let detail: String?
    /// Explicit error message when `state == .failed` (rendered in `Color.failed` via `SaidText`, never faint grey).
    public let error: String?
    /// Live install progress when `state == .working` (powers full-width `AgentProgressBar` + `Cancel`).
    public let progress: SetupInstallProgress?
    /// The harness whose install failed, for opening its log file (`Show Log`) and retrying.
    public let failedHarness: Harness?
    public let action: SetupAction?

    public init(id: String, title: String, state: State, status: String, detail: String? = nil,
                error: String? = nil, progress: SetupInstallProgress? = nil, failedHarness: Harness? = nil,
                action: SetupAction? = nil) {
        self.id = id
        self.title = title
        self.state = state
        self.status = status
        self.detail = detail
        self.error = error
        self.progress = progress
        self.failedHarness = failedHarness
        self.action = action
    }
}

/// Everything the checklist is computed from; nil and `.unknown` mean “not known yet”, never “missing”.
public struct SetupFacts: Sendable {
    public let harnesses: [HarnessReport]
    public let devices: [Device]?
    public let tailscale: TailscaleStatus?
    /// Tailnet addresses the daemon reports on every poll: newer than the last `tailscale status`.
    public let tailnet: [String]
    public let workDir: WorkDirFact
    public let home: String
    /// Active or failed `.stable` install jobs per harness, carrying live phase/fraction/cancellable/error (`#5855`).
    public let installJobs: [Harness: AgentJob]
    /// Fallback flags for callers/tests without a full `AgentJob`.
    public let installing: Set<Harness>
    public let installFailed: [Harness: String]
    /// How many installs have something newer to move to (agents-v0 §4).
    public let agentUpdates: Int

    public init(harnesses: [HarnessReport], devices: [Device]?, tailscale: TailscaleStatus?, tailnet: [String] = [],
                workDir: WorkDirFact, home: String, installJobs: [Harness: AgentJob] = [:],
                installing: Set<Harness> = [], installFailed: [Harness: String] = [:],
                agentUpdates: Int = 0) {
        self.installJobs = installJobs
        self.installing = installing
        self.installFailed = installFailed
        self.agentUpdates = agentUpdates
        self.harnesses = harnesses
        self.devices = devices
        self.tailscale = tailscale
        self.tailnet = tailnet
        self.workDir = workDir
        self.home = home
    }
}

/// The setup checklist from real state: each harness installed and logged in, a paired phone, Tailscale connected, the default work dir usable. 「文件和文件夹」 is left out: macOS offers no way to read that grant without asking
/// for it, and a check must never raise a prompt.
public enum SetupChecklist {
    public static func items(_ facts: SetupFacts) -> [SetupItem] {
        harnessItems(facts.harnesses, installJobs: facts.installJobs, installing: facts.installing, failed: facts.installFailed)
            + [agentUpdates(facts.agentUpdates)].compactMap { $0 }
            + [phone(facts.devices), tailscale(facts.tailscale, tailnet: facts.tailnet)]
            + [workDir(facts.workDir, home: facts.home)].compactMap { $0 }
    }

    public static func unmet(_ items: [SetupItem]) -> Int {
        items.filter { $0.state == .todo || $0.state == .failed }.count
    }

    /// Something newer for an install: said, never counted as unmet — updating is the user's to choose.
    static func agentUpdates(_ count: Int) -> SetupItem? {
        guard count > 0 else { return nil }
        return SetupItem(id: "agent-updates", title: "Agents", state: .done, status: count == 1 ? "1 Update" : "\(count) Updates", action: .showAgents)
    }

    /// The three harnesses, in the fixed order, checking until detection has run. One that is missing is installed
    /// in place via the vendor's own installer; while that runs the row streams live stage/progress and `Cancel`, and
    /// if it fails the row turns red with the full error, `Show Log`, and `Retry` (`#5855`).
    public static func harnessItems(_ reports: [HarnessReport], installJobs: [Harness: AgentJob] = [:],
                                    installing: Set<Harness> = [], failed: [Harness: String] = [:]) -> [SetupItem] {
        Harness.allCases.map { harness in
            guard let report = reports.first(where: { $0.harness == harness }) else {
                return SetupItem(id: harness.rawValue, title: harness.title, state: .checking, status: "Checking")
            }
            let status = StatusText.harness(report.state).text
            switch report.state {
            case .ready:
                return SetupItem(id: harness.rawValue, title: harness.title, state: .done, status: status)
            case .notLoggedIn:
                // Default being signed out is normal (users may use API keys or another profile) and is not a setup blocker (#5201).
                return SetupItem(id: harness.rawValue, title: harness.title, state: .done, status: "Installed")
            case .missing:
                if let job = installJobs[harness] {
                    if let error = job.error {
                        return SetupItem(id: harness.rawValue, title: harness.title, state: .failed, status: "Failed",
                                         error: error, failedHarness: harness, action: .installAgent(harness))
                    }
                    let progress = SetupInstallProgress(harness: harness, job: job)
                    return SetupItem(id: harness.rawValue, title: harness.title, state: .working, status: progress.status,
                                     progress: progress)
                }
                if installing.contains(harness) {
                    let progress = SetupInstallProgress(harness: harness, status: "Installing", fraction: nil, cancellable: false)
                    return SetupItem(id: harness.rawValue, title: harness.title, state: .working, status: progress.status,
                                     progress: progress)
                }
                if let error = failed[harness] {
                    return SetupItem(id: harness.rawValue, title: harness.title, state: .failed, status: "Failed",
                                     error: error, failedHarness: harness, action: .installAgent(harness))
                }
                return SetupItem(id: harness.rawValue, title: harness.title, state: .todo, status: status,
                                 action: .installAgent(harness))
            }
        }
    }

    static func phone(_ devices: [Device]?) -> SetupItem {
        guard let devices else { return SetupItem(id: "phone", title: "iPhone", state: .checking, status: "Loading") }
        let active = devices.filter { !$0.isRevoked }.count
        return active > 0
            ? SetupItem(id: "phone", title: "iPhone", state: .done, status: "\(active) Paired")
            : SetupItem(id: "phone", title: "iPhone", state: .todo, status: "Not Paired", action: .pair)
    }

    static func tailscale(_ status: TailscaleStatus?, tailnet: [String]) -> SetupItem {
        if !tailnet.isEmpty { return SetupItem(id: "tailscale", title: "Tailscale", state: .done, status: "Connected") }
        switch status?.state {
        case .none:
            return SetupItem(id: "tailscale", title: "Tailscale", state: .checking, status: "Checking")
        case .running:
            return SetupItem(id: "tailscale", title: "Tailscale", state: .done, status: "Connected")
        case .stopped:
            return SetupItem(id: "tailscale", title: "Tailscale", state: .todo, status: "Disconnected",
                             detail: "Open and sign in to Tailscale so iPhone can connect outside your LAN", action: .openTailscale)
        case .notInstalled:
            return SetupItem(id: "tailscale", title: "Tailscale", state: .todo, status: "Not Installed",
                             detail: "iPhone can only connect on the same local network", action: .installTailscale)
        }
    }

    /// The app bundle a Tailscale CLI lives in (`/Applications/Tailscale.app/Contents/MacOS/Tailscale`), for 打开 Tailscale.
    public static func tailscaleApp(binary: String?) -> String? {
        guard let binary, let range = binary.range(of: ".app/", options: .backwards) else { return nil }
        return String(binary[..<range.lowerBound]) + ".app"
    }

    static func workDir(_ fact: WorkDirFact, home: String) -> SetupItem? {
        let title = "Work Folder"
        switch fact {
        case .unsupported:
            return nil
        case .unknown:
            return SetupItem(id: "workdir", title: title, state: .checking, status: "Loading")
        case .known(let s):
            let path = DisplayPath.short(s.path, home: home)
            guard let problem = s.problem else { return SetupItem(id: "workdir", title: title, state: .done, status: path) }
            return SetupItem(id: "workdir", title: title, state: .todo, status: "Unavailable", detail: "\(path)：\(problem)",
                             action: .chooseWorkDir)
        }
    }
}
