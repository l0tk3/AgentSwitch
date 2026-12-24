package com.agentswitch.kit

import com.agentswitch.kit.design.AppTheme
import com.agentswitch.kit.design.ChristmasSchedule
import com.agentswitch.kit.design.ChristmasStore
import java.time.ZoneId
import java.time.ZonedDateTime
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ChristmasScheduleTests {
    private val zone = ZoneId.of("Asia/Shanghai")

    private class MemoryStore : ChristmasStore {
        val strings = mutableMapOf<String, String>()
        val ints = mutableMapOf<String, Int>()
        override fun getString(key: String): String? = strings[key]
        override fun putString(key: String, value: String?) {
            if (value == null) strings.remove(key) else strings[key] = value
        }

        override fun getInt(key: String, default: Int): Int = ints[key] ?: default
        override fun putInt(key: String, value: Int) {
            ints[key] = value
        }
    }

    private fun at(year: Int, month: Int, day: Int, hour: Int, minute: Int = 0, second: Int = 0): ZonedDateTime =
        ZonedDateTime.of(year, month, day, hour, minute, second, 0, zone)

    @Test
    fun windowBoundariesMatchLocalDec25EightToMidnight() {
        assertFalse(ChristmasSchedule.isWindow(at(2026, 12, 24, 23, 59, 59)))
        assertFalse(ChristmasSchedule.isWindow(at(2026, 12, 25, 0, 0, 0)))
        assertFalse(ChristmasSchedule.isWindow(at(2026, 12, 25, 7, 59, 59)))
        assertTrue(ChristmasSchedule.isWindow(at(2026, 12, 25, 8, 0, 0)))
        assertTrue(ChristmasSchedule.isWindow(at(2026, 12, 25, 12, 30, 0)))
        assertTrue(ChristmasSchedule.isWindow(at(2026, 12, 25, 23, 59, 59)))
        assertFalse(ChristmasSchedule.isWindow(at(2026, 12, 26, 0, 0, 0)))
    }

    @Test
    fun autoSwitchesAtEightAndRestoresAtMidnightOnDec26() {
        val store = MemoryStore()
        ChristmasSchedule.userChose(AppTheme.Dark, store, at(2026, 12, 24, 22, 0))
        assertEquals("dark", store.getString(AppTheme.key))

        // Before 08:00 on Dec 25: untouched.
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 7, 59, 59)))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))

        // Launch / boundary at 08:00 on Dec 25: auto-switches to Christmas and records prior theme.
        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 8, 0, 0)))
        assertEquals(AppTheme.Christmas, AppTheme.load(store.getString(AppTheme.key)))
        assertEquals(2026, store.getInt(ChristmasSchedule.appliedYearKey, 0))
        assertEquals("dark", store.getString(ChristmasSchedule.savedThemeKey))

        // Subsequent resume / check during Dec 25 is a no-op.
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 18, 0, 0)))
        assertEquals(AppTheme.Christmas, AppTheme.load(store.getString(AppTheme.key)))

        // Cross-day at Dec 26 00:00: restores saved theme and clears saved key.
        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))
        assertNull(store.getString(ChristmasSchedule.savedThemeKey))

        // Further checks stay Dark.
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 9, 0, 0)))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))
    }

    @Test
    fun respectsManualSwitchAwayDuringDec25Window() {
        val store = MemoryStore()
        ChristmasSchedule.userChose(AppTheme.Light, store, at(2026, 12, 20, 10, 0))

        // Auto-switches at 08:00.
        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 8, 5, 0)))
        assertEquals(AppTheme.Christmas, AppTheme.load(store.getString(AppTheme.key)))

        // User manually switches to Dark on Dec 25 afternoon.
        ChristmasSchedule.userChose(AppTheme.Dark, store, at(2026, 12, 25, 14, 0, 0))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))
        assertEquals(2026, store.getInt(ChristmasSchedule.appliedYearKey, 0))
        assertNull(store.getString(ChristmasSchedule.savedThemeKey))

        // Resume / boundary checks on Dec 25 MUST NOT override user's manual choice.
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 20, 0, 0)))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))

        // Crossing into Dec 26 keeps user's Dark choice.
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 0, 0, 1)))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))
    }

    @Test
    fun manualChoiceInsideWindowBeforeFirstReconcileBlocksAutoSwitch() {
        val store = MemoryStore()
        // User opens Settings at 09:00 on Dec 25 and explicitly chooses Light.
        ChristmasSchedule.userChose(AppTheme.Light, store, at(2026, 12, 25, 9, 0, 0))
        assertEquals(2026, store.getInt(ChristmasSchedule.appliedYearKey, 0))
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 9, 1, 0)))
        assertEquals(AppTheme.Light, AppTheme.load(store.getString(AppTheme.key)))
    }

    @Test
    fun alreadyOnChristmasBeforeDec25RestoresLastNonHolidayThemeOnDec26() {
        val store = MemoryStore()
        ChristmasSchedule.userChose(AppTheme.Light, store, at(2026, 12, 20, 10, 0))
        ChristmasSchedule.userChose(AppTheme.Christmas, store, at(2026, 12, 24, 15, 0))
        assertEquals(AppTheme.Christmas, AppTheme.load(store.getString(AppTheme.key)))

        // Entering window records savedTheme = lastNonHolidayTheme ("light") without changing current theme.
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 8, 0, 0)))
        assertEquals("light", store.getString(ChristmasSchedule.savedThemeKey))
        assertEquals(2026, store.getInt(ChristmasSchedule.appliedYearKey, 0))

        // Dec 26 00:00 restores Light cleanly.
        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(AppTheme.Light, AppTheme.load(store.getString(AppTheme.key)))
    }

    @Test
    fun alreadyOnChristmasWithNoPriorChoiceRestoresSystemOnDec26() {
        val store = MemoryStore()
        ChristmasSchedule.userChose(AppTheme.Christmas, store, at(2026, 12, 24, 20, 0))
        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 10, 0, 0)))
        assertEquals("system", store.getString(ChristmasSchedule.savedThemeKey))

        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(AppTheme.System, AppTheme.load(store.getString(AppTheme.key)))
    }

    @Test
    fun upgradedDarkUserManuallyChoosingChristmasBeforeWindowRestoresDarkOnDec26() {
        val store = MemoryStore()
        // Simulate upgraded user from before Christmas feature: appTheme = "dark", no lastNonHolidayKey stored yet.
        store.putString(AppTheme.key, AppTheme.Dark.rawValue)

        // User manually tries Christmas before Dec 25 08:00: prior Dark theme is recorded in lastNonHolidayKey.
        ChristmasSchedule.userChose(AppTheme.Christmas, store, at(2026, 12, 25, 1, 0, 0))
        assertEquals("dark", store.getString(ChristmasSchedule.lastNonHolidayKey))
        // Tapping Christmas again must NOT overwrite lastNonHolidayKey.
        ChristmasSchedule.userChose(AppTheme.Christmas, store, at(2026, 12, 25, 2, 0, 0))
        assertEquals("dark", store.getString(ChristmasSchedule.lastNonHolidayKey))

        assertFalse(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 8, 0, 0)))
        assertEquals("dark", store.getString(ChristmasSchedule.savedThemeKey))

        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 0, 0, 0)))
        assertEquals(AppTheme.Dark, AppTheme.load(store.getString(AppTheme.key)))
    }

    @Test
    fun nextYearTriggersFreshAutoSwitch() {
        val store = MemoryStore()
        ChristmasSchedule.userChose(AppTheme.System, store, at(2026, 12, 24, 12, 0))
        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 25, 8, 0)))
        assertTrue(ChristmasSchedule.reconcile(store, at(2026, 12, 26, 0, 0)))
        assertEquals(AppTheme.System, AppTheme.load(store.getString(AppTheme.key)))

        // Next Christmas (2027) applies again automatically.
        assertTrue(ChristmasSchedule.reconcile(store, at(2027, 12, 25, 8, 0)))
        assertEquals(AppTheme.Christmas, AppTheme.load(store.getString(AppTheme.key)))
        assertEquals(2027, store.getInt(ChristmasSchedule.appliedYearKey, 0))
    }

    @Test
    fun nextBoundaryComputesExactTransitions() {
        assertEquals(at(2026, 12, 25, 8, 0, 0), ChristmasSchedule.nextBoundary(at(2026, 1, 1, 0, 0)))
        assertEquals(at(2026, 12, 25, 8, 0, 0), ChristmasSchedule.nextBoundary(at(2026, 12, 25, 7, 59, 59)))
        assertEquals(at(2026, 12, 26, 0, 0, 0), ChristmasSchedule.nextBoundary(at(2026, 12, 25, 8, 0, 0)))
        assertEquals(at(2026, 12, 26, 0, 0, 0), ChristmasSchedule.nextBoundary(at(2026, 12, 25, 23, 59, 59)))
        assertEquals(at(2027, 12, 25, 8, 0, 0), ChristmasSchedule.nextBoundary(at(2026, 12, 26, 0, 0, 0)))
        assertEquals(at(2027, 12, 25, 8, 0, 0), ChristmasSchedule.nextBoundary(at(2026, 12, 31, 23, 59, 59)))
    }
}
