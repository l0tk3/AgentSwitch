package com.agentswitch.android.rooms

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalNav
import com.agentswitch.android.WhileStarted
import com.agentswitch.android.components.ErrorText
import com.agentswitch.android.components.LocalOpenLink
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import androidx.compose.foundation.selection.toggleable
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.ChristmasSkySnowOverlay
import com.agentswitch.android.design.ChristmasSnowdriftCap
import com.agentswitch.android.design.ClassicIcon
import com.agentswitch.android.design.ClassicIconKind
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PixelIconView
import com.agentswitch.android.design.Scanlines
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.SquareIconButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.framed
import com.agentswitch.android.design.grounded
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.files.MoreGlyph
import com.agentswitch.android.settings.openPasswords
import com.agentswitch.android.terminals.ConnectionBanner
import com.agentswitch.android.terminals.LookSymbol
import com.agentswitch.android.terminals.LookSymbolIcon
import com.agentswitch.android.terminals.ProfileDot
import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomOutgoing
import com.agentswitch.kit.api.RoomLife
import com.agentswitch.kit.api.RoomClear
import com.agentswitch.kit.api.RoomDeedKind
import com.agentswitch.kit.api.RoomPicks
import com.agentswitch.kit.api.cancelDissolve
import com.agentswitch.kit.api.RoomCarry
import com.agentswitch.kit.api.exportRoom
import com.agentswitch.kit.api.importRoom
import com.agentswitch.android.files.shareIntent
import androidx.compose.ui.platform.LocalContext
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import com.agentswitch.kit.api.resumeRoom
import com.agentswitch.kit.api.RoomFilePath
import com.agentswitch.kit.api.RoomPictureSet
import com.agentswitch.kit.api.RoomTextFiles
import com.agentswitch.kit.api.RoomMention
import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.RoomReaders
import com.agentswitch.kit.api.RoomRefs
import com.agentswitch.kit.api.RoomRow
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomMentions
import com.agentswitch.kit.api.strip
import androidx.compose.foundation.shape.RoundedCornerShape
import com.agentswitch.kit.api.RoomText
import com.agentswitch.kit.api.RoomTopicWords
import com.agentswitch.kit.design.PixelIcon
import com.agentswitch.kit.api.RoomTopicList
import com.agentswitch.kit.api.RoomTopicTask
import com.agentswitch.android.LocalSettings
import com.agentswitch.kit.api.updateRoom
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/**
 * One room (docs/chatroom-v0.md §10; the second design, 2026-11-24): its timeline and the box the user writes in. The
 * timeline is Discord's: face, name, agent and time in one line, what was said under it in full Markdown, no frames;
 * one head for a speaker's run of messages; a line for each new day; the room's beginning at its top. No tasks (user
 * #837): a piece of work is a topic with a status, given and changed on its page; the board is ⋯ → Board. ⌕ searches,
 * the people open the members. The room is read again every few seconds while the page is on screen, and what is in it
 * is then seen. `openSeq`, `openCard`, `openTopicAt`: what 等你处理 and the list's Topics open it on. `desk`: the page is the
 * Dispatch tab's own (the dispatch desk, 调度台) — titled `Dispatch`, no `Back`, nothing to go back to when deleted.
 */
