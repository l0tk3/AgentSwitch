import XCTest
@testable import AgentSwitchMacCore

/// The island's rooms (user #338, #340): a room's message for you is shown by itself for a few seconds, with its own
/// tone; not when that room is on screen; rooms that are the user's keep the island up. Made-up names only.
final class LiveRoomsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func room(seq: Int, toYou: Bool, at: Date, working: Int = 0, unread: Int = 1) -> LiveSnapshot.RoomLine {
        .init(id: "r1", name: "Launch", unread: unread, forYou: toYou, working: working, last: .init(seq: seq, from: "beta", text: "done", at: at, toYou: toYou))
    }

    func testMessageForYouShownByItself() {
        var p = LivePresenter()
        p.receive(LiveSnapshot(rows: [], now: t0, rooms: [room(seq: 1, toYou: false, at: t0 - 100, working: 1)]), at: t0)
        let cue = p.receive(LiveSnapshot(rows: [], now: t0 + 1, rooms: [room(seq: 2, toYou: true, at: t0 + 1, working: 1)]), at: t0 + 1)
        XCTAssertEqual(cue, .message)
        XCTAssertEqual(p.opener, .message)
        XCTAssertEqual(p.message?.last?.seq, 2)
        XCTAssertEqual(p.trail, .chat(unread: 1))
        p.tick(t0 + 1 + LivePresenter.messageShown + 0.1)
        XCTAssertNil(p.message)
        XCTAssertNil(p.opener)
    }

    func testNotForTheRoomOnScreenNorAnotherSessions() {
        var p = LivePresenter()
        p.receive(LiveSnapshot(rows: [], now: t0, rooms: [room(seq: 1, toYou: false, at: t0 - 100)]), at: t0)
        XCTAssertNil(p.receive(LiveSnapshot(rows: [], now: t0 + 1, rooms: [room(seq: 2, toYou: true, at: t0 + 1)]), at: t0 + 1, watchingRooms: ["r1"]))
        XCTAssertNil(p.receive(LiveSnapshot(rows: [], now: t0 + 2, rooms: [room(seq: 3, toYou: false, at: t0 + 2)]), at: t0 + 2))
        XCTAssertNil(p.message)
    }

    func testRoomsThatAreTheUsersKeepItUp() {
        var p = LivePresenter()
        p.receive(LiveSnapshot(rows: [], now: t0, rooms: [room(seq: 1, toYou: false, at: t0 - 100)]), at: t0)
        XCTAssertFalse(p.visible)
        p.receive(LiveSnapshot(rows: [], now: t0, rooms: [room(seq: 1, toYou: true, at: t0 - 100)]), at: t0)
        XCTAssertTrue(p.visible)
        p.receive(LiveSnapshot(rows: [], now: t0 + LiveSnapshot.RoomLine.forYouFor + 200, rooms: [room(seq: 1, toYou: true, at: t0 - 100)]), at: t0 + LiveSnapshot.RoomLine.forYouFor + 200)
        XCTAssertFalse(p.visible)
    }

    func testDecodesRoomsAndSeats() throws {
        let json = #"{"rows":[{"kind":"terminal","id":"t1","title":"x","step":"s","startedAt":1,"needsYou":false,"seat":{"room":"r1","roomName":"Launch","handle":"alpha","face":{"rows":[".....",".....",".....",".....","....."],"color":1}}}],"running":1,"waiting":0,"ended":[],"now":1000,"rooms":[{"id":"r1","name":"Launch","unread":2,"forYou":true,"questions":1,"working":1,"last":{"seq":5,"from":"beta","text":"hi","at":900,"toYou":true},"faces":[{"handle":"beta","working":true}]}]}"#
        let s = try JSONDecoder().decode(LiveSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(s.rows.first?.seat?.handle, "alpha")
        XCTAssertEqual(s.rooms.first?.questions, 1)
        XCTAssertEqual(s.rooms.first?.last?.toYou, true)
        XCTAssertEqual(s.rooms.first?.faces.first?.working, true)
    }
}

final class SeatCompactingTests: XCTestCase {
    func testCompactingSaidInPlaceOfWorking() throws {
        let json = #"{"handle":"alpha","kind":"session","joinedAt":1,"state":"busy","compacting":true}"#
        XCTAssertEqual(try JSONDecoder().decode(RoomSeat.self, from: Data(json.utf8)).stateSays, "Compacting")
        let plain = #"{"handle":"alpha","kind":"session","joinedAt":1,"state":"busy"}"#
        XCTAssertEqual(try JSONDecoder().decode(RoomSeat.self, from: Data(plain.utf8)).stateSays, "Busy")
    }

    func testFailedAndRetrying() throws {
        let failed = #"{"handle":"alpha","kind":"session","joinedAt":1,"state":"idle","failed":{"at":5,"line":"API Error: Connection error."}}"#
        let seat = try JSONDecoder().decode(RoomSeat.self, from: Data(failed.utf8))
        XCTAssertEqual(seat.failed?.line, "API Error: Connection error.")
        XCTAssertEqual(seat.stateSays, "Failed")
        let retrying = #"{"handle":"alpha","kind":"session","joinedAt":1,"state":"busy","retrying":{"text":"Waiting for API","retryAt":null,"attempt":"2/10"}}"#
        XCTAssertEqual(try JSONDecoder().decode(RoomSeat.self, from: Data(retrying.utf8)).stateSays, "Retrying")
    }
}
