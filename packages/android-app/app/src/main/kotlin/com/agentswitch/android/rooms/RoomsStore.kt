package com.agentswitch.android.rooms

import android.graphics.Bitmap
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.MacPick
import com.agentswitch.kit.api.RoomAttachTokens
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomFilePath
import com.agentswitch.kit.api.RoomFiles
import com.agentswitch.kit.api.RoomAttentionItem
import com.agentswitch.kit.api.RoomFollowedTopic
import com.agentswitch.kit.api.RoomFollowedWords
import com.agentswitch.kit.api.followedTopics
import com.agentswitch.kit.api.RoomList
import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.RoomOutbox
import com.agentswitch.kit.api.RoomOutgoing
import com.agentswitch.kit.api.RoomReads
import com.agentswitch.kit.api.RoomSaid
import com.agentswitch.kit.api.RoomReceipt
import com.agentswitch.kit.api.RoomSummary
import com.agentswitch.kit.api.RoomsUnsupported
import com.agentswitch.kit.api.deleteRoom
import com.agentswitch.kit.api.markRoomRead
import com.agentswitch.kit.api.pokeRoom
import com.agentswitch.kit.api.RoomClear
import com.agentswitch.kit.api.clearedUpTo
import com.agentswitch.kit.api.RoomDeedKind
import com.agentswitch.kit.api.RoomPicks
import com.agentswitch.kit.api.putRoomFile
import com.agentswitch.kit.api.room
import com.agentswitch.kit.api.roomAttention
import com.agentswitch.kit.api.roomAvatars
import com.agentswitch.kit.api.roomMessages
import com.agentswitch.kit.api.anotherNow
import com.agentswitch.kit.api.rewindFiles
import com.agentswitch.kit.api.putRewindFiles
import com.agentswitch.kit.api.roomNumbers
import com.agentswitch.kit.api.roomFiles
import com.agentswitch.kit.api.rooms
import com.agentswitch.kit.api.say
import com.agentswitch.kit.api.updateRoom
import com.agentswitch.android.design.become
import kotlinx.coroutines.CancellationException

/**
 * The Rooms tab's data (docs/chatroom-v0.md §10): the rooms on the Mac shown. Read with the version the list has, so
 * an unchanged one costs nothing; often while the tab is on screen, now and then from the other tabs (the tab's
 * badge), seldom from a Mac that has no Chat Room. The iPhone's `RoomsStore`.
 */
