import Foundation

/// Extensible holiday theme registry (Settings › Appearance › Holiday Themes, `#5564`).
/// Decoupled from `AppTheme` (brightness) and Light/Dark Color Palettes so seasonal overlays never clobber user palettes.
public enum HolidayTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case none
    case christmas

    public static let autoKey = "holiday.auto"
    public static let activeKey = "holiday.active"
    public static let decorationsOnlyKey = "holiday.decorationsOnly"
    public static let autoAppliedKey = "holiday.autoApplied"
    public static let changed = Notification.Name("AgentSwitchHolidayChanged")

    public static func appliedYearKey(for id: String) -> String { "holiday.applied.\(id).year" }

    public var id: String { rawValue }
    public var isChristmas: Bool { self == .christmas }

    public var displayName: String {
        switch self {
        case .none: return "Off"
        case .christmas: return "Christmas"
        }
    }

    public var subtitle: String {
        switch self {
        case .none: return "Use your Light & Dark color palettes without seasonal overlays"
        case .christmas: return "Dec 25 · Snowfall, fairy lights, Santa hats & festive palette"
        }
    }

    /// All seasonal holidays (excluding `.none`) eligible for automatic scheduling.
    public static var seasonalCases: [HolidayTheme] {
        allCases.filter { $0 != .none }
    }

    /// Active local-time window in `year` for this holiday, or `nil` for `.none`.
    public func window(in year: Int, calendar: Calendar = .current) -> DateInterval? {
        switch self {
        case .none:
            return nil
        case .christmas:
            guard
                let start = calendar.date(from: DateComponents(year: year, month: 12, day: 25, hour: 8, minute: 0, second: 0)),
                let end = calendar.date(from: DateComponents(year: year, month: 12, day: 26, hour: 0, minute: 0, second: 0)),
                end > start
            else { return nil }
            return DateInterval(start: start, end: end)
        }
    }
}

/// Legacy Christmas keys preserved for seamless one-time migration from `appTheme == "christmas"` (v1.5.40–v1.5.46).
public enum ChristmasSchedule {
    public static let appliedYearKey = "holiday.christmas.appliedYear"
    public static let savedThemeKey = "holiday.christmas.savedTheme"
    public static let lastNonHolidayThemeKey = "holiday.christmas.lastNonHolidayTheme"

    public static func isWindow(now: Date = Date(), calendar: Calendar = .current) -> Bool {
        HolidaySchedule.activeHoliday(at: now, calendar: calendar) == .christmas
    }
}

/// Pure holiday scheduler & legacy migration engine for `HolidayTheme`.
public enum HolidaySchedule {
    /// Returns the seasonal holiday whose window contains `now`, if any (`start <= now < end`).
    public static func activeHoliday(at now: Date = Date(), calendar: Calendar = .current) -> HolidayTheme? {
        let year = calendar.component(.year, from: now)
        for candidateYear in (year - 1)...(year + 1) {
            for holiday in HolidayTheme.seasonalCases {
                guard let interval = holiday.window(in: candidateYear, calendar: calendar) else { continue }
                if now >= interval.start && now < interval.end {
                    return holiday
                }
            }
        }
        return nil
    }

