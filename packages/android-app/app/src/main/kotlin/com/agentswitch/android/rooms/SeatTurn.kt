package com.agentswitch.android.rooms

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.agentswitch.android.LocalAppModel
import com.agentswitch.android.demo.LocalDemo
import com.agentswitch.android.demo.LocalDemoScreen
import com.agentswitch.android.LocalNav
import com.agentswitch.android.WhileStarted
import com.agentswitch.android.demo.DemoRooms
import com.agentswitch.android.design.BrailleSpinner
import com.agentswitch.android.design.FormRow
import com.agentswitch.android.design.FormSection
import com.agentswitch.android.design.LocalLook
import com.agentswitch.android.design.SquareButton
import com.agentswitch.android.design.Theme
import com.agentswitch.android.design.mono
import com.agentswitch.android.design.plain
import com.agentswitch.android.terminals.NowLine
import com.agentswitch.android.terminals.TerminalPage
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.api.RetryLedger
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomTurn
import com.agentswitch.kit.api.SeatState
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.TerminalPermission
import com.agentswitch.kit.api.TerminalStatus
import com.agentswitch.kit.api.TurnRead
import com.agentswitch.kit.api.lastRemoteTurn
import com.agentswitch.kit.api.lastTurn
import com.agentswitch.kit.api.remoteSeatTerminal
import com.agentswitch.kit.api.retryFailedTurn
import com.agentswitch.kit.api.retryRemoteSeatTurn
import com.agentswitch.kit.api.terminal
import com.agentswitch.kit.feed.RecordDisplay
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// A member's turn on its card (#1045, as the Mac's thinking sheet, user #350: 这里有没有办法显示一个快捷的入口看思考过程，
// 然后网络失败的时候点一下重试; gap 3.2): what it was last asked, the last thing it did or said, what it is at now, read
// again every two seconds while the card is up; what waits for the user; a turn that failed, with Retry. Tapped, its
// terminal's own page opens over the card (user #1522, #1525). The iPhone's `RoomTurn.swift`.

/**
 * What the card reads of [terminal]'s turn, and Retry. All of it stays with the Mac the room was opened on ([on], by
 * [session], the app's count of Mac changes): on another, nothing more is read, kept or sent (review #1204), by a card
 * opened since from the old room's page neither (review #4310). [scope] is the app's: a
 * Retry under way does not end with the card.
 */
