package com.agentswitch.android.terminals

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.ProfileChoice
import com.agentswitch.kit.api.ResumeOutcome
import com.agentswitch.kit.api.ResumeTerminalRequest
import com.agentswitch.kit.api.SessionSummary
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.resumeTerminal
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/**
 * One going on of a session, from the press to what comes of it, through whatever is asked in between (its old context,
 * its mode, a fork, another folder): the Mac it was asked on (`api`, `turn`: the app's count of Mac changes) and the
 * whole request, the target profile and the yes to its old context in it. Each step is this one with a change, never
 * put together anew from what the app is on by then (review #4185, #4199).
 */
class Resuming(
    val api: AgentSwitchAPI?, val turn: Int,
    /** The session as the list has it (`SessionSummary.id`), or its own id for a running terminal's. */
    val id: String,
    val title: String,
    val request: ResumeTerminalRequest,
    /** Asked how it goes on (a Bypass one): not asked again. */
    val modeChosen: Boolean = false,
    /** The question it is in about a folder that is gone. */
    val moved: MovedFolder? = null,
) {
    fun with(request: ResumeTerminalRequest, modeChosen: Boolean = this.modeChosen, moved: MovedFolder? = this.moved) =
        Resuming(api, turn, id, title, request, modeChosen, moved)
}

/**
 * Sessions going on, as the terminals' list and a transcript's page ask it: `Resume`, `Resume As`, `Continue As` (a
 * running terminal's), one at a time. On the Mac it was asked on only: checked before each sending and after each
 * answer, and every question about it goes when the app is on another (`keepTo`).
 */
@Stable
class SessionResumes(
    private val api: () -> AgentSwitchAPI?, private val turn: () -> Int, private val scope: CoroutineScope,
    /** It goes on in this terminal; the running one it took over from, if any, is gone. */
    private val started: (terminal: TerminalInfo, replaced: String?) -> Unit,
    private val failed: (String) -> Unit,
) {
    /** Going on under another profile, asked first: its old context goes along. */
    class Ask(val resuming: Resuming, val profile: String) {
        /** `Continue As`: a running terminal ends for it. */
        val ends: Boolean get() = resuming.request.switchFrom != null
    }

    class Elsewhere(val resuming: Resuming, val app: String?, val forkable: Boolean? = null) {
        val displayApp: String get() = app?.takeIf { it.isNotBlank() } ?: "another app"
        val canFork: Boolean get() = forkable ?: com.agentswitch.kit.api.SessionLockState.defaultForkable(resuming.request.harness)
    }

    var ask by mutableStateOf<Ask?>(null)

    /** Last run in Bypass, asked about before it goes on. */
    var bypass by mutableStateOf<Resuming?>(null)

    /** Open in another program: the choice to fork. */
    var elsewhere by mutableStateOf<Elsewhere?>(null)

    /** Its folder is gone: one is picked for it (docs/terminal-v0.md §5). */
    var movedFolder by mutableStateOf<MovedFolder?>(null)

    /** The one the Mac is being asked to go on with. */
    var opening by mutableStateOf<Resuming?>(null)
        private set

    private fun isOn(r: Resuming) = r.turn == turn() && r.api === api()

    /**
     * Continue a session in place (one record, one writer): the terminal that has it already, a new one, or the choice
     * to fork. It goes on in the mode it last had, under the profile it last ran under or, asked first, `profile`.
     * `asked`: the app's Mac when the row, menu or page it was pressed on was made.
     */
    fun resume(s: SessionSummary, asked: Int, profile: ProfileChoice? = null) {
        if (asked != turn()) return
        val r = Resuming(
            api(), asked, s.id, s.displayTitle,
            ResumeTerminalRequest(
                harness = s.harness, cwd = s.cwd, agentSessionId = s.sessionId, title = s.title.ifEmpty { null }, mode = s.mode,
                profile = profile?.id, allowContextTransfer = if (profile != null) true else null,
            ),
        )
        if (profile != null) ask = Ask(r, profile.name) else goOn(r)
    }

    /** A running terminal's session goes on under another profile: the Mac ends the terminal; a Bypass one in Auto. */
    fun continueAs(t: TerminalInfo, asked: Int, profile: ProfileChoice) {
        val session = t.agentSessionId ?: return
        if (asked != turn()) return
        ask = Ask(
            Resuming(
                api(), asked, session, t.name,
                ResumeTerminalRequest(
                    harness = t.harness, cwd = t.cwd, agentSessionId = session, title = t.name, mode = if (t.mode == "bypass") "auto" else t.mode,
                    profile = profile.id, allowContextTransfer = true, switchFrom = t.id,
                ),
            ),
            profile.name,
        )
    }

    /** Yes to the old context going along, or nothing to ask of it. */
    fun goOn(r: Resuming) {
        if (!isOn(r)) return
        if (r.request.mode == "bypass" && !r.modeChosen) bypass = r else send(r)
    }

    fun inMode(r: Resuming, mode: String) = send(r.with(r.request.copy(mode = mode), modeChosen = true))

    fun fork(r: Resuming) = send(r.with(r.request.copy(fork = true)))

    fun inFolder(moved: MovedFolder, folder: String) = send(moved.resuming.with(moved.resuming.request.continuing(folder), moved = moved.copy(missing = folder)))

    private fun send(r: Resuming) {
        val api = r.api ?: return
        if (opening != null || !isOn(r)) return
        opening = r
        scope.launch {
            try {
                val outcome = api.resumeTerminal(r.request)
                if (isOn(r)) came(outcome, r)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (isOn(r)) failed(e.message ?: e.javaClass.simpleName)
            } finally {
                if (opening === r) opening = null
            }
        }
    }

    private fun came(outcome: ResumeOutcome, r: Resuming) {
        val running = r.request.switchFrom
        when (outcome) {
            is ResumeOutcome.Started -> started(outcome.terminal, running)
            is ResumeOutcome.Existing -> started(outcome.terminal, running)
            is ResumeOutcome.Elsewhere ->
                if (running != null) failed("The session is open in another program. Quit it there first.")
                else elsewhere = Elsewhere(r, outcome.app, outcome.forkable)
            is ResumeOutcome.FolderGone ->
                if (running != null) failed("The session's folder is gone. Resume it from its earlier session and pick a folder.")
                // The one picked is missing too: the same question, that said.
                else movedFolder = (r.moved ?: MovedFolder(r.title, outcome.cwd, outcome.alike, outcome.near, null, r)).copy(resuming = r)
        }
    }

    /** Another Mac now: no question of the one before stays, and one still being answered holds nothing up here. */
    fun keepTo(turn: Int) {
        if (ask?.resuming?.turn != turn) ask = null
        if (bypass?.turn != turn) bypass = null
        if (elsewhere?.resuming?.turn != turn) elsewhere = null
        if (movedFolder?.resuming?.turn != turn) movedFolder = null
        if (opening?.turn != turn) opening = null
    }

    companion object {
        /** What going on under another profile takes along (lead #4187: the same on both phones). */
        const val context = "The old context goes along: messages, code, paths and tool output. The session may get a new ID. Your work files are not touched."
        const val ending = "This terminal ends, and what it is doing now is cut off. A Bypass session goes on in Auto."
    }
}