    public static func isAutoEnabled(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: HolidayTheme.autoKey) as? Bool) ?? true
    }

    public static func setAutoEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: HolidayTheme.autoKey)
    }

    public static func isDecorationsOnly(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: HolidayTheme.decorationsOnlyKey)
    }

    public static func setDecorationsOnly(_ on: Bool, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: HolidayTheme.decorationsOnlyKey)
        if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
    }

    /// Loads the currently active holiday, honouring CLI/preview `-appTheme christmas` override without mutating storage.
    public static func loadActive(from defaults: UserDefaults = .standard) -> HolidayTheme {
        let args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if let argHoliday = args[HolidayTheme.activeKey] as? String, let parsed = HolidayTheme(rawValue: argHoliday) {
            return parsed
        }
        if (args[AppTheme.key] as? String) == HolidayTheme.christmas.rawValue {
            return .christmas
        }
        if let raw = defaults.string(forKey: HolidayTheme.activeKey), let parsed = HolidayTheme(rawValue: raw) {
            return parsed
        }
        return .none
    }

    /// One-time idempotent migration from legacy `appTheme == "christmas"` and `holiday.christmas.appliedYear`.
    /// Leaves volatile `-appTheme christmas` CLI overrides untouched. Returns `true` iff stored values changed.
    @discardableResult
    public static func migrateLegacyTheme(defaults: UserDefaults = .standard) -> Bool {
        var changed = false

        // Carry over legacy applied year so users who opted out during Dec 25 are not re-enabled after upgrading.
        let legacyYear = defaults.integer(forKey: ChristmasSchedule.appliedYearKey)
        let newChristmasYearKey = HolidayTheme.appliedYearKey(for: HolidayTheme.christmas.id)
        if legacyYear > 0, defaults.integer(forKey: newChristmasYearKey) == 0 {
            defaults.set(legacyYear, forKey: newChristmasYearKey)
            changed = true
        }

        // Skip migrating when `appTheme == "christmas"` comes solely from CLI `-appTheme christmas`.
        let argTheme = defaults.volatileDomain(forName: UserDefaults.argumentDomain)[AppTheme.key] as? String
        guard argTheme != HolidayTheme.christmas.rawValue else { return changed }

        if defaults.string(forKey: AppTheme.key) == HolidayTheme.christmas.rawValue {
            if defaults.string(forKey: HolidayTheme.activeKey) == nil {
                defaults.set(HolidayTheme.christmas.rawValue, forKey: HolidayTheme.activeKey)
                if defaults.string(forKey: ChristmasSchedule.savedThemeKey) != nil {
                    defaults.set(true, forKey: HolidayTheme.autoAppliedKey)
                }
            }
            let restored = AppTheme.load(HolidayTheme.christmas.rawValue, defaults: defaults)
            defaults.set(restored.rawValue, forKey: AppTheme.key)
            defaults.removeObject(forKey: ChristmasSchedule.savedThemeKey)
            changed = true
        }

        return changed
    }

    /// Persists a user's manual holiday choice from Settings › Appearance › Holiday Themes.
    /// Manual dismissal during a holiday window prevents auto re-enable for that year; manual out-of-season
    /// activation is preserved until the user turns it off.
    public static func userChose(
        _ holiday: HolidayTheme,
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current
    ) {
        defaults.set(holiday.rawValue, forKey: HolidayTheme.activeKey)
        defaults.set(false, forKey: HolidayTheme.autoAppliedKey)
        if let windowHoliday = activeHoliday(at: now, calendar: calendar) {
            let year = calendar.component(.year, from: now)
            if holiday == .none || holiday == windowHoliday {
                defaults.set(year, forKey: HolidayTheme.appliedYearKey(for: windowHoliday.id))
            }
        }
        if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
    }

    /// Reconciles active holiday against the current clock and auto-enable preference without touching `AppTheme`
    /// or Light/Dark color palettes. Returns `true` iff `holiday.active` changed.
    @discardableResult
    public static func reconcile(
        now: Date = Date(),
        defaults: UserDefaults = .standard,
        calendar: Calendar = .current
    ) -> Bool {
        _ = migrateLegacyTheme(defaults: defaults)

        if let windowHoliday = activeHoliday(at: now, calendar: calendar) {
            guard isAutoEnabled(in: defaults) else { return false }
            let year = calendar.component(.year, from: now)
            let appliedKey = HolidayTheme.appliedYearKey(for: windowHoliday.id)
            guard defaults.integer(forKey: appliedKey) != year else { return false }
            defaults.set(year, forKey: appliedKey)
            if loadActive(from: defaults) != windowHoliday {
                defaults.set(windowHoliday.rawValue, forKey: HolidayTheme.activeKey)
                defaults.set(true, forKey: HolidayTheme.autoAppliedKey)
                if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
                return true
            }
            return false
        }

        let current = loadActive(from: defaults)
        if current != .none, defaults.bool(forKey: HolidayTheme.autoAppliedKey) {
            defaults.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            defaults.set(false, forKey: HolidayTheme.autoAppliedKey)
            if defaults === UserDefaults.standard { PaletteCache.shared.forget() }
            return true
        }
        return false
    }

    /// Earliest upcoming holiday window start or end strictly after `now` across all registered holidays.
    public static func nextBoundary(after now: Date, calendar: Calendar = .current) -> Date {
        let year = calendar.component(.year, from: now)
        var earliest: Date?
        for candidateYear in year...(year + 1) {
            for holiday in HolidayTheme.seasonalCases {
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
        return earliest ?? Date(timeInterval: 86_400, since: now)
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
