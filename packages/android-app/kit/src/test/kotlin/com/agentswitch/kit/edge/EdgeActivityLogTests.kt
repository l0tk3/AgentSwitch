package com.agentswitch.kit.edge

import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Deterministic unit tests for [EdgeActivityLogController] (Plan C recent 30 in-memory calls log, `#8394`):
 * - Ring-buffer cap of 30 entries (newest-first, evicting oldest)
 * - In-place `Started -> Finished` upgrade with exact duration & safe status/tag
 * - Explicit `preProbeDeny` untracked finish records `durationMs = null` (never fabricates 0ms or sibling duration)
 * - Stale/cross-node/post-reset/post-clear finishes and duplicate/out-of-order events are ignored cleanly
 * - Strict 7-item capability allowlist (dirty query params/tokens fall back strictly to `"edge"`)
 * - Monotonic ordered dispatch (`dispatchLock -> lock`) prevents concurrent IO callbacks from overwriting `reset()`/`clear()`
 */
class EdgeActivityLogTests {

    @Test
    fun ringBufferCapsAt30NewestFirstAndUpgradesInPlace() {
        val emissions = CopyOnWriteArrayList<List<EdgeActivityLogEntry>>()
        val log = EdgeActivityLogController(onStateChanged = { emissions.add(it) })

        for (i in 1..35) {
            val id = "job-$i"
            val cap = if (i % 2 == 0) EdgeCapabilities.MOBILE_NET_PATH else EdgeCapabilities.MOBILE_NET_DNS
            val t0 = i * 1_000L
            log.onStarted(id, cap, "Mac mini", atMs = t0)
            assertEquals(EdgeActivityLogStatus.RUNNING, log.currentEntries.first().status)
            assertNull(log.currentEntries.first().durationMs)

            log.onFinished(id, cap, EdgeActivityOutcome.SUCCEEDED, atMs = t0 + 42L)
            val head = log.currentEntries.first()
            assertEquals(EdgeActivityLogStatus.SUCCEEDED, head.status)
            assertEquals(42L, head.durationMs)
            assertNull(head.blockTag)
        }

        val items = log.currentEntries
        assertEquals(EdgeActivityLogController.MAX_ENTRIES, items.size)
        // Newest-first: id 35 down to id 6 (oldest 1..5 evicted)
        assertEquals(35L, items.first().id)
        assertEquals(6L, items.last().id)
        assertTrue(items.zipWithNext().all { (a, b) -> a.id > b.id })
        assertTrue(emissions.isNotEmpty())
        assertEquals(items, emissions.last())
    }

    @Test
    fun clearSuppressesInFlightResurrectionAndResetBlocksCrossNodeLeak() {
        val log = EdgeActivityLogController()

        // 1) Active job cleared by user -> late finish (even BLOCKED) must NOT resurrect a cleared row!
        log.onStarted("j-run", EdgeCapabilities.MOBILE_NET_HTTP, "Mac A", atMs = 1_000L)
        assertEquals(1, log.currentEntries.size)
        log.clear()
        assertTrue(log.currentEntries.isEmpty())
        repeat(2) {
            log.onFinished("j-run", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, "Mac A", atMs = 1_200L)
        }
        assertTrue(log.currentEntries.isEmpty(), "cleared in-flight job must never resurrect on late/repeated finish")

        // Brand-new job after clear logs normally
        log.onStarted("j-after-clear", EdgeCapabilities.MOBILE_NET_TCP_BATCH, "Mac A", atMs = 2_000L)
        assertEquals(1, log.currentEntries.size)
        assertEquals("tcp_batch", log.currentEntries.single().capabilityShort)

        // 2) Mac switch / reset -> stale finish from prior Mac A (allowUntracked=false) MUST NOT pollute Mac B's log!
        log.reset()
        assertTrue(log.currentEntries.isEmpty())
        log.onStarted("j-mac-b", EdgeCapabilities.MOBILE_NET_DNS, "Mac B", atMs = 3_000L)
        log.onFinished("j-after-clear", EdgeCapabilities.MOBILE_NET_TCP_BATCH, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_DENIED.wire, "Mac B", atMs = 3_100L)
        log.onFinished("j-mac-b", EdgeCapabilities.MOBILE_NET_DNS, EdgeActivityOutcome.SUCCEEDED, null, "Mac B", atMs = 3_250L)
        assertEquals(1, log.currentEntries.size)
        val entry = log.currentEntries.single()
        assertEquals("Mac B", entry.nodeName)
        assertEquals("net.dns", entry.capabilityShort)
        assertEquals(EdgeActivityLogStatus.SUCCEEDED, entry.status)
        assertEquals(250L, entry.durationMs)
    }

