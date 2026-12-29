package com.agentswitch.kit.api

import com.agentswitch.kit.design.ClassicWords
import com.agentswitch.kit.design.InterfaceLook
import com.agentswitch.kit.feed.InlineParser
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

// Chat Room as the Mac gives it (docs/chatroom-v0.md; the service's `api/rooms.ts`): the rooms, a room with its seats
// and what was said, and what the pages make of them — a seat's state in the room's words, who a message still has to
// reach, how the timeline is laid out, the `@name` being typed. The iPhone's `RoomModels.swift`, in Kotlin.

/**
 * A seat's face (§1 头像): five rows of five, `#` lit; one of ten colours. Made on the Mac from the seat's name, so
 * every screen draws the same one.
 */
@Serializable
data class RoomFace(val rows: List<String> = emptyList(), val color: Int = 0) {
    /** The lit cells, column and row. */
    val cells: List<Pair<Int, Int>>
        get() = rows.take(5).flatMapIndexed { y, row -> row.take(5).mapIndexedNotNull { x, c -> if (c == '#') x to y else null } }

    fun rgb(dark: Boolean): Int {
        val set = if (dark) colorsDark else colorsLight
        return set[((color % set.size) + set.size) % set.size]
    }

    companion object {
        /**
         * The ten face colours, on a dark and on a light ground (the concept page's `--f0…--f9`): none of them a
         * state's colour, the signal pink or the accent blue.
         */
        val colorsDark = listOf(0xB18CFF, 0xE2C48D, 0x7FE3C0, 0xE08CE8, 0xC3C95A, 0x9DB2D9, 0xF0A585, 0xA3A9F5, 0xEDA0B8, 0x86BFC9)
        val colorsLight = listOf(0x7A4FE0, 0x9A7B3F, 0x1F9A75, 0xB043BC, 0x7C8220, 0x5A719F, 0xC0623A, 0x5560D6, 0xC2557A, 0x2F8496)

        /** What is drawn for a seat that came without one. */
        val fallback = RoomFace(listOf("#.#.#", ".###.", "##.##", ".###.", "#.#.#"), 5)
    }
}

/** A seat's state in the room (§6.1). The first four are the terminal's own; the rest say what is wrong with it. */
enum class SeatState(val rawValue: String, /** The pixel look's word. */ val word: String) {
    Busy("busy", "Busy"), Waiting("waiting", "Waiting"), Idle("idle", "Idle"), Exited("exited", "Exited"),
    Reconnecting("reconnecting", "Reconnecting"), Limited("limited", "Limited"), SignedOut("signed_out", "Signed Out"),
    Blocked("blocked", "Blocked"), Error("error", "Error"), Offline("offline", "Offline");

    /**
     * How its mark is drawn. Amber is what needs the user's hands, red what went wrong; what mends itself has no
     * colour (a spinner while it tries, a dim key while it only waits).
     */
    enum class Mark { Spinner, Amber, Ready, Ended, Red, Held }

    val mark: Mark
        get() = when (this) {
            Busy, Reconnecting -> Mark.Spinner
            Waiting, SignedOut -> Mark.Amber
            Idle -> Mark.Ready
            Exited -> Mark.Ended
            Blocked, Error -> Mark.Red
            Limited, Offline -> Mark.Held
        }

    /** The classic look's word where it differs (`ClassicWords`: Working, Needs You, Ready, Ended). */
    fun word(look: InterfaceLook): String = ClassicWords.word(word, look)

    /** What becomes of a message sent to a seat in this state; null for the four everyday ones. */
    val says: String?
        get() = when (this) {
            Reconnecting -> "连不上它的服务，正在重试。发给它的消息先留着，连上之后交给它。"
            Limited -> "额度用完或被限速。发给它的消息留到恢复之后。"
            SignedOut -> "登录失效，需要你重新登录。发给它的消息交不了。"
            Blocked -> "这一轮被模型的安全措施拦下了。发给它的那一条它没能处理。"
            Error -> "这一轮出错结束。发给它的消息会再试一次。"
            Offline -> "它所在的节点连不上。发给它的消息留到节点回来。"
            else -> null
        }

    /** A message for it is kept until it mends itself. */
    val holds: Boolean get() = this == Reconnecting || this == Limited || this == Offline || this == Error

    companion object {
        fun of(raw: String?): SeatState? = entries.firstOrNull { it.rawValue == raw }
    }
}

/** A seat's card (§1 名片): no account, no address. */
@Serializable
data class SeatCard(
    val agent: String = "",
    val name: String = "",
    val cwd: String = "",
    val model: String? = null,
    val effort: String? = null,
    /** The profile's name; null: the Mac's own (`Default`). */
    val profile: String? = null,
    /** The profile's id (for looking up profile-scoped model offers); null from older servers. */
    val profileId: String? = null,
    @SerialName("color") val colorName: String? = null,
    /** How it asks, in its agent's own word. */
    val mode: String? = null,
    /** The node it runs on; null: the one asked. */
    val node: String? = null,
    /** Whether the running terminal supports direct model/effort changes; null from older servers. */
    val sets: Boolean? = null,
) {
    val color: ProfileColor? get() = ProfileColor.entries.firstOrNull { it.rawValue == colorName }
}