@Composable
fun RoomPage(id: String, openSeq: Int? = null, openCard: String? = null, desk: Boolean = false, openTopicAt: Int? = null) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val classic = LocalLook.current.isClassic
    // A sample screen's room (no Mac) opens with what the demo holds for it.
    val model = remember(id) { RoomPageModel(id, app.rooms.demoDetails[id], app.rooms.demoFiles[id], app.rooms.demoBytes, app.rooms.outbox, app.session, { app.session }, { app.rooms.clearedUpTo(id) }, { app.rooms.cleared(id, it) }) }
    // Seen while its lifecycle is started (in front, not locked): only then is the room marked read (review #3028).
    val pageLifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    androidx.compose.runtime.SideEffect { model.tell = { app.banner = it }; model.seen = { pageLifecycle.currentState.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED) } }
    // Retries on its members' failures that are over, as the Mac's own answer says, are let go, a card open or not
    // (review #1243, #1251); only of the Mac the room was opened on.
    val mac = remember(id) { app.profile?.fingerprint }
    androidx.compose.runtime.SideEffect { model.seatsRead = { seats, at -> if (app.profile?.fingerprint == mac) app.rooms.retries = app.rooms.retries.settle(mac, seats, at) } }
    // A message sent from here that the Mac took stands in its place at once (batch2-send.md).
    androidx.compose.runtime.DisposableEffect(model) { val stop = app.rooms.listen(id) { model.took(it) }; onDispose { stop() } }
    val scope = rememberCoroutineScope()
    val detail = model.detail
    val focus = remember { FocusRequester() }
    var menu by remember { mutableStateOf<PixelBox?>(null) }
    var confirmDelete by remember { mutableStateOf(false) }
    var moreBounds by remember { mutableStateOf(Rect.Zero) }
    // `x 后解散` said again each minute (dispatch-rooms/phones.md §2), only while the room has an end.
    var now by remember { mutableStateOf(System.currentTimeMillis()) }
    val endsAt = detail?.room?.endsAt
    LaunchedEffect(endsAt) {
        // Woken where the words can change: the minutes left are rounded, so as it crosses a half minute.
        while (endsAt != null) { now = System.currentTimeMillis(); delay(Math.floorMod(endsAt - now - 30_000L, 60_000L).let { if (it == 0L) 60_000L else it } + 50) }
    }
    var resuming by remember { mutableStateOf(false) }
    // What a Resume could not bring back (`@handle：error`): kept by the banner (the room's own error line is cleared by
    // each read of the room) until the next Resume or the banner goes.
    var resumeFailed by remember { mutableStateOf<String?>(null) }
    // A move to another node or an export (user #328): what it is doing, then what it came to; kept until dismissed.
    var carrying by remember { mutableStateOf<Carrying?>(null) }
    var moving by remember { mutableStateOf(false) }
    val context = LocalContext.current

    WhileStarted(app.connection.endpoint) {
        // Back on screen, or another address: the room read whole first, only what is new after (RoomReads).
        model.readWhole()
        while (true) {
            // Members going back one after another: what is deleted first is seen so meanwhile, not only at the end.
            if (app.rooms.deeds.running(id)) model.readWhole()
            model.refresh(app.api)
            delay(RoomPageModel.pollIntervalMs)
        }
    }
    val deed = app.rooms.deeds.of(id)
    LaunchedEffect(deed) {
        if (deed == null || deed.running) return@LaunchedEffect
        model.ended(deed, app.api)
        app.rooms.refresh(app.api)
    }
    // Cleared: a menu open on a message that is gone goes with it.
    LaunchedEffect(model.clearedUpTo) { if (model.clearedUpTo != null) menu = null }
    // Nor is one of a member whose name is another's now ([RoomPageModel.round]).
    LaunchedEffect(model.round) { menu = null }
    // Told by the answer to the clearing itself, or by the list: at once, not at the page's next read.
    val clearedHere = app.rooms.clearedUpTo(id)
    LaunchedEffect(clearedHere) { if (!model.past) model.cleared(clearedHere) }
    // One member's messages (user #4742), asked for on its card, which may be over a topic's page: what is over this goes.
    val only = model.only
    LaunchedEffect(only) { if (only != null) { menu = null; nav.backTo("room:$id") } }
    // Its newest read again as something is said or done in the room.
    LaunchedEffect(only, only?.ranOut, model.heard, detail?.room?.lastSeq, deed?.running, app.api) { while (only != null && !only.refresh(app.api)) delay(3_000) }
    // Those deleted elsewhere further up than that reaches, now and then while it is seen (lead #4940).
    WhileStarted(only to app.connection.endpoint) {
        while (only != null) { only.check(app.api); delay(RoomOnly.checkEveryMs) }
    }
    // Whether numbers can be asked for: known before it is offered.
    LaunchedEffect(only != null || model.picks != null, app.api) {
        while ((only != null || model.picks != null) && app.api != null && model.numbers == null) { model.askNumbers(app.api); if (model.numbers == null) delay(3_000) }
    }
    val spot = remember(id) { TimelineSpot() }
    // How large the files the messages come with are is what the shared folder's list says: read when there are such
    // files, and again when a message brings another.
    val shared = remember(detail?.messages, detail?.folder) {
        val folder = detail?.folder ?: ""
        detail?.messages?.flatMap { it.files }?.filter { RoomFilePath.under(folder, it) != null }?.toSet() ?: emptySet()
    }
    LaunchedEffect(shared, app.api) { if (shared.isNotEmpty()) model.loadFiles(app.api) }
    // Deleted, here or from another screen: back to the list.
    LaunchedEffect(model.gone) {
        if (model.gone) { if (!desk) nav.dismiss("room:$id"); app.rooms.refresh(app.api) }
    }

    fun act(work: suspend (com.agentswitch.kit.api.AgentSwitchAPI) -> Unit) { scope.launch { model.run(app.api, work) } }

    /** `@name` put at the end of what is being written. */
    fun mention(handle: String) {
        model.lookAt(null)
        model.draft = RoomMentions.added(model.draft, handle) ?: return
        runCatching { focus.requestFocus() }
    }

    fun members(card: String? = null) = model.round.let { drawn -> nav.present("roommembers:$id") {
        RoomMembersSheet(model, card, drawn, add = { nav.present("roomadd:$id") { RoomSessionsSheet(RoomSessionsPurpose.Add.of(id, model.detail?.sessions), onDone = { act { } }) } }, mention = ::mention)
    } }

    /** The board (user #837): the topics with a status, by status. */
    fun board(opening: Int? = null, adding: Boolean = false) = nav.present("roomtasks:$id") { RoomTasksSheet(model, opening = opening, adding = adding) }

    /** A topic's page (user #568): the message it hangs from, its replies, and a box to answer in it. */
    fun topic(n: Int, at: Int? = null) = nav.push("roomtopic:$id:$n") { RoomTopicPage(model, n, at) }

    /** To a message by its number (a `#n`, a quote, a search hit): scrolled to, or its topic opened at it. */
    fun jump(seq: Int) {
        val api = app.api
        scope.launch {
            when (val went = model.go(api, seq, app.rooms.demoTopics[id]?.values?.flatten().orEmpty())) {
                is RoomPageModel.Went.Topic -> topic(went.n, at = seq)
                is RoomPageModel.Went.Said -> app.banner = went.words
                // Shown in the room's talk.
                RoomPageModel.Went.Here -> model.lookAt(null)
                RoomPageModel.Went.Late -> Unit
            }
        }
    }
    // One followed from a topic's page to a message elsewhere: that page and what else is over this one goes.
    LaunchedEffect(model.following) {
        val seq = model.following ?: return@LaunchedEffect
        model.following = null
        nav.backTo("room:$id")
        jump(seq)
    }

    fun search() = nav.present("roomsearch:$id") { RoomSearchSheet(model) { seq -> jump(seq) } }

    /** The room's topics, listed (user #833): one opened from there goes back to the list. */
    fun topicList() = nav.push("roomtopiclist:$id") { RoomTopicListPage(model) { n -> topic(n) } }

    // On screen: its messages for the user are not told (user #782).
    androidx.compose.runtime.DisposableEffect(id) { app.rooms.enter(id); onDispose { app.rooms.leave(id) } }

    // What 等你处理 opens the room on: the message, a member's card, a topic — once the room is here.
    var opened by remember { mutableStateOf(false) }
    LaunchedEffect(detail != null) {
        if (detail == null || opened) return@LaunchedEffect
        opened = true
        // One in a topic: the topic opened at it, not the room's talk searched for it.
        if (openTopicAt == null || openTopicAt == openSeq) openSeq?.let { jump(it) }
        openCard?.let { members(it) }
        openTopicAt?.let { topic(it, at = openSeq) }
    }

    // The sample screens that open on one of the room's sheets (`roomtasks`, `roomfiles`, `roommembers`).
    val demoScreen = LocalDemoScreen.current
    LaunchedEffect(demoScreen) {
        when (demoScreen) {
            "roomtasks", "roomtask", "roomtasknew" -> board(opening = if (demoScreen == "roomtask") 2 else null, adding = demoScreen == "roomtasknew")
            "roomfiles" -> nav.present("roomfiles:$id") { RoomFilesSheet(model) }
            "roommembers", "roommembersremote" -> members()
            "roomaddpeers", "roomaddpeersloading", "roomaddpeerserror" -> nav.present("roomadd:$id") { RoomSessionsSheet(RoomSessionsPurpose.Add.of(id, model.detail?.sessions), onDone = { act { } }) }
            "roomcardremote" -> members("gpu-worker")
            "roomcard", "roomturnfailed", "roomturnasks" -> members(model.detail?.sessions?.firstOrNull()?.handle)
            "roomsearch" -> search()
            "roomtopiclist" -> topicList()
            "roomtopic" -> topic(3)
            "roomtopicbare" -> topic(5)
            "roomedit" -> nav.present("roomedit:$id") { RoomEditSheet(model) }
        }
    }

    /** The room made a new room on another paired Mac; the room here stays as it is (user #330). */
    fun move(fingerprint: String, node: String) {
        val title = model.detail?.room?.name ?: return
        val api = app.api ?: return
        if (model.elsewhere()) return
        carrying = Carrying("正在把“$title”搬到 $node…", busy = true)
        scope.launch {
            val came = carryRoom(
                RoomArchiveFile.dir(context.cacheDir), title, node,
                export = { api.exportRoom(id, it) }, import = { zip -> app.onMac(fingerprint) { it.importRoom(zip) } },
            )
            carrying = Carrying(came.words, failed = came.room == null)
        }
    }

    /** The room as one zip, handed to the system's share sheet (to keep, or to import on another node). */
    fun export() {
        val title = model.detail?.room?.name ?: return
        val api = app.api ?: return
        if (model.elsewhere()) return
        carrying = Carrying("正在导出“$title”…", busy = true)
        scope.launch {
            carrying = try {
                // Under the folder the FileProvider shares (res/xml/file_paths.xml), one archive at a time — but one just
                // handed to another app, which may still be reading it.
                val file = withContext(Dispatchers.IO) {
                    val rooms = java.io.File(com.agentswitch.android.files.FileCache.root(context), "rooms")
                    com.agentswitch.kit.storage.PhoneStorage.clear(listOf(rooms))
                    val dir = java.io.File(rooms, java.util.UUID.randomUUID().toString())
                    java.io.File(dir, RoomCarry.archiveName(title))
                }
                // In use while it comes, however long that takes; then left to the app it is handed to.
                com.agentswitch.kit.storage.PhoneStorage.hold(file)
                try {
                    api.exportRoom(id, file)
                    com.agentswitch.kit.storage.PhoneStorage.lend(file)
                } finally {
                    com.agentswitch.kit.storage.PhoneStorage.release(file)
                }
                context.startActivity(shareIntent(context, listOf(file)))
                null
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e
            } catch (e: Exception) {
                Carrying("导出失败：${e.message ?: e.javaClass.simpleName}", failed = true)
            }
        }
    }

    fun moreMenu() {
        val d = model.detail ?: return
        val actions = mutableListOf<PixelBox.Action>()
        fun addGroup(items: List<PixelBox.Action?>) {
            val present = items.filterNotNull()
            if (present.isEmpty()) return
            val separate = actions.isNotEmpty()
            present.forEachIndexed { i, item ->
                actions += if (i == 0 && separate) item.copy(dividerBefore = true) else item
            }
        }
        // Group 1: channel state & shared artifacts (Notes, Board, Files, Passwords).
        addGroup(listOf(
            if (d.room.paused) PixelBox.Action("Resume") { act { it.updateRoom(id, paused = false) } }
            else PixelBox.Action("Pause") { act { it.updateRoom(id, paused = true) } },
            PixelBox.Action(if (d.notes == null) "Notes…" else "Notes ·") { nav.present("roomnotes:$id") { RoomNotesSheet(model) } },
            PixelBox.Action(if (d.openTasks.isEmpty()) "Board…" else "Board · ${d.openTasks.size}") { board() },
            PixelBox.Action("Files…") { nav.present("roomfiles:$id") { RoomFilesSheet(model) } },
            PixelBox.Action("Passwords") { nav.openPasswords(room = id, roomName = d.room.name, back = d.room.name) },
        ))
        // Group 2: members, naming, pinning.
        addGroup(listOf(
            PixelBox.Action("Add Sessions…") { nav.present("roomadd:$id") { RoomSessionsSheet(RoomSessionsPurpose.Add.of(id, model.detail?.sessions), onDone = { act { } }) } },
            PixelBox.Action("Channel Settings…") { nav.present("roomedit:$id") { RoomEditSheet(model) } },
            if (d.room.desk) null
            else if ((d.room.pinnedAt ?: app.rooms.rooms.firstOrNull { it.id == id }?.pinnedAt) != null) PixelBox.Action("Unpin Channel") { act { it.updateRoom(id, pinned = false); app.rooms.refresh(it) } }
            else PixelBox.Action("Pin Channel to Top") { act { it.updateRoom(id, pinned = true); app.rooms.refresh(it) } },
        ))
        // Group 3: transfer & lifecycle.
        addGroup(listOf(
            if (app.macs.servers.size > 1 && carrying?.busy != true) PixelBox.Action("Move to Node…") { moving = true } else null,
            if (carrying?.busy != true) PixelBox.Action("Export…") { export() } else null,
            if (d.room.endsAt != null) PixelBox.Action("Cancel Auto-Dissolve") { act { it.cancelDissolve(id) } } else null,
        ))
        // Group 4: destructive actions.
        addGroup(listOf(
            if (app.rooms.deeds.running(id)) null else PixelBox.Action("Clear Messages…", PixelBox.Action.Role.Destructive, icon = "trash") { model.askClear() },
            if (d.room.desk) null else PixelBox.Action("Dissolve Room…", PixelBox.Action.Role.Destructive, icon = "trash") { confirmDelete = true },
        ))
        menu = PixelBox(
            anchor = moreBounds, cancel = null,
            // `Cancel Auto-Dissolve` and `Pin Channel to Top` are wider than the menu's other words.
            width = if (d.room.endsAt != null || !d.room.desk) 236.dp else PixelBox.menuWidth,
            actions = actions,
        )
    }

    Column(Modifier.fillMaxSize().background(Theme.base).imePadding()) {
        val showBarTopics = detail != null && !desk && detail.topics.isNotEmpty() && LocalSettings.current.topicEntry.inBar
        NavBar(
            if (desk) "Dispatch" else detail?.room?.name ?: "Room",
            subtitle = {
                if (detail != null) {
                    // The members' faces and what matters most of them (user #3113; how many sessions while none is
                    // seated), whether it is paused, when it is dissolved; narrower where the bar is (review #3320).
                    // A tap: the members.
                    RoomTitleFaces(
                        detail.strip, detail.sessions.size, detail.room.paused, detail.room.endsAt, now,
                        Modifier.clickable(role = Role.Button, onClickLabel = "Members") { members() },
                    )
                }
            },
            leading = { if (!desk) BarBack({ nav.pop(); scope.launch { app.rooms.refresh(app.api) } }, "Rooms") },
            // Where the line under the name would lose its time, back is its arrow alone (lead #3400).
            narrowLeading = { if (!desk) BarBack({ nav.pop(); scope.launch { app.rooms.refresh(app.api) } }, "Rooms", showWord = false) },
            holidayBadge = desk,
            trailing = {
                if (showBarTopics && detail != null) {
                    val open = RoomTopicList.open(detail)
                    val news = RoomTopicList.news(detail)
                    Box(
                        Modifier.heightIn(min = 44.dp).widthIn(min = 44.dp)
                            .clickable(role = Role.Button, onClickLabel = "话题") { topicList() }
                            .semantics { contentDescription = "话题 $open" + if (news) "，有新回复" else "" }
                            .padding(horizontal = 6.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(if (classic) 3.dp else 4.dp)) {
                            if (classic) ClassicIcon(ClassicIconKind.Symbol("bubble.left"), 18.dp, 18.dp, Theme.signal)
                            else PixelIconView(PixelIcon.topics, tier = PixelIcon.Tier.Nav, color = Theme.ink)
                            if (open > 0) {
                                Text(
                                    "$open",
                                    color = if (classic) Theme.signal else Theme.ink,
                                    style = if (classic) plain(13, FontWeight.SemiBold) else mono(12),
                                    maxLines = 1,
                                )
                            }
                        }
                        if (news) {
                            Box(Modifier.align(Alignment.TopEnd).padding(top = 8.dp, end = 2.dp)) {
                                com.agentswitch.android.design.PixelDot(Theme.signal)
                            }
                        }
                    }
                }
                Box(
                    Modifier.heightIn(min = 44.dp).width(44.dp)
                        .clickable(detail != null, role = Role.Button, onClickLabel = "搜索") { search() }
                        .semantics { contentDescription = "搜索" },
                    contentAlignment = Alignment.Center,
                ) {
                    if (classic) LookSymbolIcon(LookSymbol.Magnifier, side = 18.dp, color = Theme.signal)
                    else PixelIconView(PixelIcon.search, tier = PixelIcon.Tier.Nav, color = Theme.ink)
                }
                Box(
                    Modifier.onGloballyPositioned { moreBounds = it.boundsInRoot() }.heightIn(min = 44.dp).width(44.dp)
                        .clickable(detail != null, role = Role.Button, onClickLabel = "More") { moreMenu() }
                        .semantics { contentDescription = "More" },
                    contentAlignment = Alignment.Center,
                ) { MoreGlyph(if (classic) Theme.signal else Theme.ink) }
            },
        )
        // The connection, under the title as on the lists (user #2488): once it has not been well for a second.
        if (app.showsConnectionLine) ConnectionBanner(Modifier.padding(horizontal = Theme.Space.l, vertical = Theme.Space.xs))
        if (detail != null && detail.room.paused) PausedBanner { act { it.updateRoom(id, paused = false) } }
        // Members whose sessions have ended (the Mac's `needs`): all brought back at once, each failure said.
        val ended = detail?.let { RoomLife.endedSays(it) }
        if (detail != null && ended != null) {
            EndedBanner(ended, RoomLife.resumeWord(RoomLife.ended(detail).size), resumeFailed, enabled = !resuming) {
                resuming = true
                resumeFailed = null
                scope.launch {
                    model.run(app.api) { api -> resumeFailed = api.resumeRoom(id).problem }
                    resuming = false
                }
            }
        }
        LaunchedEffect(ended == null) { if (ended == null) resumeFailed = null }
        // Members brought with the room from another node: no session here yet; their cards give them one.
        val brought = detail?.let { RoomCarry.broughtSays(it) }
        if (detail != null && brought != null) {
            val drawn = model.round
            BroughtBanner(brought) { model.pressed(drawn) { members(RoomCarry.brought(detail).firstOrNull()?.handle) } }
        }
        carrying?.let { c -> CarryBanner(c) { carrying = null } }
        // What is being done to its messages, then what it came to, until it is put away.
        deed?.let { d ->
            if (d.running) CarryBanner(Carrying(d.kind.going(d.seqs.size), busy = true)) { }
            else d.says?.let { CarryBanner(Carrying(it, failed = d.failed)) { app.rooms.deeds.putAway(id) } }
        }
        ErrorText(model.error, { model.error = null }, Modifier.padding(horizontal = Theme.Space.l, vertical = 6.dp))
        if (only != null) {
            val drawn = model.round
            OnlyBanner(model, only, all = { scope.launch { model.inTurn(drawn) { model.selectAll(app.api) }?.let { app.banner = it } } }) { model.pressed(drawn) { model.lookAt(null) } }
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            if (!classic) Scanlines(Modifier.fillMaxSize())
            // `#1572` in what is said, a link to it (lead #4183).
            val known = remember(detail?.room?.lastSeq, model.shown, model.clearedUpTo) { detail?.let { d -> RoomRefs.Known(d.room.lastSeq, model.shown.filter { it.deleted }.map { it.seq }.toSet(), model.clearedUpTo) } }
            if (detail != null) RoomRefTaps(known, ::jump) {
                androidx.compose.runtime.key(only) { Timeline(
                    only, if (only == null) spot else remember { TimelineSpot() },
                    // The user's own face opens the choice of their avatar (the Mac's, user #495); another's, its card.
                    detail, model, openCard = { if (it == RoomSeat.you) nav.present("roomavatar:$id:you") { RoomAvatarSheet(model, RoomSeat.you) } else members(it) }, reply = { model.lookAt(null); model.replyTo = it; runCatching { focus.requestFocus() } },
                    mention = ::mention, showMenu = { menu = it }, jump = ::jump, older = { scope.launch { if (only != null) only.older(app.api) else model.loadOlder(app.api) } },
                    openTopic = { topic(it) },
                ) }
            }
            if (Theme.isChristmas) ChristmasSkySnowOverlay(Modifier.align(Alignment.TopCenter))
        }
        if (detail != null) {
            if (model.picks != null) PickBar(model, deed) else if (only == null) RoomWriter(model, detail, focus) { model.send(app.rooms, app.api) }
        }
    }
    com.agentswitch.android.PageBackHandler(only != null) { model.lookAt(null) }
    com.agentswitch.android.PageBackHandler(model.picks != null) { model.select(null) }
    PixelBoxEffect(menu, { menu = null }) { it }
    PixelBoxEffect(moving, { moving = false }) {
        val others = app.macs.servers.filter { it.fingerprint != app.macs.active }
        PixelBox(
            head = "Move to Node",
            message = "在选的节点上新建一个同样的群：消息、话题和状态、置顶笔记和共享文件夹都带过去，成员保留名字和头像，到那边再给它们换会话。这里的群保持原样。",
            actions = others.map { mac -> PixelBox.Action(mac.name) { move(mac.fingerprint, mac.name) } },
        )
    }
    PixelBoxEffect(confirmDelete, { confirmDelete = false }) {
        PixelBox(
            head = "Dissolve Room", tone = PixelBox.Tone.Red,
            message = "解散“${detail?.room?.name ?: ""}”？房间、消息和共享文件夹一并删除。为这个房间新开的会话一起结束，对话记录留着可以恢复；原本就在跑的会话不受影响。",
            actions = listOf(PixelBox.Action("Dissolve", PixelBox.Action.Role.Destructive) { scope.launch { model.delete(app.api) } }),
        )
    }
    // 删除消息 (user #278): asks first; to members, it may also tell those who had it to leave it aside. Several chosen
    // (user #4561): what was pressed under them, asked with how many and who goes back.
    PixelBoxEffect(model.asking, { model.asking = null }) { asking ->
        val going = asking.messages
        fun action(kind: RoomDeedKind) = PixelBox.Action(kind.word, PixelBox.Action.Role.Destructive) { model.begin(app.rooms.deeds, app.api, asking, kind) }
        val kind = asking.kind
        // Clear Messages (user #4555): all that was said, the room kept; asked first, with the way to keep a copy.
        if (kind == RoomDeedKind.Clear) return@PixelBoxEffect PixelBox(
            head = kind.word, tone = PixelBox.Tone.Red,
            message = RoomClear.question(detail?.room?.name ?: "") + "\n\n" + RoomClear.says,
            actions = listOfNotNull(action(kind), if (carrying?.busy != true) PixelBox.Action("Export First…") { export() } else null),
        )
        if (kind != null) return@PixelBoxEffect PixelBox(
            head = kind.word, tone = PixelBox.Tone.Red, cancel = "取消",
            message = RoomPicks.asks(kind, asking.seqs.size, asking.back, asking.left, unread = asking.seqs.size - going.size), actions = listOf(action(kind)),
        )
        val m = going.first()
        val toMembers = RoomPicks.offers(RoomDeedKind.Tell, going, asking.back)
        PixelBox(
            head = "删除 #${m.seq}", tone = PixelBox.Tone.Red, cancel = "取消",
            message = "文字和附件链接会删掉，原位置留「这条消息已删除」。还没送到的成员不会再收到；已经收到的成员看过了，删不掉它记得的内容" +
                (if (toMembers) "——选「删除并告诉成员」会发一句让它们忽略这条。" else "。") +
                (if (RoomPicks.offers(RoomDeedKind.Recall, going, asking.back)) "「撤回并退回成员」会把发它的成员退回到发之前、收到它的成员退回到收到之前（只退对话，代码不动），退不回的，看过这条的会收到一句让它忽略。" + RoomPicks.goBack(asking.back).orEmpty() else ""),
            // 撤回 (user #288; on the phone #888): the members taken back to before it, where they can be.
            actions = listOf(RoomDeedKind.Delete, RoomDeedKind.Tell, RoomDeedKind.Recall).filter { RoomPicks.offers(it, going, asking.back) }.map(::action),
        )
    }
}

