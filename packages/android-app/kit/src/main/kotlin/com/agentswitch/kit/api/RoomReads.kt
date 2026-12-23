package com.agentswitch.kit.api

/**
 * How a room's page reads the room again and again (user #2488, connection-2476 plan §5; batch2-item5.md, agreed with
 * the iPhone and lead in #2711, #2718): only what is new, most of the time, the room read whole now and then.
 * - With messages read already, a read asks for those after the last ([Ask.after]: `GET /rooms/:id?main=1&after=N`);
 *   what comes is added to what the page has, and the rest (the room, its seats, receipts, reads, stage) stands in
 *   place of what was.
 * - Whole (no `after`, the last [whole] messages), what an `after` cannot see (one deleted, taken back, rewound): the
 *   first read, the first after [again] (the page back on screen, another address), the first after one that failed
 *   (the connection back), and every [wholeEvery] milliseconds.
 * - Exactly [most] new ones: there may be more after them (the Mac gives the earliest [most]), so the page lets go of
 *   what it has and reads the room whole at once. A whole read whose [whole] messages all come after what the page has
 *   may not reach it either: the page starts again from it.
 * - The versions (`ETag`) of the two kinds are kept apart, an `after`'s only for the same `after`; a 304 brings back
 *   the room as that version had it, when the other kind's answer came since (review #2756).
 * - Answers and failures are taken in the order the reads were sent, whole or not (one number for both): one that
 *   comes after a later one was taken is let go, and leaves the page as it is (review #2755, #2760).
 * - What [Ask.after] counts from is the last message an answer brought, not one the page put in itself (the user's own,
 *   said back as it was sent): others' that came before it would be skipped.
 */