    @Test
    fun preProbeDenyDeduplicationOutOfOrderStartedAndAllowlistDesensitization() {
        val log = EdgeActivityLogController()

        // 1) Confirmed same-generation pre-probe deny (`allowUntracked = true`) records terminal entry with durationMs = null (never fabricates 0ms)
        log.onEvent(
            EdgeActivityEvent.Finished(
                jobId = "pre-ssrf",
                capabilityId = EdgeCapabilities.MOBILE_NET_DIAG,
                outcome = EdgeActivityOutcome.BLOCKED,
                errorCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
                atMs = 10_000L,
                preProbeDeny = true,
            ),
            nodeName = "Mac Studio",
        )
        assertEquals(1, log.currentEntries.size)
        val pre = log.currentEntries.single()
        assertEquals("net.diag", pre.capabilityShort)
        assertEquals(EdgeActivityLogStatus.BLOCKED, pre.status)
        assertEquals("SSRF", pre.blockTag)
        assertNull(pre.durationMs, "pre-probe deny without Started must not fabricate duration")

        // Duplicate pre-probe finish & late out-of-order Started for same jobId are ignored
        log.onEvent(
            EdgeActivityEvent.Finished(
                jobId = "pre-ssrf",
                capabilityId = EdgeCapabilities.MOBILE_NET_DIAG,
                outcome = EdgeActivityOutcome.BLOCKED,
                errorCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
                atMs = 10_050L,
                preProbeDeny = true,
            ),
            nodeName = "Mac Studio",
        )
        log.onStarted("pre-ssrf", EdgeCapabilities.MOBILE_NET_DIAG, "Mac Studio", atMs = 10_060L)
        assertEquals(1, log.currentEntries.size)
        assertEquals(EdgeActivityLogStatus.BLOCKED, log.currentEntries.single().status)

        // 2) Duplicate Started for already-running job is idempotent (no duplicate row)
        log.onStarted("j-dup", EdgeCapabilities.MOBILE_NET_HTTP, "Mac Studio", atMs = 11_000L)
        log.onStarted("j-dup", EdgeCapabilities.MOBILE_NET_HTTP, "Mac Studio", atMs = 11_010L)
        assertEquals(2, log.currentEntries.size)

        // 3) Strict 7-item allowlist: dirty query params / secrets fall back to "edge", never echoed
        log.onStarted("j-dirty", "mobile.net.path?key=MARK8394&token=SECRET", "🚀".repeat(25), atMs = 12_000L)
        log.onFinished("j-dirty", "mobile.net.path?key=MARK8394&token=SECRET", EdgeActivityOutcome.FAILED, "https://192.168.1.9/?secret=1", atMs = 12_300L)
        val dirty = log.currentEntries.first()
        assertEquals("edge", dirty.capabilityShort)
        assertEquals(EdgeActivityLogStatus.FAILED, dirty.status)
        assertEquals("失败", dirty.blockTag)
        assertEquals(300L, dirty.durationMs)
        assertFalse("MARK8394" in dirty.toString())
        assertFalse("SECRET" in dirty.toString())
        assertFalse("192.168.1.9" in dirty.toString())
        val rt = String(dirty.nodeName.toByteArray(Charsets.UTF_8), Charsets.UTF_8)
        assertEquals(dirty.nodeName, rt)
        assertFalse('\uFFFD' in rt)
    }