/**
 * Under the messages while some are being chosen (user #4561), in the writer's place: how many, and the three things
 * done to one, done to them all. While one is done its button turns and none can be pressed.
 */
@Composable
private fun PickBar(model: RoomPageModel, deed: RoomDeed?) {
    val picked = model.picked
    val chosen = model.chosen
    val unread = chosen.size - picked.size
    val back = model.detail?.let { RoomPicks.takenBack(it, picked) }.orEmpty()
    val running = deed?.takeIf { it.running }
    val drawn = model.round
    Column(Modifier.fillMaxWidth().background(Theme.base)) {
        HairRule()
        Column(
            Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.navigationBars).padding(horizontal = 12.dp, vertical = Theme.Space.s),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("已选 ${chosen.size} 条", Modifier.weight(1f), color = Theme.ink, style = plain(14, FontWeight.SemiBold), maxLines = 1)
                if (model.gathering) BrailleSpinner(color = Theme.secondaryInk)
                BarWord("取消", { model.select(null) })
            }
            // One under another where the text is large: each word whole.
            androidx.compose.foundation.layout.FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                for (kind in listOf(RoomDeedKind.Delete, RoomDeedKind.Tell, RoomDeedKind.Recall)) Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (running?.kind == kind) BrailleSpinner(color = Theme.secondaryInk)
                    SquareButton(kind.word, { model.pressed(drawn) { model.askChosen(chosen, kind) } }, destructive = true, expand = false, enabled = running == null && RoomPicks.offers(kind, picked, back, unread))
                }
            }
            if (chosen.size > RoomPicks.most) Text(RoomPicks.tooManyToRecall, color = Theme.secondaryInk, style = plain(12))
        }
    }
}

