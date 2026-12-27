import Foundation

// Unified subagent summaries, record responses, tree helpers, and DaemonClient API (`#5887`).
// Matches daemon-5887 (`GET /sessions/:harness/:id/subagents`, `/subagents/:subId/record`,
// `/subagents/:subId/steps/:item/:n`, `/subagents/:subId/changes`).

/// Lifecycle state of a subagent as reported by the daemon.
public enum SubagentStatus: String, Decodable, Sendable, Hashable {
    case running
    case done
    case error
}

/// Summary of one subagent spawned under a session (or nested under another subagent via `parentId`).
public struct SubagentSummary: Decodable, Sendable, Hashable, Identifiable {
    public let id: String
    public let parentId: String
    public let name: String
    public let type: String
    public let status: SubagentStatus
    public let startedAt: Int64
    public let updatedAt: Int64
    public let steps: Int?
    public let summary: String?
    public let model: String?
    public let activity: TerminalActivity?
    /// Parallel invocation batch id assigned by the daemon (`#5984`); `nil` on older daemons or standalone runs.
    public let batchId: String?

    public init(
        id: String,
        parentId: String = "",
        name: String,
        type: String = "",
        status: SubagentStatus = .done,
        startedAt: Int64 = 0,
        updatedAt: Int64 = 0,
        steps: Int? = nil,
        summary: String? = nil,
        model: String? = nil,
        activity: TerminalActivity? = nil,
        batchId: String? = nil
    ) {
        self.id = id
        self.parentId = parentId
        self.name = name
        self.type = type
        self.status = status
        self.startedAt = startedAt
        self.updatedAt = updatedAt
        self.steps = steps
        self.summary = summary.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.model = model.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.activity = activity
        self.batchId = batchId.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case id, parentId, name, type, status, startedAt, updatedAt, steps, summary, model, activity, batchId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        parentId = (try? c.decodeIfPresent(String.self, forKey: .parentId)) ?? ""
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? ""
        let decodedName = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        name = decodedName.isEmpty ? type : decodedName
        let rawStatus = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "done"
        status = SubagentStatus(rawValue: rawStatus) ?? .done
        startedAt = Self.decodeTimestamp(c, forKey: .startedAt)
        updatedAt = Self.decodeTimestamp(c, forKey: .updatedAt)
        steps = try? c.decodeIfPresent(Int.self, forKey: .steps)
        summary = (try? c.decodeIfPresent(String.self, forKey: .summary))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        model = (try? c.decodeIfPresent(String.self, forKey: .model))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        activity = try? c.decodeIfPresent(TerminalActivity.self, forKey: .activity)
        batchId = (try? c.decodeIfPresent(String.self, forKey: .batchId))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }

    private static func decodeTimestamp(_ c: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys) -> Int64 {
        if let v = try? c.decodeIfPresent(Int64.self, forKey: key) { return v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: key) { return Int64(v.rounded()) }
        return 0
    }

    /// Primary human-readable label for tab strips and inline rows.
    public var displayName: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let t = type.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        return "Subagent"
    }

    /// Secondary role label when distinct from `displayName`.
    public var roleLabel: String? {
        let t = type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.caseInsensitiveCompare(displayName) != .orderedSame else { return nil }
        return t
    }

    /// Best one-line status/activity preview shown under the subagent title.
    public var previewLine: String? {
        if status == .running, let act = activity {
            let tool = RecordDisplay.toolWord(act.tool)
            let words = act.words.trimmingCharacters(in: .whitespacesAndNewlines)
            if !words.isEmpty {
                return tool.isEmpty || act.tool.isEmpty ? words : "\(tool) \(words)"
            }
            return tool.isEmpty ? nil : tool
        }
        return summary
    }

    /// Elapsed runtime in whole seconds (`nil` when no start timestamp is available).
    public func durationSeconds(nowMs: Int64) -> Int? {
        guard startedAt > 0 else { return nil }
        let endMs = status == .running ? max(nowMs, updatedAt) : max(updatedAt, startedAt)
        let secs = Int((endMs - startedAt) / 1000)
        return max(0, secs)
    }
}

