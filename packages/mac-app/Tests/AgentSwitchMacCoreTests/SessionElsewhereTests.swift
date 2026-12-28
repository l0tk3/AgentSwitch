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

        XCTAssertEqual(transport.recorded[0].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42?wait=1")
        XCTAssertEqual(transport.recorded[1].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42?transcript=1&wait=1")
        XCTAssertEqual(transport.recorded[2].url?.absoluteString, "http://127.0.0.1:1/terminals/t-42")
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

        XCTAssertTrue(ChatGPTHandoff.needsConfirmation(status: "working"))
        XCTAssertTrue(ChatGPTHandoff.needsConfirmation(status: "waiting"))
        XCTAssertFalse(ChatGPTHandoff.needsConfirmation(status: "idle"))
        XCTAssertFalse(ChatGPTHandoff.needsConfirmation(status: "exited"))
    }
}
