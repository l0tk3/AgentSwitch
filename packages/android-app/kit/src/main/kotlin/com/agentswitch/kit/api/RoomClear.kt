package com.agentswitch.kit.api

import com.agentswitch.kit.support.KitJson
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** A room's last clearing, as the service writes it: when, and up to which message. */
@Serializable
data class RoomCleared(val at: Long = 0, val seq: Int = 0)

/**
 * Clear Messages (user #4555): `POST /rooms/:id/clear` takes away all that was said in a room, its topics too; the
 * members, tasks, notes and files stay, and the numbers go on from where they were. Which messages are gone is the
 * service's to say (`cleared.seq`: up to that number), never told from numbers grown smaller: the room may have been
 * cleared from another device, and more said in it since. The Mac's `RoomClear`, in its words.
 */
object RoomClear {
    /** The service's refusal of an answer to message [n], cleared meanwhile: 「你回复的 #N 已随群消息一起清空。…」, a 409. */
    fun refusesQuote(n: Int?, why: String?): Boolean =
        n != null && why != null && "你回复的 #$n " in why && "清空" in why

    const val says = "群里的消息和话题都会删掉，找不回来；还没送到成员手里的消息也不再送。成员、任务、笔记和共享文件都留着。成员看过的内容，它们自己的会话里还记得。\n\n想留一份，先点 Export First… 导出。"

    fun question(name: String): String = "清空“$name”的消息？"

    /** Whether message `n` was taken away by a clearing up to `cleared`; null: never cleared. */
    fun gone(n: Int?, cleared: Int?): Boolean = n != null && cleared != null && n <= cleared

    @Serializable private class Head(val room: Of = Of()) { @Serializable class Of(val cleared: RoomCleared? = null) }

    /** How far a room's own answer (`GET /rooms/:id`), as the Mac sent it, says it was cleared; -1: never. */
    internal fun upTo(room: ByteArray): Int = KitJson.decodeFromString(Head.serializer(), String(room, Charsets.UTF_8)).room.cleared?.seq ?: -1

    /** `GET /rooms` as the Mac sent it, without the last words and counts of a room read before it was cleared ([floors]). */
    internal fun inList(list: ByteArray, floors: Map<String, Int>): ByteArray {
        val whole = KitJson.parseToJsonElement(String(list, Charsets.UTF_8)).jsonObject
        var changed = false
        val rooms = whole["rooms"]?.jsonArray?.map { element ->
            val room = element.jsonObject
            val floor = floors[room["id"]?.jsonPrimitive?.contentOrNull] ?: return@map element
            val known = (room["cleared"] as? JsonObject)?.get("seq")?.jsonPrimitive?.intOrNull ?: -1
            if (known >= floor) return@map element
            changed = true
            val last = (room["last"] as? JsonObject)?.get("seq")?.jsonPrimitive?.intOrNull
            JsonObject(
                (if (last != null && last > floor) room.toMap() else room - "last" - "unread" - "forYou") +
                    ("cleared" to JsonObject(mapOf("at" to JsonPrimitive(0), "seq" to JsonPrimitive(floor)))),
            )
        }
        return if (!changed || rooms == null) list else JsonObject(whole + ("rooms" to JsonArray(rooms))).toString().toByteArray()
    }
}

/** The list once [room]'s messages up to [upTo] were cleared: its last words and counts gone, until it is read again. */
fun RoomList.clearedUpTo(room: String, upTo: Int): RoomList = copy(rooms = rooms.map { r ->
    if (r.id != room || (r.cleared?.seq ?: -1) >= upTo) r
    else if (r.last != null && r.last.seq > upTo) r.copy(cleared = RoomCleared(0, upTo))
    else r.copy(cleared = RoomCleared(0, upTo), last = null, unread = 0, forYou = false)
})

/** What the user does to a room's messages at once, each asked for once until it is answered. */
enum class RoomDeedKind {
    Clear, Delete, Tell, Recall;

