import XCTest
@testable import AgentSwitchMacCore

/// Clear Messages (user #4555).
final class RoomClearTests: XCTestCase {
    private func client(_ status: Int, _ body: String) -> (DaemonClient, StubTransport) {
        let t = StubTransport { _ in (status, body) }
        return (DaemonClient(port: 4711, transport: t), t)
    }

    private func refusal(_ status: Int, _ body: String) async -> String? {
        do { try await client(status, body).0.clearRoom("r1", after: nil); return nil } catch { return RoomClear.why(error) }
    }

    func testAsksTheRoomsOwnRoute() async throws {
        let (api, t) = client(200, #"{"ok":true,"cleared":{"at":1766406000000,"seq":40}}"#)
        let upTo = try await api.clearRoom("r 1", after: 12)
        XCTAssertEqual(upTo, RoomCleared(at: 1_766_406_000_000, seq: 40))
        let nothing = try await client(200, #"{"ok":true}"#).0.clearRoom("r1", after: nil)
        XCTAssertNil(nothing)
        XCTAssertEqual(t.requests.map(\.httpMethod), ["POST"])
        XCTAssertEqual(t.requests.first?.url?.absoluteString, "http://127.0.0.1:4711/rooms/r%201/clear")
        XCTAssertEqual(t.requests.first?.httpBody.map { String(decoding: $0, as: UTF8.self) }, #"{"after":12}"#)
        let (never, sent) = client(200, #"{"ok":true}"#)
        try await never.clearRoom("r1", after: nil)
        XCTAssertEqual(sent.requests.first?.httpBody.map { String(decoding: $0, as: UTF8.self) }, #"{"after":0}"#)
    }

    func testAnOlderServiceIsSaidToBeUpdatedFirst() async {
        let plain = await refusal(404, "404 Not Found"), relayed = await refusal(404, #"{"error":"not found"}"#)
        XCTAssertEqual(plain, RoomClear.tooOld)
        XCTAssertEqual(relayed, RoomClear.tooOld)
        // The room itself gone, or refused: in the service's words.
        let gone = await refusal(404, #"{"error":"no such room"}"#), no = await refusal(403, #"{"error":"只有用户能清空"}"#)
        XCTAssertEqual(gone?.contains("no such room"), true)
        XCTAssertEqual(no?.contains("只有用户能清空"), true)
        let busy = await refusal(409, #"{"error":"正在退回，等它完成再试"}"#)
        XCTAssertEqual(busy, "没有清空：正在退回，等它完成再试")
    }

    func testNoAnswerIsNotSaidToHaveFailed() async {
        let lost = await refusal(502, #"{"error":"node"}"#)
        XCTAssertEqual(lost, RoomClear.unsure)
        XCTAssertEqual(RoomClear.why(DaemonError.unreachable("x")), RoomClear.unsure)
    }

    func testEachClearingIsTakenOnceAndNeverBack() {
        var c = RoomClearings()
        XCTAssertFalse(c.take(nil, room: "a"))
        XCTAssertTrue(c.take(40, room: "a"))
        XCTAssertFalse(c.take(40, room: "a"))
        XCTAssertFalse(c.take(nil, room: "a"), "an answer from before the clearing")
        XCTAssertFalse(c.take(12, room: "a"))
        XCTAssertTrue(c.take(55, room: "a"), "cleared again")
        XCTAssertEqual(c.upTo("a"), 55)
        XCTAssertNil(c.upTo("b"))
        XCTAssertNil(c.upTo(nil))
    }

    func testWhatIsGone() {
        XCTAssertTrue(RoomClear.gone(40, 40))
        XCTAssertFalse(RoomClear.gone(41, 40))
        XCTAssertFalse(RoomClear.gone(nil, 40))
        XCTAssertFalse(RoomClear.gone(1, nil))
    }

    func testReadFromTheServiceAndLeftOutByAnOlderOne() throws {
        func room(_ more: String) throws -> Room {
            try JSONDecoder().decode(Room.self, from: Data(#"{"room":{"id":"r","name":"n","topic":"","paused":false,"lastSeq":41,"readSeq":40\#(more)},"seats":[],"messages":[]}"#.utf8))
        }
        XCTAssertEqual(try room(#","cleared":{"at":1766406000000,"seq":40}"#).room.clearedSeq, 40)
        XCTAssertNil(try room("").room.clearedSeq)
        func summary(_ more: String) throws -> RoomSummary { try JSONDecoder().decode(RoomSummary.self, from: Data(#"{"id":"r","name":"n"\#(more)}"#.utf8)) }
        XCTAssertEqual(try summary(#","cleared":{"at":1766406000000,"seq":40}"#).clearedSeq, 40)
        XCTAssertNil(try summary("").clearedSeq)
    }
}
