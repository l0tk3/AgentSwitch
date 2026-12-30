import XCTest
@testable import AgentSwitchKit
@testable import AgentSwitchLive

final class PixelIconsTests: XCTestCase {
    func testAll92IconsHaveValidRectangularV3EvenGridsAndAllowedGlyphs() {
        XCTAssertEqual(PixelIcon.allCases.count, 92)
        let allowed: Set<Character> = [".", "#", ":"]
        let tierA: Set<PixelIcon> = [
            .terminals, .dispatch, .rooms, .browser, .clash, .passwords, .settings,
            .list, .files, .side, .splitRight, .splitDown, .code, .new, .people,
            .topics, .search, .more, .record,
        ]
        let micro14: Set<PixelIcon> = [.chevronUp, .chevronDown, .chevronRight, .chevronLeft]
        let micro18: Set<PixelIcon> = [.hash, .at]

        XCTAssertEqual(tierA.count, 19)
        for icon in PixelIcon.allCases {
            XCTAssertFalse(icon.rows.isEmpty, icon.rawValue)
            XCTAssertEqual(icon.width, icon.height, "\(icon.rawValue) must be square")
            let expectedSide: Int = if tierA.contains(icon) {
                26
            } else if micro14.contains(icon) {
                14
            } else if micro18.contains(icon) {
                18
            } else {
                22
            }
            XCTAssertEqual(icon.width, expectedSide, "\(icon.rawValue) expected \(expectedSide)×\(expectedSide), got \(icon.width)×\(icon.height)")
            XCTAssertTrue(icon.rows.allSatisfy { $0.count == expectedSide }, "\(icon.rawValue) ragged row")
            for ch in icon.rows.joined() {
                XCTAssertTrue(allowed.contains(ch), "\(icon.rawValue) illegal char \(ch)")
            }
            XCTAssertFalse(icon.cells.isEmpty, "\(icon.rawValue) has no lit cells")
        }
    }

    func testAllSixAgentsMapToMonochromeCLIMarks() {
        let pairs: [(String, PixelIcon)] = [
            ("claude-code", .agentClaude),
            ("claude", .agentClaude),
            ("codex", .agentCodex),
            ("opencode", .agentOpencode),
            ("pi", .agentPi),
            ("grok", .agentGrok),
            ("agy", .agentAgy),
        ]
        for (harness, expected) in pairs {
            XCTAssertEqual(PixelIcon.agent(for: harness), expected, harness)
            if let shaded = ShadedSprite.agents[harness] {
                XCTAssertEqual(PixelIcon.forShaded(shaded), expected, harness)
            }
            if let rows = PixelArt.agents[harness] {
                XCTAssertEqual(PixelIcon.standing(forPixelArt: rows), expected, harness)
            }
        }
    }

    func testMobileLeaksAndGlyphsMapCleanly() {
        XCTAssertEqual(PixelIcon.forGlyph("›", symbol: "chevron.right"), .chevronRight)
        XCTAssertEqual(PixelIcon.forGlyph("›", symbol: "chevron.forward"), .forward)
        XCTAssertEqual(PixelIcon.forGlyph("‹", symbol: "chevron.backward"), .back)
        XCTAssertEqual(PixelIcon.forGlyph("", symbol: "wifi.slash"), .wifiSlash)
        XCTAssertEqual(PixelIcon.forGlyph("", symbol: "keyboard.chevron.compact.down"), .keyboardHide)
        XCTAssertEqual(PixelIcon.forGlyph("", symbol: "hand.raised.fill"), .handRaised)
        XCTAssertEqual(PixelIcon.forGlyph("", symbol: "pause.fill"), .pause)
        XCTAssertEqual(PixelIcon.forGlyph("", symbol: "line.3.horizontal.decrease.circle.fill"), .filter)
        XCTAssertEqual(PixelIcon.forGlyph("⧗", symbol: ""), .clock)
        XCTAssertEqual(PixelIcon.forGlyph("⚠", symbol: ""), .warning)
        XCTAssertEqual(PixelIcon.forGlyph("↺", symbol: ""), .rewind)
        XCTAssertEqual(PixelIcon.forGlyph("↓", symbol: ""), .arrowDown)
        XCTAssertEqual(PixelIcon.forGlyph("↘", symbol: ""), .export)
        XCTAssertEqual(PixelIcon.standing(forPixelArt: PixelArt.share), .share)
        XCTAssertEqual(PixelIcon.standing(forPixelArt: PixelArt.trash), .trash)
        XCTAssertEqual(PixelIcon.standing(forPixelArt: PixelArt.lock), .lock)
    }

    func testPhysicalPixelSnappingLandsOnExactWholePixels() {
        for scale in [1.0, 2.0, 3.0] {
            for tier in [PixelIcon.Tier.nav, .bar, .inline, .micro, .hero] {
                let pt = PixelIcon.cell(scale: scale, points: tier.targetPoints)
                let physicalPx = pt * scale
                XCTAssertEqual(physicalPx, physicalPx.rounded(), accuracy: 1e-9, "scale \(scale) tier \(tier)")
                XCTAssertGreaterThanOrEqual(physicalPx, 1.0)
            }
        }
        // On 3x iPhone (v3 2× grids): nav = 3px (1.0pt -> 26pt grid / ~22pt ink),
        // bar/inline/micro = 2px (0.667pt -> 17.3pt A / 14.7pt B / 12pt 18 / 9.3pt 14),
        // hero = 4px (1.333pt -> 34.7pt A / 29.3pt B). Zero visual inflation vs v2.
        XCTAssertEqual(PixelIcon.cell(scale: 3.0, points: PixelIcon.Tier.nav.targetPoints) * 3.0, 3.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 3.0, points: PixelIcon.Tier.bar.targetPoints) * 3.0, 2.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 3.0, points: PixelIcon.Tier.inline.targetPoints) * 3.0, 2.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 3.0, points: PixelIcon.Tier.micro.targetPoints) * 3.0, 2.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 3.0, points: PixelIcon.Tier.hero.targetPoints) * 3.0, 4.0, accuracy: 1e-9)
        // On 2x Retina: nav = 2px (1.0pt), bar/inline/micro = 1px (0.5pt -> exact Mac 13/11/9/7pt), hero = 3px (1.5pt).
        XCTAssertEqual(PixelIcon.cell(scale: 2.0, points: PixelIcon.Tier.nav.targetPoints) * 2.0, 2.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 2.0, points: PixelIcon.Tier.bar.targetPoints) * 2.0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 2.0, points: PixelIcon.Tier.inline.targetPoints) * 2.0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 2.0, points: PixelIcon.Tier.micro.targetPoints) * 2.0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(PixelIcon.cell(scale: 2.0, points: PixelIcon.Tier.hero.targetPoints) * 2.0, 3.0, accuracy: 1e-9)
    }
}
