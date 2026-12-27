package com.agentswitch.kit.api

import com.agentswitch.kit.support.KitJson
import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

// Chat Room's routes a paired phone may use (docs/chatroom-v0.md §10; the daemon's remote allowlist): the rooms on the
// Mac asked, and the user in them — making a room, seating sessions that run there, speaking, the pinned notes, the task list, the shared folder. The
// lists are sent with the version the page has (`If-None-Match`): an unchanged one is a 304, nothing new. A Mac from
// before Chat Room answers 403 or 404 for `/rooms`: read as "not there" ([RoomsUnsupported]).

/** The Mac asked has no Chat Room (an older AgentSwitch). */
class RoomsUnsupported : Exception("这台 Mac 上的 AgentSwitch 还没有 Chat Room")

@Serializable private class CreateRoomBody(val name: String, val topic: String? = null, val terminals: List<String>? = null)
@Serializable private class SetSeatBody(val canAdd: Boolean)
@Serializable private class SayBody(val text: String, val replyTo: Int? = null, val files: List<String>? = null, val expects: String? = null, val task: Int? = null, val topic: Int? = null, val alsoRoom: Boolean? = null)
@Serializable private class MuteBody(val muted: Boolean)
@Serializable private class SeatNameBody(val name: String)
@Serializable private class ReadBody(val seq: Int)
@Serializable private class NotesBody(val text: String)
@Serializable private class SeatReply(val seat: RoomSeat)
@Serializable private class RewindSeenBody(val rewindSeen: Boolean)
@Serializable private class ForceBody(val force: Boolean)
@Serializable private class RewindFilesReply(val files: List<RewindFile> = emptyList(), val rewound: Long? = null)
@Serializable private class RestoredReply(val restored: List<String> = emptyList())
@Serializable private class RecallReply(val rewound: List<Row> = emptyList()) {
    @Serializable class Row(val handle: String, val ok: Boolean? = null, val error: String? = null)

    val said: RoomRecalled get() = RoomRecalled(rewound.filter { it.ok == true }.map { it.handle }, rewound.filter { it.ok != true }.map { RoomRecallMiss(it.handle, it.error ?: "没退回") })
}

/** A member a recall could not take back, and why. */
data class RoomRecallMiss(val handle: String, val why: String)
@Serializable private class SummaryReply(val room: RoomSummary)
@Serializable private class ReadReply(val readSeq: Int = 0)
@Serializable private class NotesReply(val notes: RoomNotes? = null)
@Serializable internal class NewTaskBody(val title: String? = null, val detail: String? = null, val owner: String? = null, val after: List<Int>? = null, val topic: Int? = null)
@Serializable private class TaskReply(val task: RoomTask)
@Serializable private class Done(val ok: Boolean? = null)
@Serializable private class PokeBody(val handle: String? = null)
@Serializable private class PokeReply(val results: List<RoomPoke> = emptyList())

/** How a 戳一下 went for one member: `given` — the user's message waiting for it was given to it now; else `why` not. */
@Serializable
data class RoomPoke(val handle: String, val given: Boolean = false, val why: String? = null)

/**
 * What the Mac says of a message just taken: the message, and who it still has to reach. `repeated`: it was sent again
 * with its number and is the one already said (6cbd4bdc), nobody woken again.
 */
@Serializable
data class RoomSaid(val message: RoomMessage, private val receipts: Map<String, String> = emptyMap(), val repeated: Boolean = false) {
    val reach: Map<String, RoomReceipt> get() = receipts.entries.mapNotNull { (h, r) -> RoomReceipt.of(r)?.let { h to it } }.toMap()
}

/** The rooms, the one talked in last first; null: unchanged since `etag`. */
suspend fun AgentSwitchAPI.rooms(etag: String?): Pair<RoomList, String?>? =
    try {
        versioned(listOf("rooms"), emptyList(), etag, RoomList.serializer())
    } catch (e: APIError.Http) {
        if (e.status == 403 || e.status == 404) throw RoomsUnsupported() else throw e
    }

/** One room with its seats as they are now and its last messages; null: unchanged since `etag`. The room's own talk
 *  (`main=1`, user #568): a topic's replies are read in the topic, but for those sent to the room too. `after`: only the
 *  messages after it, the earliest [RoomReads.most] (RoomReads), the rest whole. */
