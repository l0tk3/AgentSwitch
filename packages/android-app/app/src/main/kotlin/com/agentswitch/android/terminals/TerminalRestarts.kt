package com.agentswitch.android.terminals

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.android.AppModel
import com.agentswitch.android.design.PixelBox
import com.agentswitch.android.design.PixelBoxEffect
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.RestartAsked
import com.agentswitch.kit.api.RestartFlow
import com.agentswitch.kit.api.RestartWords
import com.agentswitch.kit.api.cancelRestart
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** What came of a restart, said over the Mac it was asked of (`session`: the app's count of Mac changes). */
class RestartSaid(val head: String, val message: String, val session: Int, val tone: PixelBox.Tone = PixelBox.Tone.Amber)

/**
 * Restart on New Version (docs/terminal-v0.md「agent 更新后重启到新版本」, lead #4085, #4183), as the terminals' list and
 * a terminal's page both ask it: the question, what came of it, and whether the Mac is being asked now (one at a time).
 * What restarts now is in `TerminalsStore.restarting`, and where each went on in `restarted`, for both to see. All of
 * it stays with the Mac it was asked of (review #4116). It runs in the app's scope: leaving the page does not end it.
 */
@Stable
class TerminalRestarts(
    private val api: () -> AgentSwitchAPI?, private val session: () -> Int, private val scope: CoroutineScope,
    private val store: TerminalsStore, private val refresh: suspend () -> Unit,
) {
    constructor(model: AppModel) : this({ model.api }, { model.session }, model.scope, model.terminals, { model.refreshTerminals() })

    var ask by mutableStateOf<RestartAsked?>(null)
    var said by mutableStateOf<RestartSaid?>(null)

    /**
     * The Mac being asked now (`session`). It holds up nothing on another: a slow answer from the one before neither
     * keeps this one from being asked nor, coming back, lets go of what is asked here (review #4213).
     */
    private var asking by mutableStateOf<Int?>(null)

    /** A restart may be asked for: none is being asked about or under way. */
    val free: Boolean get() = asking != session() && store.restarting.isEmpty()

    /**
     * The Mac is asked what restarting `ids` would do; the question follows — about those terminals only, whatever
     * else the Mac would take (review #4112) — or why there is nothing to restart.
     */
    fun ask(ids: List<String>, head: String) {
        val api = api() ?: return
        if (!free) return
        // Asked of this Mac, kept with it: after a switch to another, what comes back is dropped (review #4116).
        val on = session()
        asking = on
        scope.launch {
            try {
                val asked = RestartFlow.ask(api, on, ids, head)
                if (session() != on) return@launch
                when (asked) {
                    is RestartFlow.Asked.Question -> ask = asked.asked
                    is RestartFlow.Asked.Nothing -> said = RestartSaid("Not Restarted", asked.words, on)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failed(e, on)
            } finally {
                if (asking == on) asking = null
            }
        }
    }

    /**
     * Confirmed: those at rest restart now, one after the other; the busy ones once they rest. Failures are said. Only
     * on the Mac it was asked of: on another now, nothing is sent (review #4116).
     */
    fun restart(asked: RestartAsked) {
        if (!free || !asked.isOn(api(), session())) return
        val now = asked.plan.restarts.map { it.id }.toSet()
        asking = asked.session
        store.restarting += now
        scope.launch {
            try {
                val results = RestartFlow.confirm(asked, api(), session()) ?: return@launch
                if (session() != asked.session) return@launch
                val moved = results.filter { it.ok }.mapNotNull { r -> r.terminal?.let { r.id to it } }
                for ((old, _) in moved) store.remove(old)
                // The new ones are in the list before a page goes on to one of them.
                refresh()
                if (session() != asked.session) return@launch
                store.restarted += moved
                RestartWords.failed(results)?.let { said = RestartSaid("Not Restarted", it, asked.session) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (session() == asked.session) refresh()
                failed(e, asked.session)
            } finally {
                // On another Mac now, the store was emptied with the change.
                if (session() == asked.session) store.restarting -= now
                if (asking == asked.session) asking = null
            }
        }
    }

    /** A restart waiting for its terminal's rest, called off (too late once it is under way: the Mac says so). */
    fun cancel(id: String) {
        val api = api() ?: return
        val on = session()
        scope.launch {
            try {
                api.cancelRestart(id)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                failed(e, on)
            }
            refresh()
        }
    }

    private fun failed(e: Exception, on: Int) {
        if (session() == on) said = RestartSaid("Error", e.message ?: e.javaClass.simpleName, on, PixelBox.Tone.Red)
    }

    /** Another Mac now: nothing of the one before stays. */
    fun keepTo(session: Int) {
        if (ask?.session != session) ask = null
        if (said?.session != session) said = null
    }
}

/** The question and what came of it, only over the Mac they are about (review #4116). */
@Composable
fun RestartBoxes(restarts: TerminalRestarts, session: Int) {
    LaunchedEffect(session) { restarts.keepTo(session) }
    PixelBoxEffect(restarts.ask?.takeIf { it.session == session }, onDismiss = { restarts.ask = null }) { ask ->
        PixelBox(
            head = ask.head, tone = PixelBox.Tone.Amber, message = ask.question,
            actions = listOf(PixelBox.Action("Restart", PixelBox.Action.Role.Primary) { restarts.restart(ask) }),
        )
    }
    PixelBoxEffect(restarts.said?.takeIf { it.session == session }, onDismiss = { restarts.said = null }) { said ->
        PixelBox(head = said.head, tone = said.tone, message = said.message, cancel = null, actions = listOf(PixelBox.Action("OK", PixelBox.Action.Role.Primary) {}))
    }
}
