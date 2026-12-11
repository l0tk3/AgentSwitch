// AgentSwitch's patch "A wide character half overwritten" (PATCHES.md): writing over one half of a wide character
// leaves no half of it behind. Codex redraws only the cells that changed, often starting inside a Chinese character
// it is replacing, and a stub left without its character was drawn as a block in the foreground colour.
import XCTest
@testable import SwiftTerm

final class WideCellTests: XCTestCase {
    private final class Quiet: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }

    private let quiet = Quiet()

    private func terminal(_ text: String) -> Terminal {
        let terminal = Terminal(delegate: quiet, options: TerminalOptions(cols: 20, rows: 4))
        terminal.feed(text: text)
        return terminal
    }

    /// Row 0 as `character/width` per cell, a blank shown as `_`.
    private func cells(_ terminal: Terminal, _ count: Int = 6) -> [String] {
        let line = terminal.buffer.lines[terminal.buffer.yBase]
        return (0..<count).map { x in
            let cell = line[x]
            let ch = terminal.getCharacter(for: cell)
            let shown = cell.code == 0 ? "_" : (ch == " " ? "_" : String(ch))
            return "\(shown)/\(cell.width)"
        }
    }

    /// No cell is a wide character's second half unless a wide character stands right before it.
    private func assertNoStubs(_ terminal: Terminal, file: StaticString = #filePath, line: UInt = #line) {
        let row = terminal.buffer.lines[terminal.buffer.yBase]
        for x in 0..<terminal.cols where row[x].width == 0 {
            XCTAssertTrue(x > 0 && row[x - 1].width == 2, "a stub without its character at \(x): \(cells(terminal, 8))", file: file, line: line)
        }
    }

    func testANarrowCharacterOverTheFirstHalfBlanksTheSecond() {
        let t = terminal("中\u{1b}[1;1Ha")
        XCTAssertEqual(cells(t, 3), ["a/1", "_/1", "_/1"])
        assertNoStubs(t)
    }

    func testANarrowCharacterOverTheSecondHalfBlanksTheFirst() {
        let t = terminal("中\u{1b}[1;2Ha")
        XCTAssertEqual(cells(t, 3), ["_/1", "a/1", "_/1"])
        assertNoStubs(t)
    }

    func testAWideCharacterOverTheSecondHalfOfAnotherBlanksItsFirst() {
        let t = terminal("中文\u{1b}[1;2H字")
        XCTAssertEqual(cells(t, 5), ["_/1", "字/2", "_/0", "_/1", "_/1"])
        assertNoStubs(t)
    }

    func testAWideCharacterOverTheFirstHalfOfAnotherBlanksItsSecond() {
        let t = terminal("a中\u{1b}[1;1H字")
        XCTAssertEqual(cells(t, 4), ["字/2", "_/0", "_/1", "_/1"])
        assertNoStubs(t)
    }

    func testAWideCharacterOverAWideOneReplacesIt() {
        let t = terminal("中文\u{1b}[1;3H字")
        XCTAssertEqual(cells(t, 4), ["中/2", "_/0", "字/2", "_/0"])
        assertNoStubs(t)
    }

    /// What Codex does when a line of Chinese moves by one cell: it writes the new text cell by cell over the old.
    func testALineOfWideCharactersRewrittenOneCellOverLeavesNoStubs() {
        let t = terminal("没有让 GPU\u{1b}[1;2H没有让 GPU")
        assertNoStubs(t)
        XCTAssertEqual(cells(t, 1), ["_/1"])
    }
}