/** Whose messages alone are shown (user #4742), at the top while they are: 全选 of them, and out again. */
@Composable
private fun OnlyBanner(model: RoomPageModel, only: RoomOnly, all: () -> Unit, leave: () -> Unit) {
    val classic = LocalLook.current.isClassic
    Column(Modifier.fillMaxWidth().background(Theme.signal.copy(alpha = 0.12f))) {
        Row(Modifier.fillMaxWidth().padding(start = Theme.Space.l, end = 6.dp), verticalAlignment = Alignment.CenterVertically) {
            Text(
                if (only.from == RoomSeat.you) "只看我的消息" else "只看 @${only.from} 的消息", Modifier.weight(1f),
                color = Theme.ink, style = plain(14, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
            // Not from a service that has no numbers to give (lead #4744), nor before it is known which member it is.
            if (model.numbered) BarWord("全选", all, enabled = !model.gathering && only.messages.any(RoomPicks::can), color = if (classic) Theme.signal else Theme.ink)
            BarWord("退出", leave, color = if (classic) Theme.signal else Theme.ink)
        }
        HairRule()
    }
}

/** A message while some are being chosen: a tap anywhere on it chooses it or not, and does nothing else. */
@Composable
private fun PickRow(m: RoomMessage, on: Boolean, toggle: () -> Unit, content: @Composable () -> Unit) {
    val can = RoomPicks.can(m)
    Row(Modifier.fillMaxWidth().background(if (on && can) Theme.signal.copy(alpha = 0.08f) else Color.Transparent), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.width(34.dp).padding(start = 12.dp)) { if (can) PickMark(on) }
        Box(Modifier.weight(1f)) {
            content()
            // Over the message: its links, pictures and topic are not opened meanwhile.
            Box(
                Modifier.matchParentSize()
                    .toggleable(on && can, remember { MutableInteractionSource() }, null, enabled = can, role = Role.Checkbox) { toggle() }
                    .semantics { contentDescription = if (can) "${RoomWords.who(m.from)}：${RoomRow.quoteLine(m.text)}" else "这条消息已删除" },
            )
        }
    }
}

/** The square beside a message while some are being chosen: ticked, empty, or none where it can not be. */
@Composable
private fun PickMark(on: Boolean) {
    val classic = LocalLook.current.isClassic
    Box(
        Modifier.size(20.dp).grounded(if (on) Theme.signal else Color.Transparent, if (classic) 10.dp else 0.dp).framed(if (on) Theme.signal else Theme.secondaryInk, if (classic) 10.dp else 0.dp),
        contentAlignment = Alignment.Center,
    ) {
        if (on) {
            // As large as its circle, not as the text.
            val size = with(androidx.compose.ui.platform.LocalDensity.current) { 12.dp.toSp() }
            if (classic) Text("✓", color = Color.White, style = mono(12, FontWeight.Bold).copy(fontSize = size, lineHeight = size))
            else PixelIconView(PixelIcon.check, tier = PixelIcon.Tier.Micro, color = Color.White)
        }
    }
}

/** Messages are written and not handed over (§2 暂停). */
@Composable
private fun PausedBanner(resume: () -> Unit) {
    Column(Modifier.fillMaxWidth().background(Theme.waiting.copy(alpha = 0.14f))) {
        Row(Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            SeatStateMark(com.agentswitch.kit.api.SeatState.Waiting)
            Text("房间已暂停。消息照写，不投递。", Modifier.weight(1f), color = Theme.ink, style = plain(13))
            SquareButton("Resume", resume, prominent = true, expand = false)
        }
        HairRule()
    }
}

/** A move or an export under way (a spinner), or what it came to (dismissed with ✕). */
private data class Carrying(val text: String, val busy: Boolean = false, val failed: Boolean = false)

@Composable
private fun CarryBanner(c: Carrying, dismiss: () -> Unit) {
    Column(Modifier.fillMaxWidth().background((if (c.failed) Theme.failed else Theme.signal).copy(alpha = 0.12f))) {
        Row(Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            if (c.busy) BrailleSpinner(color = Theme.secondaryInk)
            Text(c.text, Modifier.weight(1f), color = if (c.failed) Theme.failed else Theme.ink, style = plain(13), maxLines = 6, overflow = TextOverflow.Ellipsis)
            if (!c.busy) {
                if (LocalLook.current.isClassic) {
                    Text("✕", Modifier.clickable(role = Role.Button, onClickLabel = "关闭", onClick = dismiss).padding(6.dp), color = Theme.secondaryInk, style = plain(14))
                } else {
                    Box(
                        Modifier.clickable(role = Role.Button, onClickLabel = "关闭", onClick = dismiss).semantics { contentDescription = "关闭" }.padding(6.dp),
                        contentAlignment = Alignment.Center,
                    ) { PixelIconView(PixelIcon.close, tier = PixelIcon.Tier.Micro, color = Theme.secondaryInk) }
                }
            }
        }
        HairRule()
    }
}

/** Members brought from another node: no session here, nothing to resume; `Members` opens the first one's card. */
@Composable
private fun BroughtBanner(text: String, open: () -> Unit) {
    Column(Modifier.fillMaxWidth().background(Theme.waiting.copy(alpha = 0.14f))) {
        Row(Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            SeatStateMark(com.agentswitch.kit.api.SeatState.Exited)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(text, color = Theme.ink, style = plain(13), maxLines = 3, overflow = TextOverflow.Ellipsis)
                Text(RoomCarry.broughtHelp, color = Theme.secondaryInk, style = plain(11), maxLines = 2)
            }
            SquareButton("Members", open, prominent = true, expand = false)
        }
        HairRule()
    }
}

