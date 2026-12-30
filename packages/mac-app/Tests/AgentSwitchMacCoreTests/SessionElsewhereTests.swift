import Foundation
import XCTest
@testable import AgentSwitchMacCore

private final class ElsewhereStubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _recorded: [URLRequest] = []
    let handler: (URLRequest) throws -> (Data, HTTPURLResponse)

    var recorded: [URLRequest] { lock.withLock { _recorded } }

    init(_ handler: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try lock.withLock {
            _recorded.append(request)
            return try handler(request)
        }
    }

    static func response(_ url: URL, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
}

final class SessionElsewhereTests: XCTestCase {
    private func sampleTerminal(
        id: String = "t-1",
        harness: String = "codex",
        status: String = "idle",
        agentSessionId: String? = "019c1234-abcd",
        profileId: String? = nil
    ) -> TerminalInfo {
        var obj: [String: Any] = [
            "id": id,
            "name": "Codex Session",
            "harness": harness,
            "cwd": "/tmp/proj",
            "workdir": "/tmp/proj",
            "status": status,
            "createdAt": 1_700_000_000_000
        ]
        if let agentSessionId { obj["agentSessionId"] = agentSessionId }
        if let profileId { obj["profile"] = ["id": profileId, "name": profileId] }
        let data = try! JSONSerialization.data(withJSONObject: obj)
        return try! JSONDecoder().decode(TerminalInfo.self, from: data)
    }

    // MARK: - Resume 409 & /elsewhere decoding