suspend fun AgentSwitchAPI.room(id: String, etag: String?, after: Int? = null): Pair<RoomDetail, String?>? =
    // Each its own request (review #2776): the page takes answers by the order of its reads, and one joined to the same
    // read sent before (another read taken between) would bring that one's answer as its own.
    versioned(listOf("rooms", id), listOfNotNull(URLQueryItem("main", "1"), after?.let { URLQueryItem("after", it.toString()) }), etag, RoomDetail.serializer(), alone = true)

/** A new room with the sessions named seated in it; `problems` says which could not be. */
suspend fun AgentSwitchAPI.createRoom(name: String, topic: String, terminals: List<String>): RoomDetail =
    post(listOf("rooms"), CreateRoomBody(name, topic.ifEmpty { null }, terminals.ifEmpty { null }), CreateRoomBody.serializer(), RoomDetail.serializer())

/**
 * Builds the `PATCH /rooms/:id` payload so only explicitly provided fields are sent:
 * `quiet = null` omits the key (safe for unrelated edits & older Daemons), while `RoomQuiet.Default`
 * explicitly encodes `"quiet": null` to clear the per-channel override (#5424).
 */
internal fun updateRoomBody(
    name: String? = null,
    topic: String? = null,
    paused: Boolean? = null,
    pinned: Boolean? = null,
    quiet: RoomQuiet? = null,
): JsonObject = buildJsonObject {
    name?.let { put("name", it) }
    topic?.let { put("topic", it) }
    paused?.let { put("paused", it) }
    pinned?.let { put("pinned", it) }
    quiet?.let {
        when (val q = it.value) {
            null -> put("quiet", JsonNull)
            else -> put("quiet", q)
        }
    }
}

/** Only what is given is sent: the Mac takes no field it does not know, and leaves alone what is not named. */
/** `pinned`: to the top of the list (the newest pinned first), or back among the others; the service keeps it for every device. */
suspend fun AgentSwitchAPI.updateRoom(
    id: String,
    name: String? = null,
    topic: String? = null,
    paused: Boolean? = null,
    pinned: Boolean? = null,
    quiet: RoomQuiet? = null,
): RoomSummary =
    send("PATCH", listOf("rooms", id), updateRoomBody(name, topic, paused, pinned, quiet), JsonObject.serializer(), SummaryReply.serializer()).room

suspend fun AgentSwitchAPI.deleteRoom(id: String) {
    perform("DELETE", listOf("rooms", id), emptyList(), null, Done.serializer())
}

/**
 * Mutually-paired remote nodes and their running sessions (`GET /rooms/peers`; #6064).
 * Returns an empty list silently on older Macs (404 / 403).
 */
suspend fun AgentSwitchAPI.roomPeers(): List<RoomPeer> =
    try {
        get(listOf("rooms", "peers"), RoomPeersReply.serializer(), alone = true).peers
    } catch (e: APIError.Http) {
        if (e.status == 404 || e.status == 403) emptyList() else throw e
    }

internal fun addSeatBody(terminal: String, nodeId: String? = null, canAdd: Boolean? = null): JsonObject = buildJsonObject {
    put("terminal", terminal)
    val remote = nodeId?.takeIf { it.isNotBlank() }
    if (remote != null) {
        put("nodeId", remote)
    } else if (canAdd != null) {
        put("canAdd", canAdd)
    }
}

/** A session running on the Mac asked (or a mutually-paired remote peer via [nodeId]) takes a seat. */
suspend fun AgentSwitchAPI.seat(terminal: String, room: String, canAdd: Boolean? = null, nodeId: String? = null): RoomSeat =
    post(listOf("rooms", room, "seats"), addSeatBody(terminal, nodeId = nodeId, canAdd = canAdd), JsonObject.serializer(), SeatReply.serializer()).seat

/** Cross-node remote seat proxy: terminal info (`GET /rooms/:id/seats/:handle/terminal`, #6229). */
suspend fun AgentSwitchAPI.remoteSeatTerminal(room: String, handle: String): TerminalInfo =
    get(listOf("rooms", room, "seats", handle, "terminal"), TerminalEnvelope.serializer(), alone = true).terminal

/**
 * Cross-node remote seat proxy: session record page (`GET /rooms/:id/seats/:handle/record?limit=&before=`, #6229).
 * Sends `If-None-Match` when [etag] is given; returns null on 304 Not Modified.
 */
suspend fun AgentSwitchAPI.remoteSeatRecord(
    room: String,
    handle: String,
    limit: Int = RoomTurn.pageSize,
    before: Long? = null,
    etag: String? = null,
): Pair<SessionRecord, String?>? {
    val query = mutableListOf(URLQueryItem("limit", limit.toString()))
    if (before != null) query.add(URLQueryItem("before", before.toString()))
    return versioned(listOf("rooms", room, "seats", handle, "record"), query, etag, SessionRecord.serializer(), alone = true)
}

