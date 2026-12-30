package com.agentswitch.android.rooms

import com.agentswitch.kit.api.setSeatAvatar
import com.agentswitch.kit.api.AvatarChoice
import com.agentswitch.kit.api.rewindSeen
import com.agentswitch.kit.api.createTerminal
import com.agentswitch.android.PageBackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.BuildConfig
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.demo.DemoRooms
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormPage
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PlainField
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.code
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.settings.LoadMacRooms
import com.agentswitch.android.settings.Segmented
import com.agentswitch.android.terminals.LookGlyph
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.android.terminals.ProfileDot
import com.agentswitch.android.terminals.TerminalStatusMark
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RemoteSeatModels
import com.agentswitch.kit.api.RoomClaim
import com.agentswitch.kit.api.RoomPeer
import com.agentswitch.kit.api.RoomPeerSearch
import com.agentswitch.kit.api.RoomPeerTerminal
import com.agentswitch.kit.api.RoomPeersLoader
import com.agentswitch.kit.api.RoomPeersOutcome
import com.agentswitch.kit.api.RoomQuiet
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomSessionSearch
import com.agentswitch.kit.api.SeatCard
import com.agentswitch.kit.api.SeatState
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.TerminalModelOption
import com.agentswitch.kit.api.TerminalStatus
import com.agentswitch.kit.api.createRoom
import com.agentswitch.kit.api.endSeat
import com.agentswitch.kit.api.remoteSeatModels
import com.agentswitch.kit.api.renameSeat
import com.agentswitch.kit.api.resumeSeat
import com.agentswitch.kit.api.RoomCarry
import com.agentswitch.kit.api.roomPeers
import com.agentswitch.kit.api.takeSeat
import com.agentswitch.kit.api.setRemoteSeatEffort
import com.agentswitch.kit.api.setRemoteSeatModel
import com.agentswitch.kit.api.setSeatMuted
import com.agentswitch.kit.api.seat
import com.agentswitch.kit.api.setRoomNotes
import com.agentswitch.kit.api.setSeat
import com.agentswitch.kit.api.setTerminalEffort
import com.agentswitch.kit.api.setTerminalModel
import com.agentswitch.kit.api.unseat
import com.agentswitch.kit.api.updateRoom
import com.agentswitch.kit.feed.EffortDisplay
import com.agentswitch.kit.feed.RecordDisplay
import com.agentswitch.kit.api.TerminalModelMenu
import com.agentswitch.kit.support.PathDisplay
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// What comes up over a room (docs/chatroom-v0.md §10): its members and a member's card, the sessions to bring in (and
// a new room's name with them), its name and topic, and its pinned notes (its tasks and files: RoomWorkSheets.kt). The iPhone's `RoomSheets.swift`.

internal val agentInk @Composable get() = if (LocalLook.current.isClassic) Theme.signal else Theme.ink

/**
 * The members, by the node they run on: face with the state at its corner, `@name`, the state's word, the agent's
 * mark, the profile's dot. A tap opens the card. `Add` brings in sessions that run on the Mac. `opening`: a member
 * whose card is shown first (a tap on a face or a name in the timeline), as the names were then ([drawn]).
 */
@Composable
fun RoomMembersSheet(model: RoomPageModel, opening: String?, drawn: Int, add: () -> Unit, mention: (String) -> Unit) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val classic = LocalLook.current.isClassic
    // A card goes as its name may be another's (RoomPageModel.round): what is done there is done by name.
    val round = model.round
    var card by remember(round) { mutableStateOf(opening.takeIf { round == drawn }) }
    val shown = card
    if (shown != null) {
        PageBackHandler { card = null }
        SeatCardPage(model, shown, round, back = { card = null }, mention = { nav.pop(); mention(it) }, close = { nav.pop() })
        return
    }
    val seats = model.detail?.sessions ?: emptyList()
    // The Mac shown first, then the other nodes by name.
    val nodes = seats.groupBy { it.remoteNode ?: "" }.toSortedMap()
    FormPage(
        "Members",
        leading = { BarWord("Done", { nav.pop() }, color = agentInk) },
        trailing = {
            if (classic) Text("+", Modifier.clickable(role = Role.Button, onClickLabel = "Add") { nav.pop(); add() }.padding(horizontal = 12.dp, vertical = 6.dp), color = Theme.signal, style = plain(26, FontWeight.Light))
            else BarWord("Add", { nav.pop(); add() })
        },
    ) {
        if (seats.isEmpty()) Text("房间里还没有会话。点 Add 把正在运行的会话拉进来。", Modifier.padding(Theme.Space.l), color = Theme.secondaryInk, style = plain(15))
        for ((node, of) in nodes) {
            FormSection(node.ifEmpty { app.profile?.name ?: "Mac" }) {
                of.forEachIndexed { i, seat -> FormRow(first = i == 0, onClick = { model.pressed(round) { card = seat.handle } }) { MemberRow(seat, model.detail?.claim(seat.handle)) } }
            }
        }
    }
}

@Composable
private fun androidx.compose.foundation.layout.RowScope.MemberRow(seat: RoomSeat, claim: RoomClaim?) {
    val classic = LocalLook.current.isClassic
    val look = LocalLook.current
    val holidayDecor = Theme.hasHolidayDecor
    Box(if (holidayDecor) Modifier.padding(top = 5.dp) else Modifier) {
        RoomAvatarView(seat, side = 26.dp)
        SeatStateMark(
            seat.state, mark = seat.mark,
            modifier = Modifier.align(Alignment.BottomEnd).offset(x = 5.dp, y = 5.dp).size(12.dp).background(Theme.raised, if (classic) RoundedCornerShape(6.dp) else androidx.compose.ui.graphics.RectangleShape),
        )
    }
    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text("@${seat.handle}", color = Theme.ink, style = if (classic) plain(15, FontWeight.SemiBold) else mono(15, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(
            androidx.compose.ui.text.buildAnnotatedString {
                pushStyle(androidx.compose.ui.text.SpanStyle(color = seat.wordColor()))
                append(seat.statusWord(look))
                pop()
                if (seat.blockedSays != null && seat.waitingSays == null) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = if (seat.mark == SeatState.Mark.Amber) Theme.waiting else Theme.secondaryInk))
                    append(" · ${seat.sayBlocked}")
                    pop()
                }
                if (seat.canAdd) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.secondaryInk))
                    append(" · Admin")
                    pop()
                }
                if (seat.muted) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.waiting))
                    append(" · Muted")
                    pop()
                }
                seat.unread?.takeIf { it > 0 }?.let {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.secondaryInk))
                    append(" · $it 未读")
                    pop()
                }
                if (seat.noKit) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.waiting))
                    append(" · No Kit")
                    pop()
                }
                if (seat.isRemote) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.secondaryInk))
                    append(" · ${seat.remoteNode}")
                    pop()
                } else if (seat.waitsForSession) {
                    pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.waiting))
                    append(" · 来自 ${seat.from}")
                    pop()
                }
            },
            style = mono(11),
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        // What it says it is changing (§9), until when: a word to the others, not a lock.
        claim?.let { Text("${if (classic) "" else "▸ "}${it.summary()} · until ${RoomWords.time(it.until)}", color = Theme.secondaryInk, style = mono(11), maxLines = 1, overflow = TextOverflow.MiddleEllipsis) }
    }
    seat.card?.agent?.takeIf { it.isNotEmpty() }?.let { RoomAgentMark(it) }
    seat.card?.color?.let { ProfileDot(it) }
}

