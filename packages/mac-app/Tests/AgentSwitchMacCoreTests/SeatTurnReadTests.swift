import XCTest
@testable import AgentSwitchMacCore

/// A member just seated has an id for its session and no record yet (lead #4445).
final class SeatTurnReadTests: XCTestCase {
    private func read(_ read: inout SeatTurnRead, _ status: Int, _ body: String) async {
        let stub = StubTransport { _ in (status, body) }
        do { read.took(try await DaemonClient(port: 1, transport: stub).sessionRecord(harness: "claude-code", id: "s1")) } catch { read.failed(error, reading: true) }
    }

    private let gone = #"{"error":"no such session"}"#
    private let said = #"{"session":{"harness":"claude-code","id":"s1","cwd":"/tmp","title":"t","updatedAt":1,"startedAt":1},"items":[],"more":false,"cursor":0,"rev":"r1"}"#

    func testNothingSaidYetIsNoFaultAndGivesWayToTheTurn() async {
        var turn = SeatTurnRead()
        await read(&turn, 404, gone)
        XCTAssertNil(turn.problem)
        XCTAssertTrue(turn.nothingYet)
        await read(&turn, 200, said)
        XCTAssertEqual(turn.record?.rev, "r1")
        XCTAssertFalse(turn.nothingYet)
        // Read once and gone since: what was read stays; it is not said to have done nothing.
        await read(&turn, 404, gone)
        XCTAssertEqual(turn.record?.rev, "r1")
        XCTAssertFalse(turn.nothingYet)
        XCTAssertNil(turn.problem)
        XCTAssertEqual(turn.stale, "刷新失败，显示的是上次读到的：服务返回 404：no such session")
        // Its terminal gone is said beside what was read too, and a read that succeeds takes the words away.
        turn.failed(DaemonError.http(status: 500, message: "broken"), reading: false)
        XCTAssertEqual(turn.stale, "刷新失败，显示的是上次读到的：服务返回 500：broken")
        await read(&turn, 200, said)
        XCTAssertNil(turn.stale)
    }

    func testAnotherSessionInItsTerminalLeavesTheOthersTurn() async {
        var turn = SeatTurnRead()
        turn.turn(to: "s1")
        await read(&turn, 200, said)
        turn.turn(to: "s1")
        XCTAssertEqual(turn.record?.rev, "r1")
        // A /clear: the new session has nothing said in it, which is no failed refresh of the old one.
        turn.turn(to: "s2")
        XCTAssertNil(turn.record)
        await read(&turn, 404, gone)
        XCTAssertTrue(turn.nothingYet)
        XCTAssertNil(turn.stale)
    }

    func testAnyOtherRefusalIsSaid() async {
        for (status, body) in [(500, #"{"error":"broken"}"#), (404, #"{"error":"unknown harness"}"#), (404, "404 Not Found"), (400, gone)] {
            var turn = SeatTurnRead()
            await read(&turn, 404, gone)
            await read(&turn, status, body)
            XCTAssertNotNil(turn.problem, body)
            XCTAssertFalse(turn.nothingYet, body)
        }
        // The terminal gone, in whatever words, is not a session that has not begun.
        var turn = SeatTurnRead()
        turn.failed(DaemonError.http(status: 404, message: "no such session"), reading: false)
        XCTAssertNotNil(turn.problem)
    }
}
