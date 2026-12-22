import XCTest
@testable import AgentSwitchMacCore

final class RoomTextFilesTests: XCTestCase {
    func testPicturesAnywhereAndLinkedFiles() {
        let text = """
        截图在 `shots/login.png`，全图 /Users/me/web/out/full.jpg。
        ![图表](out/chart.png) 和 [报告](docs/report.pdf)，还有 src/app.ts 改了。
        网页 https://example.com/a.png 不算，~/x.png 也不算。（./b.png）
        """
        XCTAssertEqual(RoomTextFiles.paths(in: text, cwd: "/Users/me/web"), [
            "/Users/me/web/out/chart.png", "/Users/me/web/docs/report.pdf",
            "/Users/me/web/shots/login.png", "/Users/me/web/out/full.jpg", "/Users/me/web/b.png",
        ])
    }

    func testWithoutAFolderOnlyWholePaths() {
        XCTAssertEqual(RoomTextFiles.paths(in: "a.png /tmp/b.png", cwd: nil), ["/tmp/b.png"])
    }

    func testDotsAndRepeats() {
        XCTAssertEqual(RoomTextFiles.paths(in: "../up.png a/../c.png c.png ../../../x.png", cwd: "/w/p"), ["/w/up.png", "/w/p/c.png"])
    }

    /// Review #4212: a picture named in a message's words is paged to at its message, with who sent it; each is there
    /// once, in the order the messages stand; nothing of a deleted one.
    func testPicturesToPageThroughAreThoseShown() throws {
        let head = try JSONDecoder().decode(Room.Head.self, from: Data(#"{"id":"r","name":"r","topic":"","paused":false,"lastSeq":5,"readSeq":5}"#.utf8))
        let seat = try JSONDecoder().decode(RoomSeat.self, from: Data(#"{"handle":"b","card":{"agent":"codex","name":"b","cwd":"/w/p"}}"#.utf8))
        let messages = [
            RoomMessage(seq: 1, from: "a", text: "", files: ["/a.png", "/x.pdf"]),
            RoomMessage(seq: 2, from: "b", text: "![](out/b.png) /extra.png", topic: 1),
            RoomMessage(seq: 3, from: "a", text: "/gone.png", files: ["/deleted.png"], deleted: true, topic: 1),
            RoomMessage(seq: 4, from: "a", text: "out/unknown.png /a.png", files: ["/c.png", "/a.png"], topic: 1),
        ]
        let all = RoomTextFiles.pictures(shownBy: messages, in: Room(room: head, seats: [seat], messages: messages))
        XCTAssertEqual(all.map(\.path), ["/a.png", "/w/p/out/b.png", "/extra.png", "/c.png"])
        XCTAssertEqual(all.map(\.message.seq), [1, 2, 2, 4])
        XCTAssertEqual(all.map(\.message.from), ["a", "b", "b", "a"])
    }
}