@Serializable
data class RoomSeat(
    /** What others write after `@`; never changes. */
    val handle: String,
    val kind: String = "session",
    /** The terminal behind it, on the Mac asked. */
    val terminal: String? = null,
    val face: RoomFace? = null,
    val joinedAt: Long = 0,
    val addedBy: String = you,
    /** Chatroom Kit's one switch (§6). */
    val canAdd: Boolean = false,
    /** Started by another session: its switch stays off. */
    val byAgent: Boolean = false,
    /** When it left; null while it sits. */
    val left: Long? = null,
    @SerialName("state") val stateName: String? = null,
    val card: SeatCard? = null,
    /** Its session has the Chatroom Kit (§6); false for one started before there was a Kit, until it is resumed. */
    val kit: Boolean? = null,
    /** Muted by the user or an admin (§6.2): it reads and works, but may not post or write the notes. */
    val muted: Boolean = false,
    val mutedBy: String? = null,
    /** How many of the room's messages it has not read yet; null for the user (and from an older Mac). */
    val unread: Int? = null,
    /** What it has cost the room so far; null for the user. */
    val stats: RoomStats? = null,
    /** What its own screen asks now (a list to choose from: "trust this folder?"); null: nothing. */
    val asks: SeatAsks? = null,
    /** Its session's avatar, one for each look, the same in every room (RoomAvatars.kt); null: none chosen. */
    val avatar: RoomAvatar? = null,
    /**
     * Taken back to before a message (user #288): by a recall, or on its own when Claude's safeguard refused its reply.
     * `marked` until the user has seen it on its card. Null: never.
     */
    val rewound: Rewound? = null,
    /**
     * The node it sat on before the room was carried here (user #328; docs/chatroom-v0.md §13.5); null: it sat down
     * here. Such a member has no terminal and shows `exited` until a session of this node takes its seat.
     */
    val from: String? = null,
    /** Paired peer node id for a live cross-node remote seat (#6229); null for local seats. */
    val nodeId: String? = null,
    /** The user's seat only: the name the user goes by, the same in every room (user #591); null: "You". */
    val name: String? = null,
    /**
     * Its own from when it sat down until it sits down anew, whatever it is called: a name goes on to others, and two
     * brought in together have one [joinedAt] (lead #4772). Null: a service from before it.
     */
    val member: String? = null,
    /** Its work now is for another room, or for the user in its terminal (the Mac's #636): not answering here. */
    val elsewhere: Boolean = false,
    /** Its agent is compacting its context now (the Mac's #344). */
    val compacting: Boolean = false,
    /** Its last turn ended in an error and it has not worked since (the Mac's #350); null: none. */
    val failed: Failed? = null,
    /** It waits to try its service again: whatever the Mac says of it, given and not null ([retrying]). */
    @SerialName("retrying") val retryingSaid: JsonElement? = null,
    /**
     * A room message cannot be typed into it now, though it rests (the service's `sayBlocked`): why — `输入框里有字`,
     * `屏幕上有选项列表` … — never what is typed in its box. Null: nothing in the way.
     */
    val sayBlocked: String? = null,
) {
    /**
     * How its last turn failed: when, in milliseconds (which failure it is), the error's line, and the session it failed
     * in; no [session]: the service is of before Retry's own route, and does not say.
     */
    @Serializable(with = FailedSerializer::class)
    data class Failed(val at: Long? = null, val line: String? = null, val session: Session? = null) {
        /** [id] null: said, and the agent had none yet. */
        data class Session(val id: String?)
    }

    internal object FailedSerializer : KSerializer<Failed> {
        override val descriptor = JsonObject.serializer().descriptor
        override fun deserialize(decoder: Decoder): Failed {
            val o = decoder.jsonObject("failed")
            val session = o["session"]
            return Failed(o.lenientLong("at"), o.lenientString("line"),
                if (session == null) null else if (session is JsonNull) Failed.Session(null) else o.lenientString("session")?.let { Failed.Session(it) })
        }
        override fun serialize(encoder: Encoder, value: Failed) = encoder.encodeObject(buildMap {
            value.at?.let { put("at", JsonPrimitive(it)) }
            value.line?.let { put("line", JsonPrimitive(it)) }
            value.session?.let { put("session", JsonPrimitive(it.id)) }
        })
    }

    /** It waits to try its service again (the iPhone's `retrying`). */
    val retrying: Boolean get() = retryingSaid != null && retryingSaid !is JsonNull

    /** Whether this seat's busy/waiting turn belongs to another room or direct terminal (#6229). */
    val busyElsewhere: Boolean get() = elsewhere && (state == SeatState.Busy || state == SeatState.Waiting)

    /** Failure shown in this room: suppressed when the active turn belongs elsewhere (#6229). */
    val visibleFailed: Failed? get() = if (elsewhere) null else failed

    /** Screen prompt shown in this room: suppressed when the active turn belongs elsewhere (#6229). */
    val visibleAsks: SeatAsks? get() = if (elsewhere) null else asks

    /** Compacting indicator for this room: suppressed when the active turn belongs elsewhere (#6229). */
    val visibleCompacting: Boolean get() = !elsewhere && compacting

    /** Retrying indicator for this room: suppressed when the active turn belongs elsewhere (#6229). */
    val visibleRetrying: Boolean get() = !elsewhere && retrying

    /** At rest and a message cannot be typed in: the user's to see to, drawn as what waits on the user (the Mac's `sayHeld`). */
    val sayHeld: Boolean get() = state == SeatState.Idle && !sayBlocked.isNullOrEmpty() && sayBlocked != sayTrying

    /**
     * Why it cannot take a message now, as the Mac says it: `打不进去：输入框里有字` at rest, `正在尝试投递` while one is on its
     * way, what it waits on the user for when the service names it (agy asking to be rated). Null in any other state,
     * and suppressed for `Waiting` when `elsewhere` is true (#6229; preserved for `Idle`).
     */
    val blockedSays: String?
        get() {
            val why = sayBlocked?.takeIf { it.isNotEmpty() } ?: return null
            return when (state) {
                SeatState.Idle -> if (why == sayTrying) why else "打不进去：$why"
                SeatState.Waiting -> if (elsewhere) null else why
                else -> null
            }
        }

    /** Waiting on the user for what the service names: said in place of `Waiting`, before all else (the Mac's list). */
    val waitingSays: String? get() = if (state == SeatState.Waiting && !elsewhere) blockedSays else null

    /** [blockedSays] for its card, unless the card's `Asks` line says the same (review #4536). */
    val blockedOnCard: String? get() = blockedSays?.takeIf { it != visibleAsks?.title }

    /** How its mark is drawn: held while idle & blocked, muted when busy/waiting elsewhere (#6229), else its state. */
    val mark: SeatState.Mark?
        get() = when {
            sayHeld -> SeatState.Mark.Amber
            busyElsewhere -> SeatState.Mark.Held
            else -> state?.mark
        }

    /** Status word for this room: shows neutral `"在别的群忙"` when busy/waiting elsewhere (#6229). */
    fun statusWord(look: InterfaceLook): String = when {
        busyElsewhere -> "在别的群忙"
        else -> waitingSays ?: state?.word(look) ?: "—"
    }

    /** How a member was taken back (the iPhone's `RoomSeat.Rewound`). */
    @Serializable
    data class Rewound(val at: Long = 0, val why: String = "recall", val seq: Int = 0, val marked: Boolean = false) {
        val bySafeguard: Boolean get() = why == "safeguard"
        val says: String
            get() = if (bySafeguard) "回复 #$seq 时触发了 Claude 的 safeguard，已自动退回到收到 #$seq 之前，那条消息不会再送给它。"
            else "#$seq 撤回后，它的对话已退回到这条消息之前。"
    }

    val isUser: Boolean get() = kind == "user"
    val here: Boolean get() = left == null

    /** Name of the remote node this seat belongs to (federated cross-node seat or carried-over seat), if any. */
    val remoteNode: String? get() = (from ?: card?.node)?.takeIf { it.isNotBlank() }

    /** Live cross-node federated seat running on a mutually-paired peer (#6064, #6229): has both a remote node and a terminal id. */
    val isRemote: Boolean get() = !isUser && terminal != null && (remoteNode != null || !nodeId.isNullOrBlank())

    /** Brought with the room from another node and still in it: no session here yet, nothing to resume (the Mac's `waitsForSession`). */
    val waitsForSession: Boolean get() = from != null && terminal == null && here && !isUser

    /** Null for the user, and for a state this app does not know (shown as it is, no mark). */
    val state: SeatState? get() = SeatState.of(stateName)

    /** It sits, its session goes on, and it has no Kit: it can neither speak in the room nor be woken (`No Kit`). */
    val noKit: Boolean get() = !isUser && here && kit == false && state != SeatState.Exited

    companion object {
        /** The user's own seat, in every room; drawn as [RoomYou.word]. */
        const val you = "you"

        /** Everyone in the room; only the user may write it. */
        const val all = "all"

        /** The service giving it a message right now: in the way a moment, nothing for the user. */
        const val sayTrying = "正在尝试投递"
    }
}

/** What a seat's own screen asks (`trust`: it is "do you trust this folder?"). */
@Serializable
data class SeatAsks(val title: String = "", val options: List<String> = emptyList(), val selected: Int = 0, val trust: Boolean = false)

/**
 * What a seat — or one task of the list — has cost the room (2026-11-24): how often it was woken and with how many
 * characters, how many messages, how many room tool calls. The tokens are the agent's own to say.
 */
