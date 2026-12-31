import Foundation

/// Extensible registry of seasonal holiday themes (`#5564`), decoupled from `AppTheme` (`System`/`Light`/`Dark`)
/// and from the user's permanent Light/Dark color palettes.
public enum HolidayTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case none
    case christmas
    case newYear = "new_year"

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
        case .newYear: "New Year's Day"
        }
    }

    public var subtitle: String {
        switch self {
        case .none: "Use your chosen Light & Dark palettes"
        case .christmas: "Dec 25 · Festive palette & seasonal decorations"
        case .newYear: "Dec 31 – Jan 1 · Fireworks, champagne gold & starlight"
        }
    }

    public var isChristmas: Bool { self == .christmas }
    public var isNewYear: Bool { self == .newYear }

    /// Whether seasonal decorations (sky wash, snowfall/fireworks, garland, card caps, avatar hats) should render.
    public var decorationsActive: Bool { self != .none }

    /// Returns a Gregorian calendar inheriting `calendar.timeZone` so Gregorian holiday dates (Dec 25 / Dec 31–Jan 1)
    /// and display years (`2027`) stay valid even on non-Gregorian device calendars (e.g. Islamic or Buddhist).
    public static func gregorianCalendar(from calendar: Calendar = .current) -> Calendar {
        if calendar.identifier == .gregorian { return calendar }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian
    }

    /// Calendar year displayed on New Year's Day badges (e.g. `2027` on both Dec 31, 2026 evening and Jan 1, 2027).
    public static func newYearDisplayYear(at now: Date = Date(), calendar: Calendar = .current) -> Int {
        let g = gregorianCalendar(from: calendar)
        let year = g.component(.year, from: now)
        let month = g.component(.month, from: now)
        return month >= 11 ? year + 1 : year
    }

    /// Local-time active window for this holiday in `year`, or `nil` for `.none`.
    /// For `.newYear`, `year` is the celebrated New Year (e.g. `2027` spans Dec 31, 2026 20:00 ..< Jan 2, 2027 00:00).
    public func window(in year: Int, calendar: Calendar = .current) -> DateInterval? {
        let g = Self.gregorianCalendar(from: calendar)
        switch self {
        case .none:
            return nil
        case .christmas:
            guard let start = g.date(from: DateComponents(year: year, month: 12, day: 25, hour: 8, minute: 0, second: 0)),
                  let end = g.date(from: DateComponents(year: year, month: 12, day: 26, hour: 0, minute: 0, second: 0)),
                  end > start
            else { return nil }
            return DateInterval(start: start, end: end)
        case .newYear:
            guard let start = g.date(from: DateComponents(year: year - 1, month: 12, day: 31, hour: 20, minute: 0, second: 0)),
                  let end = g.date(from: DateComponents(year: year, month: 1, day: 2, hour: 0, minute: 0, second: 0)),
                  end > start
            else { return nil }
            return DateInterval(start: start, end: end)
        }
    }

    /// Returns the celebrated occurrence year if `now` falls within `[start, end)` of this holiday's window, or `nil`.
    /// For cross-year windows such as `.newYear`, both Dec 31 evening and Jan 1 return the same occurrence year.
    public func activeWindowYear(at now: Date = Date(), calendar: Calendar = .current) -> Int? {
        let g = Self.gregorianCalendar(from: calendar)
        let year = g.component(.year, from: now)
        for candidate in [year - 1, year, year + 1] {
            if let interval = window(in: candidate, calendar: g), now >= interval.start && now < interval.end {
                return candidate
            }
        }
        return nil
    }

    /// True when `now` falls within `[start, end)` of this holiday's window in `calendar`.
    public func isWindow(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        activeWindowYear(at: now, calendar: calendar) != nil
    }

    public static func load(_ raw: String?) -> HolidayTheme {
        raw.flatMap(HolidayTheme.init(rawValue:)) ?? .none
    }

    /// Launch CLI / preview override (`-holiday.active <id>` or legacy `-appTheme christmas`/`new_year`) in `NSArgumentDomain`.
    public static func launchHolidayOverride(defaults: UserDefaults = .standard) -> HolidayTheme? {
        guard defaults === UserDefaults.standard else { return nil }
        let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if let explicit = args[activeKey] as? String, let parsed = HolidayTheme(rawValue: explicit) {
            return parsed
        }
        if let themeArg = args[AppTheme.key] as? String, let parsed = HolidayTheme(rawValue: themeArg), parsed != .none {
            return parsed
        }
        return nil
    }

    /// True when launched with legacy CLI / preview override `-appTheme christmas` in `NSArgumentDomain`.
    public static func isLaunchChristmasOverride(defaults: UserDefaults = .standard) -> Bool {
        guard defaults === UserDefaults.standard else { return false }
        let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        return (args[AppTheme.key] as? String) == HolidayTheme.christmas.rawValue
    }

    /// Effective active holiday, honoring CLI / preview launch overrides without mutating storage.
    public static func currentActive(defaults: UserDefaults = .standard) -> HolidayTheme {
        if let override = launchHolidayOverride(defaults: defaults) {
            return override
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
        if holiday == .none {
            // Dismissing during an active holiday window prevents auto-enabling it again for that occurrence year.
            for seasonal in HolidayTheme.seasonalCases {
                if let occurrenceYear = seasonal.activeWindowYear(at: now, calendar: calendar) {
                    defaults.set(occurrenceYear, forKey: HolidayTheme.appliedYearKey(for: seasonal))
                }
            }
        } else if let occurrenceYear = holiday.activeWindowYear(at: now, calendar: calendar) {
            defaults.set(occurrenceYear, forKey: HolidayTheme.appliedYearKey(for: holiday))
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
        var changed = migrateLegacyIfNeeded(defaults: defaults)
        let g = HolidayTheme.gregorianCalendar(from: calendar)

        let activeMatch = HolidayTheme.seasonalCases.compactMap { seasonal -> (HolidayTheme, Int)? in
            guard let occurrenceYear = seasonal.activeWindowYear(at: now, calendar: g) else { return nil }
            return (seasonal, occurrenceYear)
        }.first

        var current = HolidayTheme.load(defaults.string(forKey: HolidayTheme.activeKey))

        // 1. Clear any stale auto-applied holiday whose window has ended before evaluating new windows.
        if let autoRaw = defaults.string(forKey: HolidayTheme.autoAppliedKey),
           let autoHoliday = HolidayTheme(rawValue: autoRaw),
           autoHoliday != .none,
           autoHoliday != activeMatch?.0 {
            defaults.removeObject(forKey: HolidayTheme.autoAppliedKey)
            if current == autoHoliday {
                defaults.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
                current = .none
                changed = true
            }
        }

        // 2. Preserve any active manual selection (or still-active auto selection) without burning another holiday's year.
        guard current == .none else { return changed }

        // 3. Only when idle (`current == .none`), auto-enter an active seasonal holiday if enabled & not yet applied/dismissed.
        if let (activeWindowHoliday, occurrenceYear) = activeMatch,
           HolidayTheme.isAutoEnabled(defaults: defaults) {
            let yearKey = HolidayTheme.appliedYearKey(for: activeWindowHoliday)
            if defaults.integer(forKey: yearKey) != occurrenceYear {
                defaults.set(occurrenceYear, forKey: yearKey)
                defaults.set(activeWindowHoliday.rawValue, forKey: HolidayTheme.activeKey)
                defaults.set(activeWindowHoliday.rawValue, forKey: HolidayTheme.autoAppliedKey)
                changed = true
            }
        }

        return changed
    }

    /// Exact next schedule transition strictly after `now` across all registered seasonal holidays.
    public static func nextBoundary(after now: Date, calendar: Calendar = .current) -> Date {
        let g = HolidayTheme.gregorianCalendar(from: calendar)
        let year = g.component(.year, from: now)
        var earliest: Date?
        for holiday in HolidayTheme.seasonalCases {
            for candidateYear in [year - 1, year, year + 1] {
                guard let interval = holiday.window(in: candidateYear, calendar: g) else { continue }
                for edge in [interval.start, interval.end] where edge > now {
                    if let current = earliest {
                        if edge < current { earliest = edge }
                    } else {
                        earliest = edge
                    }
                }
            }
        }
        return earliest ?? Date(timeInterval: 86_400, since: now)
    }
}
