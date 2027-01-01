package com.agentswitch.kit.edge

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicLong
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield

/**
 * Deterministic unit tests for [EdgeActivityPillController] (`#8338`, `#8342`):
 * - 1.2s minimum running visibility floor for instantaneous calls (`path`/`dns`)
 * - 2.0s green DONE hold & 3.5s red BLOCKED hold before auto-dismiss
 * - Burst coalescing (`×n`) for concurrent and rapid back-to-back calls
 * - Stale timer isolation across `dismiss()` / `reset()` and new bursts
 * - Strict desensitization (zero URLs, query params, IPs, credentials, tokens, or broken emoji surrogates)
 */
class EdgeActivityPillTests {

    private class FakeTimerHarness {
        val requestedDelays = CopyOnWriteArrayList<Long>()
        private val pending = ArrayList<CompletableDeferred<Unit>>()

        suspend fun awaitDelay(ms: Long) {
            requestedDelays.add(ms)
            val gate = CompletableDeferred<Unit>()
            synchronized(pending) { pending.add(gate) }
            gate.await()
        }

        suspend fun waitForDelayCount(expected: Int) {
            repeat(200) {
                if (requestedDelays.size >= expected) return
                yield()
                kotlinx.coroutines.delay(5L)
            }
            assertEquals(expected, requestedDelays.size)
        }

        suspend fun releaseNext() {
            val gate = synchronized(pending) {
                if (pending.isEmpty()) null else pending.removeAt(0)
            }
            assertNotNull(gate, "expected a pending timer delay to release")
            gate.complete(Unit)
            repeat(5) { yield() }
        }
    }

    @Test
    fun instantaneousCallHonors1200msFloorThen2000msGreenHoldThenClears(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val clock = AtomicLong(10_000L)
        val timers = FakeTimerHarness()
        val emissions = CopyOnWriteArrayList<EdgeActivityPillState?>()
        try {
            val ctrl = EdgeActivityPillController(
                scope = scope,
                nowMs = clock::get,
                delayFn = timers::awaitDelay,
                onStateChanged = { emissions.add(it) },
            )

            // Instant 14ms mobile.net.path call
            ctrl.onStarted("j1", EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 10_000L)
            val running = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.RUNNING, running.phase)
            assertEquals("Mac mini", running.nodeName)
            assertEquals("net.path", running.capabilityShort)
            assertEquals(1, running.batchCount)

            clock.set(10_014L)
            ctrl.onFinished("j1", EdgeCapabilities.MOBILE_NET_PATH, EdgeActivityOutcome.SUCCEEDED, atMs = 10_014L)

            // Still RUNNING during remaining 1186ms floor!
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            timers.waitForDelayCount(1)
            assertEquals(1_186L, timers.requestedDelays[0])

            // Floor expires -> transitions to green DONE (14ms) and schedules 2000ms hold
            timers.releaseNext()
            val done = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.DONE, done.phase)
            assertEquals(14L, done.durationMs)
            assertNull(done.blockTag)
            timers.waitForDelayCount(2)
            assertEquals(EdgeActivityPillController.DONE_HOLD_MS, timers.requestedDelays[1])

