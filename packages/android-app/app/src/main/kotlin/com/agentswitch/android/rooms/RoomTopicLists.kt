package com.agentswitch.android.rooms

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.WhileStarted
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.Scanlines
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.deckPart
import com.agentswitch.android.design.framed
import com.agentswitch.android.design.grounded
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RoomFollowedFilter
import com.agentswitch.kit.api.RoomFollowedTopic
import com.agentswitch.kit.api.RoomFollowedWords
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomTaskState
import com.agentswitch.kit.api.RoomTopicFilter
import com.agentswitch.kit.api.RoomTopicItem
import com.agentswitch.kit.api.RoomTopicList
import com.agentswitch.kit.api.RoomTopicTask
import com.agentswitch.kit.api.RoomTopicWords
import com.agentswitch.kit.api.addTopicStatus
import com.agentswitch.kit.api.deleteRoomTask
import com.agentswitch.kit.api.setRoomTask
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// Topics v3 (user #833; the Mac's 335fbcbc, topics-v3-spec.md): the page of the topics the user follows in every room,
// answered where they are listed; a room's own topics from its bar.

/** A topic's status as the topics' lines show it: `● 进行中` in the board's colours. */
@Composable
internal fun TopicTaskChip(task: RoomTopicTask) {
    val classic = LocalLook.current.isClassic
    val color = when (task.state) {
        RoomTaskState.Todo -> Theme.secondaryInk
        RoomTaskState.Doing -> Theme.signal
        RoomTaskState.Blocked -> Theme.waiting
        RoomTaskState.Done -> Theme.done
    }
    Row(
        Modifier.background(color.copy(alpha = 0.12f), RoundedCornerShape(if (classic) 8.dp else 0.dp)).padding(horizontal = 6.dp, vertical = 1.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        com.agentswitch.android.design.PixelDot(color)
        Text(RoomTopicTask.word(task.state), color = Theme.ink, style = plain(11, FontWeight.Medium), maxLines = 1)
    }
}

/**
 * A topic's status on its page (user #837; the Mac's RoomTopicPanel): with one, its state — a tap changes it, or takes
 * it away — then 负责 and whose it is — a tap gives it to another, or to nobody — and, stuck, what it waits for.
 * Without one, while the topic goes on: `＋ 设状态`, to do, or given to someone at once.
 */
@Composable
internal fun TopicStatusLine(model: RoomPageModel, n: Int, closed: Boolean, showMenu: (PixelBox) -> Unit) {
    val app = LocalAppModel.current
    val scope = rememberCoroutineScope()
    val detail = model.detail ?: return
    val status = RoomTopicTask.status(n, detail.tasks)
    if (status == null && closed) return
    fun act(work: suspend (AgentSwitchAPI) -> Unit) { scope.launch { model.run(app.api, work) } }
    val handles = listOf(RoomSeat.you) + detail.sessions.map { it.handle }.filter { it != RoomSeat.you }
    Row(
        Modifier.fillMaxWidth().padding(horizontal = 14.dp).padding(top = 6.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        if (status == null) {
            Text(
                "＋ 设状态",
                Modifier.clickable(role = Role.Button, onClickLabel = "设状态") {
                    showMenu(PixelBox(
                        head = "设状态", message = "给这个话题加上状态（待办、进行中、卡住、完成）和负责人，它就是一件要做的事。",
                        actions = listOf(PixelBox.Action("设为待办") { act { it.addTopicStatus(model.id, n) } }) +
                            handles.map { h -> PixelBox.Action(if (h == RoomSeat.you) "交给 你" else "交给 @$h") { act { it.addTopicStatus(model.id, n, owner = h) } } },
                    ))
                }.padding(vertical = 4.dp),
                color = Theme.signal, style = plain(13),
            )
            return@Row
        }
        val task = RoomTopicTask(status.n, status.title, status.state, status.owner)
        Row(
            Modifier.clickable(role = Role.Button, onClickLabel = "状态") {
                showMenu(PixelBox(
                    head = "状态",
                    actions = RoomTaskState.entries.map { state ->
                        PixelBox.Action(RoomTopicTask.word(state) + if (state == status.state) "  ✓" else "") { if (state != status.state) act { it.setRoomTask(model.id, status.n, state = state) } }
                    } + PixelBox.Action("去掉状态", PixelBox.Action.Role.Destructive) { act { it.deleteRoomTask(model.id, status.n) } },
                ))
            }.padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            TopicTaskChip(task)
            Text("▾", color = Theme.secondaryInk, style = plain(11))
        }
        Text("负责", color = Theme.secondaryInk, style = plain(12))
        Row(
            Modifier.clickable(role = Role.Button, onClickLabel = "负责") {
                showMenu(PixelBox(
                    head = "交给谁做",
                    actions = listOf(PixelBox.Action("没人负责" + if (status.owner == null) "  ✓" else "") { if (status.owner != null) act { it.setRoomTask(model.id, status.n, clearOwner = true) } }) +
                        handles.map { h ->
                            PixelBox.Action((if (h == RoomSeat.you) "你" else "@$h") + if (h == status.owner) "  ✓" else "") { if (h != status.owner) act { it.setRoomTask(model.id, status.n, owner = h) } }
                        },
                ))
            }.padding(vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp),
        ) {
            val owner = status.owner
            if (owner != null) {
                RoomAvatarView(detail.seat(owner), handle = owner, you = owner == RoomSeat.you, side = 16.dp)
                Text(if (owner == RoomSeat.you) RoomWords.you else "@$owner", color = Theme.ink, style = plain(12), maxLines = 1)
            } else Text("没人", color = Theme.inkDim, style = plain(12))
        }
        if (status.state == RoomTaskState.Blocked) status.note?.let {
            Text(it, Modifier.weight(1f), color = Theme.waiting, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** The rooms list's first row (user #833): `Topics`, and how many followed ones have new replies; a tap opens their page. */
@Composable
internal fun TopicsEntryRow(news: Int, modifier: Modifier, open: () -> Unit) {
    val classic = LocalLook.current.isClassic
    Row(
        modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = "Topics", onClick = open).padding(horizontal = Theme.Space.l, vertical = 13.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        if (classic) Text("💬", color = Theme.signal, style = plain(15))
        else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.topics, tier = com.agentswitch.kit.design.PixelIcon.Tier.Bar, color = Theme.signal)
        Text("Topics", Modifier.weight(1f), color = Theme.ink, style = plain(16, FontWeight.SemiBold), maxLines = 1)
        if (news > 0) {
            if (classic) Box(
                Modifier.defaultMinSize(minWidth = 20.dp, minHeight = 20.dp).background(Theme.signal, CircleShape).padding(horizontal = 6.dp),
                contentAlignment = Alignment.Center,
            ) { Text(news.toString(), color = Theme.onFill, style = plain(12, FontWeight.Bold), maxLines = 1) }
            else Text("[$news]", color = Theme.signal, style = mono(13), maxLines = 1)
        }
        if (classic) Text("›", color = Theme.inkDim, style = plain(17))
        else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.chevronRight, tier = com.agentswitch.kit.design.PixelIcon.Tier.Micro, color = Theme.inkDim)
    }
}

/**
 * The topics the user follows in every room (the Mac's Topics page): a card each — its room, its task's state and who
 * does it, closed or with new replies, when; its title; its last replies; a box to answer it there, and 打开 to go to
 * it. 有新回复 / 全部关注 / 已结束 at the top.
 */
@Composable
fun RoomTopicsPage() {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val store = app.rooms
    var filter by remember { mutableStateOf(RoomFollowedFilter.first) }
    WhileStarted(app.connection.endpoint) {
        while (true) {
            store.refreshFollowed(app.api)
            delay(RoomsStore.pollIntervalMs * 2)
        }
    }
    val all = store.followed
    val shown = filter.pick(all)
    Column(Modifier.fillMaxSize().background(Theme.base).imePadding()) {
        NavBar("Topics", leading = { BarBack({ nav.pop() }, "Rooms") })
        Text("你关注的话题：你发起的、说过话的、点了关注的", Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 6.dp), color = Theme.inkDim, style = plain(12))
        FilterChips(RoomFollowedFilter.entries.map { "${it.word} ${it.pick(all).size}" }, RoomFollowedFilter.entries.indexOf(filter)) { filter = RoomFollowedFilter.entries[it] }
        HairRule()
        Box(Modifier.weight(1f).fillMaxWidth()) {
            Scanlines(Modifier.fillMaxSize())
            if (shown.isEmpty()) {
                Column(Modifier.fillMaxWidth().padding(horizontal = 32.dp, vertical = 48.dp), verticalArrangement = Arrangement.spacedBy(8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(
                        when { all.isEmpty() -> RoomFollowedWords.empty; filter == RoomFollowedFilter.News -> "没有新回复"; filter == RoomFollowedFilter.Closed -> "没有已结束的话题"; else -> RoomFollowedWords.empty },
                        color = Theme.secondaryInk, style = plain(15, FontWeight.Medium),
                    )
                    if (all.isEmpty()) Text(RoomFollowedWords.emptyHint, color = Theme.inkDim, style = plain(13))
                }
            } else LazyColumn(Modifier.fillMaxSize(), contentPadding = androidx.compose.foundation.layout.PaddingValues(vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                items(shown, key = { "${it.room}:${it.n}" }) { t ->
                    // Its room, on it: back is this page again.
                    FollowedTopicCard(t) { nav.push("room:${t.room}") { RoomPage(t.room, openTopicAt = t.n) } }
                }
            }
        }
    }
}

/** Filters in a row: the one chosen raised. */
@Composable
private fun FilterChips(words: List<String>, chosen: Int, pick: (Int) -> Unit) {
    val classic = LocalLook.current.isClassic
    if (!classic) {
        com.agentswitch.android.design.PixelSegmentedSwitch(
            labels = words,
            selected = chosen,
            onSelect = pick,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
        )
        return
    }
    Row(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).padding(horizontal = 12.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        words.forEachIndexed { i, w ->
            val on = i == chosen
            Text(
                w,
                Modifier.grounded(if (on) Theme.raised else Color.Transparent, if (classic) 14.dp else 0.dp).framed(if (on) Theme.line else Color.Transparent, if (classic) 14.dp else 0.dp)
                    .clickable(role = Role.Tab) { pick(i) }.padding(horizontal = 10.dp, vertical = 5.dp),
                color = if (on) Theme.ink else Theme.secondaryInk, style = plain(13, if (on) FontWeight.SemiBold else FontWeight.Normal), maxLines = 1,
            )
        }
    }
}

/** One followed topic on the Topics page: answered from here (to its topic only), or opened where it is. */
@Composable
private fun FollowedTopicCard(t: RoomFollowedTopic, open: () -> Unit) {
    val app = LocalAppModel.current
    val classic = LocalLook.current.isClassic
    val scope = rememberCoroutineScope()
    val drafts = app.rooms.replyDrafts
    // The Mac this card is of, as it was drawn: a tap that comes after a switch sends nothing to the other.
    val key = TopicReplyDrafts.Key(app.profile?.fingerprint.orEmpty(), t.room, t.n)
    var sending by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val task = RoomTopicTask.of(t.task)
    Column(
        Modifier.padding(horizontal = Theme.Space.l).deckPart(true, true).fillMaxWidth().padding(14.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("# " + t.roomName.ifEmpty { t.room }, Modifier.weight(1f, fill = false), color = Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
            task?.let { TopicTaskChip(it); it.owner?.let { o -> Text("@$o", color = Theme.secondaryInk, style = plain(12), maxLines = 1) } }
            if (t.closed) {
                if (classic) Text("✓ 已结", color = Theme.done, style = plain(12, FontWeight.Medium), maxLines = 1)
                else Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.check, tier = com.agentswitch.kit.design.PixelIcon.Tier.Micro, color = Theme.done)
                    Text("已结", color = Theme.done, style = mono(11, FontWeight.Medium), maxLines = 1)
                }
            }
            Spacer(Modifier.weight(1f))
            if (t.unseen && !t.closed) Text(
                "新回复", Modifier.background(Theme.signal, RoundedCornerShape(if (classic) 8.dp else 0.dp)).padding(horizontal = 6.dp, vertical = 1.dp),
                color = Theme.onFill, style = plain(11, FontWeight.SemiBold), maxLines = 1,
            )
            t.last?.let { Text(RoomWords.stamp(it.at), color = Theme.inkDim, style = plain(12), maxLines = 1) }
        }
        Text(
            RoomWords.preview(RoomFollowedWords.title(t), classic, Theme.ink, Theme.base, Theme.signal, Theme.code),
            color = Theme.ink, style = plain(15, FontWeight.SemiBold), maxLines = 2, overflow = TextOverflow.Ellipsis,
        )
        RoomFollowedWords.earlier(t)?.let { Text(it, Modifier.padding(start = 4.dp), color = Theme.inkDim, style = plain(12)) }
        for (r in t.recent) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                // Its seat as the list gives it (user #2355): its avatar, the user's name; else as before.
                RoomAvatarView(t.face(r.from), handle = r.from, you = r.from == RoomSeat.you, side = 16.dp)
                Text(RoomFollowedWords.name(t, r.from) ?: RoomWords.who(r.from), color = Theme.ink, style = plain(12, FontWeight.SemiBold), maxLines = 1)
                val words = RoomTopicWords.recent(r)
                Text(
                    if (r.deleted || r.text.isBlank()) AnnotatedString(words) else RoomWords.preview(words, classic, Theme.secondaryInk, Theme.base, Theme.signal, Theme.code),
                    Modifier.weight(1f, fill = false), color = if (r.deleted) Theme.inkDim else Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
            }
        }
        error?.let { Text(it, color = Theme.failed, style = plain(12)) }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            PlainField(
                drafts[key], { drafts[key] = it },
                Modifier.weight(1f).heightIn(min = 36.dp, max = 120.dp).grounded(Theme.panel, if (classic) 10.dp else 0.dp).framed(Theme.line, if (classic) 10.dp else 0.dp).padding(horizontal = 10.dp, vertical = 8.dp),
                placeholder = "回复这个话题…", singleLine = false, enabled = !sending,
            )
            BarWord("Send", {
                val api = app.api ?: return@BarWord
                val mac = app.profile?.fingerprint
                sending = true
                scope.launch {
                    try {
                        if (!drafts.send(key, api, mac)) return@launch
                        error = null
                        app.rooms.refreshFollowed(api)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        error = e.message ?: e.javaClass.simpleName
                    } finally {
                        sending = false
                    }
                }
            }, enabled = drafts[key].isNotBlank() && !sending && app.api != null, color = Theme.signal)
            BarWord("打开", open)
        }
    }
}

/** Under a room's bar: `话题 3`, a dot and `N 个有新回复` while followed ones have something unread; a tap lists them. */
@Composable
internal fun TopicsBarButton(open: Int, news: Boolean, enabled: Boolean, onClick: () -> Unit) {
    val classic = LocalLook.current.isClassic
    Column(Modifier.fillMaxWidth()) {
        Row(
            Modifier.fillMaxWidth().background(Theme.panel).clickable(enabled, role = Role.Button, onClickLabel = "话题") { onClick() }
                .padding(horizontal = 14.dp, vertical = 7.dp)
                .semantics { contentDescription = "话题 $open" + if (news) "，有新回复" else "" },
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (classic) Text("💬", color = Theme.signal, style = plain(13))
            else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.topics, tier = com.agentswitch.kit.design.PixelIcon.Tier.Inline, color = Theme.signal)
            Text("话题", color = Theme.ink, style = plain(14, FontWeight.Medium), maxLines = 1)
            Text("$open", color = Theme.secondaryInk, style = if (classic) plain(13) else mono(12), maxLines = 1)
            if (news) com.agentswitch.android.design.PixelDot(Theme.signal)
            Spacer(Modifier.weight(1f))
            Text(if (news) "有新回复" else "进行中的、已结的", color = if (news) Theme.signal else Theme.inkDim, style = plain(12), maxLines = 1)
            if (classic) Text("›", color = Theme.inkDim, style = plain(15))
            else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.chevronRight, tier = com.agentswitch.kit.design.PixelIcon.Tier.Micro, color = Theme.inkDim)
        }
        HairRule()
    }
}