/// `GET /sessions/:harness/:id/subagents/:subId/record?limit=&before=`
/// Flat JSON shape sharing `SessionRecord`'s transcript fields alongside `subagent`.
public struct SubagentRecordResponse: Decodable, Sendable, Hashable {
    public let subagent: SubagentSummary
    public let items: [RecordItem]
    public let more: Bool
    public let cursor: Int64
    public let rev: String
    public let plan: [PlanEntry]
    public let usage: RecordUsage?
    public let mode: String?

    public init(
        subagent: SubagentSummary,
        items: [RecordItem],
        more: Bool = false,
        cursor: Int64 = 0,
        rev: String = "",
        plan: [PlanEntry] = [],
        usage: RecordUsage? = nil,
        mode: String? = nil
    ) {
        self.subagent = subagent
        self.items = items
        self.more = more
        self.cursor = cursor
        self.rev = rev
        self.plan = plan
        self.usage = usage
        self.mode = mode
    }

    private enum CodingKeys: String, CodingKey {
        case subagent, items, more, cursor, rev, plan, usage, mode
    }

    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        subagent = try c.decode(SubagentSummary.self, forKey: .subagent)
        items = (try? c.decode([Lossy<RecordItem>].self, forKey: .items).compactMap(\.value)) ?? []
        more = (try? c.decode(Bool.self, forKey: .more)) ?? false
        cursor = Int64((try? c.decode(Double.self, forKey: .cursor)) ?? 0)
        rev = (try? c.decode(String.self, forKey: .rev)) ?? ""
        plan = (try? c.decode([Lossy<PlanEntry>].self, forKey: .plan).compactMap(\.value)) ?? []
        usage = try? c.decodeIfPresent(RecordUsage.self, forKey: .usage)
        mode = try? c.decodeIfPresent(String.self, forKey: .mode)
    }
}

/// Pure helpers for merging live SSE subagents with fetched summaries, matching timeline steps,
/// and computing sibling tabs & nested `parentId` breadcrumbs.
public enum SubagentTree {
    /// Merges live `TerminalSubagent` rows (from SSE `activity` events) with fetched `SubagentSummary`
    /// items (from `GET /sessions/:harness/:id/subagents`) in stable chronological order.
    public static func merge(
        live: [TerminalSubagent],
        fetched: [SubagentSummary],
        rootSessionId: String? = nil,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> [SubagentSummary] {
        var byId: [String: SubagentSummary] = [:]
        for item in fetched {
            byId[item.id] = item
        }
        let defaultParent = rootSessionId ?? ""
        for agent in live {
            let liveDoing = agent.doing.trimmingCharacters(in: .whitespacesAndNewlines)
            if let existing = byId[agent.id] {
                let activity = existing.activity ?? (liveDoing.isEmpty ? nil : TerminalActivity(tool: "", target: liveDoing, note: liveDoing))
                byId[agent.id] = SubagentSummary(
                    id: existing.id,
                    parentId: existing.parentId.isEmpty ? defaultParent : existing.parentId,
                    name: existing.name.isEmpty ? agent.name : existing.name,
                    type: existing.type.isEmpty ? agent.type : existing.type,
                    status: .running,
                    startedAt: existing.startedAt > 0 ? existing.startedAt : nowMs,
                    updatedAt: max(existing.updatedAt, nowMs),
                    steps: existing.steps,
                    summary: existing.summary ?? (liveDoing.isEmpty ? nil : liveDoing),
                    model: existing.model,
                    activity: activity,
                    batchId: existing.batchId
                )
            } else {
                let activity = liveDoing.isEmpty ? nil : TerminalActivity(tool: "", target: liveDoing, note: liveDoing)
                byId[agent.id] = SubagentSummary(
                    id: agent.id,
                    parentId: defaultParent,
                    name: agent.name.isEmpty ? agent.type : agent.name,
                    type: agent.type,
                    status: .running,
                    startedAt: nowMs,
                    updatedAt: nowMs,
                    steps: nil,
                    summary: liveDoing.isEmpty ? nil : liveDoing,
                    model: nil,
                    activity: activity
                )
            }
        }
        return byId.values.sorted { a, b in
            if a.startedAt != b.startedAt {
                if a.startedAt == 0 { return false }
                if b.startedAt == 0 { return true }
                return a.startedAt < b.startedAt
            }
            return a.id < b.id
        }
    }

    /// Resolves a timeline `RecordStep` (`kind == .agent`) to its matching `SubagentSummary`.
    /// Prefers exact `step.subagentId`; falls back to case-insensitive name matching when absent.
    public static func match(step: RecordStep, in subagents: [SubagentSummary]) -> SubagentSummary? {
        guard step.kind == .agent, !subagents.isEmpty else { return nil }
        if let sid = step.subagentId, !sid.isEmpty {
            if let exact = subagents.first(where: { $0.id == sid }) { return exact }
        }
        let candidates = [step.note, step.text]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return nil }

        for candidate in candidates {
            if let exact = subagents.first(where: { $0.name.caseInsensitiveCompare(candidate) == .orderedSame }) {
                return exact
            }
        }
        for candidate in candidates {
            let lower = candidate.lowercased()
            let matches = subagents.filter {
                let n = $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !n.isEmpty else { return false }
                return n.hasPrefix(lower) || lower.hasPrefix(n)
            }
            if matches.count == 1 { return matches[0] }
        }
        return nil
    }

