package com.agentswitch.android.platform

import androidx.lifecycle.Lifecycle
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Returns once the page was seen for [ms] on end: hidden meanwhile (the lock, the app behind), the time starts again when
 * it is seen again (review #3030, #4248).
 */
suspend fun seenFor(lifecycle: Lifecycle, ms: Long) {
    val states = lifecycle.currentStateFlow
    while (true) {
        states.first { it.isAtLeast(Lifecycle.State.STARTED) }
        if (withTimeoutOrNull(ms) { states.first { !it.isAtLeast(Lifecycle.State.STARTED) } } == null) return
    }
}
