import XCTest
@testable import AgentSwitchMacCore

/// Settings › Dispatch remote-node support (#5053): optional `home` decoding, per-node folder shortening, and `/nodes/:id/dispatch/desk*` routing.
final class DispatchDeskTests: XCTestCase {
    private func decodeDesk(home: String? = nil, folder: String = "/Users/remote/AgentSwitch/Dispatch") throws -> DispatchDesk {
        let homeField = home.map { #","home":"\#($0)""# } ?? ""
        let json = #"{"settings":{"on":true,"agent":"claude-code","profile":null,"model":null,"mode":"bypass","maxStarted":8},"folder":"\#(folder)","instructions":"\#(folder)/AGENTS.md"\#(homeField),"room":"r1","terminal":null,"problem":null,"replacing":false}"#
        return try JSONDecoder().decode(DispatchDesk.self, from: Data(json.utf8))
    }

    func testShortFolderUsesDeskHomeThenNodeHomeAndNeverLocalHomeWhenUnknown() throws {
        let withHome = try decodeDesk(home: "/Users/remote", folder: "/Users/remote/AgentSwitch/Dispatch")
        XCTAssertEqual(withHome.shortFolder(nodeHome: "/Users/local"), "~/AgentSwitch/Dispatch")

        let withoutHome = try decodeDesk(home: nil, folder: "/Users/remote/AgentSwitch/Dispatch")
        XCTAssertEqual(withoutHome.shortFolder(nodeHome: "/Users/remote"), "~/AgentSwitch/Dispatch")
        // Unknown remote home: keep full remote path instead of wrongly substituting local home.
        XCTAssertEqual(withoutHome.shortFolder(nodeHome: nil), "/Users/remote/AgentSwitch/Dispatch")
    }

    func testHomeDerivedFromDefaultWorkdir() {
        XCTAssertEqual(DispatchDesk.home(fromDefaultWorkdir: "/Users/alice/AgentSwitch"), "/Users/alice")
        XCTAssertEqual(DispatchDesk.home(fromDefaultWorkdir: "/home/dev/AgentSwitch/"), "/home/dev")
        XCTAssertNil(DispatchDesk.home(fromDefaultWorkdir: nil))
        XCTAssertNil(DispatchDesk.home(fromDefaultWorkdir: ""))
        XCTAssertNil(DispatchDesk.home(fromDefaultWorkdir: "/"))
        XCTAssertNil(DispatchDesk.home(fromDefaultWorkdir: "relative/AgentSwitch"))
    }

    func testRemoteClientRoutesAllDispatchDeskEndpointsThroughNodePrefix() async throws {
        let deskJSON = #"{"settings":{"on":true,"agent":"codex","profile":"p1","model":"m1","mode":"auto","maxStarted":4},"folder":"/home/box/AgentSwitch/Dispatch","instructions":"/home/box/AgentSwitch/Dispatch/AGENTS.md","room":null,"terminal":null,"problem":null,"replacing":false}"#
        let transport = StubTransport { req in
            switch req.url?.path {
            case "/nodes/n2/dispatch/desk": return (200, deskJSON)
            case "/nodes/n2/dispatch/desk/instructions": return (200, #"{"path":"/home/box/AgentSwitch/Dispatch/AGENTS.md","text":"hello"}"#)
            case "/nodes/n2/dispatch/desk/replace": return (202, #"{"ok":true,"replacing":true}"#)
            default: return (404, #"{"error":"not found"}"#)
            }
        }
        let client = DaemonClient(port: 4711, transport: transport).onNode("n2", as: "dev-2")
        let desk = try await client.dispatchDesk()
        XCTAssertEqual(desk.settings.agent, "codex")
        _ = try await client.setDispatchDesk(desk.settings)
        let text = try await client.dispatchInstructions()
        XCTAssertEqual(text, "hello")
        try await client.setDispatchInstructions("updated")
        try await client.replaceDispatch()

        let calls = transport.requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" }
        XCTAssertEqual(calls, [
            "GET /nodes/n2/dispatch/desk",
            "PUT /nodes/n2/dispatch/desk",
            "GET /nodes/n2/dispatch/desk/instructions",
            "PUT /nodes/n2/dispatch/desk/instructions",
            "POST /nodes/n2/dispatch/desk/replace",
        ])
    }
}