    /** Its button (the same words as on one message). */
    val word: String
        get() = when (this) {
            Clear -> "Clear Messages"
            Delete -> "删除"
            Tell -> "删除并告诉成员"
            Recall -> "撤回并退回成员"
        }

    private val undone: String
        get() = when (this) {
            Clear -> "没有清空"
            Delete, Tell -> "没有删除"
            Recall -> "没有撤回"
        }

    /** What is said while it goes on. */
    fun going(count: Int): String = when (this) {
        Clear -> "正在清空消息…"
        Delete, Tell -> "正在删除 $count 条消息…"
        Recall -> "正在撤回 $count 条消息，成员一个一个退回，可能要几十秒…"
    }

    /**
     * How far the room was cleared by another since the user was asked: a clearing's own 409 says so (lead #4640), and
     * nothing else is taken for it — what goes by it does not come back (review #4651).
     */
    fun clearedSince(error: Exception): RoomCleared? =
        (error as? APIError.Http)?.takeIf { this == Clear && it.status == 409 }?.cleared

    /**
     * Why it was not done. A service without the route answers 404 with nothing or `not found`. No answer to one that
     * left the phone is not said to have failed: the Mac may have done it, or be doing it.
     */
    fun why(error: Exception): String = when {
        // Cleared already, by another: what the service says of it is all there is to say.
        clearedSince(error) != null -> error.message.orEmpty()
        error is APIError.Http && error.status == 404 && (error.detail.isBlank() || error.detail.equals("not found", ignoreCase = true)) ->
            "$undone：这个群所在那台 Mac 的服务版本较旧，请先更新"
        error is APIError.Http && (error.status < 500 || error.status == 503) -> "$undone：${error.message}"
        error is APIError.Transport && error.unsent -> "$undone：${error.message}"
        error is APIError.Unreachable || error is APIError.Unauthorized || error is APIError.PinMismatch -> "$undone：${error.message}"
        this == Clear -> "没有收到确认，消息可能已经清空，请看一眼群里还有没有"
        this == Recall -> "没有收到确认，消息可能已经删掉，成员可能还在退回，请先看一眼群里再决定要不要再撤回"
        else -> "没有收到确认，消息可能已经删掉，请看一眼群里还有没有"
    }
}

/** What a 撤回 came to: the members taken back, and those that could not be (one that had only sent it is not told so). */
data class RoomRecalled(val back: List<String> = emptyList(), val missed: List<RoomRecallMiss> = emptyList()) {
    /** In a line or two; null: nobody had to go back. */
    val says: String?
        get() = listOfNotNull(
            if (back.isEmpty()) null else "已退回：" + back.joinToString("、") { "@$it" },
            if (missed.isEmpty()) null else "这些成员没能退回：" + missed.joinToString("；") { "@${it.handle}：${it.why}" },
        ).ifEmpty { null }?.joinToString("\n")
}

/** Several of a room's messages chosen (user #4561): what may be done with them, and what the user is asked first. */
object RoomPicks {
    /** The most taken back at once; and deleted, by a service from before [roomNumbers]. */
    const val most = 200

    /** The most deleted at once, and the most numbers given, by a service with [roomNumbers] (user #4742). */
    const val mostDeleted = 5000

    /** Why the button is off with more than [most] chosen. */
    const val tooManyToRecall = "超过 $most 条不能撤回，只能删除"

    /** One that can be chosen: not deleted. */
    fun can(m: RoomMessage): Boolean = !m.deleted

    /**
     * [back]: who a recall of them takes back ([takenBack]): one nobody was named in may have been read all the same.
     * [unread]: how many more are chosen by their numbers alone, not on the phone: whom they reached is not known here.
     */
    fun offers(kind: RoomDeedKind, messages: List<RoomMessage>, back: List<String>, unread: Int = 0): Boolean = when (kind) {
        RoomDeedKind.Clear -> false
        RoomDeedKind.Delete -> messages.size + unread > 0
        RoomDeedKind.Tell -> unread > 0 || messages.any { m -> m.to.any { it != RoomSeat.you } }
        RoomDeedKind.Recall -> messages.size + unread <= most && (unread > 0 || back.isNotEmpty())
    }

