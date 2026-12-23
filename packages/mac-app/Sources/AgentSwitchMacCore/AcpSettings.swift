import Foundation

/// Whether an agent's new sessions run over ACP (acp-build/brief.md, 2026-11-29, user #145): a switch per agent, off
/// at first; on, a terminal opened after it runs AgentSwitch's ACP driver instead of the agent's own screen. Those
/// already open stay as they are. An agent whose ACP adapter is not installed cannot be switched on until it is.
public struct AcpAgent: Decodable, Equatable, Sendable {
    public let on: Bool
    /// Its adapter is there: the switch may be turned on.
    public let ready: Bool
    /// What it lacks: "install" (its adapter), or nothing.
    public let needs: String?
    /// The adapter's version, once there is one.
    public let version: String?
    /// The install asked for is going on (a service that installs in the background says so; one that answers once
    /// it is done never does).
    public let installing: Bool?
    /// Why the last install failed, in the service's words.
    public let error: String?

    public init(on: Bool, ready: Bool, needs: String?, version: String?, installing: Bool? = nil, error: String? = nil) {
        self.on = on; self.ready = ready; self.needs = needs; self.version = version; self.installing = installing; self.error = error
    }

    public var needsInstall: Bool { !ready && needs == "install" }
}

public struct AcpSettings: Decodable, Equatable, Sendable {
    public let agents: [String: AcpAgent]
    public init(agents: [String: AcpAgent]) { self.agents = agents }

    /// The page's order: the agents the page shows, then any other the service has.
    public func ordered(_ known: [String]) -> [(id: String, agent: AcpAgent)] {
        let first = known.compactMap { id in agents[id].map { (id: id, agent: $0) } }
        let rest = agents.keys.filter { !known.contains($0) }.sorted().map { (id: $0, agent: agents[$0]!) }
        return first + rest
    }

    /// What is said when the switches cannot be had: a service from before them answers 404 — its own (`.notSupported`)
    /// or, on another node, its remote listener's `{"error":"not found"}`. Nil: say the error as it is.
    public static let tooOld = "AgentSwitch on this node is too old for this. Update it first"
    public static func problem(_ error: Error) -> String? {
        switch error as? DaemonError {
        case .notSupported: return tooOld
        case .http(status: 404, message: "not found"): return tooOld
        default: return nil
        }
    }
}

public extension DaemonClient {
    func acpSettings() async throws -> AcpSettings {
        try decode(AcpSettings.self, try await call("GET", "/settings/acp", timeout: 10))
    }

    func setAcp(agent: String, on: Bool) async throws -> AcpSettings {
        let body = try JSONSerialization.data(withJSONObject: ["agent": agent, "on": on])
        return try decode(AcpSettings.self, try await call("PUT", "/settings/acp", body: body, timeout: 10))
    }

    /// The agent's ACP adapter installed (downloaded: it may take a while).
    func installAcp(agent: String) async throws -> AcpSettings {
        let body = try JSONSerialization.data(withJSONObject: ["agent": agent])
        return try decode(AcpSettings.self, try await call("POST", "/settings/acp/install", body: body, timeout: 600))
    }
}
