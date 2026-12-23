package com.agentswitch.android.rooms

import com.agentswitch.android.PageBackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.FormPage
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.files.FileGlyph
import com.agentswitch.android.files.FileKinds
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.android.terminals.relativeTime
import com.agentswitch.kit.api.FileSize
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomTask
import com.agentswitch.kit.api.RoomTaskState
import com.agentswitch.kit.api.RoomTopicTask
import com.agentswitch.kit.api.addRoomTask
import com.agentswitch.kit.api.deleteRoomTask
import com.agentswitch.kit.api.setRoomTask
import kotlinx.coroutines.launch

// A room's work, from the page's ⋯ beside Notes (docs/chatroom-v0.md §9): its board — the topics with a status, who
// does what and how far it is (user #837: no tasks, only topics) — and what is in its shared folder. Who is changing which files is said where a member is shown
// (RoomSheets.kt). Written as the notes' sheet is.

/** The board's groups, as the Mac's columns: to do, being done, stuck, done. */
private val taskGroups = listOf(RoomTaskState.Todo, RoomTaskState.Doing, RoomTaskState.Blocked, RoomTaskState.Done)

/**
 * The board (§9; user #837: the topics with a status, by status — the task list before): 卡住, 进行中, 待办, 完成; each
 * with its title, whose it is and how it ended. A tap opens its topic (its card, for one from before topics had them);
 * a long press its card: done or to do again, whose it is, its status taken away. `Add` begins a new topic with a
 * status. The sessions change them with their own tool, and the page reads the room again every few seconds, so what is
 * shown follows. `opening`, `adding`: a card, or the new one's form, shown first.
 */
@Composable
fun RoomTasksSheet(model: RoomPageModel, opening: Int? = null, adding: Boolean = false) {
    val nav = LocalNav.current
    val classic = LocalLook.current.isClassic
    var open by remember { mutableStateOf(opening) }
    var writing by remember { mutableStateOf(adding) }
    val detail = model.detail
    val shown = open
    if (writing) {
        PageBackHandler { writing = false }
        NewTaskPage(model, back = { writing = false })
        return
    }
    if (shown != null) {
        PageBackHandler { open = null }
        TaskPage(model, shown, back = { open = null }, openTopic = { openTaskTopic(nav, model, it) })
        return
    }
    FormPage(
        "Board",
        leading = { BarWord("Done", { nav.pop() }, color = agentInk) },
        trailing = {
            if (classic) Text("+", Modifier.clickable(detail != null, role = Role.Button, onClickLabel = "Add") { model.error = null; writing = true }.padding(horizontal = 12.dp, vertical = 6.dp), color = Theme.signal, style = plain(26, FontWeight.Light))
            else BarWord("Add", { model.error = null; writing = true }, enabled = detail != null)
        },
    ) {
        Text("带状态的话题，按状态排", Modifier.padding(horizontal = Theme.Space.l).padding(top = Theme.Space.m), color = Theme.secondaryInk, style = plain(13))
        if (detail == null) return@FormPage
        if (detail.tasks.isEmpty()) Text("还没有带状态的话题。点 Add 开一个；也可以在话题里点「＋ 设状态」。房间里的会话也能自己设状态、负责和完成。", Modifier.padding(Theme.Space.l), color = Theme.secondaryInk, style = plain(15))
        for (state in taskGroups) {
            val of = detail.tasks(state)
            if (of.isEmpty()) continue
            FormSection("${RoomTopicTask.word(state)} · ${of.size}") {
                of.forEachIndexed { i, task ->
                    val topic = task.topic
                    FormRow(
                        first = i == 0,
                        onClick = { model.error = null; if (topic != null) openTaskTopic(nav, model, topic) else open = task.n },
                        onLongClick = { model.error = null; open = task.n },
                    ) { TaskRow(task, detail) }
                }
            }
        }
    }
}

/** A card's topic opened (c3827f79, #837): the board goes first, then the topic's page comes over the room. */
private fun openTaskTopic(nav: com.agentswitch.android.Nav, model: RoomPageModel, n: Int) {
    nav.dismiss("roomtasks:${model.id}")
    nav.push("roomtopic:${model.id}:$n") { RoomTopicPage(model, n) }
}

