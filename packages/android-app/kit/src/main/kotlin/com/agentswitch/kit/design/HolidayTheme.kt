package com.agentswitch.kit.design

import java.time.ZoneId
import java.time.ZonedDateTime

/** Persistence bridge for [HolidaySchedule] (SharedPreferences in Android app, in-memory map in JVM unit tests). */
interface HolidayStore {
    fun getString(key: String): String?
    fun putString(key: String, value: String?)
    fun getInt(key: String, default: Int): Int
    fun putInt(key: String, value: Int)
    fun getBool(key: String, default: Boolean): Boolean
    fun putBool(key: String, value: Boolean)
}

/** Local-time interval `[start, end)` during which a seasonal holiday theme auto-activates. */
data class HolidayWindow(val start: ZonedDateTime, val end: ZonedDateTime) {
    fun contains(now: ZonedDateTime): Boolean = !now.isBefore(start) && now.isBefore(end)
}

/**
 * Extensible seasonal holiday registry (`palette-5564-impl-spec.md` §1.5).
 * Adding future holidays (e.g. Lunar New Year, Halloween) only adds an enum entry + its date window and decorations;
 * settings UI and scheduling logic adapt automatically.
 */
enum class HolidayTheme(val rawValue: String, val displayName: String, val subtitle: String) {
    None("none", "Off", "Use your Light & Dark palettes"),
    Christmas("christmas", "Christmas", "Dec 25 · Snow, fairy lights & Santa hats"),
    NewYear("new_year", "New Year's Day", "Dec 31 – Jan 1 · Fireworks, champagne gold & starlight");

    /** Local-time auto-enable window for holiday occurrence [year] in [zone]; null for [None]. */
    fun window(year: Int, zone: ZoneId): HolidayWindow? = when (this) {
        None -> null
        Christmas -> HolidayWindow(
            start = ZonedDateTime.of(year, 12, 25, 8, 0, 0, 0, zone),
            end = ZonedDateTime.of(year, 12, 26, 0, 0, 0, 0, zone),
        )
        // Cross-year window: Dec 31 20:00 of (year - 1) through Jan 2 00:00 of year (28h).
        NewYear -> HolidayWindow(
            start = ZonedDateTime.of(year - 1, 12, 31, 20, 0, 0, 0, zone),
            end = ZonedDateTime.of(year, 1, 2, 0, 0, 0, 0, zone),
        )
    }

    /**
     * Occurrence year whose auto-enable window contains [now], or null if inactive.
     * For cross-year windows (e.g. `NewYear`), both `2026-12-31 21:00` and `2027-01-01 10:00` return `2027`.
     */
    fun activeWindowYear(now: ZonedDateTime): Int? {
        for (candidate in listOf(now.year, now.year + 1)) {
            if (window(candidate, now.zone)?.contains(now) == true) return candidate
        }
        return null
    }

    fun isActiveAt(now: ZonedDateTime): Boolean = activeWindowYear(now) != null

    companion object {
        /** All seasonal holidays (excluding [None]). */
        val seasonal: List<HolidayTheme> = entries.filter { it != None }

        fun load(raw: String?): HolidayTheme = entries.firstOrNull { it.rawValue == raw } ?: None

        /** Target New Year's calendar year for header badge (`month >= 11 ? year + 1 : year`). */
        fun displayNewYear(now: ZonedDateTime = ZonedDateTime.now()): Int =
            if (now.monthValue >= 11) now.year + 1 else now.year
    }
}

/**
 * Unified holiday scheduling & legacy `appTheme=christmas` migration (`palette-5564-impl-spec.md` §1.1 & §1.5):
 * - Automatically enables seasonal overlays when entering their window if `holiday.auto == true`.
 * - Never overwrites user's `AppTheme` (`System`/`Light`/`Dark`) or `palette.light` / `palette.dark`.
 * - Respects manual dismissal during a holiday window (won't re-enable that year).
 * - Preserves out-of-season manual selection (only auto-disables holidays that were auto-activated).
 */
object HolidaySchedule {
    const val autoKey = "holiday.auto"
    const val activeKey = "holiday.active"
    const val decorationsOnlyKey = "holiday.decorationsOnly"
    const val autoAppliedKey = "holiday.autoApplied"

    // Legacy v1.5.40 Christmas keys migrated transparently on first run.
    const val legacyChristmasAppliedYearKey = "holiday.christmas.appliedYear"
    const val legacyChristmasSavedThemeKey = "holiday.christmas.savedTheme"
    const val legacyLastNonHolidayKey = "holiday.christmas.lastNonHolidayTheme"

    fun appliedYearKey(holiday: HolidayTheme): String = "holiday.applied.${holiday.rawValue}.year"

