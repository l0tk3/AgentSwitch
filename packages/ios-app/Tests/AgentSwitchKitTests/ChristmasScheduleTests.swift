import Foundation
import XCTest
@testable import AgentSwitchKit

final class ChristmasScheduleTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var calendar: Calendar!

    override func setUp() {
        super.setUp()
        suiteName = "test.christmas.schedule.\(UUID().uuidString)"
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
        XCTAssertFalse(ChristmasSchedule.isWindow(now: date(2026, 12, 24, 23, 59, 59), calendar: calendar))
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

        // Dec 25 window marks 2026 and records Dark as the restore target without claiming a theme change.
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 25, 8, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(defaults.integer(forKey: ChristmasSchedule.appliedYearKey), 2026)
        XCTAssertEqual(defaults.string(forKey: ChristmasSchedule.savedThemeKey), AppTheme.dark.rawValue)

        // Dec 26 restores Dark cleanly.
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .dark)
    }

    func testManualChristmasOutsideWindowIsNotDisturbedWithoutSavedTheme() {
        ChristmasSchedule.userChose(.christmas, now: date(2026, 12, 27, 12, 0, 0), defaults: defaults, calendar: calendar)
        XCTAssertFalse(ChristmasSchedule.reconcile(now: date(2026, 12, 27, 13, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .christmas)
    }

    func testCorruptedSavedThemeFallsBackToSystem() {
        defaults.set(AppTheme.christmas.rawValue, forKey: AppTheme.key)
        defaults.set(AppTheme.christmas.rawValue, forKey: ChristmasSchedule.savedThemeKey)
        XCTAssertTrue(ChristmasSchedule.reconcile(now: date(2026, 12, 26, 0, 0, 0), defaults: defaults, calendar: calendar))
        XCTAssertEqual(AppTheme.load(from: defaults), .system)
    }

    func testNextBoundaryAdvancesAcrossYear() {
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 25, 7, 59, 59), calendar: calendar),
            date(2026, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 25, 8, 0, 0), calendar: calendar),
            date(2026, 12, 26, 0, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2026, 12, 26, 0, 0, 0), calendar: calendar),
            date(2027, 12, 25, 8, 0, 0)
        )
        XCTAssertEqual(
            ChristmasSchedule.nextBoundary(after: date(2027, 1, 2, 12, 0, 0), calendar: calendar),
            date(2027, 12, 25, 8, 0, 0)
        )
    }
}
