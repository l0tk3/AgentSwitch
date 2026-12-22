import XCTest
@testable import AgentSwitchMacCore

/// The rooms' own settings (user #2286, lead #2291): when a member Claude's safeguard flagged goes back, read and set on
/// this Mac and through a node; a word not known yet is the service's default.
final class RoomSettingsTests: XCTestCase {
    func testReadAndSet() async throws {
        let transport = StubTransport { request in
            (200, request.httpMethod == "PUT" ? #"{"safeguardRewind":"fallback"}"# : #"{"safeguardRewind":"stop"}"#)
        }
        let here = DaemonClient(port: 4711, transport: transport)
        let read = try await here.roomSettings()
        XCTAssertEqual(read, RoomSettings(safeguardRewind: .stop))
        let set = try await here.setRoomSettings(safeguardRewind: .fallback)
        XCTAssertEqual(set.safeguardRewind, .fallback)
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, ["GET /rooms/settings", "PUT /rooms/settings"])
        let put = try JSONSerialization.jsonObject(with: transport.requests[1].httpBody!) as! NSDictionary
        XCTAssertEqual(put, ["safeguardRewind": "fallback"])
    }

    func testAnotherNodesAreItsOwn() async throws {
        let transport = StubTransport { _ in (200, #"{"safeguardRewind":"stop"}"#) }
        let there = DaemonClient(port: 4711, transport: transport).onNode("mini")
        _ = try await there.roomSettings()
        _ = try await there.setRoomSettings(safeguardRewind: .stop)
        XCTAssertEqual(transport.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }, ["GET /nodes/mini/rooms/settings", "PUT /nodes/mini/rooms/settings"])
    }

    /// Wait for Unsent Text (lead #4153): read when the service has it, nil from one before it; set alone.
    func testWaitForUnsentTextIsReadAndSetAlone() async throws {
        XCTAssertEqual(try JSONDecoder().decode(RoomSettings.self, from: Data(#"{"safeguardRewind":"stop","holdForDraft":false}"#.utf8)).holdForDraft, false)
        XCTAssertEqual(try JSONDecoder().decode(RoomSettings.self, from: Data(#"{"holdForDraft":true}"#.utf8)).holdForDraft, true)
        XCTAssertNil(try JSONDecoder().decode(RoomSettings.self, from: Data(#"{"safeguardRewind":"stop"}"#.utf8)).holdForDraft)
        XCTAssertNil(try JSONDecoder().decode(RoomSettings.self, from: Data(#"{"holdForDraft":"yes"}"#.utf8)).holdForDraft)
        let transport = StubTransport { _ in (200, #"{"safeguardRewind":"fallback","holdForDraft":false}"#) }
        let set = try await DaemonClient(port: 4711, transport: transport).setRoomSettings(holdForDraft: false)
        XCTAssertEqual(set, RoomSettings(safeguardRewind: .fallback, holdForDraft: false))
        let put = try JSONSerialization.jsonObject(with: transport.requests[0].httpBody!) as! NSDictionary
        XCTAssertEqual(put, ["holdForDraft": false], "only the field changed: nothing else written back")
        XCTAssertEqual(transport.requests[0].httpMethod, "PUT")
    }

    func testAWordNotKnownIsTheDefault() throws {
        XCTAssertEqual(try JSONDecoder().decode(RoomSettings.self, from: Data(#"{"safeguardRewind":"later"}"#.utf8)).safeguardRewind, .stop)
        XCTAssertEqual(try JSONDecoder().decode(RoomSettings.self, from: Data("{}".utf8)).safeguardRewind, .stop)
    }

    func testAServiceFromBeforeSaysSo() async {
        let transport = StubTransport { _ in (404, #"{"error":"not found"}"#) }
        do {
            _ = try await DaemonClient(port: 4711, transport: transport).roomSettings()
            XCTFail("a 404 is not settings")
        } catch {}
    }
}