/** The title; under it whose it is (没人负责), and how it ended. */
@Composable
private fun RowScope.TaskRow(task: RoomTask, detail: RoomDetail) {
    val classic = LocalLook.current.isClassic
    val done = task.state == RoomTaskState.Done
    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Text(task.title, color = if (done) Theme.secondaryInk else Theme.ink, style = plain(15, if (done) FontWeight.Normal else FontWeight.Medium), maxLines = 3, overflow = TextOverflow.Ellipsis)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            val owner = task.owner
            if (owner != null) {
                RoomAvatarView(detail.seat(owner), handle = owner, you = owner == RoomSeat.you, side = 14.dp)
                Text(if (owner == RoomSeat.you) RoomWords.you else "@$owner", color = Theme.secondaryInk, style = if (classic) plain(12, FontWeight.Medium) else mono(12, FontWeight.Medium), maxLines = 1)
            } else Text("没人负责", color = Theme.inkDim, style = plain(12))
            // How much was said in it.
            task.topic?.let { detail.topic(it) }?.takeIf { it.replies > 0 }?.let { Text("· ${it.replies} 条回复", color = Theme.inkDim, style = plain(12), maxLines = 1) }
        }
        val blocked = task.state == RoomTaskState.Blocked
        task.note?.let {
            if (blocked && !classic) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    com.agentswitch.android.design.PixelIconView(com.agentswitch.kit.design.PixelIcon.warning, tier = com.agentswitch.kit.design.PixelIcon.Tier.Micro, color = Theme.waiting)
                    Text("卡住：$it", color = Theme.waiting, style = plain(12), maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
            } else {
                Text(if (blocked) "⚠ 卡住：$it" else it, color = if (blocked) Theme.waiting else Theme.secondaryInk, style = plain(12), maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
        detail.taskStats(task.n)?.let { Text(it.says, color = Theme.inkDim, style = mono(11), maxLines = 1, overflow = TextOverflow.Ellipsis) }
    }
}

/** A row that is one of several to choose from: its mark, as the sessions to seat have it. */
@Composable
private fun PickMark(on: Boolean) {
    if (LocalLook.current.isClassic) LookSymbolIcon(if (on) LookSymbol.CheckCircleFill else LookSymbol.Circle, side = 20.dp, color = if (on) Theme.signal else Theme.inkDim)
    else Text(if (on) "[x]" else "[ ]", color = if (on) Theme.ink else Theme.inkDim, style = mono(14))
}

/** The sessions sitting, one of them (or none) chosen as whose a topic is. */
@Composable
private fun OwnerRows(detail: RoomDetail?, owner: String?, enabled: Boolean, pick: (String?) -> Unit) {
    val seats = detail?.sessions ?: emptyList()
    if (seats.isEmpty()) {
        FormRow(first = true) { Text("房间里还没有会话。", Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15)) }
        return
    }
    seats.forEachIndexed { i, seat ->
        val on = seat.handle == owner
        // A tap on whose it is gives it up.
        FormRow(Modifier.alpha(if (enabled) 1f else 0.4f), first = i == 0, onClick = if (enabled) ({ pick(if (on) null else seat.handle) }) else null) {
            PickMark(on)
            RoomAvatarView(seat, side = 22.dp)
            Text("@${seat.handle}", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(seat.state?.word(LocalLook.current) ?: "—", color = seat.state.wordColor(), style = mono(11), maxLines = 1)
        }
    }
}

/** A status's card: what it is, how far, whose; done or to do again, another owner, the status taken away. */
@Composable
private fun TaskPage(model: RoomPageModel, n: Int, back: () -> Unit, openTopic: (Int) -> Unit) {
    val app = LocalAppModel.current
    val scope = rememberCoroutineScope()
    val detail = model.detail
    val task = detail?.task(n)
    var busy by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    fun act(work: suspend (com.agentswitch.kit.api.AgentSwitchAPI) -> Unit) { scope.launch { busy = true; model.run(app.api, work); busy = false } }
    FormPage("状态", leading = { BarBack(back, "Board") }) {
        if (detail == null || task == null) {
            Text("这个话题已经没有状态了。", Modifier.padding(Theme.Space.l), color = Theme.secondaryInk, style = plain(15))
            return@FormPage
        }
        FormSection {
            FormRow(first = true) { Text(task.title, Modifier.weight(1f), color = Theme.ink, style = plain(17, FontWeight.SemiBold)) }
            task.detail?.let { FormRow { Text(it, Modifier.weight(1f), color = Theme.ink, style = plain(15)) } }
            model.error?.let { FormRow { Text(it, Modifier.weight(1f), color = Theme.failed, style = plain(13)) } }
        }
        FormSection {
            var first = true
            @Composable fun line(label: String, value: String, color: Color = Theme.secondaryInk) {
                FormRow(first = first) {
                    Text(label, color = Theme.ink, style = plain(16), maxLines = 1)
                    Text(value, Modifier.weight(1f), color = color, style = plain(16), textAlign = TextAlign.End, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
                first = false
            }
            line("状态", RoomTopicTask.word(task.state), color = if (task.state == RoomTaskState.Blocked) Theme.waiting else Theme.secondaryInk)
            line("负责", task.owner?.let { if (it == RoomSeat.you) RoomWords.you else "@$it" } ?: "没人负责")
            line("Added By", RoomWords.who(task.by))
            line("Updated", "${RoomWords.day(task.updatedAt)} ${RoomWords.time(task.updatedAt)}")
        }
        task.note?.let { note ->
            val blocked = task.state == RoomTaskState.Blocked
            FormSection(if (blocked) "卡住：在等" else "Note") { FormRow(first = true) { Text(note, Modifier.weight(1f), color = if (blocked) Theme.waiting else Theme.ink, style = plain(15)) } }
        }
        // What this piece of work has cost the room (2026-11-24): wakes, characters, messages, calls.
        detail.taskStats(n)?.let { stats ->
            FormSection("Room Cost") {
                FormRow(first = true) { Text(stats.says, Modifier.weight(1f), color = Theme.ink, style = plain(15)) }
            }
        }
        FormSection("负责") {
            val drawn = model.round
            OwnerRows(detail, task.owner, enabled = !busy) { handle ->
                scope.launch {
                    busy = true
                    model.run(app.api, drawn) { if (handle == null) it.setRoomTask(model.id, n, clearOwner = true) else it.setRoomTask(model.id, n, owner = handle) }
                    busy = false
                }
            }
        }
        // Its topic (c3827f79, #837): what was said of it and how it changed.
        task.topic?.let { topic -> FormSection { FormRow(first = true, onClick = { openTopic(topic) }) { Text("打开话题", Modifier.weight(1f), color = Theme.signal, style = plain(16)); Text("›", color = Theme.inkDim, style = plain(17)) } } }
        FormSection {
            val dim = Modifier.alpha(if (busy) 0.4f else 1f)
            var first = true
            if (task.state != RoomTaskState.Done) {
                FormRow(dim, first = first, onClick = if (busy) null else ({ act { it.setRoomTask(model.id, n, state = RoomTaskState.Done) } })) { Text("Mark Done", color = Theme.ink, style = plain(16)) }
                first = false
            }
            if (task.state != RoomTaskState.Todo) {
                FormRow(dim, first = first, onClick = if (busy) null else ({ act { it.setRoomTask(model.id, n, state = RoomTaskState.Todo) } })) { Text("To Do Again", color = Theme.ink, style = plain(16)) }
                first = false
            }
            FormRow(dim, first = first, onClick = if (busy) null else ({ confirmDelete = true })) { Text("去掉状态", color = Theme.failed, style = plain(16)) }
        }
    }
    PixelBoxEffect(confirmDelete, { confirmDelete = false }) {
        PixelBox(
            head = "去掉状态", tone = PixelBox.Tone.Red, message = "去掉这个话题的状态和负责人？话题本身和里面的消息都还在。",
            actions = listOf(PixelBox.Action("去掉状态", PixelBox.Action.Role.Destructive) {
                scope.launch {
                    busy = true
                    val done = model.run(app.api) { it.deleteRoomTask(model.id, n) }
                    busy = false
                    if (done) back()
                }
            }),
        )
    }
}

/** A new topic with a status, to do: its title, what there is to say about it, and whose it is (nobody's: whoever takes it). */
@Composable
private fun NewTaskPage(model: RoomPageModel, back: () -> Unit) {
    val app = LocalAppModel.current
    val scope = rememberCoroutineScope()
    var title by remember { mutableStateOf("") }
    var detail by remember { mutableStateOf("") }
    // Chosen by name: not once that may be another's (RoomPageModel.round).
    val drawn = model.round
    var owner by remember(drawn) { mutableStateOf<String?>(null) }
    var working by remember { mutableStateOf(false) }
    FormPage(
        "新话题",
        leading = { BarWord("Cancel", back, color = agentInk) },
        trailing = {
            BarWord("Add", {
                scope.launch {
                    working = true
                    // Added is added, whoever has the names by the answer: the page goes, or it would be added twice.
                    var added = false
                    model.run(app.api, drawn) { it.addRoomTask(model.id, title.trim(), detail.trim(), owner); added = true }
                    working = false
                    if (added) back()
                }
            }, enabled = !working && title.isNotBlank(), color = agentInk)
        },
    ) {
        FormSection(footer = "开一个话题，状态是待办；它的第一条消息就是这个标题。") {
            FormRow(first = true) { PlainField(title, { title = it }, Modifier.weight(1f), placeholder = "新话题：要做的事") }
            FormRow { PlainField(detail, { detail = it }, Modifier.weight(1f).heightIn(min = 80.dp, max = 200.dp), placeholder = "细节：要做成什么样、相关文件…（可不填）", style = plain(15), singleLine = false) }
        }
        FormSection("负责") {
            OwnerRows(model.detail, owner, enabled = !working) { model.pressed(drawn) { owner = it } }
        }
        model.error?.let { Text(it, Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.m), color = Theme.failed, style = plain(13)) }
    }
}

/**
 * The room's shared folder (§9): where it is on the Mac, and what the members have put in it, the newest first — its
 * path under the folder, its size, when it was last changed. Listed when the sheet opens. A tap opens a file as a
 * message's file is opened (RoomFileViews).
 */
@Composable
fun RoomFilesSheet(model: RoomPageModel) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    LaunchedEffect(Unit) { model.loadFiles(app.api) }
    val listed = model.files
    val folder = listed?.folder?.ifEmpty { null } ?: model.detail?.folder?.ifEmpty { null }
    FormPage("Files", leading = { BarWord("Done", { nav.pop() }, color = agentInk) }) {
        FormSection("Shared Folder") {
            FormRow(first = true) { Text(folder ?: "—", Modifier.weight(1f), color = Theme.ink, style = code(13)) }
        }
        model.filesError?.let { Text(it, Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.m), color = Theme.failed, style = plain(13)) }
        if (listed == null) return@FormPage
        if (listed.files.isEmpty()) {
            Text("共享文件夹里还没有文件。", Modifier.padding(Theme.Space.l), color = Theme.secondaryInk, style = plain(15))
            return@FormPage
        }
        FormSection("${listed.files.size} ${if (listed.files.size == 1) "File" else "Files"}", footer = if (listed.more) "还有更多文件没有列出。" else null) {
            listed.files.forEachIndexed { i, file ->
                FormRow(first = i == 0, onClick = { nav.openRoomFile(model, listed.whole(file)) }) {
                    FileGlyph(FileKinds.of(file.path.substringAfterLast('/')), Theme.secondaryInk)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(file.path, color = Theme.ink, style = code(13), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                        Text("${FileSize.short(file.size)} · ${relativeTime(file.modifiedAt)}", color = Theme.secondaryInk, style = mono(11), maxLines = 1)
                    }
                }
            }
        }
    }
}
