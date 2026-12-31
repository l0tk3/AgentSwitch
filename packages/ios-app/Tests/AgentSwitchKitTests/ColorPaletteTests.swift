import Foundation
import XCTest
@testable import AgentSwitchKit

final class ColorPaletteTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "test.color.palette.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testContrastRatioReferenceValues() {
        let black = RGBColor(hex: 0x000000)
        let white = RGBColor(hex: 0xFFFFFF)
        XCTAssertEqual(RGBColor.contrastRatio(black, white), 21.0, accuracy: 0.01)
        XCTAssertEqual(RGBColor.contrastRatio(white, white), 1.0, accuracy: 0.001)
        XCTAssertEqual(RGBColor(hexString: "#1d6ce0")?.hex, 0x1D6CE0)
        XCTAssertEqual(RGBColor(hexString: "1D6CE0")?.hexString, "#1D6CE0")
        XCTAssertNil(RGBColor(hexString: "not-a-hex"))
    }

    func testCuratedPresetsMatchSpecHexValuesAndContrast() {
        let winter = ResolvedPalette.preset(light: .winterFrost, look: .classic)
        XCTAssertEqual(winter.ground.hex, 0xF5F8FC)
        XCTAssertEqual(winter.chrome.hex, 0xEBF1F8)
        XCTAssertEqual(winter.panel.hex, 0xFFFFFF)
        XCTAssertEqual(winter.said.hex, 0xE8EFF7)
        XCTAssertEqual(winter.line.hex, 0xCFDCE9)
        XCTAssertEqual(winter.ink.hex, 0x17202A)
        XCTAssertEqual(winter.ink2.hex, 0x485869)
        XCTAssertEqual(winter.inkDim.hex, 0x6B7D90)
        XCTAssertEqual(winter.signal.hex, 0x1D6CE0)

        let midnight = ResolvedPalette.preset(dark: .midnightSlate, look: .classic)
        XCTAssertEqual(midnight.ground.hex, 0x0E1621)
        XCTAssertEqual(midnight.chrome.hex, 0x17212B)
        XCTAssertEqual(midnight.panel.hex, 0x17212B)
        XCTAssertEqual(midnight.said.hex, 0x22364C)
        XCTAssertEqual(midnight.line.hex, 0x243447)
        XCTAssertEqual(midnight.ink.hex, 0xEDF3FA)
        XCTAssertEqual(midnight.ink2.hex, 0x8EA4BC)
        XCTAssertEqual(midnight.inkDim.hex, 0x6A819A)
        XCTAssertEqual(midnight.signal.hex, 0x4EA4F6)
        XCTAssertEqual(midnight.pixelShadow.hex, 0x0A1018)

        let oled = ResolvedPalette.preset(dark: .oledBlack, look: .pixel)
        XCTAssertEqual(oled.ground.hex, 0x000000)
        XCTAssertEqual(oled.signal.hex, 0x8E70FF)
        XCTAssertEqual(oled.pixelShadow.hex, 0x1C1C22)

        for look in InterfaceLook.allCases {
            for preset in LightPalettePreset.curatedCases {
                let p = ResolvedPalette.preset(light: preset, look: look)
                XCTAssertGreaterThanOrEqual(p.textContrast, 7.0, "Light \(preset.rawValue) (\(look.rawValue)) ink contrast")
            }
            for preset in DarkPalettePreset.curatedCases {
                let p = ResolvedPalette.preset(dark: preset, look: look)
                XCTAssertGreaterThanOrEqual(p.textContrast, 7.0, "Dark \(preset.rawValue) (\(look.rawValue)) ink contrast")
            }
        }
    }

    func testIndependentLightDarkAndHolidayDecorationsOnlyPrecedence() {
        // Independent Light (Warm Paper) and Dark (Midnight Slate) palettes under normal mode.
        let light = ResolvedPalette.resolve(
            dark: false, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .none, decorationsOnly: false
        )
        let dark = ResolvedPalette.resolve(
            dark: true, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .none, decorationsOnly: false
        )
        XCTAssertEqual(light.ground.hex, 0xFBF8F3)
        XCTAssertEqual(light.signal.hex, 0xC2562A)
        XCTAssertEqual(dark.ground.hex, 0x0E1621)
        XCTAssertEqual(dark.signal.hex, 0x4EA4F6)
        XCTAssertFalse(HolidayTheme.none.decorationsActive)

        // Full Christmas holiday overrides both Light and Dark colors.
        let xmasLight = ResolvedPalette.resolve(
            dark: false, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .christmas, decorationsOnly: false
        )
        let xmasDark = ResolvedPalette.resolve(
            dark: true, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .christmas, decorationsOnly: false
        )
        XCTAssertEqual(xmasLight.signal.hex, 0xC82834)
        XCTAssertEqual(xmasDark.signal.hex, 0xE5484D)
        XCTAssertTrue(HolidayTheme.christmas.decorationsActive)

        // Decorations Only keeps the user's chosen Light & Dark palettes while decorations remain active.
        let decorOnlyLight = ResolvedPalette.resolve(
            dark: false, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .christmas, decorationsOnly: true
        )
        let decorOnlyDark = ResolvedPalette.resolve(
            dark: true, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .christmas, decorationsOnly: true
        )
        XCTAssertEqual(decorOnlyLight, light)
        XCTAssertEqual(decorOnlyDark, dark)

        // New Year's Day holiday overrides all 4 (Classic/Pixel × Dark/Light) palettes with WCAG AA+ tokens & respects Decorations Only.
        for look in InterfaceLook.allCases {
            let nyLight = ResolvedPalette.resolve(
                dark: false, look: look,
                lightPreset: .warmPaper, darkPreset: .midnightSlate,
                activeHoliday: .newYear, decorationsOnly: false
            )
            let nyDark = ResolvedPalette.resolve(
                dark: true, look: look,
                lightPreset: .warmPaper, darkPreset: .midnightSlate,
                activeHoliday: .newYear, decorationsOnly: false
            )
            XCTAssertGreaterThanOrEqual(nyLight.textContrast, 7.0)
            XCTAssertGreaterThanOrEqual(nyLight.accentContrast, 4.5)
            XCTAssertGreaterThanOrEqual(nyDark.textContrast, 7.0)
            XCTAssertGreaterThanOrEqual(nyDark.accentContrast, 4.5)
            XCTAssertGreaterThanOrEqual(RGBColor.contrastRatio(nyDark.onFill, nyDark.fill), 7.0)
        }
        let nyClassicDark = ResolvedPalette.newYear(dark: true, look: .classic)
        XCTAssertEqual(nyClassicDark.ground.hex, 0x0B0F1A)
        XCTAssertEqual(nyClassicDark.signal.hex, 0xE8B949)
        XCTAssertEqual(nyClassicDark.onFill.hex, 0x0B0F1A)
        let nyClassicLight = ResolvedPalette.newYear(dark: false, look: .classic)
        XCTAssertEqual(nyClassicLight.ground.hex, 0xF7F9FC)
        XCTAssertEqual(nyClassicLight.signal.hex, 0x24468E)
        XCTAssertEqual(nyClassicLight.onFill.hex, 0xFFFFFF)
        let nyPixelDark = ResolvedPalette.newYear(dark: true, look: .pixel)
        XCTAssertEqual(nyPixelDark.ground.hex, 0x060810)
        XCTAssertEqual(nyPixelDark.signal.hex, 0xF5C451)
        XCTAssertEqual(nyPixelDark.busy.hex, 0x5AD2FF)
        let nyPixelLight = ResolvedPalette.newYear(dark: false, look: .pixel)
        XCTAssertEqual(nyPixelLight.ground.hex, 0xF5F7FB)
        XCTAssertEqual(nyPixelLight.signal.hex, 0x1E3F8A)
        XCTAssertEqual(nyPixelLight.busy.hex, 0x147299)
        let nyDecorOnlyDark = ResolvedPalette.resolve(
            dark: true, look: .classic,
            lightPreset: .warmPaper, darkPreset: .midnightSlate,
            activeHoliday: .newYear, decorationsOnly: true
        )
        XCTAssertEqual(nyDecorOnlyDark, dark)
    }

    func testCustomPaletteJSONPersistenceRoundTrip() throws {
        let custom = CustomPalette(
            base: "winterFrost",
            accent: "#C82834",
            ground: "#F5F8FC",
            chrome: "#EBF1F8",
            said: "#FCECEF"
        )
        CustomPalette.save(custom, dark: false, defaults: defaults)
        let raw = try XCTUnwrap(defaults.string(forKey: CustomPalette.lightKey))
        let dict = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: String])
        XCTAssertEqual(dict, [
            "base": "winterFrost",
            "accent": "#C82834",
            "ground": "#F5F8FC",
            "chrome": "#EBF1F8",
            "said": "#FCECEF",
        ])
        XCTAssertEqual(CustomPalette.load(dark: false, defaults: defaults), custom)
    }

    func testCustomPaletteDerivationAndWCAGAAClampingOnExtremeInputs() {
        // Extreme Light input: pure yellow accent (#FFFF00) on pure white canvas.
        let extremeLight = CustomPalette(
            base: "winterFrost",
            accent: "#FFFF00",
            ground: "#FFFFFF",
            chrome: "#F4F6FA",
            said: "#EEF2F7"
        )
        let resolvedLight = ResolvedPalette.derive(custom: extremeLight, dark: false, look: .classic)
        XCTAssertTrue(resolvedLight.accentClamped, "yellow on white must be clamped for AA")
        XCTAssertGreaterThanOrEqual(resolvedLight.accentContrast, 4.5)
        XCTAssertGreaterThanOrEqual(resolvedLight.textContrast, 7.0)
        XCTAssertGreaterThanOrEqual(min(RGBColor.contrastRatio(resolvedLight.ink2, resolvedLight.panel), RGBColor.contrastRatio(resolvedLight.ink2, resolvedLight.ground)), 4.5)
        XCTAssertGreaterThanOrEqual(min(RGBColor.contrastRatio(resolvedLight.inkDim, resolvedLight.panel), RGBColor.contrastRatio(resolvedLight.inkDim, resolvedLight.ground)), 3.5)

        // Extreme Dark input: near-black accent (#111111) on pure black OLED canvas.
        let extremeDark = CustomPalette(
            base: "oledBlack",
            accent: "#111111",
            ground: "#000000",
            chrome: "#0C0C0E",
            said: "#1A1A22"
        )
        let resolvedDark = ResolvedPalette.derive(custom: extremeDark, dark: true, look: .classic)
        XCTAssertTrue(resolvedDark.accentClamped, "near-black on black must be clamped for AA")
        XCTAssertGreaterThanOrEqual(resolvedDark.accentContrast, 4.5)
        XCTAssertGreaterThanOrEqual(resolvedDark.textContrast, 7.0)
        XCTAssertGreaterThanOrEqual(min(RGBColor.contrastRatio(resolvedDark.ink2, resolvedDark.panel), RGBColor.contrastRatio(resolvedDark.ink2, resolvedDark.ground)), 4.5)
        XCTAssertGreaterThanOrEqual(min(RGBColor.contrastRatio(resolvedDark.inkDim, resolvedDark.panel), RGBColor.contrastRatio(resolvedDark.inkDim, resolvedDark.ground)), 3.5)

        // Well-contrasted accent passes through untouched with appropriate onFill.
        let crimsonWinter = CustomPalette(
            base: "winterFrost",
            accent: "#C82834",
            ground: "#F5F8FC",
            chrome: "#EBF1F8",
            said: "#FCECEF"
        )
        let resolvedGood = ResolvedPalette.derive(custom: crimsonWinter, dark: false, look: .classic)
        XCTAssertFalse(resolvedGood.accentClamped)
        XCTAssertEqual(resolvedGood.signal.hex, 0xC82834)
        XCTAssertEqual(resolvedGood.onFill.hex, 0xFFFFFF)

        // Bright green accent in Dark mode selects dark onFill for contrast.
        let brightGreen = CustomPalette(
            base: "midnightSlate",
            accent: "#34C77B",
            ground: "#0E1621",
            chrome: "#17212B",
            said: "#19332A"
        )
        let resolvedGreen = ResolvedPalette.derive(custom: brightGreen, dark: true, look: .classic)
        XCTAssertFalse(resolvedGreen.accentClamped)
        XCTAssertEqual(resolvedGreen.onFill.hex, 0x151B22)
    }

    func testResolvedPaletteCurrentReadsDefaultsAndUpdatesImmediately() {
        defaults.set(LightPalettePreset.lavenderCloud.rawValue, forKey: LightPalettePreset.key)
        defaults.set(DarkPalettePreset.warmEspresso.rawValue, forKey: DarkPalettePreset.key)
        defaults.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)

        XCTAssertEqual(ResolvedPalette.current(dark: false, look: .classic, defaults: defaults).signal.hex, 0x6D4AFF)
        XCTAssertEqual(ResolvedPalette.current(dark: true, look: .classic, defaults: defaults).signal.hex, 0xE8964A)

        // Switch to Christmas full palette -> overrides; then enable Decorations Only -> restores user palette.
        defaults.set(HolidayTheme.christmas.rawValue, forKey: HolidayTheme.activeKey)
        XCTAssertEqual(ResolvedPalette.current(dark: false, look: .classic, defaults: defaults).signal.hex, 0xC82834)
        defaults.set(true, forKey: HolidayTheme.decorationsOnlyKey)
        XCTAssertEqual(ResolvedPalette.current(dark: false, look: .classic, defaults: defaults).signal.hex, 0x6D4AFF)
        XCTAssertEqual(ResolvedPalette.current(dark: true, look: .classic, defaults: defaults).signal.hex, 0xE8964A)
    }
}