/** Cross-node remote seat proxy: model & effort offers (`GET /rooms/:id/seats/:handle/models`, #6229). */
suspend fun AgentSwitchAPI.remoteSeatModels(room: String, handle: String): RemoteSeatModels =
    get(listOf("rooms", room, "seats", handle, "models"), RemoteSeatModels.serializer(), alone = true)

/** Cross-node remote seat proxy: switch model (`POST /rooms/:id/seats/:handle/model`, #6229). */
suspend fun AgentSwitchAPI.setRemoteSeatModel(room: String, handle: String, model: String) {
    send("POST", listOf("rooms", room, "seats", handle, "model"), ModelBody(model), ModelBody.serializer(), OKReply.serializer(), timeout = remoteSeatWriteTimeout)
}

/** Cross-node remote seat proxy: switch thinking effort (`POST /rooms/:id/seats/:handle/effort`, #6229). */
suspend fun AgentSwitchAPI.setRemoteSeatEffort(room: String, handle: String, effort: String) {
    send("POST", listOf("rooms", room, "seats", handle, "effort"), EffortBody(effort), EffortBody.serializer(), OKReply.serializer(), timeout = remoteSeatWriteTimeout)
}

/** Host A waits up to 20 s for Peer B on proxied model/effort writes; give the phone request headroom above that. */
private val remoteSeatWriteTimeout = 25.seconds

/** `Can Add Sessions` for one seat. */
suspend fun AgentSwitchAPI.setSeat(handle: String, room: String, canAdd: Boolean): RoomSeat =
    send("PATCH", listOf("rooms", room, "seats", handle), SetSeatBody(canAdd), SetSeatBody.serializer(), SeatReply.serializer()).seat

suspend fun AgentSwitchAPI.unseat(handle: String, room: String) {
    perform("DELETE", listOf("rooms", room, "seats", handle), emptyList(), null, Done.serializer())
}

/**
 * The user speaks; who it is for is read from the `@names` in the text. `files`: what it comes with, by where each is
 * on the Mac (a picture from the phone is put into the shared folder first, [putRoomFile]). `cid`: the app's own number
 * for it (user #2488, 6cbd4bdc), in an `Idempotency-Key` header — sent again with it, it is the message already said,
 * not a second; a Mac of before lets the header by and keeps no number (the answer's message has no `cid`).
 */
suspend fun AgentSwitchAPI.say(text: String, room: String, replyTo: Int? = null, files: List<String> = emptyList(), task: Int? = null, expects: String? = null, topic: Int? = null, alsoRoom: Boolean = false, cid: String? = null): RoomSaid {
    val body = SayBody(text, replyTo, files.ifEmpty { null }, expects, task, topic, if (topic != null && alsoRoom) true else null)
    if (cid == null) return post(listOf("rooms", room, "messages"), body, SayBody.serializer(), RoomSaid.serializer())
    val data = KitJson.encodeToString(SayBody.serializer(), body).toByteArray(Charsets.UTF_8)
    val (answer, response) = exchange("POST", listOf("rooms", room, "messages"), emptyList(), data, headers = mapOf("Idempotency-Key" to cid))
    return AgentSwitchAPI.decode(answer, response, RoomSaid.serializer())
}

/**
 * A topic whole (user #568; `GET /rooms/:id/messages?topic=n`): the message it hangs from first, then its replies —
 * with the answers to that message said in the room, each where it falls (user #724: 回复和话题用同一个面板). A message
 * with no topic gives itself and its answers. What else an older Mac sends is left out. `around`: of a long one, the
 * part with this message of it (review #1695 on the iPhone's); not in what comes back when it is not of this topic.
 */
suspend fun AgentSwitchAPI.topicMessages(room: String, topic: Int, around: Int? = null): List<RoomMessage> =
    // Alone, as the room's own read (#2776): a page that asks after its reply was taken does not get the answer to a
    // read that went out before (the same topic open twice; review #3051, RoomTopicModel.tookHere).
    get(listOf("rooms", room, "messages"), RoomMessagePage.serializer(), listOf(URLQueryItem("topic", (around ?: topic).toString())), alone = true).messages
        .filter { it.seq == topic || it.topic == topic || it.replyTo == topic }

