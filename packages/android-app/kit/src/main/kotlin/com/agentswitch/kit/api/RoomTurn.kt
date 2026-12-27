package com.agentswitch.kit.api

import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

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

    /**
     * The failure Retry was pressed on, as the room said it then.
     * [node] is non-null for cross-node remote seats (#6229) so remote terminal IDs never collide with local ones.
     */
    data class Failure(val terminal: String, val session: String?, val at: Long, val node: String? = null)

    /** What became of a Retry. */
    sealed interface Retried {
        data object Sent : Retried

        /** Nothing went, and why. */
        data class Refused(val why: String) : Retried

        /** It may have gone: no answer, or one lost further on, or the agent did not confirm it (504). */
        data object Unsure : Retried
    }

    const val tooOld = "Mac 上的服务版本较旧，不能从这里重试，请先更新 Mac。"
    const val gone = "它的终端已经不在了。"
}

/**
 * Its failed turn goes on (docs/terminal-v0.md 失败后点 Retry): the service looks, right before it types, that it is
 * still that failure in that session, at rest, its input box empty, and takes the same failure once. Never `/input` in
 * its place: that types whatever is there now (review #4309).
 */
suspend fun AgentSwitchAPI.retryFailedTurn(failure: RoomTurn.Failure): RoomTurn.Retried =
    postRetry(listOf("terminals", failure.terminal, "retry"), failure)

/**
 * Cross-node remote seat proxy: retry a failed turn (`POST /rooms/:id/seats/:handle/retry`, #6229).
 * Uses the same body and safety/error classification as [retryFailedTurn].
 */
suspend fun AgentSwitchAPI.retryRemoteSeatTurn(room: String, handle: String, failure: RoomTurn.Failure): RoomTurn.Retried =
    postRetry(listOf("rooms", room, "seats", handle, "retry"), failure)

private suspend fun AgentSwitchAPI.postRetry(path: List<String>, failure: RoomTurn.Failure): RoomTurn.Retried {
    val body = JsonObject(mapOf("session" to JsonPrimitive(failure.session), "failedAt" to JsonPrimitive(failure.at)))
    return try {
        send("POST", path, body, JsonObject.serializer(), OKReply.serializer(), timeout = retryTimeout)
        RoomTurn.Retried.Sent
    } catch (e: APIError) {
        when {
            // A route it does not know and a terminal that is no more are both 404; the second has a code (lead #4335).
            e is APIError.Http && e.status == 404 -> RoomTurn.Retried.Refused(if (e.code == "gone") RoomTurn.gone else RoomTurn.tooOld)
            e is APIError.Http && e.status >= 500 -> RoomTurn.Retried.Unsure
            e is APIError.Decoding || e is APIError.Transport && !e.unsent -> RoomTurn.Retried.Unsure
            else -> RoomTurn.Retried.Refused("没有重试：${e.message}")
        }
    }
}

/** OpenCode is given it through its own service, which may take a moment; longer than an ordinary request, as its time is the Mac's work. */
private val retryTimeout = 20.seconds

/**
 * A member's last turn as read from its session's record: which session it is of — what is shown is never another's
 * (review #1205) — whether its start was further back than was read ([cut]), and optional [etag] for `If-None-Match`.
 */
data class TurnRead(val harness: String, val session: String, val items: List<RecordItem>, val cut: Boolean, val etag: String? = null) {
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
 * Cross-node remote seat's last turn via `GET /rooms/:id/seats/:handle/record` (#6229), honoring `If-None-Match` / `304`
 * on the first page when polling the same harness & session.
 */
suspend fun AgentSwitchAPI.lastRemoteTurn(
    room: String,
    handle: String,
    harness: String,
    session: String,
    previous: TurnRead? = null,
    pageSize: Int = RoomTurn.pageSize,
    pages: Int = RoomTurn.pages,
): TurnRead {
    fun asked(items: List<RecordItem>) = items.any { it.kind == RecordItem.Kind.User }
    val sameSessionPrev = previous?.takeIf { it.isOf(harness, session) }
    val first = remoteSeatRecord(room, handle, limit = pageSize, etag = sameSessionPrev?.etag)
        ?: return sameSessionPrev ?: TurnRead(harness, session, emptyList(), cut = false)
    var (page, etag) = first
    if (!asked(page.items) && sameSessionPrev != null) {
        val at = page.items.firstOrNull()?.let { f -> sameSessionPrev.items.indexOfFirst { it.id == f.id } } ?: -1
        if (at >= 0) {
            val joined = sameSessionPrev.items.take(at) + page.items
            val most = pageSize * pages
            return TurnRead(harness, session, joined.takeLast(most), cut = sameSessionPrev.cut || joined.size > most, etag = etag)
        }
    }
    var items = page.items
    var read = 1
    while (!asked(items) && page.more && read < pages) {
        val older = remoteSeatRecord(room, handle, limit = pageSize, before = page.cursor) ?: break
        page = older.first
        items = page.items + items
        read += 1
    }
    return TurnRead(harness, session, RoomTurn.last(items), cut = !asked(items) && page.more, etag = etag)
}

/**
 * The Retries pressed, kept beyond one card (review #1238): for each failure — on its Mac, in its terminal and session,
 * at its time — whether `continue` is on its way, went, or may have gone. While one is on its way the same failure is
 * not pressed again, from this card or one opened again; a later failure is another, free. Each change gives the next ledger.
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

    /**
     * Pressed: on its way now; null while one on this failure is. One that ended may be pressed again: the service takes
     * the same failure once, and again only when nothing came of it (lead #4311).
     */
    fun begin(key: Key): RetryLedger? = if (states[key]?.state == State.Sending) null else RetryLedger(states + (key to Entry(State.Sending)))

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
            val seat = seats.firstOrNull { s ->
                if (key.failure.node == null) !s.isRemote && s.terminal == key.failure.terminal
                else s.isRemote && s.terminal == key.failure.terminal && (s.nodeId ?: s.remoteNode) == key.failure.node
            } ?: return@filterNot false
            val failed = seat.failed ?: return@filterNot true
            val pressed = key.failure.at
            // The same failure, or one from before it: not over.
            !(failed.at != null && failed.at <= pressed)
        }
        return if (left.size == states.size) this else RetryLedger(left)
    }
}
