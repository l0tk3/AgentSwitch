import AgentSwitchMacCore
import Foundation
import XCTest

private actor SubagentStubTransport: HTTPTransport {
    struct Reply: Sendable {
        let status: Int
        let body: Data
        let headers: [String: String]
    }

    private var handler: @Sendable (URLRequest) -> Reply
    private(set) var requests: [URLRequest] = []

    init(_ handler: @escaping @Sendable (URLRequest) -> Reply) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let reply = handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: reply.headers
        )!
        return (reply.body, response)
    }
}

final class SubagentModelsTests: XCTestCase {
    func testRecordStepDecodesOptionalSubagentId() throws {
        let jsonWithId = Data(#"{"kind":"agent","text":"Audit auth","note":"Auth Auditor","subagentId":"sub-42"}"#.utf8)
        let step = try JSONDecoder().decode(RecordStep.self, from: jsonWithId)
        XCTAssertEqual(step.kind, .agent)
        XCTAssertEqual(step.subagentId, "sub-42")
        XCTAssertEqual(step.note, "Auth Auditor")

        let jsonWithoutId = Data(#"{"kind":"agent","text":"Audit auth"}"#.utf8)
        let legacy = try JSONDecoder().decode(RecordStep.self, from: jsonWithoutId)
        XCTAssertNil(legacy.subagentId)

        let jsonEmptyId = Data(#"{"kind":"agent","text":"Audit auth","subagentId":""}"#.utf8)
        let empty = try JSONDecoder().decode(RecordStep.self, from: jsonEmptyId)
        XCTAssertNil(empty.subagentId)
    }

    func testSubagentSummaryAndRecordDecoding() throws {
        let payload = Data("""
        {
          "subagent": {
            "id": "sub-auth",
            "parentId": "root-1",
            "name": "Auth Auditor",
            "type": "code-reviewer",
            "status": "running",
            "startedAt": 1700000000123.6,
            "updatedAt": 1700000024123,
            "steps": 6,
            "summary": "Checking open-redirect validation",
            "model": "Opus 5.5",
            "activity": { "tool": "grep", "target": "verifyToken in packages/daemon/src/" }
          },
          "items": [
            { "id": "10", "type": "user", "ts": 1700000000124, "text": "Audit packages/daemon/src/auth.ts" },
            { "id": "20", "type": "future_unknown_type", "ts": 1700000005000, "text": "ignored" },
            {
              "id": "30",
              "type": "work",
              "ts": 1700000010000,
              "secs": 12,
              "steps": [
                { "kind": "read", "text": "packages/daemon/src/auth.ts" },
                { "kind": "agent", "text": "Inspect token helper", "subagentId": "sub-child" }
              ]
            }
          ],
          "more": true,
          "cursor": 10,
          "rev": "etag-1",
          "plan": [{ "text": "Check CSRF", "state": "doing" }],
          "usage": { "model": "Opus 5.5", "used": 12000, "window": 200000 },
          "mode": "auto"
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(SubagentRecordResponse.self, from: payload)
        XCTAssertEqual(decoded.subagent.id, "sub-auth")
        XCTAssertEqual(decoded.subagent.parentId, "root-1")
        XCTAssertEqual(decoded.subagent.status, .running)
        XCTAssertEqual(decoded.subagent.startedAt, 1_700_000_000_124)
        XCTAssertEqual(decoded.subagent.steps, 6)
        XCTAssertEqual(decoded.subagent.model, "Opus 5.5")
        XCTAssertEqual(decoded.subagent.previewLine, "Search verifyToken in packages/daemon/src/")
        XCTAssertEqual(decoded.subagent.durationSeconds(nowMs: 1_700_000_024_124), 24)
        XCTAssertEqual(decoded.items.count, 2) // lossy decode skips future_unknown_type
        XCTAssertEqual(decoded.items[1].steps[1].subagentId, "sub-child")
        XCTAssertTrue(decoded.more)
        XCTAssertEqual(decoded.cursor, 10)
        XCTAssertEqual(decoded.plan.count, 1)
        XCTAssertEqual(decoded.mode, "auto")
    }

    func testSubagentTreeMergeMatchSiblingsAndBreadcrumbs() {
        let fetched = [
            SubagentSummary(id: "s1", parentId: "root", name: "Codebase Researcher", type: "Explore", status: .done, startedAt: 1000, updatedAt: 19_000, steps: 4, summary: "Found login.js"),
            SubagentSummary(id: "s2", parentId: "root", name: "Auth Auditor", type: "code-reviewer", status: .done, startedAt: 2000, updatedAt: 26_000, steps: 6),
            SubagentSummary(id: "s2a", parentId: "s2", name: "Token Inspector", type: "Explore", status: .done, startedAt: 3000, updatedAt: 12_000, steps: 2),
            SubagentSummary(id: "s2b", parentId: "s2", name: "Cookie Checker", type: "Explore", status: .running, startedAt: 4000, updatedAt: 15_000, steps: 3),
        ]
        let live = [
            TerminalSubagent(id: "s2", type: "code-reviewer", name: "Auth Auditor", doing: "Grep verifyToken"),
            TerminalSubagent(id: "s3", type: "general-purpose", name: "Test Runner", doing: "Running tests"),
        ]

        let merged = SubagentTree.merge(live: live, fetched: fetched, rootSessionId: "root", nowMs: 5000)
        XCTAssertEqual(merged.map(\.id), ["s1", "s2", "s2a", "s2b", "s3"])
        // Live overrides s2 status to running and fills activity while keeping fetched steps/startedAt.
        let s2 = merged.first { $0.id == "s2" }!
        XCTAssertEqual(s2.status, .running)
        XCTAssertEqual(s2.steps, 6)
        XCTAssertEqual(s2.startedAt, 2000)
        XCTAssertEqual(s2.previewLine, "Grep verifyToken")
        // Synthetic live-only subagent s3 gets root parentId and running status.
        let s3 = merged.first { $0.id == "s3" }!
        XCTAssertEqual(s3.parentId, "root")
        XCTAssertEqual(s3.status, .running)

        // Step match prefers exact subagentId, then falls back to name.
        let byId = RecordStep(kind: .agent, text: "unrelated", note: "wrong", subagentId: "s1")
        XCTAssertEqual(SubagentTree.match(step: byId, in: merged)?.id, "s1")
        let byName = RecordStep(kind: .agent, text: "Run auth tests", note: "Test Runner")
        XCTAssertEqual(SubagentTree.match(step: byName, in: merged)?.id, "s3")
        let nonAgent = RecordStep(kind: .read, text: "Test Runner")
        XCTAssertNil(SubagentTree.match(step: nonAgent, in: merged))

        // Siblings at root level vs nested level.
        XCTAssertEqual(SubagentTree.siblings(of: "s2", in: merged, rootSessionId: "root").map(\.id), ["s1", "s2", "s3"])
        XCTAssertEqual(SubagentTree.siblings(of: "s2a", in: merged, rootSessionId: "root").map(\.id), ["s2a", "s2b"])

        // Breadcrumbs & children.
        XCTAssertEqual(SubagentTree.breadcrumbs(to: "s2b", in: merged, rootSessionId: "root").map(\.id), ["s2", "s2b"])
        XCTAssertEqual(SubagentTree.children(of: "s2", in: merged).map(\.id), ["s2a", "s2b"])
    }

    func testSubagentTreeBreadcrumbsGuardAgainstCycles() {
        let cyclic = [
            SubagentSummary(id: "a", parentId: "b", name: "A", type: "Explore"),
            SubagentSummary(id: "b", parentId: "a", name: "B", type: "Explore"),
        ]
        let trail = SubagentTree.breadcrumbs(to: "a", in: cyclic, rootSessionId: "root")
        XCTAssertEqual(trail.map(\.id), ["b", "a"])
    }

    func testDaemonClientSubagentRoutesAnd304Caching() async throws {
        let transport = SubagentStubTransport { request in
            let url = request.url!
            let path = url.path
            let inm = request.value(forHTTPHeaderField: "If-None-Match")

            if path == "/sessions/claude-code/sess-1/subagents" {
                if inm == "v-list" {
                    return .init(status: 304, body: Data(), headers: ["ETag": "v-list"])
                }
                let body = Data(#"{"subagents":[{"id":"sub-1","parentId":"sess-1","name":"Explorer","type":"Explore","status":"running","startedAt":100,"updatedAt":200}]}"#.utf8)
                return .init(status: 200, body: body, headers: ["ETag": "v-list"])
            }
            if path == "/sessions/claude-code/sess-1/subagents/sub-1/record" {
                if inm == "v-rec" {
                    return .init(status: 304, body: Data(), headers: ["ETag": "v-rec"])
                }
                let body = Data(#"{"subagent":{"id":"sub-1","parentId":"sess-1","name":"Explorer","type":"Explore","status":"done","startedAt":100,"updatedAt":500,"steps":2},"items":[{"id":"1","type":"user","ts":100,"text":"Find routes"}],"more":false,"cursor":0,"rev":"r1","plan":[]}"#.utf8)
                return .init(status: 200, body: body, headers: ["ETag": "v-rec"])
            }
            if path == "/sessions/claude-code/sess-1/subagents/sub-1/steps/work-1/0" {
                let body = Data(#"{"text":"git status","out":"clean","failed":false}"#.utf8)
                return .init(status: 200, body: body, headers: [:])
            }
            if path == "/sessions/claude-code/sess-1/subagents/sub-1/changes" {
                let body = Data(#"{"files":[{"path":"src/a.ts","added":3,"removed":1,"hunks":[]}]}"#.utf8)
                return .init(status: 200, body: body, headers: [:])
            }
            return .init(status: 404, body: Data(), headers: [:])
        }

        let client = DaemonClient(port: 4711, transport: transport)

        // List: 200 then 304
        let list = try await client.sessionSubagents(harness: "claude-code", id: "sess-1")
        XCTAssertEqual(list?.version, "v-list")
        XCTAssertEqual(list?.value.map(\.id), ["sub-1"])
        let unchangedList = try await client.sessionSubagents(harness: "claude-code", id: "sess-1", unless: "v-list")
        XCTAssertNil(unchangedList)

        // Record: 200 then 304
        let rec = try await client.subagentRecord(harness: "claude-code", id: "sess-1", subId: "sub-1", limit: 40, before: 99)
        XCTAssertEqual(rec?.version, "v-rec")
        XCTAssertEqual(rec?.value.subagent.status, .done)
        XCTAssertEqual(rec?.value.items.first?.text, "Find routes")
        let unchangedRec = try await client.subagentRecord(harness: "claude-code", id: "sess-1", subId: "sub-1", unless: "v-rec")
        XCTAssertNil(unchangedRec)

        // Step & Changes
        let step = await client.subagentStep(harness: "claude-code", id: "sess-1", subId: "sub-1", work: "work-1", n: 0)
        XCTAssertEqual(step?.text, "git status")
        XCTAssertEqual(step?.out, "clean")

        let diffs = try await client.subagentChanges(harness: "claude-code", id: "sess-1", subId: "sub-1", work: "work-1")
        XCTAssertEqual(diffs.map(\.path), ["src/a.ts"])
        XCTAssertEqual(diffs.first?.added, 3)

        let recordedQueries = await transport.requests.compactMap { $0.url?.query }
        XCTAssertTrue(recordedQueries.contains("limit=40&before=99"))
        XCTAssertTrue(recordedQueries.contains("work=work-1"))
    }
}