    /** Where `选到这里` takes the choice to: that message, and whether it is above the first chosen. */
    data class Reach(val seq: Int, val up: Boolean)

    /**
     * `选到这里` (user #4742): offered once the first chosen ([first]) is out of sight, for the message at the far edge
     * of what is seen. [seen]: the numbers in sight, oldest first; [whole]: those of them wholly so that can be chosen.
     */
    fun reach(first: Int?, seen: List<Int>, whole: List<Int>, chosen: Set<Int>): Reach? {
        if (first == null || seen.isEmpty() || first in seen.first()..seen.last()) return null
        val up = first > seen.last()
        val to = (if (up) whole.firstOrNull() else whole.lastOrNull()) ?: return null
        return if (to in chosen) null else Reach(to, up)
    }

    /** Agents whose session can be rewound by the daemon (`grok` cannot; local `agy` enabled per `#6813`/`#7019`). */
    fun canRewind(agent: String?): Boolean = agent.isNullOrEmpty() || agent.lowercase() != "grok"

    /** Whether a room seat supports rewinding in place: local non-`grok` seats only (cross-node remote seats excluded per `#6834`). */
    fun canRewind(seat: RoomSeat): Boolean = !seat.isRemote && seat.nodeId.isNullOrBlank() && canRewind(seat.card?.agent)

    /**
     * The members seated that recalling [messages] takes back, by the service's rule: who sent one, whom one has reached
     * (not one still on its way, which is withdrawn), who read one by itself — excluding remote and non-rewindable seats.
     * In the order of the room's seats.
     */
    fun takenBack(detail: RoomDetail, messages: List<RoomMessage>): List<String> {
        val who = HashSet<String>()
        for (m in messages) {
            if (m.deleted) continue
            val waiting = detail.receipts[m.seq].orEmpty().filterValues { it == RoomReceipt.Sent || it == RoomReceipt.Queued }.keys
            who += m.from
            who += m.to.filter { it !in waiting }
            who += detail.reads[m.seq.toString()].orEmpty()
        }
        return detail.sessions.filter { canRewind(it) }.map { it.handle }.filter { it in who }
    }

    private fun names(who: List<String>): String = who.joinToString("、") { "@$it" }

    /** Who goes back, said in the box that asks about one message too; null: nobody. */
    fun goBack(who: List<String>): String? = if (who.isEmpty()) null else "会退回：${names(who)}。"

    /**
     * [left]: how many earlier ones 全选 could not take, while the choice is still that one (lead #4811). [unread]: how many of the
     * [count] are not on the phone: whom they reached is not among [who].
     */
    fun asks(kind: RoomDeedKind, count: Int, who: List<String>, left: Int = 0, unread: Int = 0): String {
        val stay = if (left > 0) "\n\n一次最多 $mostDeleted 条，只选了最新的；更早的 $left 条没有选上，这次不会删，删完可以再选。" else ""
        val gone = "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到"
        return when (kind) {
            RoomDeedKind.Clear -> RoomClear.says
            RoomDeedKind.Delete -> "删除选中的 $count 条？$gone；已经收到的成员看过了，删不掉它记得的内容。" + stay
            RoomDeedKind.Tell -> "删除选中的 $count 条？$gone；已经收到的成员会收到一句，让它忽略这些消息。" + stay
            RoomDeedKind.Recall -> "撤回选中的 $count 条？先全部删掉，" +
                (if (who.isEmpty() && unread == 0) "没有成员需要退回。"
                else "再让 ${if (who.isEmpty()) "说过或收到它们的成员" else names(who)} 一个一个退回：每个只退一次，退到它最早碰到其中一条之前，之后没选中的消息会重新送给它。只退对话，它改过的文件不动；退不回的，看过这些消息的会收到一句让它忽略。可能要几十秒。" +
                    (if (unread > 0 && who.isNotEmpty()) "其中 $unread 条没加载到手机上，说过或收到它们的成员也会退回。" else ""))
        }
    }
}

