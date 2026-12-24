package com.agentswitch.android

import android.content.Context
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.design.AppTheme
import com.agentswitch.kit.design.ChristmasSchedule
import com.agentswitch.kit.design.ChristmasStore
import com.agentswitch.kit.design.InterfaceLook
import java.time.ZonedDateTime

/**
 * What this phone keeps of how the app is set (the iPhone's `UserDefaults`): each device keeps its own
 * (docs/ui-v0.md §8: 设置各记各的). Read by the interface as state, written through at once.
 */
class AppSettings(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("settings", Context.MODE_PRIVATE)

    private val christmasStore = object : ChristmasStore {
        override fun getString(key: String): String? = prefs.getString(key, null)
        override fun putString(key: String, value: String?) {
            prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()
        }

        override fun getInt(key: String, default: Int): Int = prefs.getInt(key, default)
        override fun putInt(key: String, value: Int) {
            prefs.edit().putInt(key, value).apply()
        }
    }

    /** The interface's look (docs/ui-v0.md §8): `Pixel`, the default, or `Classic`. In force at once. */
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

    /** App-wide theme preference: `System`, `Light`, `Dark`, or `Christmas`. In force at once. */
    var theme: AppTheme by mutableStateOf(AppTheme.load(prefs.getString(AppTheme.key, null)))
        private set

    fun chooseTheme(next: AppTheme, manual: Boolean = true, now: ZonedDateTime = ZonedDateTime.now()) {
        if (manual) {
            ChristmasSchedule.userChose(next, christmasStore, now)
        } else {
            prefs.edit().putString(AppTheme.key, next.rawValue).apply()
        }
        theme = next
    }

    /** Applies the Dec 25 08:00..Dec 26 00:00 Christmas auto-switch / restore if due; returns true if theme changed. */
    fun reconcileChristmas(now: ZonedDateTime = ZonedDateTime.now()): Boolean {
        val changed = ChristmasSchedule.reconcile(christmasStore, now)
        val loaded = AppTheme.load(prefs.getString(AppTheme.key, null))
        if (theme != loaded) theme = loaded
        return changed
    }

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