@Stable
class RoomsStore(
    /** Where what the user sent goes on (the app's; the tests' own). */
    private val scope: kotlinx.coroutines.CoroutineScope? = null,
    /** The Mac's API as it is when a message goes; null: none (the sample screens). */
    private val api: () -> AgentSwitchAPI? = { null },
) {
    private var made: RoomOutbox? = null

    /** The Retries pressed on members' failed turns, kept beyond one card (SeatTurn), each with its Mac's name. */
    var retries by mutableStateOf(com.agentswitch.kit.api.RetryLedger())

    /**
     * What the user sent and the Mac has not said back yet (user #2488; batch2-send.md, batch2-ios.md): drawn at the end
     * of its room's or topic's page, Sending… or Not Sent, until the Mac has it.
     */
    val outbox: RoomOutbox
        get() = made ?: RoomOutbox(scope ?: kotlinx.coroutines.MainScope(), send = ::deliver, said = ::took, gone = { release(it.cid) }, clearedUpTo = ::clearedUpTo).also { made = it }

    /** A sent message's pictures and files, by its number, until the Mac has it; and where each is on the Mac once put. */
    private val outgoingFiles = HashMap<String, List<RoomAttachment>>()
    private val outgoingPut = HashMap<String, HashMap<Long, String>>()

    /** The pages open now, by the room each shows: told of a message of theirs the Mac took, which stands in its place. */
    private val listeners = ArrayList<Pair<String, (RoomMessage) -> Unit>>()

    /** A page shows [room]: [took] is told of each message the Mac takes from here; the returned function ends it. */
    fun listen(room: String, took: (RoomMessage) -> Unit): () -> Unit {
        val entry = room to took
        listeners += entry
        return { listeners.remove(entry) }
    }

    /** The user's words go (in the room, or in a topic): at the end of the page at once, to the Mac when it can be. */
    fun say(outgoing: RoomOutgoing, files: List<RoomAttachment> = emptyList(), put: Map<Long, String> = emptyMap()) {
        if (files.isNotEmpty()) outgoingFiles[outgoing.cid] = files
        if (put.isNotEmpty()) outgoingPut[outgoing.cid] = HashMap(put)
        outbox.submit(outgoing)
    }

    /** Not Sent (or Sending) taken off the phone: Delete on its menu. */
    fun forget(cid: String) {
        // What it came with is let go as it leaves the line (gone).
        outbox.remove(cid)
    }

    /** Off the line, said or not: what it came with is let go. */
    private fun release(cid: String) {
        outgoingFiles.remove(cid)
        outgoingPut.remove(cid)
    }

    /** The numbers whose pictures (or where they went on the Mac) are held here still: the tests'. */
    internal fun holding(): Set<String> = outgoingFiles.keys + outgoingPut.keys

    /** One message to the Mac: its pictures put into the room's shared folder first (each once), then the words. */
    private suspend fun deliver(o: RoomOutgoing): RoomSaid {
        val api = api() ?: throw APIError.Unreachable
        val era = RoomPictures.era(o.room)
        val files = outgoingFiles[o.cid].orEmpty()
        val put = outgoingPut.getOrPut(o.cid) { HashMap() }
        val paths = files.map { file ->
            // Taken off the line meanwhile (Delete, a read that holds it; review #2687): nothing more of it goes.
            if (!outbox.holds(o.cid)) throw RoomOutbox.Withdrawn()
            val path = file.macPath ?: put[file.id] ?: try {
                api.putRoomFile(o.room, file.name, file.data).path
            } catch (e: APIError.Http) {
                throw RoomOutbox.Refused(if (e.status == 413) "图片超过 25 MB，没有发送。" else "图片没有传到 Mac：${e.message?.ifEmpty { null } ?: e.status}")
            }
            put[file.id] = path
            // Shown from what is here already when the message comes back.
            file.thumbnail?.let { RoomPictures.keep(o.room, path, it, era) }
            path
        }
        if (!outbox.holds(o.cid)) throw RoomOutbox.Withdrawn()
        return api.say(o.text, o.room, o.replyTo, paths, topic = o.topic, alsoRoom = o.alsoRoom, cid = o.cid)
    }

    /** The Mac has it: its pages show the message itself, and what it came with is let go. */
    private fun took(o: RoomOutgoing, message: RoomMessage) {
        release(o.cid)
        for ((room, tell) in listeners.toList()) if (room == o.room) tell(message)
    }

    /** Clear Messages, and what is done to several messages at once, room by room. */
    val deeds = RoomDeeds({ scope ?: kotlinx.coroutines.MainScope() }) { room, c -> cleared(room, c.seq) }

    /** How far each room was cleared, as the Mac last said, by whichever read or device; never taken back by an older answer. */
    private val clearings = mutableStateMapOf<String, Int>()

    fun clearedUpTo(room: String): Int? = clearings[room]

    /** Told what the user should know of what went without their asking. */
    var notice: (String) -> Unit = {}

    /** Told of each clearing, for what is shown of a room outside this store (notifications, pictures). */
    var onCleared: (room: String, upTo: Int) -> Unit = { _, _ -> }

    /** [room]'s messages up to [upTo] were cleared (user #4555): what the lists and the line out hold of them goes, once. */
    fun cleared(room: String, upTo: Int?) {
        if (upTo == null || upTo <= (clearings[room] ?: -1)) return
        clearings[room] = upTo
        // From the disk first: the app may be gone before the Mac is read again.
        api()?.cache?.cleared(room, upTo)
        val had = list
        if (had != null) {
            val left = had.clearedUpTo(room, upTo)
            if (left != had) { list = left; etag = null; onList?.invoke(left) }
        } else {
            // A room opened before the list was read (the app started again): the widget still has the copy of the run
            // before (review #4632). It gets the list kept on the disk without what went; with none kept, nothing.
            onList?.invoke(api()?.cached(listOf("rooms"), RoomList.serializer())?.first?.clearedUpTo(room, upTo))
        }
        onCleared(room, upTo)
        followed = followed.filterNot(::gone)
        followedRead = false
        attention = attention?.let(::current)
        val lost = made?.cleared(room, upTo) ?: 0
        if (lost > 0) notice("消息已清空，$lost 条还没发出的话题回复也一起没了")
    }

    private fun gone(t: RoomFollowedTopic): Boolean = RoomClear.gone(t.n, clearings[t.room])
    /**
     * What still waits on the user after the clearings: a question went with its message; a member's screen or a stuck
     * topic waits still, opened at the room where its message or topic is gone.
     */
    private fun current(items: List<RoomAttentionItem>): List<RoomAttentionItem> = items.mapNotNull { i ->
        val upTo = clearings[i.room]
        if (i.kind == "question" && RoomClear.gone(i.seq, upTo)) null
        else i.copy(seq = i.seq?.takeUnless { RoomClear.gone(it, upTo) }, topic = i.topic?.takeUnless { RoomClear.gone(it, upTo) })
    }

    /** The list was read before a clearing known by now: its last words and counts are of what is gone. */
    private fun stale(list: RoomList): Boolean = list.rooms.any { (clearings[it.id] ?: -1) > (it.cleared?.seq ?: -1) }

    var list: RoomList? by mutableStateOf(null)
        private set

    /** The Mac shown is from before Chat Room. */
    var unsupported: Boolean by mutableStateOf(false)
        private set

    /** The last read failed (kept list shown); cleared by the next good one. */
    var error: String? by mutableStateOf(null)

    private var etag: String? = null

    /** The list shown is the one kept from an earlier run (ResponseCache), from then (ms); null once a read came. */
    var keptAt: Long? by mutableStateOf(null)
        private set

    /** Told of each list read from the Mac (null: none to show — another Mac, or one without Chat Room): the home
     *  screen's Channels widget keeps its copy by it (widget/ChannelsFeed.kt). The sample screens' lists are not told. */
    var onList: ((RoomList?) -> Unit)? = null

    /** Bumped by `reset` (another Mac): a read that started before it is dropped. */
    private var generation = 0

    /** The rooms, the dispatch desk (调度台) first whatever the Mac's order. */
    val rooms: List<RoomSummary> get() = list?.rooms?.sortedByDescending { it.desk } ?: emptyList()

    /** Messages not seen yet: the tab's badge. */
    val unread: Int get() = list?.unread ?: 0

    /** What waits on the user in every room (等你处理), as the Mac last said; null before it was asked. */
    var attention: List<RoomAttentionItem>? by mutableStateOf(null)
        private set
    var attentionError: String? by mutableStateOf(null)
        private set

    /** How many things wait on the user: the list's own count, or the page's when it was read since. */
    val attentionCount: Int get() = list?.attention ?: 0

    /** What of 等你处理 is new since it was last read (nothing on the first read): for a notification. */
    private val attentionTracker = com.agentswitch.kit.api.RoomAttentionTracker()
    private var attentionAt = 0L

    /** 等你处理 read again; what newly waits on the user is returned (none on the first read since the app started). */
    suspend fun refreshAttention(api: AgentSwitchAPI?): List<RoomAttentionItem> {
        if (api == null || past(api)) return emptyList()
        val asked = generation
        return try {
            val read = api.roomAttention()
            if (asked != generation) return emptyList()
            // Read before a clearing known by now: what is gone is neither listed nor told of.
            val items = current(read)
            attention = items
            attentionError = null
            attentionAt = System.currentTimeMillis()
            attentionTracker.fresh(items)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (asked == generation) attentionError = e.message ?: e.javaClass.simpleName
            emptyList()
        }
    }

    /** Read again at most this often for the notifications, unless the list's count says something changed. */
    private var attentionCountSeen = -1

    /** Whether 等你处理 is due to be read again for the notifications. */
    fun attentionDue(now: Long = System.currentTimeMillis()): Boolean =
        !unsupported && (attentionCountSeen != attentionCount || now - attentionAt >= attentionIntervalMs).also { attentionCountSeen = attentionCount }

    /**
     * [asked] is not the Mac connected any more: what was done on it a while ago (a pin, a room made) may only now ask for
     * the list, and would put its rooms in the place of the present one's (review #4412).
     */
    private fun past(asked: AgentSwitchAPI): Boolean = asked !== api()

    /** Pinned to the top of the list or not, and the list read again; why not. Nothing once another Mac was chosen. */
    suspend fun pin(api: AgentSwitchAPI, id: String, on: Boolean): String? {
        if (past(api)) return null
        try {
            api.updateRoom(id, pinned = on)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            return if (past(api)) null else e.message ?: e.javaClass.simpleName
        }
        refresh(api)
        return null
    }

    suspend fun refresh(api: AgentSwitchAPI?) {
        if (api == null || past(api)) return
        val asked = generation
        // The list as it was last time, while this read is on its way (ResponseCache).
        if (list == null) api.cached(listOf("rooms"), RoomList.serializer())?.let { kept ->
            for (room in kept.first.rooms) cleared(room.id, room.cleared?.seq)
            if (!stale(kept.first)) { list = kept.first; keptAt = kept.second }
        }
        try {
            val fresh = api.rooms(etag)
            if (asked != generation) return
            if (fresh != null) {
                if (stale(fresh.first)) return
                for (room in fresh.first.rooms) cleared(room.id, room.cleared?.seq)
            }
            keptAt = null
            if (fresh != null) { list = fresh.first; etag = fresh.second; onList?.invoke(fresh.first) }
            unsupported = false
            error = null
            // The topics the user follows, with the list (user #782), read again when the list has changed (a reply, a
            // topic followed or read changes it); none from a service before them, the last when the read fails.
            if (fresh != null || !followedRead) refreshFollowed(api)
        } catch (e: CancellationException) {
            throw e
        } catch (e: RoomsUnsupported) {
            if (asked != generation) return
            unsupported = true
            list = RoomList(emptyList())
            etag = null
            error = null
            onList?.invoke(null)
        } catch (e: Exception) {
            if (asked == generation) error = e.message ?: e.javaClass.simpleName
        }
    }

    /** The topics the user follows in every room (`GET /rooms/topics`, user #782): the list's Topics, read with it. */
    var followed: List<RoomFollowedTopic> by mutableStateOf(emptyList())
        private set
    private var followedRead = false

    /** What `GET /live` said for the user, told once each (user #782): its rooms' last messages seen. */
    val said = com.agentswitch.kit.api.RoomLiveMessages()

    /** The service has no `GET /live`: not asked again until the Mac changes. */
    var liveUnsupported = false

    private val open = ArrayList<String>()

    /** The room on screen (its page, or one of its topics'): its messages are not told. */
    val watching: String? get() = synchronized(open) { open.lastOrNull() }

    fun enter(room: String) { synchronized(open) { open += room } }

    fun leave(room: String) { synchronized(open) { open.remove(room) } }

    /** The service lists the followed topics (`GET /rooms/topics`): the list has its Topics entry. */
    var followedKnown: Boolean by mutableStateOf(false)
        private set

    /** The followed topics read again (the Topics page reads them while it is on screen). */
    suspend fun refreshFollowed(api: AgentSwitchAPI?) {
        if (api == null || past(api)) return
        val asked = generation
        val topics = try { api.followedTopics() } catch (e: CancellationException) { throw e } catch (e: Exception) { return }
        if (asked != generation) return
        followed = topics.orEmpty().filterNot(::gone)
        followedKnown = topics != null
        followedRead = true
        // The name the user goes by, before any room of this Mac is opened (user #2355).
        RoomFollowedWords.you(followed)?.let(RoomWords::knowYou)
    }

    /** A topic read or followed on its page: the next read of the list reads the followed topics again. */
    fun followedStale() { followedRead = false }

    /** The sample screens' rooms (no Mac): what a room's page opens with, by the room's id. */
    var demoDetails: Map<String, RoomDetail> = emptyMap()
        private set
    var demoFiles: Map<String, RoomFiles> = emptyMap()
        private set

    /** The sample rooms' topics whole (user #568), by the room's id and the number of the message each hangs from. */
    var demoTopics: Map<String, Map<Int, List<RoomMessage>>> = emptyMap()
        private set

    /** The sample rooms' files as their bytes, by where each would be on the Mac: what a room's page shows and opens. */
    var demoBytes: Map<String, ByteArray> = emptyMap()
        private set

    /** The avatar library (`GET /rooms/avatars`), read once when a picker first opens; the sample screens' own. */
    var avatars: com.agentswitch.kit.api.RoomAvatarLibrary? by mutableStateOf(null)
        private set

    /** The replies being written on the Topics page, each Mac's its own: kept over a switch ([reset]). */
    val replyDrafts = TopicReplyDrafts()

    suspend fun loadAvatars(api: AgentSwitchAPI?): String? {
        if (avatars != null) return null
        if (api == null) return "未连接 Mac。"
        val asked = generation
        return try {
            val library = api.roomAvatars()
            // Another Mac's by now: its own is read when a picker opens.
            if (asked == generation) avatars = library
            null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            e.message ?: e.javaClass.simpleName
        }
    }

    fun setDemo(list: RoomList, details: Map<String, RoomDetail>, files: Map<String, RoomFiles>, bytes: Map<String, ByteArray> = emptyMap(), attention: List<RoomAttentionItem> = emptyList(), avatars: com.agentswitch.kit.api.RoomAvatarLibrary? = null, topics: Map<String, Map<Int, List<RoomMessage>>> = emptyMap(), followed: List<RoomFollowedTopic> = emptyList()) {
        this.list = list
        this.followed = followed
        followedKnown = true
        demoTopics = topics
        this.avatars = avatars
        this.attention = attention
        demoDetails = details
        demoFiles = files
        demoBytes = bytes
    }

    fun reset() {
        generation += 1
        deeds.reset()
        clearings.clear()
        // Another Mac: nothing sent to the last one goes to it (batch2-ios.md §6).
        made?.reset()
        outgoingFiles.clear()
        outgoingPut.clear()
        if (list != null) onList?.invoke(null)
        list = null
        keptAt = null
        attention = null
        followed = emptyList()
        followedRead = false
        followedKnown = false
        said.reset()
        // The name the user goes by is the Mac's (user #2355): known again from this one's topics or rooms.
        RoomWords.forgetYou()
        liveUnsupported = false
        avatars = null
        attentionTracker.reset()
        etag = null
        unsupported = false
        error = null
    }

    companion object {
        const val pollIntervalMs = 3_000L
        const val backgroundIntervalMs = 20_000L
        const val unsupportedIntervalMs = 60_000L
        const val attentionIntervalMs = 15_000L
    }
}