@Serializable
data class RoomStats(val wakes: Int = 0, val chars: Int = 0, val posts: Int = 0, val calls: Int = 0) {
    /** `唤醒 4 次 · 1.2k 字 · 9 条消息 · 12 次调用`. */
    val says: String
        get() = "唤醒 $wakes 次 · ${short(chars)} 字 · $posts 条消息 · $calls 次调用"

    companion object {
        fun short(n: Int): String = when {
            n >= 1_000_000 -> "%.1fM".format(n / 1_000_000.0).replace(".0M", "M")
            n >= 1_000 -> "%.1fk".format(n / 1_000.0).replace(".0k", "k")
            else -> n.toString()
        }
    }
}

@Serializable
data class RoomMessage(
    val seq: Int,
    val from: String,
    /** The seats it is for, by handle; empty: written into the room, waking nobody. */
    val to: List<String> = emptyList(),
    val replyTo: Int? = null,
    val text: String = "",
    /** Milliseconds since 1970. */
    val at: Long = 0,
    /** Files it comes with, by where they are on the Mac. */
    val files: List<String> = emptyList(),
    /** The task of the room's list it is about (`T3`), as a topic (2026-11-24); null: about no one task. */
    val task: Int? = null,
    /** `answer`: its sender waits for an answer; `none`: told for knowing; null: the reader judges. */
    val expects: String? = null,
    /** `{at, by}` when the user deleted it (user #278): its text is empty and its files gone; its place stays. */
    @SerialName("deleted") private val deletion: JsonElement? = null,
    /** A member's quick answer through its own `/btw` while the user's message waits for its main line
     *  (docs/chatroom-v0.md §13): a small `Aside` beside its name. */
    val aside: Boolean = false,
    /** `{at}` when a member that said it was taken back to before it (user #288): it no longer remembers saying it. */
    @SerialName("rewound") private val rewoundMark: JsonElement? = null,
    /** Posted for a member that answered a turn of the room only in its terminal, not in the room (user #586): the
     *  last thing it said there, a small 「转自终端」 beside its name. */
    val relayed: Boolean = false,
    /** Said in a topic (user #568): the number of the message the topic hangs from; null: in the room's own talk. */
    val topic: Int? = null,
    /** Said in a topic and sent to the room as well (「同时发到群」): it stands in the room's talk too. */
    val alsoRoom: Boolean = false,
    /** The number the app that sent it gave it (user #2488, 6cbd4bdc): the phone knows its own by it. Null from a Mac of before. */
    val cid: String? = null,
) {
    /** Deleted by the user: drawn as 「这条消息已删除」 in its place. */
    val deleted: Boolean get() = deletion != null && deletion !is JsonNull

    /** Said by a member that was taken back to before it: drawn faint, with 已退回. */
    val rewound: Boolean get() = rewoundMark != null && rewoundMark !is JsonNull

    /** Who may be taken back by recalling it (the Mac's rule): its sender if a member, or the members it was for. */
    val recallable: Boolean get() = !deleted && (from != RoomSeat.you || to.any { it != RoomSeat.you })

    /** As the Mac keeps it once deleted: no words, no files, its place. */
    fun asDeleted(): RoomMessage = copy(text = "", files = emptyList(), deletion = JsonPrimitive(true))
}

/** A file a member changed after the moment it was taken back to (退代码, user #290): what putting it back would do. */
@Serializable
data class RewindFile(
    val path: String,
    /** `restore`, or `remove` (it was made after that moment). */
    val action: String = "restore",
    /** Changed since by someone else: left as it is unless forced. */
    val changed: Boolean = false,
    /** Its content from before is not known: it can not be put back. */
    val unknown: Boolean? = null,
)

/**
 * What was shown before files are put back: a yes is to these only. [member]: whose ([RoomSeat.member]); [rewound]: which
 * time it was taken back, as the Mac says it; null from a service before it (lead #4820). [seat]: it as the room had it
 * when these were asked for, by which such a service's are told apart ([still]).
 */
data class RewindPreview(val files: List<RewindFile>, val member: String? = null, val rewound: Long? = null, val seat: RoomSeat? = null) {
    /**
     * [now] is the one these were shown of, and not taken back again since (review #4868): come at the same time, in the
     * same terminal, taken back the same time. An older service puts back what the last rewind undid, whichever was shown.
     */
    fun still(now: RoomSeat?): Boolean =
        seat != null && now != null && now.joinedAt == seat.joinedAt && now.terminal == seat.terminal && now.rewound?.at == seat.rewound?.at
}

/** Where a message is on its way to a seat (§5). Dealt with, there is no receipt. */
enum class RoomReceipt(val rawValue: String, val word: String, val tick: String) {
    Sent("sent", "Sent", "·"), Queued("queued", "Queued", "…"), Delivered("delivered", "Delivered", "✓"), Ended("ended", "Ended", "×");

    companion object {
        fun of(raw: String?): RoomReceipt? = entries.firstOrNull { it.rawValue == raw }
    }
}

/** The room's pinned notes (§9): one text every member reads and writes. */
@Serializable
data class RoomNotes(val text: String = "", val at: Long = 0, val by: String = RoomSeat.you)

/** How far a task is (§9 任务表). */
enum class RoomTaskState(val rawValue: String, val word: String) {
    Todo("todo", "To Do"), Doing("doing", "Doing"), Blocked("blocked", "Blocked"), Done("done", "Done");

    /** The room's own word (2026-11-24 design: 进行中不标，卡住 ⚠，完成 ✓). */
    val chinese: String
        get() = when (this) { Todo -> "未开始"; Doing -> "进行中"; Blocked -> "卡住"; Done -> "已完成" }

    companion object {
        fun of(raw: String?): RoomTaskState? = entries.firstOrNull { it.rawValue == raw }
    }
}

/** One piece of the room's work (§9 任务表): who does what, and how far it is, where every member sees it. */
@Serializable
data class RoomTask(
    /** Its number in this room (`T3`); never used again. */
    val n: Int,
    val title: String = "",
    val detail: String? = null,
    @SerialName("state") val stateName: String = "todo",
    /** The seat doing it (done it), by handle. */
    val owner: String? = null,
    /** Who added it. */
    val by: String = RoomSeat.you,
    val createdAt: Long = 0,
    val updatedAt: Long = 0,
    /** Tasks that come first, by number. */
    val after: List<Int> = emptyList(),
    /** How it ended, in a line: the result, or the file that holds it; for one blocked, what it waits for. */
    val note: String? = null,
    /** The message its talk hangs from (c3827f79): its topic, closed when it is done; null from a Mac before. */
    val topic: Int? = null,
) {
    /** A state this app does not know is one still to do. */
    val state: RoomTaskState get() = RoomTaskState.of(stateName) ?: RoomTaskState.Todo

}

/** How a room's work stands, in the list: how many tasks of each state. */
@Serializable
data class RoomTaskCounts(val todo: Int = 0, val doing: Int = 0, val done: Int = 0)

/** A member saying which files it is changing (§9): a word to the others, not a lock, and gone by itself at `until`. */
@Serializable
data class RoomClaim(
    val handle: String,
    /** Files or folders, as the member named them. */
    val paths: List<String> = emptyList(),
    val why: String? = null,
    val at: Long = 0,
    /** Milliseconds since 1970. */
    val until: Long = 0,
) {
    /** The paths by their last part; a folder keeps its `/`. */
    val names: List<String>
        get() = paths.map { p -> p.trimEnd('/').substringAfterLast('/').ifEmpty { p } + if (p.length > 1 && p.endsWith("/")) "/" else "" }

    /** The first few names in one line, and how many more there are (`api.ts, store.ts +2`). */
    fun summary(most: Int = 3): String {
        val names = names
        return names.take(most).joinToString(", ") + if (names.size > most) " +${names.size - most}" else ""
    }
}

