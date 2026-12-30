import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    var requests: [URLRequest] { lock.withLock { _requests } }

    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try lock.withLock {
            _requests.append(request)
            return try handler(request)
        }
    }

    static func json(_ url: URL, status: Int = 200, _ body: String, headers: [String: String] = [:]) -> (Data, HTTPURLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ initial: Value) { value = initial }
    func get() -> Value { lock.withLock { value } }
    func set(_ next: Value) { lock.withLock { value = next } }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.withLock { body(&value) } }
}

/// Behavioral tests & real-component visual previews for `#6312` (read-only live view, auto lock-release takeover,
/// fork/openTerminalId adoption, older daemon 404 degradation, and Mac Codex -> ChatGPT handoff).
@MainActor
final class SessionElsewhereUITests: XCTestCase {
    private func sampleSession(harness: String = "codex", id: String = "sess-codex-1", title: String = "Refactor lock watcher") -> SessionSummary {
        SessionSummary(
            harness: harness,
            id: id,
            cwd: "/Users/demo/AgentSwitch",
            title: title,
            updatedAt: 1_700_000_000_000,
            active: true,
            mode: nil,
            profile: nil
        )
    }

    private func sampleTerminal(id: String = "t-codex-1", harness: String = "codex", status: String = "idle", sessionId: String? = "sess-codex-1", profileId: String? = nil) -> TerminalInfo {
        var obj: [String: Any] = [
            "id": id,
            "name": "Refactor lock watcher",
            "harness": harness,
            "cwd": "/Users/demo/AgentSwitch",
            "workdir": "/Users/demo/AgentSwitch",
            "status": status,
            "createdAt": 1_700_000_000_000
        ]
        if let sessionId { obj["agentSessionId"] = sessionId }
        if let profileId { obj["profile"] = ["id": profileId, "name": profileId] }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(TerminalInfo.self, from: data)
    }

    private func terminalListJSON(_ terminals: [[String: Any]]) -> String {
        let payload: [String: Any] = ["terminals": terminals, "agents": ["codex", "claude-code"], "models": [:], "defaults": [:], "efforts": [:], "effortDefaults": [:]]
        let data = try! JSONSerialization.data(withJSONObject: payload)
        return String(decoding: data, as: UTF8.self)
    }

