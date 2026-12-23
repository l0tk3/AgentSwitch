import Foundation

// Restart on New Version (user #4059, lead #4085; docs/terminal-v0.md "agent 更新后重启到新版本"): an agent updated while
// its terminals run leaves them on the build they started with (`TerminalInfo.outdated`). The service is asked first
// what it would do; confirmed, those at rest are ended and go on with the same session on the build there is now, a
// busy one once it rests (`restartPending`, to be given up). The words are English, as on the phones (lead #4062).

/// What a restart would do, before it is confirmed.
public struct RestartPlan: Decodable, Equatable, Sendable {
    public struct Entry: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        /// Why it waits, or is left (the service's English words).
        public let reason: String?

        public init(_ id: String, _ name: String, _ reason: String? = nil) { self.id = id; self.name = name; self.reason = reason }
    }

    public let restarts: [Entry]
    public let waits: [Entry]
    public let skipped: [Entry]
    /// The service's own sentence for the question.
    public let confirm: String?

    public init(restarts: [Entry] = [], waits: [Entry] = [], skipped: [Entry] = [], confirm: String? = nil) {
        self.restarts = restarts; self.waits = waits; self.skipped = skipped; self.confirm = confirm
    }

    /// What the confirmed request names: those restarted now and those that wait.
    public var ids: [String] { (restarts + waits).map(\.id) }

    /// Only what was asked about (review #4112): a confirm restarts no more than the list counted.
    public func within(_ asked: [String]) -> RestartPlan {
        let ask = Set(asked)
        func kept(_ list: [Entry]) -> [Entry] { list.filter { ask.contains($0.id) } }
        return RestartPlan(restarts: kept(restarts), waits: kept(waits), skipped: kept(skipped), confirm: confirm)
    }
}

/// How one terminal's restart went: `terminal`, the new one its session goes on in; `pending`, once it rests; else
/// `error` says why not (the old one is kept).
public struct RestartResult: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let ok: Bool
    public let terminal: String?
    public let pending: Bool?
    public let error: String?

    public init(id: String, name: String, ok: Bool, terminal: String? = nil, pending: Bool? = nil, error: String? = nil) {
        self.id = id; self.name = name; self.ok = ok; self.terminal = terminal; self.pending = pending; self.error = error
    }

    public var failed: Bool { !ok && pending != true }
}

public enum RestartWords {
    public static let one = "Restart on New Version"
    public static let short = "Restart"
    public static let all = "Restart All on New Version"
    public static let outdated = "Old Version"
    public static let pending = "Restarts when idle"
    public static let restarting = "Restarting"
    public static let cancel = "Cancel Restart"

    /// What a running terminal's row says of it; nil: it runs the version installed now.
    public static func mark(_ terminal: TerminalInfo, restarting: Bool) -> String? {
        guard terminal.running else { return nil }
        if restarting { return self.restarting }
        return terminal.restartPending ? pending : terminal.outdated ? outdated : nil
    }

    /// The line over the list.
    public static func summary(_ count: Int) -> String {
        count == 1 ? "1 terminal runs an older version" : "\(count) terminals run an older version"
    }

    public static func allWord(_ count: Int) -> String { count == 1 ? one : all }

    /// The question: every terminal by name, none left out (the box scrolls, review #4112).
    public static func question(_ plan: RestartPlan) -> String {
        var lines: [String] = []
        if !plan.restarts.isEmpty { lines.append("Restarts now: " + named(plan.restarts)) }
        if !plan.waits.isEmpty { lines.append("Restarts when idle: " + named(plan.waits)) }
        if !plan.skipped.isEmpty { lines.append("Left as is: " + named(plan.skipped)) }
        lines.append(plan.confirm.flatMap { $0.isEmpty ? nil : $0.hasSuffix(".") ? $0 : $0 + "." }
            ?? "Each one goes on with the same conversation on the version installed now.")
        return lines.joined(separator: "\n")
    }

    /// Nothing to restart, and why.
    public static func nothing(_ plan: RestartPlan) -> String {
        plan.skipped.isEmpty ? "No terminal runs an older version." : "Not restarted: " + named(plan.skipped)
    }