/**
 * A picture or file picked on this phone, waiting above the box to go with the next message: its bytes as they will be
 * put into the room's shared folder (a picture made ready as the app's other pictures are, ImagePrep), and a small copy
 * to show. Or a file or folder of the Mac's (`+` › Files on Mac, user #924): [macPath], what the message comes with as
 * it is, as the Mac's room attaches one.
 */
class RoomAttachment(val id: Long, val name: String, val data: ByteArray, val thumbnail: Bitmap?, val macPath: String? = null, val isFolder: Boolean = false)

/**
 * What is being written in a box and the pictures and files waiting to go with it: the room's writer's, a topic's (user
 * #3113: a topic's box takes pictures as the room's does). Each file stands in the box as its `[Image #1]` / `[File …]`
 * token (RoomAttachTokens); a token deleted from the box takes its file off. `said`: what the user is to be told (more
 * than a message takes).
 */
@Stable
class RoomDraft(private val said: (String) -> Unit) {
    /**
     * What the box's field holds: what is written, the caret, what the keyboard is composing (lead #3144: only a field
     * over a state takes the keyboard's pictures). Typed into by the user; what the app writes (tokens, an `@` picked,
     * the box emptied) changes only what differs, so nothing typed meanwhile is lost. The page says when the user
     * changed it ([typedInto]).
     */
    val input = TextFieldState()
    var text: String
        get() = input.text.toString()
        set(value) { if (value != text) { input.become(value); tokensChanged() } }

    /** The user changed the field: a token deleted takes its file off. */
    fun typedInto() = tokensChanged()

    /** The pictures and files picked for the next message, in the order they were picked. */
    var attachments: List<RoomAttachment> by mutableStateOf(emptyList())
        private set

    private val tokens = RoomAttachTokens()
    private var next = 0L

    /**
     * Batches of pictures and files being read now: from when the picker, the camera, the clipboard or the keyboard gave
     * them until they are among [attachments]. While any is, nothing goes: the words would go without them, and they
     * would be left for the next message (review #3135). One batch done while another is still read does not let it
     * (#3136); the room's box and a topic's count their own.
     */
    var reading: Int by mutableIntStateOf(0)
        private set
    val preparing: Boolean get() = reading > 0

    /** `read` as one batch being read: counted from now until it ends, however it ends. */
    suspend fun <T> whileReading(read: suspend () -> T): T {
        reading += 1
        try {
            return read()
        } finally {
            reading -= 1
        }
    }

    val canSend: Boolean get() = reading == 0 && (input.text.isNotBlank() || attachments.isNotEmpty())

    /** How many more the next message can take. */
    val room: Int get() = RoomFilePath.maxPerMessage - attachments.size

    /** Picked pictures join the ones waiting; what is over the most a message takes is left out and said. */
    fun attach(picked: List<Pair<String, ByteArray>>, thumbnail: (ByteArray) -> Bitmap?) {
        val taken = picked.take(room.coerceAtLeast(0))
        val made = taken.map { (name, data) -> RoomAttachment(next++, name, data, thumbnail(data)) }
        attachments = attachments + made
        // Each stands in the box as its token, at the end of what is written.
        text = RoomAttachTokens.appended(made.map { tokens.add(it.id.toString(), it.name) }, text)
        if (taken.size < picked.size) said("一条消息最多带 ${RoomFilePath.maxPerMessage} 个文件，多出的没有添加。")
    }

    /** Files and folders of the Mac's join the ones waiting, by their paths (one already there is not added twice). */
    fun attachMac(picks: List<MacPick>) {
        val new = picks.filter { p -> attachments.none { it.macPath == p.path } }
        val taken = new.take(room.coerceAtLeast(0))
        val made = taken.map { RoomAttachment(next++, it.name, ByteArray(0), null, it.path, it.isFolder) }
        attachments = attachments + made
        text = RoomAttachTokens.appended(made.map { tokens.add(it.id.toString(), it.name) }, text)
        if (taken.size < new.size) said("一条消息最多带 ${RoomFilePath.maxPerMessage} 个文件，多出的没有添加。")
    }

    fun detach(id: Long) {
        attachments = attachments.filter { it.id != id }
        tokens.forget(id.toString())?.let { text = RoomAttachTokens.removing(it, text) }
    }

    /** A token deleted from the box takes its file off. */
    private fun tokensChanged() {
        val typed = text
        if (typed.isEmpty() && attachments.isEmpty()) { tokens.clear(); return }
        val gone = tokens.gone(typed).toSet()
        if (gone.isNotEmpty()) attachments = attachments.filter { it.id.toString() !in gone }
    }

    /**
     * What goes, the box emptied: the words and the files. The Mac takes no message without words: files alone go with
     * a word saying what they are. Null: nothing to send.
     */
    fun take(): Pair<String, List<RoomAttachment>>? {
        // What the field holds now: a token deleted just before Send takes its file off first.
        tokensChanged()
        if (!canSend) return null
        val going = attachments
        val pictures = going.all { it.thumbnail != null }
        val words = text.trim().ifEmpty {
            if (pictures) { if (going.size == 1) "（图片）" else "（${going.size} 张图片）" } else if (going.size == 1) "（文件）" else "（${going.size} 个文件）"
        }
        input.become("")
        attachments = emptyList()
        tokens.clear()
        return words to going
    }
}

