import XCTest
@testable import AgentSwitchMacCore

final class ChristmasScheduleTests: XCTestCase {
    private var calendar: Calendar!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        calendar = cal
        suiteName = "ChristmasScheduleTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    func testAppThemeIsStrictlyThreeBrightnessModes() {
        XCTAssertEqual(AppTheme.allCases, [.system, .light, .dark])
        XCTAssertEqual(AppTheme.system.label, "System")
        XCTAssertEqual(AppTheme.light.label, "Light")
        XCTAssertEqual(AppTheme.dark.label, "Dark")

        defaults.set(AppTheme.light.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(AppTheme.load(from: defaults), .light)
    }

    func testLegacyChristmasAppThemeMigrationRestoresBrightnessAndActivatesHoliday() {
        defaults.set("christmas", forKey: AppTheme.key)
        defaults.set(AppTheme.dark.rawValue, forKey: ChristmasSchedule.savedThemeKey)
        defaults.set(2026, forKey: ChristmasSchedule.appliedYearKey)

        XCTAssertTrue(HolidaySchedule.migrateLegacyTheme(defaults: defaults))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertEqual(defaults.string(forKey: AppTheme.key), AppTheme.dark.rawValue)
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: HolidayTheme.christmas.id)), 2026)
        XCTAssertTrue(defaults.bool(forKey: HolidayTheme.autoAppliedKey))

        // Migration is idempotent.
        XCTAssertFalse(HolidaySchedule.migrateLegacyTheme(defaults: defaults))
    }

    func testLegacyChristmasMigrationFallbacksWhenSavedThemeMissing() {
        defaults.set("christmas", forKey: AppTheme.key)
        defaults.set(AppTheme.light.rawValue, forKey: ChristmasSchedule.lastNonHolidayThemeKey)

        XCTAssertTrue(HolidaySchedule.migrateLegacyTheme(defaults: defaults))
        XCTAssertEqual(AppTheme.load(from: defaults), .light)
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
        XCTAssertFalse(defaults.bool(forKey: HolidayTheme.autoAppliedKey))

        // Without either fallback, defaults to .system.
        let suite2 = "ChristmasScheduleTests.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite2)!
        defer { defaults2.removePersistentDomain(forName: suite2) }
        defaults2.set("christmas", forKey: AppTheme.key)
        XCTAssertTrue(HolidaySchedule.migrateLegacyTheme(defaults: defaults2))
        XCTAssertEqual(AppTheme.load(from: defaults2), .system)
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults2), .christmas)
    }

    func testCLIOverrideAppThemeChristmasActivatesHolidayWithoutMutatingStorage() {
        let std = UserDefaults.standard
        let keptArgs = std.volatileDomain(forName: UserDefaults.argumentDomain)
        let savedActive = std.object(forKey: HolidayTheme.activeKey)
        let savedTheme = std.object(forKey: AppTheme.key)
        defer {
            std.setVolatileDomain(keptArgs, forName: UserDefaults.argumentDomain)
            if let savedActive { std.set(savedActive, forKey: HolidayTheme.activeKey) }
            else { std.removeObject(forKey: HolidayTheme.activeKey) }
            if let savedTheme { std.set(savedTheme, forKey: AppTheme.key) }
            else { std.removeObject(forKey: AppTheme.key) }
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
        }

        std.removeObject(forKey: HolidayTheme.activeKey)
        std.set(AppTheme.light.rawValue, forKey: AppTheme.key)
        var args = keptArgs
        args[AppTheme.key] = "christmas"
        args.removeValue(forKey: HolidayTheme.activeKey)
        std.setVolatileDomain(args, forName: UserDefaults.argumentDomain)

        XCTAssertEqual(HolidaySchedule.loadActive(from: std), .christmas)
        XCTAssertFalse(HolidaySchedule.migrateLegacyTheme(defaults: std))
        XCTAssertNil(std.object(forKey: HolidayTheme.activeKey))
    }

    func testWindowBoundaries() {
        XCTAssertNil(HolidaySchedule.activeHoliday(at: date(2026, 12, 24, 23, 59, 59), calendar: calendar))
        XCTAssertNil(HolidaySchedule.activeHoliday(at: date(2026, 12, 25, 0, 0, 0), calendar: calendar))
        XCTAssertNil(HolidaySchedule.activeHoliday(at: date(2026, 12, 25, 7, 59, 59), calendar: calendar))
        XCTAssertEqual(HolidaySchedule.activeHoliday(at: date(2026, 12, 25, 8, 0, 0), calendar: calendar), .christmas)
        XCTAssertEqual(HolidaySchedule.activeHoliday(at: date(2026, 12, 25, 12, 30, 0), calendar: calendar), .christmas)
        XCTAssertEqual(HolidaySchedule.activeHoliday(at: date(2026, 12, 25, 23, 59, 59), calendar: calendar), .christmas)
        XCTAssertNil(HolidaySchedule.activeHoliday(at: date(2026, 12, 26, 0, 0, 0), calendar: calendar))
        XCTAssertEqual(HolidaySchedule.activeHoliday(at: date(2027, 1, 1, 10, 0, 0), calendar: calendar), .newYear)
        XCTAssertNil(HolidaySchedule.activeHoliday(at: date(2027, 1, 2, 0, 0, 0), calendar: calendar))
    }

    func testAutoEntersOnDec25AndExitsOnDec26WithoutDisturbingAppearanceOrPalettes() {
        defaults.set(AppTheme.dark.rawValue, forKey: AppTheme.key)
        PaletteStore.setLightID(.warmPaper, defaults: defaults)
        PaletteStore.setDarkID(.midnightSlate, defaults: defaults)

        // Before 08:00: no change.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 7, 59, 59), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)

        // At 08:00: auto-enables Christmas; AppTheme and Light/Dark palettes are untouched.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertEqual(PaletteStore.loadLightID(from: defaults), .warmPaper)
        XCTAssertEqual(PaletteStore.loadDarkID(from: defaults), .midnightSlate)

        // Repeated checks on Dec 25 are idempotent.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 14, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)

        // At Dec 26 00:00: resets holiday.active to .none, leaving AppTheme & palettes intact.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertEqual(PaletteStore.loadLightID(from: defaults), .warmPaper)
        XCTAssertEqual(PaletteStore.loadDarkID(from: defaults), .midnightSlate)

        // Repeated checks after exit are idempotent.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 26, 9, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)
    }

    func testManualDismissalDuringHolidayStaysOffThatYear() {
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 5, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)

        HolidaySchedule.userChose(.none, now: date(2026, 12, 25, 9, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)

        // Reconcile later on Dec 25 does NOT re-enable Christmas in 2026.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 18, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)

        // Next Christmas (2027) auto-enables again.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2027, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
    }

    func testManualOutOfSeasonHolidayIsPreservedAcrossReconcile() {
        // User manually enables Christmas in June.
        HolidaySchedule.userChose(.christmas, now: date(2026, 6, 15, 12, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)

        // Reconcile outside Dec 25 MUST NOT clear a manual choice.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 6, 16, 9, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)

        // Even after Dec 26, manual selection stays on until user turns it off.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 26, 1, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
    }

    func testAutoDisabledSkipsAutoEnableOnDec25() {
        HolidaySchedule.setAutoEnabled(false, defaults: defaults)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 5, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)
    }

    func testNextBoundaryProgression() {
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 1, 1, 0, 0, 0), calendar: calendar),
            date(2026, 1, 2, 0, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 1, 2, 0, 0, 0), calendar: calendar),
            date(2026, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 25, 7, 59, 59), calendar: calendar),
            date(2026, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 25, 8, 0, 0), calendar: calendar),
            date(2026, 12, 26, 0, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 25, 23, 59, 59), calendar: calendar),
            date(2026, 12, 26, 0, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 26, 0, 0, 0), calendar: calendar),
            date(2026, 12, 31, 20, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 31, 23, 59, 59), calendar: calendar),
            date(2027, 1, 2, 0, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2027, 1, 2, 0, 0, 0), calendar: calendar),
            date(2027, 12, 25, 8, 0, 0)
        )
    }

    func testThemeCacheHitsAndInvalidatesOnNotifications() {
        let center = NotificationCenter()
        var loads = 0
        let cache = ThemeCache(defaults: defaults, center: center) { store in
            loads += 1
            return AppTheme.load(from: store)
        }

        defaults.set(AppTheme.light.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(cache.value, .light)
        XCTAssertEqual(loads, 1)

        XCTAssertEqual(cache.value, .light)
        XCTAssertEqual(loads, 1)

        defaults.set(AppTheme.dark.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(cache.value, .light)
        XCTAssertEqual(loads, 1)

        center.post(name: UserDefaults.didChangeNotification, object: defaults)
        XCTAssertEqual(cache.value, .dark)
        XCTAssertEqual(loads, 2)

        defaults.set(AppTheme.system.rawValue, forKey: AppTheme.key)
        center.post(name: AppTheme.changed, object: nil)
        XCTAssertEqual(cache.value, .system)
        XCTAssertEqual(loads, 3)

        defaults.removeObject(forKey: AppTheme.key)
        defaults.set(false, forKey: MainPage.followSystemKey)
        center.post(name: AppTheme.changed, object: nil)
        XCTAssertEqual(cache.value, .dark)
        XCTAssertEqual(loads, 4)
    }

    func testAppThemeCurrentCacheAndLegacyFallback() {
        let std = UserDefaults.standard
        let savedTheme = std.object(forKey: AppTheme.key)
        let savedFollow = std.object(forKey: MainPage.followSystemKey)
        defer {
            if let savedTheme { std.set(savedTheme, forKey: AppTheme.key) }
            else { std.removeObject(forKey: AppTheme.key) }
            if let savedFollow { std.set(savedFollow, forKey: MainPage.followSystemKey) }
            else { std.removeObject(forKey: MainPage.followSystemKey) }
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
        }

        std.set(AppTheme.light.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(AppTheme.current, .light)
        XCTAssertEqual(AppTheme.current, .light)

        std.set(AppTheme.dark.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(AppTheme.current, .dark)

        std.removeObject(forKey: AppTheme.key)
        std.set(false, forKey: MainPage.followSystemKey)
        XCTAssertEqual(AppTheme.current, .dark)

        std.set(true, forKey: MainPage.followSystemKey)
        XCTAssertEqual(AppTheme.current, .system)
    }

    func testChristmasMotionPolicyGates() {
        XCTAssertTrue(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false,
            reduceMotion: false,
            lowPowerMode: false,
            onScreen: true,
            windowVisible: true,
            windowMiniaturized: false
        ))

        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: true, reduceMotion: false, lowPowerMode: false,
            onScreen: true, windowVisible: true, windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false, reduceMotion: true, lowPowerMode: false,
            onScreen: true, windowVisible: true, windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false, reduceMotion: false, lowPowerMode: true,
            onScreen: true, windowVisible: true, windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false, reduceMotion: false, lowPowerMode: false,
            onScreen: false, windowVisible: true, windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false, reduceMotion: false, lowPowerMode: false,
            onScreen: true, windowVisible: false, windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false, reduceMotion: false, lowPowerMode: false,
            onScreen: true, windowVisible: true, windowMiniaturized: true
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false, reduceMotion: false, lowPowerMode: false,
            onScreen: true, windowVisible: true, windowMiniaturized: false,
            appActive: false
        ))
    }

    func testNewYearCrossYearWindowAndDismissDoesNotRetriggerAtMidnight() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
            cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min, second: 0))!
        }

        // Boundaries: Dec 31 19:59 -> nil; Dec 31 20:00 -> .newYear (occurrence 2027);
        // Jan 1 00:00 & 23:59 -> .newYear (occurrence 2027); Jan 2 00:00 -> nil.
        XCTAssertNil(HolidaySchedule.activeOccurrence(at: at(2026, 12, 31, 19, 59), calendar: cal))
        let eve = HolidaySchedule.activeOccurrence(at: at(2026, 12, 31, 20, 0), calendar: cal)
        XCTAssertEqual(eve?.holiday, .newYear)
        XCTAssertEqual(eve?.year, 2027)
        let jan1Midnight = HolidaySchedule.activeOccurrence(at: at(2027, 1, 1, 0, 0), calendar: cal)
        XCTAssertEqual(jan1Midnight?.holiday, .newYear)
        XCTAssertEqual(jan1Midnight?.year, 2027)
        let jan1Late = HolidaySchedule.activeOccurrence(at: at(2027, 1, 1, 23, 59), calendar: cal)
        XCTAssertEqual(jan1Late?.holiday, .newYear)
        XCTAssertEqual(jan1Late?.year, 2027)
        XCTAssertNil(HolidaySchedule.activeOccurrence(at: at(2027, 1, 2, 0, 0), calendar: cal))

        // Auto-enables on Dec 31 20:00.
        XCTAssertTrue(HolidaySchedule.reconcile(now: at(2026, 12, 31, 20, 0), defaults: defaults, calendar: cal))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: HolidayTheme.newYear.id)), 2027)

        // User dismisses at Dec 31 21:00 -> MUST NOT re-trigger at Jan 1 00:00!
        HolidaySchedule.userChose(.none, now: at(2026, 12, 31, 21, 0), defaults: defaults, calendar: cal)
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)
        XCTAssertFalse(HolidaySchedule.reconcile(now: at(2027, 1, 1, 0, 0), defaults: defaults, calendar: cal))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)

        // Next New Year's Eve (Dec 31, 2027 20:00) auto-enables cleanly (occurrence 2028) and restores Jan 2, 2028.
        XCTAssertTrue(HolidaySchedule.reconcile(now: at(2027, 12, 31, 20, 0), defaults: defaults, calendar: cal))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: HolidayTheme.newYear.id)), 2028)
        XCTAssertTrue(HolidaySchedule.reconcile(now: at(2028, 1, 2, 0, 0), defaults: defaults, calendar: cal))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)

        // Next boundary & display year checks across year rollover.
        XCTAssertEqual(HolidaySchedule.nextBoundary(after: at(2026, 12, 31, 12, 0), calendar: cal), at(2026, 12, 31, 20, 0))
        XCTAssertEqual(HolidaySchedule.nextBoundary(after: at(2026, 12, 31, 21, 0), calendar: cal), at(2027, 1, 2, 0, 0))
        XCTAssertEqual(HolidaySchedule.nextBoundary(after: at(2027, 1, 1, 9, 0), calendar: cal), at(2027, 1, 2, 0, 0))
        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: at(2026, 12, 31, 20, 0), calendar: cal), 2027)
        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: at(2027, 1, 1, 10, 0), calendar: cal), 2027)
        XCTAssertTrue(HolidayTheme.newYear.decorationsActive)
        XCTAssertFalse(HolidayTheme.none.decorationsActive)
    }

    func testColdNewYearAfterAutoChristmasAndManualHolidayPreservation() {
        // 1. Auto-applied Christmas skipped across Dec 26 -> cold launch on Dec 31 clears expired Christmas and enters New Year cleanly.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 25, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 31, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2027, 1, 1, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2027, 1, 2, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .none)

        // 2. Manual Christmas selection survives New Year window without burning New Year's applied year.
        defaults.removePersistentDomain(forName: suiteName)
        HolidaySchedule.userChose(.christmas, now: date(2026, 12, 28, 21, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 31, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: HolidayTheme.newYear.id)), 0)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2027, 1, 2, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .christmas)

        // 3. Manual New Year selection survives Christmas window.
        defaults.removePersistentDomain(forName: suiteName)
        HolidaySchedule.userChose(.newYear, now: date(2026, 12, 20, 21, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 27, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
    }

    func testNonGregorianCalendarsUseGregorianHolidayWindowsAndDisplayYear() {
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        var greg = Calendar(identifier: .gregorian)
        greg.timeZone = shanghai
        let dec31 = greg.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 21, minute: 0, second: 0))!
        let jan2 = greg.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 0, minute: 0, second: 0))!

        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = shanghai
        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: dec31, calendar: buddhist), 2027)
        XCTAssertEqual(HolidaySchedule.nextBoundary(after: dec31, calendar: buddhist), jan2)

        var islamic = Calendar(identifier: .islamicCivil)
        islamic.timeZone = shanghai
        XCTAssertTrue(HolidaySchedule.reconcile(now: dec31, defaults: defaults, calendar: islamic))
        XCTAssertEqual(HolidaySchedule.loadActive(from: defaults), .newYear)
        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: dec31, calendar: islamic), 2027)
        XCTAssertEqual(HolidaySchedule.nextBoundary(after: dec31, calendar: islamic), jan2)
    }
}
