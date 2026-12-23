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
            let session = SessionSummary(harness: harness, id: "s1", cwd: "/tmp/demo", title: "Demo", updatedAt: 1)
            model.resume(session)
            for _ in 0..<200 {
                if model.sheet != nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let sheet = try XCTUnwrap(model.sheet, "expected elsewhere sheet for \(harness)")
            if harness == "claude-code" {
                XCTAssertEqual(sheet.confirm, "Fork")
                XCTAssertFalse(sheet.told)
            } else {
                XCTAssertEqual(sheet.confirm, "OK")
                XCTAssertTrue(sheet.told, "\(harness) does not support --fork and should not show Fork")
                XCTAssertFalse(sheet.body.contains("分支"))
            }
            model.answerSheet(ok: false)
        }
    }
}
