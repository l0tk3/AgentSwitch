package com.agentswitch.kit.api

import com.agentswitch.kit.connection.ConnectionState
import com.agentswitch.kit.connection.LinkSignals
import com.agentswitch.kit.connection.RetrySchedule
import java.util.UUID
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.isActive
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * A message the user sent that the Mac has not said back yet (user #2488, connection-2476 plan §4, Telegram's
 * `random_id`): in the room at once, Sending until the Mac has it, Not Sent when it could not be.
 */
data class RoomOutgoing(
    /** The app's own number for it, the same each time it is sent (`Idempotency-Key`). */
    val cid: String,
    val room: String,
    val text: String,
    val replyTo: Int? = null,
    /** Said in a topic (the number of the message it hangs from); `alsoRoom`: to the room as well. */
    val topic: Int? = null,
    val alsoRoom: Boolean = false,
    /** What it comes with, counted (the app keeps the pictures themselves by [cid] until they are put on the Mac). */
    val attachments: Int = 0,
    /** Milliseconds since 1970: when the user sent it. */
    val at: Long = System.currentTimeMillis(),
    val state: State = State.Sending,
    /** Why the Mac refused it (Not Sent); null: the way to it failed. */
    val why: String? = null,
    /**
     * A send of it may have reached the Mac (it left the phone and no answer came): sent again by itself only to a Mac
     * known to keep the numbers, until the Mac has it or the user taps Retry (review #2980 on the iPhone's).
     */
    val mayBeThere: Boolean = false,
) {
    enum class State { Sending, NotSent }

    /** It stands in the room's own talk (not only in a topic). */
    val inRoom: Boolean get() = topic == null || alsoRoom

    /** Its foot, as both phones say it (batch2-send.md). */
    val foot: String get() = when (state) {
        State.Sending -> "Sending…"
        State.NotSent -> "Not Sent · Tap to Retry"
    }

    companion object {
        /** A new number: 32 hex digits, which the Mac takes (8 to 64 letters, digits, `-`, `_`). */
        fun newCid(): String = UUID.randomUUID().toString().replace("-", "")

        /**
         * The numbers of the user's own messages in [messages]: only those say one sent from here is there (the Mac
         * knows a number again only from the one who sent it; a member's message may carry the same; review #2688).
         */
        fun numbers(messages: List<RoomMessage>): Set<String> =
            messages.mapNotNullTo(HashSet()) { if (it.from == RoomSeat.you) it.cid else null }
    }
}

/**
 * What the user sent and the Mac has not said back yet, for one Mac (user #2488, connection-2476 plan §4; agreed with
 * the iPhone in batch2-send.md and batch2-ios.md):
 * - One line per room, its page's and its topics' together, each in the order sent; one still Sending holds back those
 *   after it, one Not Sent does not. Retry puts it at the end.
 * - What never left the phone (no network, no address, refused, no such host: [APIError.Unreachable], an
 *   [APIError.Transport] that is `unsent`) stays Sending on any Mac: the Mac cannot have it.
 * - What may have reached the Mac (a wait run out, the line cut): on a Mac known to keep the numbers (its last answer
 *   came with one) it stays Sending and goes again with the same number; on any other it is Not Sent, sent again only
 *   when tapped. Known so before each send, not only when it failed: the Mac's answers to other rooms meanwhile may
 *   say it keeps none now; and kept so through a later try that never left the phone (review #2980 on the iPhone's).
 * - Sent again at once when the connection is back ([connected]); while connected but failing, at the retries' pace;
 *   behind ([leave]) not on a timer, nor on one set before it went behind, only once the connection is checked in
 *   front again (review #2981).
 * - The Mac refused it ([Refused], or an answer that is an error): Not Sent, with why.
 * - Gone once the Mac has it: from its answer, or a read of the room that holds its number among the user's own
 *   ([seen], which hands on the message as the answer would: review #2984) — at once, even while it is on its way
 *   (how that send ends is nothing to it then), and the next goes.
 */