    /**
     * One-time idempotent migration from legacy `appTheme == "christmas"`:
     * - Copies legacy `holiday.christmas.appliedYear` -> `holiday.applied.christmas.year` if unset.
     * - If stored `appTheme == "christmas"` and `holiday.active` is unset:
     *   sets `holiday.active = "christmas"` and restores `appTheme` from `savedTheme` -> `lastNonHolidayTheme` -> `system`.
     */
    fun migrateLegacy(store: HolidayStore): Boolean {
        val legacyYear = store.getInt(legacyChristmasAppliedYearKey, 0)
        val xmasAppliedKey = appliedYearKey(HolidayTheme.Christmas)
        if (legacyYear > 0 && store.getInt(xmasAppliedKey, 0) == 0) {
            store.putInt(xmasAppliedKey, legacyYear)
        }
        val rawTheme = store.getString(AppTheme.key)
        if (rawTheme == AppTheme.legacyChristmasRaw && store.getString(activeKey) == null) {
            val saved = store.getString(legacyChristmasSavedThemeKey)?.takeIf { it != AppTheme.legacyChristmasRaw }
            val lastNonHoliday = store.getString(legacyLastNonHolidayKey)?.takeIf { it != AppTheme.legacyChristmasRaw }
            val restored = AppTheme.load(saved ?: lastNonHoliday)
            store.putString(activeKey, HolidayTheme.Christmas.rawValue)
            store.putString(AppTheme.key, restored.rawValue)
            if (saved != null) {
                store.putString(autoAppliedKey, HolidayTheme.Christmas.rawValue)
                store.putString(legacyChristmasSavedThemeKey, null)
            }
            return true
        }
        return false
    }

    /** Records an explicit user choice in Settings › Appearance › Holiday Themes. */
    fun userChoseHoliday(theme: HolidayTheme, store: HolidayStore, now: ZonedDateTime = ZonedDateTime.now()) {
        store.putString(activeKey, theme.rawValue)
        // Explicit user selection is never auto-cleared out-of-season.
        store.putString(autoAppliedKey, null)
        if (theme == HolidayTheme.None) {
            for (h in HolidayTheme.seasonal) {
                h.activeWindowYear(now)?.let { windowYear ->
                    store.putInt(appliedYearKey(h), windowYear)
                }
            }
        } else {
            theme.activeWindowYear(now)?.let { windowYear ->
                store.putInt(appliedYearKey(theme), windowYear)
            }
        }
    }

    fun setAutoEnabled(enabled: Boolean, store: HolidayStore) {
        store.putBool(autoKey, enabled)
    }

    fun setDecorationsOnly(enabled: Boolean, store: HolidayStore) {
        store.putBool(decorationsOnlyKey, enabled)
    }

    /**
     * Reconciles active holiday against [now]. Returns `true` iff `holiday.active` changed.
     * Safe to invoke on launch, resume, date/time/timezone changes, and scheduled boundary wakeups.
     */
    fun reconcile(store: HolidayStore, now: ZonedDateTime = ZonedDateTime.now()): Boolean {
        migrateLegacy(store)
        var active = HolidayTheme.load(store.getString(activeKey))
        val auto = store.getBool(autoKey, true)
        var changed = false

        // 1. Clear expired auto-applied holidays first so a skipped transition (e.g. auto Christmas
        //    unopened until Dec 31 20:00) cleanly frees the slot without consuming the next holiday.
        if (active != HolidayTheme.None && !active.isActiveAt(now)) {
            if (store.getString(autoAppliedKey) == active.rawValue) {
                store.putString(activeKey, HolidayTheme.None.rawValue)
                store.putString(autoAppliedKey, null)
                active = HolidayTheme.None
                changed = true
            }
        }

        // 2. Preserve manual selections; only auto-enter a new holiday when idle (`active == None`).
        if (auto && active == HolidayTheme.None) {
            for (h in HolidayTheme.seasonal) {
                val windowYear = h.activeWindowYear(now) ?: continue
                if (store.getInt(appliedYearKey(h), 0) != windowYear) {
                    store.putInt(appliedYearKey(h), windowYear)
                    store.putString(activeKey, h.rawValue)
                    store.putString(autoAppliedKey, h.rawValue)
                    return true
                }
            }
        }
        return changed
    }

    /** Exact next holiday schedule transition strictly after [after] across all registered seasonal holidays. */
    fun nextBoundary(after: ZonedDateTime): ZonedDateTime {
        val candidates = buildList {
            for (year in listOf(after.year, after.year + 1)) {
                for (h in HolidayTheme.seasonal) {
                    val w = h.window(year, after.zone) ?: continue
                    if (after.isBefore(w.start)) add(w.start)
                    if (after.isBefore(w.end)) add(w.end)
                }
            }
        }
        return candidates.minOrNull() ?: after.plusDays(1)
    }
}