    @Test
    fun concurrentResetNeverGetsOverwrittenByStaleDispatch() {
        val enteredFirstDispatch = CountDownLatch(1)
        val allowFirstDispatchToFinish = CountDownLatch(1)
        val delivered = CopyOnWriteArrayList<List<EdgeActivityLogEntry>>()
        val firstCall = AtomicBoolean(true)

        val log = EdgeActivityLogController(
            onStateChanged = { next ->
                if (firstCall.compareAndSet(true, false)) {
                    enteredFirstDispatch.countDown()
                    allowFirstDispatchToFinish.await(5, TimeUnit.SECONDS)
                }
                delivered.add(next)
            },
        )
        try {
            val ioThread = Thread {
                log.onStarted("io-1", EdgeCapabilities.MOBILE_NET_PATH, "Mac A", atMs = 1_000L)
            }
            ioThread.start()
            assertTrue(enteredFirstDispatch.await(5, TimeUnit.SECONDS))

            val resetThread = Thread { log.reset() }
            resetThread.start()
            val deadline = System.nanoTime() + 2_000_000_000L
            while (log.currentEntries.isNotEmpty() && System.nanoTime() < deadline) {
                Thread.sleep(1)
            }
            assertTrue(log.currentEntries.isEmpty())
            allowFirstDispatchToFinish.countDown()
            ioThread.join(5_000)
            resetThread.join(5_000)

            assertTrue(log.currentEntries.isEmpty())
            assertTrue(delivered.isNotEmpty())
            assertTrue(delivered.last().isEmpty(), "final delivered UI list must be empty, never overwritten by stale Mac A")
        } finally {
            allowFirstDispatchToFinish.countDown()
        }
    }

    @Test
    fun inFlightTrackingDecoupledFrom30EntryWindowPreservesSlowJobOrSuppressesAfterClear() {
        val log = EdgeActivityLogController()

        // 1) Slow job pushed past the 30-item window WITHOUT Clear still finalizes at top with original startedAtMs & command (#8477 ②)
        log.onStarted("slow-1", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 1_000L, commandSummary = "GET https://1.1.1.1/cdn-cgi/trace")
        for (i in 1..30) {
            val id = "fast-$i"
            log.onStarted(id, EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 2_000L + i * 10L, commandSummary = "PATH")
            log.onFinished(id, EdgeCapabilities.MOBILE_NET_PATH, EdgeActivityOutcome.SUCCEEDED, atMs = 2_005L + i * 10L)
        }
        assertEquals(30, log.currentEntries.size)
        assertTrue(log.currentEntries.none { it.commandSummary == "GET https://1.1.1.1/cdn-cgi/trace" })

        log.onFinished("slow-1", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.SUCCEEDED, atMs = 5_000L)
        assertEquals(30, log.currentEntries.size)
        val slowDone = log.currentEntries.first()
        assertEquals("GET https://1.1.1.1/cdn-cgi/trace", slowDone.commandSummary)
        assertEquals(1_000L, slowDone.startedAtMs)
        assertEquals(4_000L, slowDone.durationMs)
        assertEquals(EdgeActivityLogStatus.SUCCEEDED, slowDone.status)

        // 2) Slow job pushed past the 30-item window WITH Clear MUST NOT resurrect on late finish (#8477 ②)
        log.reset()
        log.onStarted("slow-2", EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 10_000L, commandSummary = "GET https://1.1.1.1/slow")
        for (i in 1..30) {
            val id = "fast2-$i"
            log.onStarted(id, EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 11_000L + i * 10L, commandSummary = "PATH")
            log.onFinished(id, EdgeCapabilities.MOBILE_NET_PATH, EdgeActivityOutcome.SUCCEEDED, atMs = 11_005L + i * 10L)
        }
        log.clear()
        assertTrue(log.currentEntries.isEmpty())
        log.onFinished("slow-2", EdgeCapabilities.MOBILE_NET_HTTP, EdgeActivityOutcome.BLOCKED, EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, atMs = 15_000L)
        assertTrue(log.currentEntries.isEmpty(), "evicted in-flight job after clear() must never resurrect")
    }
}
