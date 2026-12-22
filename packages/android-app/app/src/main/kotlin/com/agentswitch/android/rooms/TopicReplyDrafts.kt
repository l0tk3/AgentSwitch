package com.agentswitch.android.rooms

import androidx.compose.runtime.Stable
import androidx.compose.runtime.mutableStateMapOf
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.say

/**
 * What is written on the Topics page's cards, while the app is open: by Mac too, as two Macs may have a room of the same
 * id. What was written for one waits for it, and is not on the other's card (review #4455).
 */
@Stable
class TopicReplyDrafts {
    /** [mac]: its certificate's fingerprint. */
    data class Key(val mac: String, val room: String, val topic: Int)

    private val texts = mutableStateMapOf<Key, String>()

    operator fun get(key: Key): String = texts[key].orEmpty()
    operator fun set(key: Key, text: String) { if (text.isEmpty()) texts.remove(key) else texts[key] = text }

    /**
     * Says it in its topic only (同时发送到群 is the topic page's to ask for) on [api], the Mac [key] names; false, with
     * nothing sent, when [current] is another by now. Sent, that draft goes, unless something else was written since.
     */
    suspend fun send(key: Key, api: AgentSwitchAPI, current: String?): Boolean {
        if (current != key.mac) return false
        val written = this[key]
        api.say(written.trim(), key.room, topic = key.topic, alsoRoom = false)
        if (this[key] == written) texts.remove(key)
        return true
    }

    /** The Mac was removed: what was written for it goes. */
    fun forget(mac: String) { texts.keys.filter { it.mac == mac }.forEach { texts.remove(it) } }
}