/**
 * A room's topics (the Mac's list at the room's side): 全部 / 我关注的 / 任务 / 已结, in two parts — 进行中 and 已结 —
 * the latest reply first. A tap opens the topic; back from it is this list again.
 */
@Composable
fun RoomTopicListPage(model: RoomPageModel, open: (Int) -> Unit) {
    val nav = LocalNav.current
    val detail = model.detail
    var filter by remember { mutableStateOf(RoomTopicFilter.All) }
    val items = remember(detail, model.allMessages) { detail?.let { d -> RoomTopicList.items(d) { model.message(it) } }.orEmpty() }
    val (going, closed) = RoomTopicList.sections(items, filter)
    Column(Modifier.fillMaxSize().background(Theme.base)) {
        NavBar("话题 ${items.size}", leading = { BarBack({ nav.pop() }, word = detail?.room?.name?.takeIf { it.length <= 8 } ?: "Back") })
        FilterChips(RoomTopicFilter.entries.map { it.word }, RoomTopicFilter.entries.indexOf(filter)) { filter = RoomTopicFilter.entries[it] }
        HairRule()
        if (going.isEmpty() && closed.isEmpty()) {
            Text(
                if (items.isEmpty()) "这个群还没有话题。在一条消息上长按，点「在话题里回复」就开了一个。" else "没有这样的话题",
                Modifier.fillMaxWidth().padding(28.dp), color = Theme.inkDim, style = plain(13),
            )
        } else LazyColumn(Modifier.fillMaxSize(), contentPadding = androidx.compose.foundation.layout.PaddingValues(vertical = 6.dp)) {
            if (going.isNotEmpty()) {
                if (filter != RoomTopicFilter.Closed) item("h:going") { TopicListPart("进行中", going.size) }
                items(going, key = { "g:${it.n}" }) { TopicListRow(it) { open(it.n) } }
            }
            if (closed.isNotEmpty()) {
                item("h:closed") { TopicListPart("已结", closed.size) }
                items(closed, key = { "c:${it.n}" }) { TopicListRow(it) { open(it.n) } }
            }
        }
    }
}

