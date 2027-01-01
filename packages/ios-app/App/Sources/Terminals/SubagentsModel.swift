import AgentSwitchKit
import Foundation
import Observation

/// Sheet presentation item for opening the Option A sub-agent viewer (`#5887`, `#5984`).
struct SubagentPresentation: Identifiable, Hashable {
    let subagentId: String
    let scope: SubagentScope
    var id: String { subagentId }

    init(id: String, scope: SubagentScope = .all) {
        self.subagentId = id
        self.scope = scope
    }
}

/// Discovered sub-agents for one parent session (`GET /sessions/:harness/:id/subagents`, `#5887`).
@MainActor
@Observable
final class SessionSubagentsModel {
    private(set) var subagents: [SubagentSummary] = []
    private(set) var loaded = false
    @ObservationIgnored private var harness = ""
    @ObservationIgnored private var sessionId: String?
    @ObservationIgnored private var gate = SubagentRefreshGate()

    func follow(harness: String, session: String?) {
        guard harness != self.harness || session != sessionId else { return }
        gate.advance()
        self.harness = harness
        sessionId = session
        subagents = []
        loaded = session == nil
    }

    func refresh(_ api: AgentSwitchAPI?) async {
        guard sessionId != nil else { return }
        guard let gen = gate.begin() else { return }
        defer { gate.end(gen) }
        repeat {
            guard gate.isCurrent(gen), let id = sessionId else { return }
            let targetHarness = harness
            guard let api else {
                #if DEBUG
                subagents = DemoData.sessionSubagents(harness: targetHarness, id: id)
                loaded = true
                #endif
                return
            }
            if !loaded, let kept = api.cached(["sessions", targetHarness, id, "subagents"], as: SubagentListEnvelope.self) {
                subagents = kept.value.subagents
            }
            do {
                let list = try await api.sessionSubagents(harness: targetHarness, id: id)
                guard gate.isCurrent(gen) else { return }
                subagents = list
                loaded = true
            } catch is CancellationError {
                return
            } catch {
                guard gate.isCurrent(gen) else { return }
                loaded = true
            }
        } while gate.takeAgain(for: gen)
    }
}

private struct SubagentListEnvelope: Decodable {
    let subagents: [SubagentSummary]
}

/// One sub-agent's transcript record inside the Option A Sheet (`GET /sessions/:harness/:id/subagents/:subId/record`).
@MainActor
@Observable
final class SubagentRecordModel {
    private(set) var subagent: SubagentSummary?
    private(set) var items: [RecordItem] = []
    private(set) var plan: [PlanEntry] = []
    private(set) var more = false
    private(set) var loaded = false
    private(set) var loadingEarlier = false
    /// True when the daemon answered 404 for the sub-agent record route (older Mac predating v1.6.0, `#5968`).
    private(set) var notFound = false
    var error: String?
    @ObservationIgnored private var pages = RecordPageState()
    @ObservationIgnored private var harness = ""
    @ObservationIgnored private var sessionId = ""
    @ObservationIgnored private var subagentId = ""
    @ObservationIgnored private var gate = SubagentRefreshGate()

    func follow(harness: String, session: String, subagentId: String, seed: SubagentSummary? = nil) {
        if harness == self.harness, session == sessionId, subagentId == self.subagentId {
            if let seed, subagent == nil { subagent = seed }
            return
        }
        gate.advance()
        self.harness = harness
        sessionId = session
        self.subagentId = subagentId
        subagent = seed
        pages.reset()
        items = []
        plan = []
        more = false
        loaded = false
        loadingEarlier = pages.loadingEarlier
        notFound = false
        error = nil
    }

    func refresh(_ api: AgentSwitchAPI?) async {
        guard !subagentId.isEmpty, !sessionId.isEmpty else { return }
        guard let gen = gate.begin() else { return }
        defer { gate.end(gen) }
        repeat {
            guard gate.isCurrent(gen) else { return }
            let targetHarness = harness
            let targetSession = sessionId
            let targetSub = subagentId
            guard !targetSub.isEmpty, !targetSession.isEmpty else { return }
            guard let api else {
                #if DEBUG
                if let demo = DemoData.subagentRecord(harness: targetHarness, id: targetSession, subId: targetSub) {
                    take(demo)
                    error = nil
                } else {
                    loaded = true
                }
                #endif
                return
            }
            if !loaded, let kept = api.cached(["sessions", targetHarness, targetSession, "subagents", targetSub, "record"], as: SubagentRecord.self) {
                take(kept.value)
            }
            do {
                let page = try await api.subagentRecord(harness: targetHarness, id: targetSession, subId: targetSub)
                guard gate.isCurrent(gen) else { return }
                take(page)
                notFound = false
                error = nil
            } catch APIError.http(status: 404, message: _) {
                guard gate.isCurrent(gen) else { return }
                notFound = true
                loaded = true
            } catch is CancellationError {
                return
            } catch {
                guard gate.isCurrent(gen) else { return }
                if !loaded { self.error = error.localizedDescription }
            }
        } while gate.takeAgain(for: gen)
    }

    func earlier(_ api: AgentSwitchAPI?) async {
        guard let api, !subagentId.isEmpty, !sessionId.isEmpty, let ticket = pages.beginEarlier() else { return }
        let gen = gate.generation
        let targetHarness = harness
        let targetSession = sessionId
        let targetSub = subagentId
        loadingEarlier = pages.loadingEarlier
        defer {
            if gate.isCurrent(gen) {
                pages.finishEarlier(ticket)
                loadingEarlier = pages.loadingEarlier
            }
        }
        do {
            let page = try await api.subagentRecord(harness: targetHarness, id: targetSession, subId: targetSub, limit: 80, before: ticket.before)
            guard gate.isCurrent(gen) else { return }
            if pages.applyEarlier(items: page.items, cursor: page.cursor, more: page.more, ticket: ticket) {
                items = pages.items
                more = pages.more
            }
        } catch is CancellationError {
            return
        } catch {
            if gate.isCurrent(gen), pages.shouldReportEarlierError(for: ticket) {
                self.error = error.localizedDescription
            }
        }
    }

    private func take(_ page: SubagentRecord) {
        subagent = page.subagent
        plan = page.plan
        defer { loaded = true }
        _ = pages.takeTail(items: page.items, cursor: page.cursor, more: page.more)
        items = pages.items
        more = pages.more
        loadingEarlier = pages.loadingEarlier
    }
}
