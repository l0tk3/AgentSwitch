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
import com.agentswitch.kit.api.lastTurn
import com.agentswitch.kit.api.room
import com.agentswitch.kit.api.sendTerminalInput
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
 * What the card reads of [terminal]'s turn, and Retry. All of it stays with the Mac the card came up on ([session]: the
 * app's count of Mac changes): on another, nothing more is read, kept or sent (review #1204). [scope] is the app's: a
 * Retry under way does not end with the card.
 */
@Stable
class SeatTurn(
    private val room: String, val handle: String, val terminal: String, private val mac: String?,
    private val api: () -> AgentSwitchAPI?, private val session: () -> Int, private val scope: CoroutineScope,
    private val rooms: RoomsStore, private val refresh: suspend (AgentSwitchAPI) -> Unit,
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

    /** What became of the last Retry pressed here, when nothing went. */
    private var said by mutableStateOf<String?>(null)

    private val on = session()
    private fun live() = session() == on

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

    /**
     * The failure shown, as Retry would be pressed on it: its Mac, terminal, session and time; null: not known well
     * enough to press on.
     */
    fun failure(seat: RoomSeat): RetryLedger.Key? {
        val at = seat.failed?.at ?: return null
        val session = info?.agentSessionId ?: return null
        if (seat.terminal != terminal) return null
        return RetryLedger.Key(mac, RoomTurn.Failure(terminal, session, at))
    }

    /** Retry may be pressed: the Mac is still the one, and it was not pressed on this failure before, here or on a card opened earlier. */
    fun canRetry(seat: RoomSeat): Boolean = own() != null && failure(seat)?.let { rooms.retries.state(it) == null } == true

    /** What became of a Retry on this failure (review #1238). */
    fun retrySays(seat: RoomSeat): String? = when (failure(seat)?.let { rooms.retries.state(it) }) {
        RetryLedger.State.Unsure -> "未能确认 continue 是否已发送，请先打开终端查看。"
        RetryLedger.State.Sent -> "已发送 continue。"
        RetryLedger.State.Sending, null -> said
    }

    /** Another failure, or none: what was said of the last one goes. */
    fun failureChanged() { said = null }

    /** Read once: its terminal, then its session's last turn. */
    suspend fun look() {
        val api = own() ?: return
        try {
            val now = api.terminal(terminal)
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
            val fresh = api.lastTurn(now.harness, session, previous = read)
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

    /**
     * `continue` typed into its terminal — only if, read again just before, it is still the failure Retry was pressed
     * on: the same terminal and session, at rest, the room still saying that failure; and the Mac still the one
     * (review #1204). Otherwise nothing goes and the card shows what is there now.
     */
    fun retry(seat: RoomSeat) {
        val api = own() ?: return
        val key = failure(seat) ?: return
        rooms.retries = rooms.retries.begin(key) ?: return
        said = null
        scope.launch {
            // Past this, `continue` may have reached it even if no answer came back.
            var sending = false
            var came: RetryLedger.State? = null
            try {
                // The room and the terminal as the Mac says them now — this reading's own, not the page's copy, which
                // another reading may have left behind (review #1216).
                val fresh = api.room(room, etag = null)?.first ?: throw IllegalStateException("群没有读到")
                if (!live()) return@launch
                val now = api.terminal(terminal)
                if (!live()) return@launch
                info = now
                if (!RoomTurn.mayRetry(key.failure, fresh.seat(handle), now)) {
                    said = "它已经不在这次出错的状态了，没有发送。"
                    return@launch
                }
                sending = true
                api.sendTerminalInput(terminal, text = RoomTurn.retry, sealed = false)
                came = RetryLedger.State.Sent
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (live() && !sending) said = "没重试：读不到它现在的状态（${e.message ?: e.javaClass.simpleName}）。"
            } finally {
                // A send with no answer may still have gone: kept as such, so this failure is not pressed on again; its
                // terminal is where to look (review #1230, #1238). Nothing went: free again.
                rooms.retries = rooms.retries.end(key, came ?: if (sending) RetryLedger.State.Unsure else null)
            }
            if (came != null && live()) refresh(api)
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
    val turn = remember(model, seat.handle, terminal, app.session) {
        SeatTurn(model.id, seat.handle, terminal, app.profile?.fingerprint, { app.api }, { app.session }, app.scope, app.rooms, { model.refresh(it) })
            .also { t -> if (demo) DemoRooms.turn(seat.handle, screen)?.let { (info, items) -> t.demo(info, items) } }
    }
    if (!demo) WhileStarted(turn) { while (true) { turn.look(); delay(SeatTurn.pollIntervalMs) } }
    LaunchedEffect(turn, seat.failed?.at) { turn.failureChanged() }

    // Its terminal's page, the simple view the Terminals tab opens, over the card: every step is there, and a
    // permission or a question is answered there (user #1522, #1525).
    val page = turn.info ?: app.terminals.terminals.firstOrNull { it.id == terminal }
    val open: (() -> Unit)? = page?.let { t -> { nav.push("terminal/${t.id}") { TerminalPage(t, from = "Back") } } }

    FormSection("This Turn") {
        var first = true
        val failed = seat.failed
        if (failed != null && seat.state != SeatState.Exited) {
            FormRow(first = first) { FailedTurn(failed.line.orEmpty(), turn.retrySays(seat), demo || turn.canRetry(seat)) { turn.retry(seat) } }
            first = false
        }
        turn.asks.firstOrNull()?.let { ask ->
            FormRow(Modifier.semantics(mergeDescendants = true) {}, first = first, onClick = open) { Asks(ask, turn.asks.size - 1) }
            first = false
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
                Text(RecordDisplay.summary(last, running = turn.working && last.id == items.last().id), color = Theme.secondaryInk, style = mono(12), maxLines = 1, overflow = TextOverflow.Ellipsis)
            } else {
                Text(flat(last.text), color = Theme.secondaryInk, style = plain(13), maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
        }
        // What it is at now: trying its service again, compacting, or the tool in hand; nothing once it has stopped.
        val info = turn.info
        if (info != null && turn.working) {
            if (seat.compacting && info.retry == null) {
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

/** Its terminal waits for the user (user #1525): what it asks, answered on its terminal's page. */
@Composable
private fun Asks(ask: TerminalPermission, more: Int) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(if (ask.isQuestion) "等你回答" else "等你确认权限", color = Theme.waiting, style = strong())
        if (ask.summary.isNotEmpty()) Text(ask.summary, color = Theme.ink, style = plain(13), maxLines = 3, overflow = TextOverflow.Ellipsis)
        Text(if (more > 0) "还有 $more 个 · 点开处理" else "点开处理", color = Theme.inkDim, style = mono(11))
    }
}
