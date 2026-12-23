package com.agentswitch.android.rooms

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RoomClear
import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.anotherNow
import com.agentswitch.kit.api.roomNumbers
import com.agentswitch.kit.api.roomMessagesOf
import kotlinx.coroutines.CancellationException
import java.util.TreeMap

/**
 * One member's messages alone, in place of the room's talk (user #4742: 只看 TA 的消息): the newest, and the pages before
 * them as they are asked for; what it said in topics among them. Of its room page, and let go with the view.
 */
@Stable
class RoomOnly(private val room: RoomPageModel, val from: String) {
    /**
     * Said to the Mac with the name each time: it refuses when that is another's by then (lead #4772). The one the
     * room's detail gives: with the name another's there, this view is left ([RoomPageModel.round]).
     */
    val member: String? get() = room.detail?.seat(from)?.member

    private var kept = TreeMap<Int, RoomMessage>()

    /** How far it was read, both ways, the deleted ones an older service gives among them: not only what is shown. */
    private var oldest: Int? = null
    private var newest: Int? = null

    /** What it said, as far as it was read, oldest first; none that is deleted (user #4907). */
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

    private fun mine(m: RoomMessage) = m.from.equals(from, ignoreCase = true) && !m.deleted && !room.isDeleted(m.seq) && !room.goneNow(m.seq)

    /** The newest read again; false when it is to be asked again. */
    suspend fun refresh(api: AgentSwitchAPI?): Boolean {
        if (!stands) return true
        if (api == null) {
            // A sample screen (no Mac): what the room's page has.
            set(TreeMap(room.allMessages.filter(::mine).associateBy { it.seq })); atBeginning = true; read = true
            return true
        }
        // A name of a room kept from before may be another's by now, and an older service tells no difference: whose it is
        // first, by the room as the Mac has it (lead #4804). The page asks here again once it is read.
        if (!room.heard) return true
        val next: TreeMap<Int, RoomMessage>
        val low: Int?
        val high: Int?
        val over: Boolean
        var ended: Boolean
        try {
            val whose = member
            var page = api.roomMessagesOf(from, room.id, whose, limit = PAGE)
            if (!stands) return true
            room.heardOf(page)
            // A clearing told of meanwhile first: what is kept from before is then without what went.
            room.goneNow(0)
            ended = page.size < PAGE
            var first = page.firstOrNull()?.seq
            val had = newest
            // Those it had where this page reaches, and not in it: deleted (a service that leaves them out tells no other
            // way). Not without its number: an older service gives none of a name that was changed, and those stand.
            val here = page.mapTo(HashSet()) { it.seq }
            if (whose != null) room.lost((if (ended || first == null) kept else kept.tailMap(first, true)).keys.filter { it !in here })
            // More came than a page holds, or that is all there is: what was read before is not joined to it.
            over = ended || first == null || (had != null && had < first)
            high = page.lastOrNull()?.seq
            val all = ArrayList(page)
            // An older service's page may be of deleted ones alone: on to those before, or it would say there are none.
            while (!ended && first != null && all.none(::mine) && (over || kept.isEmpty())) {
                page = api.roomMessagesOf(from, room.id, member, before = first, limit = PAGE)
                if (!stands) return true
                room.heardOf(page)
                all += page
                ended = page.size < PAGE
                first = page.firstOrNull()?.seq ?: first
            }
            low = first
            next = if (over || low == null) TreeMap() else TreeMap(kept.headMap(low, false))
            for (m in all) if (mine(m)) next[m.seq] = m
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (e.anotherNow) room.leave(this, e.message)
            if (stands) error = e.message ?: e.javaClass.simpleName
            return !stands
        }
        if (over) { timeline += 1; atBeginning = ended; oldest = low } else {
            // Read on past what it had, to the first or not; else where it had come to stands.
            if (ended) atBeginning = true else if (!read) atBeginning = false
            // Reached earlier than the old first (many deleted elsewhere): an older page still on its way is stale.
            if (low != null && oldest?.let { low < it } == true) timeline += 1
            oldest = listOfNotNull(oldest, low).minOrNull()
        }
        newest = high
        set(next)
        read = true
        error = null
        return true
    }

    /**
     * Those read that stand no more, further up too than a read of the newest reaches: by the numbers of all that do
     * (lead #4940). Only those it had as they were asked for, and as far back as the numbers given go.
     */
    suspend fun check(api: AgentSwitchAPI?) {
        val whose = member
        val had = kept.keys.toList()
        if (api == null || !stands || !read || whose == null || had.isEmpty() || room.numbers == false) return
        val got = try {
            api.roomNumbers(room.id, from = from, member = whose)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            // Not asked for by the user: asked again before long.
            if (e.anotherNow) room.leave(this, e.message)
            return
        } ?: return
        if (!stands) return
        val low = if (got.total > got.seqs.size) got.seqs.firstOrNull() ?: return else 0
        val stand = got.seqs.toHashSet()
        room.lost(had.filter { it >= low && it !in stand })
    }

    /** The page before the oldest it has read; on, while there are only deleted ones (an older service's). */
    suspend fun older(api: AgentSwitchAPI?) {
        if (api == null || !stands || atBeginning || loadingOlder) return
        var first = oldest ?: return
        loadingOlder = true
        val asked = timeline
        try {
            while (true) {
                val page = api.roomMessagesOf(from, room.id, member, before = first, limit = PAGE)
                if (!stands) return
                room.heardOf(page)
                if (asked != timeline) return
                val next = TreeMap(kept)
                for (m in page) if (mine(m)) next[m.seq] = m
                // A clearing told of just now has begun it again.
                if (asked != timeline) return
                val more = next.size > kept.size
                set(next)
                error = null
                // Where it is by all that came, the deleted too.
                page.firstOrNull()?.let { first = it.seq; oldest = it.seq }
                if (page.size < PAGE) atBeginning = true
                if (more || atBeginning) return
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (e.anotherNow) room.leave(this, e.message)
            if (stands && asked == timeline) error = e.message ?: e.javaClass.simpleName
        } finally {
            loadingOlder = false
        }
    }

    /** As any read has them now: one deleted is not here any more (user #4907), nor one under another name now. */
    fun heard(messages: List<RoomMessage>) {
        val changed = messages.filter { it.seq in kept && kept[it.seq] != it }
        if (changed.isNotEmpty()) set(TreeMap(kept).also { for (m in changed) if (m.from.equals(from, ignoreCase = true) && !m.deleted) it[m.seq] = m else it.remove(m.seq) })
    }

    fun deleted(seqs: Collection<Int>) {
        if (seqs.any { it in kept }) set(TreeMap(kept).also { for (n in seqs) it.remove(n) })
    }

    /** None of those read is left, and there are more before: to be read on, not said to be none. */
    val ranOut: Boolean get() = read && messages.isEmpty() && !atBeginning

    fun cleared(upTo: Int) {
        if (kept.keys.none { RoomClear.gone(it, upTo) }) return
        timeline += 1
        set(TreeMap(kept.tailMap(upTo, false)))
        atBeginning = true
    }

    companion object {
        const val PAGE = 100

        /** How often [check] is asked while the page is seen: as often as the room is read whole. */
        const val checkEveryMs = 30_000L
    }
}
