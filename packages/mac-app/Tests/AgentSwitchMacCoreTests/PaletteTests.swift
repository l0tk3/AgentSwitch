import XCTest
@testable import AgentSwitchMacCore

final class PaletteTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "PaletteTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testCuratedLightAndDarkPresetsMatchSpecHexValuesAndMeetWCAG() {
        // Light presets
        let winter = PaletteResolver.preset(light: .winterFrost, classic: true)
        XCTAssertEqual(winter.ground, 0xF5F8FC)
        XCTAssertEqual(winter.chrome, 0xEBF1F8)
        XCTAssertEqual(winter.panel, 0xFFFFFF)
        XCTAssertEqual(winter.said, 0xE8EFF7)
        XCTAssertEqual(winter.line, 0xCFDCE9)
        XCTAssertEqual(winter.ink, 0x17202A)
        XCTAssertEqual(winter.ink2, 0x485869)
        XCTAssertEqual(winter.inkDim, 0x6B7D90)
        XCTAssertEqual(winter.signal, 0x1D6CE0)

        let warmPaper = PaletteResolver.preset(light: .warmPaper, classic: true)
        XCTAssertEqual(warmPaper.ground, 0xFBF8F3)
        XCTAssertEqual(warmPaper.signal, 0xC2562A)

        let matcha = PaletteResolver.preset(light: .matchaMist, classic: true)
        XCTAssertEqual(matcha.ground, 0xF4F8F4)
        XCTAssertEqual(matcha.signal, 0x1E824C)

        let lavender = PaletteResolver.preset(light: .lavenderCloud, classic: true)
        XCTAssertEqual(lavender.ground, 0xF7F5FC)
        XCTAssertEqual(lavender.signal, 0x6D4AFF)

        let rose = PaletteResolver.preset(light: .roseQuartz, classic: true)
        XCTAssertEqual(rose.ground, 0xFBF6F7)
        XCTAssertEqual(rose.signal, 0xC82848)

        // Classic Default keeps nil signal so macOS .controlAccentColor stays active; Pixel Default keeps #E0106E.
        XCTAssertNil(PaletteResolver.preset(light: .default, classic: true).signal)
        XCTAssertEqual(PaletteResolver.preset(light: .default, classic: false).signal, 0xE0106E)

        // Dark presets
        let pine = PaletteResolver.preset(dark: .pineNight, classic: true)
        XCTAssertEqual(pine.ground, 0x0B110E)
        XCTAssertEqual(pine.chrome, 0x131C17)
        XCTAssertEqual(pine.panel, 0x15201A)
        XCTAssertEqual(pine.said, 0x1A2821)
        XCTAssertEqual(pine.line, 0x25342C)
        XCTAssertEqual(pine.signal, 0x34C77B)
        XCTAssertEqual(pine.pixelShadow, 0x0D1510)
        XCTAssertEqual(pine.terminalGround, 0x000000)

        let midnight = PaletteResolver.preset(dark: .midnightSlate, classic: true)
        XCTAssertEqual(midnight.ground, 0x0E1621)
        XCTAssertEqual(midnight.chrome, 0x17212B)
        XCTAssertEqual(midnight.said, 0x22364C)
        XCTAssertEqual(midnight.signal, 0x4EA4F6)

        let nordic = PaletteResolver.preset(dark: .nordicFrost, classic: true)
        XCTAssertEqual(nordic.ground, 0x161B24)
        XCTAssertEqual(nordic.signal, 0x76C4E8)

        let espresso = PaletteResolver.preset(dark: .warmEspresso, classic: true)
        XCTAssertEqual(espresso.ground, 0x14110F)
        XCTAssertEqual(espresso.signal, 0xE8964A)

        let oled = PaletteResolver.preset(dark: .oledBlack, classic: true)
        XCTAssertEqual(oled.ground, 0x000000)
        XCTAssertEqual(oled.signal, 0x8E70FF)
        XCTAssertEqual(oled.pixelShadow, 0x1C1C22)

        // Every curated preset guarantees primary text >= 7.0:1 and strong accent contrast (>= 4.0:1, keeping exact spec hexes).
        for classic in [true, false] {
            for id in LightPaletteID.presets {
                let p = PaletteResolver.preset(light: id, classic: classic)
                XCTAssertGreaterThanOrEqual(p.textContrast, 7.0, "Light \(id) classic=\(classic)")
                if p.signal != nil {
                    XCTAssertGreaterThanOrEqual(p.accentContrast, 4.0, "Light accent \(id) classic=\(classic)")
                }
            }
            for id in DarkPaletteID.presets {
                let p = PaletteResolver.preset(dark: id, classic: classic)
                XCTAssertGreaterThanOrEqual(p.textContrast, 7.0, "Dark \(id) classic=\(classic)")
                XCTAssertEqual(p.terminalGround, 0x000000, "Raw terminal dark ground must stay pure black")
                if p.signal != nil {
                    XCTAssertGreaterThanOrEqual(p.accentContrast, 4.5, "Dark accent \(id) classic=\(classic)")
                }
            }
        }
    }

    func testIndependentLightDarkResolutionAndHolidayDecorationsOnlyPrecedence() {
        // Regular independent Light vs Dark selection.
        let lightWarm = PaletteResolver.resolve(
            classic: true, dark: false, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .none, decorationsOnly: false
        )
        let darkMidnight = PaletteResolver.resolve(
            classic: true, dark: true, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .none, decorationsOnly: false
        )
        XCTAssertEqual(lightWarm.ground, 0xFBF8F3)
        XCTAssertEqual(darkMidnight.ground, 0x0E1621)

        // Holiday active + decorationsOnly == false overrides palette with festive Christmas colors.
        let holidayLight = PaletteResolver.resolve(
            classic: true, dark: false, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .christmas, decorationsOnly: false
        )
        let holidayDark = PaletteResolver.resolve(
            classic: true, dark: true, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .christmas, decorationsOnly: false
        )
        XCTAssertEqual(holidayLight.signal, 0xC82834)
        XCTAssertEqual(holidayDark.signal, 0xE5484D)

        // Holiday active + decorationsOnly == true keeps user's Light/Dark palettes intact!
        let decorLight = PaletteResolver.resolve(
            classic: true, dark: false, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .christmas, decorationsOnly: true
        )
        let decorDark = PaletteResolver.resolve(
            classic: true, dark: true, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .christmas, decorationsOnly: true
        )
        XCTAssertEqual(decorLight.ground, 0xFBF8F3)
        XCTAssertEqual(decorLight.signal, 0xC2562A)
        XCTAssertEqual(decorDark.ground, 0x0E1621)
        XCTAssertEqual(decorDark.signal, 0x4EA4F6)
    }

    func testCustomPaletteJSONPersistenceRoundTrip() throws {
        let custom = CustomPalette(
            base: LightPaletteID.winterFrost.rawValue,
            accent: "#C82834",
            ground: "#F5F8FC",
            chrome: "#EBF1F8",
            said: "#FCECEF"
        )
        custom.save(dark: false, to: defaults)
        let raw = try XCTUnwrap(defaults.string(forKey: CustomPalette.lightKey))
        XCTAssertTrue(raw.contains("\"base\":\"winterFrost\""))
        XCTAssertTrue(raw.contains("\"accent\":\"#C82834\""))

        let decoded = CustomPalette.load(dark: false, from: defaults)
        XCTAssertEqual(decoded, custom)
        XCTAssertNil(CustomPalette.load(dark: true, from: defaults))
    }

    func testCustomPaletteWCAGContrastGuardOnExtremeInputs() {
        // 1. Bright yellow #FFFF00 accent on white Light surfaces must clamp to >= 4.5:1.
        let yellowOnWhite = CustomPalette(
            base: LightPaletteID.winterFrost.rawValue,
            accent: "#FFFF00",
            ground: "#FFFFFF",
            chrome: "#F4F6F8",
            said: "#EEF2F6"
        )
        let derivedYellow = PaletteResolver.derive(dark: false, classic: true, custom: yellowOnWhite)
        XCTAssertTrue(derivedYellow.accentWasClamped)
        XCTAssertGreaterThanOrEqual(derivedYellow.accentContrast, 4.5)
        XCTAssertGreaterThanOrEqual(derivedYellow.textContrast, 7.0)
        XCTAssertGreaterThanOrEqual(PaletteColor.contrastRatio(derivedYellow.ink2, derivedYellow.panel), 4.5)
        XCTAssertGreaterThanOrEqual(PaletteColor.contrastRatio(derivedYellow.inkDim, derivedYellow.panel), 3.5)

        // 2. Near-black #111111 accent on OLED black Dark surfaces must lift to >= 4.5:1.
        let blackOnBlack = CustomPalette(
            base: DarkPaletteID.oledBlack.rawValue,
            accent: "#111111",
            ground: "#000000",
            chrome: "#0C0C0E",
            said: "#16161C"
        )
        let derivedDark = PaletteResolver.derive(dark: true, classic: true, custom: blackOnBlack)
        XCTAssertTrue(derivedDark.accentWasClamped)
        XCTAssertGreaterThanOrEqual(derivedDark.accentContrast, 4.5)
        XCTAssertGreaterThanOrEqual(derivedDark.textContrast, 7.0)
        XCTAssertEqual(derivedDark.terminalGround, 0x000000)

        // 3. Valid high-contrast accent (#C82834 on Winter Frost) is NOT clamped, and chooses white onFill.
        let crimsonFrost = CustomPalette(
            base: LightPaletteID.winterFrost.rawValue,
            accent: "#C82834",
            ground: "#F5F8FC",
            chrome: "#EBF1F8",
            said: "#FCECEF"
        )
        let derivedCrimson = PaletteResolver.derive(dark: false, classic: true, custom: crimsonFrost)
        XCTAssertFalse(derivedCrimson.accentWasClamped)
        XCTAssertEqual(derivedCrimson.signal, 0xC82834)
        XCTAssertEqual(derivedCrimson.onFill, 0xFFFFFF)
        XCTAssertGreaterThanOrEqual(derivedCrimson.accentContrast, 4.5)

        // 4. Bright mint accent in Dark mode chooses dark onFill (#151B22) when dark ink has higher contrast.
        let brightMint = CustomPalette(
            base: DarkPaletteID.pineNight.rawValue,
            accent: "#7CE8B0",
            ground: "#0B110E",
            chrome: "#131C17",
            said: "#1A2821"
        )
        let derivedMint = PaletteResolver.derive(dark: true, classic: true, custom: brightMint)
        XCTAssertFalse(derivedMint.accentWasClamped)
        XCTAssertEqual(derivedMint.onFill, 0x151B22)
    }

    func testPaletteCacheHitsAndInvalidatesOnNotifications() {
        let center = NotificationCenter()
        var loads = 0
        let cache = PaletteCache(defaults: defaults, center: center) { store in
            loads += 1
            return PaletteCache.loadSnapshot(from: store)
        }

        PaletteStore.setLightID(.matchaMist, defaults: defaults)
        XCTAssertEqual(cache.resolved(classic: true, dark: false).ground, 0xF4F8F4)
        XCTAssertEqual(loads, 1)

        // Repeated draws hit memory cache with zero UserDefaults re-reads.
        XCTAssertEqual(cache.resolved(classic: true, dark: false).signal, 0x1E824C)
        XCTAssertEqual(cache.resolved(classic: false, dark: true).ground, 0x000000)
        XCTAssertEqual(loads, 1)

        // PaletteStore.changed invalidates immediately.
        PaletteStore.setLightID(.roseQuartz, defaults: defaults)
        center.post(name: PaletteStore.changed, object: nil)
        XCTAssertEqual(cache.resolved(classic: true, dark: false).signal, 0xC82848)
        XCTAssertEqual(loads, 2)

        // HolidayTheme.changed invalidates immediately.
        defaults.set(HolidayTheme.christmas.rawValue, forKey: HolidayTheme.activeKey)
        center.post(name: HolidayTheme.changed, object: nil)
        XCTAssertEqual(cache.resolved(classic: true, dark: false).signal, 0xC82834)
        XCTAssertEqual(loads, 3)

        // UserDefaults.didChangeNotification invalidates immediately.
        defaults.set(true, forKey: HolidayTheme.decorationsOnlyKey)
        center.post(name: UserDefaults.didChangeNotification, object: defaults)
        XCTAssertEqual(cache.resolved(classic: true, dark: false).signal, 0xC82848)
        XCTAssertEqual(loads, 4)
    }

    func testNewYearHolidayPalettesWCAGAndDecorationsOnly() {
        for classic in [true, false] {
            let light = PaletteResolver.resolve(
                classic: classic, dark: false, lightID: .winterFrost, darkID: .midnightSlate,
                customLight: nil, customDark: nil, activeHoliday: .newYear, decorationsOnly: false
            )
            let dark = PaletteResolver.resolve(
                classic: classic, dark: true, lightID: .winterFrost, darkID: .midnightSlate,
                customLight: nil, customDark: nil, activeHoliday: .newYear, decorationsOnly: false
            )
            XCTAssertGreaterThanOrEqual(light.textContrast, 7.0)
            XCTAssertGreaterThanOrEqual(light.accentContrast, 4.5)
            XCTAssertEqual(light.onFill, 0xFFFFFF)

            XCTAssertGreaterThanOrEqual(dark.textContrast, 7.0)
            XCTAssertGreaterThanOrEqual(dark.accentContrast, 4.5)
            XCTAssertEqual(dark.terminalGround, 0x000000)
            // Bright champagne gold signal must use dark ink on filled buttons.
            XCTAssertEqual(dark.onFill, 0x151B22)
        }

        // Exact token spot-check (Dark Midnight Gold + Light L1 Morning Frost) + Decorations Only preserves user palettes.
        let classicDark = PaletteResolver.newYearHoliday(classic: true, dark: true)
        XCTAssertEqual(classicDark.ground, 0x0B0F1A)
        XCTAssertEqual(classicDark.signal, 0xE8B949)
        let classicLight = PaletteResolver.newYearHoliday(classic: true, dark: false)
        XCTAssertEqual(classicLight.ground, 0xF7F9FC)
        XCTAssertEqual(classicLight.signal, 0x24468E)
        XCTAssertEqual(classicLight.onFill, 0xFFFFFF)
        let pixelDark = PaletteResolver.newYearHoliday(classic: false, dark: true)
        XCTAssertEqual(pixelDark.ground, 0x060810)
        XCTAssertEqual(pixelDark.signal, 0xF5C451)
        XCTAssertEqual(pixelDark.busy, 0x5AD2FF)
        let pixelLight = PaletteResolver.newYearHoliday(classic: false, dark: false)
        XCTAssertEqual(pixelLight.ground, 0xF5F7FB)
        XCTAssertEqual(pixelLight.signal, 0x1E3F8A)
        XCTAssertEqual(pixelLight.busy, 0x147299)

        let decorOnly = PaletteResolver.resolve(
            classic: true, dark: true, lightID: .warmPaper, darkID: .midnightSlate,
            customLight: nil, customDark: nil, activeHoliday: .newYear, decorationsOnly: true
        )
        XCTAssertEqual(decorOnly.ground, 0x0E1621)
        XCTAssertEqual(decorOnly.signal, 0x4EA4F6)
    }
}