    /// Siblings sharing the same parent as `id`, in stable chronological order.
    public static func siblings(of id: String, in subagents: [SubagentSummary], rootSessionId: String? = nil) -> [SubagentSummary] {
        guard let current = subagents.first(where: { $0.id == id }) else {
            let known = Set(subagents.map(\.id))
            return subagents.filter { $0.parentId.isEmpty || $0.parentId == rootSessionId || !known.contains($0.parentId) }
        }
        let parent = current.parentId
        let known = Set(subagents.map(\.id))
        let isTopLevel = parent.isEmpty || parent == rootSessionId || !known.contains(parent)
        if isTopLevel {
            return subagents.filter { $0.parentId.isEmpty || $0.parentId == rootSessionId || !known.contains($0.parentId) }
        }
        return subagents.filter { $0.parentId == parent }
    }

    /// Path from outermost subagent ancestor down to `id`, guarded against cycles.
    public static func breadcrumbs(to id: String, in subagents: [SubagentSummary], rootSessionId: String? = nil) -> [SubagentSummary] {
        let byId = Dictionary(uniqueKeysWithValues: subagents.map { ($0.id, $0) })
        var chain: [SubagentSummary] = []
        var visited: Set<String> = []
        var cursor: String? = id
        while let currentId = cursor, !currentId.isEmpty, visited.insert(currentId).inserted, let node = byId[currentId] {
            chain.append(node)
            let parent = node.parentId
            if parent.isEmpty || parent == rootSessionId || byId[parent] == nil {
                break
            }
            cursor = parent
        }
        return chain.reversed()
    }

    /// Direct child subagents spawned by `id`.
    public static func children(of id: String, in subagents: [SubagentSummary]) -> [SubagentSummary] {
        subagents.filter { $0.parentId == id }
    }

    /// Scoped sibling tabs for the Option A modal top bar (`#5984`):
    /// - Nested child (`parentId` points to another known subagent): always returns that parent's direct children.
    /// - Top-level under `.running(pinnedIds:)`: returns pinned IDs (retained even after finishing mid-read) plus any
    ///   currently running top-level subagents and the active ID — never historical subagents from earlier turns.
    /// - Top-level under `.turn(itemSubagentIds:)`: returns top-level subagents belonging to the same `RecordItem`'s
    ///   `.agent` steps or sharing the active subagent's non-empty `batchId` (falling back to only `id` when single).
    public static func scopedSiblings(
        of id: String,
        in subagents: [SubagentSummary],
        scope: SubagentModalScope,
        rootSessionId: String? = nil
    ) -> [SubagentSummary] {
        let known = Set(subagents.map(\.id))
        let current = subagents.first(where: { $0.id == id })

        if let current, !current.parentId.isEmpty, current.parentId != rootSessionId, known.contains(current.parentId) {
            return subagents.filter { $0.parentId == current.parentId }
        }

        let topLevel = subagents.filter { $0.parentId.isEmpty || $0.parentId == rootSessionId || !known.contains($0.parentId) }
        switch scope {
        case .running(let pinnedIds):
            return topLevel.filter { pinnedIds.contains($0.id) || $0.status == .running || $0.id == id }
        case .turn(let itemSubagentIds):
            let currentBatch = current?.batchId.flatMap { $0.isEmpty ? nil : $0 }
            return topLevel.filter { sub in
                if sub.id == id { return true }
                if itemSubagentIds.contains(sub.id) { return true }
                if let currentBatch, sub.batchId == currentBatch { return true }
                return false
            }
        }
    }
}

