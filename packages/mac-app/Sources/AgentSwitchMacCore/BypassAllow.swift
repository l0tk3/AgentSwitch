import Foundation
import Observation

/// `GET|PUT /settings/terminals` → `{bypassAllow}` (docs/terminal-v0.md, user #4572, #4673): what Claude Code still asks
/// about in Bypass is allowed for the user when the command is read whole, all it runs is known, and it shows no
/// deletion. A node's own, off until switched on.
public struct TerminalSettings: Codable, Equatable, Sendable {
    public var bypassAllow: Bool
    public init(bypassAllow: Bool) { self.bypassAllow = bypassAllow }
}

public enum BypassAllow {
    /// What is found, not what is so: a build it allows may delete (review #4687).
    public static let title = "Auto-Allow Commands With No Detected Deletion"
    /// As the service has it (docs/terminal-v0.md, `bypassAsk.ts`; lead #4690, #4697). Said whether it is on or off: the user
    /// reads it before switching it on.
    public static let says = "Claude Code still asks about some commands in Bypass. When this is on, AgentSwitch allows those that only run programs it recognizes and show no deletion. It looks at the command itself, nothing else. Scripts and programs it doesn't recognize still ask. Files can still be overwritten. Builds and tests can run project code that deletes files."
    public static let unread = "Couldn't read this setting: "
    /// Refused by the service.
    public static let unset = "Couldn't change this setting: "
    /// No clear answer: it may have been taken, or be taken yet.
    public static let unsure = "Couldn't confirm this change. Reopen Agents to check."
}

public extension DaemonClient {
    func terminalSettings() async throws -> TerminalSettings {
        try decode(TerminalSettings.self, try await call("GET", "/settings/terminals", timeout: 10))
    }

    func setTerminalSettings(_ to: TerminalSettings) async throws -> TerminalSettings {
        try decode(TerminalSettings.self, try await call("PUT", "/settings/terminals", body: try JSONEncoder().encode(to), timeout: 10))
    }
}

/// The switch of each node ("" this Mac) as Settings shows it, kept by the app past the page: a page made anew, its node
/// left and come back to, knows a change still on its way and reads after it (review #4687). What it shows is what the
/// service said last, never what was hoped for: after a change with no clear answer it is read again, and with no answer
/// to that either there is no switch to show.
@MainActor @Observable
public final class BypassAllowHolder {
    public struct State: Equatable, Sendable {
        /// nil: not read, or not known any more.
        public var on: Bool?
        /// The way it is being set, until answered: the switch waits.
        public var setting: Bool?
        /// The node's service is from before it (404): nothing is shown.
        public var unsupported = false
        public var problem: String?
        public init() {}
    }

    private var states: [String: State] = [:]
    @ObservationIgnored private var changing: [String: Task<Void, Never>] = [:]
    /// Counts what was asked of each node: an answer to one before the last is not taken.
    @ObservationIgnored private var asked: [String: Int] = [:]

    public init() {}

    public func state(_ node: String) -> State { states[node] ?? State() }

    /// Read from `node`, after any change on its way to it.
    public func load(_ node: String, _ client: DaemonClient) async {
        await changing[node]?.value
        guard !Task.isCancelled, changing[node] == nil else { return }
        let mine = next(node)
        do {
            let got = try await client.terminalSettings()
            guard asked[node] == mine else { return }
            var now = State()
            now.on = got.bypassAllow
            states[node] = now
        } catch {
            guard asked[node] == mine, !Task.isCancelled else { return }
            var now = State()
            now.unsupported = RoomSettingsHolder.predates(error)
            now.problem = now.unsupported ? nil : BypassAllow.unread + Self.why(error)
            states[node] = now
        }
    }

    /// Set on `node`: known to be on its way from the click on.
    @discardableResult
    public func set(_ want: Bool, on node: String, _ client: DaemonClient) -> Task<Void, Never>? {
        guard let now = states[node]?.on, now != want, changing[node] == nil else { return nil }
        _ = next(node)
        states[node]?.setting = want
        states[node]?.problem = nil
        let task = Task {
            var now = State()
            do { now.on = try await client.setTerminalSettings(.init(bypassAllow: want)).bypassAllow } catch {
                // It may have been taken all the same.
                now.on = try? await client.terminalSettings().bypassAllow
                if now.on == nil || (now.on != want && !Self.refused(error)) { now.problem = BypassAllow.unsure }
                else if now.on != want { now.problem = BypassAllow.unset + Self.why(error) }
            }
            states[node] = now
            changing[node] = nil
        }
        changing[node] = task
        return task
    }

    /// The design preview's.
    public func demo(_ on: Bool) { states[""] = { var s = State(); s.on = on; return s }() }

    private func next(_ node: String) -> Int { asked[node, default: 0] += 1; return asked[node]! }

    /// The service said no: nothing was changed.
    private static func refused(_ error: Error) -> Bool {
        switch error as? DaemonError {
        case .http(let status, _)?: (400..<500).contains(status)
        case .notSupported?, .gone?: true
        default: false
        }
    }

    private static func why(_ error: Error) -> String { (error as? DaemonError)?.reason ?? error.localizedDescription }
}