/** Members whose sessions have ended: `Resume` / `Resume All` brings them back in the same session and folder. */
@Composable
private fun EndedBanner(text: String, word: String, failed: String?, enabled: Boolean, resume: () -> Unit) {
    Column(Modifier.fillMaxWidth().background(Theme.waiting.copy(alpha = 0.14f))) {
        Row(Modifier.fillMaxWidth().padding(horizontal = Theme.Space.l, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            SeatStateMark(com.agentswitch.kit.api.SeatState.Exited)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(text, color = Theme.ink, style = plain(13), maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(RoomLife.resumeHelp, color = Theme.secondaryInk, style = plain(11), maxLines = 2)
                if (failed != null) Text(failed, color = Theme.failed, style = plain(12), maxLines = 6, overflow = TextOverflow.Ellipsis)
            }
            SquareButton(word, resume, prominent = true, expand = false, enabled = enabled)
        }
        HairRule()
    }
}

/** Where the room's talk was left as one member's messages were shown in its place: found there again. */
private class TimelineSpot {
    val list = androidx.compose.foundation.lazy.LazyListState()

    /** The last message it was brought to, or left behind for. */
    var last: Int? = null
}

/** [only]: one member's messages (user #4742) in place of the room's talk. */
@Composable
private fun Timeline(
    only: RoomOnly?, spot: TimelineSpot, detail: RoomDetail, model: RoomPageModel, openCard: (String) -> Unit, reply: (Int) -> Unit, mention: (String) -> Unit,
    showMenu: (PixelBox) -> Unit, jump: (Int) -> Unit, older: () -> Unit, openTopic: (Int) -> Unit,
) {
    val app = LocalAppModel.current
    val shown = only?.messages ?: model.shown
    val drawn = model.round
    val rows = remember(shown, model.allMessages, detail.topics) {
        val made = RoomRow.rows(shown, topics = detail.topics).map { r -> if (r.quoted == null && r.message.replyTo != null) r.copy(quoted = model.message(r.message.replyTo!!)) else r }
        // A message after a closed topic's one line, or one sent from a topic, starts with its own head (user #568).
        made.mapIndexed { i, r ->
            val after = made.getOrNull(i - 1)?.message
            if (r.continues && (r.message.alsoRoom || (after != null && detail.topic(after.seq)?.closed != null) || (only != null && after?.topic != r.message.topic))) r.copy(continues = false) else r
        }
    }
    val handles = remember(detail.seats) { RoomText.handles(detail.seats) }
    // What the user sent here that the Mac has not said back yet, at the end (batch2-send.md); gone once the page has it.
    val outgoing by LocalAppModel.current.rooms.outbox.items.collectAsState()
    val had = remember(model.allMessages) { RoomOutgoing.numbers(model.allMessages) }
    val pending = remember(outgoing, had) { if (only != null) emptyList() else outgoing.filter { it.room == model.id && it.inRoom && it.cid !in had } }
    val endAt = rows.size + pending.size + 1
    val state = spot.list
    val last = shown.lastOrNull()?.seq
    val scope = rememberCoroutineScope()
    // The reader is at the end (2026-11-24, user: 应该加一个回到底部的按钮): `↓ Latest` is away. `unseen`: a message
    // came while they read further up, and they were left where they were. As on a terminal's record.
    var atEnd by remember { mutableStateOf(!state.canScrollForward) }
    var unseen by remember { mutableStateOf(false) }
    LaunchedEffect(state) {
        snapshotFlow { state.isScrollInProgress to !state.canScrollForward }.collect { (moving, end) ->
            if (moving || end) { atEnd = end; if (end) unseen = false }
        }
    }
    // The newest is at the bottom, and stays in sight as more come while the reader is there; the user's own always.
    LaunchedEffect(last) {
        if (rows.isEmpty() || spot.last == last) return@LaunchedEffect
        val before = spot.last
        spot.last = last
        // The newest was deleted, and is not in one member's messages any more (user #4907): none came.
        if (before != null && last != null && last < before) return@LaunchedEffect
        if (atEnd || shown.lastOrNull()?.from == RoomSeat.you) state.scrollToItem(endAt) else unseen = true
    }
    // Less room for them (the bar under those being chosen, a line at the top, the keyboard): the end stays in sight.
    val ends by androidx.compose.runtime.rememberUpdatedState(if (rows.isEmpty()) null else endAt)
    LaunchedEffect(state) {
        var had = 0
        snapshotFlow { state.layoutInfo.viewportSize.height }.collect { height ->
            if (height < had && atEnd && model.jumpTo == null) ends?.let { state.scrollToItem(it) }
            had = height
        }
    }
    // Emptied (Clear Messages): what is said next is at the end, wherever the reader was.
    LaunchedEffect(rows.isEmpty()) { if (rows.isEmpty()) { atEnd = true; unseen = false } }
    LaunchedEffect(rows.size) { if (atEnd && rows.isNotEmpty() && model.jumpTo == null) state.scrollToItem(endAt) }
    // The user's own, just sent: in sight, as when the Mac says it back.
    LaunchedEffect(pending.lastOrNull()?.cid) { if (pending.isNotEmpty()) state.scrollToItem(endAt) }
    // A picture that comes after its message was drawn makes it taller: the end stays in sight when it was.
    LaunchedEffect(model.picturesShown) {
        if (model.picturesShown > 0 && rows.isNotEmpty() && (state.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0) >= rows.size) state.scrollToItem(endAt)
    }
    // A message asked for (a quote, a search hit): brought into sight and lit a moment — the moment it is seen, not
    // under the lock (a notification opened it there; review #2969 on the iPhone's).
    val lifecycle = androidx.lifecycle.compose.LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(model.jumpTo, rows) {
        val seq = model.jumpTo ?: return@LaunchedEffect
        val at = rows.indexOfFirst { it.message.seq == seq }
        if (at < 0) return@LaunchedEffect
        atEnd = false
        state.scrollToItem(at + 1, -120)
        lifecycle.currentStateFlow.first { it.isAtLeast(androidx.lifecycle.Lifecycle.State.STARTED) }
        model.lit = seq
        // Taken only now that it is done: the key changing ends this effect (review #3030).
        model.jumpTo = null
    }
    // The light goes after a moment of it seen: locked or behind meanwhile, the moment starts again once it is seen
    // (review #3030).
    LaunchedEffect(model.lit) {
        val seq = model.lit ?: return@LaunchedEffect
        com.agentswitch.android.platform.seenFor(lifecycle, 1800)
        if (model.lit == seq) model.lit = null
    }
    Box(Modifier.fillMaxSize()) {
        LazyColumn(Modifier.fillMaxSize(), state = state) {
            item("begin") {
                when {
                    only != null && (!only.read || only.atBeginning) -> OnlyBeginning(only) { if (!model.heard) model.refresh(app.api); only.refresh(app.api) }
                    only == null && model.atBeginning -> RoomBeginning(detail)
                    else -> Column(Modifier.fillMaxWidth().padding(vertical = 10.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        only?.error?.let { Text(it, Modifier.padding(horizontal = 16.dp), color = Theme.failed, style = plain(13)) }
                        if (only?.loadingOlder ?: model.loadingOlder) BrailleSpinner(color = Theme.secondaryInk)
                        else SquareButton("更早的消息", older, expand = false)
                    }
                }
            }
            itemsIndexed(rows, key = { _, r -> r.message.seq }) { _, row ->
                val one: @Composable () -> Unit = { MessageRow(
                    row, detail, model, handles, showTask = true,
                    forMe = RoomSeat.you in row.message.to && row.message.seq > (model.seenAtOpen ?: Int.MAX_VALUE),
                    openCard = openCard, reply = { reply(row.message.seq) }, mention = mention, showMenu = showMenu, jump = jump,
                    openTopic = openTopic, among = shown, only = only != null,
                ) }
                val picks = model.picks
                if (picks == null) one() else PickRow(row.message, row.message.seq in picks, { model.pressed(drawn) { if (!model.toggle(row.message.seq)) app.banner = "一次最多选 ${model.mostPicks} 条" } }, one)
            }
            items(pending, key = { "out:" + it.cid }) { PendingRow(it, detail, handles, edit = { o -> model.edit(app.rooms, o) }, showMenu) }
            item("end") { Spacer(Modifier.height(10.dp)) }
        }
        // 选到这里 (user #4742, 参照微信): once the first chosen is out of sight, at the edge away from it.
        val can = remember(shown) { shown.filter(RoomPicks::can).mapTo(HashSet()) { it.seq } }
        val offered by remember(state, can, model) {
            androidx.compose.runtime.derivedStateOf {
                val picks = model.picks ?: return@derivedStateOf null
                val info = state.layoutInfo
                val seen = info.visibleItemsInfo.filter { it.key is Int }
                val whole = seen.filter { it.offset >= info.viewportStartOffset && it.offset + it.size <= info.viewportEndOffset }.map { it.key as Int }.filter { it in can }
                val all = seen.map { it.key as Int }
                RoomPicks.reach(model.firstPick, all, whole.ifEmpty { all.filter { it in can } }, picks)
            }
        }
        offered?.let { to ->
            // Over what is not on the phone it takes the numbers of it, which an older service does not give.
            if (model.numbered || shown.any { it.seq == model.firstPick }) Box(
                // At the side: the button for older messages is in the middle at the top.
                Modifier.align(if (to.up) Alignment.TopEnd else Alignment.BottomCenter).padding(10.dp)
                    .grounded(Theme.panel, 20.dp).framed(Theme.signal, 20.dp)
                    .clickable(enabled = !model.gathering, role = Role.Button) { scope.launch { model.inTurn(drawn) { model.selectTo(app.api, to.seq) }?.let { app.banner = it } } }
                    .padding(horizontal = 18.dp).heightIn(min = 44.dp),
                contentAlignment = Alignment.Center,
            ) { Text(if (to.up) "↑ 选到这里" else "↓ 选到这里", color = Theme.signal, style = plain(14, FontWeight.SemiBold), maxLines = 1) }
        }
        if (!atEnd) {
            // The round ↓ at the bottom right (the design's): the newest; amber-free, the accent when something came.
            Box(
                Modifier.align(Alignment.BottomEnd).padding(end = 14.dp, bottom = 10.dp)
                    .grounded(Theme.panel, 20.dp).framed(if (unseen) Theme.signal else Theme.line, 20.dp)
                    .clickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = lookWord("Latest")) {
                        unseen = false
                        scope.launch { state.animateScrollToItem(endAt) }
                    }
                    .size(40.dp),
                contentAlignment = Alignment.Center,
            ) { Text("↓", color = if (unseen) Theme.signal else Theme.ink, style = mono(16, FontWeight.Bold)) }
        }
    }
}

/** The top of one member's messages: being read, why not, or that there are none before. */
@Composable
private fun OnlyBeginning(only: RoomOnly, again: suspend () -> Unit) {
    val scope = rememberCoroutineScope()
    var long by remember(only) { mutableStateOf(false) }
    var asking by remember(only) { mutableStateOf(false) }
    // It has been a while: `Retry`, though the page asks again by itself (lead #4804).
    LaunchedEffect(only) { delay(5_000); long = true }
    if (!only.read) return Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 40.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            BrailleSpinner(color = Theme.secondaryInk)
            Text("正在读取", color = Theme.inkDim, style = plain(13))
        }
        only.error?.let { Text(it, color = Theme.failed, style = plain(13)) }
        if (long || only.error != null) SquareButton("Retry", { asking = true; scope.launch { try { again() } finally { asking = false } } }, expand = false, enabled = !asking)
    }
    Box(Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 18.dp), contentAlignment = Alignment.Center) {
        val why = only.error
        when {
            why != null -> Text(why, color = Theme.failed, style = plain(13))
            else -> Text(if (only.messages.isEmpty()) "没有消息" else "前面没有了", color = Theme.inkDim, style = plain(13))
        }
    }
}