    func testResumeTerminal409DecodesElsewhereAndForkableWithFallback() async throws {
        let transport = ElsewhereStubTransport { req in
            let url = req.url!
            let body = try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any]
            let harness = body?["harness"] as? String ?? ""
            if harness == "codex" {
                let json = #"{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":63697,"app":"ChatGPT"},"forkable":true}"#
                return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 409))
            }
            if harness == "agy" {
                // Older daemon omitting `forkable` and returning empty app string.
                let json = #"{"error":"running","elsewhere":{"pid":42,"app":"  "}}"#
                return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 409))
            }
            let json = #"{"error":"running","elsewhere":{"pid":99,"app":"iTerm2"}}"#
            return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 409))
        }
        let client = DaemonClient(port: 1, transport: transport)

        let codex = try await client.resumeTerminal(.init(harness: "codex", cwd: "/tmp", agentSessionId: "s-1"))
        XCTAssertEqual(codex, .elsewhere(app: "ChatGPT", pid: 63697, forkable: true))

        let agy = try await client.resumeTerminal(.init(harness: "agy", cwd: "/tmp", agentSessionId: "s-2"))
        XCTAssertEqual(agy, .elsewhere(app: nil, pid: 42, forkable: false))

        let claude = try await client.resumeTerminal(.init(harness: "claude-code", cwd: "/tmp", agentSessionId: "s-3"))
        XCTAssertEqual(claude, .elsewhere(app: "iTerm2", pid: 99, forkable: true))
    }

    func testSessionElsewhereDecodesLockedAvailableOpenTerminalAnd404Fallback() async throws {
        var step = 0
        let transport = ElsewhereStubTransport { req in
            let url = req.url!
            step += 1
            switch step {
            case 1:
                let json = #"{"elsewhere":{"pid":63697,"app":"ChatGPT"},"openTerminalId":null,"forkable":true,"checked":true}"#
                return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 200))
            case 2:
                let json = #"{"elsewhere":null,"openTerminalId":null,"forkable":true,"checked":true}"#
                return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 200))
            case 3:
                let json = #"{"elsewhere":null,"openTerminalId":"t-live","forkable":true,"checked":true}"#
                return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 200))
            case 4:
                return (Data("Not Found".utf8), ElsewhereStubTransport.response(url, status: 404))
            default:
                return (Data(#"{"error":"unknown route"}"#.utf8), ElsewhereStubTransport.response(url, status: 404))
            }
        }
        let client = DaemonClient(port: 1, transport: transport)

        let locked = try await client.sessionElsewhere(harness: "codex", id: "s-1")
        XCTAssertEqual(locked, SessionElsewhereStatus(elsewhere: .init(pid: 63697, app: "ChatGPT"), openTerminalId: nil, forkable: true, checked: true))

        let released = try await client.sessionElsewhere(harness: "codex", id: "s-1")
        XCTAssertEqual(released, SessionElsewhereStatus(elsewhere: nil, openTerminalId: nil, forkable: true, checked: true))

        let opened = try await client.sessionElsewhere(harness: "codex", id: "s-1")
        XCTAssertEqual(opened?.openTerminalId, "t-live")

        let oldPlain404 = try await client.sessionElsewhere(harness: "codex", id: "s-1")
        XCTAssertNil(oldPlain404)

        let oldJson404 = try await client.sessionElsewhere(harness: "codex", id: "s-1")
        XCTAssertNil(oldJson404)
    }

    func testSessionRecordConditionalETagReturnsNilOn304() async throws {
        var calls = 0
        let transport = ElsewhereStubTransport { req in
            let url = req.url!
            calls += 1
            if req.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"" {
                return (Data(), ElsewhereStubTransport.response(url, status: 304))
            }
            let json = #"{"session":{"harness":"codex","id":"s-1","cwd":"/tmp/proj","title":"Demo","updatedAt":1700000000000},"items":[],"plan":[],"more":false,"cursor":0}"#
            return (Data(json.utf8), ElsewhereStubTransport.response(url, status: 200, headers: ["ETag": "\"v1\""]))
        }
        let client = DaemonClient(port: 1, transport: transport)

        let first = try await client.sessionRecord(harness: "codex", id: "s-1", unless: nil)
        XCTAssertEqual(first?.version, "\"v1\"")

        let second = try await client.sessionRecord(harness: "codex", id: "s-1", unless: first?.version)
        XCTAssertNil(second)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(transport.recorded[1].value(forHTTPHeaderField: "If-None-Match"), "\"v1\"")
    }

    func testCloseTerminalWaitQueryParameter() async throws {
        let transport = ElsewhereStubTransport { req in
            (Data("{}".utf8), ElsewhereStubTransport.response(req.url!, status: 200))
        }
        let client = DaemonClient(port: 1, transport: transport)
        try await client.closeTerminal(id: "t-42", deleteRecord: false, wait: true)
        try await client.closeTerminal(id: "t-42", deleteRecord: true, wait: true)
        try await client.closeTerminal(id: "t-42")
        try await client.closeTerminal(id: "t-42", deleteRecord: false, wait: true, expectedSessionId: "019c-abc")
        try await client.closeTerminal(id: "t-42", deleteRecord: false, wait: false, expectedSessionId: "   ")

        XCTAssertEqual(transport.recorded[0].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42?wait=1")
        XCTAssertEqual(transport.recorded[1].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42?transcript=1&wait=1")
        XCTAssertEqual(transport.recorded[2].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42")
        XCTAssertEqual(transport.recorded[3].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42?wait=1&expectedSessionId=019c-abc")
        XCTAssertEqual(transport.recorded[4].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42")
    }

    // MARK: - ReadOnlyElsewhereState transitions

    func testReadOnlyStateTransitionsAndCopy() {
        let locked = ReadOnlyElsewhereState.locked(app: "ChatGPT", pid: 123, forkable: true)
        XCTAssertEqual(locked.statusText, "Running in ChatGPT · Read-only")
        XCTAssertTrue(locked.canFork)
        XCTAssertFalse(locked.canTakeOver)

        let fallbackApp = ReadOnlyElsewhereState.locked(app: nil, pid: nil, forkable: false)
        XCTAssertEqual(fallbackApp.statusText, "Running in another app · Read-only")
        XCTAssertFalse(fallbackApp.canFork)
        XCTAssertFalse(fallbackApp.canTakeOver)

        let available = locked.applying(.init(elsewhere: nil, openTerminalId: nil, forkable: true, checked: true))
        XCTAssertEqual(available, .available(forkable: true))
        XCTAssertEqual(available.statusText, "Available to take over")
        XCTAssertTrue(available.canTakeOver)
        XCTAssertEqual(available.takeOverLabel, "Take Over")

        let degraded = locked.applying(nil)
        XCTAssertEqual(degraded, .locked(app: "ChatGPT", pid: 123, forkable: true, unsupported: true))
        XCTAssertTrue(degraded.canTakeOver)
        XCTAssertEqual(degraded.takeOverLabel, "Try Take Over")

        let unchecked = locked.applying(.init(elsewhere: nil, openTerminalId: nil, forkable: true, checked: false))
        XCTAssertFalse(unchecked.isAvailable)
        XCTAssertTrue(unchecked.canTakeOver)
    }

    // MARK: - ChatGPTHandoff eligibility & URL safety

    func testChatGPTHandoffEligibilityRules() {
        let eligible = sampleTerminal(harness: "codex", agentSessionId: "019c-abc", profileId: nil)
        XCTAssertTrue(ChatGPTHandoff.isEligible(terminal: eligible, isRemote: false, isAppInstalled: { true }))
        XCTAssertTrue(ChatGPTHandoff.isEligible(terminal: sampleTerminal(profileId: "default"), isRemote: false, isAppInstalled: { true }))

        // Remote node disallowed
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: eligible, isRemote: true, isAppInstalled: { true }))
        // Non-codex disallowed
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: sampleTerminal(harness: "claude-code"), isRemote: false, isAppInstalled: { true }))
        // Custom isolated profile disallowed
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: sampleTerminal(profileId: "work"), isRemote: false, isAppInstalled: { true }))
        // Keyed default profile (`profile.keyed == true`) disallowed (#7338)
        let keyedData = Data(#"{"id":"t-keyed","name":"Keyed","harness":"codex","cwd":"/tmp","status":"idle","createdAt":1700000000000,"agentSessionId":"019c-abc","profile":{"id":"default","name":"Default","keyed":true}}"#.utf8)
        let keyedTerminal = try! JSONDecoder().decode(TerminalInfo.self, from: keyedData)
        XCTAssertEqual(keyedTerminal.profileId, "default")
        XCTAssertEqual(keyedTerminal.profileKeyed, true)
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: keyedTerminal, isRemote: false, isAppInstalled: { true }))
        XCTAssertEqual(keyedTerminal.with(status: "working").profileKeyed, true)
        // Missing/blank session id disallowed
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: sampleTerminal(agentSessionId: nil), isRemote: false, isAppInstalled: { true }))
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: sampleTerminal(agentSessionId: "   "), isRemote: false, isAppInstalled: { true }))
        // App not installed disallowed
        XCTAssertFalse(ChatGPTHandoff.isEligible(terminal: eligible, isRemote: false, isAppInstalled: { false }))
    }

    func testChatGPTHandoffURLAndConfirmation() {
        XCTAssertEqual(ChatGPTHandoff.url(sessionId: "019c1234-abcd")?.absoluteString, "codex://threads/019c1234-abcd")
        XCTAssertEqual(ChatGPTHandoff.url(sessionId: "  thread_1.2  ")?.absoluteString, "codex://threads/thread_1.2")
        XCTAssertEqual(ChatGPTHandoff.url(sessionId: "id with space")?.absoluteString, "codex://threads/id%20with%20space")
        XCTAssertNil(ChatGPTHandoff.url(sessionId: nil))
        XCTAssertNil(ChatGPTHandoff.url(sessionId: ""))
        XCTAssertNil(ChatGPTHandoff.url(sessionId: "../escape"))
        XCTAssertNil(ChatGPTHandoff.url(sessionId: "a/b"))

        XCTAssertTrue(ChatGPTHandoff.isActiveTurn(status: "working"))
        XCTAssertTrue(ChatGPTHandoff.isActiveTurn(status: "waiting"))
        XCTAssertFalse(ChatGPTHandoff.isActiveTurn(status: "idle"))
        XCTAssertFalse(ChatGPTHandoff.isActiveTurn(status: "exited"))

        let activeCopy = ChatGPTHandoff.confirmationBody(activeTurn: true)
        XCTAssertTrue(activeCopy.contains(":read-only"))
        XCTAssertTrue(activeCopy.contains("stop the active turn"))
        let idleCopy = ChatGPTHandoff.confirmationBody(activeTurn: false)
        XCTAssertTrue(idleCopy.contains(":read-only"))
        XCTAssertFalse(idleCopy.contains("stop the active turn"))
    }

    func testChatGPTHandoffSessionEligibilityAndFailureNotices() {
        func sampleSession(harness: String = "codex", id: String = "019c-sess", profile: String? = nil) -> SessionSummary {
            SessionSummary(harness: harness, id: id, cwd: "/tmp/p", title: "Fix bug", updatedAt: 1_700_000_000_000, profile: profile)
        }

        XCTAssertTrue(ChatGPTHandoff.isEligible(session: sampleSession(), isRemote: false, isAppInstalled: { true }))
        XCTAssertTrue(ChatGPTHandoff.isEligible(session: sampleSession(profile: "default"), isRemote: false, isAppInstalled: { true }))
        XCTAssertFalse(ChatGPTHandoff.isEligible(session: sampleSession(), isRemote: true, isAppInstalled: { true }))
        XCTAssertFalse(ChatGPTHandoff.isEligible(session: sampleSession(harness: "claude-code"), isRemote: false, isAppInstalled: { true }))
        XCTAssertFalse(ChatGPTHandoff.isEligible(session: sampleSession(profile: "work"), isRemote: false, isAppInstalled: { true }))
        XCTAssertFalse(ChatGPTHandoff.isEligible(session: sampleSession(id: "../bad"), isRemote: false, isAppInstalled: { true }))
        XCTAssertFalse(ChatGPTHandoff.isEligible(session: sampleSession(), isRemote: false, isAppInstalled: { false }))

        let verifyFail = CodexHandoffError.rejected(
            status: 502,
            message: "Verification failed.",
            code: "codex_handoff_verify_failed",
            permissionChanged: true
        )
        let notice = ChatGPTHandoff.failureNotice(for: verifyFail, fallbackReason: "", afterClosingTerminal: true)
        XCTAssertTrue(notice.contains(":read-only"))
        XCTAssertTrue(notice.contains("retry from session history"))
        XCTAssertLessThan(
            notice.range(of: "retry from session history")!.upperBound,
            notice.range(of: "Verification failed.")!.lowerBound,
            "critical :read-only & retry guidance must precede error detail for 2-line PageNotice (#7348)"
        )

        let timeoutNotice = ChatGPTHandoff.failureNotice(
            for: URLError(.timedOut),
            fallbackReason: "无法连接服务：The request timed out.",
            afterClosingTerminal: true
        )
        XCTAssertTrue(timeoutNotice.contains(":read-only"))
        XCTAssertTrue(timeoutNotice.contains("retry from session history"))
        XCTAssertLessThan(
            timeoutNotice.range(of: "retry from session history")!.upperBound,
            timeoutNotice.range(of: "The request timed out.")!.lowerBound
        )

        let oldDaemon = ChatGPTHandoff.failureNotice(for: CodexHandoffError.unsupportedDaemon, fallbackReason: "", afterClosingTerminal: false)
        XCTAssertTrue(oldDaemon.contains("daemon"))
    }

    func testPrepareCodexChatGPTHandoffClientContract() async throws {
        final class StubTransport: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            private let handler: (URLRequest) throws -> (Data, Int, String)
            private var _requests: [URLRequest] = []
            var requests: [URLRequest] { lock.withLock { _requests } }

            init(_ handler: @escaping (URLRequest) throws -> (Data, Int, String)) {
                self.handler = handler
            }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let (data, status, contentType) = try lock.withLock {
                    _requests.append(request)
                    return try handler(request)
                }
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": contentType]
                )!
                return (data, resp)
            }
        }

        // 1) Remote client must refuse locally with zero network calls.
        let remoteTransport = StubTransport { _ in
            XCTFail("Remote node client must never call handoff-chatgpt")
            return (Data(), 200, "application/json")
        }
        let remoteClient = DaemonClient(port: 4711, transport: remoteTransport).onNode("peer-1")
        do {
            _ = try await remoteClient.prepareCodexChatGPTHandoff(sessionId: "019c-abc")
            XCTFail("Expected remoteNotAllowed")
        } catch let error as CodexHandoffError {
            XCTAssertEqual(error, .remoteNotAllowed)
        }
        XCTAssertTrue(remoteTransport.requests.isEmpty)

        // 2) 200 success decodes full CodexHandoffResult and sets extended timeout (>= 60s).
        let okTransport = StubTransport { req in
            XCTAssertEqual(req.httpMethod, "POST")
            XCTAssertEqual(req.url?.path, "/sessions/codex/019c-abc/handoff-chatgpt")
            XCTAssertEqual(req.timeoutInterval, DaemonClient.codexHandoffTimeout)
            return (Data(#"{"ok":true,"threadId":"019c-abc","status":"converted","permissionChanged":true,"profile":":read-only","approvalPolicy":"on-request"}"#.utf8), 200, "application/json")
        }
        let okResult = try await DaemonClient(port: 4711, transport: okTransport).prepareCodexChatGPTHandoff(sessionId: " 019c-abc ")
        XCTAssertTrue(okResult.ok)
        XCTAssertEqual(okResult.threadId, "019c-abc")
        XCTAssertEqual(okResult.status, "converted")
        XCTAssertTrue(okResult.permissionChanged)
        XCTAssertEqual(okResult.profile, ":read-only")
        XCTAssertEqual(okResult.approvalPolicy, "on-request")

        // 2b) 200 with ok=false, mismatched threadId, unknown status, contradictory converted/compatible fields, or malformed JSON throws invalidResponse (#7315, #7336).
        for badBody in [
            #"{"ok":false,"threadId":"019c-abc","status":"converted","permissionChanged":true,"profile":":read-only","approvalPolicy":"on-request"}"#,
            #"{"ok":true,"threadId":"other-thread","status":"converted","permissionChanged":true,"profile":":read-only","approvalPolicy":"on-request"}"#,
            #"{"ok":true,"threadId":"019c-abc","status":"unexpected","permissionChanged":false}"#,
            #"{"ok":true,"threadId":"019c-abc","status":"converted","permissionChanged":false,"profile":":workspace","approvalPolicy":"never"}"#,
            #"{"ok":true,"threadId":"019c-abc","status":"converted","permissionChanged":true,"profile":":workspace","approvalPolicy":"on-request"}"#,
            #"{"ok":true,"threadId":"019c-abc","status":"already_compatible","permissionChanged":true}"#,
            #"not-json"#,
        ] {
            let badTransport = StubTransport { _ in (Data(badBody.utf8), 200, "application/json") }
            do {
                _ = try await DaemonClient(port: 4711, transport: badTransport).prepareCodexChatGPTHandoff(sessionId: "019c-abc")
                XCTFail("Expected invalidResponse for \(badBody)")
            } catch let error as CodexHandoffError {
                XCTAssertEqual(error, .invalidResponse)
            }
        }

        // 2b-2) Non-2xx with missing permissionChanged or broken non-JSON body reports unknown status (:read-only warning, #7336).
        for (body, contentType) in [
            (#"{"error":"no reply","code":"codex_handoff_verify_failed"}"#, "application/json"),
            ("invalid", "text/plain"),
        ] {
            let incompleteTransport = StubTransport { _ in (Data(body.utf8), 502, contentType) }
            do {
                _ = try await DaemonClient(port: 4711, transport: incompleteTransport).prepareCodexChatGPTHandoff(sessionId: "019c-abc")
                XCTFail("Expected rejected with nil permissionChanged")
            } catch let error as CodexHandoffError {
                if case .rejected(let status, _, _, let permChanged) = error {
                    XCTAssertEqual(status, 502)
                    XCTAssertNil(permChanged)
                } else {
                    XCTFail("Unexpected error \(error)")
                }
                let notice = ChatGPTHandoff.failureNotice(for: error, fallbackReason: "", afterClosingTerminal: true)
                XCTAssertTrue(notice.contains("status unknown"))
                XCTAssertTrue(notice.contains(":read-only"))
            }
        }

        // 2c) Timeout is never auto-retried and produces unknown-status read-only notice (#7315).
        let timeoutTransport = StubTransport { _ in throw URLError(.timedOut) }
        do {
            _ = try await DaemonClient(port: 4711, transport: timeoutTransport).prepareCodexChatGPTHandoff(sessionId: "019c-abc")
            XCTFail("Expected timeout error")
        } catch {
            let notice = ChatGPTHandoff.failureNotice(for: error, fallbackReason: error.localizedDescription, afterClosingTerminal: true)
            XCTAssertTrue(notice.contains("status unknown"))
            XCTAssertTrue(notice.contains(":read-only"))
            XCTAssertTrue(notice.contains("retry"))
        }
        XCTAssertEqual(timeoutTransport.requests.count, 1, "POST handoff-chatgpt must never auto-retry on timeout")

        // 3) 502 error preserves code and permissionChanged=true.
        let errTransport = StubTransport { _ in
            (Data(#"{"error":"Resume verification failed.","code":"codex_handoff_verify_failed","permissionChanged":true}"#.utf8), 502, "application/json")
        }
        do {
            _ = try await DaemonClient(port: 4711, transport: errTransport).prepareCodexChatGPTHandoff(sessionId: "019c-abc")
            XCTFail("Expected rejected error")
        } catch let error as CodexHandoffError {
            XCTAssertEqual(error, .rejected(status: 502, message: "Resume verification failed.", code: "codex_handoff_verify_failed", permissionChanged: true))
        }

        // 4) Older daemon plain 404 maps to unsupportedDaemon; JSON 404 with code=no_such_session preserves rejected.
        let oldTransport = StubTransport { _ in (Data("404 Not Found".utf8), 404, "text/plain") }
        do {
            _ = try await DaemonClient(port: 4711, transport: oldTransport).prepareCodexChatGPTHandoff(sessionId: "019c-abc")
            XCTFail("Expected unsupportedDaemon")
        } catch let error as CodexHandoffError {
            XCTAssertEqual(error, .unsupportedDaemon)
        }

        let missingSessionTransport = StubTransport { _ in
            (Data(#"{"error":"未找到该 Codex 会话记录。","code":"no_such_session","permissionChanged":false}"#.utf8), 404, "application/json")
        }
        do {
            _ = try await DaemonClient(port: 4711, transport: missingSessionTransport).prepareCodexChatGPTHandoff(sessionId: "019c-missing")
            XCTFail("Expected rejected no_such_session")
        } catch let error as CodexHandoffError {
            XCTAssertEqual(error, .rejected(status: 404, message: "未找到该 Codex 会话记录。", code: "no_such_session", permissionChanged: false))
        }
    }
}
