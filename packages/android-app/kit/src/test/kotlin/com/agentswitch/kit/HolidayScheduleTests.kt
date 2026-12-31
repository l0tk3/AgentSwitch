package com.agentswitch.kit

import com.agentswitch.kit.design.AppTheme
import com.agentswitch.kit.design.DarkPaletteId
import com.agentswitch.kit.design.HolidaySchedule
import com.agentswitch.kit.design.HolidayStore
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.LightPaletteId
import java.time.ZoneId
import java.time.ZonedDateTime
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class HolidayScheduleTests {
    private val zone = ZoneId.of("Asia/Shanghai")

    private class MemoryStore : HolidayStore {
        val strings = mutableMapOf<String, String>()
        val ints = mutableMapOf<String, Int>()
        val bools = mutableMapOf<String, Boolean>()

        override fun getString(key: String): String? = strings[key]
        override fun putString(key: String, value: String?) {
            if (value == null) strings.remove(key) else strings[key] = value
        }

        override fun getInt(key: String, default: Int): Int = ints[key] ?: default
        override fun putInt(key: String, value: Int) {
            ints[key] = value
        }

        override fun getBool(key: String, default: Boolean): Boolean = bools[key] ?: default
        override fun putBool(key: String, value: Boolean) {
            bools[key] = value
        }
    }

    private fun at(year: Int, month: Int, day: Int, hour: Int, minute: Int = 0, second: Int = 0): ZonedDateTime =
        ZonedDateTime.of(year, month, day, hour, minute, second, 0, zone)

    @Test
    fun christmasWindowBoundariesMatchLocalDec25EightToMidnight() {
        assertFalse(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 24, 23, 59, 59)))
        assertFalse(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 25, 0, 0, 0)))
        assertFalse(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 25, 7, 59, 59)))
        assertTrue(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 25, 8, 0, 0)))
        assertTrue(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 25, 12, 30, 0)))
        assertTrue(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 25, 23, 59, 59)))
        assertFalse(HolidayTheme.Christmas.isActiveAt(at(2026, 12, 26, 0, 0, 0)))
        assertFalse(HolidayTheme.None.isActiveAt(at(2026, 12, 25, 12, 0, 0)))
    }

    @Test
    fun legacyMigrationFromAppThemeChristmasRestoresSavedOrLastNonHolidayTheme() {
        // Case 1: auto-switched legacy user with savedTheme = "dark" + legacy appliedYear = 2026.
        val store1 = MemoryStore().apply {
            putString(AppTheme.key, "christmas")
            putString(HolidaySchedule.legacyChristmasSavedThemeKey, "dark")
            putInt(HolidaySchedule.legacyChristmasAppliedYearKey, 2026)
        }
        assertTrue(HolidaySchedule.migrateLegacy(store1))
        assertEquals(HolidayTheme.Christmas.rawValue, store1.getString(HolidaySchedule.activeKey))
        assertEquals(AppTheme.Dark.rawValue, store1.getString(AppTheme.key))
        assertEquals(HolidayTheme.Christmas.rawValue, store1.getString(HolidaySchedule.autoAppliedKey))
        assertEquals(2026, store1.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.Christmas), 0))
        // Idempotent on second call.
        assertFalse(HolidaySchedule.migrateLegacy(store1))

        // Case 2: manual legacy user with lastNonHolidayTheme = "light" (no savedTheme).
        val store2 = MemoryStore().apply {
            putString(AppTheme.key, "christmas")
            putString(HolidaySchedule.legacyLastNonHolidayKey, "light")
        }
        assertTrue(HolidaySchedule.migrateLegacy(store2))
        assertEquals(HolidayTheme.Christmas.rawValue, store2.getString(HolidaySchedule.activeKey))
        assertEquals(AppTheme.Light.rawValue, store2.getString(AppTheme.key))
        assertNull(store2.getString(HolidaySchedule.autoAppliedKey))

        // Case 3: legacy user with no saved or lastNonHoliday fallback -> "system".
        val store3 = MemoryStore().apply {
            putString(AppTheme.key, "christmas")
        }
        assertTrue(HolidaySchedule.migrateLegacy(store3))
        assertEquals(HolidayTheme.Christmas.rawValue, store3.getString(HolidaySchedule.activeKey))
        assertEquals(AppTheme.System.rawValue, store3.getString(AppTheme.key))
    }

    @Test
    fun autoEnablesAtDec25EightAndAutoExitsAtDec26WithoutTouchingAppThemeOrPalettes() {
        val store = MemoryStore().apply {
            putString(AppTheme.key, AppTheme.Dark.rawValue)
            putString(LightPaletteId.key, LightPaletteId.WarmPaper.rawValue)
            putString(DarkPaletteId.key, DarkPaletteId.MidnightSlate.rawValue)
        }

        // Before 08:00 on Dec 25: no-op.
        assertFalse(HolidaySchedule.reconcile(store, at(2026, 12, 25, 7, 59, 59)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))

        // At 08:00 on Dec 25: auto-activates Christmas.
        assertTrue(HolidaySchedule.reconcile(store, at(2026, 12, 25, 8, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(2026, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.Christmas), 0))
        // User's AppTheme and palettes are never overwritten.
        assertEquals(AppTheme.Dark.rawValue, store.getString(AppTheme.key))
        assertEquals(LightPaletteId.WarmPaper.rawValue, store.getString(LightPaletteId.key))
        assertEquals(DarkPaletteId.MidnightSlate.rawValue, store.getString(DarkPaletteId.key))

        // Repeated check inside window is a no-op.
        assertFalse(HolidaySchedule.reconcile(store, at(2026, 12, 25, 19, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))

        // Dec 26 00:00: auto-disables back to None, keeping AppTheme and palettes intact.
        assertTrue(HolidaySchedule.reconcile(store, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertNull(store.getString(HolidaySchedule.autoAppliedKey))
        assertEquals(AppTheme.Dark.rawValue, store.getString(AppTheme.key))
        assertEquals(LightPaletteId.WarmPaper.rawValue, store.getString(LightPaletteId.key))
        assertEquals(DarkPaletteId.MidnightSlate.rawValue, store.getString(DarkPaletteId.key))

        // Next Christmas (2027) auto-triggers again cleanly.
        assertTrue(HolidaySchedule.reconcile(store, at(2027, 12, 25, 8, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(2027, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.Christmas), 0))
    }

    @Test
    fun respectsManualDismissalDuringWindowAndDoesNotReEnableThatYear() {
        val store = MemoryStore()
        assertTrue(HolidaySchedule.reconcile(store, at(2026, 12, 25, 8, 5, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))

        // User turns Holiday off manually during Dec 25.
        HolidaySchedule.userChoseHoliday(HolidayTheme.None, store, at(2026, 12, 25, 11, 0, 0))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(2026, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.Christmas), 0))

        // Reconciling again on Dec 25 MUST NOT re-enable Christmas.
        assertFalse(HolidaySchedule.reconcile(store, at(2026, 12, 25, 18, 0, 0)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
    }

    @Test
    fun respectsAutoToggleOff() {
        val store = MemoryStore()
        HolidaySchedule.setAutoEnabled(false, store)
        assertFalse(HolidaySchedule.reconcile(store, at(2026, 12, 25, 9, 0, 0)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
    }

    @Test
    fun preservesOutOfSeasonManualHolidaySelection() {
        val store = MemoryStore()
        // User manually enables Christmas in July.
        HolidaySchedule.userChoseHoliday(HolidayTheme.Christmas, store, at(2026, 7, 15, 14, 0, 0))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertNull(store.getString(HolidaySchedule.autoAppliedKey))

        // Reconciling in July MUST NOT clear manual selection.
        assertFalse(HolidaySchedule.reconcile(store, at(2026, 7, 15, 15, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))

        // Even after Dec 26, manual selection stays on until user disables it.
        assertFalse(HolidaySchedule.reconcile(store, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
    }

    @Test
    fun nextBoundaryComputesExactTransitionsAcrossYears() {
        // Jan 1 00:00 is inside New Year 2026 window -> next boundary is Jan 2 00:00.
        assertEquals(at(2026, 1, 2, 0, 0, 0), HolidaySchedule.nextBoundary(at(2026, 1, 1, 0, 0)))
        assertEquals(at(2026, 12, 25, 8, 0, 0), HolidaySchedule.nextBoundary(at(2026, 1, 2, 0, 0)))
        assertEquals(at(2026, 12, 25, 8, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 25, 7, 59, 59)))
        assertEquals(at(2026, 12, 26, 0, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 25, 8, 0, 0)))
        assertEquals(at(2026, 12, 26, 0, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 25, 23, 59, 59)))
        // After Dec 26, next boundary is New Year 2027 start on Dec 31 20:00.
        assertEquals(at(2026, 12, 31, 20, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 26, 0, 0, 0)))
        assertEquals(at(2026, 12, 31, 20, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 31, 19, 59, 59)))
        assertEquals(at(2027, 1, 2, 0, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 31, 20, 0, 0)))
        assertEquals(at(2027, 1, 2, 0, 0, 0), HolidaySchedule.nextBoundary(at(2026, 12, 31, 23, 59, 59)))
        assertEquals(at(2027, 12, 25, 8, 0, 0), HolidaySchedule.nextBoundary(at(2027, 1, 2, 0, 0, 0)))
    }

    @Test
    fun newYearCrossYearWindowAndDismissalDoNotReTriggerAtMidnight() {
        // Window boundaries: Dec 31 20:00 -> Jan 2 00:00 (occurrence year 2027).
        assertNull(HolidayTheme.NewYear.activeWindowYear(at(2026, 12, 31, 19, 59, 59)))
        assertEquals(2027, HolidayTheme.NewYear.activeWindowYear(at(2026, 12, 31, 20, 0, 0)))
        assertEquals(2027, HolidayTheme.NewYear.activeWindowYear(at(2027, 1, 1, 0, 0, 0)))
        assertEquals(2027, HolidayTheme.NewYear.activeWindowYear(at(2027, 1, 1, 23, 59, 59)))
        assertNull(HolidayTheme.NewYear.activeWindowYear(at(2027, 1, 2, 0, 0, 0)))

        assertEquals(2027, HolidayTheme.displayNewYear(at(2026, 11, 1, 0, 0)))
        assertEquals(2027, HolidayTheme.displayNewYear(at(2026, 12, 31, 21, 0)))
        assertEquals(2027, HolidayTheme.displayNewYear(at(2027, 1, 1, 9, 0)))
        assertEquals(2026, HolidayTheme.displayNewYear(at(2026, 10, 31, 23, 59)))

        // Auto-enables at Dec 31 20:00, records occurrence year 2027, and auto-exits at Jan 2 00:00.
        val store = MemoryStore().apply {
            putString(AppTheme.key, AppTheme.Dark.rawValue)
            putString(DarkPaletteId.key, DarkPaletteId.MidnightSlate.rawValue)
        }
        assertTrue(HolidaySchedule.reconcile(store, at(2026, 12, 31, 20, 0, 0)))
        assertEquals(HolidayTheme.NewYear, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(2027, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.NewYear), 0))

        // Dismissed on Dec 31 evening -> MUST NOT re-enable after midnight on Jan 1!
        HolidaySchedule.userChoseHoliday(HolidayTheme.None, store, at(2026, 12, 31, 21, 30, 0))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(2027, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.NewYear), 0))
        assertFalse(HolidaySchedule.reconcile(store, at(2027, 1, 1, 0, 0, 1)))
        assertFalse(HolidaySchedule.reconcile(store, at(2027, 1, 1, 12, 0, 0)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))

        // Next New Year's Eve (2027-12-31 20:00 -> occurrence 2028) auto-enables cleanly again.
        assertTrue(HolidaySchedule.reconcile(store, at(2027, 12, 31, 20, 0, 0)))
        assertEquals(HolidayTheme.NewYear, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(2028, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.NewYear), 0))
        assertTrue(HolidaySchedule.reconcile(store, at(2028, 1, 2, 0, 0, 0)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(DarkPaletteId.MidnightSlate.rawValue, store.getString(DarkPaletteId.key))
    }

    @Test
    fun skippedAutoChristmasColdStartOnNewYearEveTransitionsDirectlyToNewYear() {
        val store = MemoryStore()
        // Auto Christmas activates on Dec 25; app stays closed across Dec 26..Dec 30.
        assertTrue(HolidaySchedule.reconcile(store, at(2026, 12, 25, 9, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(HolidayTheme.Christmas.rawValue, store.getString(HolidaySchedule.autoAppliedKey))

        // Cold start directly on Dec 31 21:00 must expire Christmas AND activate New Year 2027 in one reconcile.
        assertTrue(HolidaySchedule.reconcile(store, at(2026, 12, 31, 21, 0, 0)))
        assertEquals(HolidayTheme.NewYear, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertEquals(HolidayTheme.NewYear.rawValue, store.getString(HolidaySchedule.autoAppliedKey))
        assertEquals(2027, store.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.NewYear), 0))

        // Auto-exits cleanly on Jan 2 00:00.
        assertTrue(HolidaySchedule.reconcile(store, at(2027, 1, 2, 0, 0, 0)))
        assertEquals(HolidayTheme.None, HolidayTheme.load(store.getString(HolidaySchedule.activeKey)))
        assertNull(store.getString(HolidaySchedule.autoAppliedKey))
    }

    @Test
    fun manualPinnedHolidayIsNeverOverwrittenByAnotherHolidayAutoWindow() {
        // Manual pinned Christmas across New Year's Eve & Jan 2.
        val storeXmas = MemoryStore()
        HolidaySchedule.userChoseHoliday(HolidayTheme.Christmas, storeXmas, at(2026, 12, 20, 12, 0, 0))
        assertFalse(HolidaySchedule.reconcile(storeXmas, at(2026, 12, 31, 21, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(storeXmas.getString(HolidaySchedule.activeKey)))
        assertNull(storeXmas.getString(HolidaySchedule.autoAppliedKey))
        assertEquals(0, storeXmas.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.NewYear), 0))
        assertFalse(HolidaySchedule.reconcile(storeXmas, at(2027, 1, 2, 0, 0, 0)))
        assertEquals(HolidayTheme.Christmas, HolidayTheme.load(storeXmas.getString(HolidaySchedule.activeKey)))

        // Reverse: manual pinned New Year across Christmas & Dec 26.
        val storeNy = MemoryStore()
        HolidaySchedule.userChoseHoliday(HolidayTheme.NewYear, storeNy, at(2026, 12, 1, 12, 0, 0))
        assertFalse(HolidaySchedule.reconcile(storeNy, at(2026, 12, 25, 10, 0, 0)))
        assertEquals(HolidayTheme.NewYear, HolidayTheme.load(storeNy.getString(HolidaySchedule.activeKey)))
        assertNull(storeNy.getString(HolidaySchedule.autoAppliedKey))
        assertEquals(0, storeNy.getInt(HolidaySchedule.appliedYearKey(HolidayTheme.Christmas), 0))
        assertFalse(HolidaySchedule.reconcile(storeNy, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(HolidayTheme.NewYear, HolidayTheme.load(storeNy.getString(HolidaySchedule.activeKey)))
    }
}
