import XCTest
@testable import AgentSwitchKit

/// The rows a room's page draws (user #4245, lead #4253).
final class RoomDrawnTests: XCTestCase {
    private struct Row: Identifiable { let id: Int }
    private func rows(_ ids: ClosedRange<Int>) -> [Row] { ids.map(Row.init) }
    private func ids(_ drawn: RoomDrawn, _ all: [Row]) -> [Int] { all[drawn.range(in: all)].map(\.id) }

    func testTheLastOnesFirstAndMoreAbove() {
        let all = rows(1...1500)
        var drawn = RoomDrawn()
        XCTAssertEqual(ids(drawn, all), Array(1461...1500))
        drawn.above()
        XCTAssertEqual(ids(drawn, all), Array(1431...1500))
        XCTAssertEqual(ids(drawn, all + rows(1501...1501)).last, 1501, "a new one is drawn")
        XCTAssertEqual(ids(RoomDrawn(), rows(1...3)), [1, 2, 3])
        XCTAssertEqual(ids(RoomDrawn(), []), [])
    }

    /// Far up, only what is around it — not the 1381 down to the newest — whatever comes at the end or is read above.
    func testAJumpDrawsWhatIsAroundIt() {
        let all = rows(101...1500)
        var drawn = RoomDrawn()
        drawn.bring(220, in: all)
        XCTAssertEqual(ids(drawn, all), Array(190...250))
        XCTAssertEqual(ids(drawn, all + rows(1501...1502)), Array(190...250))
        XCTAssertEqual(ids(drawn, rows(1...100) + all), Array(190...250))
        drawn.above()
        XCTAssertEqual(ids(drawn, all), Array(160...250))
        drawn.below(in: all)
        XCTAssertEqual(ids(drawn, all), Array(160...280), "more below, the top where it was")
        drawn.newest()
        XCTAssertEqual(ids(drawn, all), Array(1461...1500))
    }

    func testDownToTheNewestFollowsItAgain() {
        let all = rows(1...300)
        var drawn = RoomDrawn()
        drawn.bring(200, in: all)
        XCTAssertEqual(ids(drawn, all), Array(170...230))
        for _ in 0..<3 { drawn.below(in: all) }
        XCTAssertNil(drawn.last)
        XCTAssertEqual(ids(drawn, all), Array(170...300))
        XCTAssertEqual(ids(drawn, rows(1...301)).last, 301)
    }

    func testAJumpNearTheEdgesAndWithinWhatIsDrawn() {
        let all = rows(1...300)
        var drawn = RoomDrawn()
        drawn.bring(290, in: all)
        XCTAssertEqual(drawn, RoomDrawn(), "drawn already, with enough around it")
        drawn.bring(245, in: all)
        XCTAssertNil(drawn.last, "the newest not much further: drawn to it")
        XCTAssertEqual(ids(drawn, all), Array(215...300))
        drawn.bring(5, in: all)
        XCTAssertEqual(ids(drawn, all), Array(1...35))
        drawn.bring(2, in: all)
        XCTAssertEqual(ids(drawn, all), Array(1...35))
        drawn.bring(30, in: all)
        XCTAssertEqual(ids(drawn, all), Array(1...60), "too near the lower edge: more around it")
        let before = drawn
        drawn.bring(999, in: all)
        XCTAssertEqual(drawn, before, "not there")
    }

    /// The page read anew without the last one drawn: up from the newest, not an empty page.
    func testTheLastDrawnGone() {
        var drawn = RoomDrawn()
        drawn.bring(200, in: rows(1...1500))
        XCTAssertEqual(ids(drawn, rows(1301...1500)).last, 1500)
    }
}
