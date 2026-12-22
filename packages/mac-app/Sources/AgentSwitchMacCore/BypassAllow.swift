import Foundation
import Observation

/// `GET|PUT /settings/terminals` → `{bypassAllow}` (docs/terminal-v0.md, user #4572, #4673): what Claude Code still asks
/// about in Bypass is allowed for the user when the command shows no deletion. A node's own, off until switched on.
public struct TerminalSettings: Codable, Equatable, Sendable {
    public var bypassAllow: Bool
    public init(bypassAllow: Bool) { self.bypassAllow = bypassAllow }
}

public enum BypassAllow {
    /// Not "safe": what is checked is whether it deletes, no more.
    public static let title = "Auto-Allow Commands That Don't Delete"
    /// Said whether it is on or off: the user reads it before switching it on.
    public static let says = "Claude Code still asks about some commands in Bypass. When this is on, those that show no deletion run without asking. Commands that may delete, or can't be read for certain, still ask. Overwritten files and what a script does inside aren't checked."
    public static let unread = "Couldn't read this setting: "
    public static let unset = "Couldn't change this setting: "
}

public extension DaemonClient {
    func terminalSettings() async throws -> TerminalSettings {
        try decode(TerminalSettings.self, try await call("GET", "/settings/terminals", timeout: 10))
    }

    func setTerminalSettings(_ to: TerminalSettings) async throws -> TerminalSettings {
        try decode(TerminalSettings.self, try await call("PUT", "/settings/terminals", body: try JSONEncoder().encode(to), timeout: 10))
    }
}

/// The switch as Settings shows it, of one node. What it shows is what the service said last, never what was hoped for:
/// after a change with no clear answer it is read again, and with no answer to that either there is no switch to show.
@MainActor @Observable
public final class BypassAllowHolder {
    /// nil: not read, or not known any more.
    public private(set) var on: Bool?
    /// The way it is being set, until answered: the switch waits.
    public private(set) var setting: Bool?
    /// The node's service is from before it (404): nothing is shown.
    public private(set) var unsupported = false
    public private(set) var problem: String?
    /// Counts what was asked: an answer to one before the last is not taken.
    @ObservationIgnored private var asked = 0

    public init() {}

    public func load(_ client: DaemonClient) async {
        guard setting == nil else { return }
        asked += 1
        let mine = asked
        do {
            let got = try await client.terminalSettings()
            guard asked == mine else { return }
            on = got.bypassAllow
            unsupported = false
            problem = nil
        } catch {
            guard asked == mine, !Task.isCancelled else { return }
            on = nil
            unsupported = RoomSettingsHolder.predates(error)
            problem = unsupported ? nil : BypassAllow.unread + Self.why(error)
        }
    }

    public func set(_ want: Bool, _ client: DaemonClient) async {
        guard let now = on, now != want, setting == nil else { return }
        asked += 1
        setting = want
        problem = nil
        do {
            on = try await client.setTerminalSettings(.init(bypassAllow: want)).bypassAllow
            setting = nil
        } catch {
            // It may have been taken all the same.
            on = try? await client.terminalSettings().bypassAllow
            setting = nil
            if on != want { problem = BypassAllow.unset + Self.why(error) }
        }
    }

    /// The design preview's.
    public func demo(_ on: Bool) { self.on = on }

    private static func why(_ error: Error) -> String { (error as? DaemonError)?.reason ?? error.localizedDescription }
}
