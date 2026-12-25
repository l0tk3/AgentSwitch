import Foundation

/// Extensible registry of seasonal holiday themes (`#5564`), decoupled from `AppTheme` (`System`/`Light`/`Dark`)
/// and from the user's permanent Light/Dark color palettes.
public enum HolidayTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case none
    case christmas

    /// Shared cross-platform storage keys (Mac / iOS / Android).
    public static let autoKey = "holiday.auto"
    public static let activeKey = "holiday.active"
    public static let decorationsOnlyKey = "holiday.decorationsOnly"
    /// Tracks which holiday was auto-applied by `HolidaySchedule.reconcile`, so out-of-season manual picks stay on
    /// while auto-applied holidays turn off cleanly once their window ends.
    public static let autoAppliedKey = "holiday.autoApplied"

    public static func appliedYearKey(for holiday: HolidayTheme) -> String {
        "holiday.applied.\(holiday.rawValue).year"
    }

    /// Seasonal holidays (excluding `.none`), evaluated in registry order.
    public static var seasonalCases: [HolidayTheme] {
        allCases.filter { $0 != .none }
    }

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: "Off"
        case .christmas: "Christmas"
        }
    }

    public var subtitle: String {
        switch self {
        case .none: "Use your chosen Light & Dark palettes"
        case .christmas: "Dec 25 · Festive palette & seasonal decorations"
        }
    }

    public var isChristmas: Bool { self == .christmas }

    /// Whether seasonal decorations (winter sky, snowfall, fairy lights, snowdrifts, Santa hats) should render.
    public var decorationsActive: Bool { self == .christmas }

    /// Local-time active window for this holiday in `year`, or `nil` for `.none`.
    public func window(in year: Int, calendar: Calendar = .current) -> DateInterval? {
        switch self {
        case .none:
            return nil
        case .christmas:
            guard let start = calendar.date(from: DateComponents(year: year, month: 12, day: 25, hour: 8, minute: 0, second: 0)),
                  let end = calendar.date(from: DateComponents(year: year, month: 12, day: 26, hour: 0, minute: 0, second: 0))
            else { return nil }
            return DateInterval(start: start, end: end)
        }
    }

    /// True when `now` falls within `[start, end)` of this holiday's window in `calendar`.
    public func isWindow(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let year = calendar.component(.year, from: now)
        for candidate in [year - 1, year, year + 1] {
            if let interval = window(in: candidate, calendar: calendar), now >= interval.start && now < interval.end {
                return true
            }
        }
        return false
    }

    public static func load(_ raw: String?) -> HolidayTheme {
        raw.flatMap(HolidayTheme.init(rawValue:)) ?? .none
    }

    /// True when launched with legacy CLI / preview override `-appTheme christmas` in `NSArgumentDomain`.
    public static func isLaunchChristmasOverride(defaults: UserDefaults = .standard) -> Bool {
        guard defaults === UserDefaults.standard else { return false }
        let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        return (args[AppTheme.key] as? String) == HolidayTheme.christmas.rawValue
    }

    /// Effective active holiday, honoring legacy `-appTheme christmas` launch overrides without mutating storage.
    public static func currentActive(defaults: UserDefaults = .standard) -> HolidayTheme {
        if isLaunchChristmasOverride(defaults: defaults) {
            let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            if let explicit = args[activeKey] as? String {
                return load(explicit)
            }
            return .christmas
        }
        return load(defaults.string(forKey: activeKey))
    }

    public static func isAutoEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoKey) == nil ? true : defaults.bool(forKey: autoKey)
    }

    public static func isDecorationsOnly(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: decorationsOnlyKey)
    }
}

/// Pure scheduler & legacy migrator for `HolidayTheme` (`#5564`):
/// - One-time migration from legacy `appTheme == "christmas"` into `holiday.active = "christmas"` + restored `appTheme`
/// - Auto-enables seasonal holidays on entry into their local window when `holiday.auto` is ON
/// - Respects manual dismissal during the window (never re-enables the same year)
/// - Restores to `.none` after the window ONLY when auto-applied (preserves out-of-season manual picks)
/// - Never overwrites `AppTheme` or Light/Dark color palettes
public enum HolidaySchedule {
    public static let legacyAppliedYearKey = "holiday.christmas.appliedYear"
    public static let legacySavedThemeKey = "holiday.christmas.savedTheme"
    public static let legacyLastNonHolidayThemeKey = "holiday.christmas.lastNonHolidayTheme"

