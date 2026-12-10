import XCTest
@testable import AgentSwitchMacCore

/// A room carried to another node (user #328): its archive's name, what an import says, and a seat brought along.
final class RoomCarryTests: XCTestCase {
    func testArchiveName() {
        XCTAssertEqual(RoomCarry.archiveName("Launch"), "Launch.agentswitch-room.zip")
        XCTAssertEqual(RoomCarry.archiveName("a/b: c"), "a b c.agentswitch-room.zip")
        XCTAssertEqual(RoomCarry.archiveName("  "), "room.agentswitch-room.zip")
    }

    private func imported(files: Int, missing: Int) throws -> DaemonClient.RoomImported {
        let json = #"{"room":{"id":"abc123","name":"Launch (2)","topic":"","paused":false,"members":2,"terminals":[],"unread":0,"forYou":false,"createdAt":0},"files":\#(files),"missing":\#(missing)}"#
        return try JSONDecoder().decode(DaemonClient.RoomImported.self, from: Data(json.utf8))
    }

    func testImportedSays() throws {
        let here = RoomCarry.imported(try imported(files: 3, missing: 1), at: nil)
        XCTAssertTrue(here.hasPrefix("已导入为新群“Launch (2)”，带了 3 个文件。"))
        XCTAssertTrue(here.contains("有 1 个附件"))
        XCTAssertFalse(here.contains("这里的群保持原样"))
        let moved = RoomCarry.imported(try imported(files: 0, missing: 0), at: "Studio")
        XCTAssertTrue(moved.hasPrefix("已搬到 Studio：新群“Launch (2)”。"))
        XCTAssertTrue(moved.hasSuffix("这里的群保持原样。"))
    }

    func testSeatBroughtAlong() throws {
        let json = #"{"handle":"alpha","kind":"session","terminal":null,"joinedAt":1,"addedBy":"you","canAdd":false,"byAgent":false,"left":null,"muted":false,"state":"exited","from":"Studio","card":{"agent":"codex","name":"alpha","cwd":"/w","node":"Studio"}}"#
        let seat = try JSONDecoder().decode(RoomSeat.self, from: Data(json.utf8))
        XCTAssertEqual(seat.from, "Studio")
        XCTAssertTrue(seat.waitsForSession)
        XCTAssertEqual(seat.card?.node, "Studio")
        let plain = try JSONDecoder().decode(RoomSeat.self, from: Data(json.replacingOccurrences(of: #""from":"Studio","#, with: "").utf8))
        XCTAssertFalse(plain.waitsForSession)
    }
}
