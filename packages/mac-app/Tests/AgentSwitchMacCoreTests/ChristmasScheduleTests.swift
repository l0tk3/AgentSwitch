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

    func testAppThemeChristmasMetadataAndPageBehaviour() {
        XCTAssertEqual(AppTheme.allCases, [.system, .light, .dark, .christmas])
        XCTAssertEqual(AppTheme.christmas.rawValue, "christmas")
        XCTAssertEqual(AppTheme.christmas.label, "Christmas")
        XCTAssertTrue(AppTheme.christmas.isChristmas)
        XCTAssertFalse(AppTheme.system.isChristmas)
        XCTAssertFalse(AppTheme.light.isChristmas)
        XCTAssertFalse(AppTheme.dark.isChristmas)

        defaults.set(AppTheme.christmas.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)
    }

    func testWindowBoundaries() {
        XCTAssertFalse(ChristmasSchedule.isWindow(now: date(2026, 12, 24, 23, 59, 59), calendar: calendar))
        XCTAssertFalse(ChristmasSchedule.isWindow(now: date(2026, 12, 25, 0, 0, 0), calendar: calendar))
        XCTAssertFalse(ChristmasSchedule.isWindow(now: date(2026, 12, 25, 7, 59, 59), calendar: calendar))
        XCTAssertTrue(ChristmasSchedule.isWindow(now: date(2026, 12, 25, 8, 0, 0), calendar: calendar))
        XCTAssertTrue(ChristmasSchedule.isWindow(now: date(2026, 12, 25, 12, 30, 0), calendar: calendar))
        XCTAssertTrue(ChristmasSchedule.isWindow(now: date(2026, 12, 25, 23, 59, 59), calendar: calendar))
        XCTAssertFalse(ChristmasSchedule.isWindow(now: date(2026, 12, 26, 0, 0, 0), calendar: calendar))
        XCTAssertFalse(ChristmasSchedule.isWindow(now: date(2027, 1, 1, 10, 0, 0), calendar: calendar))
    }

    func testAutoEntersOnDec25AndRestoresOnDec26() {
        defaults.set(AppTheme.dark.rawValue, forKey: AppTheme.key)

        // Before 08:00: no change.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 7, 59, 59), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)

        // At 08:00: switches to Christmas, remembers Dark, marks 2026.
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)
        XCTAssertEqual(defaults.integer(forKey: ChristmasSchedule.appliedYearKey), 2026)
        XCTAssertEqual(defaults.string(forKey: ChristmasSchedule.savedThemeKey), AppTheme.dark.rawValue)

        // Repeated checks on Dec 25 are idempotent.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 14, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)

        // At Dec 26 00:00: restores Dark and clears savedTheme.
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertNil(defaults.string(forKey: ChristmasSchedule.savedThemeKey))

        // Repeated checks after restoration are idempotent.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 26, 9, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
    }

    func testManualOverrideDuringChristmasIsRespected() {
        defaults.set(AppTheme.system.rawValue, forKey: AppTheme.key)
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 8, 5, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)

        // User switches back to Light at 09:00.
        ChristmasSchedule.userChose(.light, now: date(2026, 12, 25, 9, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(AppTheme.load(from: defaults), .light)
        XCTAssertNil(defaults.string(forKey: ChristmasSchedule.savedThemeKey))
        XCTAssertEqual(defaults.string(forKey: ChristmasSchedule.lastNonHolidayThemeKey), AppTheme.light.rawValue)
        XCTAssertEqual(defaults.integer(forKey: ChristmasSchedule.appliedYearKey), 2026)

        // Auto-switch does NOT override the user's choice later on Dec 25.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 18, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .light)

        // Dec 26 does not disturb the user's chosen Light theme.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 26, 0, 1, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .light)

        // Next Christmas (2027) auto-switches again, saving Light.
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2027, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)
        XCTAssertEqual(defaults.string(forKey: ChristmasSchedule.savedThemeKey), AppTheme.light.rawValue)
    }

    func testManualOptOutBeforeReconcileOnDec25PreventsAutoSwitch() {
        // User launches/switches to Dark on Dec 25 at 08:05 before reconcile runs.
        ChristmasSchedule.userChose(.dark, now: date(2026, 12, 25, 8, 5, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 8, 6, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
    }

    func testManualChristmasBeforeHolidayRestoresLastNonHolidayThemeOnDec26() {
        defaults.set(AppTheme.dark.rawValue, forKey: AppTheme.key)

        // User previews Christmas early on Dec 24.
        ChristmasSchedule.userChose(.christmas, now: date(2026, 12, 24, 20, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)
        XCTAssertEqual(defaults.string(forKey: ChristmasSchedule.lastNonHolidayThemeKey), AppTheme.dark.rawValue)
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 24, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)

        // Entering the Dec 25 window records savedTheme = dark without double-notifying.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(defaults.string(forKey: ChristmasSchedule.savedThemeKey), AppTheme.dark.rawValue)
        XCTAssertEqual(defaults.integer(forKey: ChristmasSchedule.appliedYearKey), 2026)

        // Dec 26 restores Dark cleanly.
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
    }

    func testNextBoundaryProgression() {
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 1, 1, 0, 0, 0), calendar: calendar),
            date(2026, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 25, 7, 59, 59), calendar: calendar),
            date(2026, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 25, 8, 0, 0), calendar: calendar),
            date(2026, 12, 26, 0, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 25, 23, 59, 59), calendar: calendar),
            date(2026, 12, 26, 0, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 26, 0, 0, 0), calendar: calendar),
            date(2027, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 31, 23, 59, 59), calendar: calendar),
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

        defaults.set(AppTheme.christmas.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(cache.value, .christmas)
        XCTAssertEqual(loads, 1)

        // Second read hits in-memory cache without re-reading UserDefaults.
        XCTAssertEqual(cache.value, .christmas)
        XCTAssertEqual(loads, 1)

        // Mutating UserDefaults without notification still returns cached value until invalidated.
        defaults.set(AppTheme.dark.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(cache.value, .christmas)
        XCTAssertEqual(loads, 1)

        // UserDefaults.didChangeNotification invalidates cache.
        center.post(name: UserDefaults.didChangeNotification, object: defaults)
        XCTAssertEqual(cache.value, .dark)
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(cache.value, .dark)
        XCTAssertEqual(loads, 2)

        // AppTheme.changed invalidates cache.
        defaults.set(AppTheme.light.rawValue, forKey: AppTheme.key)
        center.post(name: AppTheme.changed, object: nil)
        XCTAssertEqual(cache.value, .light)
        XCTAssertEqual(loads, 3)

        // Legacy pagesFollowSystem == false fallback when appTheme is unset.
        defaults.removeObject(forKey: AppTheme.key)
        defaults.set(false, forKey: MainPage.followSystemKey)
        center.post(name: AppTheme.changed, object: nil)
        XCTAssertEqual(cache.value, .dark)
        XCTAssertEqual(loads, 4)

        defaults.set(true, forKey: MainPage.followSystemKey)
        center.post(name: UserDefaults.didChangeNotification, object: defaults)
        XCTAssertEqual(cache.value, .system)
        XCTAssertEqual(loads, 5)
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

        std.set(AppTheme.christmas.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(AppTheme.current, .christmas)
        XCTAssertEqual(AppTheme.current, .christmas)

        std.set(AppTheme.light.rawValue, forKey: AppTheme.key)
        XCTAssertEqual(AppTheme.current, .light)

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
            previewOnly: true,
            reduceMotion: false,
            lowPowerMode: false,
            onScreen: true,
            windowVisible: true,
            windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false,
            reduceMotion: true,
            lowPowerMode: false,
            onScreen: true,
            windowVisible: true,
            windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false,
            reduceMotion: false,
            lowPowerMode: true,
            onScreen: true,
            windowVisible: true,
            windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false,
            reduceMotion: false,
            lowPowerMode: false,
            onScreen: false,
            windowVisible: true,
            windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false,
            reduceMotion: false,
            lowPowerMode: false,
            onScreen: true,
            windowVisible: false,
            windowMiniaturized: false
        ))
        XCTAssertFalse(ChristmasMotionPolicy.shouldAnimate(
            previewOnly: false,
            reduceMotion: false,
            lowPowerMode: false,
            onScreen: true,
            windowVisible: true,
            windowMiniaturized: true
        ))
    }
}
