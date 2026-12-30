import XCTest
@testable import AgentSwitchMacCore

final class PixelIconsTests: XCTestCase {
    func testEveryIconIsEvenRectangularValidAndMatchesV3TierDimensions() {
        let allowed: Set<Character> = [".", "#", ":"]
        let tierA: Set<PixelIcon> = [
            .terminals, .dispatch, .rooms, .browser, .clash, .passwords, .settings,
            .list, .files, .side, .splitRight, .splitDown, .code, .new, .people,
            .topics, .search, .more, .record,
        ]
        let micro14: Set<PixelIcon> = [.chevronUp, .chevronDown, .chevronRight, .chevronLeft]
        let micro18: Set<PixelIcon> = [.hash, .at]

        for icon in PixelIcon.allCases {
            XCTAssertFalse(icon.rows.isEmpty, "\(icon.rawValue) has no rows")
            let expectedSide: Int
            if tierA.contains(icon) {
                expectedSide = 26
            } else if micro14.contains(icon) {
                expectedSide = 14
            } else if micro18.contains(icon) {
                expectedSide = 18
            } else {
                expectedSide = 22
            }
            XCTAssertEqual(icon.width, expectedSide, "\(icon.rawValue) width")
            XCTAssertEqual(icon.height, expectedSide, "\(icon.rawValue) height")
            XCTAssertEqual(icon.width % 2, 0, "\(icon.rawValue) width must be even for 0.5pt Retina centering")
            XCTAssertEqual(icon.height % 2, 0, "\(icon.rawValue) height must be even for 0.5pt Retina centering")
            for (rowIdx, row) in icon.rows.enumerated() {
                XCTAssertEqual(row.count, expectedSide, "\(icon.rawValue) row \(rowIdx) width mismatch")
                for ch in row {
                    XCTAssertTrue(allowed.contains(ch), "\(icon.rawValue) has disallowed glyph '\(ch)'")
                }
            }
            XCTAssertFalse(icon.cells.isEmpty, "\(icon.rawValue) has no lit cells")
        }
    }

    func testAllSixAgentsMapToV322x22Marks() {
        let expected: [(String, PixelIcon)] = [
            ("claude-code", .agentClaude),
            ("codex", .agentCodex),
            ("opencode", .agentOpencode),
            ("pi", .agentPi),
            ("grok", .agentGrok),
            ("agy", .agentAgy),
        ]
        for (harness, icon) in expected {
            XCTAssertEqual(PixelIcon.agent(for: harness), icon)
            XCTAssertEqual(icon.width, 22, "\(harness) width")
            XCTAssertEqual(icon.height, 22, "\(harness) height")
            XCTAssertEqual(PixelIcon.standing(for: PixelArt.agents[harness]!), icon)
        }
    }

    func testShadedAndPixelArtStandingMappingsCoverCoreChrome() {
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.railTerminals), .terminals)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.railDispatch), .dispatch)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.railRooms), .rooms)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.railBrowser), .browser)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.railClash), .clash)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.railPasswords), .passwords)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.toolbarSettings), .settings)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.toolbarList), .list)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.toolbarFiles), .files)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.toolbarSide), .side)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.toolbarNew), .new)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.toolbarPeople), .people)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.lock), .lock)
        XCTAssertEqual(PixelIcon.standing(for: PixelArt.lock, shaded: .lockSmall), .lock)
        XCTAssertEqual(PixelIcon.standing(for: [], shaded: .search), .search)
        XCTAssertEqual(PixelIcon.standing(for: [], shaded: .more), .more)
    }

    func testGlyphMappingsCoverAllKnownPainPoints() {
        XCTAssertEqual(PixelIcon.forGlyph("«", symbol: "chevron.left.2"), .collapse)
        XCTAssertEqual(PixelIcon.forGlyph("▾", symbol: "chevron.down"), .chevronDown)
        XCTAssertEqual(PixelIcon.forGlyph("▸", symbol: "chevron.right"), .chevronRight)
        XCTAssertEqual(PixelIcon.forGlyph("↩", symbol: "arrowshape.turn.up.left"), .reply)
        XCTAssertEqual(PixelIcon.forGlyph("≡", symbol: "bubble.left.and.text.bubble.right"), .topicInline)
        XCTAssertEqual(PixelIcon.forGlyph("⎘", symbol: "paperclip"), .attach)
        XCTAssertEqual(PixelIcon.forGlyph("⊤", symbol: "pin.fill"), .pin)
        XCTAssertEqual(PixelIcon.forGlyph("×", symbol: "xmark"), .close)
        XCTAssertEqual(PixelIcon.forGlyph("+", symbol: "plus"), .plus)
    }
}