/** A file in a room's shared folder (§9): its path under the folder. */
@Serializable
data class RoomFile(val path: String, val size: Long = 0, /** Milliseconds since 1970. */ val modifiedAt: Long = 0)

/** What is in a room's shared folder, the newest first; `more`: there is more than is listed. */
@Serializable
data class RoomFiles(val folder: String = "", val files: List<RoomFile> = emptyList(), val more: Boolean = false) {
    /** Where a listed file is on the Mac. */
    fun whole(file: RoomFile): String = "${folder.trimEnd('/')}/${file.path}"
}

/**
 * A message's file as a room's page takes it (§9): what it is named, whether it is a picture the page shows, and —
 * when it is in the room's shared folder — its path under that folder, which is how the room's own route is asked for
 * it (`GET /rooms/:id/files/content?path=`). A file anywhere else on the Mac is asked for as the Files pages ask.
 */
object RoomFilePath {
    /** The most files one message comes with (the Mac's own limit). */
    const val maxPerMessage = 10

    /** The pictures a room's page shows in the timeline, by their extension. */
    val pictureExtensions = setOf("png", "jpg", "jpeg", "gif", "heic", "webp")

    /** Its last part. */
    fun name(path: String): String = path.trimEnd('/').substringAfterLast('/').ifEmpty { path }

    fun isPicture(path: String): Boolean {
        val name = name(path)
        val dot = name.lastIndexOf('.')
        return dot > 0 && name.substring(dot + 1).lowercase() in pictureExtensions
    }

    /**
     * `path` as it is under `folder`, or null when it is not in it — or is one the room's route would not give (a part
     * that begins with a dot, `..`, an empty part).
     */
    fun under(folder: String, path: String): String? {
        val base = folder.trimEnd('/')
        if (base.isEmpty() || !path.startsWith("$base/")) return null
        val rest = path.substring(base.length + 1)
        if (rest.isEmpty() || rest.any { it == '\u0000' || it == '\n' || it == '\r' }) return null
        if (rest.split("/").any { it.isEmpty() || it.startsWith(".") }) return null
        return rest
    }
}

/** Per-channel override for Reduce Interruptions (#5424): `Default` follows global (`"quiet": null`), `On` (`true`), `Off` (`false`). */
enum class RoomQuiet(val value: Boolean?) {
    Default(null), On(true), Off(false);

    val label: String
        get() = when (this) {
            Default -> "Default"
            On -> "On"
            Off -> "Off"
        }

    companion object {
        fun of(quiet: Boolean?): RoomQuiet = when (quiet) {
            null -> Default
            true -> On
            false -> Off
        }
    }
}

@Serializable
data class RoomInfo(
    val id: String,
    val name: String = "",
    val topic: String = "",
    val paused: Boolean = false,
    /** Per-channel Reduce Interruptions override (#5424): null follows Mac global default. */
    val quiet: Boolean? = null,
    val createdAt: Long = 0,
    val lastSeq: Int = 0,
    val readSeq: Int = 0,
    /** Messages from one session to another in a row with no word from the user, once at the room's limit (§7). */
    val rounds: Int? = null,
    val roundsLimit: Int = 6,
    /** The dispatch desk (调度台): the user and the dispatch session; what the user says there is for it, no `@`. */
    val desk: Boolean = false,
    /** When it dissolves by itself (ms); null: it does not ([RoomLife]). */
    val endsAt: Long? = null,
    /** When the user pinned it to the top of the list (ms); null: not pinned. */
    val pinnedAt: Long? = null,
    /** When its messages were cleared, and up to which (Clear Messages, user #4555); null: never. */
    val cleared: RoomCleared? = null,
)

/** A room as its page has it: the seats as they are now, the last messages, and what has not arrived. */
@Serializable
data class RoomDetail(
    val room: RoomInfo,
    val seats: List<RoomSeat> = emptyList(),
    val messages: List<RoomMessage> = emptyList(),
    @SerialName("receipts") private val rawReceipts: Map<String, Map<String, String>> = emptyMap(),
    val notes: RoomNotes? = null,
    /** The room's shared folder (§9), by where it is on the Mac; empty from a Mac that has none. */
    val folder: String = "",
    /** The task list (§9), in the order the tasks were added. */
    val tasks: List<RoomTask> = emptyList(),
    /** Who is changing which files (§9): only what is still in force. */
    val claims: List<RoomClaim> = emptyList(),
    /** Why a session named when the room was made could not be seated. */
    val problems: List<String> = emptyList(),
    /** Message number → the seats that have read it (given it whole, or read it themselves); its sender not listed. */
    val reads: Map<String, List<String>> = emptyMap(),
    /** What each task of the list has cost, by its number. */
    @SerialName("taskStats") private val rawTaskStats: Map<String, RoomStats> = emptyMap(),
    /** The room's topics (user #568), by the number of the message each hangs from; read as [topics]. */
    @SerialName("topics") private val rawTopics: Map<String, RoomTopicInfo> = emptyMap(),
) {
    /** The room's topics by the number of the message each hangs from (the Mac's `Room.topics`). */
    val topics: Map<Int, RoomTopicInfo> get() = rawTopics.entries.mapNotNull { (k, v) -> k.toIntOrNull()?.let { it to v } }.toMap()

    /** As it is once its messages up to `upTo` were cleared (user #4555): they and their topics gone, the rest as it was. */
    fun clearedUpTo(upTo: Int): RoomDetail {
        fun old(key: String): Boolean = RoomClear.gone(key.toIntOrNull(), upTo)
        val had = room.cleared
        return copy(
            room = if (had != null && had.seq >= upTo) room else room.copy(cleared = RoomCleared(System.currentTimeMillis(), upTo)),
            messages = messages.filter { it.seq > upTo },
            rawReceipts = rawReceipts.filterKeys { !old(it) },
            reads = reads.filterKeys { !old(it) },
            rawTopics = rawTopics.filterKeys { !old(it) },
            tasks = tasks.map { if (RoomClear.gone(it.topic, upTo)) it.copy(topic = null) else it },
        )
    }

    /** The topic hanging from message `seq`; null: none (or one nobody has answered and nobody closed). */
    fun topic(seq: Int): RoomTopicInfo? = rawTopics[seq.toString()]

    /** What one task has cost the room; null before anything was counted for it. */
    fun taskStats(n: Int): RoomStats? = rawTaskStats[n.toString()]

    /**
     * Of the sessions a message was for, those that have read it and those that have not yet (only those still
     * seated). Said only for the user's own messages to others (2026-11-24 design: `2/3 已读`).
     */
    fun readers(message: RoomMessage): RoomReaders? {
        if (message.from != RoomSeat.you) return null
        val here = sessions.map { it.handle }.toSet()
        val asked = message.to.filter { it in here && it != message.from }
        if (asked.isEmpty()) return null
        val read = reads[message.seq.toString()]?.toSet() ?: emptySet()
        return RoomReaders(asked.filter { it in read }, asked.filter { it !in read }, receipts[message.seq] ?: emptyMap(),
            asked.mapNotNull { h -> seat(h)?.blockedSays?.let { h to it } }.toMap())
    }

    /** The task list as the drawer has it: being done, blocked, to do — by number — then the ones done. */
    val openTasks: List<RoomTask>
        get() = tasks.filter { it.state != RoomTaskState.Done }.sortedWith(compareBy<RoomTask> { if (it.state == RoomTaskState.Blocked) 0 else if (it.state == RoomTaskState.Doing) 1 else 2 }.thenBy { it.n })

    /** Message number → handle → where it is. */
    @Transient
    val receipts: Map<Int, Map<String, RoomReceipt>> = rawReceipts.entries.mapNotNull { (seq, of) ->
        val n = seq.toIntOrNull() ?: return@mapNotNull null
        val kept = of.entries.mapNotNull { (h, r) -> RoomReceipt.of(r)?.let { h to it } }.toMap()
        if (kept.isEmpty()) null else n to kept
    }.toMap()

    fun seat(handle: String): RoomSeat? = seats.firstOrNull { it.handle == handle }

    /**
     * Each name of [was] is the same member's here (lead #4778): none is another's, changed, or that of one that came
     * back; one that left keeps its name, and a new one's is no change. By [RoomSeat.member]; a service from before it,
     * by when each came and its terminal, as two brought in together came at one time (review #4769). Kept from before it
     * (ResponseCache, review #4785) and read with it now: only the same time and terminal are the same one.
     */
    fun sameNames(was: RoomDetail): Boolean = was.seats.all { s ->
        val here = seat(s.handle) ?: return@all false
        if (s.member != null && here.member != null) return@all s.member == here.member
        if (here.member != null) return@all here.joinedAt == s.joinedAt && here.terminal == s.terminal
        here.joinedAt == s.joinedAt && seats.none { o ->
            o.handle != s.handle && s.terminal != null && o.terminal == s.terminal && o.joinedAt == s.joinedAt && was.seat(o.handle)?.terminal != o.terminal
        }
    }

    /** The folder member [handle] works in, where a path in its words is read from. */
    fun cwd(handle: String): String? = seat(handle)?.card?.cwd

    /** The sessions sitting now, in the order they sat down. */
    val sessions: List<RoomSeat> get() = seats.filter { !it.isUser && it.here }

    fun message(seq: Int): RoomMessage? = messages.firstOrNull { it.seq == seq }

    fun task(n: Int): RoomTask? = tasks.firstOrNull { it.n == n }

    /** The tasks of one state: by number, the ones done the last-finished first. */
    fun tasks(state: RoomTaskState): List<RoomTask> =
        tasks.filter { it.state == state }.let { of -> if (state == RoomTaskState.Done) of.sortedByDescending { it.updatedAt } else of.sortedBy { it.n } }

    /** The tasks this one waits for: those that come first and are not done. One taken off the list holds nothing up. */
    fun waitsFor(task: RoomTask): List<Int> =
        if (task.state == RoomTaskState.Done) emptyList() else task.after.filter { n -> task(n)?.let { it.state != RoomTaskState.Done } ?: false }

    /** What a seat says it is changing now; null when nothing, or when its time has passed. */
    fun claim(handle: String, now: Long = System.currentTimeMillis()): RoomClaim? =
        claims.firstOrNull { it.handle == handle && it.until > now && it.paths.isNotEmpty() }
}

