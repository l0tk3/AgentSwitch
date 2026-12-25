import Foundation

/// Pure holiday scheduler for `AppTheme.christmas`: automatically enters the Christmas theme on Dec 25 at 08:00 local
/// time, respects manual user overrides throughout the day, and restores the user's previous theme on Dec 26 at 00:00.
public enum ChristmasSchedule {
    public static let appliedYearKey = "holiday.christmas.appliedYear"
    public static let savedThemeKey = "holiday.christmas.savedTheme"
    public static let lastNonHolidayThemeKey = "holiday.christmas.lastNonHolidayTheme"

    /// True during Dec 25 08:00:00 (inclusive) ..< Dec 26 00:00:00 (exclusive) in `calendar`.
    public static func isWindow(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let comps = calendar.dateComponents([.month, .day, .hour], from: now)
        return comps.month == 12 && comps.day == 25 && (comps.hour ?? 0) >= 8
    }

    /// Persists a user's manual theme choice from Settings and updates holiday override state so auto-switch respects it.
    public static func userChose(
        _ theme: AppTheme,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current
    ) {
        let previous = AppTheme.load(from: defaults)
        defaults.set(theme.rawValue, forKey: AppTheme.key)
        if theme != .christmas {
            defaults.set(theme.rawValue, forKey: lastNonHolidayThemeKey)
            defaults.removeObject(forKey: savedThemeKey)
            if isWindow(now: now, calendar: calendar) {
                defaults.set(calendar.component(.year, from: now), forKey: appliedYearKey)
            }
        } else if previous != .christmas {
            defaults.set(previous.rawValue, forKey: lastNonHolidayThemeKey)
        }
    }

    /// Reconciles `AppTheme` against the Christmas schedule window. Returns `true` iff the active `AppTheme` changed.
    @discardableResult
    public static func reconcile(
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current
    ) -> Bool {
        if isWindow(now: now, calendar: calendar) {
            let year = calendar.component(.year, from: now)
            guard defaults.integer(forKey: appliedYearKey) != year else { return false }
            let current = AppTheme.load(from: defaults)
            let saved = current == .christmas
                ? (defaults.string(forKey: lastNonHolidayThemeKey) ?? AppTheme.system.rawValue)
                : current.rawValue
            defaults.set(saved, forKey: savedThemeKey)
            defaults.set(year, forKey: appliedYearKey)
            if current != .christmas {
                defaults.set(AppTheme.christmas.rawValue, forKey: AppTheme.key)
                return true
            }
            return false
        }

        if let saved = defaults.string(forKey: savedThemeKey) {
            defaults.removeObject(forKey: savedThemeKey)
            if AppTheme.load(from: defaults) == .christmas {
                let candidate = AppTheme(rawValue: saved) ?? .system
                let restored: AppTheme = candidate == .christmas ? .system : candidate
                defaults.set(restored.rawValue, forKey: AppTheme.key)
                return true
            }
        }
        return false
    }

    /// Exact next schedule transition strictly after `now` (`Dec 25 08:00:00` or `Dec 26 00:00:00` local time).
    public static func nextBoundary(after now: Date, calendar: Calendar = .current) -> Date {
        let year = calendar.component(.year, from: now)
        let start = boundary(year: year, day: 25, hour: 8, calendar: calendar)
        if now < start { return start }
        let end = boundary(year: year, day: 26, hour: 0, calendar: calendar)
        if now < end { return end }
        return boundary(year: year + 1, day: 25, hour: 8, calendar: calendar)
    }

    private static func boundary(year: Int, day: Int, hour: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: 12, day: day, hour: hour, minute: 0, second: 0))
            ?? Date(timeIntervalSinceNow: 86_400)
    }
}

/// Pure policy deciding whether Christmas decorative Core Animation layers should animate.
/// Returns `true` only when every gate allows motion; otherwise layers pause on their static fallback.
public enum ChristmasMotionPolicy {
    public static func shouldAnimate(
        previewOnly: Bool,
        reduceMotion: Bool,
        lowPowerMode: Bool,
        onScreen: Bool,
        windowVisible: Bool,
        windowMiniaturized: Bool
    ) -> Bool {
        !previewOnly && !reduceMotion && !lowPowerMode && onScreen && windowVisible && !windowMiniaturized
    }
}