    /// One-time migration from `v1.5.40`–`v1.5.45` (`appTheme == "christmas"`, `holiday.christmas.appliedYear`).
    /// Returns `true` if `appTheme` or `holiday.active` was migrated.
    @discardableResult
    public static func migrateLegacyIfNeeded(defaults: UserDefaults = .standard) -> Bool {
        let christmasYearKey = HolidayTheme.appliedYearKey(for: .christmas)
        if defaults.integer(forKey: christmasYearKey) == 0 {
            let legacyYear = defaults.integer(forKey: legacyAppliedYearKey)
            if legacyYear > 0 {
                defaults.set(legacyYear, forKey: christmasYearKey)
            }
        }

        guard !HolidayTheme.isLaunchChristmasOverride(defaults: defaults),
              defaults.string(forKey: AppTheme.key) == HolidayTheme.christmas.rawValue
        else { return false }

        if defaults.string(forKey: HolidayTheme.activeKey) == nil {
            defaults.set(HolidayTheme.christmas.rawValue, forKey: HolidayTheme.activeKey)
            if defaults.string(forKey: legacySavedThemeKey) != nil {
                defaults.set(HolidayTheme.christmas.rawValue, forKey: HolidayTheme.autoAppliedKey)
            }
        }

        let restored: AppTheme = {
            if let saved = defaults.string(forKey: legacySavedThemeKey), let parsed = AppTheme(rawValue: saved) {
                return parsed
            }
            if let last = defaults.string(forKey: legacyLastNonHolidayThemeKey), let parsed = AppTheme(rawValue: last) {
                return parsed
            }
            return .system
        }()

        defaults.set(restored.rawValue, forKey: AppTheme.key)
        defaults.removeObject(forKey: legacySavedThemeKey)
        defaults.removeObject(forKey: legacyLastNonHolidayThemeKey)
        return true
    }

    /// Persists a user's manual active-holiday selection from Settings › Holiday Themes.
    public static func userChose(
        _ holiday: HolidayTheme,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current
    ) {
        defaults.set(holiday.rawValue, forKey: HolidayTheme.activeKey)
        defaults.removeObject(forKey: HolidayTheme.autoAppliedKey)
        let year = calendar.component(.year, from: now)
        if holiday == .none {
            // Dismissing during an active holiday window prevents auto-enabling it again this year.
            for seasonal in HolidayTheme.seasonalCases where seasonal.isWindow(now: now, calendar: calendar) {
                defaults.set(year, forKey: HolidayTheme.appliedYearKey(for: seasonal))
            }
        } else if holiday.isWindow(now: now, calendar: calendar) {
            defaults.set(year, forKey: HolidayTheme.appliedYearKey(for: holiday))
        }
    }

    /// Reconciles `holiday.active` against all registered seasonal holiday windows.
    /// Returns `true` iff `holiday.active` (or legacy `appTheme` during migration) changed.
    @discardableResult
    public static func reconcile(
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current
    ) -> Bool {
        let migrated = migrateLegacyIfNeeded(defaults: defaults)

        if let activeWindowHoliday = HolidayTheme.seasonalCases.first(where: { $0.isWindow(now: now, calendar: calendar) }) {
            guard HolidayTheme.isAutoEnabled(defaults: defaults) else { return migrated }
            let year = calendar.component(.year, from: now)
            let yearKey = HolidayTheme.appliedYearKey(for: activeWindowHoliday)
            guard defaults.integer(forKey: yearKey) != year else { return migrated }
            defaults.set(year, forKey: yearKey)
            let current = HolidayTheme.currentActive(defaults: defaults)
            if current == .none {
                defaults.set(activeWindowHoliday.rawValue, forKey: HolidayTheme.activeKey)
                defaults.set(activeWindowHoliday.rawValue, forKey: HolidayTheme.autoAppliedKey)
                return true
            }
            return migrated
        }

        if let autoRaw = defaults.string(forKey: HolidayTheme.autoAppliedKey),
           let autoHoliday = HolidayTheme(rawValue: autoRaw),
           autoHoliday != .none,
           !autoHoliday.isWindow(now: now, calendar: calendar) {
            defaults.removeObject(forKey: HolidayTheme.autoAppliedKey)
            if HolidayTheme.currentActive(defaults: defaults) == autoHoliday {
                defaults.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
                return true
            }
        }

        return migrated
    }

    /// Exact next schedule transition strictly after `now` across all registered seasonal holidays.
    public static func nextBoundary(after now: Date, calendar: Calendar = .current) -> Date {
        let year = calendar.component(.year, from: now)
        var earliest: Date?
        for holiday in HolidayTheme.seasonalCases {
            for candidateYear in [year - 1, year, year + 1] {
                guard let interval = holiday.window(in: candidateYear, calendar: calendar) else { continue }
                for edge in [interval.start, interval.end] where edge > now {
                    if let current = earliest {
                        if edge < current { earliest = edge }
                    } else {
                        earliest = edge
                    }
                }
            }
        }
        return earliest ?? Date(timeIntervalSinceNow: 86_400)
    }
}