/** A room as the list has it. */
@Serializable
data class RoomSummary(
    val id: String,
    val name: String = "",
    val topic: String = "",
    val paused: Boolean = false,
    /** Per-channel Reduce Interruptions override (#5424): null follows Mac global default. */
    val quiet: Boolean? = null,
    val createdAt: Long = 0,
    /** Seats taken, the user's among them. */
    val members: Int = 1,
    val faces: List<Sitter> = emptyList(),
    val last: Last? = null,
    /** Messages after what the user has seen; `forYou`: one of them names the user. */
    val unread: Int = 0,
    val forYou: Boolean = false,
    /** The sessions have been talking among themselves this long (§7); null under the room's limit. */
    val rounds: Int? = null,
    /** How the room's work stands (§9). */
    val tasks: RoomTaskCounts = RoomTaskCounts(),
    /** How many things in it wait on the user (等你处理, `GET /rooms/attention`). */
    val attention: Int = 0,
    /** The dispatch desk (调度台): listed first. */
    val desk: Boolean = false,
    /** When it dissolves by itself (ms); null: it does not ([RoomLife]). */
    val endsAt: Long? = null,
    /** When the user pinned it to the top of the list (ms); null: not pinned. The service orders the list by it. */
    val pinnedAt: Long? = null,
    /** When its messages were cleared, and up to which (Clear Messages, user #4555); null: never. */
    val cleared: RoomCleared? = null,
) {
    val pinned: Boolean get() = pinnedAt != null

    @Serializable
    data class Last(val seq: Int = 0, val from: String = "", val text: String = "", val at: Long = 0)

    @Serializable
    data class Sitter(val handle: String = "", val face: RoomFace? = null)

    /** The list's second line: who said the last thing and what; the topic before anything was said. */
    val lastLine: String
        get() {
            val last = last ?: return topic.ifEmpty { "还没有消息" }
            val body = RoomText.singleLine(last.text)
            return if (body.isNotEmpty()) "${RoomYou.who(last.from)}: $body" else RoomYou.who(last.from)
        }
}

@Serializable
data class RoomList(val rooms: List<RoomSummary> = emptyList()) {
    /** Messages not seen yet, in all rooms: the tab's badge. */
    val unread: Int get() = rooms.sumOf { it.unread }

    /** What waits on the user in all rooms (等你处理). */
    val attention: Int get() = rooms.sumOf { it.attention }
}

/**
 * Who of those a message was for has read it: `2/3 已读`; `open`: where it is for those it has not reached; `why`: what
 * keeps it from one of them now ([RoomSeat.blockedSays]).
 */
data class RoomReaders(val read: List<String>, val unread: List<String>, val open: Map<String, RoomReceipt> = emptyMap(), val why: Map<String, String> = emptyMap()) {
    val total: Int get() = read.size + unread.size

    /** `2/3 已读`; `已读` when everyone has. */
    val word: String get() = if (unread.isEmpty()) "已读" else "${read.size}/$total 已读"

    /** One that can not be handed over. */
    val failed: Boolean get() = open.values.any { it == RoomReceipt.Ended }

    /** Each one by name, in a line: `@api 已读`, `@ios 未读 · Queued`; one that still waits says what for: `@web 未读 · 打不进去：输入框里有字`. */
    val lines: List<String>
        get() = read.map { "@$it 已读" } + unread.map { h ->
            val at = open[h]
            val waits = at == RoomReceipt.Sent || at == RoomReceipt.Queued
            "@$h 未读" + (at?.let { " · ${why[h]?.takeIf { waits } ?: it.word}" } ?: "")
        }
}