@Stable
class SeatTurn(
    private val room: String, val handle: String, val terminal: String, private val mac: String?,
    private val api: () -> AgentSwitchAPI?, private val session: () -> Int, private val scope: CoroutineScope,
    private val rooms: RoomsStore, private val on: Int, private val refresh: suspend (AgentSwitchAPI) -> Unit,
    val isRemote: Boolean = false,
) {
    /** Its last turn as read, with the session it is of. */
    private var read by mutableStateOf<TurnRead?>(null)

    /** Its terminal as last read. */
    var info by mutableStateOf<TerminalInfo?>(null)
        private set
    var problem by mutableStateOf<String?>(null)
        private set

    /** The last reading again failed: what is shown is from before (review #1205). */
    var stale by mutableStateOf<String?>(null)
        private set

    /** Why the last Retry pressed here did not go, with the failure it is of: never said under another (review #4374). */
    private var said by mutableStateOf<Pair<RetryLedger.Key, String>?>(null)

    fun live() = session() == on

    /** The connection to the Mac the card came up on; null once that is not the one. */
    private fun own(): AgentSwitchAPI? = if (live()) api() else null

    /** The turn read, while it is of the session its terminal is in now: never another's under this one. */
    val shown: TurnRead? get() = read?.takeIf { r -> info?.let { r.isOf(it.harness, it.agentSessionId) } == true }
    val working: Boolean get() = info?.status == TerminalStatus.Working
    val asks: List<TerminalPermission> get() = info?.permissions.orEmpty()

    fun demo(info: TerminalInfo, items: List<RecordItem>) {
        this.info = info
        read = TurnRead(info.harness, info.agentSessionId ?: "", RoomTurn.last(items), cut = false)
    }

    /** The failure shown, as Retry would be pressed on it: its Mac, terminal, session and time; null: none, elsewhere, or no time to tell it by. */
    fun failure(seat: RoomSeat): RetryLedger.Key? {
        if (seat.elsewhere) return null
        val at = seat.failed?.at ?: return null
        if (seat.terminal != terminal) return null
        val node = if (isRemote || seat.isRemote) (seat.nodeId ?: seat.remoteNode) else null
        return RetryLedger.Key(mac, RoomTurn.Failure(terminal, seat.failed?.session?.id, at, node = node))
    }

    /** Retry may be pressed: the Mac is still the one, and none is on its way on this failure, from here or a card opened earlier. */
    fun canRetry(seat: RoomSeat): Boolean = own() != null && failure(seat)?.let { rooms.retries.state(it) != RetryLedger.State.Sending } == true

    /** What became of a Retry on this failure (review #1238). */
    fun retrySays(seat: RoomSeat): String? = failure(seat)?.let { key -> when (rooms.retries.state(key)) {
        RetryLedger.State.Unsure -> if (isRemote) "可能已经重试，请稍候刷新查看。" else "可能已经重试，请先打开终端查看。"
        RetryLedger.State.Sent -> "已重试。"
        RetryLedger.State.Sending, null -> said?.takeIf { it.first == key }?.second
    } }

    /** Another failure, or none: what was said of the last one goes. */
    fun failureChanged() { said = null }

    /** Read once: its terminal, then its session's last turn (using Host A proxy routes for cross-node remote seats; #6229). */
    suspend fun look() {
        val api = own() ?: return
        try {
            val now = if (isRemote) api.remoteSeatTerminal(room, handle) else api.terminal(terminal)
            if (!live()) return
            info = now
            // Another session in the terminal (a /resume): the other's turn goes at once, before this one is read.
            if (read?.isOf(now.harness, now.agentSessionId) == false) { read = null; stale = null }
            val session = now.agentSessionId
            if (session == null) {
                problem = "它的会话还没开始。"
                stale = null
                return
            }
            // A session just begun has no record until something is said in it: nothing done yet, not a fault. One that
            // was read and is gone since is said below (stale).
            val fresh = try {
                if (isRemote) api.lastRemoteTurn(room, handle, now.harness, session, previous = read)
                else api.lastTurn(now.harness, session, previous = read)
            } catch (e: APIError.Http) {
                if (e.status != 404 || e.detail != "no such session" || shown?.items?.isNotEmpty() == true) throw e
                TurnRead(now.harness, session, emptyList(), cut = false)
            }
            // Kept only while its terminal is still in that session.
            if (!live() || info?.agentSessionId != session) return
            read = fresh
            problem = null
            stale = null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (!live()) return
            val why = e.message ?: e.javaClass.simpleName
            if (shown == null) problem = why else stale = "刷新失败，显示的是上次读到的：$why"
        }
    }

    /** The failed turn goes on, by the service's own route: it looks that all is as shown right before it types. Never sent again by itself. */
    fun retry(seat: RoomSeat) {
        val api = own() ?: return
        val key = failure(seat) ?: return
        // A service that does not name the failure's session has no such route either.
        if (seat.failed?.session == null) { said = key to RoomTurn.tooOld; return }
        rooms.retries = rooms.retries.begin(key) ?: return
        said = null
        scope.launch {
            // Broken off, it may have gone.
            var came: RetryLedger.State? = RetryLedger.State.Unsure
            try {
                val went = if (isRemote) api.retryRemoteSeatTurn(room, handle, key.failure)
                else api.retryFailedTurn(key.failure)
                when (went) {
                    RoomTurn.Retried.Sent -> came = RetryLedger.State.Sent
                    RoomTurn.Retried.Unsure -> Unit
                    is RoomTurn.Retried.Refused -> {
                        came = null
                        // A later failure's reason is not covered by an earlier one's late answer (review #4375).
                        if (live() && said?.let { it.first.failure.at > key.failure.at } != true) said = key to went.why
                    }
                }
            } finally {
                rooms.retries = rooms.retries.end(key, came)
            }
            if (live()) refresh(api)
        }
    }

    companion object {
        const val pollIntervalMs = 2_000L
    }
}

/** The card's This Turn: a turn that failed with Retry, what waits for the user, and the turn in a few lines. */
@Composable
fun SeatTurnSection(model: RoomPageModel, seat: RoomSeat, terminal: String) {
    val app = LocalAppModel.current
    val nav = LocalNav.current
    val demo = LocalDemo.current
    val screen = LocalDemoScreen.current
    val turn = remember(model, seat.handle, terminal, seat.isRemote) {
        SeatTurn(
            model.id, seat.handle, terminal, app.profile?.fingerprint, { app.api }, { app.session },
            app.scope, app.rooms, model.opened, { model.refresh(it) }, isRemote = seat.isRemote,
        ).also { t -> if (demo) DemoRooms.turn(seat.handle, screen)?.let { (info, items) -> t.demo(info, items) } }
    }
    if (!demo) WhileStarted(turn) { while (true) { turn.look(); delay(SeatTurn.pollIntervalMs) } }
    LaunchedEffect(turn, seat.failed?.at) { turn.failureChanged() }

    // Its terminal's page, the simple view the Terminals tab opens, over the card: local seats only (remote seats
    // keep Open Terminal hidden on phone; #6229).
    val page = if (seat.isRemote) null else (turn.info ?: if (turn.live()) app.terminals.terminals.firstOrNull { it.id == terminal } else null)
    val open: (() -> Unit)? = page?.let { t -> { if (turn.live()) nav.push("terminal/${t.id}") { TerminalPage(t, from = "Back") } } }

    FormSection("This Turn") {
        var first = true
        val failed = seat.visibleFailed
        if (failed != null && seat.state != SeatState.Exited) {
            FormRow(first = first) { FailedTurn(failed.line.orEmpty(), turn.retrySays(seat), demo || turn.canRetry(seat)) { turn.retry(seat) } }
            first = false
        }
        if (!seat.elsewhere) {
            turn.asks.firstOrNull()?.let { ask ->
                FormRow(Modifier.semantics(mergeDescendants = true) {}, first = first, onClick = open) { Asks(ask, turn.asks.size - 1, opens = open != null, remoteNode = seat.remoteNode) }
                first = false
            }
        }
        FormRow(first = first, onClick = open) { TurnLines(turn, seat, opens = open != null) }
    }
}