/** The topics the user follows in every room, unseen first (user #782); null from a service before them. */
suspend fun AgentSwitchAPI.followedTopics(): List<RoomFollowedTopic>? =
    try { get(listOf("rooms", "topics"), RoomFollowedTopics.serializer()).topics }
    catch (e: APIError.Http) { if (e.status == 404 || e.status == 403) null else throw e }

/**
 * A topic marked (`POST /rooms/:id/topics/:n`): `close` closes it with what it came to, "" opens it again; `follow`
 * follows it or not; `seen` is how far the user has read it. What is left out stays as it is.
 */
suspend fun AgentSwitchAPI.markTopic(room: String, topic: Int, close: String? = null, follow: Boolean? = null, seen: Int? = null) {
    val body = buildJsonObject {
        close?.let { if (it.isBlank()) put("closed", JsonNull) else put("closed", it.trim()) }
        follow?.let { put("follow", it) }
        seen?.let { put("seen", it) }
    }
    send("POST", listOf("rooms", room, "topics", topic.toString()), body, JsonObject.serializer(), JsonObject.serializer())
}

/**
 * Some of what was said (2026-11-24): one task's (`task`), those whose words contain `q` (the newest first, within
 * `task` when given), or the page above `before`. `byTask`: how many there are about each task after `since`.
 */
@Serializable
data class RoomMessagePage(val messages: List<RoomMessage> = emptyList(), @kotlinx.serialization.SerialName("byTask") private val rawByTask: Map<String, Int> = emptyMap()) {
    /** Task number → messages about it after `since`. */
    val byTask: Map<Int, Int> get() = rawByTask.entries.mapNotNull { (k, v) -> k.toIntOrNull()?.let { it to v } }.toMap()
}

suspend fun AgentSwitchAPI.roomMessages(room: String, task: Int? = null, q: String? = null, before: Int? = null, since: Int? = null, limit: Int? = null, main: Boolean = false): RoomMessagePage =
    get(listOf("rooms", room, "messages"), RoomMessagePage.serializer(), listOfNotNull(
        // The room's own talk page by page (user #568): a topic's replies left to the topic.
        if (main) URLQueryItem("main", "1") else null,
        task?.let { URLQueryItem("task", it.toString()) },
        q?.trim()?.ifEmpty { null }?.let { URLQueryItem("q", it) },
        before?.let { URLQueryItem("before", it.toString()) },
        since?.let { URLQueryItem("since", it.toString()) },
        limit?.let { URLQueryItem("limit", it.toString()) },
    ))

/** Everything in every room that waits on the user (等你处理), the newest first. */
suspend fun AgentSwitchAPI.roomAttention(): List<RoomAttentionItem> = get(listOf("rooms", "attention"), RoomAttention.serializer()).items

/** A member muted or unmuted (§6.2): it reads and works, but may not post. */
suspend fun AgentSwitchAPI.setSeatMuted(handle: String, room: String, muted: Boolean): RoomSeat =
    send("PATCH", listOf("rooms", room, "seats", handle), MuteBody(muted), MuteBody.serializer(), SeatReply.serializer()).seat

/** A member's name in this room changed (what `@` calls it); the old one still finds it. */
suspend fun AgentSwitchAPI.renameSeat(handle: String, room: String, name: String): RoomSeat =
    send("PATCH", listOf("rooms", room, "seats", handle), SeatNameBody(name), SeatNameBody.serializer(), SeatReply.serializer()).seat

/** The session behind an ended member brought back (§6.2): the same conversation, the seat as it was. */
suspend fun AgentSwitchAPI.resumeSeat(handle: String, room: String): RoomSeat =
    perform("POST", listOf("rooms", room, "seats", handle, "resume"), emptyList(), null, SeatReply.serializer()).seat

/** How a member's end went: `handingOver` — it writes its handover note first (two minutes at most), then ends. */
@Serializable
data class RoomSeatEnd(val ok: Boolean = false, val closed: Boolean = false, val handingOver: Boolean = false)

/**
 * A member out of the room and its terminal closed, its conversation kept (`close=end`); `delete`: its record deleted
 * too. One with unfinished tasks writes its handover note first, unless `now`.
 */
suspend fun AgentSwitchAPI.endSeat(handle: String, room: String, now: Boolean = false, delete: Boolean = false): RoomSeatEnd =
    perform("DELETE", listOf("rooms", room, "seats", handle), listOfNotNull(URLQueryItem("close", if (delete) "delete" else "end"), if (now) URLQueryItem("now", "1") else null), null, RoomSeatEnd.serializer())