/** The top of the room (the design's): its name, its topic, and that this is where it begins. */
@Composable
private fun RoomBeginning(detail: RoomDetail) {
    val classic = LocalLook.current.isClassic
    Column(Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(top = 22.dp, bottom = 10.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(if (classic) detail.room.name else "# ${detail.room.name}", color = Theme.ink, style = plain(22, FontWeight.Bold))
        if (detail.room.topic.isNotEmpty()) Text(detail.room.topic, color = Theme.secondaryInk, style = plain(14))
        Text("这是房间的开始。", color = Theme.inkDim, style = plain(13))
        if (detail.messages.isEmpty()) {
            val first = detail.sessions.firstOrNull()?.handle
            Text(
                if (first != null) "写一句并用 @ 指定收件人，例如：@$first 现在在做什么" else "房间里还没有会话。点右上角 ⋯ 里的 Add Sessions，把正在运行的会话拉进来。",
                Modifier.padding(top = 6.dp), color = Theme.inkDim, style = plain(13),
            )
        }
    }
}

private val faceSide = 32.dp

/** The line above a new day's first message: `11月24日`. */
private fun dayLine(ms: Long): String {
    val day = Instant.ofEpochMilli(ms).atZone(ZoneId.systemDefault()).toLocalDate()
    val today = LocalDate.now()
    val words = if (day.year == today.year) "${day.monthValue}月${day.dayOfMonth}日" else "${day.year}年${day.monthValue}月${day.dayOfMonth}日"
    return when (day) {
        today -> "$words · Today"
        today.minusDays(1) -> "$words · Yesterday"
        else -> words
    }
}

/**
 * One message of the timeline. `forMe`: it names the user and came after what the user had seen — marked amber.
 * `showTask`: in `# 全部`, a message about a task says which (`T3`) after the name.
 */
@OptIn(ExperimentalFoundationApi::class)
/**
 * One message of the timeline. `openTopic` opens a topic's page (user #568): from its foot, its folded line when
 * closed, the line above a reply sent from a topic, or the menu. `inTopic`: drawn on a topic's page, where none of
 * that is, and the menu only copies (the room's own box and sheets are not there).
 */
@Composable
internal fun MessageRow(
    row: RoomRow, detail: RoomDetail, model: RoomPageModel, handles: Set<String>, showTask: Boolean, forMe: Boolean,
    openCard: (String) -> Unit, reply: () -> Unit, mention: (String) -> Unit, showMenu: (PixelBox) -> Unit, jump: (Int) -> Unit,
    openTopic: (Int) -> Unit = {}, inTopic: Boolean = false, threadRoot: Int? = null, inRoom: Boolean = false,
    /** The messages on its page: their pictures are paged through from one of its. */
    among: List<RoomMessage>,
    /** Among one member's messages alone (user #4742): each said whole, and one from a topic with which topic. */
    only: Boolean = false,
) {
    val classic = LocalLook.current.isClassic
    val nav = LocalNav.current
    val m = row.message
    val seat = detail.seat(m.from)
    val clipboard = LocalClipboardManager.current
    var bounds by remember { mutableStateOf(Rect.Zero) }
    val lit = model.lit == m.seq
    // The names in it are those of now: pressed once they are others', nothing is done (lead #4780).
    val drawn = model.round
    val api = LocalAppModel.current.api
    val deeds = LocalAppModel.current.rooms.deeds
    val scope = rememberCoroutineScope()
    // A long message folded to 12 lines (user #280), opened whole by the reader.
    val long = remember(m.text) { !m.deleted && RoomText.isLong(m.text) }
    var expanded by remember(m.seq) { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth()) {
        if (row.newDay) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 14.dp).padding(top = 12.dp, bottom = 4.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                HairRule(Modifier.weight(1f))
                Text(dayLine(m.at), color = Theme.inkDim, style = mono(11), maxLines = 1)
                HairRule(Modifier.weight(1f))
            }
        }
        // A closed topic is one line in the room's talk, with what it came to (phones.md §3, README C).
        val topic = if (inTopic) null else detail.topic(m.seq)
        if (topic?.closed != null && !only) {
            TopicClosedLine(root = m, info = topic, detail = detail) { openTopic(m.seq) }
            return@Column
        }
        Box(
            Modifier.fillMaxWidth().onGloballyPositioned { bounds = it.boundsInRoot() }
                .background(
                    when {
                        lit -> Theme.signal.copy(alpha = 0.12f)
                        forMe && classic -> Theme.waiting.copy(alpha = 0.09f)
                        else -> Color.Transparent
                    },
                )
                .combinedClickable(
                    remember { MutableInteractionSource() }, null,
                    onLongClick = {
                        // A long press: answer it, name who said it, take its words, delete it (asks first). A deleted
                        // one has nothing left to do.
                        if (!m.deleted) model.pressed(drawn) { showMenu(PixelBox(anchor = bounds, cancel = null, width = if (inTopic) PixelBox.menuWidth else 200.dp, actions = listOfNotNull(
                            if (inTopic || (m.topic != null && !m.alsoRoom)) null else PixelBox.Action("Reply") { reply() },
                            // Answered in its topic (phones.md §5); one sent from a topic opens that topic.
                            if (inTopic) null else PixelBox.Action("在话题里回复") { openTopic(m.topic ?: RoomTopicWords.root(m.seq, detail.topics) { n -> model.message(n) }) },
                            if (!inTopic && m.from != RoomSeat.you && seat?.here == true) PixelBox.Action("Mention") { mention(m.from) } else null,
                            PixelBox.Action("Copy", icon = "doc.on.clipboard") { clipboard.setText(AnnotatedString(m.text)) },
                            // What this one said, alone (user #4742).
                            if (inTopic || only) null else PixelBox.Action(if (m.from == RoomSeat.you) "只看我的消息" else "只看 TA 的消息") { model.lookAt(m.from) },
                            // Several to delete or recall together (user #4561); neither while that is being done.
                            if (inTopic || deeds.running(model.id)) null else PixelBox.Action("Select") { model.select(m.seq) },
                            if (inTopic || deeds.running(model.id)) null else PixelBox.Action("删除消息…", PixelBox.Action.Role.Destructive, icon = "trash") { model.ask(listOf(m)) },
                        ).map { a -> a.copy(run = { model.pressed(drawn, a.run) }) })) }
                    },
                    onClick = { },
                ),
        ) {
            // As tall as the message (the row has no height of its own to fill until it is measured).
            if (forMe) Box(Modifier.matchParentSize()) { Box(Modifier.width(3.dp).fillMaxHeight().background(Theme.waiting)) }
            val topGap = if (row.continues) 1.dp else if (Theme.hasHolidayDecor) 15.dp else 10.dp
            Column(Modifier.fillMaxWidth().padding(horizontal = 12.dp).padding(top = topGap, bottom = 3.dp)) {
                // Sent from a topic to the room too (phones.md §4): `回复了话题「…」` above it; a tap opens the topic.
                if (!inTopic && (m.alsoRoom || only)) m.topic?.let { n -> TopicFromLine(n, model.message(n)) { openTopic(n) } }
                // The message it answers, in one line above the head (Discord's): who said it and how it began; a tap goes there.
                // In a message's panel its answers are not quoted (user #724): all of them answer it.
                if (m.replyTo == null || m.replyTo != threadRoot) {
                    row.quoted?.let { QuoteBar(it, handles) { jump(it.seq) } }
                        ?: m.replyTo?.let { n -> QuoteGone(n) { jump(n) } }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (row.continues) Spacer(Modifier.size(faceSide, 1.dp))
                    // Named as the one who said it (review #3305: a button without a name on the topic's page too).
                    else RoomAvatarView(
                        seat, handle = m.from, you = m.from == RoomSeat.you, side = faceSide,
                        modifier = Modifier.padding(top = 2.dp).semantics { contentDescription = RoomWords.who(m.from) }.clickable(role = Role.Button) { model.pressed(drawn) { openCard(m.from) } },
                    )
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        // Who and when, nothing more (2026-11-22, user: 聊天中的信息展示能不能精简一些): the agent is the picture
                        // beside the name; the model, the folder and the mode are on the card.
                        if (!row.continues) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                                Text(
                                    RoomWords.who(m.from), Modifier.weight(1f, fill = false).clickable(role = Role.Button) { model.pressed(drawn) { openCard(m.from) } },
                                    color = Theme.ink, style = if (classic) plain(15, FontWeight.SemiBold) else mono(14, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis,
                                )
                                seat?.card?.agent?.takeIf { it.isNotEmpty() }?.let { RoomAgentMark(it) }
                                // Said in the room about a topic with a status (user #837): `↗ 标题`, a tap opens it.
                                if (showTask) RoomTopicTask.about(m, detail.tasks)?.let { t -> TopicAboutTag(t.title) { t.topic?.let(openTopic) } }
                                Text(RoomWords.time(m.at), color = Theme.inkDim, style = mono(11))
                                if (m.aside) AsideTag()
                                // What it said only in its terminal, posted for it (user #586; the Mac's RoomsParts).
                                if (m.relayed) AsideTag("转自终端", Modifier.semantics { contentDescription = "转自终端：它这一轮没在群里回，这是它在终端里最后说的话，替它发到群里" })
                                // In a message's panel, one said in the room as well (user #725, #5333: unified as `Channel`).
                                if (inRoom) AsideTag("Channel", Modifier.semantics { contentDescription = "Channel：这条在群里也看得到；在这里回的只在这里，除非勾上“同时发送到群”" })
                            }
                        }
                        // Classic (the Mac's, user #487: 每个人的消息分界区分度太低): what a message says, with its files, on a
                        // round block of its own — the user's own on the accent's light tint (#498).
                        // Pixel (the Mac's §9.2, user #644): square, a step off the page, the user's own a step further.
                        Column(
                            if (classic) Modifier.padding(top = if (row.continues) 0.dp else 2.dp)
                                .background(if (m.from == RoomSeat.you) Theme.said else Theme.panel, RoundedCornerShape(Theme.Radius.card))
                                .padding(horizontal = 11.dp, vertical = 7.dp)
                            else Modifier.padding(top = if (row.continues) 0.dp else 2.dp)
                                .background(if (m.from == RoomSeat.you) Theme.said else Theme.panel)
                                .padding(horizontal = 10.dp, vertical = 6.dp),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                        if (m.deleted) {
                            Text("这条消息已删除", color = Theme.inkDim, style = plain(14).copy(fontStyle = FontStyle.Italic))
                        } else {
                            // Said by a member since taken back to before it (user #288): faint, it no longer remembers it.
                            Box(Modifier.alpha(if (m.rewound) 0.55f else 1f)) { RoomMessageText(m.text, handles, classic, folded = long && !expanded) }
                            if (m.rewound) Text("已退回 · 它退回到这之前了，不记得说过这条", color = Theme.inkDim, style = plain(12))
                            if (long) Text(
                                if (expanded) "收起" else "展开全文",
                                Modifier.clickable(role = Role.Button) { expanded = !expanded }.padding(vertical = 2.dp),
                                color = Theme.signal, style = plain(13),
                            )
                            // The files it comes with (they are on the Mac), and those its words name, read from where its
                            // writer works (§9.3, user #934): a picture shown, another file as a card; a tap opens one.
                            val files = remember(m, detail.cwd(m.from)) { RoomTextFiles.shown(m, detail.cwd(m.from)) }
                            MessageFiles(model, files) { nav.openRoomPictures(model, RoomPictureSet.of(among, it, m, detail::cwd)) }
                        }
                        }
                        // Its topic's foot (phones.md §1): who is in it, how many replies, new ones, the last; a tap opens it.
                        // With the answers to it said in the room, counted together (user #724); a tap opens them all.
                        if (!inTopic && (row.answers > 0 || (topic?.replies ?: 0) > 0)) {
                            val answers = remember(model.allMessages, m.seq, row.answers) { if (row.answers == 0) emptyList() else model.allMessages.filter { it.replyTo == m.seq && it.topic != m.seq } }
                            RoomTopicWords.foot(topic, answers)?.let {
                                val recent = topic?.recent?.takeIf { r -> r.isNotEmpty() && topic.replies > 0 } ?: emptyList()
                                TopicFoot(it, detail, new = topic?.unseenFollowed == true, recent = recent) { openTopic(m.seq) }
                            }
                        }
                        val readers = detail.readers(m)
                        val poke = if (m.from == RoomSeat.you && model.waitingFor(m.seq).isNotEmpty()) m.seq else null
                        if (readers != null || poke != null) ReadMark(readers, showMenu, poke?.let { seq -> { scope.launch { model.poke(api, seq) } } }, poking = model.poking == m.seq)
                    }
                }
            }
        }
    }
}

