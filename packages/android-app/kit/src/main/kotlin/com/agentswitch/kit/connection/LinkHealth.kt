package com.agentswitch.kit.connection

import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/**
 * How the address in use is faring (docs/app-v0.md §5, 慢网络; user #801, #804): how long the Mac takes to answer,
 * smoothed, and the failures since the last answer. A Tailscale path relayed through DERP answers in one or two
 * seconds where a LAN answers in milliseconds; one late answer is not a lost Mac.
 * - Timeouts grow with the time answers take ([timeout]): eight round trips' worth, never under the base, at most 60 s.
 * - An address is given up only after [strikesToDrop] failures in a row, or failures for [dropAfter]; before that
 *   the same address is tried again, and the line says Slow, not Offline.
 * - Slow: a failure since the last answer, or answers taking over [slowAbove].
 * Swift's `LinkHealth` (a value type); here a data class copied on change.
 */
data class LinkHealth(
    /** Seconds; null before any answer. */
    val rtt: Double? = null,
    val strikes: Int = 0,
    /** Milliseconds since 1970. */
    val firstStrike: Long? = null,
) {
    companion object {
        const val strikesToDrop = 3
        val dropAfter: Duration = 45.seconds
        const val slowAbove = 1.2
        val longest: Duration = 60.seconds
    }

    /** An answer that took [seconds]. */
    fun answered(seconds: Double): LinkHealth {
        val s = maxOf(0.0, seconds)
        return LinkHealth(rtt = rtt?.let { 0.7 * it + 0.3 * s } ?: s)
    }

    /** A request that got no answer; `drop`: the address is to be given up. */
    fun failed(now: Long = System.currentTimeMillis()): Pair<LinkHealth, Boolean> {
        val since = firstStrike ?: now
        val next = copy(strikes = strikes + 1, firstStrike = since)
        return next to (next.strikes >= strikesToDrop || now - since >= dropAfter.inWholeMilliseconds)
    }

    val slow: Boolean get() = strikes > 0 || (rtt ?: 0.0) > slowAbove

    /** The time to wait for an answer to a request whose own limit is [base]. */
    fun timeout(base: Duration): Duration {
        val rtt = rtt ?: return base
        val eight = (rtt * 8).seconds
        return minOf(maxOf(base, eight), maxOf(base, longest))
    }
}
