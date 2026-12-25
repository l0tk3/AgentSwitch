import Foundation

/// Ports the app hands to its children. Defaults follow app-v0 §4; all are editable because a developer's own
/// daemon may already hold 4711/4712.
public struct PortSettings: Codable, Equatable, Sendable {
    public let local: Int      // AGENTSWITCH_PORT, loopback HTTP
    public let remote: Int     // AGENTSWITCH_REMOTE_PORT, TLS for paired devices
    public let opencode: Int   // AGENTSWITCH_OPENCODE_PORT, the daemon's resident router server

    public static let defaults = PortSettings(local: 4711, remote: 4713, opencode: 4712)
    public static let validRange = 1024...65535

    public init(local: Int, remote: Int, opencode: Int) {
        self.local = local
        self.remote = remote
        self.opencode = opencode
    }

    public func with(local: Int? = nil, remote: Int? = nil, opencode: Int? = nil) -> PortSettings {
        PortSettings(local: local ?? self.local, remote: remote ?? self.remote, opencode: opencode ?? self.opencode)
    }

    /// Named ports in display order.
    public var labelled: [(label: String, port: Int)] {
        [("本地接口", local), ("远程接口", remote), ("OpenCode 服务", opencode)]
    }

    /// Human-readable problems; empty means the set can be applied.
    public func problems() -> [String] {
        var out: [String] = []
        for (label, port) in labelled where !PortSettings.validRange.contains(port) {
            out.append("\(label)端口 \(port) 不在 1024–65535 之间")
        }
        let ports = labelled.map(\.port)
        if Set(ports).count != ports.count { out.append("三个端口必须互不相同") }
        return out
    }

    /// Reads from a key-value store, falling back to the defaults key by key (so `-localPort 4811` on the
    /// command line, which lands in the argument domain of UserDefaults, overrides just that one).
    public static func load(_ lookup: (String) -> Int?) -> PortSettings {
        PortSettings(local: lookup(Keys.local) ?? defaults.local,
                     remote: lookup(Keys.remote) ?? defaults.remote,
                     opencode: lookup(Keys.opencode) ?? defaults.opencode)
    }

    public var keyed: [String: Int] {
        [Keys.local: local, Keys.remote: remote, Keys.opencode: opencode]
    }

    public enum Keys {
        public static let local = "localPort"
        public static let remote = "remotePort"
        public static let opencode = "opencodePort"
    }
}

/// How the daemon runs. `executors` / `router` exist for smoke tests (`-executors echo -router echo`);
/// the shipped default is real executors with the daemon's own router choice.
public struct DaemonOptions: Equatable, Sendable {
    public let executors: String
    public let router: String?

    public static let standard = DaemonOptions(executors: "real", router: nil)

    public init(executors: String, router: String?) {
        self.executors = executors
        self.router = router
    }

    public static func load(_ lookup: (String) -> String?) -> DaemonOptions {
        let executors = lookup("executors").flatMap { ["real", "echo"].contains($0) ? $0 : nil } ?? standard.executors
        let router = lookup("router").flatMap { ["opencode", "echo"].contains($0) ? $0 : nil }
        return DaemonOptions(executors: executors, router: router)
    }
}

/// 通用 › 允许 iPhone 连接: the daemon's remote HTTPS listener (`AGENTSWITCH_REMOTE`) and the Bonjour advertisement,
/// on or off together. On by default; off, nothing on the network can reach or discover the daemon, and paired
/// devices stay paired for when it is turned back on.
public enum RemoteAccess {
    public static let key = "remoteAccess"
    public static let defaultValue = true

    public static func load(_ lookup: (String) -> Bool?) -> Bool {
        lookup(key) ?? defaultValue
    }
}

/// 通用 › Terminals › Keep Terminals Running: the daemon is started with `AGENTSWITCH_HOLD_TERMINALS=1`, so each
/// terminal's program runs on a holder of its own (pty-hold, docs/terminal-v0.md §10) and outlives a restart of the
/// service, an update of the app and a quit; the next daemon takes them up again. Off by default; a change applies the
/// next time the service starts (turning it on now would end the terminals open now).
public enum HoldTerminals {
    public static let key = "holdTerminals"
    public static let defaultValue = false
    public static let environmentKey = "AGENTSWITCH_HOLD_TERMINALS"

    public static func load(_ lookup: (String) -> Bool?) -> Bool {
        lookup(key) ?? defaultValue
    }

    /// The service holds its terminals but the switch is off now: they are ended before it stops, not left behind.
    public static func endsHeldAtStop(applied: Bool, chosen: Bool) -> Bool { applied && !chosen }

    /// Under the switch when Keep Terminals Running is off (#5512).
    public static let summaryNote = "Keeps terminals running across restarts, updates, and quits"
    /// Under the switch when Keep Terminals Running is turned on (#5471, #5496, #5546).
    public static let backgroundServiceNote = "Keeps terminals running across restarts, updates, and quits. Protected folders ask once when used, or pre-authorize below for remote access"
    /// Shown when one or more pre-authorized protected folders were denied (#5546).
    public static let deniedFoldersNote = "Denied folders can be re-enabled for AgentSwitch Keeper in Files & Folders…"

    /// Under the switch while what was chosen is not what the service runs with.
    public static func pendingNote(applied: Bool, chosen: Bool, running: Bool) -> String? {
        guard running, applied != chosen else { return nil }
        return chosen ? "Applies when the service next starts; terminals open now still end at the next restart, update or quit"
                      : "Turned off; terminals open now end at the next restart of the service, update or quit"
    }

    /// A new Local port with terminals held (review #4074, lead #4089): they keep calling the old one, so their tool
    /// calls and the rooms would stop reaching the service; Save & Restart asks first. `running`: the service's running
    /// terminals, nil when it could not be asked (then asked as if there were some). Same port, or nothing held: no.
    public static func portChangeAsks(applied: Bool, running: Int?, from: PortSettings, to: PortSettings) -> Bool {
        applied && from.local != to.local && (running ?? 1) > 0
    }

    public static let portAlertTitle = "End the Terminals Kept Running?"
    public static let portAlertEnd = "End Terminals and Restart"

    public static func portAlertText(running: Int?, from: Int, to: Int) -> String {
        let which = running.map { $0 == 1 ? "The terminal kept running is" : "The \($0) terminals kept running are" } ?? "Terminals kept running are"
        return "\(which) connected to the service on port \(from). Once it listens on port \(to), their tool calls and Channels would stop reaching it, so they are ended before the service restarts. Their sessions stay in the list and can be continued"
    }

    /// What the quit alert says the quit does to the terminals.
    public static func quitText(holding: Bool) -> String {
        holding ? "退出后服务停止，手机无法连接；终端里的 agent 继续运行，下次打开 AgentSwitch 时接回；只关闭窗口时，请点窗口左上角的关闭按钮"
                : "退出后服务停止：正在运行的终端和任务将中断，手机也无法连接。只关闭窗口时，请点窗口左上角的关闭按钮。"
    }
}
