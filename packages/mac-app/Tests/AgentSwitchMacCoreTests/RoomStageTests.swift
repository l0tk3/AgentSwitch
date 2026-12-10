import XCTest
@testable import AgentSwitchMacCore

/// A room's stage (user #368): read with the room, an odd item left out, who put each up said. Made-up names only.
final class RoomStageTests: XCTestCase {
    func testStageReadWithTheRoom() throws {
        let json = #"""
        {"room":{"id":"r1","name":"Release","topic":"","paused":false,"lastSeq":0,"readSeq":0},"seats":[],"messages":[],
         "stage":[{"id":"s1","kind":"tab","by":"alpha","at":1,"title":"Orders","handle":"alpha","terminal":"t1","browser":"work","tab":"b7","url":"https://x.example"},
                  {"id":"s2","kind":"file","by":"you","at":2,"title":"plan.md","path":"plan.md"},
                  {"id":"s3","kind":"hologram","by":"you","at":3,"title":"?"}]}
        """#
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        XCTAssertEqual(room.stage.map(\.id), ["s1", "s2"])
        XCTAssertEqual(room.stage[0].browser, "work")
        XCTAssertEqual(room.stage[0].whoPut, "@alpha 放上台")
        XCTAssertEqual(room.stage[1].whoPut, "你放上台")
        let none = try JSONDecoder().decode(Room.self, from: Data(#"{"room":{"id":"r1","name":"R","topic":"","paused":false,"lastSeq":0,"readSeq":0},"seats":[],"messages":[]}"#.utf8))
        XCTAssertTrue(none.stage.isEmpty)
    }
}
