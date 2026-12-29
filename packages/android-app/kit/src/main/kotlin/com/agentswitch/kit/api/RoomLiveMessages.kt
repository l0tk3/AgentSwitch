package com.agentswitch.kit.api

import com.agentswitch.kit.feed.waitsForYou
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull

/**
 * The rooms of `GET /live` (the island's feed): each with its last message, and whether that one is for the user —
 * naming the user, answering what the user said, or said by another in a topic the user follows (user #782). Only what
 * the phones' notifications read; the rest of the snapshot is left.
 */
@Serializable
data class LiveRooms(
    val rooms: List<Room> = emptyList(),
    /** The terminals' turns that ended in the last minute, the latest first ([TurnEnds]). */
    val ended: List<End> = emptyList(),
    /** The service's clock when it answered. */
    val now: Long = 0,
) {
    @Serializable
    data class Room(
        val id: String,
        val name: String = "",
        val last: Last? = null,
        /** Set on a room of another node the Mac uses (not sent to a phone, but kept out if it is). */
        val node: JsonElement? = null,
    ) {
        val own: Boolean get() = node == null || node is JsonNull
    }

    @Serializable
    data class Last(val seq: Int = 0, val from: String = "", val text: String = "", val at: Long = 0, val toYou: Boolean = false)

    /**
     * A terminal's turn that ended, well or not. One a room's message started is there only when it went wrong
     * (`byRoom`); one that went wrong and is being tried again is not there until that is settled.
     */
    @Serializable
    data class End(
        val id: String, val title: String = "", val ok: Boolean = true, val at: Double = 0.0, val byRoom: Boolean = false,
        val node: JsonElement? = null,
    )

    /** This Mac's own rooms. */
    val ownRooms: List<Room> get() = rooms.filter { it.own }
}

/**
 * A room's new message for the user, picked out of each `GET /live` (iOS `LiveMessages`, the Mac's `LivePresenter`,
 * user #340, #782): the last message of a room, newer than the one seen before, for the user, and not in the room on
 * screen. The first read after the phone starts (or changes Mac) takes what is there as seen; after it, a room seen for
 * the first time says its message only when it was just said.
 */
class RoomLiveMessages {
    private val seen = HashMap<String, Int>()
    private var started = false

    /** The rooms whose new message for the user is to be told. `watching`: the room on screen, if any. */
    fun receive(feed: LiveRooms, watching: String?): List<LiveRooms.Room> {
        val said = ArrayList<LiveRooms.Room>()
        for (room in feed.ownRooms) {
            val last = room.last ?: continue
            val was = seen[room.id]
            seen[room.id] = maxOf(last.seq, was ?: 0)
            if (!started || !last.toYou || last.seq <= (was ?: 0) || room.id == watching) continue
            if (was != null || feed.now - last.at < freshMs) said += room
        }
        started = true
        return said
    }

    /** Another Mac, or the same one paired again: nothing is seen yet. */
    fun reset() {
        seen.clear()
        started = false
    }

    companion object {
        /** A message first seen this long after it was said is not told. */
        const val freshMs: Long = 10_000
    }
}

/**
 * The ends of the user's own turns to be told, picked out of each `GET /live` (iOS `LiveResults`, `LiveEndNotice`; lead
 * #2052, user #2235): each once; not one a room's message started; what is there at the first read is not news, but for
 * a terminal seen at work before. Several at once are all told: a notification each, where the island shows one.
 *
 * It also knows the terminals seen to come to rest, or to exit, whose end the Mac has not said yet: one that went wrong is kept back
 * for some seconds while the Mac looks whether to try again. [waits] is true for a little while then, so that the phone
 * does not stop following just before.
 */
class TurnEnds {
    private val seen = HashMap<String, Double>()
    private val owed = HashMap<String, Long>()
    private var started = false

    /** Those in a turn at the last look: at work, or waiting for the user in the middle of it. */
    private var busy: Set<String> = emptySet()

    /**
     * The terminals as they are now; `now`: the phone's clock. An end is owed of one in a turn at the last look that
     * rests or has exited since — a process that ends in its turn ends that badly (review #4222).
     */
    fun look(terminals: List<TerminalInfo>, now: Long) {
        for (t in terminals) if (t.id in busy && (t.status == TerminalStatus.Exited || (t.status == TerminalStatus.Idle && !t.waitsForYou))) owed[t.id] = now
        busy = terminals.filter { it.status == TerminalStatus.Working || (it.waitsForYou && it.status != TerminalStatus.Exited) }.map { it.id }.toSet()
    }

    fun receive(feed: LiveRooms): List<LiveRooms.End> {
        val told = ArrayList<LiveRooms.End>()
        for (end in feed.ended.sortedBy { it.at }) {
            if (end.node != null && end.node !is JsonNull) continue
            val was = seen[end.id]
            if (was != null && end.at <= was) continue
            seen[end.id] = end.at
            val watched = owed.remove(end.id) != null
            if ((started || watched) && !end.byRoom) told += end
        }
        started = true
        return told
    }

    /** An end not said yet may still come. */
    fun waits(now: Long): Boolean {
        owed.values.removeAll { now - it !in 0 until waitMs }
        return owed.isNotEmpty()
    }

    companion object {
        /** How long an end is waited for: longer than the Mac takes to settle whether a turn is tried again. */
        const val waitMs: Long = 30_000
    }
}

/** `GET /live`'s rooms; null from a service without it. */
suspend fun AgentSwitchAPI.liveRooms(): LiveRooms? =
    try { get(listOf("live"), LiveRooms.serializer()) }
    catch (e: APIError.Http) { if (e.status == 404) null else throw e }

/** What a room's notification says: `@daemon：好了` (the room's name is its title). */
fun LiveRooms.Last.notice(): String = "${if (from == RoomSeat.you) RoomYou.word else "@$from"}：${RoomText.singleLine(text)}"
