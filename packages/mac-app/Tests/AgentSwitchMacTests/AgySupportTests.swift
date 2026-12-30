import XCTest
@testable import AgentSwitchMac
@testable import AgentSwitchMacCore

/// P0 agy support fixes (#5081): lone Default API-key `profileModels` and hiding `Fork` on `elsewhere` for `agy` / `opencode`.
@MainActor
final class AgySupportTests: XCTestCase {
    private actor StubService: HTTPTransport {
        let respond: @Sendable (URLRequest) -> (Int, String)
        init(_ respond: @escaping @Sendable (URLRequest) -> (Int, String)) { self.respond = respond }
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (status, body) = respond(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testLoneDefaultProfileWithApiKeyUsesProfileModels() {
        let client = DaemonClient(port: 1, transport: StubService { _ in (200, "{}") })
        let model = TerminalsModel(client: { client }, defaults: nil)
        let googleModels = [TerminalModelOption(id: "gemini-3-pro", name: "Gemini 3 Pro")]
        let keyModels = [TerminalModelOption(id: "gemini-2.5-pro", name: "Gemini 2.5 Pro", efforts: ["low", "high"])]
        model.take(TerminalList(
            terminals: [],
            agents: ["agy"],
            models: ["agy": googleModels],
            defaults: ["agy": "gemini-3-pro"],
            profileModels: ["agy": ["default": .init(models: keyModels, default: "gemini-2.5-pro")]]
        ))
        model.pickedAgent = "agy"

        XCTAssertNil(model.pickedProfile, "lone default profile does not need a profile picker")
        XCTAssertEqual(model.offeredModels.map(\.id), ["gemini-2.5-pro"])
        XCTAssertEqual(model.offeredDefault, "gemini-2.5-pro")
    }

    func testElsewhereHidesForkForAgyAndOpencodeButKeepsForkForClaude() async throws {
        let client = DaemonClient(port: 1, transport: StubService { req in
            if req.httpMethod == "POST", req.url?.path == "/terminals/resume" {
                return (409, #"{"elsewhere":{"app":"Antigravity","pid":123}}"#)
            }
            return (200, "{}")
        })

        for harness in ["agy", "opencode", "claude-code"] {
            let model = TerminalsModel(client: { client }, defaults: nil)
            defer { model.stop() }
            let session = SessionSummary(harness: harness, id: "s1", cwd: "/tmp/demo", title: "Demo", updatedAt: 1)
            model.resume(session)
            for _ in 0..<200 {
                if model.readOnlyPanes[1] != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertNil(model.sheet, "409 elsewhere must open read-only live view instead of blocking modal (#6312)")
            let ro = try XCTUnwrap(model.readOnlyPanes[1], "expected read-only live view for \(harness)")
            XCTAssertEqual(ro.state.appName, "Antigravity")
            if harness == "claude-code" {
                XCTAssertTrue(ro.state.canFork, "claude-code should keep Fork enabled")
            } else {
                XCTAssertFalse(ro.state.canFork, "\(harness) does not support --fork and should hide Fork")
            }
        }
    }

    func testContinueAsEnabledForAgyTerminalsInBatchAndRoom() async throws {
        let profilesJSON = #"{"agents":{"agy":{"current":"default","creatable":true,"profiles":[{"id":"default","name":"Default","kind":"subscription","createdAt":0},{"id":"p2","name":"Work Key","kind":"api","createdAt":1}]}}}"#
        let client = DaemonClient(port: 1, transport: StubService { req in
            if req.url?.path == "/profiles" { return (200, profilesJSON) }
            return (200, "{}")
        })

        let t = TerminalInfo(id: "t-agy", harness: "agy", cwd: "/tmp/demo", name: "demo", status: "idle", agentSessionId: "s-agy")
        let tm = TerminalsModel(client: { client }, defaults: nil)
        tm.take(TerminalList(terminals: [t], agents: ["agy"]))
        await tm.refreshProfiles()
        tm.startSelecting(t)
        let batch = try XCTUnwrap(tm.pickedContinuable)
        XCTAssertEqual(batch.harness, "agy")
        XCTAssertEqual(batch.profiles.map(\.id), ["default", "p2"])

        let rm = RoomsModel()
        rm.client = { client }
        rm.loadProfiles()
        for _ in 0..<200 {
            if rm.profiles["agy"] != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(rm.continueChoices(t).map(\.id), ["p2"])
    }

    func testTerminalRewindIncludesAgyAndExcludesGrok() async throws {
        XCTAssertTrue(TerminalRewind.agents.contains("agy"))
        XCTAssertFalse(TerminalRewind.agents.contains("grok"))
        for expected in ["claude-code", "codex", "pi", "opencode", "agy"] {
            XCTAssertTrue(TerminalRewind.agents.contains(expected), "expected \(expected) in TerminalRewind.agents")
        }

        let client = DaemonClient(port: 1, transport: StubService { req in
            if req.httpMethod == "GET", req.url?.path == "/terminals/t-agy/rewind" {
                return (200, #"{"agent":"agy","files":false,"points":[{"id":"u1","text":"First prompt","kind":"you","at":1000}]}"#)
            }
            return (200, "{}")
        })
        let t = TerminalInfo(id: "t-agy", harness: "agy", cwd: "/tmp/demo", name: "demo", status: "idle", agentSessionId: "s-agy")
        let model = TerminalsModel(client: { client }, defaults: nil)
        model.startRewind(t)
        for _ in 0..<200 {
            if model.rewinding?.points != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let rewind = try XCTUnwrap(model.rewinding)
        XCTAssertEqual(rewind.points?.files, false)
        XCTAssertEqual(rewind.picked, "u1")
        XCTAssertNil(rewind.problem)
    }
}