class RoomOutbox(
    private val scope: CoroutineScope,
    /** One message to the Mac (its pictures put there first): the Mac's answer, or what went wrong. */
    private val send: suspend (RoomOutgoing) -> RoomSaid,
    /** The Mac has it: the page shows the message itself in its place. */
    private val said: (RoomOutgoing, RoomMessage) -> Unit = { _, _ -> },
    /** Off the line without its answer (a read held it, Delete): what it came with can be let go. */
    private val gone: (RoomOutgoing) -> Unit = {},
    private val retry: RetrySchedule = RetrySchedule.standard,
    /** How far a room was cleared (user #4555); null: never. */
    private val clearedUpTo: (String) -> Int? = { null },
) {
    /** The Mac would not take it (the app's words for why, a picture too large): Not Sent, not tried again by itself. */
    class Refused(val why: String) : Exception(why)

    /** Off the line while it was being sent ([holds] no more): nothing more of it goes. */
    class Withdrawn : Exception("taken off the line")

    private val all = MutableStateFlow<List<RoomOutgoing>>(emptyList())

    /** Every one not said back yet, in the order they go. */
    val items: StateFlow<List<RoomOutgoing>> = all.asStateFlow()

    /** This Mac keeps the numbers (sending again is safe): what its last answer said; null until one does. */
    @Volatile var dedupes: Boolean? = null
        private set

    /** The app is behind: nothing is sent again on a timer. */
    @Volatile private var behind = false

    /** The times it went behind, counted: a timer set before the last one does not end its wait (review #2981). */
    @Volatile private var leaves = 0L

    private val lock = Any()
    private val draining = HashMap<String, Job>()
    /** Each room's message waiting to go again, and what wakes its wait. */
    private val wakes = HashMap<String, Pair<String, CompletableDeferred<Unit>>>()

    /**
     * Counts the connection coming back ([connected]): one that comes while a send is out is not missed by the wait
     * after it. Only that wakes every line; one message taken off wakes only a wait for it (review #2772).
     */
    private var wakings = 0L

    /** Counts the Macs ([reset]): a send to the last one that ends after says nothing to this one (review #2690). */
    private var era = 0L

    /** Each room's message on its way, and its send: stopped when it leaves the line, so the next need not wait. */
    private val onTheWay = HashMap<String, Pair<String, Job>>()

    fun submit(outgoing: RoomOutgoing) {
        all.update { it + outgoing.copy(state = RoomOutgoing.State.Sending, why = null) }
        drain(outgoing.room)
    }

    /**
     * Tapped: sent again, with its number, after those waiting now — the user's choice, whether or not the Mac may have
     * it already; from then on only what that send does counts. An answer to a message cleared since goes without its
     * quote: with it, the Mac refuses it each time (409; lead #4590).
     */
    fun retry(cid: String) {
        val item = all.value.firstOrNull { it.cid == cid } ?: return
        all.update { list -> list.filterNot { it.cid == cid } + item.copy(state = RoomOutgoing.State.Sending, why = null, mayBeThere = false, replyTo = item.replyTo?.takeUnless { RoomClear.gone(it, clearedUpTo(item.room)) }) }
        drain(item.room)
    }

    /** Taken off the phone, Sending or Not Sent: not sent again (one on its way that the Mac takes is said as ever). */
    fun remove(cid: String) {
        val item = all.value.firstOrNull { it.cid == cid } ?: return
        all.update { list -> list.filterNot { it.cid == cid } }
        gone(item)
        stop(item)
        wake(item)
    }

    /**
     * [room]'s messages up to [upTo] were cleared (user #4555): what was still to go to one of their topics has nowhere
     * to go, and leaves the line; how many. One the Mac had taken before says nothing more here either.
     */
    fun cleared(room: String, upTo: Int): Int {
        val lost = all.value.filter { it.room == room && RoomClear.gone(it.topic, upTo) }
        for (item in lost) remove(item.cid)
        return lost.size
    }

    /** It is still on the line: a send of it goes on (its pictures one by one, then the words) only while it is. */
    fun holds(cid: String): Boolean = all.value.any { it.cid == cid }

    /** The connection is back: what waits for it goes now. */
    fun connected() {
        val rooms = all.value.filter { it.state == RoomOutgoing.State.Sending }.map { it.room }.toSet()
        synchronized(lock) {
            wakings += 1
            for ((_, wake) in wakes.values) wake.complete(Unit)
        }
        for (room in rooms) drain(room)
    }

    /**
     * Behind: what waits is sent again only once the app is back and has checked the connection ([connected]) — a timer
     * set before is no longer heard, however soon the app is in front again (review #2981).
     */
    fun leave() {
        behind = true
        leaves += 1
    }

    /** In front again: the retries' pace again; what waits goes once the connection is checked ([connected]). */
    fun front() {
        behind = false
    }

    /**
     * A read of [room]: those whose number it holds among the user's own messages are there (review #2688): off the
     * line at once, even one on its way, and the room's next goes. Each one's message is [said] first, as an answer's
     * is: read in the room, a reply sent to a topic as well stands in the topic at once too, not only once the topic's
     * own read has it (never, offline), and the other way round (review #2984 on the iPhone's).
     */
    fun seen(room: String, messages: List<RoomMessage>) {
        val cids = RoomOutgoing.numbers(messages)
        if (cids.isEmpty()) return
        val there = all.value.mapNotNull { item ->
            if (item.room != room || item.cid !in cids) return@mapNotNull null
            messages.lastOrNull { it.from == RoomSeat.you && it.cid == item.cid }?.let { item to it }
        }
        if (there.isEmpty()) return
        for ((item, message) in there) said(item, message)
        val numbers = there.mapTo(HashSet()) { it.first.cid }
        all.update { list -> list.filterNot { it.cid in numbers } }
        for ((item, _) in there) {
            gone(item)
            stop(item)
            wake(item)
        }
    }

    /** The sample screens' (no Mac): these stand as they are, nothing is sent. */
    fun demo(items: List<RoomOutgoing>) {
        all.value = items
    }

    /** Another Mac, or none: nothing of the last one's goes to it. */
    fun reset() {
        synchronized(lock) {
            era += 1
            for (job in draining.values) job.cancel()
            draining.clear()
            for ((_, wake) in wakes.values) wake.complete(Unit)
            wakes.clear()
            onTheWay.clear()
            all.value = emptyList()
            dedupes = null
        }
    }

    /** [item]'s send, if it is on its way, stops (review #2733): what it did is nothing to it now; the next goes. */
    private fun stop(item: RoomOutgoing) {
        synchronized(lock) { onTheWay[item.room]?.takeIf { it.first == item.cid }?.second }?.cancel()
    }

    /** [item] off the line: its room's wait, if it is [item]'s, ends — the next goes. Another's wait goes on. */
    private fun wake(item: RoomOutgoing) {
        synchronized(lock) { wakes[item.room]?.takeIf { it.first == item.cid }?.second }?.complete(Unit)
    }

    private fun drain(room: String) {
        synchronized(lock) {
            if (draining[room]?.isActive == true) return
            val era = era
            draining[room] = scope.launch { run(room, era) }
        }
    }

    private suspend fun run(room: String, era: Long) {
        var failures = 0
        while (true) {
            val next = all.value.firstOrNull { it.room == room && it.state == RoomOutgoing.State.Sending } ?: return
            // It may be on the Mac already, and this Mac is not known to keep the numbers (any more: another room's
            // answer may have said so while it waited): sent again it could be said twice. A tap (review #2980).
            if (next.mayBeThere && dedupes != true) {
                notSent(next.cid, null)
                continue
            }
            val woken = synchronized(lock) { wakings }
            val outcome = supervisorScope {
                val going = async { send(next) }
                synchronized(lock) { onTheWay[room] = next.cid to going }
                try {
                    Result.success(going.await())
                } catch (e: CancellationException) {
                    // The line itself stopped (another Mac): so does this. Its send stopped as it left the line
                    // (Delete, a read that holds it): the next goes now.
                    if (!isActive) throw e
                    Result.failure(e)
                } catch (e: Exception) {
                    Result.failure(e)
                } finally {
                    synchronized(lock) { if (onTheWay[room]?.second === going) onTheWay.remove(room) }
                }
            }
            // Another Mac since it went (one that did not stop when told): nothing of its answer is this one's.
            if (synchronized(lock) { era != this.era }) return
            val answer = outcome.getOrNull()
            if (answer != null) {
                failures = 0
                // What this Mac does now (one put back to an older version keeps no numbers again; batch2-ios.md §6).
                dedupes = answer.message.cid != null
                // The page has the message itself before this one goes: no moment with neither.
                said(next, answer.message)
                all.update { list -> list.filterNot { it.cid == next.cid } }
                continue
            }
            // Off the line meanwhile (a read held it, Delete): how this send ended is nothing to it; the next goes.
            if (!holds(next.cid)) continue
            val error = outcome.exceptionOrNull()
            val way = error is APIError && error.isNetworkFailure
            val unsent = error == APIError.Unreachable || (error is APIError.Transport && error.unsent)
            // It left the phone and no answer came: the Mac may have it, from now on (review #2980).
            if (way && !unsent) all.update { list -> list.map { if (it.cid == next.cid) it.copy(mayBeThere = true) else it } }
            val mayBeThere = all.value.firstOrNull { it.cid == next.cid }?.mayBeThere == true
            if (way && (!mayBeThere || dedupes == true)) {
                // Kept, and sent again with its number: when the connection is back; while it stands, at the retries' pace.
                failures += 1
                wait(room, next.cid, if (error == APIError.Unreachable) null else retry.delay(failures), woken)
                continue
            }
            // A Mac that may not know it again, and it may have it: sending it twice could say it twice. It waits for a tap.
            val why = when {
                way -> null
                error is Refused -> error.why
                else -> error?.message?.ifEmpty { null } ?: error?.javaClass?.simpleName
            }
            // An answer to a message cleared meanwhile: its quote is let go, here where it is known, and it waits for the
            // user to say whom it is for (lead #4590, review #4632). Another 409 leaves the quote.
            if (error is APIError.Http && error.status == 409 && RoomClear.refusesQuote(next.replyTo, why)) {
                all.update { list -> list.map { if (it.cid == next.cid) it.copy(replyTo = null) else it } }
            }
            notSent(next.cid, why)
        }
    }

    private fun notSent(cid: String, why: String?) {
        all.update { list -> list.map { if (it.cid == cid) it.copy(state = RoomOutgoing.State.NotSent, why = why) else it } }
    }

    /**
     * [cid], [room]'s first, waits: until the connection is back ([connected]) — or was since [woken] — or it is taken
     * off the line ([remove], [seen]), or [pace] has gone by in front, the app not behind since.
     */
    private suspend fun wait(room: String, cid: String, pace: kotlin.time.Duration?, woken: Long) {
        val wake = CompletableDeferred<Unit>()
        synchronized(lock) {
            if (wakings != woken || all.value.none { it.cid == cid }) return
            wakes[room] = cid to wake
        }
        val leaves = leaves
        try {
            if (pace == null || behind) {
                wake.await()
            } else if (withTimeoutOrNull(pace) { wake.await() } == null && (behind || this.leaves != leaves)) {
                // Behind when it is due, or since it was set (back in front before the connection's check, review
                // #2981): it waits for that check.
                wake.await()
            }
        } finally {
            synchronized(lock) { if (wakes[room]?.second === wake) wakes.remove(room) }
        }
    }
}

/**
 * When what waits in a [RoomOutbox] goes again, from the connection's news (batch2-ios.md §4): an address where there
 * was none, or another; and a network again while the address was kept through none — the same Wi-Fi back keeps it,
 * so only the signals say so (review #2689).
 */
class OutboxWakes(private val wake: () -> Unit) {
    private var endpoint: APIEndpoint? = null
    private var offline = false

    @Synchronized
    fun state(state: ConnectionState) {
        val before = endpoint
        endpoint = state.endpoint
        if (endpoint != null && endpoint != before) wake()
    }

    @Synchronized
    fun signals(signals: LinkSignals) {
        val was = offline
        offline = signals.offline
        if (was && !offline && endpoint != null) wake()
    }

    /** Another connection: nothing of the last one's is known. */
    @Synchronized
    fun reset() {
        endpoint = null
        offline = false
    }
}
