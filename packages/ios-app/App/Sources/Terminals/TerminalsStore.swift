import AgentSwitchKit
import Foundation
import Observation
import SwiftUI

/// The terminals tab's data (docs/terminal-v0.md §1): the Mac's terminals, the agents it can start and their models,
/// the Mac's other coding sessions (moved here from settings), and the Mac's terminal colours. The list is read again
/// from every tab (AppModel.refreshTerminals: the badge, the cue, the Live Activity), the sessions while the tab is on
/// screen; the page of one terminal follows its own stream.
@MainActor
@Observable
final class TerminalsStore {
    private(set) var list: TerminalList?
    private(set) var profiles: [String: ProfileChoices] = [:]
    private(set) var sessions: [SessionSummary] = []
    /// The folders' git, after their names in the tree.
    private(set) var git: [String: GitSummary] = [:]
    private(set) var style: TerminalStyle?
    /// The last read failed (kept list shown); cleared by the next good one.
    var error: String?
    /// The list shown is the one kept from an earlier run (ResponseCache), from then; nil once a read came.
    private(set) var keptAt: Date?
    /// Bumped by `reset` (another Mac): a read that started before it is dropped.
    @ObservationIgnored private var generation = 0

    var terminals: [TerminalInfo] { list?.terminals ?? [] }
    /// Terminals being restarted on their agent's new build now (Restart on New Version): their rows say so until the
    /// Mac has answered.
    var restarting: Set<String> = []
    /// Those that run an older build of their agent and can be asked to restart (not waiting to already).
    var outdated: [TerminalInfo] { terminals.filter { $0.isRunning && $0.outdated && !$0.restartPending } }
    var folders: [TerminalTree.Folder] { TerminalTree.build(terminals: terminals, sessions: sessions, git: git) }
    /// Terminals waiting for an answer: the tab's badge.
    var waiting: Int { terminals.filter(\.waitsForYou).count }

    /// Folders used before, newest first, for the new-terminal sheet.
    var recentFolders: [String] {
        var seen = Set<String>()
        let byTime = terminals.map { ($0.cwd, $0.lastOutputAt) } + sessions.map { ($0.cwd, $0.updatedAt) }
        return byTime.sorted { $0.1 > $1.1 }.map(\.0).filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(8).map { $0 }
    }

    func refreshList(_ api: AgentSwitchAPI?) async {
        guard let api else { return }
        let asked = generation
        if list == nil, let kept = api.cached(["terminals"], as: TerminalList.self) {
            list = kept.value
            keptAt = kept.at
            if sessions.isEmpty, let old = api.cachedSessions() { sessions = old }
        }
        do {
            let fresh = try await api.terminals()
            guard asked == generation else { return }
            list = fresh
            keptAt = nil
            error = nil
        } catch {
            if asked == generation { self.error = error.localizedDescription }
        }
        if style == nil, let fresh = try? await api.terminalStyle(), asked == generation { style = fresh }
    }

    /// More sessions than any Mac lists (each agent's newest 400 records): every one, so each folder shows whole
    /// (2026-10-03, user: 有的目录下面的session显示不完全); an older Mac stops at its own maximum, 500.
    static let everySession = 100_000

    /// The Mac's other sessions; a failed read keeps the last ones.
    func refreshSessions(_ api: AgentSwitchAPI?) async {
        guard let api else { return }
        let asked = generation
        if let fresh = try? await api.sessions(limit: Self.everySession), asked == generation { sessions = fresh }
        // Another Mac meanwhile: its profiles are its own reading's (review #4278).
        guard asked == generation else { return }
        await refreshProfiles(api)
    }

    /// Each agent's profiles (docs/profiles-v0.md §3.3): what the new-terminal sheet and `Resume As` choose between.
    /// A failed read keeps the last.
    func refreshProfiles(_ api: AgentSwitchAPI?) async {
        guard let api else { return }
        let asked = generation
        if let fresh = try? await api.profiles(), asked == generation, fresh != profiles { profiles = fresh }
    }

    /// The folders' git; a failed read keeps the last.
    func refreshGit(_ api: AgentSwitchAPI?) async {
        guard let api else { return }
        let asked = generation
        if let fresh = try? await api.folderGit(), asked == generation, fresh != git { git = fresh }
    }

    /// Another Mac (or none): nothing of this one's stays.
    func reset() {
        generation += 1
        list = nil
        keptAt = nil
        sessions = []
        git = [:]
        style = nil
        error = nil
        restarting = []
    }

    /// A terminal just started or resumed: listed at once, before the next read.
    func add(_ terminal: TerminalInfo) {
        guard let list, !list.terminals.contains(where: { $0.id == terminal.id }) else { return }
        self.list = TerminalList(terminals: [terminal] + list.terminals, agents: list.agents, models: list.models, defaults: list.defaults)
    }

    func remove(_ id: String) {
        guard let list else { return }
        self.list = TerminalList(terminals: list.terminals.filter { $0.id != id }, agents: list.agents, models: list.models, defaults: list.defaults)
    }

    #if DEBUG
    func setDemo(_ list: TerminalList, sessions: [SessionSummary], git: [String: GitSummary] = [:], profiles: [String: ProfileChoices] = [:]) {
        self.list = list
        self.sessions = sessions
        self.git = git
        self.profiles = profiles
    }
    #endif
}

// `MacPath.tilde` (`~/x` for a path under a home on the Mac) is in AgentSwitchKit with the rest of `MacPath`.