/** One thing in a room that waits on the user's hand (`GET /rooms/attention`, 等你处理). */
@Serializable
data class RoomAttentionItem(
    val room: String,
    val roomName: String = "",
    /** `trust`, `asks`, `permission`, `blocked`, `question`, `rounds`. */
    val kind: String = "",
    val handle: String? = null,
    val terminal: String? = null,
    /** Paired peer node id when the item belongs to a cross-node remote seat (#6229); null for local seats. */
    val nodeId: String? = null,
    val task: Int? = null,
    /** For one `blocked`: the topic whose status it is (user #837) — a tap opens it. */
    val topic: Int? = null,
    val seq: Int? = null,
    val text: String = "",
    val at: Long = 0,
) {
    /** What it is, in a line: `⚠ ios 等你确认权限`, `卡住：iOS 表单：等字段名`, `api 问你：…`, `会话间已聊 7 条`. */
    val line: String
        get() {
            val who = handle ?: ""
            val words = RoomText.singleLine(text)
            return when (kind) {
                "trust" -> "⚠ $who 问要不要信任这个文件夹"
                "asks" -> "⚠ $who 等你选：$words"
                "permission" -> "⚠ $who 等你确认权限"
                "blocked" -> "⚠ 卡住：$words"
                "question" -> "$who 问你：$words"
                "rounds" -> "会话间已聊 $words 条，没有你的参与"
                else -> words.ifEmpty { kind }
            }
        }

    /** Amber marks: it needs the user's hand now. */
    val urgent: Boolean get() = kind == "trust" || kind == "asks" || kind == "permission" || kind == "blocked"

    /** The member whose card it opens on (its screen asks, a permission); null: the room, the task, the message. */
    val card: String? get() = if (kind == "trust" || kind == "asks" || kind == "permission") handle else null

    /** Which one it is, across reads: the room, what, who, which task, which message. */
    val identity: String get() = "$room:$kind:${handle ?: ""}:${task ?: ""}:${seq ?: ""}"

    /** What a phone notification says: `等你处理：@ios 等你确认权限`. */
    val notice: String
        get() {
            var said = line.removePrefix("⚠ ")
            val who = handle
            if (!who.isNullOrEmpty() && said.startsWith("$who ")) said = "@$said"
            return "等你处理：$said"
        }
}

/**
 * What of 等你处理 is new since the last read, for a notification: nothing on the first read (what was there when the
 * app started is not news), then each item not seen before. One that went and comes back is new again.
 */
class RoomAttentionTracker {
    private var seen: Set<String>? = null

    fun fresh(items: List<RoomAttentionItem>): List<RoomAttentionItem> {
        val before = seen
        seen = items.map { it.identity }.toSet()
        if (before == null) return emptyList()
        return items.filter { it.identity !in before }
    }

    /** Another Mac: its first read is not news either. */
    fun reset() { seen = null }
}

@Serializable
data class RoomAttention(val items: List<RoomAttentionItem> = emptyList())

// MARK: - what the pages make of them

/** One line under a message: a seat it has not reached, and where it is. */
data class RoomReceiptLine(
    val handle: String,
    val tick: String,
    /** `Sent`, `Queued`, `Delivered`, `Ended` — or the seat's own state where that says why (`Reconnecting`, `Signed Out`). */
    val word: String,
    /** It can not be given at all. */
    val failed: Boolean,
) {
    companion object {
        /**
         * The lines for one message, in the order its seats sat down. Said only while it matters: a message everyone
         * has taken has none.
         */
        fun lines(message: RoomMessage, room: RoomDetail): List<RoomReceiptLine> {
            val of = room.receipts[message.seq] ?: return emptyList()
            val order = room.seats.map { it.handle }
            fun place(h: String) = order.indexOf(h).let { if (it < 0) Int.MAX_VALUE else it }
            return of.keys.sortedWith(compareBy<String> { place(it) }.thenBy { it }).map { handle ->
                val receipt = of.getValue(handle)
                val state = room.seat(handle)?.state
                var word = receipt.word
                // One that waits says what for; one that could not be handed over says why — the seat's state, in its word.
                if (receipt == RoomReceipt.Queued && state != null && state.holds) word = state.word
                if (receipt == RoomReceipt.Ended && state != null && state != SeatState.Idle && state != SeatState.Busy && state != SeatState.Waiting) word = state.word
                RoomReceiptLine(handle, receipt.tick, word, receipt == RoomReceipt.Ended)
            }
        }
    }
}

/**
 * The timeline's rows: a speaker's consecutive messages run together under one head; a reply, a new day and a long
 * pause start a new one.
 */
data class RoomRow(
    val message: RoomMessage,
    /** It goes on under the head of the one before: no face, no name. */
    val continues: Boolean,
    /** The first of its day: the day is written above it. */
    val newDay: Boolean,
    /** The message it answers, when the page has it. */
    val quoted: RoomMessage?,
    /** How many of the messages the page has answer it (user #554); with its topic's replies, its foot's count (user #724). */
    val answers: Int = 0,
) {
    companion object {
        /** Messages further apart than this do not run together. */
        const val gapMs: Long = 5 * 60_000

        fun day(at: Long, zone: ZoneId = ZoneId.systemDefault()): LocalDate = Instant.ofEpochMilli(at).atZone(zone).toLocalDate()

        /**
         * [task]: only the messages about that task of the list (its label tapped); null: all of them. [topics]: the room's
         * topics by the message each hangs from, for the answers' count.
         */
        fun rows(messages: List<RoomMessage>, zone: ZoneId = ZoneId.systemDefault(), task: Int? = null, topics: Map<Int, RoomTopicInfo> = emptyMap()): List<RoomRow> {
            val rows = ArrayList<RoomRow>(messages.size)
            // Answers said in the room (a topic's own replies are counted by the topic). A message without a topic does
            // not count them when they all sit straight under it: those say so themselves (the Mac's rule, user #669).
            // One with a topic counts them all, so its foot says what its panel shows (user #765).
            val answers = HashMap<Int, Int>()
            for (m in messages) m.replyTo?.let { if (m.topic != it) answers[it] = (answers[it] ?: 0) + 1 }
            messages.forEachIndexed { i, m ->
                val of = answers[m.seq] ?: return@forEachIndexed
                if ((topics[m.seq]?.replies ?: 0) > 0) return@forEachIndexed
                var adjacent = 0
                while (i + 1 + adjacent < messages.size && messages[i + 1 + adjacent].replyTo == m.seq) adjacent++
                if (adjacent == of) answers.remove(m.seq)
            }
            var before: RoomMessage? = null
            for (m in messages) {
                if (task != null && m.task != task) continue
                val b = before
                val newDay = b == null || day(b.at, zone) != day(m.at, zone)
                val continues = !newDay && m.replyTo == null && b?.from == m.from && b.task == m.task && m.at - (b?.at ?: m.at) < gapMs
                rows += RoomRow(m, continues, newDay, m.replyTo?.let { n -> messages.firstOrNull { it.seq == n } }, answers[m.seq] ?: 0)
                before = m
            }
            return rows
        }

        /**
         * A quoted message in one line (2026-11-24 design: 原文前 60 个字): its Markdown kept, to be drawn as Markdown;
         * the lines joined, cut at `most` characters. A `code` span cut in two is closed again.
         */
        fun quoteLine(text: String, most: Int = 60): String {
            val one = RoomText.singleLine(text).replace(Regex("^#{1,6}\\s+"), "").trim()
            if (one.codePointCount(0, one.length) <= most) return one
            var cut = one.substring(0, one.offsetByCodePoints(0, most)).trimEnd()
            if (cut.count { it == '`' } % 2 == 1) cut += "`"
            if (Regex("\\*\\*").findAll(cut).count() % 2 == 1) cut += "**"
            return "$cut…"
        }

        /** A quoted message in one line: no code marks, no `@names`. */
        fun quote(text: String): String =
            RoomText.pieces(text, null).mapNotNull { p -> when (p) { is RoomText.Piece.Text -> p.text; is RoomText.Piece.Code -> p.text; is RoomText.Piece.Mention -> null } }
                .joinToString("").replace("\n", " ").replace("  ", " ").trim()
    }
}