/**
 * All that was said in the room taken away; what the service says of the clearing (null: nothing had been said). [after]:
 * how far it was cleared when the user was asked, 0 for never. Cleared elsewhere since, even while this is on its way,
 * nothing goes: a 409 with how far it is now (lead #4640). A service from before that does not look at it.
 */
suspend fun AgentSwitchAPI.clearRoom(room: String, after: Int): RoomCleared? =
    perform("POST", listOf("rooms", room, "clear"), emptyList(), com.agentswitch.kit.support.KitJson.encodeToString(ClearBody.serializer(), ClearBody(after)).toByteArray(), ClearReply.serializer(), timeout = kotlin.time.Duration.parse("60s")).cleared

/** Several messages deleted at once, all or none (user #4561); `tell`: those who had them are told to leave them aside. */
suspend fun AgentSwitchAPI.deleteRoomMessages(room: String, seqs: List<Int>, tell: Boolean = false): RoomMessageDeleted =
    perform("POST", listOf("rooms", room, "messages", "delete"), emptyList(),
        com.agentswitch.kit.support.KitJson.encodeToString(DeleteManyBody.serializer(), DeleteManyBody(seqs, tell = if (tell) true else null)).toByteArray(),
        // Thousands are written one by one there.
        RoomMessageDeleted.serializer(), timeout = kotlin.time.Duration.parse("60s"))

/** [seqs]: the numbers, oldest first, no deleted one among them; [total] more than there are of them: the newest are given. */
@Serializable data class RoomNumbers(val seqs: List<Int> = emptyList(), val total: Int = 0)

/**
 * The numbers alone, to choose what is not on the phone (user #4742): one member's ([from]), or the room's own talk
 * ([main]), between [after] and [before], neither among them. Null: a service from before it. [member]: which one is
 * meant by [from] ([RoomSeat.member]); [anotherNow] when the name is not that one's any more (review #4763).
 */
suspend fun AgentSwitchAPI.roomNumbers(room: String, from: String? = null, member: String? = null, main: Boolean = false, after: Int? = null, before: Int? = null): RoomNumbers? = try {
    get(listOf("rooms", room, "messages", "numbers"), RoomNumbers.serializer(), listOfNotNull(
        from?.let { URLQueryItem("from", it) },
        member?.let { URLQueryItem("member", it) },
        if (main) URLQueryItem("main", "1") else null,
        after?.let { URLQueryItem("after", it.toString()) },
        before?.let { URLQueryItem("before", it.toString()) },
    ), alone = true)
} catch (e: APIError.Http) {
    if (e.status == 403 || (e.status == 404 && (e.detail.isBlank() || e.detail.equals("not found", ignoreCase = true)))) null else throw e
}

/** The Mac's no to a member's messages or numbers: its name was changed, or is another's now (lead #4766). */
val Exception.anotherNow: Boolean get() = this is APIError.Http && status == 409

/**
 * One member's messages (user #4742), said in topics too: the newest [limit], or those before [before]; oldest first.
 * [member] as in [roomNumbers]; a service from before it does not look at it. Without the deleted ones, a page of those
 * that stand (`live`, user #4907); a service from before that gives them all the same, counted among [limit].
 */
suspend fun AgentSwitchAPI.roomMessagesOf(from: String, room: String, member: String? = null, before: Int? = null, limit: Int): List<RoomMessage> =
    get(listOf("rooms", room, "messages"), RoomMessagePage.serializer(), listOfNotNull(
        URLQueryItem("from", from), member?.let { URLQueryItem("member", it) }, before?.let { URLQueryItem("before", it.toString()) }, URLQueryItem("limit", limit.toString()), URLQueryItem("live", "1"),
    ), alone = true).messages.sortedBy { it.seq }

@Serializable private class ClearBody(val after: Int)
@Serializable private class ClearReply(val cleared: RoomCleared? = null)
@Serializable internal class DeleteManyBody(val seqs: List<Int>, val tell: Boolean? = null, val rewind: Boolean? = null)
