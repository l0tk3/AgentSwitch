import Foundation

/// control-v0's routes: the default folder (read-only on the phone) and the Mac's coding sessions.
extension AgentSwitchAPI {
    public func workdir() async throws -> WorkdirSetting { try await get(["settings", "workdir"]) }

    /// Claude Code, Codex and OpenCode sessions on the Mac, newest first.
    public func sessions(limit: Int = 60) async throws -> [SessionSummary] {
        (try await get(["sessions"], query: [URLQueryItem(name: "limit", value: String(limit))]) as SessionList).sessions
    }

    /// Sessions whose words (prompts and replies) contain `query` (docs/terminal-v0.md §1 搜索); none from a Mac that
    /// cannot search them.
    public func searchSessions(_ query: String) async throws -> [SessionHit] {
        do {
            return (try await get(["sessions", "search"], query: [URLQueryItem(name: "q", value: query)]) as SessionHits).hits
        } catch APIError.http(let status, _) where status == 404 {
            return []
        }
    }

    /// One session and its latest `limit` messages.
    public func session(harness: String, id: String, limit: Int = 80) async throws -> SessionDetail {
        try await get(["sessions", harness, id], query: [URLQueryItem(name: "limit", value: String(limit))])
    }

    /// A session's record for the simple view (docs/simple-view-v0.md §4): the last `limit` items, or the ones before
    /// a page's `cursor`. A Mac from before this route gives the session's messages instead: the same record, coarser
    /// (one line per tool, no changes, no plan).
    public func sessionRecord(harness: String, id: String, limit: Int = 60, before: Int64? = nil) async throws -> SessionRecord {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
        do {
            // Paginated `before != nil` reads must bypass ReadCoalescer so an in-flight pre-rewind `earlier(C)`
            // can never be joined by a post-rewind `earlier(C)` with the same URL (#8156/#8172).
            return try await get(["sessions", harness, id, "record"], query: query, alone: before != nil)
        } catch APIError.http(status: 404, message: _) where before == nil {
            return SessionRecord(coarse: try await session(harness: harness, id: id, limit: 200))
        }
    }

    /// ETag/`304`-aware read of a session's record (`GET /sessions/:harness/:id/record`, `#6312`).
    /// Returns `nil` when HTTP `304 Not Modified` matches `etag`; falls back to coarse `session` on 404 when `before == nil`.
    public func sessionRecordVersioned(harness: String, id: String, limit: Int = 60, before: Int64? = nil, etag: String? = nil) async throws -> (record: SessionRecord, etag: String?)? {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
        do {
            guard let got: (folder: SessionRecord, etag: String?) = try await versioned(["sessions", harness, id, "record"], query: query, etag: etag, alone: true) else {
                return nil
            }
            return (got.folder, got.etag)
        } catch APIError.http(status: 404, message: _) where before == nil {
            return (SessionRecord(coarse: try await session(harness: harness, id: id, limit: 200)), nil)
        }
    }

    /// External-program lock/ownership status (`GET /sessions/:harness/:id/elsewhere`, `#6312`).
    /// Returns `nil` silently on HTTP `404` (older daemon that predates the route).
    public func sessionElsewhere(harness: String, id: String) async throws -> SessionElsewhereStatus? {
        do {
            return try await get(["sessions", harness, id, "elsewhere"], alone: true)
        } catch APIError.http(status: 404, message: _) {
            return nil
        }
    }

    /// What a session changed, file by file: in one run of work (`work`, the item's id), else in its last turn. None
    /// when the Mac has no changes for it (an agent read coarsely, an older Mac).
    public func sessionChanges(harness: String, id: String, work: String? = nil) async throws -> [FileDiff] {
        do {
            return (try await get(["sessions", harness, id, "changes"], query: work.map { [URLQueryItem(name: "work", value: $0)] } ?? []) as FileDiffList).files
        } catch APIError.http(status: 404, message: _) {
            return []
        }
    }

    /// All sub-agents (direct and nested descendants, live + historical) of a session (`#5887`).
    /// Returns `[]` on older daemons that predate the route (404).
    public func sessionSubagents(harness: String, id: String) async throws -> [SubagentSummary] {
        do {
            return (try await get(["sessions", harness, id, "subagents"]) as SubagentList).subagents
        } catch APIError.http(status: 404, message: _) {
            return []
        }
    }

    /// One sub-agent's Simple View record (`GET /sessions/:harness/:id/subagents/:subId/record`, `#5887`).
    public func subagentRecord(harness: String, id: String, subId: String, limit: Int = 60, before: Int64? = nil) async throws -> SubagentRecord {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
        // Paginated `before != nil` reads bypass ReadCoalescer to prevent stale pre-rewind join (#8156/#8172).
        return try await get(["sessions", harness, id, "subagents", subId, "record"], query: query, alone: before != nil)
    }

    /// One expanded step of a sub-agent's record (`#5887`); nil when unavailable (404).
    public func subagentStep(harness: String, id: String, subId: String, work: String, n: Int) async throws -> RecordStepDetail? {
        do {
            return try await get(["sessions", harness, id, "subagents", subId, "steps", work, String(n)])
        } catch APIError.http(status: 404, message: _) {
            return nil
        }
    }

    /// File diffs changed by a sub-agent (`#5887`); empty when unavailable (404).
    public func subagentChanges(harness: String, id: String, subId: String, work: String? = nil) async throws -> [FileDiff] {
        do {
            return (try await get(["sessions", harness, id, "subagents", subId, "changes"],
                                   query: work.map { [URLQueryItem(name: "work", value: $0)] } ?? []) as FileDiffList).files
        } catch APIError.http(status: 404, message: _) {
            return []
        }
    }

    /// Deletes a session's record on the Mac (terminal-v0 §5): refused while it is open anywhere (409); OpenCode's
    /// cannot be deleted there yet (400).
    public func deleteSession(harness: String, id: String) async throws {
        let _: OKReply = try await perform("DELETE", ["sessions", harness, id], query: [], body: nil)
    }

    /// Deletes several sessions' records at once, each by the same rules; one in use is left and said so. A Mac whose
    /// service has no such route yet (404) is asked for each in turn.
    public func deleteSessions(_ sessions: [SessionSummary]) async throws -> SessionsRemoval {
        struct One: Encodable { let harness: String; let id: String }
        struct Body: Encodable { let sessions: [One] }
        do {
            return try await post(["sessions", "delete"], body: Body(sessions: sessions.map { One(harness: $0.harness, id: $0.sessionId) }))
        } catch APIError.http(status: 404, message: _) {
            var results: [SessionsRemoval.One] = []
            for session in sessions {
                var failure: Error?
                do { try await deleteSession(harness: session.harness, id: session.sessionId) } catch { failure = error }
                results.append(.init(harness: session.harness, id: session.sessionId, outcome: SessionsRemoval.outcome(of: failure), error: failure?.localizedDescription))
            }
            return SessionsRemoval(results: results)
        }
    }
}
