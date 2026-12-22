package com.agentswitch.android.rooms

import androidx.compose.runtime.Stable
import androidx.compose.runtime.mutableStateMapOf
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RoomCleared
import com.agentswitch.kit.api.RoomDeedKind
import com.agentswitch.kit.api.clearRoom
import com.agentswitch.kit.api.deleteRoomMessage
import com.agentswitch.kit.api.deleteRoomMessages
import com.agentswitch.kit.api.recallRoomMessage
import com.agentswitch.kit.api.recallRoomMessages
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** One clearing, deleting or recalling of a room's messages: under way, or what it came to until that is put away. */
data class RoomDeed(
    /** Counts them: a page does once what each asks of it. */
    val n: Long,
    val kind: RoomDeedKind,
    /** The messages it is of; none for a clearing. */
    val seqs: List<Int>,
    val running: Boolean = true,
    /** The Mac did it. */
    val done: Boolean = false,
    /** What it came to, to be read; null: nothing to say. */
    val says: String? = null,
) {
    val failed: Boolean get() = !running && !done
}

/**
 * What the user does to a room's messages at once (user #4555, #4561), one at a time in each room and each sent once: a
 * recall takes tens of seconds, and its page may be left and opened again meanwhile — it goes on, and is not to be
 * pressed again, nor the room cleared, until it is answered. Kept past the page, by room; another Mac's are let go.
 */
@Stable
class RoomDeeds(private val scope: () -> CoroutineScope, private val cleared: (room: String, RoomCleared) -> Unit) {
    private val states = mutableStateMapOf<String, RoomDeed>()
    private val jobs = HashMap<String, Job>()
    private var count = 0L

    fun of(room: String): RoomDeed? = states[room]
    fun running(room: String): Boolean = states[room]?.running == true

    /**
     * False, with nothing sent, while another is under way in the room. [after]: how far the room was cleared when the
     * user was asked, for a clearing.
     */
    fun start(api: AgentSwitchAPI, room: String, kind: RoomDeedKind, seqs: List<Int> = emptyList(), after: Int = 0): Boolean {
        if (running(room) || (kind != RoomDeedKind.Clear && seqs.isEmpty())) return false
        val deed = RoomDeed(++count, kind, seqs)
        states[room] = deed
        jobs[room] = scope().launch {
            val end = try {
                deed.copy(running = false, done = true, says = ask(api, room, deed, after))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Not cleared again: it was, elsewhere, since the user was asked. What went then goes here too.
                (e as? APIError.Http)?.cleared?.let { if (states[room]?.n == deed.n) cleared(room, it) }
                deed.copy(running = false, says = kind.why(e))
            }
            // Another Mac's by now: not of this one's room of the same number.
            if (states[room]?.n == deed.n) { states[room] = end; jobs.remove(room) }
        }
        return true
    }

    private suspend fun ask(api: AgentSwitchAPI, room: String, deed: RoomDeed, after: Int): String? {
        // One alone goes the way it always did, which an older service has too.
        val one = deed.seqs.singleOrNull()
        when (deed.kind) {
            RoomDeedKind.Clear -> api.clearRoom(room, after)?.let { if (states[room]?.n == deed.n) cleared(room, it) }
            RoomDeedKind.Delete, RoomDeedKind.Tell -> {
                val tell = deed.kind == RoomDeedKind.Tell
                if (one != null) api.deleteRoomMessage(room, one, tell) else api.deleteRoomMessages(room, deed.seqs, tell)
            }
            RoomDeedKind.Recall -> return (if (one != null) api.recallRoomMessage(room, one) else api.recallRoomMessages(room, deed.seqs)).says
        }
        return null
    }

    /** What it came to has been read. */
    fun putAway(room: String) { states[room]?.let { if (!it.running) states[room] = it.copy(says = null) } }

    /** Another Mac. */
    fun reset() {
        states.clear()
        for (job in jobs.values) job.cancel()
        jobs.clear()
    }
}