/** Pure rules for live Model & Effort menus and Admin/End visibility on a room member's card (#5259, #5260, #6064, #6229). */
internal object SeatCardModelControls {
    fun canLiveSet(seat: RoomSeat, card: SeatCard): Boolean =
        seat.here && seat.terminal != null && card.sets == true &&
            seat.state != SeatState.Exited && seat.state != SeatState.Offline && !seat.waitsForSession

    fun canToggleAdmin(seat: RoomSeat): Boolean =
        !seat.isUser && seat.here && !seat.isRemote

    fun canEndSeat(seat: RoomSeat): Boolean =
        !seat.isUser && seat.here && !seat.isRemote

    fun canEditModel(seat: RoomSeat, card: SeatCard, options: List<TerminalModelOption>): Boolean =
        canLiveSet(seat, card) && options.isNotEmpty() && !seat.busyElsewhere && seat.state == SeatState.Idle && seat.visibleAsks == null

    fun canEditEffort(seat: RoomSeat, card: SeatCard, levels: List<String>): Boolean {
        if (!canLiveSet(seat, card) || levels.isEmpty() || seat.busyElsewhere || seat.visibleAsks != null) return false
        if (seat.state == SeatState.Idle) return true
        val whileWorking = TerminalModelMenu.levelTakenWhileWorking(card.agent, card.sets)
        return whileWorking == true && seat.state == SeatState.Busy
    }

    fun modelDisplay(card: SeatCard, options: List<TerminalModelOption>): String =
        RecordDisplay.modelDisplay(card.model, options) ?: "Default"

    fun effortDisplay(card: SeatCard): String =
        card.effort?.takeIf { it.isNotEmpty() }?.let(EffortDisplay::name) ?: "Default"
}

private data class SeatPickerMenu(val head: String?, val anchor: Rect, val actions: List<PixelBox.Action>)

/**
 * A member's card (§1 名片): its agent, model, profile, node, folder, how it asks, its state and who seated it; the
 * Chatroom Kit's one switch (§6), off for good for a session another session started; and what can be done with it.
 */