    /// Those that did not restart, a line each; nil when every one did or waits.
    public static func failed(_ results: [RestartResult]) -> String? {
        let lines = results.filter(\.failed).map { "\($0.name): \($0.error ?? "Not restarted")" }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Why a call did not go through. Without an answer a confirmed restart may still be under way: that is said, not
    /// that it failed.
    public static func refused(_ error: Error, confirmed: Bool) -> String {
        switch error as? DaemonError {
        case .http(let status, let message) where (400..<500).contains(status): return message
        case .gone: return "This terminal is no longer there."
        case .notSupported: return "The service on this Mac or node is an older version. Update it first."
        default: return confirmed ? "No answer from the service. The restart may still be under way; the list shows what each terminal runs." : "No answer from the service. Nothing was restarted."
        }
    }

    private static func named(_ list: [RestartPlan.Entry]) -> String {
        list.map { e in e.reason.map { "\(e.name) (\($0))" } ?? e.name }.joined(separator: ", ")
    }
}

extension Array where Element == TerminalInfo {
    /// What `Restart All` is about: running on an older build and not waiting to be restarted already (review #4112).
    public var toRestart: [TerminalInfo] { filter { $0.running && $0.outdated && !$0.restartPending } }

    /// The terminal a session goes on in, now that `gone` is not in the list any more.
    public func successor(of gone: String, harness: String, session: String) -> TerminalInfo? {
        first { $0.id != gone && $0.running && !$0.forked && $0.harness == harness && ($0.agentSessionId ?? $0.resumedFrom) == session }
    }
}

extension TerminalPanes {
    /// Each pane with the session its terminal is on, as the list at hand has it; a terminal not listed is left as it
    /// is. Kept from the moment a pane shows a terminal (review #4457): one just picked may be restarted before the
    /// next list.
    public static func remembering(_ root: PaneNode, _ terminals: [TerminalInfo]) -> PaneNode {
        let listed = Set(terminals.map(\.id))
        return settle(root, terminals, keeping: Set(panes(of: root).compactMap(\.term)).subtracting(listed))
    }

    /// Panes whose terminal left the list while its session runs on in another one (restarted on the new version, here,
    /// by the service once it rested, or from a phone): old id → new id. By the session a pane remembers, not by the
    /// marks: the service takes `restartPending` off before it starts the new one (review #4435), and a page made anew
    /// (another node and back) never saw the old one. `keeping`: panes someone else is moving.
    public static func following(_ root: PaneNode, _ terminals: [TerminalInfo], keeping: Set<String> = []) -> [String: String] {
        let listed = Set(terminals.map(\.id))
        var moved: [String: String] = [:]
        for pane in panes(of: root) {
            guard let term = pane.term, let was = pane.was, !listed.contains(term), !keeping.contains(term),
                  let next = terminals.successor(of: term, harness: was.harness, session: was.session) else { continue }
            moved[term] = next.id
        }
        return moved
    }
}

extension DaemonClient {
    private struct RestartBody: Encodable { let ids: [String]; var confirmed: Bool? }

    /// What restarting `ids` would do; nothing is changed.
    public func restartPlan(_ ids: [String]) async throws -> RestartPlan {
        try decode(RestartPlan.self, try await call("POST", "/terminals/restart", body: JSONEncoder().encode(RestartBody(ids: ids)))).within(ids)
    }

    /// Restarts `ids` (a plan's), one after the other: answered when all are done, a busy one marked to wait.
    public func restartTerminals(_ ids: [String]) async throws -> [RestartResult] {
        struct Reply: Decodable { let results: [RestartResult] }
        let body = try JSONEncoder().encode(RestartBody(ids: ids, confirmed: true))
        return try decode(Reply.self, try await call("POST", "/terminals/restart", body: body, timeout: ContinueAsWords.timeout(count: ids.count))).results
    }

    /// The wait for its rest given up; 409 when it is being restarted already.
    public func cancelRestart(_ id: String) async throws {
        _ = try await call("POST", "/terminals/\(Self.segment(id))/restart/cancel")
    }
}
