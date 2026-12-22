package com.agentswitch.kit.api

// A member's turn, read on its card (#1045, as the Mac's thinking sheet, user #350): what it was last asked and all it
// did after; and Retry on a turn that failed. The iPhone's `RoomTurn`, `TurnRead` and `RetryLedger` (RoomPresence.swift).

object RoomTurn {
    /** The items from the last thing it was asked on; all of them when what is read holds nothing asked. */
    fun last(items: List<RecordItem>): List<RecordItem> {
        val start = items.indexOfLast { it.kind == RecordItem.Kind.User }
        return if (start < 0) items else items.drop(start)
    }

    /**
     * Pages read back at most for the last thing asked (review #1205): a turn longer than that is shown from where the
     * reading stopped, and says so.
     */
    const val pages = 5
    const val pageSize = 40

    /** What Retry types into its terminal: it goes on from where it stopped (the Mac's). */
    const val retry = "continue"

    /** The failure Retry was pressed on, as it was seen then. */
    data class Failure(val terminal: String, val session: String?, val at: Long?)

    /**
     * Retry still meets what it was pressed on (review #1204): the seat, read again, still in that terminal and still
     * failed of the same failure; the terminal, read again, the same, at rest, in the same session. A failure without
     * its time, or a terminal without its session, is not known well enough to be the same (review #1216).
     */
    fun mayRetry(failure: Failure, seat: RoomSeat?, terminal: TerminalInfo): Boolean {
        val at = failure.at ?: return false
        val session = failure.session ?: return false
        if (seat == null || !seat.here || seat.terminal != failure.terminal || seat.failed?.at != at) return false
        return terminal.id == failure.terminal && terminal.status == TerminalStatus.Idle && terminal.agentSessionId == session
    }
}

/**
 * A member's last turn as read from its session's record: which session it is of — what is shown is never another's
 * (review #1205) — and whether its start was further back than was read ([cut]).
 */
data class TurnRead(val harness: String, val session: String, val items: List<RecordItem>, val cut: Boolean) {
    fun isOf(harness: String, session: String?): Boolean = this.harness == harness && this.session == session
}

/**
 * A session's last turn: its record's last page, and the pages before it until what it was last asked is there, [pages]
 * at most. [previous]: the turn read last time; when the last page goes on from inside it, what was read of it before
 * is kept rather than read again.
 */
suspend fun AgentSwitchAPI.lastTurn(
    harness: String, session: String, previous: TurnRead? = null, pageSize: Int = RoomTurn.pageSize, pages: Int = RoomTurn.pages,
): TurnRead {
    fun asked(items: List<RecordItem>) = items.any { it.kind == RecordItem.Kind.User }
    var page = sessionRecord(harness, session, limit = pageSize)
    if (!asked(page.items) && previous != null && previous.isOf(harness, session)) {
        val at = page.items.firstOrNull()?.let { first -> previous.items.indexOfFirst { it.id == first.id } } ?: -1
        if (at >= 0) {
            // Kept within what one reading may hold, the card left open as long as it is (review #1225).
            val joined = previous.items.take(at) + page.items
            val most = pageSize * pages
            return TurnRead(harness, session, joined.takeLast(most), cut = previous.cut || joined.size > most)
        }
    }
    var items = page.items
    var read = 1
    while (!asked(items) && page.more && read < pages) {
        page = sessionRecord(harness, session, limit = pageSize, before = page.cursor)
        items = page.items + items
        read += 1
    }
    return TurnRead(harness, session, RoomTurn.last(items), cut = !asked(items) && page.more)
}

/**
 * The Retries pressed, kept beyond one card (review #1238): for each failure — on its Mac, in its terminal and session,
 * at its time — whether `continue` is on its way, went, or may have gone. A failure pressed on is not pressed again,
 * from this card or one opened again; a later failure is another, free. Each change gives the next ledger.
 */
class RetryLedger private constructor(private val states: Map<Key, Entry>) {
    constructor() : this(emptyMap())

    enum class State {
        Sending, Sent,

        /** The send got no answer: it may have gone. */
        Unsure,
    }

    /** [mac]: the paired certificate's fingerprint. */
    data class Key(val mac: String?, val failure: RoomTurn.Failure)

    /** [endedAt] (`System.nanoTime`): only a room read asked after that may let it go (review #1251). */
    private data class Entry(val state: State, val endedAt: Long? = null)

    val count: Int get() = states.size

    fun state(key: Key): State? = states[key]?.state

    /** Pressed: on its way now; null when this failure was pressed on before. */
    fun begin(key: Key): RetryLedger? = if (key in states) null else RetryLedger(states + (key to Entry(State.Sending)))

    /** What became of it: sent or unsure kept, from [at]; null — nothing went — frees it. */
    fun end(key: Key, state: State?, at: Long = System.nanoTime()): RetryLedger =
        RetryLedger(if (state == null) states - key else states + (key to Entry(state, at)))

    /**
     * A room of [mac] read, asked at [askedAt]: a Retry whose failure its member no longer has — cleared, or a later
     * one — is over, and goes (review #1243). Only a reading asked after the Retry ended says so; an earlier failure is
     * not taken for a later one's end (review #1251). One on its way stays; so does one whose terminal is not in this room.
     */
    fun settle(mac: String?, seats: List<RoomSeat>, askedAt: Long): RetryLedger {
        val left = states.filterNot { (key, entry) ->
            val ended = entry.endedAt
            if (key.mac != mac || entry.state == State.Sending || ended == null || askedAt - ended <= 0) return@filterNot false
            val seat = seats.firstOrNull { it.terminal == key.failure.terminal } ?: return@filterNot false
            val failed = seat.failed ?: return@filterNot true
            val pressed = key.failure.at
            // The same failure, or one from before it: not over.
            !(failed.at != null && pressed != null && failed.at <= pressed)
        }
        return if (left.size == states.size) this else RetryLedger(left)
    }
}