/**
 * 戳一下: the user's message still waiting for a busy member (`sent`/`queued`) given to it now; `handle` null: every
 * member something waits for.
 */
suspend fun AgentSwitchAPI.pokeRoom(room: String, handle: String? = null): List<RoomPoke> =
    post(listOf("rooms", room, "poke"), PokeBody(handle), PokeBody.serializer(), PokeReply.serializer()).results

/**
 * What deleting a message did (user #278): `reached` — the members who had it already (they read it; that can not be
 * taken back); `withdrawn` — those it was still on its way to, who will not get it now; `told` — the line telling
 * `reached` to leave it aside, when asked for.
 */
@Serializable
data class RoomMessageDeleted(val ok: Boolean = false, val reached: List<String> = emptyList(), val withdrawn: List<String> = emptyList(), val told: Int? = null)

/** A message deleted (user #278): its words and files gone, its place kept; `tell`: those who had it are told to leave it aside. */
suspend fun AgentSwitchAPI.deleteRoomMessage(room: String, seq: Int, tell: Boolean = false): RoomMessageDeleted =
    perform("DELETE", listOf("rooms", room, "messages", seq.toString()), if (tell) listOf(URLQueryItem("tell", "1")) else emptyList(), null, RoomMessageDeleted.serializer())

/**
 * 撤回 (user #288; on the phone #888): deleted, and its sender and those who had it taken back to before it, where they
 * can be (Claude Code, Codex and pi in a new terminal, OpenCode in place).
 */
suspend fun AgentSwitchAPI.recallRoomMessage(room: String, seq: Int): RoomRecalled =
    perform("DELETE", listOf("rooms", room, "messages", seq.toString()), listOf(URLQueryItem("rewind", "1")), null, RecallReply.serializer(), timeout = recallWait).said

/**
 * Several recalled together (user #4561): the service deletes them all first, then takes each member back once, one
 * after another; asked for once, and never a message at a time from here.
 */
suspend fun AgentSwitchAPI.recallRoomMessages(room: String, seqs: List<Int>): RoomRecalled =
    perform("POST", listOf("rooms", room, "messages", "delete"), emptyList(),
        com.agentswitch.kit.support.KitJson.encodeToString(DeleteManyBody.serializer(), DeleteManyBody(seqs, rewind = true)).toByteArray(), RecallReply.serializer(), timeout = recallWait).said

/** Members go back one after another, each in tens of seconds: the answer is waited for, not asked for again. */
private val recallWait = kotlin.time.Duration.parse("10m")

/** The mark on a taken-back member's face is seen. */
suspend fun AgentSwitchAPI.rewindSeen(handle: String, room: String) {
    send("PATCH", listOf("rooms", room, "seats", handle), RewindSeenBody(true), RewindSeenBody.serializer(), SeatReply.serializer())
}

/**
 * 退代码 (user #290): what putting a member's own edits back to the moment it was taken back to would do.
 * [member]: whose files are meant ([RoomSeat.member]); a 409 when the name is another's by now (review #4816).
 */
suspend fun AgentSwitchAPI.rewindFiles(handle: String, room: String, member: String? = null): RewindPreview =
    perform("GET", listOf("rooms", room, "seats", handle, "rewind", "files"), listOfNotNull(member?.let { URLQueryItem("member", it) }), null, RewindFilesReply.serializer(),
        timeout = kotlin.time.Duration.parse("20s")).let { RewindPreview(it.files, member, it.rewound) }

/**
 * Puts them back; `force`: also those changed since by someone else. The ones put back. With the [RewindPreview]'s
 * [member] and [rewound], a 409 and nothing touched when the name is another's, or it was taken back again since (review
 * #4817). In the address: an older service passes over them there.
 */
suspend fun AgentSwitchAPI.putRewindFiles(handle: String, room: String, force: Boolean, member: String? = null, rewound: Long? = null): List<String> =
    perform("POST", listOf("rooms", room, "seats", handle, "rewind", "files"),
        listOfNotNull(member?.let { URLQueryItem("member", it) }, rewound?.let { URLQueryItem("rewound", it.toString()) }),
        com.agentswitch.kit.support.KitJson.encodeToString(ForceBody.serializer(), ForceBody(force)).toByteArray(), RestoredReply.serializer(),
        timeout = kotlin.time.Duration.parse("30s")).restored

