package com.agentswitch.android

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.design.AppTheme
import com.agentswitch.kit.design.CustomPalette
import com.agentswitch.kit.design.DarkPaletteId
import com.agentswitch.kit.design.HolidaySchedule
import com.agentswitch.kit.design.HolidayStore
import com.agentswitch.kit.design.HolidayTheme
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.design.LightPaletteId
import com.agentswitch.kit.design.PaletteCatalog
import com.agentswitch.kit.design.PaletteTokens
import java.time.ZonedDateTime

/**
 * What this phone keeps of how the app is set (the iPhone's `UserDefaults`): each device keeps its own
 * (docs/ui-v0.md §8: 设置各记各的). Read by the interface as state, written through at once.
 */
class AppSettings(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("settings", Context.MODE_PRIVATE)

    private val holidayStore = object : HolidayStore {
        override fun getString(key: String): String? = prefs.getString(key, null)
        override fun putString(key: String, value: String?) {
            prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
        }

        override fun getInt(key: String, default: Int): Int = prefs.getInt(key, default)
        override fun putInt(key: String, value: Int) {
            prefs.edit().putInt(key, value).apply()
        }

        override fun getBool(key: String, default: Boolean): Boolean = prefs.getBoolean(key, default)
        override fun putBool(key: String, value: Boolean) {
            prefs.edit().putBoolean(key, value).apply()
        }
    }

    init {
        // One-time migration from legacy v1.5.40 `appTheme = "christmas"` into `HolidayTheme.Christmas`.
        HolidaySchedule.migrateLegacy(holidayStore)
    }

    /** The interface's look (docs/ui-v0.md §8): `Pixel` or `Classic`. In force at once. */
    var look: InterfaceLook by mutableStateOf(InterfaceLook.load(prefs.getString(InterfaceLook.key, null)))
        private set

    /** Told when the look changes (the home screen's widget draws in it). */
    var onLook: (() -> Unit)? = null

    fun chooseLook(next: InterfaceLook) {
        val changed = next != look
        look = next
        prefs.edit().putString(InterfaceLook.key, next.rawValue).apply()
        if (changed) onLook?.invoke()
    }

    /** App-wide brightness preference: `System`, `Light`, or `Dark`. In force at once. */
    var theme: AppTheme by mutableStateOf(AppTheme.load(prefs.getString(AppTheme.key, null)))
        private set

    fun chooseTheme(next: AppTheme) {
        theme = next
        prefs.edit().putString(AppTheme.key, next.rawValue).apply()
    }

    /** Independent Light mode color palette (#5564). */
    var lightPalette: LightPaletteId by mutableStateOf(LightPaletteId.load(prefs.getString(LightPaletteId.key, null)))
        private set

    fun chooseLightPalette(next: LightPaletteId) {
        lightPalette = next
        prefs.edit().putString(LightPaletteId.key, next.rawValue).apply()
    }

    /** Independent Dark mode color palette (#5564). */
    var darkPalette: DarkPaletteId by mutableStateOf(DarkPaletteId.load(prefs.getString(DarkPaletteId.key, null)))
        private set

    fun chooseDarkPalette(next: DarkPaletteId) {
        darkPalette = next
        prefs.edit().putString(DarkPaletteId.key, next.rawValue).apply()
    }

    /** User's custom 4-slot Light palette (JSON persisted under `palette.custom.light`). */
    var customLightPalette: CustomPalette? by mutableStateOf(CustomPalette.decode(prefs.getString(CustomPalette.lightKey, null)))
        private set

    /** User's custom 4-slot Dark palette (JSON persisted under `palette.custom.dark`). */
    var customDarkPalette: CustomPalette? by mutableStateOf(CustomPalette.decode(prefs.getString(CustomPalette.darkKey, null)))
        private set

    fun saveCustomPalette(dark: Boolean, custom: CustomPalette) {
        if (dark) {
            customDarkPalette = custom
            prefs.edit().putString(CustomPalette.darkKey, custom.encode()).apply()
            chooseDarkPalette(DarkPaletteId.Custom)
        } else {
            customLightPalette = custom
            prefs.edit().putString(CustomPalette.lightKey, custom.encode()).apply()
            chooseLightPalette(LightPaletteId.Custom)
        }
    }

    fun resetCustomPalette(dark: Boolean, toBase: String) {
        if (dark) {
            customDarkPalette = null
            prefs.edit().remove(CustomPalette.darkKey).apply()
            val preset = DarkPaletteId.load(toBase).let { if (it == DarkPaletteId.Custom) DarkPaletteId.Default else it }
            chooseDarkPalette(preset)
        } else {
            customLightPalette = null
            prefs.edit().remove(CustomPalette.lightKey).apply()
            val preset = LightPaletteId.load(toBase).let { if (it == LightPaletteId.Custom) LightPaletteId.Default else it }
            chooseLightPalette(preset)
        }
    }

    /** Whether seasonal holidays auto-enable inside their local date window. */
    var holidayAuto: Boolean by mutableStateOf(prefs.getBoolean(HolidaySchedule.autoKey, true))
        private set

    fun chooseHolidayAuto(enabled: Boolean) {
        holidayAuto = enabled
        HolidaySchedule.setAutoEnabled(enabled, holidayStore)
    }

    /** Currently active seasonal holiday theme (`None`, `Christmas`, ...). */
    var activeHoliday: HolidayTheme by mutableStateOf(HolidayTheme.load(prefs.getString(HolidaySchedule.activeKey, null)))
        private set

    fun chooseHoliday(next: HolidayTheme, manual: Boolean = true, now: ZonedDateTime = ZonedDateTime.now()) {
        if (manual) {
            HolidaySchedule.userChoseHoliday(next, holidayStore, now)
        } else {
            prefs.edit().putString(HolidaySchedule.activeKey, next.rawValue).apply()
        }
        activeHoliday = next
    }

    /** Keep user's Light/Dark color palette and only overlay seasonal holiday decorations. */
    var holidayDecorationsOnly: Boolean by mutableStateOf(prefs.getBoolean(HolidaySchedule.decorationsOnlyKey, false))
        private set

    fun chooseHolidayDecorationsOnly(enabled: Boolean) {
        holidayDecorationsOnly = enabled
        HolidaySchedule.setDecorationsOnly(enabled, holidayStore)
    }

    /** True when any seasonal holiday decorations (Christmas, New Year's Day, ...) should be rendered. */
    val decorationsActive: Boolean get() = activeHoliday != HolidayTheme.None

    /** Reconciles seasonal holiday schedule against [now]; returns true if [activeHoliday] changed. */
    fun reconcileHoliday(now: ZonedDateTime = ZonedDateTime.now()): Boolean {
        val changed = HolidaySchedule.reconcile(holidayStore, now)
        val loadedTheme = AppTheme.load(prefs.getString(AppTheme.key, null))
        if (theme != loadedTheme) theme = loadedTheme
        val loadedHoliday = HolidayTheme.load(prefs.getString(HolidaySchedule.activeKey, null))
        if (activeHoliday != loadedHoliday) activeHoliday = loadedHoliday
        return changed
    }

    /** Resolves effective [PaletteTokens] for the given [look] and resolved [dark] mode. */
    fun resolvedTokens(look: InterfaceLook, dark: Boolean): PaletteTokens = PaletteCatalog.resolve(
        look = look,
        dark = dark,
        lightId = lightPalette,
        darkId = darkPalette,
        customLight = customLightPalette,
        customDark = customDarkPalette,
        activeHoliday = activeHoliday,
        decorationsOnly = holidayDecorationsOnly,
    )

    /** Where the topics are found (Settings › Rooms, user #833): the rooms list's Topics, a room's bar, or both. */
    var topicEntry: com.agentswitch.kit.api.RoomTopicEntry by mutableStateOf(com.agentswitch.kit.api.RoomTopicEntry.load(prefs.getString(com.agentswitch.kit.api.RoomTopicEntry.key, null)))
        private set

    fun chooseTopicEntry(next: com.agentswitch.kit.api.RoomTopicEntry) {
        topicEntry = next
        prefs.edit().putString(com.agentswitch.kit.api.RoomTopicEntry.key, next.rawValue).apply()
    }

    fun string(key: String): String? = prefs.getString(key, null)
    fun putString(key: String, value: String?) = prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
    fun float(key: String, fallback: Float): Float = prefs.getFloat(key, fallback)
    fun putFloat(key: String, value: Float) = prefs.edit().putFloat(key, value).apply()
    fun bool(key: String, fallback: Boolean): Boolean = prefs.getBoolean(key, fallback)
    fun putBool(key: String, value: Boolean) = prefs.edit().putBoolean(key, value).apply()
}
