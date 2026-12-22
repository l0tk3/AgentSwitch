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

    suspend fun ask(api: AgentSwitchAPI, agent: String, folder: String) {
        val typed = folder.trim()
        if (typed.isEmpty() || !NewSessionTrust.asks(agent)) return
        val check = try { api.trustCheck(typed, agent) } catch (e: CancellationException) { throw e } catch (_: Exception) { null }
        answer = Answer(agent, typed, check)
    }
}