/** A page whose box takes pictures and files (RoomPlusButton, rememberRoomPaste, RoomAttachmentStrip): the room's, a topic's. */
interface RoomWriting {
    /** The room whose shared folder the files go into. */
    val roomId: String
    val writing: RoomDraft
    var error: String?
}

/** One room's page: the room as the Mac last gave it, what is being written, and what the user does in it. */
@Stable
class RoomPageModel(
    val id: String, detail: RoomDetail? = null, files: RoomFiles? = null, val demoBytes: Map<String, ByteArray> = emptyMap(),
    /** What the user sent here and the Mac has not said back yet (RoomsStore.outbox): a read that holds one says it. */
    val outbox: RoomOutbox? = null,
    /** The app's count of Mac changes as the room was opened: its members' terminals are of that Mac (review #4310). */
    val opened: Int = 0,
    /** That count now. */
    private val session: () -> Int = { opened },
    /** How far the room is known to be cleared by what else is read of it (the list), and told of what its page reads. */
    private val clearedElsewhere: () -> Int? = { null },
    private val tellCleared: (Int) -> Unit = {},
) : RoomWriting {
    /**
     * Another Mac was chosen since the room was opened: what is asked of it here would go to a room there, one of the
     * same name perhaps (review #4394). Asked where the Mac to send to has just been taken, before anything is sent.
     */
    internal fun elsewhere(): Boolean = (session() != opened).also { if (it) error = "已经换到别的 Mac，没有发出" }

    /** As [elsewhere], for a read: another Mac's room of the same number is not this one, nor marked read by it. */
    internal val past: Boolean get() = session() != opened

    private var read: RoomDetail? by mutableStateOf(detail)
    var detail: RoomDetail?
        get() = read
        // The user's name is the same in every room: whichever is read says it (user #591).
        private set(value) { read = value; RoomWords.knowYou(value) }

    init { RoomWords.knowYou(detail) }

    /**
     * Counts the times a name in the room went to another member, or a member to another name (lead #4778, #4780). What
     * is drawn has names in it (rows, a menu, a card, a box that asks): what was pressed there does nothing once this
     * has changed ([pressed]), or it would be done to whoever has the name now.
     */
    var round: Int by mutableIntStateOf(0)
        private set

    /** What a press on something drawn in [drawn] ([round] as it was drawn) does; nothing when that is over. */
    fun pressed(drawn: Int, act: () -> Unit) { if (drawn == round) act() }

    /**
     * As [pressed], for [work] that waits its turn after the press (lead #4796): looked at as it starts, before anything
     * is asked of the Mac, and again as it ends: null when that is over, and the page is left as it is.
     */
    suspend fun <T : Any> inTurn(drawn: Int, work: suspend () -> T?): T? =
        if (drawn != round) null else work().takeIf { drawn == round }

    /**
     * [run] for something named in what was drawn in [drawn]; false too when that is over ([inTurn]). Drawn from what was
     * kept from the last time, the Mac is asked first whose the name is; no answer, and nothing is done (review #4851).
     */
    suspend fun run(api: AgentSwitchAPI?, drawn: Int, work: suspend (AgentSwitchAPI) -> Unit): Boolean {
        if (drawn != round || api == null || elsewhere()) return false
        if (!heard) {
            refresh(api)
            if (past) return false
            if (drawn != round) { tell("群里有成员换了人或改了名，请重新打开"); return false }
            if (!heard) return false
        }
        return inTurn(drawn) { run(api, work) } == true
    }

    /** The room was deleted (here or elsewhere): the page closes. */
    var gone: Boolean by mutableStateOf(false)
        private set
    override var error: String? by mutableStateOf(null)
    override val roomId: String get() = id

    /** What is written in the room's box, and the pictures and files waiting to go with it. */
    override val writing = RoomDraft { error = it }
    var draft: String
        get() = writing.text
        set(value) { writing.text = value }

    /**
     * Each topic's box, kept here while the room is open: a topic left and opened again has what was written and picked
     * in it, as the room's own box does (lead #3171; the topic's page made a new one each time). What it says goes to
     * the topic's page open now.
     */
    class TopicBox {
        var said: (String) -> Unit = {}
        val writing = RoomDraft { said(it) }

        /** 同时发送到群, as it was left. */
        var alsoRoom: Boolean by mutableStateOf(false)
    }
    private val topicBoxes = HashMap<Int, TopicBox>()

    /** Topic `n`'s box (made the first time), what it says going to `said`. */
    fun topicBox(n: Int, said: (String) -> Unit): TopicBox = topicBoxes.getOrPut(n) { TopicBox() }.also { it.said = said }

    /**
     * The page that took topic `n`'s box with `said` is gone: the box says nothing more to it, nor holds it, its model
     * and the messages it has (review #3256). A page opened on the topic since keeps the box.
     */
    fun letGoOf(n: Int, said: (String) -> Unit) {
        topicBoxes[n]?.let { if (it.said === said) it.said = {} }
    }

    private var replyingTo: Int? by mutableStateOf(null)

    /** The message being answered. */
    var replyTo: Int?
        get() = replyingTo
        set(value) {
            replyingTo = value
        }

    /** Every message the page has had, by number: the room's last ones as it is read again, and the pages above. */
    private var kept: java.util.TreeMap<Int, RoomMessage> = java.util.TreeMap()

    /** What `# 全部` shows: all the page has, oldest first. */
    var allMessages: List<RoomMessage> by mutableStateOf(emptyList())
        private set

    // Before the messages a sample room opens with are kept: that reads both.
    /** One member's messages alone, shown in place of the room's talk (user #4742); null: the room's. */
    var only: RoomOnly? by mutableStateOf(null)
        private set

    /**
     * The messages chosen after `Select` (user #4561), by number, in the order they were chosen; null: none are being
     * chosen. Not all of them are on the phone: 全选 and 选到这里 take numbers alone (user #4742).
     */
    var picks: Set<Int>? by mutableStateOf(null)
        private set

    /** Those read to be deleted, whichever read said so; the page may have let go of the message since. */
    private val deleted = HashSet<Int>()

    /** The room was read of the Mac since the page opened: not only what was kept from the last time (lead #4804). */
    var heard: Boolean by mutableStateOf(false)
        private set

    /** Its messages up to this were cleared (Clear Messages, user #4555), as far as the page knows; null: never. */
    var clearedUpTo: Int? by mutableStateOf(null)
        private set

    init { detail?.messages?.let { keep(it) } }

    /** The room's first message is among them: the room's beginning is shown above it. */
    val atBeginning: Boolean get() = allMessages.firstOrNull()?.seq?.let { it <= (clearedUpTo ?: 0) + 1 } ?: true

    var loadingOlder: Boolean by mutableStateOf(false)
        private set

    /** A message to bring into sight (a quote, a search hit, 等你处理): its number; and the one shown lit a moment. */
    var jumpTo: Int? by mutableStateOf(null)
    var lit: Int? by mutableStateOf(null)

    /** The messages the timeline shows: all the page has, oldest first (user #837: no task's alone any more). */
    val shown: List<RoomMessage> get() = allMessages

    /** A message by its number, wherever the page has it. */
    fun message(seq: Int): RoomMessage? = kept[seq] ?: only?.message(seq)

    private fun keep(messages: List<RoomMessage>) {
        if (messages.isEmpty()) return
        heardOf(messages)
        val next = java.util.TreeMap(kept)
        // The room's own talk (user #568): a topic's replies are read in the topic, but for those sent to the room too.
        for (m in messages) if ((m.topic == null || m.alsoRoom) && !RoomClear.gone(m.seq, clearedUpTo)) next[m.seq] = m
        kept = next
        allMessages = next.values.toList()
    }

    /** The page above the oldest the page has. */
    suspend fun loadOlder(api: AgentSwitchAPI?): Boolean {
        val first = allMessages.firstOrNull()?.seq ?: return false
        if (api == null || past || atBeginning || loadingOlder) return false
        loadingOlder = true
        val asked = timeline
        return try {
            val page = api.roomMessages(id, before = first, limit = 200, main = true).messages
            if (past) return false
            // The page started over meanwhile (review #2759): what was above its old first is not above its first now.
            if (asked != timeline) return false
            keep(page)
            page.isNotEmpty()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (asked == timeline && !past) error = e.message ?: e.javaClass.simpleName
            false
        } finally {
            loadingOlder = false
        }
    }

    /** A `#n` followed from a page over the room's to a message not of that page: the room's page takes it. */
    var following: Int? by mutableStateOf(null)

    /** Where a followed message is, or what is said instead. */
    sealed class Went {
        /** In the room's talk: it is brought into sight. */
        data object Here : Went()
        /** In topic `n`, to be opened at it. */
        data class Topic(val n: Int) : Went()
        data class Said(val words: String) : Went()
        /** Another was asked for meanwhile: nothing is done or said (review #1696 on the iPhone's). */
        data object Late : Went()
    }

    private var jumps = 0

    /**
     * A message asked for by its number (a `#n` in what is said, a quote tapped, a search hit, 等你处理): found where it
     * is — here, or asked of the Mac — and, in the room's talk, brought into sight, the pages above read until it is
     * there. Only the last one asked for goes on. `demo`: a sample room's topics, with no Mac.
     */
    suspend fun go(api: AgentSwitchAPI?, seq: Int, demo: List<RoomMessage> = emptyList()): Went {
        jumps += 1
        val jump = jumps
        val failed = Went.Said("没能读到 #$seq，稍后再试")
        val cleared = Went.Said("#$seq 已随消息清空")
        if (RoomClear.gone(seq, clearedUpTo)) return cleared
        val found = kept[seq] ?: if (api == null) demo.firstOrNull { it.seq == seq } else try {
            api.roomMessages(id, before = seq + 1, limit = 1).messages.firstOrNull { it.seq == seq }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            return if (jump == jumps) failed else Went.Late
        }
        if (jump != jumps || past) return Went.Late
        found?.let { heardOf(listOf(it)) }
        cleared(clearedElsewhere())
        if (RoomClear.gone(seq, clearedUpTo)) return cleared
        if (found == null) return Went.Said("没有 #$seq 这条消息")
        if (found.deleted) return Went.Said("#$seq 已删除")
        found.topic?.let { if (!found.alsoRoom) return Went.Topic(it) }
        var pages = 0
        while (seq !in kept) {
            val top = allMessages.firstOrNull()?.seq
            if (api == null || top == null || top <= seq) return Went.Said("群里没有 #$seq")
            if (pages == revealPages) return Went.Said("#$seq 太早了：往前读了 ${revealPages * 200} 条还没到，可以搜它的字")
            pages += 1
            val asked = timeline
            val page = try {
                api.roomMessages(id, before = top, limit = 200, main = true).messages
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                return if (jump == jumps) failed else Went.Late
            }
            if (jump != jumps || past) return Went.Late
            cleared(clearedElsewhere())
            if (RoomClear.gone(seq, clearedUpTo)) return cleared
            // The page started over meanwhile (review #2759): read on from where it is now.
            if (asked != timeline) continue
            keep(page)
            if (allMessages.firstOrNull()?.seq == top) return Went.Said("群里没有 #$seq")
        }
        jumpTo = seq
        return Went.Here
    }

    /** What the user had seen when the page opened: later messages that name the user are marked until it closes. */
    var seenAtOpen: Int? by mutableStateOf(detail?.room?.readSeq)
        private set

    /** What is in the room's shared folder (§9), as the Mac last listed it: read when its sheet opens. */
    var files: RoomFiles? by mutableStateOf(files)
        private set
    var filesError: String? by mutableStateOf(null)
        private set

    /** The pictures picked for the next message, in the order they were picked. */
    val attachments: List<RoomAttachment> get() = writing.attachments

    /** A message's pictures the Mac would not give (refused, too large, gone): drawn as files, and not asked for again. */
    val noPicture = mutableStateMapOf<String, Boolean>()

    /** Counts the pictures that came after their message was drawn: the timeline keeps its end in sight as they do. */
    var picturesShown: Int by mutableIntStateOf(0)

    /** How the room is read again and again: only what is new, now and then whole (RoomReads). */
    private val reads = RoomReads()
    private var marking = false

    /**
     * Whether its page is seen now — in front and not locked (RoomPage: its lifecycle, platform/AppLock.kt
     * `UnderTheLock`). Only then is what is in the room marked read: an action's answer that comes under the lock reads
     * the room again but marks nothing; the page's own read once it is seen again does (review #3028).
     */
    var seen: () -> Boolean = { true }

    /** Told of the seats as the Mac answered a read, and when it was asked (`System.nanoTime`): not of a kept copy. */
    var seatsRead: (List<com.agentswitch.kit.api.RoomSeat>, Long) -> Unit = { _, _ -> }

    /** The room's shared folder, by where it is on the Mac; empty while it is not known. */
    val folder: String get() = detail?.folder?.ifEmpty { null } ?: files?.folder ?: ""

    val canSend: Boolean get() = writing.canSend

    /** A file of the shared folder as the Mac last listed it (its size), by where it is on the Mac. */
    fun listed(path: String): com.agentswitch.kit.api.RoomFile? {
        val files = files ?: return null
        val under = RoomFilePath.under(files.folder, path) ?: return null
        return files.files.firstOrNull { it.path == under }
    }

    /** The page is back on screen (or reads from another address): its next read is whole (RoomReads). */
    fun readWhole() = reads.again()

    /** Counts the times the page let go of the messages it had and started again: a page above read before is not its. */
    private var timeline = 0

    private fun startOver() {
        timeline += 1
        kept = java.util.TreeMap()
        allMessages = emptyList()
    }

    suspend fun refresh(api: AgentSwitchAPI?) { read(api) }

    /** [refresh]; whether this very read was answered, and taken. */
    private suspend fun read(api: AgentSwitchAPI?): Boolean {
        if (api == null || gone || past) return false
        cleared(clearedElsewhere())
        // The room as it was last time, while this read is on its way (ResponseCache).
        if (detail == null) api.cached(listOf("rooms", id), RoomDetail.serializer())?.let {
            cleared(it.first.room.cleared?.seq)
            detail = it.first.current()
            keep(it.first.messages)
            reads.known(it.first.messages)
        }
        // Only what is new, now and then whole (batch2-item5.md); exactly as many new as come at most: whole at once.
        var answered = false
        for (turn in 0..2) {
            val ask = reads.next()
            val askedAt = System.nanoTime()
            val fresh = try {
                api.room(id, ask.etag, ask.after)
            } catch (e: CancellationException) {
                throw e
            } catch (e: APIError.Http) {
                if (past) return false
                // A later read's answer taken already (review #2755, #2760): this one's failure is not the page's.
                if (!reads.failed(ask)) return false
                if (e.status == 404) gone = true else error = e.message
                return false
            } catch (e: Exception) {
                if (past || !reads.failed(ask)) return false
                error = e.message ?: e.javaClass.simpleName
                return false
            }
            // Another Mac was chosen while it was asked: what is said of clearings and sent messages by now is that one's
            // (review #4613). And a clearing the list told of meanwhile stands over this answer.
            if (past) return false
            cleared(clearedElsewhere())
            when (val take = reads.took(ask, fresh, detail)) {
                // Late: nothing, not even the error cleared nor the room marked read.
                RoomReads.Take.Late -> return false
                RoomReads.Take.Same -> Unit
                is RoomReads.Take.Again -> {
                    // Not late: what came holds the user's own too, Sending… until said.
                    outbox?.seen(id, take.messages)
                    heardOf(take.messages)
                    // How far it was cleared and whose the names are, before the whole read, which may fail (review
                    // #4808, #4829).
                    clearedBy(take.detail)
                    val room = take.detail.current()
                    if (renamed(room)) anew(room, emptyList()) else startOver()
                    continue
                }
                is RoomReads.Take.Room -> {
                    val upTo = take.detail.room.cleared?.seq
                    // Read before a clearing the page has heard of since: what is gone is not shown again. But whose the
                    // names are is as good as ever (lead #4809).
                    if ((clearedUpTo ?: -1) > (upTo ?: -1)) {
                        val room = take.detail.current()
                        if (renamed(room)) anew(room, emptyList())
                        reads.again(); reads.forget()
                        return false
                    }
                    clearedBy(take.detail)
                    val room = take.detail.current()
                    if (seenAtOpen == null) seenAtOpen = room.room.readSeq
                    if (renamed(room)) {
                        // A whole answer is the room as it is; what came after the last has nothing to stand on.
                        anew(room, if (ask.after == null && fresh != null) take.messages else emptyList())
                        outbox?.seen(id, take.messages)
                        continue
                    }
                    if (take.startOver) startOver()
                    detail = room
                    heard = true
                    // Every message that came, not only the last 200 the room stands with (review #2754).
                    keep(take.messages)
                    // One still Sending… that the Mac had all along (its answer lost): it is the message now.
                    outbox?.seen(id, take.messages)
                }
            }
            detail?.let { seatsRead(it.seats, askedAt) }
            answered = true
            break
        }
        error = null
        markRead(api)
        return answered
    }

    /** A clearing first heard of in what was read of the room: taken here, and told to the list. */
    private fun clearedBy(read: RoomDetail) {
        val upTo = read.room.cleared?.seq ?: return
        if (upTo > (clearedUpTo ?: -1)) { cleared(upTo); tellCleared(upTo) }
    }

    /** Without what was cleared: a read of only what is new stands on the messages the page had. */
    private fun RoomDetail.current(): RoomDetail = clearedUpTo?.let { clearedUpTo(it) } ?: this

    /** The shared folder listed again; what was listed stays when the Mac can not be asked. */
    suspend fun loadFiles(api: AgentSwitchAPI?) {
        if (api == null || past) return
        try {
            val listed = api.roomFiles(id)
            if (past) return
            files = listed
            filesError = null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (!past) filesError = e.message ?: e.javaClass.simpleName
        }
    }

    /** While the room is on screen, what is in it is seen. */
    private suspend fun markRead(api: AgentSwitchAPI) {
        val room = detail?.room ?: return
        if (room.lastSeq <= room.readSeq || marking || !seen()) return
        marking = true
        try { api.markRoomRead(id, room.lastSeq) } catch (e: CancellationException) { throw e } catch (_: Exception) { } finally { marking = false }
    }

    /**
     * The user's words go (user #2488; batch2-send.md): the box is emptied at once and the message stands at the end of
     * the room, Sending… until the Mac has it ([RoomsStore.outbox]), which puts the pictures picked into the room's
     * shared folder first and then says it. The Mac takes no message without words: pictures alone go with a word saying
     * what they are.
     */
    fun send(store: RoomsStore, api: AgentSwitchAPI?) {
        // Before the box is emptied: what was written stays in it (review #4413).
        if (api == null || elsewhere()) return
        // Cleared, as the list has it and the page has not read yet: an answer to what is gone goes without it.
        cleared(clearedElsewhere())
        val (text, going) = writing.take() ?: return
        store.say(RoomOutgoing(cid = RoomOutgoing.newCid(), room = id, text = text, replyTo = replyTo, attachments = going.size), going)
        replyTo = null
    }

    /** One the Mac refused (Not Sent), back in the box after what is written there, to be put right and sent anew. */
    fun edit(store: RoomsStore, o: RoomOutgoing) {
        store.forget(o.cid)
        draft = listOf(draft, o.text).filter { it.isNotBlank() }.joinToString("\n")
    }

    /** One the user sent, as the Mac took it: in its place at once (the next read brings the rest). */
    fun took(message: RoomMessage) {
        keep(listOf(message))
        reads.forget()
    }

    /** Something done to the room or one of its seats, then the room read again; false and why when the Mac refuses. */
    suspend fun run(api: AgentSwitchAPI?, work: suspend (AgentSwitchAPI) -> Unit): Boolean {
        if (api == null || elsewhere()) return false
        return try {
            work(api)
            // What was done may be to an older message (deleted, taken back): the room read whole, as it is now.
            reads.again()
            reads.forget()
            refresh(api)
            true
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            error = e.message ?: e.javaClass.simpleName
            false
        }
    }

    /**
     * 退代码 (user #290): what putting [handle]'s files back would do, of the one the name was in [drawn]; null: not to be shown.
     * The Mac updated while the page was open says which time it was taken back, asked without whose it is: not shown, but
     * asked again with the number the room, read since, has for it (review #4853).
     */
    suspend fun filesBack(api: AgentSwitchAPI?, drawn: Int, handle: String): com.agentswitch.kit.api.RewindPreview? {
        for (turn in 0..1) {
            var shown: com.agentswitch.kit.api.RewindPreview? = null
            val done = ofThen(api, drawn) { val seat = detail?.seat(handle); shown = it.rewindFiles(handle, id, seat?.member).copy(seat = seat) }
            val nobodys = shown?.let { it.rewound != null && it.member == null } == true
            if (nobodys && drawn != round && !past) tell("群里有成员换了人或改了名，请重新打开")
            if (done != true) return null
            if (!nobodys) return shown
            // Not read: not asked by the name alone once more.
            if (detail?.seat(handle)?.member == null) break
        }
        error = "群成员的信息还没读到，等刷新完再试"
        return null
    }

    /**
     * The yes to what was [shown]: those files, that member's, from that time it was taken back (lead #4820). True: its
     * page is over, done or no longer so; false: it may be tried again. Shown by an older service, which says not whose
     * they are, the room is read whole first: the Mac may be updated, and the name another's, since (lead #4860), or it was
     * taken back again (review #4868).
     */
    suspend fun putFilesBack(api: AgentSwitchAPI?, drawn: Int, handle: String, shown: com.agentswitch.kit.api.RewindPreview, force: Boolean): Boolean {
        if (shown.member == null && drawn == round && api != null && !elsewhere()) {
            reads.again()
            reads.forget()
            val answered = read(api)
            if (past) return true
            if (drawn != round) { tell("群里有成员换了人或改了名，请重新打开"); return true }
            if (!answered) { tell("没能确认群成员，文件没有动，稍后再试"); return false }
            if (detail?.seat(handle)?.member != null) { tell("这台 Mac 的服务刚更新过，文件没有动，请重新打开 Rewind Files"); return true }
            if (!shown.still(detail?.seat(handle))) { tell("@$handle 又退回过或换了终端，文件没有动，请重新打开 Rewind Files"); return true }
        }
        return ofThen(api, drawn) { it.putRewindFiles(handle, id, force, shown.member, shown.rewound) } != false
    }

    /** [run]; null when the Mac said that what it was of is not so any more (409): told why, and the room read again. */
    private suspend fun ofThen(api: AgentSwitchAPI?, drawn: Int, work: suspend (AgentSwitchAPI) -> Unit): Boolean? {
        var why: Exception? = null
        val done = run(api, drawn) { try { work(it) } catch (e: Exception) { if (e.anotherNow) why = e; throw e } }
        val no = why ?: return done
        if (!past) {
            // Said over whatever page is open: the page's own error goes with its next read, and the card may have closed
            // as the names were read to be others' (review #4851).
            error = null
            reads.again()
            reads.forget()
            tell(no.message ?: no.javaClass.simpleName)
        }
        return null
    }

    /**
     * 戳一下 for one of the user's messages: each member it still waits for (`sent`/`queued`) given it now, the room read
     * again; those it could not be given to said in [error] (`没戳到 @ui：…`).
     */
    suspend fun poke(api: AgentSwitchAPI?, seq: Int) {
        if (api == null || poking != null || elsewhere()) return
        val waiting = waitingFor(seq).ifEmpty { return }
        poking = seq
        val missed = ArrayList<String>()
        for (handle in waiting) {
            if (past) break
            try {
                api.pokeRoom(id, handle).filter { !it.given }.forEach { missed += "没戳到 @${it.handle}：${it.why ?: "没有给到"}" }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                missed += "没戳到 @$handle：${e.message ?: e.javaClass.simpleName}"
            }
        }
        reads.forget()
        refresh(api)
        poking = null
        if (missed.isNotEmpty() && !past) error = missed.joinToString("\n")
    }

    /** Told what the user should know that the page did by itself. */
    var tell: (String) -> Unit = {}

    /** A name goes by another member in [now] than in what the page shows (lead #4784), or the one looked at was none's. */
    private fun renamed(now: RoomDetail): Boolean {
        val was = detail ?: return false
        return !now.sameNames(was) || only?.let { was.seat(it.from) == null && now.seat(it.from) != null } == true
    }

    /**
     * Names go by other members in [now]: what was drawn, chosen and asked is over, then what was read before, and what
     * of it is still on its way; the room is read again from its newest ([messages]: those that came whole with [now]).
     */
    private fun anew(now: RoomDetail, messages: List<RoomMessage>) {
        round += 1
        val view = only != null
        val chose = picks != null || asking != null
        only = null
        select(null)
        asking = null
        reads.anew()
        startOver()
        detail = now.copy(messages = messages)
        heard = true
        keep(messages)
        if (view) tell("群里有成员换了人或改了名，已退出「只看 TA 的消息」") else if (chose) tell("群里有成员换了人或改了名，请重新选择")
    }

    /** The Mac's no ([why]) to what [view] asked: its name is another's there. Out of it; the next read tells the rest. */
    fun leave(view: RoomOnly, why: String?) {
        if (only !== view || past) return
        lookAt(null)
        reads.again()
        reads.forget()
        why?.let(tell)
    }

    /** 只看 TA 的消息, or ([from] null) the room's talk again. What was chosen was chosen in the other view. */
    fun lookAt(from: String?) {
        if (only?.from == from) return
        only = from?.let { RoomOnly(this, it) }
        select(null)
        asking = null
    }

    /**
     * What the user is asked about before it is done to these messages (none: Clear Messages), as they were when it was
     * asked, and how far the room was cleared then ([upTo]): a yes is to that only. [kind]: null for one message's menu,
     * whose box has the kinds; what was pressed under the several chosen.
     */
    class Asking(
        /** Those of [seqs] the phone has. */
        val messages: List<RoomMessage>, val kind: RoomDeedKind?, /** The members a recall takes back. */ val back: List<String>,
        val upTo: Int?, /** What a yes is to, all of it. */ val seqs: List<Int> = messages.map { it.seq },
        /** How many earlier ones 全选 could not take, while these are what it chose. */ val left: Int = 0,
        /** [RoomPageModel.round] as it was asked. */ val round: Int = 0,
    )

    /** One message's `删除消息…` (its kind chosen in the box), or what was pressed under several chosen; null: nothing. */
    var asking: Asking? by mutableStateOf(null)

    /** [messages] as they were drawn when it was pressed; with a [kind], the several chosen ([askChosen]). */
    fun ask(messages: List<RoomMessage>, kind: RoomDeedKind? = null) {
        if (kind != null) return askChosen(messages.map { it.seq }, kind)
        cleared(clearedElsewhere())
        if (messages.isEmpty() || messages.any { !there(it.seq) }) return
        asking = Asking(messages, null, detail?.let { RoomPicks.takenBack(it, messages) }.orEmpty(), clearedUpTo, round = round)
    }

    /**
     * What was pressed under the several chosen, [drawn] as they were then. They are to be the ones chosen now: chosen
     * otherwise since and not drawn yet, nothing is asked (review #4647).
     */
    fun askChosen(drawn: List<Int>, kind: RoomDeedKind) {
        cleared(clearedElsewhere())
        if (drawn.isEmpty() || drawn != chosen || (kind == RoomDeedKind.Recall && drawn.size > RoomPicks.most)) return
        val here = picked
        asking = Asking(here, kind, detail?.let { RoomPicks.takenBack(it, here) }.orEmpty(), clearedUpTo, drawn, leftOut, round)
    }

    private fun there(seq: Int): Boolean = message(seq)?.let(RoomPicks::can) == true

    /** Whether what was asked about is still what it is about: the ones chosen, or the one of the menu, there still. */
    private fun stands(asked: Asking): Boolean = when (asked.kind) {
        RoomDeedKind.Clear -> true
        null -> asked.seqs.all(::there)
        else -> asked.seqs == chosen
    }

    /** `Clear Messages…`: the box that asks. */
    fun askClear() {
        cleared(clearedElsewhere())
        asking = Asking(emptyList(), RoomDeedKind.Clear, emptyList(), clearedUpTo, round = round)
    }

    /** The chosen that can still be, oldest first: one known to be deleted meanwhile is not among them. */
    val chosen: List<Int> get() = live.sorted()

    /** Those of them the phone has. */
    val picked: List<RoomMessage> get() = chosen.mapNotNull(::message)

    /** The first chosen that can still be: 选到这里 goes from it, not from one deleted since (review #4777). */
    val firstPick: Int? get() = live.firstOrNull()

    /** The chosen that can still be, in the order they were chosen. */
    private val live: List<Int> get() = picks.orEmpty().filter(::pickable)

    private fun pickable(seq: Int): Boolean = !over(seq) && message(seq)?.let(RoomPicks::can) != false

    /** Known to be deleted, or cleared: the page may not have it any more (review #4829). */
    private fun over(seq: Int): Boolean = seq in deleted || RoomClear.gone(seq, clearedUpTo)

    /**
     * Read in the room, one member's view, a topic or for a jump: one chosen that is deleted now is chosen no more, and
     * numbers being asked for from what was chosen are not taken (lead #4794). None left: nothing is being chosen.
     */
    internal fun heardOf(messages: List<RoomMessage>) {
        for (m in messages) if (m.deleted) deleted += m.seq
        only?.heard(messages)
        unpick()
    }

    /** Known to be deleted though no read gave them so: one member's were read again without them (user #4907). */
    internal fun lost(seqs: Collection<Int>) {
        if (!deleted.addAll(seqs)) return
        only?.deleted(seqs)
        unpick()
    }

    internal fun isDeleted(seq: Int): Boolean = seq in deleted

    private fun unpick() {
        val now = picks ?: return
        val left = now.filterNotTo(LinkedHashSet()) { it in deleted }
        if (left.size == now.size) return
        choose(left.ifEmpty { null })
    }

    /** The service gives numbers alone ([roomNumbers]), and deletes as many at once; null: not known yet. */
    var numbers: Boolean? by mutableStateOf(null)
        private set

    /**
     * Numbers can be asked for in what is shown: one member's only with its own number (lead #4786), which a room kept
     * from before it lacks until it is read, and an older service for good. Not before its messages are read.
     */
    val numbered: Boolean get() = numbers == true && only.let { it == null || (it.read && it.member != null) }

    /** The most that can be chosen here. */
    val mostPicks: Int get() = if (numbers == true) RoomPicks.mostDeleted else RoomPicks.most

    /** How many earlier ones 全选 left out, more than go at once; 0 once anything is chosen otherwise (lead #4811). */
    private var leftOut = 0

    /** Numbers are being asked for. */
    var gathering: Boolean by mutableStateOf(false)
        private set

    /** Counts the changes of the choice: numbers asked for before one are not added to what was chosen since. */
    private var choice = 0

    /** The one way into [picks]: none known to be deleted or cleared is taken (review #4810, #4829). */
    private fun choose(next: Set<Int>?) {
        choice += 1
        gathering = false
        leftOut = 0
        picks = next?.filterNotTo(LinkedHashSet(), ::over)
    }

    fun select(first: Int?) = choose(first?.takeIf(::pickable)?.let { setOf(it) })

    /** Chosen or not any more; false when as many as go at once are. */
    fun toggle(seq: Int): Boolean {
        val now = picks ?: return true
        if (seq in now) { choose(now - seq); return true }
        // Deleted as it was pressed.
        if (!pickable(seq)) return true
        // Those gone since are not counted.
        val live = live
        if (live.size >= mostPicks) return false
        choose(LinkedHashSet(live) + seq)
        return true
    }

    /** Asked as the choice begins, and as one member's messages are shown: what can be offered is known by then. */
    suspend fun askNumbers(api: AgentSwitchAPI?) {
        if (api == null || past || numbers != null) return
        // Before #1 there is none: the answer is empty, or that there is no such thing to ask.
        val known = try { api.roomNumbers(id, before = 1) != null } catch (e: CancellationException) { throw e } catch (_: Exception) { return }
        if (!past && numbers == null) numbers = known
    }

    /** 全选 of the member shown (user #4742): its messages by now, not those that come after. What to say; null: nothing. */
    suspend fun selectAll(api: AgentSwitchAPI?): String? {
        val view = only ?: return null
        if (!view.read || view.member == null) return "群成员的信息还没读到，等刷新完再试"
        return gather(api, view, { it.roomNumbers(id, from = view.from, member = view.member) }) { got ->
            val all = got.seqs.filter(::pickable)
            if (all.isEmpty()) return@gather "没有可以选的消息"
            choose(LinkedHashSet(all))
            // Not all that was given is chosen (one deleted meanwhile): nothing is said of the others (review #4829).
            leftOut = if (all.size == got.seqs.size) maxOf(0, got.total - all.size) else 0
            null
        }
    }

    /**
     * 选到这里 (user #4742, 参照微信): all from the first chosen to [to] in what is shown, both among them; what lies
     * between and is not on the phone by its number. In that order, whichever way it goes: with the first deleted, the
     * next goes on from the one after it (lead #4802). What to say; null: nothing.
     */
    suspend fun selectTo(api: AgentSwitchAPI?, to: Int): String? {
        // Those deleted since are neither gone from nor counted.
        val now = live
        val first = now.firstOrNull() ?: return null
        val view = only
        val shown = view?.messages ?: allMessages
        val low = minOf(first, to); val high = maxOf(first, to)
        fun add(between: List<Int>): String? {
            val next = LinkedHashSet(now)
            next += (listOf(low) + between + high).let { if (to < first) it.reversed() else it }.filter(::pickable)
            if (next.size > mostPicks) return "一次最多选 $mostPicks 条，选到这里有 ${next.size} 条"
            choose(next)
            return null
        }
        // One of the user's own, just said, may stand here before others' said ahead of it (review #4760).
        val joined = shown.any { it.seq == low } && shown.any { it.seq == high } && (view != null || high <= (reads.reached ?: -1))
        // One member's are asked for by number wherever they can be: the Mac makes sure whose they are. Never by its name
        // alone (lead #4786).
        val asks = numbers != false && (view == null || view.member != null)
        if (joined && (view == null || !asks || api == null)) return add(shown.map { it.seq }.filter { it in low + 1 until high })
        if (!asks) return "中间还有消息没读到，等刷新完再试"
        return gather(api, view, { it.roomNumbers(id, from = view?.from, member = view?.member, main = view == null, after = low, before = high) }) { got ->
            if (got.total > got.seqs.size) "一次最多选 $mostPicks 条，选到这里有 ${got.total + 2} 条" else add(got.seqs)
        }
    }

    /** Numbers asked for, and taken only while the choice, the view and the Mac are the ones they were asked for. */
    private suspend fun gather(api: AgentSwitchAPI?, view: RoomOnly?, ask: suspend (AgentSwitchAPI) -> com.agentswitch.kit.api.RoomNumbers?, take: (com.agentswitch.kit.api.RoomNumbers) -> String?): String? {
        if (api == null || gathering || elsewhere()) return null
        choice += 1
        val mine = choice
        gathering = true
        try {
            val got = ask(api)
            if (past || mine != choice) return null
            cleared(clearedElsewhere())
            if (mine != choice) return null
            if (got == null) { numbers = false; return "这个群所在那台 Mac 的服务版本较旧，请先更新" }
            return take(got)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (view != null && e.anotherNow) leave(view, e.message)
            return if (past || mine != choice) null else "没能选上：${e.message ?: e.javaClass.simpleName}"
        } finally {
            if (mine == choice) gathering = false
        }
    }

    /**
     * The yes to [asked]: done to the room's messages, asked of the Mac once ([RoomDeeds]). Nothing once another Mac was
     * chosen, nor when the room was cleared or something else chosen since the box came up, by the latest known at the
     * tap and not only what the page has drawn (review #4633): a clearing would take what was said since.
     */
    fun begin(deeds: RoomDeeds, api: AgentSwitchAPI?, asked: Asking, kind: RoomDeedKind) {
        asking = null
        if (api == null || elsewhere()) return
        cleared(clearedElsewhere())
        if (asked.round != round || asked.upTo != clearedUpTo || !stands(asked)) return
        deeds.start(api, id, kind, asked.seqs, after = asked.upTo ?: 0)
    }

    private var deedSeen = 0L

    /**
     * One ended: the messages it deleted are so here (those further up than the room's last are not read again), none
     * are chosen any more, and the room is read whole, whatever it came to.
     */
    suspend fun ended(deed: RoomDeed, api: AgentSwitchAPI?) {
        if (deed.running || deed.n <= deedSeen || past) return
        deedSeen = deed.n
        if (deed.done) {
            // Those chosen by number alone too, which the page does not have.
            deleted += deed.seqs
            select(null)
            keep(deed.seqs.mapNotNull { kept[it]?.asDeleted() })
            only?.deleted(deed.seqs)
        }
        reads.again()
        reads.forget()
        refresh(api)
    }

    /** Whether message [n] is cleared, by the latest known here or from the list: asked as an answer comes. */
    internal fun goneNow(n: Int): Boolean { cleared(clearedElsewhere()); return RoomClear.gone(n, clearedUpTo) }

    /**
     * The room's messages up to [upTo] were cleared, here or on another device: they go from the page at once, with what
     * was being done to them. What is being written stays, but for what it answered; a topic's goes with its topic.
     */
    fun cleared(upTo: Int?) {
        if (upTo == null || upTo <= (clearedUpTo ?: -1)) return
        clearedUpTo = upTo
        fun gone(n: Int?) = RoomClear.gone(n, upTo)
        detail = detail?.clearedUpTo(upTo)
        val left = java.util.TreeMap(kept.tailMap(upTo, false))
        // A page above asked for before is of what is gone.
        startOver()
        keep(left.values.toList())
        topicBoxes.keys.removeAll { gone(it) }
        if (gone(replyTo)) replyTo = null
        if (gone(jumpTo)) jumpTo = null
        if (gone(lit)) lit = null
        if (gone(following)) following = null
        // Asked of what was there before: a yes would be to something else now.
        asking = null
        only?.cleared(upTo)
        choose(picks?.filterNotTo(LinkedHashSet()) { gone(it) }?.ifEmpty { null })
        // The next read is whole: it is what is kept for the next time the room is opened (ResponseCache).
        reads.again()
        reads.forget()
    }

    /** The message being poked (戳一下), while it is. */
    var poking: Int? by mutableStateOf(null)

    /** Who the user's message `seq` still waits for: its receipt `sent` or `queued` (a busy member). */
    fun waitingFor(seq: Int): List<String> =
        detail?.receipts?.get(seq)?.filterValues { it == RoomReceipt.Sent || it == RoomReceipt.Queued }?.keys?.toList() ?: emptyList()

    suspend fun delete(api: AgentSwitchAPI?) {
        if (api == null || elsewhere()) return
        try { api.deleteRoom(id); gone = true } catch (e: CancellationException) { throw e } catch (e: Exception) { error = e.message ?: e.javaClass.simpleName }
    }

    companion object {
        const val pollIntervalMs = 2_000L

        /** How many pages above a message asked for is read for at most. */
        const val revealPages = 25
    }
}