/** The user has seen up to `seq`. */
suspend fun AgentSwitchAPI.markRoomRead(room: String, seq: Int): Int =
    post(listOf("rooms", room, "read"), ReadBody(seq), ReadBody.serializer(), ReadReply.serializer()).readSeq

/** The user has seen the sessions' rounds go by (`OK`): counted from here again; nothing was stopped (§7). */
suspend fun AgentSwitchAPI.roundsSeen(room: String) {
    perform("POST", listOf("rooms", room, "rounds", "ok"), emptyList(), null, Done.serializer())
}

/** The pinned notes written whole (§9); empty: none. */
suspend fun AgentSwitchAPI.setRoomNotes(room: String, text: String): RoomNotes? =
    send("PUT", listOf("rooms", room, "notes"), NotesBody(text), NotesBody.serializer(), NotesReply.serializer()).notes

/** The user adds a task (§9); `owner`: whose it is from the start, by handle — it stays to do until that seat takes it. */
suspend fun AgentSwitchAPI.addRoomTask(room: String, title: String, detail: String? = null, owner: String? = null, after: List<Int>? = null): RoomTask =
    post(listOf("rooms", room, "tasks"), NewTaskBody(title, detail?.ifEmpty { null }, owner, after?.ifEmpty { null }), NewTaskBody.serializer(), TaskReply.serializer()).task

/** A topic already there given a status (user #837), to do, and whose it is: no title — the service takes its first
 *  message's. One that has a status already is answered with it. */
suspend fun AgentSwitchAPI.addTopicStatus(room: String, topic: Int, owner: String? = null): RoomTask =
    post(listOf("rooms", room, "tasks"), RoomStatusBody.of(topic, owner), NewTaskBody.serializer(), TaskReply.serializer()).task

/** What is sent to give a topic a status (user #837): `{ "topic": n, "owner"?: handle }`. */
object RoomStatusBody {
    internal fun of(topic: Int, owner: String?): NewTaskBody = NewTaskBody(topic = topic, owner = owner)

    /** The JSON of it, as it goes. */
    fun json(topic: Int, owner: String?): String = KitJson.encodeToString(NewTaskBody.serializer(), of(topic, owner))
}

/**
 * The user changes a task. Only what is given is sent; `clearOwner` sends `owner: null` — nobody's any more (one being
 * done goes back to do).
 */
suspend fun AgentSwitchAPI.setRoomTask(
    room: String, n: Int, state: RoomTaskState? = null, owner: String? = null, clearOwner: Boolean = false,
    title: String? = null, detail: String? = null, note: String? = null,
): RoomTask {
    val body = buildJsonObject {
        state?.let { put("state", it.rawValue) }
        if (clearOwner) put("owner", JsonNull) else owner?.let { put("owner", it) }
        title?.let { put("title", it) }
        detail?.let { put("detail", it) }
        note?.let { put("note", it) }
    }
    return send("PATCH", listOf("rooms", room, "tasks", n.toString()), body, JsonObject.serializer(), TaskReply.serializer()).task
}

suspend fun AgentSwitchAPI.deleteRoomTask(room: String, n: Int) {
    perform("DELETE", listOf("rooms", room, "tasks", n.toString()), emptyList(), null, Done.serializer())
}

/** What is in the room's shared folder (§9), the newest first. `alone`: not a reading begun before (some just deleted). */
suspend fun AgentSwitchAPI.roomFiles(room: String, alone: Boolean = false): RoomFiles = get(listOf("rooms", room, "files"), RoomFiles.serializer(), alone = alone)

/** A file put into a room's shared folder: where it is on the Mac now, and under which name (another, when one was there). */
@Serializable
data class RoomPut(val path: String, val name: String = "", val size: Long = 0)

/**
 * A file of the room's shared folder as its bytes, by its path under the folder ([RoomFilePath.under]). The room's own
 * folder only, whatever the phone may see of the Mac's other files; over 25 MB the Mac answers 413 (`too-large`).
 */
suspend fun AgentSwitchAPI.roomFileContent(room: String, path: String): ByteArray =
    bytes(listOf("rooms", room, "files", "content"), listOf(URLQueryItem("path", path)))

/** A file from this phone (a picture picked here) put into the room's shared folder, as its bytes; sent once. */
suspend fun AgentSwitchAPI.putRoomFile(room: String, name: String, data: ByteArray): RoomPut =
    perform("PUT", listOf("rooms", room, "files", "content"), listOf(URLQueryItem("name", name)), data, RoomPut.serializer(),
        timeout = AgentSwitchAPI.uploadTimeout, contentType = "application/octet-stream")