@Composable
private fun SeatCardPage(model: RoomPageModel, handle: String, drawn: Int, back: () -> Unit, mention: (String) -> Unit, close: () -> Unit) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val look = LocalLook.current
    val classic = look.isClassic
    val scope = rememberCoroutineScope()
    val seat = model.detail?.seat(handle)
    var busy by remember { mutableStateOf(false) }
    var confirmRemove by remember { mutableStateOf(false) }
    var confirmEnd by remember { mutableStateOf(false) }
    var confirmResetAvatar by remember { mutableStateOf(false) }
    var renaming by remember { mutableStateOf<String?>(null) }
    var pickerMenu by remember { mutableStateOf<SeatPickerMenu?>(null) }
    var remoteModels by remember(seat?.handle, seat?.terminal, seat?.isRemote) { mutableStateOf<RemoteSeatModels?>(null) }
    // Ensure terminal model/effort offers are loaded for both local seats and cross-node remote seats (#5259, #5260, #6229).
    LaunchedEffect(seat?.handle, seat?.terminal, seat?.isRemote, seat?.state == SeatState.Offline, app.api, demo) {
        val current = seat ?: return@LaunchedEffect
        if (!current.here || current.terminal == null) return@LaunchedEffect
        if (current.isRemote) {
            if (current.state == SeatState.Offline) return@LaunchedEffect
            if (demo && BuildConfig.DEBUG) {
                remoteModels = DemoRooms.remoteModels(current.handle)
            } else {
                val api = app.api ?: return@LaunchedEffect
                remoteModels = try {
                    api.remoteSeatModels(model.id, current.handle)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    null
                }
            }
        } else if (app.terminals.list == null) {
            app.refreshTerminals()
        }
    }
    // By its name: not once that may be another's.
    suspend fun run(work: suspend (com.agentswitch.kit.api.AgentSwitchAPI) -> Unit): Boolean = model.run(app.api, drawn, work)
    fun act(work: suspend (com.agentswitch.kit.api.AgentSwitchAPI) -> Unit) { scope.launch { busy = true; run(work); busy = false } }
    PixelBoxEffect(pickerMenu, { pickerMenu = null }) { menu ->
        PixelBox(head = menu.head, cancel = null, anchor = menu.anchor, width = 264.dp, actions = menu.actions)
    }
    PixelBoxEffect(confirmResetAvatar, { confirmResetAvatar = false }) {
        PixelBox(
            "把 @$handle 的头像恢复成默认？", PixelBox.Tone.Red, "像素风格回到它的方块脸，Classic 风格回到名字的首字母。",
            actions = listOf(PixelBox.Action("Reset", PixelBox.Action.Role.Destructive) { act { it.setSeatAvatar(model.id, handle, AvatarChoice.Reset, AvatarChoice.Reset) } }),
        )
    }
    fun end(now: Boolean, delete: Boolean = false) {
        scope.launch {
            busy = true
            var handing = false
            val done = run { handing = it.endSeat(handle, model.id, now = now, delete = delete).handingOver }
            busy = false
            if (!done) return@launch
            // One with unfinished tasks writes its handover note first, then ends by itself.
            if (handing) app.banner = "@$handle 还有没做完的活：正在等它写交接，最多两分钟，写完自动结束。" else back()
        }
    }
    FormPage("@$handle", leading = { BarBack(back, "Members") }) {
        // What it said alone (user #4742); one that left, too.
        @Composable fun only() = FormSection {
            FormRow(first = true, onClick = { model.pressed(drawn) { close(); model.lookAt(handle) } }) {
                Text("Show Messages", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                com.agentswitch.android.settings.Chevron()
            }
        }
        if (seat == null) {
            Text("这个成员已不在房间里。", Modifier.padding(Theme.Space.l), color = Theme.secondaryInk, style = plain(15))
            only()
            return@FormPage
        }
        FormSection {
            FormRow(first = true) {
                RoomAvatarView(seat, modifier = if (Theme.hasHolidayDecor) Modifier.padding(top = 10.dp) else Modifier, side = 36.dp)
                Text("@${seat.handle}", Modifier.weight(1f), color = Theme.ink, style = if (classic) plain(17, FontWeight.SemiBold) else mono(17, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
                SeatStateMark(seat.state, mark = seat.mark)
                seat.card?.color?.let { ProfileDot(it) }
            }
            model.error?.let { FormRow { Text(it, Modifier.weight(1f), color = Theme.failed, style = plain(13)) } }
        }
        only()
        val gone = seat.left != null
        // Brought with the room from another node (user #328): no session here, nothing to resume; one is given below.
        val brought = seat.waitsForSession
        // What it is at this turn (#1045, gap 3.2; cross-node remote proxy #6229), before what it is.
        if (!gone && !brought && !seat.isUser) seat.terminal?.let { SeatTurnSection(model, seat, it) }
        FormSection(footer = (if (brought) RoomCarry.cardSays(seat.from) else if (!gone) seat.state?.says else null) ?: if (seat.noKit) "这个会话启动时还没有 Chatroom Kit：恢复一次之后，它才能在房间里说话、被消息叫醒。" else null) {
            var first = true
            @Composable fun line(label: String, value: String, mono: Boolean = false, color: Color = Theme.secondaryInk) {
                FormRow(first = first) {
                    Text(label, color = Theme.ink, style = plain(16), maxLines = 1)
                    Text(value, Modifier.weight(1f), color = color, style = if (mono) code(13) else plain(16), textAlign = TextAlign.End, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                }
                first = false
            }
            seat.card?.let { c ->
                val terminalList = if (seat.isRemote) remoteModels?.asTerminalList() else app.terminals.list
                val profileId = c.profileId ?: "default"
                val modelOptions = terminalList?.profileModelList(c.agent, profileId)?.models
                    ?: terminalList?.models?.get(c.agent)
                    ?: emptyList()
                val effortLevels = EffortDisplay.levelsCurrent(terminalList, c.agent, c.model, profileId)
                val liveSet = SeatCardModelControls.canLiveSet(seat, c)
                val canEditModel = !busy && SeatCardModelControls.canEditModel(seat, c, modelOptions)
                val canEditEffort = !busy && SeatCardModelControls.canEditEffort(seat, c, effortLevels)
                val modelDisplay = SeatCardModelControls.modelDisplay(c, modelOptions)
                val effortWord = EffortDisplay.word(c.agent)
                val terminalId = seat.terminal

                fun pickModel(option: TerminalModelOption) {
                    val tid = terminalId ?: return
                    scope.launch {
                        busy = true
                        val ok = run {
                            if (seat.isRemote) it.setRemoteSeatModel(model.id, handle, option.id)
                            else it.setTerminalModel(tid, option.id)
                        }
                        busy = false
                        if (ok) {
                            delay(600)
                            model.refresh(app.api)
                            if (!seat.isRemote) app.terminals.refreshList(app.api)
                        }
                    }
                }

                fun pickEffort(level: String) {
                    val tid = terminalId ?: return
                    scope.launch {
                        busy = true
                        val ok = run {
                            if (seat.isRemote) it.setRemoteSeatEffort(model.id, handle, level)
                            else it.setTerminalEffort(tid, level)
                        }
                        busy = false
                        if (ok) {
                            delay(600)
                            model.refresh(app.api)
                            if (!seat.isRemote) app.terminals.refreshList(app.api)
                        }
                    }
                }

                line("Agent", RoomArt.agentName(c.agent))
                if (liveSet && modelOptions.isNotEmpty()) {
                    var modelBounds by remember { mutableStateOf(Rect.Zero) }
                    fun openModelPicker(anchor: Rect) {
                        val older = modelOptions.filter { it.older }
                        fun action(opt: TerminalModelOption) = PixelBox.Action((if (RecordDisplay.isCurrent(opt, c.model)) "✓ " else "") + opt.name) { pickModel(opt) }
                        val rows = modelOptions.filter { !it.older }.map(::action) +
                            if (older.isEmpty()) emptyList() else listOf(
                                PixelBox.Action("Older ▸") { pickerMenu = SeatPickerMenu("Older", anchor, older.map(::action)) },
                            )
                        pickerMenu = SeatPickerMenu("Model", anchor, rows)
                    }
                    FormRow(
                        Modifier.onGloballyPositioned { modelBounds = it.boundsInRoot() },
                        first = first,
                        onClick = if (canEditModel) ({ openModelPicker(modelBounds) }) else null,
                    ) {
                        Text("Model", color = Theme.ink, style = plain(16), maxLines = 1)
                        Text(
                            modelDisplay,
                            Modifier.weight(1f),
                            color = if (canEditModel) Theme.ink else Theme.secondaryInk,
                            style = plain(16),
                            textAlign = TextAlign.End,
                            maxLines = 1,
                            overflow = TextOverflow.MiddleEllipsis,
                        )
                        LookGlyph("▾", LookSymbol.ChevronDown, color = if (canEditModel) Theme.secondaryInk else Theme.inkDim, size = 12)
                    }
                    first = false
                } else {
                    line("Model", modelDisplay)
                }
                if (c.effort != null || (liveSet && effortLevels.isNotEmpty())) {
                    val effortDisplay = SeatCardModelControls.effortDisplay(c)
                    if (liveSet && effortLevels.isNotEmpty()) {
                        var effortBounds by remember { mutableStateOf(Rect.Zero) }
                        fun openEffortPicker(anchor: Rect) {
                            val rows = effortLevels.map { level ->
                                PixelBox.Action((if (level == c.effort) "✓ " else "") + EffortDisplay.name(level)) { pickEffort(level) }
                            }
                            pickerMenu = SeatPickerMenu(effortWord, anchor, rows)
                        }
                        FormRow(
                            Modifier.onGloballyPositioned { effortBounds = it.boundsInRoot() },
                            first = first,
                            onClick = if (canEditEffort) ({ openEffortPicker(effortBounds) }) else null,
                        ) {
                            Text(effortWord, color = Theme.ink, style = plain(16), maxLines = 1)
                            Text(
                                effortDisplay,
                                Modifier.weight(1f),
                                color = if (canEditEffort) Theme.ink else Theme.secondaryInk,
                                style = plain(16),
                                textAlign = TextAlign.End,
                                maxLines = 1,
                                overflow = TextOverflow.MiddleEllipsis,
                            )
                            LookGlyph("▾", LookSymbol.ChevronDown, color = if (canEditEffort) Theme.secondaryInk else Theme.inkDim, size = 12)
                        }
                        first = false
                    } else {
                        line(effortWord, effortDisplay)
                    }
                }
                line("Profile", c.profile ?: "Default")
                line("Node", c.node ?: app.profile?.name ?: "Mac")
                line("Folder", PathDisplay.short(c.cwd), mono = true)
                c.mode?.let { line("Mode", lookWord(it)) }
            }
            line("State", if (gone) "Left" else seat.statusWord(look), color = if (gone) Theme.secondaryInk else seat.wordColor())
            // A message for it waits: for what (the service's `sayBlocked`), in a line that shows it whole.
            if (!gone) seat.blockedOnCard?.let { why ->
                FormRow { Text(why, Modifier.weight(1f), color = if (seat.mark == SeatState.Mark.Amber) Theme.waiting else Theme.secondaryInk, style = plain(14)) }
            }
            if (seat.noKit) line("Kit", "No Kit", color = Theme.waiting)
            if (seat.canAdd) line("Role", "Admin")
            if (seat.muted) line("Muted", "by @${seat.mutedBy ?: "?"}", color = Theme.waiting)
            line("Seated By", RoomWords.who(seat.addedBy))
            if (!gone) seat.unread?.let { line("Unread", if (it == 0) "全部已读" else "$it 条") }
            seat.visibleAsks?.let { line("Asks", it.title, color = Theme.waiting) }
            seat.stats?.let { line("Room Cost", it.says) }
        }
        // What it says it is changing (§9): every path it named, and until when.
        if (!gone) model.detail?.claim(handle)?.let { claim ->
            FormSection("Changing", footer = claim.why?.let { "原因：$it。" }) {
                claim.paths.forEachIndexed { i, path ->
                    FormRow(first = i == 0) { Text(path, Modifier.weight(1f), color = Theme.ink, style = code(13), maxLines = 1, overflow = TextOverflow.MiddleEllipsis) }
                }
                FormRow {
                    Text("Until", color = Theme.ink, style = plain(16), maxLines = 1)
                    Text(RoomWords.time(claim.until), Modifier.weight(1f), color = Theme.secondaryInk, style = plain(16), textAlign = TextAlign.End, maxLines = 1)
                }
            }
        }
        // Taken back to before a message (user #288; on the phone #888): what happened; its own edits put back to that
        // moment, asked first (Claude Code's: the others keep no record of them); the mark seen.
        seat.rewound?.let { r ->
            // The room may be read first, whose the name is (review #4851): that it waits, and that it may be tried again.
            var looking by remember { mutableStateOf(false) }
            var missed by remember { mutableStateOf(false) }
            FormSection("Rewound") {
                FormRow(first = true) { Text(r.says, Modifier.weight(1f), color = if (r.marked) Theme.waiting else Theme.secondaryInk, style = plain(14)) }
                if (seat.card?.agent == "claude-code") FormRow(Modifier.alpha(if (busy) 0.4f else 1f), onClick = if (busy) null else ({
                    scope.launch {
                        busy = true
                        looking = true
                        val shown = model.filesBack(app.api, drawn, handle)
                        busy = false
                        looking = false
                        missed = shown == null
                        if (shown != null) nav.present("rewindfiles:${model.id}:$handle") { FilesBackPage(model, handle, drawn, shown) }
                    }
                })) {
                    Text("Rewind Files…", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    if (looking) Text("正在读取", color = Theme.secondaryInk, style = plain(14))
                    else if (missed) Text("没读到，点这里重试", color = Theme.failed, style = plain(14))
                    Text("›", color = Theme.inkDim, style = plain(18))
                }
                if (r.marked) FormRow(Modifier.alpha(if (busy) 0.4f else 1f), onClick = if (busy) null else ({ act { it.rewindSeen(handle, model.id) } })) {
                    Text("Got It", color = Theme.signal, style = plain(16))
                }
            }
        }
        if (brought) {
            LaunchedEffect(Unit) { app.refreshTerminals() }
            val seated = model.detail?.seats?.filter { it.here && !it.isRemote }?.mapNotNull { it.terminal }?.toSet() ?: emptySet()
            val free = app.terminals.terminals.filter { it.isRunning && it.id !in seated }.sortedByDescending { maxOf(it.lastOutputAt, it.createdAt) }
            FormSection("Give It a Session", footer = if (free.isEmpty()) "这个节点上没有空闲的会话，先开一个终端。" else null) {
                free.forEachIndexed { i, t ->
                    FormRow(Modifier.alpha(if (busy) 0.4f else 1f), first = i == 0, onClick = if (busy) null else ({ act { it.takeSeat(handle, model.id, t.id) } })) {
                        RoomAgentMark(t.harness)
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text(t.name, color = Theme.ink, style = plain(15), maxLines = 1, overflow = TextOverflow.Ellipsis)
                            Text(PathDisplay.short(t.cwd), color = Theme.secondaryInk, style = code(12), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                        }
                    }
                }
            }
        }
        if (!gone) {
            if (!seat.isRemote) {
                FormSection {
                    val can = !busy && SeatCardModelControls.canToggleAdmin(seat)
                    fun set(on: Boolean) { scope.launch { busy = true; run { it.setSeat(handle, model.id, on) }; busy = false } }
                    FormRow(Modifier.alpha(if (can) 1f else 0.4f), first = true, onClick = if (can) ({ set(!seat.canAdd) }) else null) {
                        Text("Admin", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                        com.agentswitch.android.design.LookSwitch(checked = seat.canAdd, onCheckedChange = if (can) ({ on: Boolean -> set(on) }) else null, enabled = can)
                    }
                }
            }
            // What goes on with it: mention, its terminal, its name here, back from an end, its voice.
            val dim = Modifier.alpha(if (busy) 0.4f else 1f)
            FormSection(footer = if (seat.muted) "已禁言（@${seat.mutedBy ?: "?"}）：还能读、还能工作，但不能发消息、不能写置顶笔记。" else null) {
                FormRow(first = true, onClick = { model.pressed(drawn) { mention(handle) } }) { Text("Mention", color = Theme.ink, style = plain(16)) }
                // Its avatar, one for each look, the same in every room (RoomAvatarSheet).
                if (seat.terminal != null) FormRow(onClick = { model.pressed(drawn) { nav.present("roomavatar:${model.id}:$handle") { RoomAvatarSheet(model, handle, drawn) } } }) {
                    Text("Avatar", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                    RoomAvatarView(seat, side = 22.dp)
                    Text("›", color = Theme.inkDim, style = plain(18))
                }
                // Both looks at once; one look's alone is in the sheet.
                if (seat.terminal != null && seat.avatar.let { it?.pixel != null || it?.classic != null }) FormRow(dim, onClick = if (busy) null else ({ confirmResetAvatar = true })) {
                    Text("Reset Avatar", color = Theme.failed, style = plain(16))
                }
                val terminal = seat.terminal
                if (!seat.isRemote && terminal != null && seat.state != SeatState.Exited && app.terminals.terminals.any { it.id == terminal }) {
                    FormRow(onClick = { model.pressed(drawn) { close(); nav.popToRoot(); app.openTerminal(terminal) } }) { Text("Open Terminal", color = Theme.ink, style = plain(16)) }
                }
                if (!brought && !seat.isRemote && (seat.state == SeatState.Exited || seat.noKit)) {
                    FormRow(dim, onClick = if (busy) null else ({ act { it.resumeSeat(handle, model.id) } })) {
                        Text("恢复", Modifier.weight(1f), color = agentInk, style = plain(16))
                        Text("同一个会话、同一个目录", color = Theme.secondaryInk, style = plain(13), maxLines = 1)
                    }
                }
                FormRow(dim, onClick = if (busy) null else ({ act { it.setSeatMuted(handle, model.id, !seat.muted) } })) {
                    Text(if (seat.muted) "解除禁言" else "禁言", color = Theme.ink, style = plain(16))
                }
                val name = renaming
                if (name == null) {
                    FormRow(dim, onClick = if (busy) null else ({ renaming = handle })) { Text("Rename…", color = Theme.ink, style = plain(16)) }
                } else {
                    FormRow {
                        PlainField(name, { renaming = it }, Modifier.weight(1f), placeholder = "这个房间里的新名字", keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
                        BarWord("Save", {
                            val next = name.trim()
                            scope.launch {
                                busy = true
                                var now: String? = null
                                val done = run { now = it.renameSeat(handle, model.id, next).handle }
                                busy = false
                                if (done) { renaming = null; if (now != null && now != handle) back() }
                            }
                        }, enabled = !busy && name.isNotBlank() && name.trim() != handle, color = agentInk)
                    }
                }
            }
            // What takes it out, in the order of how much they undo (remote seats can only be kicked, never ended locally).
            FormSection {
                FormRow(dim, first = true, onClick = if (busy) null else ({ confirmRemove = true })) { Text("踢出", color = Theme.failed, style = plain(16)) }
                if (SeatCardModelControls.canEndSeat(seat)) {
                    FormRow(dim, onClick = if (busy) null else ({ confirmEnd = true })) { Text("结束", color = Theme.failed, style = plain(16)) }
                }
            }
        }
    }
    PixelBoxEffect(confirmEnd, { confirmEnd = false }) {
        PixelBox(
            head = "End", tone = PixelBox.Tone.Red,
            message = "结束 @$handle：移出房间并关掉它的终端，对话记录留着，之后还能恢复。它还有没做完的活时，先在房间里写交接（最多两分钟）再结束；End Now 不等交接。Delete Record 连对话记录一起删，无法恢复。",
            actions = listOf(
                PixelBox.Action("End", PixelBox.Action.Role.Destructive) { end(now = false) },
                PixelBox.Action("End Now", PixelBox.Action.Role.Destructive) { end(now = true) },
                PixelBox.Action("Delete Record", PixelBox.Action.Role.Destructive) { end(now = true, delete = true) },
            ),
        )
    }
    PixelBoxEffect(confirmRemove, { confirmRemove = false }) {
        PixelBox(
            head = "Kick", tone = PixelBox.Tone.Red, message = "把 @$handle 踢出房间？它的会话继续运行；还没交到它手上的消息不再投递。",
            actions = listOf(PixelBox.Action("Kick", PixelBox.Action.Role.Destructive) {
                scope.launch {
                    busy = true
                    val done = run { it.unseat(handle, model.id) }
                    busy = false
                    if (done) back()
                }
            }),
        )
    }
}

/** What the sessions sheet is for: a new room (a name and a topic first), or more sessions for a room there is. */
sealed class RoomSessionsPurpose {
    data object Create : RoomSessionsPurpose()
    data class Add(
        val room: String,
        val seated: Set<String>,
        /** Already-seated remote sessions keyed by `(nodeName, terminalId)` (#6064). */
        val seatedRemote: Set<Pair<String, String>> = emptySet(),
    ) : RoomSessionsPurpose() {
        companion object {
            fun of(room: String, sessions: List<RoomSeat>?): Add {
                val active = sessions?.filter { it.here } ?: emptyList()
                val local = active.filter { !it.isRemote }.mapNotNull { it.terminal }.toSet()
                val remote = active.filter { it.isRemote }.mapNotNull { s ->
                    val node = s.remoteNode ?: return@mapNotNull null
                    val tid = s.terminal ?: return@mapNotNull null
                    node to tid
                }.toSet()
                return Add(room = room, seated = local, seatedRemote = remote)
            }
        }
    }
}

/**
 * The sessions running on the Mac shown (and any mutually-paired remote peers; #6064), to seat: with a name and a
 * topic first for a new room (`New`), or the ones not seated yet for a room there is (`Add Sessions`). When no
 * paired remote peers exist, the sheet stays identical to local-only mode.
 */
@Composable
fun RoomSessionsSheet(purpose: RoomSessionsPurpose, onDone: (String) -> Unit = {}) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val demoScreen = if (demo) LocalDemoScreen.current else null
    val scope = rememberCoroutineScope()
    val classic = LocalLook.current.isClassic
    val creating = purpose is RoomSessionsPurpose.Create
    var name by remember { mutableStateOf("") }
    var topic by remember { mutableStateOf("") }
    var picked by remember { mutableStateOf(setOf<String>()) }
    var pickedRemote by remember { mutableStateOf(setOf<Pair<String, String>>()) }
    var canAdd by remember { mutableStateOf(false) }
    val api = app.api
    val connected = app.connection.endpoint != null
    // Paired remote nodes from `GET /rooms/peers` (empty on older Macs or when none are mutually paired).
    var peers by remember { mutableStateOf<List<RoomPeer>>(if (demo && BuildConfig.DEBUG) DemoRooms.peers(demoScreen) else emptyList()) }
    var peersLoading by remember { mutableStateOf(demo && BuildConfig.DEBUG && demoScreen == "roomaddpeersloading") }
    var peersError by remember {
        mutableStateOf(
            if (demo && BuildConfig.DEBUG && demoScreen == "roomaddpeerserror") "网络错误：timeout" else null,
        )
    }
    var peersReload by remember { mutableIntStateOf(0) }
    var handledPeersReload by remember { mutableIntStateOf(0) }
    var loadedPeersApi by remember { mutableStateOf<AgentSwitchAPI?>(null) }
    var hasLoadedPeers by remember { mutableStateOf(false) }
    // Null: local Mac; non-null: `RoomPeer.id`.
    var selectedNodeId by remember {
        mutableStateOf(
            if (demo && BuildConfig.DEBUG && demoScreen == "roomaddpeers") DemoRooms.peers(demoScreen).firstOrNull { it.online }?.id else null,
        )
    }
    // Sessions to start and seat with it (the Mac's, user #504): each an agent in a folder, under a profile.
    var fresh by remember { mutableStateOf(listOf<com.agentswitch.kit.api.NewTerminalRequest>()) }
    // The search over the sessions to pick: by name, agent, model, profile and folder (RoomSessionSearch).
    var query by remember { mutableStateOf("") }
    var working by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val seated = (purpose as? RoomSessionsPurpose.Add)?.seated ?: emptySet()
    val seatedRemote = (purpose as? RoomSessionsPurpose.Add)?.seatedRemote ?: emptySet()
    val terminals = app.terminals.terminals.filter { it.isRunning && it.id !in seated }.sortedByDescending { maxOf(it.lastOutputAt, it.createdAt) }
    // The ones the search leaves; picked ones the search hides stay picked.
    val shown = RoomSessionSearch.filter(terminals, query)
    val selectedPeer = selectedNodeId?.let { id -> peers.firstOrNull { it.id == id } }
    val remoteTerminals = remember(selectedPeer, seatedRemote) {
        val peer = selectedPeer ?: return@remember emptyList()
        if (!peer.online) emptyList()
        else peer.terminals.filter { (peer.name to it.id) !in seatedRemote }
    }
    val shownRemote = remember(remoteTerminals, query) { RoomPeerSearch.filter(remoteTerminals, query) }
    val totalPicked = picked.size + pickedRemote.size + fresh.size
    val ready = !working && (if (creating) name.isNotBlank() else totalPicked > 0)

    /** The sessions asked for, started and seated in `room`; what went wrong with any of them, in words. */
    suspend fun start(api: com.agentswitch.kit.api.AgentSwitchAPI, room: String): List<String> {
        val problems = ArrayList<String>()
        val asked = fresh.size
        for (one in fresh) {
            try {
                val made = api.createTerminal(one)
                api.seat(made.id, room, canAdd = if (!creating && canAdd) true else null)
                fresh = fresh - one
            } catch (e: CancellationException) { throw e } catch (e: Exception) { problems += "${one.cwd}：${e.message ?: e.javaClass.simpleName}" }
        }
        if (problems.size < asked) app.refreshTerminals()
        return problems
    }

    /** Seats every picked remote session via `POST /rooms/:id/seats { nodeId, terminal }` (no `canAdd`). */
    suspend fun seatRemote(api: com.agentswitch.kit.api.AgentSwitchAPI, room: String): List<String> {
        val problems = ArrayList<String>()
        for (pair in pickedRemote.toList()) {
            val (nodeId, termId) = pair
            try {
                api.seat(terminal = termId, room = room, nodeId = nodeId)
                pickedRemote = pickedRemote - pair
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                problems += e.message ?: e.javaClass.simpleName
            }
        }
        return problems
    }

    // Refresh local terminals and paired remote nodes in parallel whenever `app.api` or connection readiness changes (#6564).
    LaunchedEffect(api, connected) {
        if (demo && BuildConfig.DEBUG) return@LaunchedEffect
        if (api != null && (connected || app.terminals.terminals.isEmpty())) {
            app.refreshTerminals()
        }
    }

    LaunchedEffect(api, connected, peersReload) {
        if (demo && BuildConfig.DEBUG) {
            peers = DemoRooms.peers(demoScreen)
            peersLoading = demoScreen == "roomaddpeersloading"
            peersError = if (demoScreen == "roomaddpeerserror") "网络错误：timeout" else null
            return@LaunchedEffect
        }
        val manualRetry = peersReload != handledPeersReload
        handledPeersReload = peersReload
        if (api !== loadedPeersApi) {
            loadedPeersApi = api
            hasLoadedPeers = false
            peers = emptyList()
            peersError = null
            selectedNodeId = null
            pickedRemote = emptySet()
        }
        if (api == null) {
            peersLoading = false
            peersError = null
            return@LaunchedEffect
        }
        // Keep already-loaded peers (including empty) during a brief disconnect until reconnect or explicit Retry.
        if (!connected && hasLoadedPeers && !manualRetry) return@LaunchedEffect
        peersLoading = true
        peersError = null
        try {
            val outcome = RoomPeersLoader.load { api.roomPeers() }
            if (!app.isCurrent(api)) return@LaunchedEffect
            when (outcome) {
                is RoomPeersOutcome.Loaded -> {
                    hasLoadedPeers = true
                    peers = outcome.peers
                    peersError = null
                    selectedNodeId = RoomPeersLoader.pruneSelectedNode(selectedNodeId, outcome.peers)
                    pickedRemote = RoomPeersLoader.prunePickedRemote(pickedRemote, outcome.peers)
                }
                is RoomPeersOutcome.Failed -> {
                    peersError = outcome.message
                }
            }
        } finally {
            if (app.isCurrent(api)) peersLoading = false
        }
    }

    fun go() {
        val api = app.api ?: run { error = "未连接 Mac。"; return }
        val leave = nav.leaveLater { app.isCurrent(api) }
        scope.launch {
            working = true
            try {
                when (purpose) {
                    is RoomSessionsPurpose.Create -> {
                        val made = api.createRoom(name.trim(), topic.trim(), terminals.map { it.id }.filter { it in picked })
                        val problems = made.problems + seatRemote(api, made.room.id) + start(api, made.room.id)
                        app.rooms.refresh(api)
                        // Made on the Mac it was asked of: another one shown meanwhile opens no room of it.
                        if (!app.isCurrent(api)) return@launch
                        // The room is made; a session that could not be started or seated is said, not lost.
                        if (problems.isNotEmpty()) app.banner = problems.joinToString("\n")
                        leave()
                        onDone(made.room.id)
                        app.openRoomRequest = made.room.id
                    }
                    is RoomSessionsPurpose.Add -> {
                        val problems = ArrayList<String>()
                        for (id in terminals.map { it.id }.filter { it in picked }) {
                            try {
                                api.seat(id, purpose.room, canAdd = if (canAdd) true else null)
                                picked = picked - id
                            } catch (e: CancellationException) { throw e } catch (e: Exception) { problems += e.message ?: e.javaClass.simpleName }
                        }
                        problems += seatRemote(api, purpose.room)
                        problems += start(api, purpose.room)
                        if (!app.isCurrent(api)) return@launch
                        onDone(purpose.room)
                        if (problems.isEmpty()) leave() else error = problems.joinToString("\n")
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                error = e.message ?: e.javaClass.simpleName
            } finally {
                working = false
            }
        }
    }

    FormPage(
        if (creating) "New Room" else "Add Sessions",
        leading = { BarWord("Cancel", { nav.pop() }, color = agentInk) },
        trailing = { BarWord(if (creating) "Create" else if (totalPicked > 1) "Add $totalPicked" else "Add", { go() }, enabled = ready, color = agentInk) },
    ) {
        if (creating) RoomNameFields(name, { name = it }, topic, { topic = it })
        if (peers.isNotEmpty()) {
            fun selectNode(next: String?) {
                if (selectedNodeId == next) return
                selectedNodeId = next
                picked = emptySet()
                pickedRemote = emptySet()
                fresh = emptyList()
                canAdd = false
                query = ""
            }
            FormSection("Node") {
                val localSelected = selectedPeer == null
                val localCount = picked.size + fresh.size
                FormRow(first = true, onClick = { selectNode(null) }) {
                    if (!classic) Text(if (localSelected) "<x>" else "< >", color = if (localSelected) Theme.signal else Theme.inkDim, style = mono(13, if (localSelected) FontWeight.SemiBold else FontWeight.Normal))
                    Text(app.profile?.name ?: "This Mac", Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(if (localCount > 0) "Local · $localCount" else "Local", color = Theme.secondaryInk, style = mono(12))
                    if (classic && localSelected) Text("✓", color = Theme.signal, style = plain(16, FontWeight.SemiBold))
                }
                for (peer in peers) {
                    val on = selectedPeer?.id == peer.id
                    val peerPicked = pickedRemote.count { it.first == peer.id }
                    val rowMod = if (peer.online) Modifier else Modifier.alpha(0.45f)
                    FormRow(rowMod, onClick = if (peer.online) ({ selectNode(peer.id) }) else null) {
                        if (!classic) Text(if (on) "<x>" else "< >", color = if (on) Theme.signal else Theme.inkDim, style = mono(13, if (on) FontWeight.SemiBold else FontWeight.Normal))
                        Text(peer.name, Modifier.weight(1f), color = Theme.ink, style = plain(16), maxLines = 1, overflow = TextOverflow.Ellipsis)
                        if (!peer.online) {
                            Text("Offline", color = Theme.inkDim, style = mono(12))
                        } else {
                            val label = if (peerPicked > 0) "$peerPicked selected" else "${peer.terminals.size} running"
                            Text(label, color = Theme.secondaryInk, style = mono(12))
                            if (classic && on) Text("✓", color = Theme.signal, style = plain(16, FontWeight.SemiBold))
                        }
                    }
                }
                peersError?.let { msg ->
                    FormRow {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text("Couldn't refresh paired nodes", color = Theme.ink, style = plain(14, FontWeight.Medium))
                            Text(msg, color = Theme.secondaryInk, style = plain(12), maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                        Text(
                            if (classic) "Retry" else "[Retry]",
                            Modifier
                                .clickable(enabled = !peersLoading, role = Role.Button) { peersReload++ }
                                .padding(horizontal = 6.dp, vertical = 4.dp),
                            color = agentInk,
                            style = if (classic) plain(14, FontWeight.Medium) else mono(13, FontWeight.SemiBold),
                        )
                    }
                }
            }
        } else if (peersLoading || peersError != null) {
            FormSection("Node") {
                if (peersLoading) {
                    FormRow(first = true) {
                        BrailleSpinner(color = Theme.secondaryInk)
                        Text("Checking paired nodes…", Modifier.weight(1f), color = Theme.secondaryInk, style = plain(14))
                    }
                } else {
                    FormRow(first = true) {
                        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                            Text("Couldn't load paired nodes", color = Theme.ink, style = plain(14, FontWeight.Medium))
                            Text(peersError.orEmpty(), color = Theme.secondaryInk, style = plain(12), maxLines = 2, overflow = TextOverflow.Ellipsis)
                        }
                        Text(
                            if (classic) "Retry" else "[Retry]",
                            Modifier
                                .clickable(enabled = !peersLoading, role = Role.Button) { peersReload++ }
                                .padding(horizontal = 6.dp, vertical = 4.dp),
                            color = agentInk,
                            style = if (classic) plain(14, FontWeight.Medium) else mono(13, FontWeight.SemiBold),
                        )
                    }
                }
            }
        }
        if (selectedPeer == null) {
            // New sessions, started with it: an agent in a folder each; `New Session` adds one more.
            FormSection("New Sessions") {
                fresh.forEachIndexed { i, one ->
                    FormRow(first = i == 0) {
                        RoomAgentMark(one.harness)
                        Text(one.cwd, Modifier.weight(1f), color = Theme.ink, style = mono(14), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
                        Text("×", Modifier.clickable(role = Role.Button, onClickLabel = "Remove") { fresh = fresh - one }.padding(horizontal = 6.dp), color = Theme.secondaryInk, style = mono(17))
                    }
                }
                FormRow(first = fresh.isEmpty(), onClick = { nav.present("roomnewsession") { com.agentswitch.android.terminals.NewTerminalSheet(started = {}, forRoom = { fresh = fresh + it }) } }) {
                    Text("New Session", Modifier.weight(1f), color = agentInk, style = plain(16))
                    Text("›", color = Theme.inkDim, style = plain(18))
                }
            }
            if (!creating) {
                FormSection {
                    FormRow(first = true, onClick = { canAdd = !canAdd }) {
                        Text("Admin", Modifier.weight(1f), color = Theme.ink, style = plain(16))
                        com.agentswitch.android.design.LookSwitch(checked = canAdd, onCheckedChange = { canAdd = it })
                    }
                }
            }
            FormSection("Running Sessions") {
                if (terminals.isNotEmpty()) {
                    FormRow(first = true) {
                        if (classic) LookSymbolIcon(LookSymbol.Magnifier, side = 16.dp, color = Theme.inkDim)
                        else Text("/", color = Theme.signal, style = mono(15, FontWeight.Bold))
                        PlainField(query, { query = it }, Modifier.weight(1f), placeholder = "Search", keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
                    }
                }
                if (shown.isEmpty()) {
                    FormRow(first = terminals.isEmpty()) {
                        Text(if (terminals.isNotEmpty()) "没有找到匹配的会话。" else if (creating) "没有开着的终端。可以先建房间，之后再拉会话。" else "没有可以拉进来的会话：开着的终端都已在房间里。", Modifier.weight(1f), color = Theme.secondaryInk, style = plain(15))
                    }
                }
                shown.forEach { t ->
                    FormRow(first = false, onClick = { picked = if (t.id in picked) picked - t.id else picked + t.id }) { SessionRow(t, t.id in picked) }
                }
            }
        } else {
            FormSection("Running Sessions · ${selectedPeer.name}") {
                if (remoteTerminals.isNotEmpty()) {
                    FormRow(first = true) {
                        if (classic) LookSymbolIcon(LookSymbol.Magnifier, side = 16.dp, color = Theme.inkDim)
                        else Text("/", color = Theme.signal, style = mono(15, FontWeight.Bold))
                        PlainField(query, { query = it }, Modifier.weight(1f), placeholder = "Search", keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
                    }
                }
                if (shownRemote.isEmpty()) {
                    FormRow(first = remoteTerminals.isEmpty()) {
                        Text(
                            if (remoteTerminals.isNotEmpty()) "没有找到匹配的会话。" else "该节点目前没有可拉入的运行中会话。",
                            Modifier.weight(1f),
                            color = Theme.secondaryInk,
                            style = plain(15),
                        )
                    }
                }
                shownRemote.forEach { t ->
                    val key = selectedPeer.id to t.id
                    FormRow(first = false, onClick = { pickedRemote = if (key in pickedRemote) pickedRemote - key else pickedRemote + key }) {
                        PeerSessionRow(t, key in pickedRemote)
                    }
                }
            }
        }
        error?.let { Text(it, Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.m), color = Theme.failed, style = plain(13)) }
    }
}

@Composable
private fun androidx.compose.foundation.layout.RowScope.PeerSessionRow(t: RoomPeerTerminal, on: Boolean) {
    if (LocalLook.current.isClassic) LookSymbolIcon(if (on) LookSymbol.CheckCircleFill else LookSymbol.Circle, side = 20.dp, color = if (on) Theme.signal else Theme.inkDim)
    else Text(if (on) "[x]" else "[ ]", color = if (on) Theme.ink else Theme.inkDim, style = mono(14))
    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(t.name, color = Theme.ink, style = plain(15, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
        val sub = listOfNotNull(
            t.workdir.takeIf { it.isNotBlank() }?.let(PathDisplay::short),
            t.model?.takeIf { it.isNotBlank() }?.let { com.agentswitch.kit.feed.ModelName.display(it) },
        ).joinToString(" · ")
        if (sub.isNotEmpty()) Text(sub, color = Theme.secondaryInk, style = code(11), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
    }
    RoomAgentMark(t.harness)
    TerminalStatusMark(t.terminalStatus)
}

@Composable
private fun androidx.compose.foundation.layout.RowScope.SessionRow(t: TerminalInfo, on: Boolean) {
    if (LocalLook.current.isClassic) LookSymbolIcon(if (on) LookSymbol.CheckCircleFill else LookSymbol.Circle, side = 20.dp, color = if (on) Theme.signal else Theme.inkDim)
    else Text(if (on) "[x]" else "[ ]", color = if (on) Theme.ink else Theme.inkDim, style = mono(14))
    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(t.name, color = Theme.ink, style = plain(15, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis)
        Text(PathDisplay.short(t.workdir), color = Theme.secondaryInk, style = code(11), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
    }
    RoomAgentMark(t.harness)
    t.profile?.color?.let { ProfileDot(it) }
    TerminalStatusMark(if (t.permissions.isEmpty()) t.status else TerminalStatus.Waiting)
}

/** A room's name and its topic, as two rows of one group. */
@Composable
private fun RoomNameFields(name: String, onName: (String) -> Unit, topic: String, onTopic: (String) -> Unit) {
    FormSection("Room") {
        FormRow(first = true) {
            PlainField(name, onName, Modifier.weight(1f), placeholder = "Name", keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false))
        }
        FormRow {
            PlainField(topic, onTopic, Modifier.weight(1f).heightIn(max = 80.dp), placeholder = "一句话，进来的成员先读到", singleLine = false)
        }
    }
}

/** A channel's name, topic, and per-channel Reduce Interruptions override (#5424). */
@Composable
fun RoomEditSheet(model: RoomPageModel) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    LoadMacRooms()
    val initialName = remember { model.detail?.room?.name ?: "" }
    val initialTopic = remember { model.detail?.room?.topic ?: "" }
    val initialQuiet = remember { RoomQuiet.of(model.detail?.room?.quiet) }
    var name by remember { mutableStateOf(initialName) }
    var topic by remember { mutableStateOf(initialTopic) }
    var quiet by remember { mutableStateOf(initialQuiet) }
    var working by remember { mutableStateOf(false) }
    val globalQuiet = app.roomSettings.settings?.quietMentions
    val quietFooter = when (quiet) {
        RoomQuiet.Default -> globalQuiet?.let {
            "Follows this Mac's global setting (currently ${if (it) "On" else "Off"})."
        } ?: "Follows this Mac's global Reduce Interruptions setting."
        RoomQuiet.On -> "Agents only @you for key decisions or blockers in this channel."
        RoomQuiet.Off -> "Agents @you normally in this channel, even when Reduce Interruptions is on globally."
    }
    FormPage(
        "Channel Settings",
        leading = { BarWord("Cancel", { nav.pop() }, color = agentInk) },
        trailing = {
            BarWord("Save", {
                scope.launch {
                    val nextName = name.trim().takeIf { it != initialName }
                    val nextTopic = topic.trim().takeIf { it != initialTopic }
                    val nextQuiet = quiet.takeIf { it != initialQuiet }
                    if (nextName == null && nextTopic == null && nextQuiet == null) {
                        nav.pop()
                        return@launch
                    }
                    working = true
                    val done = model.run(app.api) {
                        it.updateRoom(model.id, name = nextName, topic = nextTopic, quiet = nextQuiet)
                    }
                    working = false
                    if (done) nav.pop()
                }
            }, enabled = !working && name.isNotBlank(), color = agentInk)
        },
    ) {
        RoomNameFields(name, { name = it }, topic, { topic = it })
        FormSection("Reduce Interruptions", footer = quietFooter) {
            FormRow(first = true) {
                val choices = RoomQuiet.entries
                Segmented(choices.map { it.label }, choices.indexOf(quiet), { quiet = choices[it] })
            }
        }
        model.error?.let { Text(it, Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.m), color = Theme.failed, style = plain(13)) }
    }
}

/**
 * The room's pinned notes (§9): one text every member reads and writes — what was agreed. Read here, and written whole
 * with `Save`; a session writes them with its own tool, so what is shown is what the Mac had when the sheet opened.
 */
@Composable
fun RoomNotesSheet(model: RoomPageModel) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    val had = remember { model.detail?.notes }
    var text by remember { mutableStateOf(had?.text ?: "") }
    var working by remember { mutableStateOf(false) }
    val changed = text.trimEnd() != (had?.text ?: "")
    FormPage(
        "Notes",
        leading = { BarWord(if (changed) "Cancel" else "Done", { nav.pop() }, color = agentInk) },
        trailing = {
            BarWord("Save", {
                scope.launch {
                    working = true
                    val done = model.run(app.api) { it.setRoomNotes(model.id, text) }
                    working = false
                    if (done) nav.pop()
                }
            }, enabled = changed && !working, color = agentInk)
        },
    ) {
        FormSection(
            "Pinned Notes",
            footer = (had?.let { "上次由 ${if (it.by == RoomSeat.you) "你" else "@${it.by}"} 写于 ${RoomWords.day(it.at)} ${RoomWords.time(it.at)}。" } ?: "还没有置顶笔记。") +
                "所有成员都能读、能改：约定、接口、待办写在这里。保存会整份替换。",
        ) {
            FormRow(first = true) {
                PlainField(text, { text = it }, Modifier.weight(1f).heightIn(min = 160.dp), placeholder = "约定、接口、待办…", style = plain(15), singleLine = false)
            }
        }
        model.error?.let { Text(it, Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.m), color = Theme.failed, style = plain(13)) }
    }
}

/**
 * 退代码 (user #290; on the phone #888): what putting a member's own edits back to the moment it was taken back to
 * would do — each file restored or removed — asked before it is done. One changed since by someone else is left unless
 * the user chooses to put back all (the Mac's `FilesBackSheet`).
 */
@Composable
fun FilesBackPage(model: RoomPageModel, handle: String, drawn: Int, shown: com.agentswitch.kit.api.RewindPreview) {
    val files = shown.files
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    var busy by remember { mutableStateOf(false) }
    val key = "rewindfiles:${model.id}:$handle"
    // Of the member it was opened for: the name may be another's now.
    LaunchedEffect(model.round) { if (model.round != drawn) nav.dismiss(key) }
    fun put(force: Boolean) {
        scope.launch {
            busy = true
            val over = model.putFilesBack(app.api, drawn, handle, shown, force)
            busy = false
            if (over) nav.dismiss(key)
        }
    }
    val canPut = !busy && files.any { !it.changed && it.unknown != true }
    FormPage(
        "Rewind Files",
        leading = { BarWord("Cancel", onClick = { nav.dismiss(key) }) },
        trailing = { BarWord("Restore", onClick = { put(false) }, enabled = canPut, color = Theme.signal) },
    ) {
        FormSection("@$handle") {
            if (files.isEmpty()) FormRow(first = true) { Text("它在那之后没有改过文件。", color = Theme.secondaryInk, style = plain(15)) }
            files.forEachIndexed { i, f ->
                FormRow(first = i == 0) {
                    Text(
                        if (f.unknown == true) "无法恢复" else if (f.action == "remove") "删除" else "恢复",
                        Modifier.width(56.dp), style = plain(12, FontWeight.SemiBold),
                        color = if (f.unknown == true) Theme.secondaryInk else if (f.action == "remove") Theme.failed else Theme.signal,
                    )
                    Column(Modifier.weight(1f)) {
                        Text(f.path, color = Theme.ink, style = code(13), maxLines = 2, overflow = TextOverflow.MiddleEllipsis)
                        if (f.changed) Text("之后被改过", color = Theme.waiting, style = plain(12))
                    }
                }
            }
        }
        if (files.any { it.changed && it.unknown != true }) FormSection {
            FormRow(first = true, onClick = if (busy) null else ({ put(true) })) {
                Text("Restore All, Including Changed", color = Theme.failed, style = plain(16))
            }
        }
    }
}