/**
 * One the user sent that the Mac has not said back yet (batch2-send.md, batch2-ios.md): drawn as the user's own, its
 * foot `Sending…` or, amber, `Not Sent · Tap to Retry` with why under it. A tap on one Not Sent offers Retry and
 * Delete; a long press on either offers Delete too (taken off the phone; one the Mac had all along comes back as ever).
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun PendingRow(o: RoomOutgoing, detail: RoomDetail, handles: Set<String>, edit: ((RoomOutgoing) -> Unit)? = null, showMenu: (PixelBox) -> Unit) {
    val classic = LocalLook.current.isClassic
    val rooms = LocalAppModel.current.rooms
    val clipboard = LocalClipboardManager.current
    var bounds by remember { mutableStateOf(Rect.Zero) }
    val notSent = o.state == RoomOutgoing.State.NotSent
    fun menu() = showMenu(PixelBox(anchor = bounds, cancel = null, width = 200.dp, actions = listOfNotNull(
        if (notSent) PixelBox.Action("Retry") { rooms.outbox.retry(o.cid) } else null,
        // Refused (not one the Mac may have): its words back in the box, as to say whom it is for (lead #4590).
        if (notSent && o.why != null && !o.mayBeThere && o.attachments == 0 && edit != null) PixelBox.Action("Edit") { edit(o) } else null,
        PixelBox.Action("Copy", icon = "doc.on.clipboard") { clipboard.setText(AnnotatedString(o.text)) },
        PixelBox.Action("Delete", PixelBox.Action.Role.Destructive, icon = "trash") { rooms.forget(o.cid) },
    )))
    Box(
        Modifier.fillMaxWidth().onGloballyPositioned { bounds = it.boundsInRoot() }
            .combinedClickable(remember { MutableInteractionSource() }, null, onLongClick = { menu() }, onClick = { if (notSent) menu() })
            .semantics { contentDescription = o.foot },
    ) {
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp).padding(top = if (Theme.hasHolidayDecor) 15.dp else 10.dp, bottom = 3.dp), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            RoomAvatarView(detail.seat(RoomSeat.you), handle = RoomSeat.you, modifier = Modifier.padding(top = 2.dp), you = true, side = faceSide)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                    Text(
                        RoomWords.who(RoomSeat.you), Modifier.weight(1f, fill = false),
                        color = Theme.ink, style = if (classic) plain(15, FontWeight.SemiBold) else mono(14, FontWeight.SemiBold), maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                    Text(RoomWords.time(o.at), color = Theme.inkDim, style = mono(11))
                }
                Column(
                    (if (classic) Modifier.padding(top = 2.dp).background(Theme.said, RoundedCornerShape(Theme.Radius.card)).padding(horizontal = 11.dp, vertical = 7.dp)
                    else Modifier.padding(top = 2.dp).background(Theme.said).padding(horizontal = 10.dp, vertical = 6.dp)).alpha(if (notSent) 1f else 0.75f),
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    RoomMessageText(o.text, handles, classic, folded = RoomText.isLong(o.text))
                    if (o.attachments > 0) Text(if (o.attachments == 1) "1 个附件" else "${o.attachments} 个附件", color = Theme.inkDim, style = plain(12))
                }
                Row(Modifier.padding(top = 1.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    if (!notSent) BrailleSpinner(color = Theme.inkDim)
                    Text(o.foot, color = if (notSent) Theme.waiting else Theme.inkDim, style = mono(11), maxLines = 1)
                }
                if (notSent) o.why?.let { Text(it, color = Theme.failed, style = plain(12), maxLines = 4, overflow = TextOverflow.Ellipsis) }
            }
        }
    }
}

/** A reply's quote (the design's): `┌ api：接口改好了，字段见 **T3/api.md**` — the first 60 characters as Markdown. */
@Composable
private fun QuoteBar(quoted: RoomMessage, handles: Set<String>, tap: () -> Unit) {
    val classic = LocalLook.current.isClassic
    Row(
        Modifier.fillMaxWidth().padding(start = faceSide / 2, bottom = if (Theme.hasHolidayDecor) 7.dp else 2.dp).height(IntrinsicSize.Min)
            .clickable(role = Role.Button, onClickLabel = "跳到原消息", onClick = tap),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        if (classic) Box(Modifier.width(2.dp).fillMaxHeight().background(Theme.line)) else Text("┌─", color = Theme.inkDim, style = mono(12))
        Text(RoomWords.who(quoted.from), color = Theme.secondaryInk, style = plain(12, FontWeight.SemiBold), maxLines = 1)
        if (quoted.deleted) Text("已删除", Modifier.weight(1f), color = Theme.inkDim, style = plain(12).copy(fontStyle = FontStyle.Italic), maxLines = 1)
        else Text(
            RoomWords.preview(RoomRow.quoteLine(quoted.text), classic, Theme.secondaryInk, Theme.base, Theme.signal, Theme.code, handles = handles),
            Modifier.weight(1f), color = Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
        )
    }
}

/** A reply whose message the page does not have (further up): a tap reads up to it. */
@Composable
private fun QuoteGone(n: Int, tap: () -> Unit) {
    Text(
        "┌ 回复 #$n", Modifier.padding(start = faceSide / 2, bottom = 2.dp).clickable(role = Role.Button, onClickLabel = "跳到原消息", onClick = tap),
        color = Theme.inkDim, style = mono(12), maxLines = 1,
    )
}

