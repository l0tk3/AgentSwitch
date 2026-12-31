import Foundation
import XCTest
@testable import AgentSwitchKit

final class ChristmasScheduleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var calendar: Calendar!

    override func setUp() {
        super.setUp()
        suiteName = "test.holiday.schedule.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        calendar = cal
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        calendar = nil
        super.tearDown()
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }

    func testWindowBoundaries() {
        XCTAssertFalse(HolidayTheme.christmas.isWindow(now: date(2026, 12, 24, 23, 59, 59), calendar: calendar))
        XCTAssertFalse(HolidayTheme.christmas.isWindow(now: date(2026, 12, 25, 7, 59, 59), calendar: calendar))
        XCTAssertTrue(HolidayTheme.christmas.isWindow(now: date(2026, 12, 25, 8, 0, 0), calendar: calendar))
        XCTAssertTrue(HolidayTheme.christmas.isWindow(now: date(2026, 12, 25, 12, 30, 0), calendar: calendar))
        XCTAssertTrue(HolidayTheme.christmas.isWindow(now: date(2026, 12, 25, 23, 59, 59), calendar: calendar))
        XCTAssertFalse(HolidayTheme.christmas.isWindow(now: date(2026, 12, 26, 0, 0, 0), calendar: calendar))
        XCTAssertFalse(HolidayTheme.christmas.isWindow(now: date(2027, 1, 1, 10, 0, 0), calendar: calendar))
        XCTAssertNil(HolidayTheme.none.window(in: 2026, calendar: calendar))
    }

    func testLegacyChristmasAppThemeMigrationRestoresSavedThemeAndAutoExit() {
        // Legacy v1.5.40–v1.5.45 state: auto-entered Christmas on Dec 25 from Dark mode.
        defaults.set("christmas", forKey: AppTheme.key)
        defaults.set("dark", forKey: HolidaySchedule.legacySavedThemeKey)
        defaults.set(2026, forKey: HolidaySchedule.legacyAppliedYearKey)

        XCTAssertTrue(HolidaySchedule.migrateLegacyIfNeeded(defaults: defaults))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: .christmas)), 2026)
        XCTAssertEqual(defaults.string(forKey: HolidayTheme.autoAppliedKey), HolidayTheme.christmas.rawValue)

        // Migration is one-time / idempotent.
        XCTAssertFalse(HolidaySchedule.migrateLegacyIfNeeded(defaults: defaults))

        // On Dec 26 00:00, auto-applied Christmas cleanly turns off while preserving Dark.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
    }

    func testLegacyMigrationFallsBackToLastNonHolidayThemeThenSystem() {
        // Fallback 1: lastNonHolidayTheme when savedTheme is absent (manual early preview in v1.5.40).
        defaults.set("christmas", forKey: AppTheme.key)
        defaults.set("light", forKey: HolidaySchedule.legacyLastNonHolidayThemeKey)

        XCTAssertTrue(HolidaySchedule.migrateLegacyIfNeeded(defaults: defaults))
        XCTAssertEqual(AppTheme.load(from: defaults), .light)
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
        XCTAssertNil(defaults.string(forKey: HolidayTheme.autoAppliedKey), "manual legacy pick stays manual")

        // Fallback 2: corrupted / missing legacy hints fall back to system.
        defaults.removeObject(forKey: HolidayTheme.activeKey)
        defaults.set("christmas", forKey: AppTheme.key)
        defaults.set("christmas", forKey: HolidaySchedule.legacySavedThemeKey)
        XCTAssertTrue(HolidaySchedule.migrateLegacyIfNeeded(defaults: defaults))
        XCTAssertEqual(AppTheme.load(from: defaults), .system)
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
    }

    func testAutoEntersOnDec25AndRestoresOnDec26WithoutDisturbingAppearanceOrPalettes() {
        defaults.set(AppTheme.dark.rawValue, forKey: AppTheme.key)
        defaults.set(LightPalettePreset.winterFrost.rawValue, forKey: LightPalettePreset.key)
        defaults.set(DarkPalettePreset.midnightSlate.rawValue, forKey: DarkPalettePreset.key)

        // Before 08:00: no change.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 7, 59, 59), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)

        // At 08:00: activates Christmas without modifying AppTheme or Light/Dark palettes.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: .christmas)), 2026)
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertEqual(LightPalettePreset.load(from: defaults), .winterFrost)
        XCTAssertEqual(DarkPalettePreset.load(from: defaults), .midnightSlate)

        // Repeated checks on Dec 25 are idempotent.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 14, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)

        // At Dec 26 00:00: resets holiday.active to .none while AppTheme & palettes remain intact.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
        XCTAssertEqual(LightPalettePreset.load(from: defaults), .winterFrost)
        XCTAssertEqual(DarkPalettePreset.load(from: defaults), .midnightSlate)

        // Repeated checks after restoration are idempotent.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 26, 9, 0, 0), defaults: defaults, calendar: calendar))
    }

    func testAutoDisabledPreventsAutoEnter() {
        defaults.set(false, forKey: HolidayTheme.autoKey)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 9, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)
    }

    func testManualDismissalDuringChristmasStaysOffForThatYear() {
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 5, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)

        // User turns holiday Off at 09:00.
        HolidaySchedule.userChose(.none, now: date(2026, 12, 25, 9, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: .christmas)), 2026)

        // Reconcile later on Dec 25 does NOT re-enable it.
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 18, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)

        // Next Christmas (2027) auto-enables again.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2027, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
    }

    func testManualOptOutBeforeReconcileOnDec25PreventsAutoSwitch() {
        HolidaySchedule.userChose(.none, now: date(2026, 12, 25, 8, 5, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 6, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)
    }

    func testOutOfSeasonManualSelectionIsPreserved() {
        // User manually enables Christmas on Dec 27 (out of season).
        HolidaySchedule.userChose(.christmas, now: date(2026, 12, 27, 12, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 27, 13, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)

        // User manually enables Christmas early on Dec 24; stays on until user turns it off.
        defaults.removeObject(forKey: HolidayTheme.appliedYearKey(for: .christmas))
        HolidaySchedule.userChose(.christmas, now: date(2026, 12, 24, 20, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 24, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
    }

    func testNextBoundaryAdvancesAcrossYear() {
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 25, 7, 59, 59), calendar: calendar),
            date(2026, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 25, 8, 0, 0), calendar: calendar),
            date(2026, 12, 26, 0, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 26, 0, 0, 0), calendar: calendar),
            date(2026, 12, 31, 20, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2026, 12, 31, 20, 0, 0), calendar: calendar),
            date(2027, 1, 2, 0, 0, 0)
        )
        XCTAssertEqual(
            HolidaySchedule.nextBoundary(after: date(2027, 1, 2, 12, 0, 0), calendar: calendar),
            date(2027, 12, 25, 8, 0, 0)
        )
    }

    func testNewYearCrossYearWindowAndDismissDoesNotRetriggerAtMidnight() {
        XCTAssertNil(HolidayTheme.newYear.activeWindowYear(at: date(2026, 12, 31, 19, 59, 59), calendar: calendar))
        XCTAssertEqual(HolidayTheme.newYear.activeWindowYear(at: date(2026, 12, 31, 20, 0, 0), calendar: calendar), 2027)
        XCTAssertEqual(HolidayTheme.newYear.activeWindowYear(at: date(2027, 1, 1, 0, 0, 0), calendar: calendar), 2027)
        XCTAssertEqual(HolidayTheme.newYear.activeWindowYear(at: date(2027, 1, 1, 23, 59, 59), calendar: calendar), 2027)
        XCTAssertNil(HolidayTheme.newYear.activeWindowYear(at: date(2027, 1, 2, 0, 0, 0), calendar: calendar))

        // Auto-enables on Dec 31 20:00 and stamps occurrence year 2027.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 31, 20, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: .newYear)), 2027)

        // User dismisses at Dec 31 21:00 -> MUST NOT re-trigger at Jan 1 00:00.
        HolidaySchedule.userChose(.none, now: date(2026, 12, 31, 21, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2027, 1, 1, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)

        // Next New Year's Eve (Dec 31, 2027 20:00) auto-enables cleanly (2028) and restores Jan 2, 2028.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2027, 12, 31, 20, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: .newYear)), 2028)
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2028, 1, 2, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)

        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: date(2026, 12, 31, 20, 0, 0), calendar: calendar), 2027)
        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: date(2027, 1, 1, 12, 0, 0), calendar: calendar), 2027)
        XCTAssertTrue(HolidayTheme.newYear.decorationsActive)
    }

    func testColdNewYearAfterAutoChristmasAndManualHolidayPreservation() {
        // 1. Auto-applied Christmas skipped across Dec 26 -> cold launch on Dec 31 clears expired Christmas and enters New Year cleanly.
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 25, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2026, 12, 31, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2027, 1, 1, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
        XCTAssertTrue(HolidaySchedule.reconcile(now: date(2027, 1, 2, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .none)

        // 2. Manual Christmas selection survives New Year window without burning New Year's applied year.
        defaults.removePersistentDomain(forName: suiteName)
        HolidaySchedule.userChose(.christmas, now: date(2026, 12, 28, 21, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 31, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)
        XCTAssertEqual(defaults.integer(forKey: HolidayTheme.appliedYearKey(for: .newYear)), 0)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2027, 1, 2, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .christmas)

        // 3. Manual New Year selection survives Christmas window.
        defaults.removePersistentDomain(forName: suiteName)
        HolidaySchedule.userChose(.newYear, now: date(2026, 12, 20, 21, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 25, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
        XCTAssertFalse(HolidaySchedule.reconcile(now: date(2026, 12, 27, 21, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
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
        XCTAssertEqual(HolidayTheme.currentActive(defaults: defaults), .newYear)
        XCTAssertEqual(HolidayTheme.newYearDisplayYear(at: dec31, calendar: islamic), 2027)
        XCTAssertEqual(HolidaySchedule.nextBoundary(after: dec31, calendar: islamic), jan2)
    }
}