@Composable
private fun TopicListPart(title: String, count: Int) {
    Row(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(top = 12.dp, bottom = 4.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        com.agentswitch.android.design.SectionLabel(title)
        Text("$count", color = Theme.inkDim, style = plain(12))
    }
}

/** One topic of the room's list: a dot while there is news, its title, its task's state and who does it (a bell for a followed
 *  one of no task), and `N 条回复 · 最后 @谁 · 时间` — closed, `结论：…`. */
@Composable
private fun TopicListRow(item: RoomTopicItem, onClick: () -> Unit) {
    val classic = LocalLook.current.isClassic
    val info = item.info
    Row(
        Modifier.fillMaxWidth().clickable(role = Role.Button, onClickLabel = "打开话题", onClick = onClick).padding(horizontal = 12.dp, vertical = 9.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        com.agentswitch.android.design.PixelDot(if (info.news) Theme.signal else Color.Transparent, Modifier.padding(top = 7.dp), side = 7.dp)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
            val titleInk = if (info.closed == null) Theme.ink else Theme.secondaryInk
            Text(
                RoomWords.preview(item.title, classic, titleInk, Theme.base, Theme.signal, Theme.code),
                color = titleInk, style = plain(15, if (info.news) FontWeight.SemiBold else FontWeight.Normal),
                maxLines = 2, overflow = TextOverflow.Ellipsis,
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                item.task?.let { TopicTaskChip(it); it.owner?.let { o -> Text("@$o", color = Theme.secondaryInk, style = plain(12), maxLines = 1) } }
                if (info.followed && item.task == null) {
                    if (classic) Text("🔔", Modifier.width(14.dp), style = plain(10), maxLines = 1)
                    else com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.bellFilled, tier = com.agentswitch.kit.design.PixelIcon.Tier.Micro, color = Theme.secondaryInk)
                }
                Text(
                    RoomWords.preview(RoomTopicList.line(info, RoomWords::stamp), classic, Theme.inkDim, Theme.base, Theme.signal, Theme.code),
                    Modifier.weight(1f, fill = false), color = Theme.inkDim, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
    HairRule(Modifier.padding(start = 27.dp))
}
