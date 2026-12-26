import Foundation

/// Pure matching, merging, and tree-navigation helpers for Simple View sub-agents (`#5887`).
public enum SubagentResolver {
    /// Summary for the pinned bottom running-subagents strip.
    public struct RunningBanner: Equatable, Sendable {
        public let count: Int
        public let namesText: String
        public let firstId: String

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
                    activity: existing.activity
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
        return RunningBanner(count: running.count, namesText: shownNames, firstId: first.id)
    }
}
