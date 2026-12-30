package com.agentswitch.android.rooms

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.runtime.Stable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.SquareIconButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.framed
import com.agentswitch.android.design.grounded
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.files.MoreGlyph
import com.agentswitch.android.terminals.LookGlyph
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.android.WhileStarted
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.RoomOutgoing
import com.agentswitch.kit.api.RoomRefs
import com.agentswitch.kit.api.RoomRow
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomMention
import com.agentswitch.kit.api.RoomMentions
import com.agentswitch.kit.api.RoomText
import com.agentswitch.kit.api.RoomTopicInfo
import com.agentswitch.kit.api.RoomTopicWords
import com.agentswitch.kit.api.markTopic
import com.agentswitch.kit.api.say
import com.agentswitch.kit.api.roomMessages
import com.agentswitch.kit.api.topicMessages
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

// Topics (user #568; the Mac's 04a200ef, room-files topic-design/phones.md): a message's talk hangs from it — its foot
// under it in the room, its page with the message first and the replies under it, answered there and sent to the room
// too only when asked; followed, closed with what it came to (then one line in the room) and opened again.

/**
 * Under a message with replies in its topic: optional recent replies and the topic summary inside one card
 * (aligned with iOS `RoomTopicFoot`): who is in it, `N 条回复`, `新` when unread, the last reply time.
 */
