import XCTest
@testable import AgentSwitchMacCore

/// A room message's tables drawn as tables (2026-12-02, user #191): where a table begins and ends.
final class RoomTablesTests: XCTestCase {
    func testAMessageWithoutATableIsTheOneTextItWas() {
        for text in ["hello", "a | b on one line", "\n两行\n\n中间空一行\n", "| a | b |\n| c | d |"] {
            XCTAssertEqual(RoomText.segments(text), [.text(text)], text)
        }
    }

    func testATableBetweenWordsAndTwoTables() {
        let text = "看这张表：\n\n| 家 | 结果 |\n|---|:--:|\n| agy | 通过 |\n| `pi` | **拦住** |\n\n然后第二张\n| x | y |\n| - | - |\n| 1 | 2 |\n结尾"
        XCTAssertEqual(RoomText.segments(text), [
            .text("看这张表："),
            .table(header: ["家", "结果"], rows: [["agy", "通过"], ["`pi`", "**拦住**"]]),
            .text("然后第二张"),
            .table(header: ["x", "y"], rows: [["1", "2"]]),
            .text("结尾"),
        ])
    }

    func testBarsInAFencedBlockAreNoTable() {
        let text = "```\n| a | b |\n|---|---|\n| 1 | 2 |\n```"
        XCTAssertEqual(RoomText.segments(text), [.text(text)])
    }

    func testAHeaderWithoutItsSeparatorIsNoTable() {
        let text = "| a | b |\n| 1 | 2 |\n其他"
        XCTAssertEqual(RoomText.segments(text), [.text(text)])
        // A rule under a line that has a bar is a rule, not a table's separator.
        XCTAssertEqual(RoomText.segments("a | b\n---\nc"), [.text("a | b\n---\nc")])
    }

    func testATableAloneAndOneWithoutOuterBars() {
        XCTAssertEqual(RoomText.segments("a | b\n--- | ---\n1 | 2"), [.table(header: ["a", "b"], rows: [["1", "2"]])])
    }
}
