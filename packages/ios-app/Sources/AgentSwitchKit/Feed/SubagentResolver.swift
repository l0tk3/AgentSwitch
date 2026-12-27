import Foundation

/// Which subset of top-level sub-agents the Option A modal header exposes (`#5984`).
public enum SubagentScope: Hashable, Sendable {
    /// Opened from the bottom `N subagents running` strip (or live `NowLine` row):
    /// locks the initial running IDs so finishing sub-agents stay visible while reading,
    /// dynamically merges newly started running sub-agents, and never mixes in older history.
    case running(initialIds: [String])
    /// Opened from a timeline `.agent` step inside a `RecordItem`:
    /// shows only peers from the same `RecordItem` plus any sibling sharing a non-empty `batchId`.
    case turn(peerIds: [String])
    /// Full session list (e.g. from the explicit `⋯ › Subagents` overflow menu).
    case all
}

/// Pure matching, merging, and tree-navigation helpers for Simple View sub-agents (`#5887`, `#5984`).
public enum SubagentResolver {
    /// Summary for the pinned bottom running-subagents strip.
    public struct RunningBanner: Equatable, Sendable {
        public let count: Int
        public let namesText: String
        public let firstId: String
        /// Ordered IDs of every currently running sub-agent counted by `count` (`#5984`).
        public let ids: [String]

        public var title: String {
            count == 1 ? "1 subagent running" : "\(count) subagents running"
        }
    }

    /// Matches an `.agent` timeline step to its discovered `SubagentSummary`:
    /// 1) exact `step.subagentId` match when present;
    /// 2) fallback normalized name match (`step.note` or `step.text`) when unambiguous.
    public static func match(step: RecordStep, in subagents: [SubagentSummary]) -> SubagentSummary? {
        guard step.kind == .agent, !subagents.isEmpty else { return nil }
        if let id = step.subagentId, !id.isEmpty, let exact = subagents.first(where: { $0.id == id }) {
            return exact
        }
        let candidates = [step.note, step.text]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for raw in candidates {
            let needle = raw.lowercased()
            if let exact = subagents.first(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == needle }) {
                return exact
            }
        }
        // Unique prefix/contains match fallback for truncated step descriptions.
        for raw in candidates {
            let needle = raw.lowercased()
            let hits = subagents.filter {
                let name = $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !name.isEmpty && (name.contains(needle) || needle.contains(name))
            }
            if hits.count == 1 { return hits[0] }
        }
        return nil
    }

    /// Merges disk-discovered sub-agents with real-time SSE `TerminalSubagent` entries so newly spawned
    /// sub-agents appear immediately in the pinned bar and Option A sheet before disk flush.
    public static func merged(disk: [SubagentSummary], live: [TerminalSubagent], parentSessionId: String, nowMs: Int64 = 0) -> [SubagentSummary] {
        guard !live.isEmpty else { return disk }
        var byId: [String: SubagentSummary] = [:]
        var order: [String] = []
        for s in disk {
            byId[s.id] = s
            order.append(s.id)
        }
        for a in live {
            if let existing = byId[a.id] {
                let updatedSummary = !a.doing.isEmpty ? a.doing : existing.summary
                let updatedName = (!a.name.isEmpty && existing.name == existing.id) ? a.name : existing.name
                let updatedType = (!a.type.isEmpty && existing.type == "subagent") ? a.type : existing.type
                byId[a.id] = SubagentSummary(
                    id: existing.id,
                    parentId: existing.parentId,
                    name: updatedName,
                    type: updatedType,
                    status: .running,
                    startedAt: existing.startedAt,
                    updatedAt: max(existing.updatedAt, nowMs),
                    steps: existing.steps,
                    summary: updatedSummary,
                    model: existing.model,
                    activity: existing.activity,
                    batchId: existing.batchId
                )
            } else {
                let name = !a.name.isEmpty ? a.name : (!a.type.isEmpty ? a.type : a.id)
                let type = !a.type.isEmpty ? a.type : "subagent"
                byId[a.id] = SubagentSummary(
                    id: a.id,
                    parentId: parentSessionId,
                    name: name,
                    type: type,
                    status: .running,
                    startedAt: nowMs,
                    updatedAt: nowMs,
                    steps: nil,
                    summary: a.doing.isEmpty ? nil : a.doing,
                    model: nil,
                    activity: nil
                )
                order.append(a.id)
            }
        }
        return order.compactMap { byId[$0] }
    }

    /// Siblings sharing the same `parentId` as `selectedId` (used for the Option A top borderless tab strip).
    public static func siblings(of selectedId: String, in subagents: [SubagentSummary], rootSessionId: String) -> [SubagentSummary] {
        guard let selected = subagents.first(where: { $0.id == selectedId }) else {
            return subagents.filter { $0.parentId.isEmpty || $0.parentId == rootSessionId }
        }
        let parent = selected.parentId
        let group = subagents.filter { $0.parentId == parent }
        return group.isEmpty ? [selected] : group
    }

    /// Scoped sibling tabs for the Option A modal header (`#5984`):
    /// - Nested sub-agents (`parentId` is another sub-agent) always show direct children of that parent (with breadcrumbs).
    /// - Top-level sub-agents respect `scope`:
    ///   - `.running(initialIds)`: locked initial IDs (kept even after finishing) + any newly running sub-agents, never old history.
    ///   - `.turn(peerIds)`: same-`RecordItem` peers + siblings sharing a non-empty `batchId`, never old unrelated turns.
    ///   - `.all`: all top-level siblings.
    public static func scopedSiblings(of selectedId: String, scope: SubagentScope, in subagents: [SubagentSummary], rootSessionId: String) -> [SubagentSummary] {
        let byId = Dictionary(uniqueKeysWithValues: subagents.map { ($0.id, $0) })
        if let selected = byId[selectedId],
           !selected.parentId.isEmpty,
           selected.parentId != rootSessionId,
           byId[selected.parentId] != nil {
            let nested = subagents.filter { $0.parentId == selected.parentId }
            return nested.isEmpty ? [selected] : nested
        }

        switch scope {
        case .all:
            return siblings(of: selectedId, in: subagents, rootSessionId: rootSessionId)

        case .running(let initialIds):
            let locked = Set(initialIds)
            var matched = subagents.filter { candidate in
                if locked.contains(candidate.id) { return true }
                guard candidate.isRunning else { return false }
                return candidate.parentId.isEmpty || candidate.parentId == rootSessionId || byId[candidate.parentId] == nil
            }
            if let selected = byId[selectedId], !matched.contains(where: { $0.id == selected.id }) {
                matched.insert(selected, at: 0)
            }
            return matched

        case .turn(let peerIds):
            var allowed = Set(peerIds)
            allowed.insert(selectedId)
            var sharedBatches = Set<String>()
            for id in allowed {
                if let batch = byId[id]?.batchId, !batch.isEmpty { sharedBatches.insert(batch) }
            }
            let targetParent = byId[selectedId]?.parentId
            let matched = subagents.filter { candidate in
                if allowed.contains(candidate.id) { return true }
                guard let batch = candidate.batchId, !batch.isEmpty, sharedBatches.contains(batch) else { return false }
                if let targetParent { return candidate.parentId == targetParent }
                return candidate.parentId.isEmpty || candidate.parentId == rootSessionId
            }
            if !matched.isEmpty { return matched }
            return byId[selectedId].map { [$0] } ?? []
        }
    }

    /// Ancestor chain from the outermost sub-agent down to `selectedId` (count > 1 only for nested sub-agents).
    /// Guarded against malformed cycles.
    public static func breadcrumbs(for selectedId: String, in subagents: [SubagentSummary], rootSessionId: String) -> [SubagentSummary] {
        let byId = Dictionary(uniqueKeysWithValues: subagents.map { ($0.id, $0) })
        var chain: [SubagentSummary] = []
        var visited = Set<String>()
        var currentId = selectedId
        while chain.count < 12, !visited.contains(currentId), let node = byId[currentId] {
            visited.insert(currentId)
            chain.append(node)
            if node.parentId.isEmpty || node.parentId == rootSessionId { break }
            currentId = node.parentId
        }
        return chain.reversed()
    }

    /// Direct child sub-agents spawned by `parentId`.
    public static func children(of parentId: String, in subagents: [SubagentSummary]) -> [SubagentSummary] {
        subagents.filter { $0.parentId == parentId }
    }

    /// Concise banner model for currently running sub-agents (nil when none are running).
    public static func runningBanner(live: [TerminalSubagent], all: [SubagentSummary]) -> RunningBanner? {
        var running: [(id: String, name: String)] = []
        var seen = Set<String>()
        for s in all where s.isRunning {
            if seen.insert(s.id).inserted { running.append((s.id, s.name)) }
        }
        for a in live {
            if seen.insert(a.id).inserted {
                let name = !a.name.isEmpty ? a.name : (!a.type.isEmpty ? a.type : a.id)
                running.append((a.id, name))
            }
        }
        guard let first = running.first else { return nil }
        let shownNames: String
        if running.count <= 2 {
            shownNames = running.map(\.name).joined(separator: ", ")
        } else {
            shownNames = "\(running[0].name), \(running[1].name) +\(running.count - 2)"
        }
        return RunningBanner(count: running.count, namesText: shownNames, firstId: first.id, ids: running.map(\.id))
    }
}