/// Top-bar tab scope for the Option A subagent viewer (`#5984`).
public enum SubagentModalScope: Equatable, Hashable, Sendable {
    /// Opened from the pinned running bar or sidebar subagent row.
    case running(pinnedIds: Set<String>)
    /// Opened from a timeline `.agent` row inside a specific `RecordItem`.
    case turn(itemSubagentIds: Set<String>)
}

extension DaemonClient {
    /// `GET /sessions/:harness/:id/subagents` (ETag/304 conditional fetch).
    /// Returns `nil` when unchanged (304).
    public func sessionSubagents(harness: String, id: String, unless version: String? = nil) async throws -> Versioned<[SubagentSummary]>? {
        struct Body: Decodable { let subagents: [SubagentSummary] }
        let path = "/sessions/\(Self.segment(harness))/\(Self.segment(id))/subagents"
        guard let answer = try await callUnlessUnchanged(path, version: version) else { return nil }
        return Versioned(value: try decode(Body.self, answer.value).subagents, version: answer.version)
    }

    /// `GET /sessions/:harness/:id/subagents/:subId/record?limit=&before=` (ETag/304 conditional fetch).
    /// Returns `nil` when unchanged (304).
    public func subagentRecord(
        harness: String,
        id: String,
        subId: String,
        limit: Int = 60,
        before: Int64? = nil,
        unless version: String? = nil
    ) async throws -> Versioned<SubagentRecordResponse>? {
        let query = "?limit=\(limit)" + (before.map { "&before=\($0)" } ?? "")
        let path = "/sessions/\(Self.segment(harness))/\(Self.segment(id))/subagents/\(Self.segment(subId))/record\(query)"
        guard let answer = try await callUnlessUnchanged(path, version: version) else { return nil }
        do {
            let decoded = try JSONDecoder().decode(SubagentRecordResponse.self, from: answer.value)
            return Versioned(value: decoded, version: answer.version)
        } catch {
            throw DaemonError.unreachable("子代理会话记录的格式不符：\(error)")
        }
    }

    /// `GET /sessions/:harness/:id/subagents/:subId/steps/:work/:n`.
    public func subagentStep(harness: String, id: String, subId: String, work: String, n: Int) async -> RecordStepDetail? {
        let path = "/sessions/\(Self.segment(harness))/\(Self.segment(id))/subagents/\(Self.segment(subId))/steps/\(Self.segment(work))/\(n)"
        guard let data = try? await call("GET", path) else { return nil }
        return try? JSONDecoder().decode(RecordStepDetail.self, from: data)
    }

    /// `GET /sessions/:harness/:id/subagents/:subId/changes?work=`.
    public func subagentChanges(harness: String, id: String, subId: String, work: String? = nil) async throws -> [FileDiff] {
        struct Reply: Decodable { let files: [FileDiff] }
        let query = work.map { "?work=\(Self.segment($0))" } ?? ""
        let path = "/sessions/\(Self.segment(harness))/\(Self.segment(id))/subagents/\(Self.segment(subId))/changes\(query)"
        guard let data = try? await call("GET", path) else { return [] }
        return (try? JSONDecoder().decode(Reply.self, from: data))?.files ?? []
    }
}
