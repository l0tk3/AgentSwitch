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
}