/** Who of those the user's message was for has read it (已定 2): `2/3 已读` at its right; a tap or long press says who. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ReadMark(readers: RoomReaders?, showMenu: (PixelBox) -> Unit, poke: (() -> Unit)?, poking: Boolean) {
    var bounds by remember { mutableStateOf(Rect.Zero) }
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End, verticalAlignment = Alignment.CenterVertically) {
        // 戳一下: what still waits for a busy member given to it now.
        if (poke != null) Text(
            if (poking) "戳…" else "戳一下",
            Modifier.clickable(!poking, role = Role.Button, onClickLabel = "戳一下", onClick = poke).padding(horizontal = 4.dp, vertical = 2.dp),
            color = Theme.signal, style = mono(11), maxLines = 1,
        )
        if (readers != null) {
            fun who() = showMenu(PixelBox(head = readers.word, anchor = bounds, cancel = null, actions = readers.lines.map { PixelBox.Action(it) { } }))
            Text(
                readers.word,
                Modifier.onGloballyPositioned { bounds = it.boundsInRoot() }
                    .combinedClickable(remember { MutableInteractionSource() }, null, role = Role.Button, onClickLabel = "谁已读", onLongClick = { who() }, onClick = { who() })
                    .padding(horizontal = 4.dp, vertical = 2.dp),
                color = if (readers.failed) Theme.failed else Theme.inkDim, style = mono(11), maxLines = 1,
            )
        }
    }
}

/**
 * The box the user writes in: a big round box with `+` (photos) at its left and send at its right, its prompt saying
 * where the message goes (`发消息到 登录…`). The `@name` being typed offers the members, a reply says what it
 * answers. The photos picked wait above it, and go with the message (RoomFileViews).
 */
@Composable
private fun RoomWriter(model: RoomPageModel, detail: RoomDetail, focus: FocusRequester, send: () -> Unit) {
    val seats = detail.seats
    val classic = LocalLook.current.isClassic
    val offers = RoomMention.query(model.draft)?.let { RoomMention.offers(it, seats) } ?: emptyList()
    val where = detail.room.name
    Column(Modifier.fillMaxWidth().background(Theme.base)) {
        Column(
            Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.navigationBars).padding(horizontal = 10.dp, vertical = Theme.Space.s),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            if (offers.isNotEmpty()) MentionPicker(offers, seats) { model.draft = RoomMention.complete(model.draft, it) }
            model.replyTo?.let { n ->
                Row(Modifier.padding(horizontal = 6.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (classic) ClassicIcon(ClassicIconKind.Symbol("arrowshape.turn.up.left"), 14.dp, 13.dp, Theme.secondaryInk)
                    else PixelIconView(PixelIcon.reply, tier = PixelIcon.Tier.Micro, color = Theme.secondaryInk)
                    Text("回复 ${RoomWords.who(model.message(n)?.from ?: "#$n")}", Modifier.weight(1f), color = Theme.secondaryInk, style = mono(12), maxLines = 1)
                    if (classic) {
                        Text("×", Modifier.clickable(role = Role.Button, onClickLabel = "Close") { model.replyTo = null }.padding(horizontal = 6.dp), color = Theme.secondaryInk, style = mono(15))
                    } else {
                        Box(
                            Modifier.clickable(role = Role.Button, onClickLabel = "Close") { model.replyTo = null }.semantics { contentDescription = "Close" }.padding(6.dp),
                            contentAlignment = Alignment.Center,
                        ) { PixelIconView(PixelIcon.close, tier = PixelIcon.Tier.Micro, color = Theme.secondaryInk) }
                    }
                }
            }
            RoomAttachmentStrip(model)
            Box(Modifier.fillMaxWidth()) {
                Row(
                    Modifier.fillMaxWidth().grounded(if (classic) Theme.panel else Color.Transparent, 22.dp).framed(Theme.line, 22.dp).padding(horizontal = 4.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.Bottom, horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    RoomPlusButton(model, roomFilesStart(seats))
                    Box(Modifier.weight(1f).padding(vertical = 9.dp)) {
                        RoomWritingField(
                            model, Modifier.fillMaxWidth().heightIn(max = 140.dp).focusRequester(focus),
                            // The dispatch desk: what the user says is for the dispatch, no `@` needed.
                            placeholder = if (detail.room.desk) "跟调度说要做什么…" else "发消息到 $where…",
                            keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false),
                        )
                    }
                    SquareIconButton(send, "Send", active = model.canSend) { tint ->
                        if (classic) Text("→", color = tint, style = plain(17, FontWeight.Bold))
                        else PixelIconView(PixelIcon.send, tier = PixelIcon.Tier.Inline, color = tint)
                    }
                }
                if (Theme.hasHolidayDecor) {
                    ChristmasSnowdriftCap(Modifier.align(Alignment.TopCenter), cornerRadius = 22.dp)
                }
            }
        }
    }
}

/** Where Files on Mac opens for a room's box (the room's, a topic's): the folder the first local member seated works in. */
@Composable
internal fun roomFilesStart(seats: List<RoomSeat>): String? {
    val app = LocalAppModel.current
    return seats.filter { !it.isUser && it.left == null && !it.isRemote }.mapNotNull { it.terminal }
        .firstNotNullOfOrNull { t -> app.terminals.terminals.firstOrNull { it.id == t }?.workdir }
}

/** The members the `@name` being typed may become, in seat order then `all`; the rule stays on top while long lists scroll (user #4995). */
@Composable
internal fun MentionPicker(offers: List<String>, seats: List<RoomSeat>, pick: (String) -> Unit) {
    val classic = LocalLook.current.isClassic
    val scroll = rememberScrollState()
    LaunchedEffect(offers) { scroll.scrollTo(0) }
    Column(
        Modifier.fillMaxWidth().clip(lookShape(12.dp))
            .grounded(Theme.panel, 12.dp).framed(if (classic) Theme.line else Theme.ink, 12.dp),
    ) {
        Text("只有 @ 到的成员会被唤醒。", Modifier.padding(horizontal = 10.dp, vertical = 6.dp), color = Theme.inkDim, style = plain(11))
        HairRule()
        Column(Modifier.fillMaxWidth().heightIn(max = 220.dp).verticalScroll(scroll)) {
            offers.forEachIndexed { i, handle ->
                val seat = seats.firstOrNull { it.handle == handle }
                Row(
                    Modifier.fillMaxWidth().clickable(role = Role.Button) { pick(handle) }.padding(horizontal = 10.dp, vertical = 9.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    if (handle == RoomSeat.all) Spacer(Modifier.size(10.dp)) else SeatStateMark(seat?.state, Modifier.width(10.dp), mark = seat?.mark)
                    if (handle == RoomSeat.all) Spacer(Modifier.size(18.dp)) else RoomAvatarView(seat, handle = handle, side = 18.dp)
                    Text("@$handle", color = Theme.ink, style = if (classic) plain(14, FontWeight.SemiBold) else mono(14, FontWeight.SemiBold), maxLines = 1)
                    Text(
                        androidx.compose.ui.text.buildAnnotatedString {
                            if (handle == RoomSeat.all) { append("全体，只有你能用"); return@buildAnnotatedString }
                            // What it waits on the user for comes first, in amber: the line is one, its end is what is cut.
                            val waits = seat?.waitingSays
                            if (waits != null) {
                                pushStyle(androidx.compose.ui.text.SpanStyle(color = Theme.waiting)); append(waits); pop()
                            }
                            val stateWord = when {
                                seat == null || waits != null -> null
                                seat.busyElsewhere -> "在别的群忙"
                                else -> seat.state?.word(LocalLook.current)
                            }
                            val rest = listOfNotNull(
                                seat?.card?.let { RoomArt.agentName(it.agent) }, stateWord,
                                if (waits == null) seat?.blockedSays else null, if (seat?.muted == true) "Muted" else null,
                            ).joinToString(" · ")
                            if (waits != null && rest.isNotEmpty()) append(" · ")
                            append(rest)
                        },
                        Modifier.weight(1f), color = Theme.secondaryInk, style = plain(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
                    )
                    seat?.card?.color?.let { ProfileDot(it) }
                }
                if (i != offers.size - 1) HairRule()
            }
        }
    }
}

/** A member's quick answer through its own `/btw` (docs/chatroom-v0.md §13; the Mac's `RoomAsideLabel`): `Aside`, drawn
 *  as a task's tag is. `word`: another such label (「转自终端」, user #586). */
@Composable
internal fun AsideTag(word: String = "Aside", modifier: Modifier = Modifier) {
    val classic = LocalLook.current.isClassic
    Text(
        word,
        modifier.grounded(if (classic) Theme.panel else Color.Transparent, 4.dp).framed(Theme.line, if (classic) 4.dp else 0.dp)
            .padding(horizontal = 4.dp, vertical = 0.dp),
        color = Theme.secondaryInk, style = mono(11), maxLines = 1, textAlign = TextAlign.Center,
    )
}

/** The topic a message said in the room is about (user #837; the Mac's RoomTaskLabel): `↗ 登录接口`; a tap opens it. */
@Composable
internal fun TopicAboutTag(title: String?, tap: (() -> Unit)? = null) {
    val classic = LocalLook.current.isClassic
    Text(
        RoomWords.preview(RoomTopicTask.tag(title), classic, Theme.secondaryInk, Theme.base, Theme.signal, Theme.code),
        Modifier.widthIn(max = 180.dp).grounded(if (classic) Theme.panel else Color.Transparent, 4.dp).framed(Theme.line, if (classic) 4.dp else 0.dp)
            .then(if (tap != null) Modifier.clickable(role = Role.Button, onClickLabel = "打开这个话题") { tap() } else Modifier)
            .padding(horizontal = 4.dp, vertical = 0.dp),
        color = Theme.secondaryInk, style = plain(11), maxLines = 1, overflow = TextOverflow.Ellipsis,
    )
}
