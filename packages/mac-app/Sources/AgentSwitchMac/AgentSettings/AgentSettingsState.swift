import AgentSwitchMacCore
import SwiftUI

/// What Settings › Agents shows and where in it one is: the node picked on its first page and followed inward, that
/// node's installs and profiles, and what went wrong with either. Kept by the window's navigation, so its header can
/// say where one is.
@MainActor @Observable
final class AgentSettingsState {
    private(set) var place: AgentPlace = .list
    /// The node whose agents these are; nil: this Mac.
    private(set) var node: String?

    /// Each agent's profiles as the service has them; the last check of each, by `agent.profile`.
    private(set) var profiles: [String: AgentProfiles] = [:]
    private(set) var health: [String: ProfileHealth] = [:]
    private(set) var checkingHealth: Set<String> = []
    /// Which asking a health answer is of, by profile: a late one is put over nothing newer.
    private var healthRuns: [String: Int] = [:]
    /// Why the profiles could not be read; what went wrong with an agent's last change.
    private(set) var profilesProblem: String?
    private(set) var changeProblem: [String: String] = [:]
    /// Another node's board, as its app last handed it over (agents-v0 §12); nil until read, and on this Mac.
    private(set) var remote: AgentsBoard?
    private(set) var boardProblem: String?
    /// Counts what changes the profiles here: a list asked for before a change is not put over it.
    @ObservationIgnored private var changes = 0
    /// Notifies `AppModel` when profiles on `node` (`nil`: this Mac) change so Terminals/Rooms refresh immediately (`#5881`).
    @ObservationIgnored var onProfilesChanged: ((String?) -> Void)?

    // MARK: where one is

    func go(_ to: AgentPlace) {
        changeProblem = [:]
        place = to
    }

    func back() { if let parent = place.parent { go(parent) } }

    func pick(_ next: String?) {
        guard next != node else { return }
        node = next
        changes += 1
        profiles = [:]
        health = [:]
        checkingHealth = []
        profilesProblem = nil
        remote = nil
        boardProblem = nil
        go(place.onAnotherNode)
    }

    /// The header's words: the page this is, and the one its back button goes to.
    var title: String {
        switch place {
        case .list: "Agents & Profiles"
        case .agent(let id): ProfileAgent.named(id).title
        case .profile(let agent, let id): profile(agent, id)?.name ?? "Profile"
        case .addons: "Add-Ons"
        }
    }
    var backTitle: String? {
        switch place {
        case .list: nil
        case .agent: "Agents & Profiles"
        case .profile(let agent, _), .addons(let agent): ProfileAgent.named(agent).title
        }
    }

    func profile(_ agent: String, _ id: String) -> AgentProfile? { profiles[agent]?.profiles.first { $0.id == id } }

    // MARK: the installs

    private static let empty = AgentsBoard(home: "", store: "", storeExists: false, agents: [], releases: nil, checking: false, use: [:], applied: [:],
                                           running: false, jobs: [:], pathNotes: [], uninstallPaths: [:])

    func board(_ model: AppModel) -> AgentsBoard { node == nil ? model.agentsBoard : remote ?? Self.empty }

    /// One of the page's buttons: done here, or asked of the node's own app.
    func act(_ action: AgentsAction, _ model: AppModel) {
        guard let node else { model.performAgents(action); return }
        let client = model.client(on: node)
        Task {
            do { try await client.sendAgents(action); if self.node == node { boardProblem = nil } }
            catch { if self.node == node { boardProblem = Self.why(error) } }
        }
    }

    /// The node's board, read again every moment while the page shows it.
    func follow(_ model: AppModel) async {
        guard let node else { return }
        let client = model.client(on: node)
        while !Task.isCancelled, self.node == node {
            do {
                let answer = try await client.agentsBoard()
                guard self.node == node else { return }
                remote = answer.board
                boardProblem = answer.fresh ? nil : "AgentSwitch is not running on this node. This is what it last reported"
            } catch {
                guard self.node == node, !Task.isCancelled else { return }
                boardProblem = Self.why(error)
            }
            let active = remote?.jobs.isEmpty == false || remote?.extraJobs?.isEmpty == false || remote?.extraChecking?.isEmpty == false
            try? await Task.sleep(for: .seconds(active ? 1 : 3))
        }
    }

    // MARK: the profiles, by the client of the node shown

    func loadProfiles(_ client: DaemonClient) async {
        let node = node, before = changes
        do {
            let got = try await client.profiles()
            guard self.node == node, changes == before else { return }
            show(got)
            profilesProblem = nil
        } catch {
            guard self.node == node, changes == before, !Task.isCancelled else { return }
            profilesProblem = "Couldn't read the profiles: \(Self.why(error))"
        }
        if let got = try? await client.profileHealthStates(), self.node == node {
            // One being checked now has its own answer coming.
            health = got.merging(health.filter { checkingHealth.contains($0.key) }) { _, kept in kept }
        }
    }

    /// The profiles as a change left them.
    func take(_ agents: [String: AgentProfiles]) {
        changes += 1
        show(agents)
        onProfilesChanged?(node)
    }

    private func show(_ agents: [String: AgentProfiles]) {
        if profiles != agents { profiles = agents }
        // The profile being looked at is gone, deleted here or elsewhere: back to its agent.
        if case .profile(let agent, let id) = place, let list = agents[agent], !list.profiles.contains(where: { $0.id == id }) { go(.agent(agent)) }
    }

    /// One change to an agent's profiles, and what the service has afterwards (or why it did not take it).
    @discardableResult
    func change(_ agent: String, _ client: DaemonClient, _ call: @escaping (DaemonClient) async throws -> [String: AgentProfiles]) -> Task<Void, Never> {
        let node = node
        return Task {
            do {
                let got = try await call(client)
                guard self.node == node else { return }
                take(got)
                changeProblem[agent] = nil
            } catch { if self.node == node { changeProblem[agent] = Self.why(error) } }
        }
    }

    static func healthKey(_ agent: String, _ id: String) -> String { "\(agent).\(id)" }

    /// The profile pays another way now: what was found out before, or is being asked, is not about it.
    func forgetHealth(_ agent: String, _ id: String) {
        let key = Self.healthKey(agent, id)
        health[key] = nil
        checkingHealth.remove(key)
        healthRuns[key, default: 0] += 1
    }

    func checkHealth(_ agent: String, _ id: String, _ client: DaemonClient) {
        let node = node, key = Self.healthKey(agent, id)
        guard checkingHealth.insert(key).inserted else { return }
        let run = healthRuns[key, default: 0] + 1
        healthRuns[key] = run
        Task {
            do {
                let got = try await client.checkProfileHealth(agent: agent, id: id)
                guard self.node == node, healthRuns[key] == run else { return }
                health[key] = got
                changeProblem[agent] = nil
            } catch { if self.node == node, healthRuns[key] == run { changeProblem[agent] = Self.why(error) } }
            if self.node == node, healthRuns[key] == run { checkingHealth.remove(key) }
        }
    }

    static func why(_ error: Error) -> String {
        (error as? DaemonError)?.reason ?? (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    #if DEBUG
    /// The design preview's: health as if checked.
    func showDemo(health: [String: ProfileHealth]) { self.health = health }
    #endif
}