@Composable
internal fun TopicFoot(
    info: RoomTopicInfo,
    detail: RoomDetail,
    new: Boolean = info.unseenFollowed,
    recent: List<RoomTopicInfo.Reply> = emptyList(),
    open: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val handles = remember(detail.seats) { RoomText.handles(detail.seats) }
    val others = info.people.filter { it != RoomSeat.you }
    val faces = (if (others.isEmpty()) info.people else others).take(4)
    val cardMod = if (classic) {
        Modifier.padding(top = 4.dp)
            .background(Theme.raised.copy(alpha = 0.7f), RoundedCornerShape(9.dp))
    } else {
        Modifier.padding(top = 4.dp)
            .background(Theme.raised)
            .border(1.dp, Theme.line)
    }
    Column(
        cardMod
            .clickable(role = Role.Button, onClickLabel = "打开话题", onClick = open)
            .padding(horizontal = 9.dp, vertical = 6.dp)
            .semantics { contentDescription = "话题，${RoomTopicWords.replies(info.replies)}" + if (new) "，有新回复" else "" },
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        for (r in recent.takeLast(2)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                RoomAvatarView(detail.seat(r.from), handle = r.from, you = r.from == RoomSeat.you, side = 16.dp)
                Text(RoomWords.who(r.from), color = Theme.secondaryInk, style = plain(12, FontWeight.SemiBold), maxLines = 1)
                val words = RoomTopicWords.recent(r)
                Text(
                    if (r.deleted || r.text.isBlank()) androidx.compose.ui.text.AnnotatedString(words)
                    else RoomWords.preview(words, classic, Theme.ink, Theme.base, Theme.signal, Theme.code, handles = handles),
                    Modifier.weight(1f, fill = false),
                    color = if (r.deleted) Theme.inkDim else Theme.ink, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
            Row(horizontalArrangement = Arrangement.spacedBy((-5).dp)) {
                for (h in faces) {
                    Box(if (classic) Modifier.border(1.5.dp, Theme.panel, CircleShape) else Modifier) {
                        RoomAvatarView(detail.seat(h), handle = h, you = h == RoomSeat.you, side = 18.dp, santaHat = false)
                    }
                }
            }
            Text(RoomTopicWords.replies(info.replies), color = Theme.signal, style = plain(13, FontWeight.SemiBold), maxLines = 1)
            if (new) Text(
                "新",
                Modifier.background(Theme.signal, if (classic) CircleShape else RoundedCornerShape(0.dp)).padding(horizontal = 5.dp, vertical = 1.dp),
                color = Theme.onFill, style = plain(11, FontWeight.Bold), maxLines = 1,
            )
            RoomTopicWords.last(info, RoomWords::time)?.let {
                Text(it, Modifier.weight(1f, fill = false), color = Theme.inkDim, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            if (classic) Text("›", color = Theme.inkDim, style = plain(15))
            else PixelIconView(PixelIcon.chevronRight, tier = PixelIcon.Tier.Micro, color = Theme.inkDim)
        }
    }
}

/**
 * A closed topic folded into one green-tinted line of the room's talk (aligned with iOS `RoomTopicClosedLine`):
 * green `✓`, root author's avatar, conclusion, `N 条回复 · 已结`, chevron; a tap opens it.
 */
@Composable
internal fun TopicClosedLine(root: RoomMessage, info: RoomTopicInfo, detail: RoomDetail, open: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val handles = remember(detail.seats) { RoomText.handles(detail.seats) }
    val conclusion = info.closed?.text?.trim().orEmpty().ifEmpty { RoomRow.quoteLine(root.text, 40) }
    val tail = listOfNotNull(if (info.replies > 0) RoomTopicWords.replies(info.replies) else null, "已结").joinToString(" · ")
    val tint = Theme.done.copy(alpha = if (classic) 0.08f else 0.10f)
    val bg = if (classic) Modifier.background(tint, RoundedCornerShape(9.dp)) else Modifier.background(tint)
    Row(
        Modifier.fillMaxWidth().padding(start = 14.dp, end = 14.dp, top = 8.dp, bottom = 2.dp)
            .then(bg)
            .clickable(role = Role.Button, onClickLabel = "打开话题", onClick = open)
            .padding(horizontal = 10.dp, vertical = 7.dp)
            .semantics { contentDescription = "已结的话题：$conclusion，${RoomTopicWords.replies(info.replies)}" },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        LookGlyph("✓", LookSymbol.CheckCircleFill, color = Theme.done, size = 13)
        RoomAvatarView(detail.seat(root.from), handle = root.from, you = root.from == RoomSeat.you, side = 16.dp)
        Text(
            RoomWords.preview(conclusion, classic, Theme.ink, Theme.base, Theme.signal, Theme.code, handles = handles),
            Modifier.weight(1f), color = Theme.ink, style = plain(13), maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
        Text(tail, color = Theme.inkDim, style = plain(12), maxLines = 1)
        if (classic) Text("›", color = Theme.inkDim, style = plain(15))
        else PixelIconView(PixelIcon.chevronRight, tier = PixelIcon.Tier.Micro, color = Theme.inkDim)
    }
}

/** Above a reply sent from a topic to the room too (phones.md §4): `↪ 回复了话题「…」`; a tap opens the topic. */
@Composable
internal fun TopicFromLine(n: Int, root: RoomMessage?, open: () -> Unit) {
    val classic = LocalLook.current.isClassic
    Text(
        RoomWords.preview("↪ " + RoomTopicWords.fromTopic(n, root), classic, Theme.inkDim, Theme.base, Theme.signal, Theme.code),
        Modifier.fillMaxWidth().padding(start = 36.dp, bottom = 2.dp).clickable(role = Role.Button, onClickLabel = "打开话题", onClick = open),
        color = Theme.inkDim, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
    )
}

/** One topic's page: its messages as the Mac gives them, the box to answer in it, and what the user does to it. */
@Stable
class RoomTopicModel(val room: RoomPageModel, val n: Int, at: Int? = null) : RoomWriting {
    /**
     * The message it hangs from first, then its replies; null before the first read, and again once names in the room go
     * by other members ([RoomPageModel.round]): those read before have the names of then.
     */
    var messages: List<RoomMessage>?
        get() = had?.takeIf { it.first == room.round }?.second
        private set(value) { had = value?.let { room.round to it } }
    private var had: Pair<Int, List<RoomMessage>>? by mutableStateOf(null)
    override var error: String? by mutableStateOf(null)
    override val roomId: String get() = room.id

    /**
     * What is written in the topic's box, and the pictures and files waiting to go with it, as the room's (user #3113);
     * kept by the room's page, so they are still there when the topic is opened again (lead #3171).
     */
    private val sayHere: (String) -> Unit = { error = it }
    private val box = room.topicBox(n, sayHere)

    /** The page is gone: the box kept for the topic lets go of this model (review #3256). */
    fun leave() = room.letGoOf(n, sayHere)
    override val writing: RoomDraft get() = box.writing
    var draft: String
        get() = writing.text
        set(value) { writing.text = value }

    /** 同时发送到群: the reply stands in the room's talk too. Off by default (README A); kept with the box. */
    var alsoRoom: Boolean
        get() = box.alsoRoom
        set(value) { box.alsoRoom = value }

    /** Writing what it came to, before it is closed. */
    var closing: Boolean by mutableStateOf(false)
    var conclusion: String by mutableStateOf("")

    /** The topic's last reply when it was read: read again when another came. */
    private var readAt = -1
    private var seenSent = 0

    /**
     * The user's own replies the Mac took here (its answer, or the room's read that held one), each with its turn: a read
     * of the topic that went out before one does not hold it, and it is put into what that read brings, by seq — before
     * the first read too. A read that went out after it says what it is (changed, deleted), and it is let go (review
     * #3037, #3039).
     */
    private val tookHere = ArrayList<Pair<Long, RoomMessage>>()
    private var tookTurns = 0L

    val info: RoomTopicInfo? get() = room.detail?.topic(n)

    /** A message of it to bring into sight, once it is among [messages]. */
    var focus: Int? by mutableStateOf(at?.takeIf { it != n })

    /** Why the message it was opened at is not shown, to be said. */
    var told: String? by mutableStateOf(null)

    /** Of a long topic, the part with this message is what the page has; null: its latest. */
    private var around: Int? = focus

    /** Counts the messages asked for here and the replies sent: what was read for one before another is let go. */
    private var asks = 0

    /** Counts the messages asked for here alone: a read that went out before one neither replaces nor fails what it brought. */
    private var jumps = 0

    /** What asking for a message here came to. */
    enum class Brought { Here, Deleted, Elsewhere, Failed, Late }

    /** Message `seq` brought into sight when it is of this topic, the part of it with that message read if need be. */
    suspend fun bring(api: AgentSwitchAPI?, seq: Int): Brought {
        asks += 1
        jumps += 1
        val ask = asks
        val round = room.round
        messages?.firstOrNull { it.seq == seq }?.let { m ->
            if (m.deleted) return Brought.Deleted
            focus = seq
            return Brought.Here
        }
        if (api == null) return Brought.Elsewhere
        val part = try {
            part(api, seq)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            return if (ask == asks) Brought.Failed else Brought.Late
        }
        if (ask != asks || round != room.round || room.past || room.goneNow(n)) return Brought.Late
        if (part == null) return Brought.Elsewhere
        room.heardOf(part)
        // Nothing to show there: the page stays where it is.
        if (part.any { it.seq == seq && it.deleted }) return Brought.Deleted
        focus = seq
        around = seq
        messages = part
        return Brought.Here
    }

    /** The part of the topic with message `seq`, under the one it hangs from; null when that is not of this topic. */
    private suspend fun part(api: AgentSwitchAPI, seq: Int): List<RoomMessage>? {
        val read = api.topicMessages(room.id, n, around = seq)
        if (read.none { it.seq == seq }) return null
        val root = if (read.none { it.seq == n }) messages?.firstOrNull { it.seq == n } ?: room.message(n)
            // Further up than the room's page has read.
            ?: api.roomMessages(room.id, before = n + 1, limit = 1).messages.firstOrNull { it.seq == n } else null
        return listOfNotNull(root) + read
    }

    suspend fun load(api: AgentSwitchAPI?, demo: List<RoomMessage>? = null, force: Boolean = false) {
        if (api == null) { if (messages == null) messages = demo ?: room.message(n)?.let { listOf(it) }; return }
        if (room.past) return
        // Read again when its topic has a new reply, or the room a new answer to it (user #724: both are in it).
        val last = maxOf(info?.last?.seq ?: 0, room.allMessages.lastOrNull { it.replyTo == n }?.seq ?: 0)
        if (force || messages == null || last != readAt) {
            val ask = asks
            val jump = jumps
            val round = room.round
            try {
                val at = around
                if (at != null) {
                    val part = part(api, at)
                    if (room.past || room.goneNow(n)) return
                    part?.let(room::heardOf)
                    // Another asked for, or a reply sent, meanwhile: read again at the next turn.
                    if (ask != asks || round != room.round) { readAt = -1; return }
                    val deleted = part?.any { it.seq == at && it.deleted } == true
                    // Deleted while it is read around: the page stays; opened at one deleted, there is nothing to go to.
                    if (deleted) focus = null
                    if (part != null && !(deleted && messages == null)) {
                        messages = part
                        readAt = last
                        error = null
                        return seen(api)
                    }
                    // Not of this topic, or gone: its latest, and said so.
                    around = null
                    focus = null
                    told = if (deleted) "#$at 已删除" else "话题里找不到 #$at"
                }
                val asked = tookTurns
                val read = api.topicMessages(room.id, n)
                // Another Mac by now, whose sent messages these say nothing of (review #4613); or cleared meanwhile.
                if (room.past || room.goneNow(n)) return
                room.heardOf(read)
                // A message asked for meanwhile: what the page has for it stays (review #4247), read again at the next turn.
                if (jump != jumps || round != room.round) { readAt = -1; return }
                // Taken before this read went out: it says what they are. Taken meanwhile: not in it yet, so put in.
                tookHere.removeAll { it.first <= asked }
                val meanwhile = tookHere.map { it.second }.filter { m -> read.none { it.seq == m.seq } }
                // The Mac gives the last of a long topic: what the page had above them, joined on to them, stays, as one
                // brought into sight there would go with each new reply.
                val first = read.firstOrNull { it.seq != n }?.seq
                val had = messages.orEmpty().filter { it.seq != n }
                val above = if (first != null && had.any { it.seq == first }) had.filter { it.seq < first } else emptyList()
                messages = if (meanwhile.isEmpty() && above.isEmpty()) read else (read + above + meanwhile).sortedBy { it.seq }
                readAt = last
                error = null
                // One still Sending… that the Mac had all along (its answer lost): it is the message now.
                room.outbox?.seen(room.id, read)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Of the page as it was before another message was asked for: not said over that one.
                if (jump != jumps || round != room.round) readAt = -1 else error = e.message ?: e.javaClass.simpleName
                return
            }
        }
        seen(api)
    }

    /** Opened, it is read to its last message (phones.md §2). */
    private suspend fun seen(api: AgentSwitchAPI) {
        val newest = messages?.lastOrNull()?.seq ?: return
        if (newest > (info?.seen ?: 0) && newest > seenSent) {
            val before = seenSent
            seenSent = newest
            // Stopped on the way (the app behind or locked): said again when the topic is seen again.
            try { api.markTopic(room.id, n, seen = newest); room.refresh(api) } catch (e: CancellationException) { seenSent = before; throw e } catch (_: Exception) { }
        }
    }

    /**
     * The reply goes (user #2488; batch2-send.md): the box is emptied at once and the reply stands at the end of the
     * topic, Sending… until the Mac has it ([RoomsStore.outbox]), which puts its pictures into the room's shared folder
     * first, as the room's (user #3113).
     */
    fun send(store: RoomsStore, api: AgentSwitchAPI?) {
        if (api == null) return
        if (room.elsewhere()) { error = room.error; return }
        val (text, going) = writing.take() ?: return
        store.say(RoomOutgoing(cid = RoomOutgoing.newCid(), room = room.id, text = text, topic = n, alsoRoom = alsoRoom, attachments = going.size), going)
        alsoRoom = false
        error = null
        // Said at the topic's end: its latest is read.
        asks += 1
        if (around != null) { around = null; readAt = -1 }
    }

    /**
     * One the user sent, as the Mac took it: in its place at once (the next read brings the rest); before the first
     * read, kept for it (review #3039).
     */
    fun took(message: RoomMessage) {
        if (message.topic != n) return
        tookTurns += 1
        tookHere += tookTurns to message
        val now = messages ?: return
        // Not at the end of a part from further up.
        if (around != null) return
        if (now.none { it.seq == message.seq }) messages = (now + message).sortedBy { it.seq }
    }

    /** Followed or not; closed with what it came to, or opened again (`close` ""). */
    suspend fun mark(api: AgentSwitchAPI?, close: String? = null, follow: Boolean? = null) {
        if (room.run(api) { it.markTopic(room.id, n, close = close, follow = follow) }) { error = null; closing = false; conclusion = "" }
        else error = room.error
    }
}

/**
 * A topic's page (phones.md §2): the message it hangs from at the top, its replies under it; 关注 / 取消关注, 结束 with
 * a sentence of what it came to (重新打开 once closed); the box at the bottom with 同时发送到群 under it, off. Opened, the
 * topic is read to its last message.
 */
@Composable
fun RoomTopicPage(model: RoomPageModel, n: Int, at: Int? = null) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val classic = LocalLook.current.isClassic
    val scope = rememberCoroutineScope()
    val topic = remember(model, n) { RoomTopicModel(model, n, at) }
    // A reply sent from here that the Mac took stands in its place at once (batch2-send.md).
    // Left, the box kept for the topic lets go of this page's model (review #3256).
    androidx.compose.runtime.DisposableEffect(topic) { val stop = app.rooms.listen(model.id) { topic.took(it) }; onDispose { stop(); topic.leave() } }
    val detail = model.detail
    val info = topic.info
    val closed = info?.closed
    var menu by remember { mutableStateOf<PixelBox?>(null) }
    var moreBounds by remember { mutableStateOf<Rect?>(null) }
    val demo = app.rooms.demoTopics[model.id]?.get(n)
    val focus = remember { FocusRequester() }

    /** `Mention` on a card: the member named at the end of the topic's box (the iPhone's; review #3305). */
    fun mention(handle: String) {
        val named = RoomMentions.added(topic.draft, handle) ?: return
        topic.draft = named
        runCatching { focus.requestFocus() }
    }

    /**
     * A face or a name tapped, as on the room's page (review #3305): the member's card, among the members; the user's
     * own, the avatar to choose.
     */
    fun openCard(handle: String) {
        if (handle == RoomSeat.you) nav.present("roomavatar:${model.id}:you") { RoomAvatarSheet(model, RoomSeat.you) }
        else model.round.let { drawn -> nav.present("roommembers:${model.id}") {
            RoomMembersSheet(model, handle, drawn, add = {
                nav.present("roomadd:${model.id}") {
                    RoomSessionsSheet(RoomSessionsPurpose.Add.of(model.id, model.detail?.sessions), onDone = { scope.launch { model.refresh(app.api) } })
                }
            }, mention = ::mention)
        } }
    }

    LaunchedEffect(model.round) { menu = null }
    val clearedHere = app.rooms.clearedUpTo(model.id)
    LaunchedEffect(clearedHere) { if (!model.past) model.cleared(clearedHere) }
    // Gone with the room's messages (Clear Messages), here or on another device: so is its page, and what is over it.
    LaunchedEffect(model.clearedUpTo) {
        if (!com.agentswitch.kit.api.RoomClear.gone(n, model.clearedUpTo)) return@LaunchedEffect
        app.banner = "消息已清空，这个话题也没了"
        nav.dismiss("roomtopic:${model.id}:$n")
    }
    WhileStarted(app.connection.endpoint) {
        while (true) {
            model.refresh(app.api)
            topic.load(app.api, demo)
            delay(RoomPageModel.pollIntervalMs)
        }
    }
    LaunchedEffect(demo) { if (app.api == null) topic.load(null, demo) }
    // Read or followed here: the list's 话题 is read again (user #782).
    androidx.compose.runtime.DisposableEffect(Unit) { app.rooms.enter(model.id); onDispose { app.rooms.followedStale(); app.rooms.leave(model.id) } }

    val messages = topic.messages.orEmpty()
    // The first reply starts with its own head under `N 条回复`, though its sender wrote the message above too.
    val rows = remember(messages) { RoomRow.rows(messages).mapIndexed { i, r -> if (i == 1 && r.continues) r.copy(continues = false) else r } }
    val handles = remember(detail?.seats) { RoomText.handles(detail?.seats.orEmpty()) }
    // What the user sent in this topic that the Mac has not said back yet, at the end (batch2-send.md).
    val outgoing by app.rooms.outbox.items.collectAsState()
    val pending = remember(outgoing, messages) { RoomOutgoing.numbers(messages).let { had -> outgoing.filter { it.room == model.id && it.topic == n && it.cid !in had } } }
    val state = rememberLazyListState()
    LaunchedEffect(messages.lastOrNull()?.seq, pending.lastOrNull()?.cid) { if (rows.isNotEmpty() && topic.focus == null) state.scrollToItem(rows.size + pending.size + 1) }
    // The message asked for, once the topic has it: brought into sight and lit a moment, as the room's page does.
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(topic.focus, rows) {
        val seq = topic.focus ?: return@LaunchedEffect
        val row = rows.indexOfFirst { it.message.seq == seq }
        if (row < 0) return@LaunchedEffect
        // `N 条回复` stands between the first message and the replies.
        state.scrollToItem(if (row == 0) 0 else row + 1, -120)
        lifecycle.currentStateFlow.first { it.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED) }
        model.lit = seq
        topic.focus = null
    }

    LaunchedEffect(topic.told) {
        topic.told?.let { app.banner = it }
        topic.told = null
    }

    /** A `#n` or a quote tapped: here when it is this topic's, else by the room's page. */
    fun go(seq: Int) {
        val api = app.api
        scope.launch {
            when (topic.bring(api, seq)) {
                RoomTopicModel.Brought.Elsewhere -> model.following = seq
                RoomTopicModel.Brought.Deleted -> app.banner = "#$seq 已删除"
                RoomTopicModel.Brought.Failed -> app.banner = "没能读到 #$seq，稍后再试"
                RoomTopicModel.Brought.Here, RoomTopicModel.Brought.Late -> Unit
            }
        }
    }
    val known = remember(detail?.room?.lastSeq, messages, model.shown, model.clearedUpTo) {
        detail?.let { d -> RoomRefs.Known(maxOf(d.room.lastSeq, messages.lastOrNull()?.seq ?: 0), (messages + model.shown).filter { it.deleted }.map { it.seq }.toSet(), model.clearedUpTo) }
    }

    Column(Modifier.fillMaxSize().background(Theme.base).imePadding()) {
        val back = detail?.room?.name?.takeIf { it.length <= 8 } ?: "Back"
        val followWord = if (info?.followed == true) "取消关注" else "关注"
        fun follow() { val api = app.api; scope.launch { topic.mark(api, follow = info?.followed != true) } }
        val closeWord = if (closed != null) "重新打开" else "结束"
        fun closeOrReopen() { if (closed != null) { val api = app.api; scope.launch { topic.mark(api, close = "") } } else topic.closing = !topic.closing }
        NavBar(
            "话题",
            leading = { BarBack({ nav.pop() }, word = back) },
            trailing = {
                BarWord(followWord, { follow() }, enabled = detail != null)
                BarWord(closeWord, { closeOrReopen() }, enabled = detail != null)
            },
            // Narrow, or the text large (lead #3422): back's arrow alone first, then the two words in `⋯`, so `话题`
            // stays whole. `⋯` says `More` and offers both as its actions; its menu has them as rows.
            narrowLeading = { BarBack({ nav.pop() }, word = back, showWord = false) },
            narrowTrailing = {
                Box(
                    Modifier.onGloballyPositioned { moreBounds = it.boundsInRoot() }.heightIn(min = 44.dp).width(44.dp)
                        .clickable(detail != null, role = Role.Button, onClickLabel = "More") {
                            menu = PixelBox(anchor = moreBounds, cancel = null, actions = listOf(PixelBox.Action(followWord) { follow() }, PixelBox.Action(closeWord) { closeOrReopen() }))
                        }
                        .semantics {
                            contentDescription = "More"
                            if (detail != null) customActions = listOf(CustomAccessibilityAction(followWord) { follow(); true }, CustomAccessibilityAction(closeWord) { closeOrReopen(); true })
                        },
                    contentAlignment = Alignment.Center,
                ) { MoreGlyph(if (classic) Theme.signal else Theme.ink) }
            },
        )
        // Its status and whose it is, or `＋ 设状态` (user #837: no tasks, only topics).
        TopicStatusLine(model, n, closed = closed != null) { menu = it }
        // Who it reaches (the Mac's head): only those in it; `@` someone and they are in it.
        Text("只有参与的人会收到这里的消息；@ 别人会把他拉进来。", Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp), color = Theme.inkDim, style = plain(12))
        closed?.let { c ->
            val clean = com.agentswitch.kit.api.RoomText.singleLine(c.text)
            val summary = "✓ 已结" + (if (clean.isNotBlank()) "：$clean" else "") + " · ${RoomWords.who(c.by)} ${RoomWords.time(c.at)}"
            Text(
                RoomWords.preview(summary, classic, Theme.ink, Theme.base, Theme.signal, Theme.code, handles = handles),
                Modifier.fillMaxWidth().background(Theme.done.copy(alpha = 0.10f)).padding(horizontal = 14.dp, vertical = 8.dp),
                color = Theme.ink, style = plain(14),
            )
        }
        HairRule()
        Box(Modifier.weight(1f)) {
            if (detail == null || (topic.messages == null && topic.error == null)) {
                Text("正在读取话题…", Modifier.padding(16.dp), color = Theme.secondaryInk, style = plain(14))
            } else RoomRefTaps(known, ::go) { LazyColumn(Modifier.fillMaxSize(), state = state) {
                items(rows.take(1), key = { it.message.seq }) { row ->
                    MessageRow(row, detail, model, handles, showTask = true, forMe = false, openCard = ::openCard, reply = {}, mention = ::mention, showMenu = { menu = it }, jump = ::go, inTopic = true, among = messages, threadRoot = n)
                }
                item("count") {
                    Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        Text(if (rows.size > 1) RoomTopicWords.replies(maxOf(rows.size - 1, info?.replies ?: 0)) else "还没有回复", color = Theme.secondaryInk, style = plain(12))
                        HairRule(Modifier.weight(1f))
                    }
                }
                items(rows.drop(1), key = { it.message.seq }) { row ->
                    // An answer said in the room, or a reply sent there as well: 群里 (user #725).
                    val m = row.message
                    MessageRow(row, detail, model, handles, showTask = false, forMe = false, openCard = ::openCard, reply = {}, mention = ::mention, showMenu = { menu = it }, jump = ::go, inTopic = true, among = messages, threadRoot = n, inRoom = m.topic == null || m.alsoRoom)
                }
                items(pending, key = { "out:" + it.cid }) { PendingRow(it, detail, handles) { menu = it } }
                item("end") { Spacer(Modifier.size(10.dp)) }
            } }
        }
        topic.error?.let { Text(it, Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 4.dp), color = Theme.failed, style = plain(13)) }
        HairRule()
        if (topic.closing) {
            // 结束: a sentence of what it came to (README C: the room then shows this line only).
            Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                PlainField(
                    topic.conclusion, { topic.conclusion = it }, Modifier.weight(1f).heightIn(min = 36.dp), placeholder = "一句话写下结论…",
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                    keyboardActions = KeyboardActions(onDone = { scope.launch { topic.mark(app.api, close = topic.conclusion.ifBlank { "已结" }) } }),
                )
                BarWord("取消", { topic.closing = false })
                BarWord("结束", { scope.launch { topic.mark(app.api, close = topic.conclusion.ifBlank { "已结" }) } }, color = Theme.signal)
            }
            HairRule()
        }
        Column(Modifier.fillMaxWidth().navigationBarsPadding().padding(horizontal = 12.dp, vertical = 8.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            val seats = detail?.seats.orEmpty()
            val offers = RoomMention.query(topic.draft)?.let { RoomMention.offers(it, seats) } ?: emptyList()
            if (offers.isNotEmpty()) MentionPicker(offers, seats) { topic.draft = RoomMention.complete(topic.draft, it) }
            // Pictures and files, as the room's box takes them (user #3113): `+`, a picture pasted, the strip above.
            RoomAttachmentStrip(topic)
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                RoomPlusButton(topic, roomFilesStart(detail?.seats.orEmpty()))
                RoomWritingField(
                    topic,
                    Modifier.weight(1f).focusRequester(focus).heightIn(min = 40.dp, max = 160.dp).grounded(Theme.panel, if (classic) 18.dp else 0.dp).framed(Theme.line, if (classic) 18.dp else 0.dp).padding(horizontal = 12.dp, vertical = 9.dp),
                    placeholder = "回复话题…",
                )
                if (classic) {
                    BarWord("Send", { topic.send(app.rooms, app.api) }, enabled = topic.writing.canSend && app.api != null, color = Theme.signal)
                } else {
                    SquareIconButton({ topic.send(app.rooms, app.api) }, "Send", active = topic.writing.canSend && app.api != null) { tint ->
                        PixelIconView(PixelIcon.send, tier = PixelIcon.Tier.Inline, color = tint)
                    }
                }
            }
            // 同时发送到群 (README A: off unless asked): the room sees it, but it wakes nobody `@`-named there.
            Row(
                Modifier.toggleable(value = topic.alsoRoom, role = Role.Checkbox) { topic.alsoRoom = it }.padding(vertical = 2.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Box(
                    Modifier.size(18.dp).grounded(if (topic.alsoRoom) Theme.signal else Color.Transparent, if (classic) 5.dp else 0.dp)
                        .framed(if (topic.alsoRoom) Theme.signal else Theme.secondaryInk, if (classic) 5.dp else 0.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    if (topic.alsoRoom) {
                        if (classic) Text("✓", color = Color.White, style = mono(12, FontWeight.Bold))
                        else PixelIconView(PixelIcon.check, tier = PixelIcon.Tier.Micro, color = Color.White)
                    }
                }
                Text("同时发送到群", color = Theme.ink, style = plain(14))
                Text("群里的人都能看到，但不叫醒被 @ 的成员", Modifier.weight(1f, fill = false), color = Theme.inkDim, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
    PixelBoxEffect(menu, { menu = null }) { it }
}