            // 2.0s hold expires -> clears to null
            timers.releaseNext()
            assertNull(ctrl.state)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun longRunningCallSkipsExtraFloorAndBlockedCallHolds3500ms(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val clock = AtomicLong(20_000L)
        val timers = FakeTimerHarness()
        try {
            val ctrl = EdgeActivityPillController(
                scope = scope,
                nowMs = clock::get,
                delayFn = timers::awaitDelay,
            )

            // 1) Long call (1800ms >= 1200ms) transitions immediately to DONE with 0 floor delay
            ctrl.onStarted("j-long", EdgeCapabilities.MOBILE_NET_TCP_BATCH, "Mac Studio", atMs = 20_000L)
            clock.set(21_800L)
            ctrl.onFinished("j-long", EdgeCapabilities.MOBILE_NET_TCP_BATCH, EdgeActivityOutcome.SUCCEEDED, atMs = 21_800L)
            assertEquals(EdgePillPhase.DONE, ctrl.state?.phase)
            assertEquals(1_800L, ctrl.state?.durationMs)
            assertEquals("tcp_batch", ctrl.state?.capabilityShort)
            timers.waitForDelayCount(1)
            assertEquals(EdgeActivityPillController.DONE_HOLD_MS, timers.requestedDelays[0])
            timers.releaseNext()
            assertNull(ctrl.state)

            // 2) SSRF-blocked call honors floor then holds red BLOCKED for 3500ms with safe "SSRF" tag
            ctrl.onStarted("j-ssrf", EdgeCapabilities.MOBILE_NET_HTTP, "Mac Studio", atMs = 30_000L)
            clock.set(30_200L)
            ctrl.onFinished(
                jobId = "j-ssrf",
                capabilityId = EdgeCapabilities.MOBILE_NET_HTTP,
                outcome = EdgeActivityOutcome.BLOCKED,
                errorCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
                atMs = 30_200L,
            )
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            timers.waitForDelayCount(2)
            assertEquals(1_000L, timers.requestedDelays[1])
            timers.releaseNext()

            val blocked = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.BLOCKED, blocked.phase)
            assertEquals("net.http", blocked.capabilityShort)
            assertEquals("SSRF", blocked.blockTag)
            timers.waitForDelayCount(3)
            assertEquals(EdgeActivityPillController.BLOCKED_HOLD_MS, timers.requestedDelays[2])
            timers.releaseNext()
            assertNull(ctrl.state)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun concurrentAndBackToBackCallsCoalesceBatchCountAndIgnoreStaleTimers(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val clock = AtomicLong(40_000L)
        val timers = FakeTimerHarness()
        try {
            val ctrl = EdgeActivityPillController(
                scope = scope,
                nowMs = clock::get,
                delayFn = timers::awaitDelay,
            )

            // Start 2 concurrent calls -> batchCount = 2
            ctrl.onStarted("b1", EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 40_000L)
            ctrl.onStarted("b2", EdgeCapabilities.MOBILE_NET_TCP_BATCH, "Mac mini", atMs = 40_050L)
            assertEquals(2, ctrl.state?.batchCount)
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)

            // First finishes while second still active -> stays RUNNING, batchCount still 2, 0 timers started
            ctrl.onFinished("b1", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.SUCCEEDED, atMs = 40_100L)
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            assertEquals(2, ctrl.state?.batchCount)
            assertEquals(0, timers.requestedDelays.size)

            // Second finishes after 1500ms -> transitions to DONE with batchCount = 2
            ctrl.onFinished("b2", EdgeCapabilities.MOBILE_NET_TCP_BATCH, EdgeActivityOutcome.SUCCEEDED, atMs = 41_500L)
            assertEquals(EdgePillPhase.DONE, ctrl.state?.phase)
            assertEquals(2, ctrl.state?.batchCount)
            timers.waitForDelayCount(1)

            // 3rd call arrives DURING DONE hold -> cancels fade timer and coalesces to batchCount = 3!
            ctrl.onStarted("b3", EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 42_000L)
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            assertEquals(3, ctrl.state?.batchCount)

            // Releasing the old cancelled hold timer MUST NOT clear the active 3rd call!
            timers.releaseNext()
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            assertEquals(3, ctrl.state?.batchCount)

            // Explicit dismiss() clears immediately and suppresses resurrection even on repeated BLOCKED finishes (#8360, #8374 ①)!
            ctrl.dismiss()
            assertNull(ctrl.state)
            repeat(2) {
                ctrl.onFinished("b3", EdgeCapabilities.MOBILE_NET_PATH, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, atMs = 43_000L)
            }
            assertNull(ctrl.state, "dismissed running job must NOT resurrect the pill on repeated finish (even if BLOCKED)")

            // Late BLOCKED from a prior node after reset() MUST NOT pollute the new node's burst (#8374 ①)
            ctrl.onStarted("old-a", EdgeCapabilities.MOBILE_NET_HTTP, "Mac A", atMs = 44_000L)
            ctrl.reset()
            ctrl.onStarted("new-b", EdgeCapabilities.MOBILE_NET_DNS, "Mac B", atMs = 44_100L)
            ctrl.onFinished("old-a", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_DENIED.wire, "Mac B", atMs = 44_150L)
            ctrl.onFinished("new-b", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.SUCCEEDED, null, "Mac B", atMs = 46_000L)
            val cleanB = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.DONE, cleanB.phase, "stale Mac A BLOCKED must not poison Mac B burst")
            assertEquals("net.dns", cleanB.capabilityShort)
            assertEquals(1, cleanB.batchCount)
            ctrl.reset()

            // Explicit same-generation pre-probe deny (`allowUntracked = true`) surfaces cleanly without Started and deduplicates (#8374 ②)
            ctrl.onFinished(
                jobId = "pre-ssrf",
                capabilityId = EdgeCapabilities.MOBILE_NET_DIAG,
                outcome = EdgeActivityOutcome.BLOCKED,
                errorCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
                nodeName = "Mac mini",
                atMs = 47_000L,
                allowUntracked = true,
            )
            val preBlocked = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.BLOCKED, preBlocked.phase)
            assertEquals("net.diag", preBlocked.capabilityShort)
            assertEquals("SSRF", preBlocked.blockTag)
            assertEquals(1, preBlocked.batchCount)
            // Duplicate pre-probe finish for same jobId is ignored
            ctrl.onFinished(
                jobId = "pre-ssrf",
                capabilityId = EdgeCapabilities.MOBILE_NET_DIAG,
                outcome = EdgeActivityOutcome.BLOCKED,
                errorCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
                nodeName = "Mac mini",
                atMs = 47_050L,
                allowUntracked = true,
            )
            assertEquals(1, ctrl.state?.batchCount)
            ctrl.reset()