class RoomReads(
    private val now: () -> Long = System::currentTimeMillis,
    private val wholeEvery: Long = 30_000,
) {
    /** One read: its number, what it asks for (`after`: those after it; null: the room whole), with what version. */
    data class Ask(val ticket: Long, val after: Int?, val etag: String?)

    /** What the page does with an answer, or with a failure ([failed]). */
    sealed class Take {
        /** Late: a later read's answer or failure was taken; the page is left as it is, its error too (review #2755). */
        data object Late : Take()

        /** Unchanged since what the page shows: nothing new, all is well. */
        data object Same : Take()

        /**
         * The room as it is now: [detail] in place of the last (its messages: the last [whole] of those the page had
         * and those that came); [messages]: every one this answer brought, for the page to keep (review #2754);
         * [startOver]: what the page had is let go first.
         */
        data class Room(val detail: RoomDetail, val messages: List<RoomMessage>, val startOver: Boolean) : Take()

        /**
         * There may be more than came: the page lets go of what it has and reads the room whole at once — [messages]
         * (those that came) said to what waits to be sent first (review #2777). [detail]: the room as this answer has
         * it, for whose the names are by now (review #4808): the whole read may fail.
         */
        data class Again(val detail: RoomDetail, val messages: List<RoomMessage>) : Take()
    }

    private var tickets = 0L
    private var taken = 0L
    private var wholeAt: Long? = null

    /**
     * Each kind's last answer, its version and the read it came by: a 304 says the room is as that answer had it,
     * which may not be what the page shows if the other kind's came since (review #2756).
     */
    private class Seen(val ticket: Long, val etag: String?, val detail: RoomDetail)
    private var wholeSeen: Seen? = null
    private var afterSeen: Pair<Int, Seen>? = null

    /** The read whose answer the page's room (its name, seats, receipts…) is from. */
    private var shown = 0L

    /** The last message read (an answer's, or what the page kept from the last time: [known]); null: none yet. */
    private var last: Int? = null

    /**
     * How far the Mac's answers reach: up to it nothing is missing between two messages the page has. One the page put
     * in itself (the user's own, just said) may stand after others not read yet (review #4760).
     */
    val reached: Int? @Synchronized get() = last

    /** The last whole read taken (unchanged or not), by its number; and the number after which one is wanted. */
    private var wholeTaken = 0L
    private var wholeWanted = 0L

    /** What the next read asks for. */
    @Synchronized
    fun next(): Ask {
        val ticket = ++tickets
        val from = last
        val since = wholeAt
        return if (from == null || wholeTaken <= wholeWanted || since == null || now() - since >= wholeEvery) {
            Ask(ticket, null, wholeSeen?.etag)
        } else {
            Ask(ticket, from, afterSeen?.takeIf { it.first == from }?.second?.etag)
        }
    }

    /**
     * Messages the page shows from a read of before (ResponseCache): a whole read that does not reach them starts the
     * page over (review #2759), as one that does not reach the last answer's.
     */
    @Synchronized
    fun known(messages: List<RoomMessage>) {
        last = maxOf(last, messages.maxOfOrNull { it.seq })
    }

    /** [ask]'s answer ([answer] null: unchanged since its version), to be put on [before] (the room the page has). */
    @Synchronized
    fun took(ask: Ask, answer: Pair<RoomDetail, String?>?, before: RoomDetail?): Take {
        if (ask.ticket < taken) return Take.Late
        taken = ask.ticket
        val after = ask.after
        if (after == null) {
            wholeAt = now()
            wholeTaken = ask.ticket
        }
        if (answer == null) {
            val seen = (if (after == null) wholeSeen else afterSeen?.takeIf { it.first == after }?.second) ?: return Take.Same
            if (seen.ticket == shown) return Take.Same
            // The room is as that answer had it, not as the other kind's since.
            shown = seen.ticket
            return Take.Room(merged(before, seen.detail, after), seen.detail.messages, startOver = false)
        }
        val (detail, etag) = answer
        val seen = Seen(ask.ticket, etag, detail)
        shown = ask.ticket
        if (after == null) {
            wholeSeen = seen
            val first = detail.messages.minOfOrNull { it.seq }
            val had = last
            val startOver = had != null && first != null && detail.messages.size >= whole && first > had
            last = maxOf(if (startOver) null else had, detail.messages.maxOfOrNull { it.seq })
            return Take.Room(detail, detail.messages, startOver)
        }
        afterSeen = after to seen
        if (detail.messages.size >= most) {
            // The rest of what came is as good as ever; the messages are read whole.
            wholeWanted = tickets
            last = null
            afterSeen = null
            return Take.Again(detail, detail.messages)
        }
        last = maxOf(last, detail.messages.maxOfOrNull { it.seq })
        return Take.Room(merged(before, detail, after), detail.messages, startOver = false)
    }

    /** [detail] with its messages: a whole read's as they are; an after's added to those [before] had, the last [whole]. */
    private fun merged(before: RoomDetail?, detail: RoomDetail, after: Int?): RoomDetail {
        if (after == null) return detail
        val kept = before?.messages.orEmpty().associateBy { it.seq }.toMutableMap()
        for (m in detail.messages) kept[m.seq] = m
        return detail.copy(messages = kept.values.sortedBy { it.seq }.takeLast(whole))
    }

    /**
     * [ask] failed: false when a later read was taken (late: the page is left as it is); else taken, in its turn (a
     * later read's answer that comes after it is late), and the next read is whole (the connection back, what changed
     * meanwhile is seen).
     */
    @Synchronized
    fun failed(ask: Ask): Boolean {
        if (ask.ticket < taken) return false
        taken = ask.ticket
        wholeWanted = tickets
        return true
    }

    /** The next read is whole: the page back on screen, another address. */
    @Synchronized
    fun again() {
        wholeWanted = tickets
    }

    /** The page put a message in itself (its own, said back): the next answer is a whole one, not "unchanged". */
    @Synchronized
    fun forget() {
        wholeSeen = null
        afterSeen = null
    }

    /**
     * Nothing read so far, nor still on its way, is to be taken: names go by other members now (lead #4780). The next
     * read is whole, with no version.
     */
    @Synchronized
    fun anew() {
        taken = ++tickets
        wholeWanted = tickets
        last = null
        forget()
    }

    private fun maxOf(a: Int?, b: Int?): Int? = if (a == null) b else if (b == null) a else kotlin.math.max(a, b)

    companion object {
        /** How many messages a whole read brings (the Mac's `PAGE`). */
        const val whole = 200

        /** How many an `after` brings at most (the Mac's `PAGE * 5`). */
        const val most = 1000
    }
}
