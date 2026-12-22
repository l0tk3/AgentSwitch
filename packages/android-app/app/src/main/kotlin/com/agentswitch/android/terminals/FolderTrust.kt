package com.agentswitch.android.terminals

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.NewSessionTrust
import com.agentswitch.kit.api.TrustCheck
import com.agentswitch.kit.api.trustCheck
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

/** `Trust This Folder` in a new session's sheet: the tick, and what the Mac last said of which agent and folder. */
@Stable
class FolderTrust {
    /** Ticked each time the sheet is opened. */
    var ticked: Boolean by mutableStateOf(true)
    private var answer: Answer? by mutableStateOf(null)

    private data class Answer(val agent: String, val folder: String, val check: TrustCheck?)

    /** For the agent and the folder in the fields: an answer about others is none for these. */
    fun box(agent: String, folder: String): NewSessionTrust.Box {
        val said = answer?.takeIf { it.agent == agent && it.folder == folder.trim() }
        return NewSessionTrust.box(agent, folder.trim(), answered = said != null, check = said?.check)
    }

    /** What a start may carry ([NewTerminalRequest.trust][com.agentswitch.kit.api.NewTerminalRequest.trust]). */
    data class Go(val trust: Boolean?)

    /**
     * A tap on Start or Add: null, and nothing starts, when the folder is one [NewSessionTrust.blocks], or when the
     * fields ([agent], [folder]) are no longer those the button was drawn with: what is started and what was asked
     * about it must be one, or an unticked folder is started as a trusted one (review #4563).
     */
    fun go(drawnAgent: String, drawnFolder: String, agent: String, folder: String): Go? {
        if (agent != drawnAgent || folder.trim() != drawnFolder.trim() || folder.isBlank()) return null
        val box = box(agent, folder)
        return if (NewSessionTrust.blocks(box, ticked)) null else Go(NewSessionTrust.request(box, ticked))
    }

    /** [ask], a moment after typing stops; not at all when [still] says that Mac is not the one shown any more. */
    suspend fun askSoon(api: AgentSwitchAPI, agent: String, folder: String, still: () -> Boolean) {
        delay(askAfter)
        if (still()) ask(api, agent, folder)
    }

    suspend fun ask(api: AgentSwitchAPI, agent: String, folder: String) {
        val typed = folder.trim()
        if (typed.isEmpty() || !NewSessionTrust.asks(agent)) return
        val check = try { api.trustCheck(typed, agent) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        answer = Answer(agent, typed, check)
    }

    companion object { const val askAfter = 250L }
}