            // Brand-new call after dismiss starts cleanly at batchCount = 1, and concurrent severity precedence
            // (#8360, #8364) preserves the worst-outcome job's own capability label & duration instead of blaming a later sibling!
            ctrl.onStarted("b4", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 50_000L)
            assertEquals(1, ctrl.state?.batchCount)
            // Duplicate Started for already-active jobId is ignored idempotently (does not double-count batchCount).
            ctrl.onStarted("b4", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 50_005L)
            assertEquals(1, ctrl.state?.batchCount)
            ctrl.onStarted("b5", EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 50_100L)
            ctrl.onFinished("b4", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, atMs = 50_120L)
            // While b5 is still running, RUNNING pill shows the active job ("net.dns"), not already-finished b4.
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            assertEquals("net.dns", ctrl.state?.capabilityShort)
            // When b5 later succeeds (1500ms), terminal red pill MUST attribute SSRF & 120ms to "net.http", NOT "net.dns"!
            ctrl.onFinished("b5", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.SUCCEEDED, atMs = 51_600L)
            val bad = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.BLOCKED, bad.phase)
            assertEquals("net.http", bad.capabilityShort, "worst BLOCKED outcome must keep its own capability (net.http), not later succeeded net.dns")
            assertEquals(120L, bad.durationMs, "worst BLOCKED outcome must keep its own duration (120ms)")
            assertEquals("SSRF", bad.blockTag, "BLOCKED(SSRF) must take precedence over later SUCCEEDED in the same burst")
            assertEquals(2, bad.batchCount)
            ctrl.reset()
            assertNull(ctrl.state)

            // Reverse order: B=dns succeeds first, A=http blocked second -> attributes SSRF & A's duration to net.http
            ctrl.onStarted("r1", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 55_000L)
            ctrl.onStarted("r2", EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 55_050L)
            ctrl.onFinished("r2", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.SUCCEEDED, atMs = 55_150L)
            assertEquals("net.http", ctrl.state?.capabilityShort)
            ctrl.onFinished("r1", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, atMs = 56_500L)
            val revBad = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.BLOCKED, revBad.phase)
            assertEquals("net.http", revBad.capabilityShort)
            assertEquals(1_500L, revBad.durationMs)
            assertEquals("SSRF", revBad.blockTag)
            assertEquals(2, revBad.batchCount)
            ctrl.reset()

            // Same concurrent check when A=http fails/blocks first and B=dns is later CANCELED (#8364 ①)
            ctrl.onStarted("c1", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 60_000L)
            ctrl.onStarted("c2", EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 60_050L)
            ctrl.onFinished("c1", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.FAILED, EdgeErrorCode.EDGE_INTERNAL_ERROR.wire, atMs = 60_200L)
            assertEquals("net.dns", ctrl.state?.capabilityShort)
            ctrl.onFinished("c2", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.CANCELED, atMs = 61_500L)
            val failedAfterCancel = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.BLOCKED, failedAfterCancel.phase)
            assertEquals("net.http", failedAfterCancel.capabilityShort)
            assertEquals(200L, failedAfterCancel.durationMs)
            assertEquals("失败", failedAfterCancel.blockTag)
            assertEquals(2, failedAfterCancel.batchCount)
            ctrl.reset()

            // Purely canceled single job clears cleanly without flashing green DONE
            ctrl.onStarted("c3", EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 70_000L)
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            ctrl.onFinished("c3", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.CANCELED, atMs = 70_300L)
            assertNull(ctrl.state, "purely canceled burst should clear rather than showing DONE")

            // Out-of-order late Started after Finished MUST NOT resurrect or wedge in RUNNING (#8367)
            ctrl.onFinished("late-1", EdgeCapabilities.MOBILE_NET_PATH, EdgeActivityOutcome.SUCCEEDED, atMs = 75_000L)
            ctrl.onStarted("late-1", EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 75_010L)
            assertNull(ctrl.state, "late Started after Finished must be ignored")

            // New call arriving during red BLOCKED hold starts a fresh burst (never bleeds prior SSRF onto new path call, #8367)
            ctrl.onStarted("blk-1", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 80_000L)
            ctrl.onFinished("blk-1", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, atMs = 81_500L)
            assertEquals(EdgePillPhase.BLOCKED, ctrl.state?.phase)
            assertEquals("net.http", ctrl.state?.capabilityShort)
            assertEquals("SSRF", ctrl.state?.blockTag)
            // During red hold, a new path call arrives and succeeds -> clean DONE · net.path with batchCount = 1, null blockTag
            ctrl.onStarted("ok-2", EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 82_000L)
            assertEquals(EdgePillPhase.RUNNING, ctrl.state?.phase)
            assertEquals(1, ctrl.state?.batchCount)
            ctrl.onFinished("ok-2", EdgeCapabilities.MOBILE_NET_PATH, EdgeActivityOutcome.SUCCEEDED, atMs = 83_500L)
            val cleanDone = assertNotNull(ctrl.state)
            assertEquals(EdgePillPhase.DONE, cleanDone.phase)
            assertEquals("net.path", cleanDone.capabilityShort)
            assertEquals(1, cleanDone.batchCount)
            assertNull(cleanDone.blockTag)
            ctrl.reset()
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun desensitizationNeverLeaksUrlsIpsTokensOrSplitsEmojiSurrogates() {
        // Strict 7-item allowlist: known capabilities map to fixed compact labels; ANY unknown/dirty string falls back to "edge" (#8364 ②)
        assertEquals("tcp_batch", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_TCP_BATCH))
        assertEquals("net.path", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_PATH))
        assertEquals("net.diag", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_DIAG))
        assertEquals("net.http", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_HTTP))
        assertEquals("net.tcp", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_TCP))
        assertEquals("net.dns", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_DNS))
        assertEquals("net.udp", EdgeActivityPillController.shortCapabilityLabel(EdgeCapabilities.MOBILE_NET_UDP))
        assertEquals("edge", EdgeActivityPillController.shortCapabilityLabel("mobile.net.path?key=MARK8360"))
        assertEquals("edge", EdgeActivityPillController.shortCapabilityLabel("mobile.custom_SECRET_CANARY_999"))
        assertEquals("edge", EdgeActivityPillController.shortCapabilityLabel("mobile.custom?token=SECRET_CANARY_999&url=https://192.168.1.5/admin"))
        assertEquals("edge", EdgeActivityPillController.shortCapabilityLabel(""))

        // Block tags map strictly to fixed Chinese/acronym safe words (never raw exception text)
        assertEquals("SSRF", EdgeActivityPillController.safeBlockTag(EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire))
        assertEquals("权限", EdgeActivityPillController.safeBlockTag(EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_PERMISSION_DENIED.wire))
        assertEquals("VPN", EdgeActivityPillController.safeBlockTag(EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire))
        assertEquals("策略", EdgeActivityPillController.safeBlockTag(EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_DENIED.wire))
        assertEquals("失败", EdgeActivityPillController.safeBlockTag(EdgeActivityOutcome.FAILED, "https://secret.internal/?k=123"))

        // Emoji node names truncate on code-point boundary with lossless UTF-8 round-trip
        val emojiNode = "🚀".repeat(25)
        val safeNode = EdgeActivityPillController.sanitizeNodeName(emojiNode)
        val rt = String(safeNode.toByteArray(Charsets.UTF_8), Charsets.UTF_8)
        assertEquals(safeNode, rt)
        assertFalse('\uFFFD' in rt)
        assertEquals("Mac", EdgeActivityPillController.sanitizeNodeName(" \n\t "))

        // Duration formatting
        assertEquals("14ms", EdgeActivityPillController.formatDuration(14L))
        assertEquals("999ms", EdgeActivityPillController.formatDuration(999L))
        assertEquals("1.2s", EdgeActivityPillController.formatDuration(1_200L))
    }

    @Test
    fun concurrentResetNeverGetsOverwrittenByStaleOnStateChangedCallback(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val enteredFirstDispatch = java.util.concurrent.CountDownLatch(1)
        val allowFirstDispatchToFinish = java.util.concurrent.CountDownLatch(1)
        val delivered = CopyOnWriteArrayList<EdgeActivityPillState?>()
        val firstCall = java.util.concurrent.atomic.AtomicBoolean(true)
        try {
            val ctrl = EdgeActivityPillController(
                scope = scope,
                onStateChanged = { next ->
                    if (firstCall.compareAndSet(true, false)) {
                        enteredFirstDispatch.countDown()
                        allowFirstDispatchToFinish.await(5, java.util.concurrent.TimeUnit.SECONDS)
                    }
                    delivered.add(next)
                },
            )
            val ioThread = Thread {
                ctrl.onStarted("io-1", EdgeCapabilities.MOBILE_NET_PATH, "Mac A", atMs = 1_000L)
            }
            ioThread.start()
            assertTrue(enteredFirstDispatch.await(5, java.util.concurrent.TimeUnit.SECONDS))

            // While IO thread is mid-dispatch for Mac A, UI thread resets (e.g. Mac switched / locked / revoked).
            val resetThread = Thread { ctrl.reset() }
            resetThread.start()
            // Wait until reset() has mutated state to null under lock before releasing IO thread's callback.
            val deadline = System.nanoTime() + 2_000_000_000L
            while (ctrl.state != null && System.nanoTime() < deadline) {
                Thread.sleep(1)
            }
            assertNull(ctrl.state, "reset() must clear controller state immediately")
            allowFirstDispatchToFinish.countDown()
            ioThread.join(5_000)
            resetThread.join(5_000)

            assertNull(ctrl.state)
            assertTrue(delivered.isNotEmpty())
            assertNull(delivered.last(), "final delivered UI state must be null, never overwritten by stale Mac A (#8372)")
        } finally {
            allowFirstDispatchToFinish.countDown()
            scope.cancel()
        }
    }
}
