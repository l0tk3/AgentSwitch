import Foundation

/// `Continue As` for every terminal of one profile at once (user #3702/#3704; `POST /terminals/continue-as`): first
/// what would move and what is left as it is and why, then, once confirmed, each moved in turn, each saying how it went.
public struct ContinueAsPlan: Decodable, Equatable, Sendable {
    public struct Move: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
    }
    public struct Skip: Decodable, Equatable, Sendable {
        public let id: String
        public let name: String
        /// The service's short words: 正在干活, 在等你回答, 还没有会话, 后台会话的查看窗口, 正在启动.
        public let reason: String
    }
    public let moves: [Move]
    public let skipped: [Skip]
    /// The confirmation's words, the service's own.
    public let confirm: String

    public init(moves: [Move], skipped: [Skip], confirm: String) {
        self.moves = moves
        self.skipped = skipped
        self.confirm = confirm
    }
}

extension ContinueAsPlan.Move { public init(_ id: String, _ name: String) { self.id = id; self.name = name } }
extension ContinueAsPlan.Skip { public init(_ id: String, _ name: String, _ reason: String) { self.id = id; self.name = name; self.reason = reason } }

/// One terminal's outcome: the new terminal it goes on in, or why not (the old one is left).
public struct ContinueAsResult: Decodable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let ok: Bool
    public let terminal: String?
    public let error: String?

    public init(id: String, name: String, ok: Bool, terminal: String? = nil, error: String? = nil) {
        self.id = id
        self.name = name
        self.ok = ok
        self.terminal = terminal
        self.error = error
    }
}

public enum ContinueAsWords {
    /// Agents whose sessions can move across profiles via `Continue As` (`switchFrom` / `POST /terminals/continue-as`, `#8181`).
    public static let agents: Set<String> = ["claude-code", "codex", "agy", "grok"]

    /// How long the confirmed call may take: the service moves one at a time and waits up to 15 s for each new
    /// terminal to be ready, besides stopping the old one; a call cut short would leave the rest moving unseen.
    public static func timeout(count: Int) -> TimeInterval { 30 + 30 * TimeInterval(max(count, 1)) }

    /// `Continue 3 Terminals as work?`
    public static func title(count: Int, to: String) -> String {
        "Continue \(count) \(count == 1 ? "Terminal" : "Terminals") As \(to)?"
    }

    /// `2 moved, 1 not`: the line over the results; why one did not is on its own row (it may be gone, review #3731).
    public static func summary(_ results: [ContinueAsResult]) -> String {
        let moved = results.filter(\.ok).count, failed = results.count - moved
        if failed == 0 { return "\(moved) moved" }
        if moved == 0 { return "\(failed) not moved" }
        return "\(moved) moved, \(failed) not moved"
    }
}

extension DaemonClient {
    private struct ContinueAsBody: Encodable {
        let harness: String
        let from: String
        let to: String
        var confirmed: Bool?
        var ids: [String]?
    }

    /// What `Continue As` from `from` to `to` would move, and what it leaves and why; nothing is changed.
    public func continueAsPlan(harness: String, from: String, to: String) async throws -> ContinueAsPlan {
        let body = try JSONEncoder().encode(ContinueAsBody(harness: harness, from: from, to: to))
        return try decode(ContinueAsPlan.self, try await call("POST", "/terminals/continue-as", body: body))
    }

    /// The terminals `ids` (the plan's moves) go on under `to`, one after the other; answered once all are done.
    public func continueAs(harness: String, from: String, to: String, ids: [String]) async throws -> [ContinueAsResult] {
        struct Reply: Decodable { let results: [ContinueAsResult] }
        let body = try JSONEncoder().encode(ContinueAsBody(harness: harness, from: from, to: to, confirmed: true, ids: ids))
        return try decode(Reply.self, try await call("POST", "/terminals/continue-as", body: body, timeout: ContinueAsWords.timeout(count: ids.count))).results
    }
}
