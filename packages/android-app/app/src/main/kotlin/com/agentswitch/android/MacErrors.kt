package com.agentswitch.android

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import kotlinx.coroutines.CancellationException

/**
 * What goes wrong in a call to a Mac, for every page alike ([AppModel.handle]). A page says which Mac it asked: what an
 * earlier one still answers after a switch is not said of the one that is connected now — its 401 above all, which
 * would show the present Mac as no longer paired (review #4385).
 */
internal class MacErrors(
    private val current: () -> AgentSwitchAPI?,
    private val unauthorized: (String?) -> Unit,
    private val say: (String) -> Unit,
) {
    /** [asked] is still the Mac connected: only then is what it answered shown, kept, or asked about again. */
    fun isCurrent(asked: AgentSwitchAPI?): Boolean = asked === current()

    fun handle(error: Throwable, asked: AgentSwitchAPI?) {
        if (error is CancellationException || !isCurrent(asked)) return
        if (error is APIError) {
            if (error == APIError.Unauthorized) return unauthorized(error.message)
            if (error.isNetworkFailure) return
        }
        say(error.message ?: error.javaClass.simpleName)
    }
}