/// Generation-based refresh gate for sub-agent list and transcript loaders (`#5887`, review `#5940`).
/// Switching targets advances `generation` so a new target's refresh is never blocked or swallowed by an
/// in-flight request from a previous target, while concurrent refreshes for the same target still coalesce.
public struct SubagentRefreshGate: Sendable {
    public private(set) var generation: UInt64 = 0
    private var inFlightGeneration: UInt64?
    private var needsAgain = false

    public init() {}

    /// Advances the active generation when switching to a new session or sub-agent target.
    @discardableResult
    public mutating func advance() -> UInt64 {
        generation &+= 1
        needsAgain = false
        return generation
    }

    /// Attempts to start a refresh for the current generation.
    /// Returns the claimed generation if caller should execute the fetch loop, or `nil` if an active
    /// fetch for the same generation is already running (scheduling one follow-up pass for that generation).
    public mutating func begin() -> UInt64? {
        let gen = generation
        if inFlightGeneration == gen {
            needsAgain = true
            return nil
        }
        inFlightGeneration = gen
        needsAgain = false
        return gen
    }

    /// True if `gen` is still the active generation (stale responses must be discarded when false).
    public func isCurrent(_ gen: UInt64) -> Bool {
        gen == generation
    }

    /// Checks whether the loop for `gen` should run one more pass (consumes `needsAgain` if still current).
    public mutating func takeAgain(for gen: UInt64) -> Bool {
        guard gen == generation, inFlightGeneration == gen, needsAgain else { return false }
        needsAgain = false
        return true
    }

    /// Releases ownership of `gen` if it is still the active in-flight generation.
    public mutating func end(_ gen: UInt64) {
        if inFlightGeneration == gen {
            inFlightGeneration = nil
            needsAgain = false
        }
    }
}
