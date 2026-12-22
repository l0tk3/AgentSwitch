import XCTest
@testable import AgentSwitchKit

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

    /// Lead #4225, review #4343: what is paged through is what is shown under the messages, in their order — pictures
    /// named in words too, each read from its writer's folder; one sent again once, a deleted message's not.
    func testThePicturesNamedInWordsArePagedThrough() {
        let messages = [
            RoomMessage(seq: 11, from: "alpha", text: "![](/w/first.png)", at: 1),
            RoomMessage(seq: 23, from: "beta", text: "see shots/b.jpg and notes.md", at: 2, topic: 11),
            RoomMessage(seq: 24, from: "beta", text: "/w/gone.png", at: 3, deleted: true, topic: 11),
            RoomMessage(seq: 32, from: "alpha", text: "again /w/first.png", at: 4, files: ["/w/end.png"], topic: 11),
        ]
        let folders = ["alpha": "/w", "beta": "/b"]
        XCTAssertEqual(RoomTextFiles.shown(under: messages[3], cwd: "/w"), ["/w/end.png", "/w/first.png"])
        XCTAssertEqual(RoomTextFiles.shown(under: messages[2], cwd: "/b"), [])
        for (tapped, message, start) in [("/w/first.png", 0, 0), ("/b/shots/b.jpg", 1, 1), ("/w/end.png", 3, 2)] {
            let set = RoomPictureSet.of(messages, tapped: tapped, in: messages[message], cwd: { folders[$0] })
            XCTAssertEqual(set.items.map(\.path), ["/w/first.png", "/b/shots/b.jpg", "/w/end.png"])
            XCTAssertEqual(set.items.map(\.from), ["alpha", "beta", "alpha"])
            XCTAssertEqual(set.start, start)
        }
        let again = RoomPictureSet.of(messages, tapped: "/w/first.png", in: messages[3], cwd: { folders[$0] })
        XCTAssertEqual(again.items.map(\.seq), [32, 23, 32], "the one tapped, on its one page")
    }
}