/** A message's text in pieces: plain words, `code` between backticks, and the `@names` that are seats of the room. */
object RoomText {
    private val lineBreaks = Regex("[\\r\\n]+")
    private val multiSpace = Regex(" {2,}")

    /**
     * Strips CommonMark fenced code block opening and closing delimiter lines (` ``` `, ` ```lang `, `~~~`, including
     * truncated/unclosed fences and a fence on line 1) while preserving code body lines and inline code spans such as
     * `` `code` `` or ```` ```ls``` ```` (#6460).
     */
    fun stripFences(text: String): String {
        if (!text.contains('`') && !text.contains('~')) return text
        val lines = text.replace("\r\n", "\n").replace("\r", "\n").split("\n")
        val out = ArrayList<String>(lines.size)
        var open: com.agentswitch.kit.feed.MarkdownFence? = null
        for (line in lines) {
            val current = open
            if (current != null) {
                if (current.closes(line)) {
                    open = null
                } else {
                    out += current.body(line)
                }
                continue
            }
            val opening = com.agentswitch.kit.feed.MarkdownFence.opening(line)
            if (opening != null) {
                open = opening
                continue
            }
            out += line
        }
        return out.joinToString("\n")
    }

    /** Strips fenced code delimiters line-by-line first, then flattens newlines for single-line previews (#6460). */
    fun singleLine(text: String): String =
        stripFences(text).replace(lineBreaks, " ").replace(multiSpace, " ").trim()

    /** A message folded in the timeline (user #280): more than `lines` lines, or more than 60 characters a line of them. */
    fun isLong(text: String, lines: Int = foldLines): Boolean {
        var n = 1
        for (c in text) if (c == '\n') { n += 1; if (n > lines) return true }
        return text.codePointCount(0, text.length) > lines * 60
    }

    /** How many lines a long message shows folded. */
    const val foldLines = 12

    sealed class Piece {
        data class Text(val text: String) : Piece()
        data class Code(val text: String) : Piece()

        /** A seat's handle (or `all`), without the `@`. */
        data class Mention(val name: String) : Piece()
    }

    private fun wordly(c: Int): Boolean = Character.isLetter(c) || Character.isDigit(c) || c == '_'.code

    /**
     * `handles`: the names that count, lower case; null: every `@name` does. As the service reads them: the `@` stands
     * at the start or after something that is not part of a word (an e-mail address is not a mention).
     */
    fun pieces(text: String, handles: Set<String>?): List<Piece> {
        val pieces = ArrayList<Piece>()
        val plain = StringBuilder()
        fun flush() { if (plain.isNotEmpty()) { pieces += Piece.Text(plain.toString()); plain.setLength(0) } }
        val chars = text.codePoints().toArray()
        fun str(from: Int, to: Int) = String(chars, from, to - from)
        val address = addresses(text, chars.size)
        var i = 0
        var before: Int? = null
        while (i < chars.size) {
            val c = chars[i]
            // In an address (a link's target, a bare URL; review #2576, #2578): no `@name`, no `code` — it stays whole.
            if (address[i]) {
                plain.appendCodePoint(c)
                before = c
                i++
                continue
            }
            if (c == '`'.code) {
                // CommonMark code span: a run of N backticks closes only with an exact run of N backticks on the same line
                // (so ```ls``` is one code span, not stray backticks; #6460).
                var openLen = 0
                while (i + openLen < chars.size && chars[i + openLen] == '`'.code) openLen++
                var j = i + openLen
                var close = -1
                while (j < chars.size && chars[j] != '\n'.code) {
                    if (chars[j] != '`'.code) { j++; continue }
                    var runLen = 0
                    while (j + runLen < chars.size && chars[j + runLen] == '`'.code) runLen++
                    if (runLen == openLen) { close = j; break }
                    j += runLen
                }
                if (close > i + openLen) {
                    var code = str(i + openLen, close)
                    if (code.length >= 2 && code.first() == ' ' && code.last() == ' ' && code.any { it != ' ' }) {
                        code = code.substring(1, code.length - 1)
                    }
                    flush()
                    pieces += Piece.Code(code)
                    before = '`'.code
                    i = close + openLen
                    continue
                }
                repeat(openLen) { plain.append('`') }
                before = '`'.code
                i += openLen
                continue
            }
            val b = before
            if (c == '@'.code && (b == null || (!wordly(b) && b != '@'.code && b != '.'.code && b != '-'.code)) && i + 1 < chars.size &&
                (Character.isLetter(chars[i + 1]) || Character.isDigit(chars[i + 1]))
            ) {
                var j = i + 1
                while (j < chars.size && (wordly(chars[j]) || chars[j] == '-'.code)) j++
                val name = str(i + 1, j).lowercase()
                if (handles?.contains(name) ?: true) {
                    flush()
                    pieces += Piece.Mention(name)
                    before = chars[j - 1]
                    i = j
                    continue
                }
            }
            plain.appendCodePoint(c)
            before = c
            i++
        }
        flush()
        return pieces
    }

    /**
     * For each code point of [text], whether it stands in an address: a link's target, an autolink, a bare address, as
     * the Markdown reads them (review #2614: a target with brackets in it, `www.`, an address right after a Chinese
     * letter).
     */
    private fun addresses(text: String, count: Int): BooleanArray {
        val inside = BooleanArray(count)
        if (!text.contains("](") && !text.contains("://") && !text.contains('<') && !text.contains("www.", ignoreCase = true)) return inside
        for (range in InlineParser.addresses(text)) {
            val from = text.codePointCount(0, range.first)
            val to = from + text.codePointCount(range.first, range.last + 1)
            for (k in from until minOf(to, count)) inside[k] = true
        }
        return inside
    }

    /** The names a room's messages may mention: its seats and `all`. */
    fun handles(seats: List<RoomSeat>): Set<String> = (seats.map { it.handle } + RoomSeat.all).toSet()
}

/** The `@name` being typed at the end of the reply box, and the seats it may become. */
object RoomMention {
    private fun namely(c: Char) = c.isLetterOrDigit() || c == '_' || c == '-'

    /**
     * What stands after the last `@` when the text ends in one being typed (`"看一下 @da"` → `"da"`, `"@"` → `""`);
     * null when it does not.
     */
    fun query(text: String): String? {
        val at = text.lastIndexOf('@')
        if (at < 0) return null
        if (at > 0) {
            val before = text[at - 1]
            if (before.isLetterOrDigit() || before == '_' || before == '@' || before == '.' || before == '-') return null
        }
        val typed = text.substring(at + 1)
        if (!typed.all(::namely)) return null
        return typed.lowercase()
    }

    /** The seats to offer: the sessions sitting whose name starts with what was typed, then `all` (the user's alone). */
    fun offers(query: String, seats: List<RoomSeat>): List<String> =
        (seats.filter { !it.isUser && it.here }.map { it.handle } + RoomSeat.all).filter { it.startsWith(query) }

    /** The text with the `@name` being typed made whole, a space after it. */
    fun complete(text: String, handle: String): String {
        if (query(text) == null) return text
        return "${text.substring(0, text.lastIndexOf('@'))}@$handle "
    }
}

/**
 * The name the user goes by in every room (user #591: "You" 要支持改名; the Mac's `Room.youName`): their seat's `name`,
 * kept from the last room read, since it is the same in all of them. The handle stays `you`: what was said and
 * addressed is kept under it, and `@you` still reaches them.
 */
