package com.agentswitch.kit.api

// Who is in a room and what each is at, under the room's name (user #3113; concept #2470): the members' faces, each
// ringed in its state's colour, and the one word that matters most. The iPhone's `RoomPresence.swift`.

/**
 * The mark on its face: what it is at, as [SeatState.mark]; red once its last turn failed, at work while it retries.
 * When [RoomSeat.elsewhere] is true, active turn badges (`waiting`/`busy`/`failed`/`retrying`) belong to another room
 * and are suppressed here (#6229).
 */
val RoomSeat.dot: SeatState.Mark
    get() {
        if (!here) return SeatState.Mark.Ended
        if (elsewhere) {
            return when (state) {
                SeatState.Busy, SeatState.Waiting -> SeatState.Mark.Held
                else -> state?.mark ?: SeatState.Mark.Ended
            }
        }
        if (failed != null && state != SeatState.Exited) return SeatState.Mark.Red
        if (retrying && state == SeatState.Busy) return SeatState.Mark.Spinner
        return state?.mark ?: SeatState.Mark.Ended
    }

/**
 * The faces under the room's name: the members seated here, not the user; those that need the user first, then those
 * at work, then the rest as they sat down.
 */
val RoomDetail.strip: List<RoomSeat>
    get() {
        fun rank(seat: RoomSeat) = when (seat.dot) {
            SeatState.Mark.Amber, SeatState.Mark.Red -> 0
            SeatState.Mark.Spinner -> 1
            else -> 2
        }
        return seats.filter { !it.isUser && it.here }.withIndex()
            .sortedWith(compareBy({ rank(it.value) }, { it.index }))
            .map { it.value }
    }

/**
 * The members under the room's name, in place of `n Sessions` (user #2462, #3113; concept #2470): [strip]'s faces,
 * four at most, then what is left of them and what matters most: how many wait for the user (one that went wrong
 * needs the user too), else how many are at work, else how many there are: `+2 · 2 个等你`.
 */
object RoomTitleMembers {
    const val faces = 4

    fun words(seats: List<RoomSeat>): String {
        val more = seats.size - faces
        return if (more > 0) "+$more · ${word(seats)}" else word(seats)
    }

    /** What matters most of [seats]: `2 个等你`, else `2 个工作中`, else `3 位成员` (ignores `elsewhere` seats; #6229). */
    fun word(seats: List<RoomSeat>): String {
        val needs = seats.count { !it.elsewhere && (it.dot == SeatState.Mark.Amber || it.dot == SeatState.Mark.Red) }
        val busy = seats.count { !it.elsewhere && it.dot == SeatState.Mark.Spinner }
        return when {
            needs > 0 -> "$needs 个等你"
            busy > 0 -> "$busy 个工作中"
            else -> "${seats.size} 位成员"
        }
    }
}

/**
 * The whole line under the room's name (user #3113; review #3320): the faces and their words (`n Sessions` while none
 * is seated), whether it is paused, when it dissolves. Where the bar is narrow, said narrower, never without the pause
 * nor the time: [ways], widest first, of which the page shows the first that fits.
 */
object RoomTitleLine {
    /** One way to say it: the first [faces] of the strip, then [text]. */
    data class Way(val faces: Int, val text: String)

    /**
     * Widest first: every face and all the words; when it dissolves said short ([RoomLife.saysShort]); the words
     * without `+n`; a face fewer at a time, down to one; that face, the pause and the time; the pause and the time;
     * paused said as the list's widget says it, `‖ 5h后解散`. While it is neither paused nor dissolving, the one face
     * and its word are the last.
     */
    fun ways(seats: List<RoomSeat>, sessions: Int, paused: Boolean, life: String?, lifeShort: String?): List<Way> {
        val tail = listOfNotNull("Paused".takeIf { paused }, life)
        val short = listOfNotNull("Paused".takeIf { paused }, lifeShort ?: life)
        fun line(vararg parts: List<String>) = parts.flatMap { it }.joinToString(" · ")
        val ways = mutableListOf<Way>()
        if (seats.isEmpty()) {
            val head = listOf("$sessions ${if (sessions == 1) "Session" else "Sessions"}")
            ways += Way(0, line(head, tail))
            ways += Way(0, line(head, short))
            if (short.isNotEmpty()) ways += Way(0, line(short))
        } else {
            val most = minOf(seats.size, RoomTitleMembers.faces)
            val words = listOf(RoomTitleMembers.words(seats))
            ways += Way(most, line(words, tail))
            ways += Way(most, line(words, short))
            for (k in most downTo 1) ways += Way(k, line(listOf(RoomTitleMembers.word(seats)), short))
            if (short.isNotEmpty()) {
                ways += Way(1, line(short))
                ways += Way(0, line(short))
            }
        }
        if (paused) ways += Way(0, listOfNotNull("‖", lifeShort ?: life).joinToString(" "))
        return ways.distinct()
    }

    /** All of it, for the screen reader whatever way is shown: the widest. */
    fun spoken(seats: List<RoomSeat>, sessions: Int, paused: Boolean, life: String?): String =
        ways(seats, sessions, paused, life, null).first().text
}
