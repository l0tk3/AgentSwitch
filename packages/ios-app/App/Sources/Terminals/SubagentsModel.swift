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
    @ObservationIgnored private var cursor: Int64 = 0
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
        items = []
        plan = []
        more = false
        cursor = 0
        loaded = false
        loadingEarlier = false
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
        guard let api, !subagentId.isEmpty, !sessionId.isEmpty, more, !loadingEarlier else { return }
        let gen = gate.generation
        let targetHarness = harness
        let targetSession = sessionId
        let targetSub = subagentId
        loadingEarlier = true
        defer { if gate.isCurrent(gen) { loadingEarlier = false } }
        do {
            let page = try await api.subagentRecord(harness: targetHarness, id: targetSession, subId: targetSub, limit: 80, before: cursor)
            guard gate.isCurrent(gen) else { return }
            let known = Set(items.map(\.id))
            items = page.items.filter { !known.contains($0.id) } + items
            cursor = page.cursor
            more = page.more
        } catch {
            if gate.isCurrent(gen) { self.error = error.localizedDescription }
        }
    }

    private func take(_ page: SubagentRecord) {
        subagent = page.subagent
        plan = page.plan
        defer { loaded = true }
        guard let first = page.items.first?.offset, let earliest = items.first?.offset, earliest < first,
              let last = items.last(where: { $0.offset != nil })?.offset, last >= first else {
            items = page.items
            cursor = page.cursor
            more = page.more
            return
        }
        items = items.filter { ($0.offset ?? .max) < first } + page.items
    }
}
