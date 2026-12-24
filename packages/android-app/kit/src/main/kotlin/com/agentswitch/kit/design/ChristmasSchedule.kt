package com.agentswitch.kit.design

import java.time.Instant
import java.time.ZoneId
import java.time.ZonedDateTime

/** Persistence bridge for [ChristmasSchedule] (backed by Android SharedPreferences in the app, in-memory in tests). */
interface ChristmasStore {
    fun getString(key: String): String?
    fun putString(key: String, value: String?)
    fun getInt(key: String, default: Int): Int
    fun putInt(key: String, value: Int)
}

/**
 * Automatic Christmas theme schedule (mirrors Mac `ChristmasSchedule`):
 * - Active window in local time: **Dec 25 08:00:00 (inclusive) ..< Dec 26 00:00:00 (exclusive)**.
 * - Entering the window for year `Y` switches to [AppTheme.Christmas] once, saving the prior theme so it restores
 *   cleanly on Dec 26 00:00.
 * - Any manual choice by the user via [userChose] is respected: switching away on Dec 25 records `appliedYear = Y`
 *   and clears `savedTheme` so neither resume nor boundary checks override the user's choice.
 */
object ChristmasSchedule {
    const val appliedYearKey = "holiday.christmas.appliedYear"
    const val savedThemeKey = "holiday.christmas.savedTheme"
    const val lastNonHolidayKey = "holiday.christmas.lastNonHolidayTheme"

    /** Whether [now] falls inside Dec 25 08:00:00 ..< Dec 26 00:00:00 in [now]'s zone. */
    fun isWindow(now: ZonedDateTime): Boolean =
        now.monthValue == 12 && now.dayOfMonth == 25 && now.hour >= 8

    fun isWindow(now: Instant, zone: ZoneId = ZoneId.systemDefault()): Boolean =
        isWindow(now.atZone(zone))

    /** Records an explicit theme choice from Settings › Appearance. */
    fun userChose(theme: AppTheme, store: ChristmasStore, now: ZonedDateTime = ZonedDateTime.now()) {
        if (theme == AppTheme.Christmas) {
            val previous = AppTheme.load(store.getString(AppTheme.key))
            if (previous != AppTheme.Christmas) {
                store.putString(lastNonHolidayKey, previous.rawValue)
            }
        }
        store.putString(AppTheme.key, theme.rawValue)
        if (theme != AppTheme.Christmas) {
            store.putString(lastNonHolidayKey, theme.rawValue)
            store.putString(savedThemeKey, null)
            if (isWindow(now)) {
                store.putInt(appliedYearKey, now.year)
            }
        }
    }

    /**
     * Reconciles the stored theme against [now]. Returns `true` iff `AppTheme.key` was changed.
     * Safe to invoke on launch, resume, date/time/timezone changes, and scheduled boundary wakeups.
     */
    fun reconcile(store: ChristmasStore, now: ZonedDateTime = ZonedDateTime.now()): Boolean {
        if (isWindow(now)) {
            val year = now.year
            if (store.getInt(appliedYearKey, 0) != year) {
                val current = AppTheme.load(store.getString(AppTheme.key))
                val saved = if (current == AppTheme.Christmas) {
                    store.getString(lastNonHolidayKey)?.let { AppTheme.load(it) }
                        ?.takeIf { it != AppTheme.Christmas }?.rawValue
                        ?: AppTheme.System.rawValue
                } else {
                    current.rawValue
                }
                store.putString(savedThemeKey, saved)
                store.putInt(appliedYearKey, year)
                if (current != AppTheme.Christmas) {
                    store.putString(AppTheme.key, AppTheme.Christmas.rawValue)
                    return true
                }
            }
            return false
        }
        val savedRaw = store.getString(savedThemeKey) ?: return false
        store.putString(savedThemeKey, null)
        if (AppTheme.load(store.getString(AppTheme.key)) == AppTheme.Christmas) {
            val restored = AppTheme.load(savedRaw)
            store.putString(AppTheme.key, restored.rawValue)
            return true
        }
        return false
    }

    /** Exact next schedule transition strictly after [after]: Dec 25 08:00:00 or Dec 26 00:00:00 in [after]'s zone. */
    fun nextBoundary(after: ZonedDateTime): ZonedDateTime {
        val zone = after.zone
        val year = after.year
        val start = ZonedDateTime.of(year, 12, 25, 8, 0, 0, 0, zone)
        if (after.isBefore(start)) return start
        val end = ZonedDateTime.of(year, 12, 26, 0, 0, 0, 0, zone)
        if (after.isBefore(end)) return end
        return ZonedDateTime.of(year + 1, 12, 25, 8, 0, 0, 0, zone)
    }
}