object RoomYou {
    @Volatile var name: String? = null

    /** What is shown where "You" was. */
    val word: String get() = name?.takeIf { it.isNotBlank() } ?: "You"

    /** A member as its messages head it: the user by their name, a session by its handle. */
    fun who(handle: String): String = if (handle == RoomSeat.you) word else handle

    /** What `PATCH /rooms/:id/seats/you {name}` is sent: the name trimmed, or one space for none ("You" again). */
    fun sent(typed: String): String = typed.trim().ifEmpty { " " }
}

/**
 * A topic as the room shows it under the message it hangs from (user #568; the Mac's `RoomTopicInfo`): its replies,
 * the last one, who has spoken in it; closed with what it came to; who follows it and how far the user has read it.
 */
@Serializable
data class RoomTopicInfo(
    val replies: Int = 0,
    val last: Last? = null,
    val people: List<String> = emptyList(),
    val closed: Closed? = null,
    val followers: List<String> = emptyList(),
    val seen: Int? = null,
    /** The user follows it (user #782): said so, or began it or spoke in it and has not said otherwise; null from a service before. */
    val following: Boolean? = null,
    /** Its last replies (two), their words in one line. */
    val recent: List<Reply> = emptyList(),
    /** The answers to its first message said in the room, not in it. */
    val answers: Int = 0,
    /** Its first message in a line (f78060d4, user #833); null from a service before. */
    val title: String? = null,
) {
    @Serializable
    data class Last(val seq: Int = 0, val from: String = "", val at: Long = 0)

    /** One of its last replies, as the room shows it under the message it hangs from. */
    @Serializable
    data class Reply(val seq: Int = 0, val from: String = "", val text: String = "", val at: Long = 0, val files: Int = 0, val deleted: Boolean = false)

    @Serializable
    data class Closed(val at: Long = 0, val by: String = "", val text: String = "")

    /** Something in it the user has not read: its last reply is another's, after where the user read to. */
    val unseen: Boolean get() { val last = last ?: return false; return replies > 0 && last.from != RoomSeat.you && last.seq > (seen ?: 0) }

    /** The user follows it: its replies reach them (the service's word; one before it: said so). */
    val followed: Boolean get() = following ?: (RoomSeat.you in followers)

    /** `N 条新` is said: something unseen in one the user follows (user #782); a service before `following`: as it was. */
    val unseenFollowed: Boolean get() = unseen && (following ?: true)

    /** Followed, with something unread: the dot in the lists (the Mac's `news`). */
    val news: Boolean get() = unseenFollowed
}

/** A topic the user follows, wherever it is (`GET /rooms/topics`, the rooms list's 话题, user #782). */
@Serializable
data class RoomFollowedTopic(
    val room: String,
    val roomName: String = "",
    val n: Int,
    /** Its first message's words, in one line. */
    val title: String = "",
    /** With the answers to its first message said in the room. */
    val replies: Int = 0,
    val last: Last? = null,
    val unseen: Boolean = false,
    val closed: Boolean = false,
    /** Its last two replies, the older first (f78060d4); none from a service before. */
    val recent: List<RoomTopicInfo.Reply> = emptyList(),
    /** The task it is the talk of; read through [RoomTopicTask]. */
    val task: Task? = null,
    /**
     * The seats of who wrote its last replies, of who said its last thing and of its task's owner (c7ab29bb, user #2355):
     * handle, kind, face, the avatar chosen, and for the user [RoomSeat.name]. None from a service before.
     */
    val faces: List<RoomSeat> = emptyList(),
) {
    /** The seat `handle` sat in, as the list gives it; null: not given (a service before `faces`). */
    fun face(handle: String): RoomSeat? = faces.firstOrNull { it.handle == handle }

    @Serializable
    data class Last(val seq: Int = 0, val from: String = "", val at: Long = 0, val text: String = "")

    @Serializable
    data class Task(val n: Int = 0, val title: String = "", val state: String = "todo", val owner: String? = null)
}

@Serializable
data class RoomFollowedTopics(val topics: List<RoomFollowedTopic> = emptyList())

/** What the room's screen says of topics (phones.md; the Mac's RoomTopics), in one place. */
object RoomTopicWords {
    /** `5 条回复`. */
    fun replies(n: Int): String = "$n 条回复"

    /**
     * What a message's foot says (user #724: 回复和话题用同一个面板): its topic's replies and the answers to it said in
     * the room, together — counted, their people, the last of them; new only as the topic says. Null: neither.
     */
    fun foot(info: RoomTopicInfo?, answers: List<RoomMessage>): RoomTopicInfo? {
        val replies = (info?.replies ?: 0) + answers.size
        if (replies == 0) return null
        val lastAnswer = answers.maxByOrNull { it.seq }?.let { RoomTopicInfo.Last(it.seq, it.from, it.at) }
        val last = listOfNotNull(info?.last?.takeIf { info.replies > 0 }, lastAnswer).maxByOrNull { it.seq }
        return (info ?: RoomTopicInfo()).copy(replies = replies, last = last, people = (info?.people.orEmpty() + answers.map { it.from }).distinct())
    }

    /** The foot's last words: `最后 @daemon · 16:15` (the user: `最后 Ada · …`); `time` writes the time as the page does. */
    fun last(info: RoomTopicInfo, time: (Long) -> String): String? = info.last?.takeIf { info.replies > 0 }?.let { "最后 ${if (it.from == RoomSeat.you) RoomYou.word else "@" + it.from} · ${time(it.at)}" }

    /** A reply's words under the message (user #782): its line, `[文件]` for files alone, `（已删除）`. */
    fun recent(r: RoomTopicInfo.Reply): String = when {
        r.deleted -> "（已删除）"
        r.text.isNotBlank() -> r.text
        r.files > 0 -> "[文件]"
        else -> ""
    }

    /**
     * The topic a message's 话题 opens (user #782): its own when it has one; else, up its replyTo, the first message it
     * answers — as far as the page has them.
     */
    fun root(seq: Int, topics: Map<Int, RoomTopicInfo>, message: (Int) -> RoomMessage?): Int {
        if (topics.containsKey(seq)) return seq
        var at = message(seq) ?: return seq
        val passed = HashSet<Int>()
        while (passed.add(at.seq)) {
            val up = at.replyTo?.let(message) ?: break
            at = up
        }
        return at.seq
    }

    /** A followed topic's last words in the list: `@daemon：好了` (the user: `Ada：…`). */
    fun followedLast(t: RoomFollowedTopic): String? = t.last?.takeIf { it.text.isNotBlank() }?.let { "${if (it.from == RoomSeat.you) RoomYou.word else "@" + it.from}：${it.text}" }

    /** A closed topic folded into one line of the room's talk: `✓ 结论 · 6 条回复 · 已结`. */
    fun closedLine(info: RoomTopicInfo): String {
        val said = info.closed?.text?.trim().orEmpty()
        return listOfNotNull(if (said.isEmpty()) "✓" else "✓ $said", if (info.replies > 0) replies(info.replies) else null, "已结").joinToString(" · ")
    }

    /** Above a message sent from a topic to the room too: `回复了话题「首页登录后…」`. `root`: the message it hangs from, when the page has it. */
    fun fromTopic(n: Int, root: RoomMessage?): String {
        val head = root?.takeIf { !it.deleted }?.text?.let { RoomRow.quoteLine(it, 24) }?.ifEmpty { null }
        return "回复了话题「${head ?: "#$n"}」"
    }
}
