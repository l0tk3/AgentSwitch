package com.agentswitch.android.rooms

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RoomClear
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.anotherNow
import com.agentswitch.kit.api.roomMessagesOf
import kotlinx.coroutines.CancellationException
import java.util.TreeMap

/**
 * One member's messages alone, in place of the room's talk (user #4742: 只看 TA 的消息): the newest, and the pages before
 * them as they are asked for; what it said in topics among them. Of its room page, and let go with the view.
 */
@Stable
class RoomOnly(private val room: RoomPageModel, val from: String) {
    /** Who that is, by the last the room said: a name goes on to another member once it is free (review #4760). */
    private var seat = room.detail?.seat(from)

    /** Said to the Mac with the name each time: it refuses when that is another's by then (lead #4772). */
    val member: String? get() = seat?.member

    /**
     * The name is still that member's in [now]. One that left, its name nobody's, is still looked at; one that goes by
     * another name is not, and one that came back is another. A service from before [RoomSeat.member]: by when it came
     * and its terminal, as two brought in together came at one time (review #4769).
     */
    fun still(now: RoomDetail): Boolean {
        val here = now.seat(from)
        val was = seat ?: return here == null
        val told = was.member != null && now.seats.any { it.member != null }
        val elsewhere = now.seats.any {
            it !== here && if (told) it.member == was.member else it.joinedAt == was.joinedAt && it.terminal == was.terminal
        }
        if (elsewhere || (here != null && if (told) here.member != was.member else here.joinedAt != was.joinedAt)) return false
        // Its terminal may be a new one by now, and the Mac one that gives the number.
        if (here != null) seat = here
        return true
    }

    private var kept = TreeMap<Int, RoomMessage>()

    /** What it said, as far as it was read, oldest first. */
    var messages: List<RoomMessage> by mutableStateOf(emptyList())
        private set

    /** Its first message is among them. */
    var atBeginning: Boolean by mutableStateOf(false)
        private set
    var loadingOlder: Boolean by mutableStateOf(false)
        private set

    /** The first page was read. */
    var read: Boolean by mutableStateOf(false)
        private set
    var error: String? by mutableStateOf(null)

    /** Counts the times it started over: a page before the old first is not its. */
    private var timeline = 0

    /** Still what the page shows, of the Mac it was opened on. */
    private val stands: Boolean get() = room.only === this && !room.past

    fun message(seq: Int): RoomMessage? = kept[seq]

    private fun set(next: TreeMap<Int, RoomMessage>) { kept = next; messages = next.values.toList() }

    private fun mine(m: RoomMessage) = m.from.equals(from, ignoreCase = true) && !room.goneNow(m.seq)

    /** The newest read again; false when it is to be asked again. */
    suspend fun refresh(api: AgentSwitchAPI?): Boolean {
        if (!stands) return true
        if (api == null) {
            // A sample screen (no Mac): what the room's page has.
            set(TreeMap(room.allMessages.filter(::mine).associateBy { it.seq })); atBeginning = true; read = true
            return true
        }
        val page = try {
            api.roomMessagesOf(from, room.id, member, limit = PAGE)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (e.anotherNow) room.leave(this, e.message)
            if (stands) error = e.message ?: e.javaClass.simpleName
            return !stands
        }
        if (!stands) return true
        // A clearing told of meanwhile first: what is kept from before is then without what went.
        room.goneNow(0)
        val whole = page.size < PAGE
        val first = page.firstOrNull()?.seq
        // More came than a page holds, or that is all there is: what was read before is not joined to it.
        val over = whole || first == null || (kept.isNotEmpty() && kept.lastKey() < first)
        val next = if (over) TreeMap() else TreeMap(kept.headMap(first!!, false))
        for (m in page) if (mine(m)) next[m.seq] = m
        if (over) { timeline += 1; atBeginning = whole } else if (!read) atBeginning = false
        set(next)
        read = true
        error = null
        return true
    }

    /** The page before the oldest it has. */
    suspend fun older(api: AgentSwitchAPI?) {
        val first = messages.firstOrNull()?.seq ?: return
        if (api == null || !stands || atBeginning || loadingOlder) return
        loadingOlder = true
        val asked = timeline
        try {
            val page = api.roomMessagesOf(from, room.id, member, before = first, limit = PAGE)
            if (!stands || asked != timeline) return
            val next = TreeMap(kept)
            for (m in page) if (mine(m)) next[m.seq] = m
            // A clearing told of just now has begun it again.
            if (asked != timeline) return
            set(next)
            if (page.size < PAGE) atBeginning = true
            error = null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (e.anotherNow) room.leave(this, e.message)
            if (stands && asked == timeline) error = e.message ?: e.javaClass.simpleName
        } finally {
            loadingOlder = false
        }
    }

    /** As the room's page has them now: one deleted elsewhere is so here; one under another name now is not its. */
    fun heard(messages: List<RoomMessage>) {
        val changed = messages.filter { it.seq in kept && kept[it.seq] != it }
        if (changed.isNotEmpty()) set(TreeMap(kept).also { for (m in changed) if (m.from.equals(from, ignoreCase = true)) it[m.seq] = m else it.remove(m.seq) })
    }

    fun deleted(seqs: List<Int>) = heard(seqs.mapNotNull { kept[it]?.asDeleted() })

    fun cleared(upTo: Int) {
        if (kept.keys.none { RoomClear.gone(it, upTo) }) return
        timeline += 1
        set(TreeMap(kept.tailMap(upTo, false)))
        atBeginning = true
    }

    companion object { const val PAGE = 100 }
}