/** Text on one line: a few lines of a preview are not the place for its breaks. */
private fun flat(text: String): String = text.lines().map { it.trim() }.filter { it.isNotEmpty() }.joinToString(" ")

/** The turn in a few lines: what it was asked, the last thing it did or said, what it is at now. */
@Composable
private fun TurnLines(turn: SeatTurn, seat: RoomSeat, opens: Boolean) {
    val shown = turn.shown
    val items = shown?.items.orEmpty()
    val problem = turn.problem
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (problem != null) Text(problem, color = Theme.failed, style = plain(13))
        else if (shown == null) Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) { BrailleSpinner() }
        else if (items.isEmpty()) Text("它还没有做过什么。", color = Theme.secondaryInk, style = plain(13))
        turn.stale?.let { Text(it, color = Theme.waiting, style = plain(13)) }
        items.firstOrNull { it.kind == RecordItem.Kind.User }?.text?.let(::flat)?.ifEmpty { null }?.let {
            Text(it, color = Theme.ink, style = plain(15), maxLines = 2, overflow = TextOverflow.Ellipsis)
        }
        items.lastOrNull { it.kind == RecordItem.Kind.Answer || it.kind == RecordItem.Kind.Work }?.let { last ->
            if (last.kind == RecordItem.Kind.Work) {
                Text(RecordDisplay.summary(last, running = !seat.elsewhere && turn.working && last.id == items.last().id), color = Theme.secondaryInk, style = mono(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
            } else {
                Text(flat(last.text), color = Theme.secondaryInk, style = plain(13), maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
        }
        // What it is at now: trying its service again, compacting, or the tool in hand; suppressed when working elsewhere (#6229).
        val info = turn.info
        if (!seat.elsewhere && info != null && turn.working) {
            if (seat.visibleCompacting && info.retry == null) {
                Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                    BrailleSpinner()
                    Text("正在压缩上下文…", color = Theme.secondaryInk, style = plain(13))
                }
            } else {
                NowLine(info.activity, info.subagents, info.statusSince, progress = info.progress, retry = info.retry)
            }
        }
        if (opens && shown != null) {
            Text(if (items.size > 2) "这一轮共 ${items.size}${if (shown.cut) "+" else ""} 项 · 点开看全部" else "点开看它的终端", color = Theme.inkDim, style = mono(11))
        }
    }
}

@Composable
private fun strong() = if (LocalLook.current.isClassic) plain(14, FontWeight.SemiBold) else mono(14, FontWeight.SemiBold)

/** Its last turn ended on an error: what the error said, what became of Retry, and Retry. */
@Composable
private fun FailedTurn(line: String, said: String?, can: Boolean, retry: () -> Unit) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text("上一轮出错结束", color = Theme.failed, style = strong())
            if (line.isNotEmpty()) Text(line, color = Theme.ink, style = plain(13), maxLines = 3, overflow = TextOverflow.Ellipsis)
            if (said != null) Text(said, color = Theme.waiting, style = plain(13))
        }
        SquareButton("Retry", retry, prominent = true, expand = false, enabled = can)
    }
}

/** Its terminal waits for the user (user #1525): what it asks, answered on its terminal's page (read-only for remote seats). */
@Composable
private fun Asks(ask: TerminalPermission, more: Int, opens: Boolean, remoteNode: String?) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(if (ask.isQuestion) "等你回答" else "等你确认权限", color = Theme.waiting, style = strong())
        if (ask.summary.isNotEmpty()) Text(ask.summary, color = Theme.ink, style = plain(13), maxLines = 3, overflow = TextOverflow.Ellipsis)
        val hint = if (opens) {
            if (more > 0) "还有 $more 个 · 点开处理" else "点开处理"
        } else {
            val where = remoteNode ?: "远端节点"
            if (more > 0) "还有 $more 个 · 在 $where 上处理" else "在 $where 上处理"
        }
        Text(hint, color = Theme.inkDim, style = mono(11))
    }
}
