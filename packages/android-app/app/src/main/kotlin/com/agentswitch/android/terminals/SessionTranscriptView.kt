package com.agentswitch.android.terminals

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.BuildConfig
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.LocalCovered
import com.agentswitch.android.LocalLeaving
import com.agentswitch.android.LocalNav
import com.agentswitch.android.WhileStarted
import com.agentswitch.android.demo.DemoData
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.design.BarBack
import com.agentswitch.android.design.BarWord
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.HairRule
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.NavBar
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.android.design.PixelSprite
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.lookShape
import com.agentswitch.android.design.lookWord
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.api.RecordStep
import com.agentswitch.kit.api.ResumeOutcome
import com.agentswitch.kit.api.ResumeTerminalRequest
import com.agentswitch.kit.api.SessionLockState
import com.agentswitch.kit.api.SessionSummary
import com.agentswitch.kit.api.SubagentDisplay
import com.agentswitch.kit.api.SubagentSummary
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.resumeTerminal
import com.agentswitch.kit.api.sessionElsewhere
import com.agentswitch.kit.api.sessionSubagents
import com.agentswitch.kit.api.terminal
import com.agentswitch.kit.design.PixelArt
import com.agentswitch.kit.feed.MessageDisplay
import com.agentswitch.kit.feed.ModelName
import com.agentswitch.kit.support.PathDisplay
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The agents a past session can be resumed in (the iPhone's `TerminalsTab.resumable`). */
private val resumable = setOf("claude-code", "codex", "opencode", "pi", "grok", "agy")

/** A running session is read again this often (the iPhone's `SessionsView.activePoll`). */
private const val activePollMs = 10_000L

/** Live read-only record poll interval while externally held (#6312; ETag / 304). */
private const val liveRecordPollMs = 2_000L

/** External lock-status poll interval while watching an externally-held session (#6312). */
private const val liveElsewherePollMs = 2_500L

/**
 * One coding session, read only (control-v0 §3; terminal-v0 §1 second round; simple-view-v0 §0; #6312): its record,
 * oldest first — what you wrote on the right under its time, the agent's answers laid out as Markdown, each run of work
 * on one line that opens into its steps, with what it changed beside it.
 *
 * When a session is held by an external app (`409 elsewhere`, or detected via `GET /sessions/:harness/:id/elsewhere`),
 * this page runs in **Read-Only Live Mode**: polling `/record` (ETag 304) every 2 s and `/elsewhere` every 2.5 s only
 * while visible on screen, replacing the composer with a restrained lock/takeover bar (`Running in <app> · Read-only`
 * + `Fork`, flipping to `Available to take over` + `Take Over` once released, or auto-switching when `openTerminalId`
 * appears).
 */
@Composable
fun SessionTranscriptView(
    session: SessionSummary,
    resuming: Boolean = false,
    resume: (() -> Unit)? = null,
    initialLock: SessionLockState? = null,
    initialRequest: ResumeTerminalRequest? = null,
    modeAlreadyChosen: Boolean = false,
    onOpenedTerminal: ((TerminalInfo) -> Unit)? = null,
    onFolderGone: ((MovedFolder) -> Unit)? = null,
) {
    val model = LocalAppModel.current
    val nav = LocalNav.current
    val scope = rememberCoroutineScope()
    val demo = LocalDemo.current
    val screen = LocalDemoScreen.current
    val covered = LocalCovered.current
    val leaving = LocalLeaving.current
    val openedMac = remember(session.id) { model.session }
    val record = remember(session.id) {
        SessionRecordModel(demo = if (BuildConfig.DEBUG) ({ h, id -> DemoData.sessionRecord(h, id, screen) }) else null)
    }
    val shown = record.session ?: session
    val hasChanges = session.harness == "claude-code" || session.harness == "codex"
    val listState = rememberLazyListState()
    var menu by remember { mutableStateOf(false) }
    var anchor by remember { mutableStateOf<Rect?>(null) }
    var subagents by remember(session.id) { mutableStateOf<List<SubagentSummary>>(emptyList()) }
    var openSubagent by remember(session.id) { mutableStateOf<SubagentOpenRequest?>(null) }

    // External-lock live-view state (#6312).
    var lockState by remember(session.id, initialLock) { mutableStateOf(initialLock) }
    var watchEpoch by remember(session.id) { mutableIntStateOf(0) }
    var acting by remember(session.id) { mutableStateOf(false) }
    var actionError by remember(session.id) { mutableStateOf<String?>(null) }
    var bypassPendingFork by remember(session.id) { mutableStateOf<Boolean?>(null) }
    var switchedToTerminal by remember(session.id) { mutableStateOf(false) }
    val effectiveRequest = remember(session, initialRequest) {
        initialRequest ?: ResumeTerminalRequest(
            harness = session.harness,
            cwd = session.cwd,
            agentSessionId = session.sessionId,
            title = session.title.ifEmpty { null },
            mode = session.mode,
        )
    }
    val canInteract = onOpenedTerminal != null && session.harness in resumable
    val visible = !covered && !leaving && !switchedToTerminal && openSubagent == null

    fun handOffTerminal(t: TerminalInfo) {
        if (switchedToTerminal || model.session != openedMac) return
        switchedToTerminal = true
        onOpenedTerminal?.invoke(t)
    }

    suspend fun switchToOpenTerminal(terminalId: String, api: AgentSwitchAPI) {
        if (switchedToTerminal || model.session != openedMac || !model.isCurrent(api)) return
        model.terminals.refreshList(api)
        val found = model.terminals.terminals.firstOrNull { it.id == terminalId }
            ?: try { api.terminal(terminalId) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        if (found != null && model.session == openedMac && model.isCurrent(api)) {
            handOffTerminal(found)
        }
    }

    fun runResume(fork: Boolean, chosenMode: String? = null) {
        if (acting || switchedToTerminal || model.session != openedMac) return
        if (demo) return
        if (chosenMode == null && !modeAlreadyChosen && effectiveRequest.mode == "bypass") {
            bypassPendingFork = fork
            return
        }
        val api = model.api ?: return
        val req = effectiveRequest.copy(
            fork = if (fork) true else null,
            mode = chosenMode ?: effectiveRequest.mode,
        )
        acting = true
        actionError = null
        scope.launch {
            try {
                val outcome = api.resumeTerminal(req)
                if (model.session != openedMac || !model.isCurrent(api)) return@launch
                when (outcome) {
                    is ResumeOutcome.Started -> handOffTerminal(outcome.terminal)
                    is ResumeOutcome.Existing -> handOffTerminal(outcome.terminal)
                    is ResumeOutcome.Elsewhere -> {
                        // External app holds (or re-acquired) the lock: enter/revert to State A smoothly.
                        lockState = SessionLockState.fromElsewhere409(session.harness, outcome.app, outcome.forkable)
                        watchEpoch += 1
                    }
                    is ResumeOutcome.FolderGone -> {
                        val handler = onFolderGone
                        if (handler != null) {
                            val r = Resuming(api, openedMac, session.id, session.displayTitle, req, modeChosen = chosenMode != null || modeAlreadyChosen)
                            handler(MovedFolder(session.displayTitle, outcome.cwd, outcome.alike, outcome.near, null, r))
                        } else {
                            actionError = "会话所在的文件夹已不存在。"
                        }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (model.session == openedMac && model.isCurrent(api)) {
                    actionError = e.message ?: e.javaClass.simpleName
                }
            } finally {
                acting = false
            }
        }
    }

    suspend fun loadSubagents() {
        val api = model.api
        if (api == null) {
            if (BuildConfig.DEBUG) subagents = DemoData.subagents(screen)
            return
        }
        try {
            subagents = api.sessionSubagents(session.harness, session.sessionId)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
        }
    }

    // Record polling: ETag / 304 every 2 s while in live-lock mode (or 10 s while active), paused whenever hidden/covered.
    val liveWatching = lockState != null
    WhileStarted(listOf("record", session.id, model.api, visible, liveWatching)) {
        if (!visible) return@WhileStarted
        record.follow(session.harness, session.sessionId)
        record.refresh(model.api)
        loadSubagents()
        if (demo) return@WhileStarted
        while (true) {
            val pollMs = when {
                lockState != null -> liveRecordPollMs
                (record.session ?: session).active -> activePollMs
                else -> break
            }
            delay(pollMs)
            if (model.session != openedMac) break
            val changed = record.refresh(model.api)
            if (changed) loadSubagents()
        }
    }

    // External lock-status polling: every 2.5 s while visible & watching; stops on older daemon 404 or unlocked history.
    WhileStarted(listOf("elsewhere", session.id, model.api, visible, canInteract, watchEpoch)) {
        if (demo || !visible || !canInteract) return@WhileStarted
        val api = model.api ?: return@WhileStarted
        while (true) {
            val status = try {
                api.sessionElsewhere(session.harness, session.sessionId)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                if (lockState == null) break
                delay(liveElsewherePollMs)
                continue
            }
            if (model.session != openedMac || !model.isCurrent(api)) break
            val next = SessionLockState.reduce(lockState, session.harness, status)
            lockState = next
            when (next) {
                is SessionLockState.Opened -> {
                    switchToOpenTerminal(next.terminalId, api)
                    break
                }
                is SessionLockState.Locked -> {
                    if (next.unsupported) break
                }
                is SessionLockState.Available -> Unit
                null -> break
            }
            delay(liveElsewherePollMs)
        }
    }
    // The latest is what matters: opened at the end, and following it as it grows.
    val last = record.items.lastOrNull()
    LaunchedEffect(last) {
        withFrameNanos { }
        val end = listState.layoutInfo.totalItemsCount - 1
        if (end >= 0) listState.scrollToItem(end)
    }
    // `transcriptfiles`: ⋯ › Show in Files, as a tap would open it (the menu's own state; the Files tab has no sheet here).
    LaunchedEffect(Unit) { if (BuildConfig.DEBUG && screen == "transcriptfiles") { delay(800); menu = true } }

    fun showInFiles() {
        menu = false
        nav.popToRoot()
        model.showInFiles(shown.cwd)
    }
    PixelBoxEffect(menu, onDismiss = { menu = false }) {
        PixelBox(anchor = anchor, cancel = null, actions = listOf(PixelBox.Action("Show in Files") { showInFiles() }))
    }
    PixelBoxEffect(bypassPendingFork, onDismiss = { bypassPendingFork = null }) { pendingFork ->
        PixelBox(
            head = "Bypass", tone = PixelBox.Tone.Amber,
            message = "「${shown.displayTitle}」上次以 Bypass 运行。确认以哪种权限模式继续：",
            actions = listOf(
                PixelBox.Action("Auto") { runResume(fork = pendingFork, chosenMode = "auto") },
                PixelBox.Action("Bypass", PixelBox.Action.Role.Primary) { runResume(fork = pendingFork, chosenMode = "bypass") },
            ),
        )
    }

    val unmatchedTopSubagents = remember(record.items, subagents) {
        if (subagents.isEmpty()) emptyList()
        else {
            val matchedIds = HashSet<String>()
            for (item in record.items) {
                if (item.kind != RecordItem.Kind.Work) continue
                for (step in item.steps) {
                    if (step.kind == RecordStep.Kind.Agent) {
                        SubagentDisplay.matchStep(step, subagents)?.let { matchedIds.add(it.id) }
                    }
                }
            }
            SubagentDisplay.topLevel(subagents).filter { it.id !in matchedIds }
        }
    }

    Box(Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize().background(Theme.base)) {
            NavBar(
                MessageDisplay.readable(shown.displayTitle),
                leading = { BarBack({ nav.pop() }) },
                trailing = {
                    BarWord(
                        "⋯", { menu = true }, enabled = shown.cwd.isNotEmpty(),
                        modifier = Modifier.onGloballyPositioned { anchor = it.boundsInRoot() },
                        color = if (LocalLook.current.isClassic) Theme.signal else Theme.ink,
                    )
                },
            )
            LazyColumn(
                Modifier.weight(1f).fillMaxWidth(), listState,
                contentPadding = PaddingValues(horizontal = Theme.Space.l, vertical = Theme.Space.m),
                verticalArrangement = Arrangement.spacedBy(Theme.Space.l),
            ) {
                item(key = "header") { Header(shown) }
                record.error?.let { error -> item(key = "error") { Text(error, color = Theme.failed, style = plain(13)) } }
                if (record.loaded) {
                    if (record.items.isEmpty() && record.error == null) {
                        item(key = "empty") { Text("无记录。会话可能已被删除。", color = Theme.inkDim, style = plain(13)) }
                    }
                    if (record.more) {
                        item(key = "earlier") {
                            Row(
                                Modifier.fillMaxWidth().clickable(remember { MutableInteractionSource() }, null, enabled = !record.loadingEarlier, role = Role.Button) {
                                    scope.launch { record.earlier(model.api) }
                                }.padding(vertical = 4.dp),
                                horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically,
                            ) {
                                if (record.loadingEarlier) BrailleSpinner(color = Theme.secondaryInk)
                                Text(lookWord("Earlier"), color = Theme.signal, style = mono(13, FontWeight.Medium))
                            }
                        }
                    }
                    items(record.items, key = { it.id }) { item ->
                        RecordItemRow(
                            item,
                            changes = if (hasChanges) ({ nav.present("changes") { ChangesSheet(session.harness, session.sessionId, item.id) } }) else null,
                            pictures = RecordPictureSource(session.harness, session.sessionId),
                            subagents = subagents,
                            onOpenSubagent = { id, peerIds ->
                                openSubagent = SubagentOpenRequest(id, SubagentDisplay.turnScope(id, peerIds, subagents))
                            },
                        )
                    }
                    if (unmatchedTopSubagents.isNotEmpty()) {
                        item(key = "subagents-unmatched") {
                            SubagentInlineList(
                                unmatchedTopSubagents,
                                onOpen = { id ->
                                    openSubagent = SubagentOpenRequest(id, SubagentDisplay.turnScope(id, listOf(id), subagents))
                                },
                            )
                        }
                    }
                } else if (record.error == null) {
                    item(key = "loading") {
                        Box(Modifier.fillMaxWidth().padding(top = Theme.Space.xl), contentAlignment = Alignment.Center) { BrailleSpinner(color = Theme.secondaryInk) }
                    }
                }
                item(key = "end") { Spacer(Modifier.height(1.dp)) }
            }
            val currentLock = lockState
            when {
                currentLock is SessionLockState.Locked || currentLock is SessionLockState.Available -> {
                    ReadOnlyLockBar(
                        state = currentLock,
                        acting = acting,
                        error = actionError,
                        onTakeOver = { runResume(fork = false) },
                        onFork = { runResume(fork = true) },
                    )
                }
                (canInteract || resume != null) && session.harness in resumable -> {
                    val busy = resuming || acting
                    Column(Modifier.fillMaxWidth().background(Theme.base).windowInsetsPadding(WindowInsets.navigationBars).padding(horizontal = Theme.Space.l, vertical = Theme.Space.s), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        actionError?.let { Text(it, color = Theme.failed, style = plain(12), maxLines = 2, overflow = TextOverflow.Ellipsis) }
                        if (busy) {
                            Box(
                                Modifier.fillMaxWidth().background(Theme.fill, lookShape(10.dp)).padding(vertical = 10.dp),
                                contentAlignment = Alignment.Center,
                            ) { BrailleSpinner(color = if (LocalLook.current.isClassic) Theme.onFill else Theme.base) }
                        } else {
                            SquareButton("Resume", { if (canInteract) runResume(fork = false) else resume?.invoke() }, prominent = true)
                        }
                    }
                }
            }
        }
        val activeSheet = openSubagent
        if (activeSheet != null) {
            SubagentSheetOverlay(
                harness = session.harness,
                sessionId = session.sessionId,
                initialId = activeSheet.id,
                scope = activeSheet.scope,
                subagents = subagents,
                onRefreshSubagents = { loadSubagents() },
                onDismiss = { openSubagent = null },
                demoRecord = if (BuildConfig.DEBUG) ({ subId -> DemoData.subagentRecord(subId) }) else null,
            )
        }
    }
}

@Composable
private fun Header(s: SessionSummary) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(Theme.Space.s)) {
        SelectionContainer { Text(MessageDisplay.readable(s.displayTitle), color = Theme.ink, style = plain(20, FontWeight.SemiBold)) }
        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
            if (s.active) {
                BrailleSpinner()
                Text("Busy", color = Theme.busy, style = mono(12, FontWeight.Medium))
                Text("·", color = Theme.inkDim, style = mono(12))
            }
            Text(
                listOfNotNull(s.harnessName, s.model?.let { ModelName.display(it) }, s.branch, recordRelative(s.updated)).joinToString(" · "),
                Modifier.weight(1f, fill = false), color = Theme.secondaryInk, style = mono(12), maxLines = 1, overflow = TextOverflow.Ellipsis,
            )
        }
        if (s.cwd.isNotEmpty()) {
            Text(PathDisplay.short(s.cwd), color = Theme.secondaryInk, style = mono(12), maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
        }
    }
}

/**
 * Restrained bottom action bar replacing the composer while a session is externally occupied or ready for takeover (#6312).
 * Zero colored boxes/borders/pills and zero 120Hz animations; respects Classic & Pixel tokens.
 */
@Composable
private fun ReadOnlyLockBar(
    state: SessionLockState,
    acting: Boolean,
    error: String?,
    onTakeOver: () -> Unit,
    onFork: () -> Unit,
) {
    val classic = LocalLook.current.isClassic
    val locked = state as? SessionLockState.Locked
    val available = state is SessionLockState.Available
    val dotColor = if (available) Theme.done else Theme.waiting.copy(alpha = 0.85f)
    val statusText = when (state) {
        is SessionLockState.Locked -> state.statusText
        is SessionLockState.Available -> state.statusText
        is SessionLockState.Opened -> ""
    }
    Column(Modifier.fillMaxWidth().background(if (classic) Theme.panel else Theme.base)) {
        HairRule()
        Column(
            Modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.navigationBars)
                .padding(horizontal = Theme.Space.l, vertical = Theme.Space.m),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            error?.let {
                Text(it, color = Theme.failed, style = plain(12), maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            Row(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (classic) {
                    Box(Modifier.size(7.dp).clip(CircleShape).background(dotColor))
                } else {
                    PixelSprite(PixelArt.square, pixel = 2.dp, color = dotColor)
                }
                Text(
                    statusText,
                    Modifier.weight(1f),
                    color = if (available) Theme.ink else Theme.secondaryInk,
                    style = if (classic) plain(13, if (available) FontWeight.Medium else FontWeight.Normal) else mono(12, if (available) FontWeight.Medium else FontWeight.Normal),
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                if (acting) {
                    BrailleSpinner(color = Theme.secondaryInk)
                } else {
                    when {
                        available -> {
                            if (state.forkable) {
                                SquareButton("Fork", onFork, prominent = false, expand = false)
                            }
                            SquareButton("Take Over", onTakeOver, prominent = true, expand = false)
                        }
                        locked != null -> {
                            if (locked.unsupported) {
                                SquareButton("Try Take Over", onTakeOver, prominent = false, expand = false)
                            }
                            if (locked.forkable) {
                                SquareButton("Fork", onFork, prominent = false, expand = false)
                            }
                        }
                    }
                }
            }
        }
    }
}