    private func waitUntil(timeout: Duration = .seconds(2), _ predicate: @escaping @MainActor () -> Bool) async {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: - Behavioral Tests

    func testResume409OpensReadOnlyViewThenLockReleaseTakeOverAndRaceRevert() async {
        let resumeCall = LockedBox(0)
        let elsewherePayload = LockedBox(#"{"elsewhere":null,"openTerminalId":null,"forkable":true,"checked":true}"#)
        let liveTermJSON = terminalListJSON([
            ["id": "t-taken", "name": "Refactor lock watcher", "harness": "codex", "cwd": "/Users/demo/AgentSwitch",
             "workdir": "/Users/demo/AgentSwitch", "status": "idle", "agentSessionId": "sess-codex-1", "createdAt": 1_700_000_000_000]
        ])

        let transport = ScriptedTransport { req in
            let url = req.url!
            let path = url.path
            if req.httpMethod == "POST", path == "/terminals/resume" {
                let n = resumeCall.withLock { $0 += 1; return $0 }
                if n == 1 {
                    return ScriptedTransport.json(url, status: 409, #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":63697,"app":"ChatGPT"},"forkable":true}"#)
                }
                if n == 2 {
                    // Simulate lock race: ChatGPT re-acquired lock right as Take Over fired.
                    return ScriptedTransport.json(url, status: 409, #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":63698,"app":"ChatGPT"},"forkable":true}"#)
                }
                return ScriptedTransport.json(url, status: 200, #"{"terminal":{"id":"t-taken","name":"Refactor lock watcher","harness":"codex","cwd":"/Users/demo/AgentSwitch","workdir":"/Users/demo/AgentSwitch","status":"idle","agentSessionId":"sess-codex-1","createdAt":1700000000000},"existing":false}"#)
            }
            if path.hasSuffix("/elsewhere") {
                return ScriptedTransport.json(url, status: 200, elsewherePayload.get())
            }
            if path.hasSuffix("/record") {
                return ScriptedTransport.json(url, status: 200, #"{"session":{"harness":"codex","id":"sess-codex-1","cwd":"/Users/demo/AgentSwitch","title":"Refactor lock watcher","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#, headers: ["ETag": "\"r1\""])
            }
            if path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, liveTermJSON)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }

        let session = sampleSession()
        model.resume(session)
        await waitUntil { model.readOnlyPanes[1] != nil }

        // 409 elsewhere opens read-only live view immediately without blocking modal.
        XCTAssertNil(model.sheet)
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .locked(app: "ChatGPT", pid: 63697, forkable: true, unsupported: false))
        XCTAssertEqual(model.panes[1]?.readOnly?.summary.sessionId, "sess-codex-1")

        // Poll reports lock released -> State B (`Available to take over`).
        let keep = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertTrue(keep)
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .available(forkable: true))

        // Take Over races back 409 -> smoothly reverts to State A (`locked`).
        model.takeOverReadOnly(pane: 1)
        await waitUntil { model.readOnlyPanes[1]?.state == .locked(app: "ChatGPT", pid: 63698, forkable: true, unsupported: false) && model.readOnlyActing.isEmpty }
        XCTAssertNil(model.sheet)

        // Lock releases again, Take Over succeeds -> swaps pane 1 to writable live terminal `t-taken`.
        elsewherePayload.set(#"{"elsewhere":null,"openTerminalId":null,"forkable":true,"checked":true}"#)
        _ = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .available(forkable: true))
        model.takeOverReadOnly(pane: 1)
        await waitUntil { model.current?.id == "t-taken" }
        XCTAssertNil(model.readOnlyPanes[1])
        XCTAssertNil(model.panes[1]?.readOnly)
    }

    func testElsewhere404DegradesGracefullyAndOpenTerminalIdAdoptsLiveTerminal() async {
        let return404 = LockedBox(true)
        let liveTermJSON = terminalListJSON([
            ["id": "t-open-as", "name": "Live AS Terminal", "harness": "codex", "cwd": "/Users/demo/AgentSwitch",
             "workdir": "/Users/demo/AgentSwitch", "status": "idle", "agentSessionId": "sess-codex-1", "createdAt": 1_700_000_000_000]
        ])

        let transport = ScriptedTransport { req in
            let url = req.url!
            if req.httpMethod == "POST", url.path == "/terminals/resume" {
                return ScriptedTransport.json(url, status: 409, #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":999,"app":"ChatGPT"},"forkable":true}"#)
            }
            if url.path.hasSuffix("/elsewhere") {
                if return404.get() { return ScriptedTransport.json(url, status: 404, "Not Found") }
                return ScriptedTransport.json(url, status: 200, #"{"elsewhere":null,"openTerminalId":"t-open-as","forkable":true,"checked":true}"#)
            }
            if url.path.hasSuffix("/record") {
                return ScriptedTransport.json(url, status: 200, #"{"session":{"harness":"codex","id":"sess-codex-1","cwd":"/Users/demo/AgentSwitch","title":"Refactor lock watcher","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#)
            }
            if url.path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, liveTermJSON)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }

        model.openReadOnly(sampleSession(), app: "ChatGPT", pid: 100, forkable: true, in: 1)
        let keepAfter404 = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertFalse(keepAfter404, "404 should stop /elsewhere polling")
        XCTAssertEqual(model.readOnlyPanes[1]?.state, .locked(app: "ChatGPT", pid: 100, forkable: true, unsupported: true))
        XCTAssertNil(model.panes[1]?.record.error, "404 must not show an error banner")

        // Regression (`#6331`): clicking `Try Take Over` on an older daemon and hitting 409 must keep `unsupported == true`
        // so the manual `Try Take Over` button never disappears.
        model.takeOverReadOnly(pane: 1)
        await waitUntil { model.readOnlyPanes[1]?.state == .locked(app: "ChatGPT", pid: 999, forkable: true, unsupported: true) && model.readOnlyActing.isEmpty }
        XCTAssertTrue(model.readOnlyPanes[1]?.state.isUnsupported == true)
        XCTAssertTrue(model.readOnlyPanes[1]?.state.canTakeOver == true)
        XCTAssertEqual(model.readOnlyPanes[1]?.state.takeOverLabel, "Try Take Over")

        // State C: `openTerminalId != null` automatically switches pane to the live terminal.
        return404.set(false)
        let keepAfterOpen = await model.pollReadOnlyElsewhere(pane: 1)
        XCTAssertFalse(keepAfterOpen)
        XCTAssertEqual(model.current?.id, "t-open-as")
        XCTAssertNil(model.readOnlyPanes[1])
    }

    func testForkReadOnlySendsForkTrueAndGuardsNonForkableHarnesses() async {
        let sawForkTrue = LockedBox(false)
        let resumeCalls = LockedBox(0)
        let forkedTermJSON = terminalListJSON([
            ["id": "t-forked", "name": "Forked Session", "harness": "codex", "cwd": "/Users/demo/AgentSwitch",
             "workdir": "/Users/demo/AgentSwitch", "status": "idle", "agentSessionId": "sess-codex-fork", "createdAt": 1_700_000_000_000]
        ])

        let transport = ScriptedTransport { req in
            let url = req.url!
            if req.httpMethod == "POST", url.path == "/terminals/resume" {
                resumeCalls.withLock { $0 += 1 }
                if let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   obj["fork"] as? Bool == true {
                    sawForkTrue.set(true)
                }
                return ScriptedTransport.json(url, status: 200, #"{"terminal":{"id":"t-forked","name":"Forked Session","harness":"codex","cwd":"/Users/demo/AgentSwitch","workdir":"/Users/demo/AgentSwitch","status":"idle","agentSessionId":"sess-codex-fork","createdAt":1700000000000},"existing":false}"#)
            }
            if url.path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, forkedTermJSON)
            }
            if url.path.hasSuffix("/record") {
                return ScriptedTransport.json(url, status: 200, #"{"session":{"harness":"codex","id":"sess-codex-1","cwd":"/Users/demo/AgentSwitch","title":"Refactor lock watcher","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#)
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }

        // Non-forkable harness (`agy`) must ignore forkReadOnly.
        model.openReadOnly(sampleSession(harness: "agy", id: "sess-agy-1"), app: "Antigravity", pid: 77, forkable: false, in: 1)
        model.forkReadOnly(pane: 1)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(resumeCalls.get(), 0)

        // Forkable harness (`codex`) sends `fork: true` and replaces read-only pane with live forked terminal.
        model.openReadOnly(sampleSession(harness: "codex", id: "sess-codex-1"), app: "ChatGPT", pid: 88, forkable: true, in: 1)
        model.forkReadOnly(pane: 1)
        await waitUntil { model.current?.id == "t-forked" }
        XCTAssertTrue(sawForkTrue.get())
        XCTAssertNil(model.readOnlyPanes[1])
    }

    func testChatGPTHandoffLiveHistoryErrorsDeduplicationAndNodeSwitch() async {
        let events = LockedBox<[String]>([])
        let failDelete = LockedBox(false)
        let handoffStatus = LockedBox(200)
        let handoffBody = LockedBox<String?>(nil)
        let handoffContentType = LockedBox("application/json")
        let emptyTerminalsJSON = terminalListJSON([])
        let preservedSessionsJSON = #"{"sessions":[{"harness":"codex","id":"sess-fail-prep","title":"Preserved","cwd":"/tmp/demo","updatedAt":1700000000000}]}"#
        let sessionsJSON = LockedBox(#"{"sessions":[]}"#)

        let transport = ScriptedTransport { req in
            let url = req.url!
            if req.httpMethod == "DELETE" {
                events.withLock { $0.append("DELETE \(url.path)\(url.query.map { "?\($0)" } ?? "")") }
                if failDelete.get() { return ScriptedTransport.json(url, status: 500, #"{"error":"kill timeout"}"#) }
                return ScriptedTransport.json(url, status: 200, "{}")
            }
            if req.httpMethod == "POST", url.path.hasSuffix("/handoff-chatgpt") {
                events.withLock { $0.append("POST \(url.path)") }
                let status = handoffStatus.get()
                let parts = url.path.split(separator: "/")
                let reqThreadId = parts.count >= 4 ? String(parts[2]) : "unknown"
                let body = handoffBody.get() ?? #"{"ok":true,"threadId":"\#(reqThreadId)","status":"converted","permissionChanged":true,"profile":":read-only","approvalPolicy":"on-request"}"#
                let contentType = handoffContentType.get()
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": contentType])!
                return (Data(body.utf8), resp)
            }
            if url.path == "/terminals" {
                return ScriptedTransport.json(url, status: 200, emptyTerminalsJSON)
            }
            if url.path == "/sessions" {
                return ScriptedTransport.json(url, status: 200, sessionsJSON.get())
            }
            return ScriptedTransport.json(url, status: 200, "{}")
        }

        let client = DaemonClient(port: 1, transport: transport)
        let model = TerminalsModel(client: { client }, defaults: nil)
        defer { model.stop() }
        var openedURLs: [URL] = []
        model.isCodexAppInstalled = { true }
        model.openExternalURL = { url in
            events.withLock { $0.append("OPEN \(url.absoluteString)") }
            openedURLs.append(url)
            return true
        }

        // 1) Idle codex terminal: requires explicit read-only confirmation, then runs DELETE(?wait=1) -> POST handoff-chatgpt -> openURL.
        let idle = sampleTerminal(id: "t-idle", status: "idle", sessionId: "sess-idle-1")
        XCTAssertTrue(model.canHandOffToChatGPT(idle))
        model.handOffToChatGPT(idle)
        // Duplicate click while sheet is open is ignored (no duplicate sheet or extra calls).
        model.handOffToChatGPT(idle)
        await waitUntil { model.sheet != nil }
        XCTAssertEqual(model.sheet?.confirm, "Hand off")
        XCTAssertTrue(model.sheet?.body.contains(":read-only") == true)
        model.answerSheet(ok: true)
        await waitUntil { openedURLs.count == 1 }
        XCTAssertEqual(events.get(), [
            "DELETE /terminals/t-idle?wait=1&expectedSessionId=sess-idle-1",
            "POST /sessions/codex/sess-idle-1/handoff-chatgpt",
            "OPEN codex://threads/sess-idle-1",
        ])

        // 2) Working codex terminal: confirmation mentions stopping active turn; cancelling sends nothing.
        events.set([])
        let busy = sampleTerminal(id: "t-busy", status: "working", sessionId: "sess-busy-1")
        model.handOffToChatGPT(busy)
        await waitUntil { model.sheet != nil }
        XCTAssertTrue(model.sheet?.body.contains("stop the active turn") == true)
        model.answerSheet(ok: false)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(events.get().isEmpty)
        XCTAssertEqual(openedURLs.count, 1)

        // 3) History session (no open terminal): confirms -> POST handoff-chatgpt -> openURL (no DELETE).
        events.set([])
        let history = sampleSession(harness: "codex", id: "sess-hist-1")
        XCTAssertTrue(model.canHandOffToChatGPT(history))
        model.handOffToChatGPT(history)
        await waitUntil { model.sheet != nil }
        model.answerSheet(ok: true)
        await waitUntil { openedURLs.count == 2 }
        XCTAssertEqual(events.get(), [
            "POST /sessions/codex/sess-hist-1/handoff-chatgpt",
            "OPEN codex://threads/sess-hist-1",
        ])

        // 4) Prepare failure with permissionChanged=true: refreshes preserved history record, shows retryable read-only notice, must NOT open codex://.
        events.set([])
        sessionsJSON.set(preservedSessionsJSON)
        handoffStatus.set(502)
        handoffBody.set(#"{"error":"Verification failed.","code":"codex_handoff_verify_failed","permissionChanged":true}"#)
        let prepFailTerm = sampleTerminal(id: "t-prep-fail", status: "exited", sessionId: "sess-fail-prep")
        model.take(TerminalList(terminals: [prepFailTerm], agents: ["codex"]))
        model.handOffToChatGPT(prepFailTerm)
        await waitUntil { model.sheet != nil }
        model.answerSheet(ok: true)
        await waitUntil { model.notice?.contains(":read-only") == true }
        XCTAssertEqual(events.get(), [
            "DELETE /terminals/t-prep-fail?expectedSessionId=sess-fail-prep",
            "POST /sessions/codex/sess-fail-prep/handoff-chatgpt",
        ])
        XCTAssertEqual(openedURLs.count, 2, "must not open deep link when prepare fails")
        XCTAssertEqual(model.sessions.first?.sessionId, "sess-fail-prep", "preserved history record must be refreshed for retry")

        // 5) Older daemon plain 404 on prepare: clear upgrade/restart notice, no deep link.
        handoffStatus.set(404)
        handoffBody.set("404 Not Found")
        handoffContentType.set("text/plain")
        model.handOffToChatGPT(sampleSession(harness: "codex", id: "sess-old-daemon"))
        await waitUntil { model.sheet != nil }
        model.answerSheet(ok: true)
        await waitUntil { model.notice?.contains("daemon") == true }
        XCTAssertEqual(openedURLs.count, 2)

        // 5b) Mismatched threadId on 200 is treated as invalid/unknown state and must NOT open codex:// (#7315).
        handoffStatus.set(200)
        handoffBody.set(#"{"ok":true,"threadId":"wrong-id","status":"converted","permissionChanged":true}"#)
        handoffContentType.set("application/json")
        model.handOffToChatGPT(sampleSession(harness: "codex", id: "sess-bad-resp"))
        await waitUntil { model.sheet != nil }
        model.answerSheet(ok: true)
        await waitUntil { model.notice?.contains("status unknown") == true }
        XCTAssertEqual(openedURLs.count, 2, "must not open codex:// when 200 threadId mismatches")

        // 6) DELETE failure: surfaces error notice and skips prepare & openURL.
        events.set([])
        failDelete.set(true)
        handoffStatus.set(200)
        handoffBody.set(nil)
        handoffContentType.set("application/json")
        let failed = sampleTerminal(id: "t-fail", status: "idle", sessionId: "sess-fail-1")
        model.take(TerminalList(terminals: [failed], agents: ["codex"]))
        model.handOffToChatGPT(failed)
        await waitUntil { model.sheet != nil }
        model.answerSheet(ok: true)
        await waitUntil { model.notice?.contains("kill timeout") == true }
        XCTAssertEqual(events.get(), ["DELETE /terminals/t-fail?wait=1&expectedSessionId=sess-fail-1"])
        XCTAssertEqual(openedURLs.count, 2)
    }

    func testChatGPTHandoffHistoryRoutesThroughLiveTerminalAndNodeSwitchAborts() async throws {
        actor GateTransport: HTTPTransport {
            var events: [String] = []
            var holdPath: String?
            var continuation: CheckedContinuation<Void, Never>?
            var terminalsJSON: String

            init(terminalsJSON: String) { self.terminalsJSON = terminalsJSON }
            func setTerminalsJSON(_ next: String) { terminalsJSON = next }
            func hold(_ path: String) { holdPath = path }
            func waitHeld() async throws {
                for _ in 0..<500 {
                    if continuation != nil { return }
                    try await Task.sleep(for: .milliseconds(2))
                }
                throw URLError(.timedOut)
            }
            func release() { continuation?.resume(); continuation = nil }
            func recorded() -> [String] { events }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let url = request.url!
                let verb = request.httpMethod ?? "GET"
                if verb == "DELETE" || url.path.hasSuffix("/handoff-chatgpt") {
                    events.append("\(verb) \(url.path)")
                }
                if let holdPath, url.path.hasSuffix(holdPath) {
                    self.holdPath = nil
                    await withCheckedContinuation { continuation = $0 }
                }
                let body: String
                if url.path == "/terminals" {
                    body = terminalsJSON
                } else if url.path == "/sessions" {
                    body = #"{"sessions":[]}"#
                } else if url.path.hasSuffix("/handoff-chatgpt") {
                    body = #"{"ok":true,"threadId":"sess-live-shared","status":"converted","permissionChanged":true,"profile":":read-only","approvalPolicy":"on-request"}"#
                } else {
                    body = "{}"
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (Data(body.utf8), resp)
            }
        }

        func terminalDict(id: String, status: String = "idle", sessionId: String) -> [String: Any] {
            [
                "id": id,
                "name": "Refactor lock watcher",
                "harness": "codex",
                "cwd": "/Users/demo/AgentSwitch",
                "workdir": "/Users/demo/AgentSwitch",
                "status": status,
                "createdAt": 1_700_000_000_000,
                "agentSessionId": sessionId,
            ]
        }

        // 1) History session matching [exited, live] terminals skips exited and closes the live terminal -> prepare -> openURL (#7336).
        do {
            let t = GateTransport(terminalsJSON: terminalListJSON([
                terminalDict(id: "t-exited", status: "exited", sessionId: "sess-live-shared"),
                terminalDict(id: "t-shared", status: "idle", sessionId: "sess-live-shared"),
            ]))
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            await model.refresh()
            var opened: [URL] = []
            model.isCodexAppInstalled = { true }
            model.openExternalURL = { url in opened.append(url); return true }

            let matchingHistory = sampleSession(harness: "codex", id: "sess-live-shared")
            model.handOffToChatGPT(matchingHistory)
            await waitUntil { model.sheet != nil }
            model.answerSheet(ok: true)
            await waitUntil { opened.count == 1 }
            let calls = await t.recorded()
            XCTAssertEqual(calls, [
                "DELETE /terminals/t-shared",
                "POST /sessions/codex/sess-live-shared/handoff-chatgpt",
            ])
        }

        // 1b) If terminal rebounds to another thread or escalates idle -> working while confirmation sheet is open, abort cleanly (#7336).
        for (newSessionId, newStatus) in [("sess-rebound-new", "working"), ("sess-live-shared", "working")] {
            let t = GateTransport(terminalsJSON: terminalListJSON([
                terminalDict(id: "t-guard", status: "idle", sessionId: "sess-live-shared"),
            ]))
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            await model.refresh()
            var opened: [URL] = []
            model.isCodexAppInstalled = { true }
            model.openExternalURL = { url in opened.append(url); return true }

            let target = try XCTUnwrap(model.terminals.first)
            model.handOffToChatGPT(target)
            await waitUntil { model.sheet != nil }

            await t.setTerminalsJSON(terminalListJSON([
                terminalDict(id: "t-guard", status: newStatus, sessionId: newSessionId),
            ]))
            await model.refresh()
            model.answerSheet(ok: true)
            await waitUntil { !model.isHandingOff(sessionId: "sess-live-shared") }
            let calls = await t.recorded()
            XCTAssertTrue(calls.isEmpty, "Must abort without DELETE/POST when terminal changed during confirmation")
            XCTAssertTrue(opened.isEmpty)
        }

        // 2) Switching nodes (`model.stop()`) mid-DELETE aborts before POST handoff-chatgpt and openExternalURL.
        do {
            let liveTerm = sampleTerminal(id: "t-abort", status: "idle", sessionId: "sess-abort")
            let t = GateTransport(terminalsJSON: terminalListJSON([terminalDict(id: "t-abort", sessionId: "sess-abort")]))
            await t.hold("/terminals/t-abort")
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            var opened: [URL] = []
            model.isCodexAppInstalled = { true }
            model.openExternalURL = { url in opened.append(url); return true }

            model.handOffToChatGPT(liveTerm)
            await waitUntil { model.sheet != nil }
            model.answerSheet(ok: true)
            try await t.waitHeld()
            model.stop()
            await t.release()
            try? await Task.sleep(for: .milliseconds(50))
            let calls = await t.recorded()
            XCTAssertEqual(calls, ["DELETE /terminals/t-abort"])
            XCTAssertTrue(opened.isEmpty, "Node switch mid-handoff must never call prepare or openExternalURL")
        }

        // 3) Switching nodes (`model.stop()`) mid-prepare aborts before openExternalURL.
        do {
            let t = GateTransport(terminalsJSON: terminalListJSON([]))
            await t.hold("/handoff-chatgpt")
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            var opened: [URL] = []
            model.isCodexAppInstalled = { true }
            model.openExternalURL = { url in opened.append(url); return true }

            model.handOffToChatGPT(sampleSession(harness: "codex", id: "sess-abort-prep"))
            await waitUntil { model.sheet != nil }
            model.answerSheet(ok: true)
            try await t.waitHeld()
            model.stop()
            await t.release()
            try? await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(opened.isEmpty, "Node switch mid-prepare must never open codex://")
        }

        // 4) Calling stop() immediately after handOffToChatGPT before Task enters ask() never presents a dangling sheet (#7337).
        do {
            let t = GateTransport(terminalsJSON: terminalListJSON([]))
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            model.isCodexAppInstalled = { true }
            model.handOffToChatGPT(sampleSession(harness: "codex", id: "sess-stop-before-ask"))
            model.stop()
            for _ in 0..<20 { await Task.yield() }
            XCTAssertNil(model.sheet, "stop() before prompt presentation must prevent dangling confirmation sheet")
        }

        // 5) Keyed default-profile terminal (`profile.keyed == true`) is ineligible directly and blocks history handoff without DELETE (#7338).
        do {
            var keyedDict = terminalDict(id: "t-keyed", status: "idle", sessionId: "sess-keyed")
            keyedDict["profile"] = ["id": "default", "name": "Default", "keyed": true] as [String: Any]
            let t = GateTransport(terminalsJSON: terminalListJSON([keyedDict]))
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            await model.refresh()
            model.isCodexAppInstalled = { true }

            let keyedTerm = try XCTUnwrap(model.terminals.first)
            XCTAssertFalse(model.canHandOffToChatGPT(keyedTerm))
            let matchingHistory = sampleSession(harness: "codex", id: "sess-keyed")
            XCTAssertFalse(model.canHandOffToChatGPT(matchingHistory))
            model.handOffToChatGPT(keyedTerm)
            model.handOffToChatGPT(matchingHistory)
            for _ in 0..<10 { await Task.yield() }
            XCTAssertNil(model.sheet)
            let calls = await t.recorded()
            XCTAssertTrue(calls.isEmpty, "Keyed terminal must never trigger DELETE or POST handoff-chatgpt")
        }

        // 6) Launch failure after converted handoff preserves `:read-only` notice (#7343).
        do {
            let t = GateTransport(terminalsJSON: terminalListJSON([]))
            let client = DaemonClient(port: 1, transport: t)
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            model.isCodexAppInstalled = { true }
            model.openExternalURL = { _ in false }

            model.handOffToChatGPT(sampleSession(harness: "codex", id: "sess-live-shared"))
            await waitUntil { model.sheet != nil }
            model.answerSheet(ok: true)
            await waitUntil { model.notice?.contains(":read-only") == true }
            XCTAssertTrue(model.notice?.contains("Could not open ChatGPT") == true)
        }
    }

    // MARK: - Real Component Visual Previews

    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }

    func testReadOnlyLiveViewRendersCleanlyAcrossClassicAndPixelThemes() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6312_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let summary = sampleSession(harness: "codex", id: "019c-preview", title: "Implement thread lock release watcher")
        let items: [RecordItem] = [
            RecordItem(id: "u1", kind: .user, at: 1_700_000_000_000, text: "Check why taking over a Codex session open in ChatGPT blocks with 409."),
            RecordItem(id: "a1", kind: .answer, at: 1_700_000_010_000, text: "ChatGPT holds `~/.codex/thread-writer-locks/<id>.lock` while the thread is active. Showing the live transcript read-only lets you follow progress immediately, fork anytime, or click **Take Over** as soon as the lock releases.")
        ]

        let cases: [(InterfaceLook, ColorScheme, NSAppearance.Name, ReadOnlyElsewhereState, String)] = [
            (.classic, .light, .aqua, .locked(app: "ChatGPT", pid: 63697, forkable: true), "mac-6312-classic-light-locked.png"),
            (.classic, .light, .aqua, .available(forkable: true), "mac-6312-classic-light-available.png"),
            (.classic, .dark, .darkAqua, .available(forkable: true), "mac-6312-classic-dark-available.png"),
            (.pixel, .dark, .darkAqua, .locked(app: "ChatGPT", pid: 63697, forkable: true), "mac-6312-pixel-dark-locked.png"),
        ]

        for (look, scheme, appearance, state, filename) in cases {
            configureLook(look)
            let client = DaemonClient(port: 1)
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            model.openReadOnly(summary, app: state.appName, pid: nil, forkable: state.canFork, in: 1)
            model.readOnlyPanes[1]?.state = state
            model.syncPanes()
            let pane = try XCTUnwrap(model.panes[1])
            pane.record.stageReadOnly(session: summary, items: items, usage: RecordUsage(model: "gpt-5.4", used: 18_400, window: 200_000, effort: "high"))

            let view = TerminalRecordPane(state: pane, model: model, focused: true)
                .environment(\.interfaceLook, look)
                .environment(\.colorScheme, scheme)
                .environment(\.onScreen, true)
            let (win, hosting) = host(view, appearance: appearance, size: NSSize(width: 680, height: 390))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 600)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent(filename)) }
        }
    }
}
