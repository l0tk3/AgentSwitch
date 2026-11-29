package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.connection.LinkHealth
import com.agentswitch.kit.storage.ReadCoalescer
import com.agentswitch.kit.storage.ResponseCache
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.runTest

/**
 * docs/app-v0.md §5 慢网络 (user #804): a page's first read kept for the next start, reads asked twice sharing one
 * request, waits that grow on a slow path. The iPhone's SlowNetworkTests.
 */
class SlowNetworkTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)
    private fun folder() = Files.createTempDirectory("responses").toFile()

    @Test
    fun whatIsKept() {
        assertTrue(ResponseCache.keeps(listOf("terminals"), emptyList()))
        assertTrue(ResponseCache.keeps(listOf("sessions"), listOf(URLQueryItem("limit", "100"))))
        assertTrue(ResponseCache.keeps(listOf("rooms"), emptyList()))
        assertTrue(ResponseCache.keeps(listOf("rooms", "a1b2c3d4e5"), emptyList()))
        assertTrue(ResponseCache.keeps(listOf("sessions", "codex", "s1", "record"), listOf(URLQueryItem("limit", "60"))))
        assertFalse(ResponseCache.keeps(listOf("sessions", "codex", "s1", "record"), listOf(URLQueryItem("before", "9"))), "a later page")
        assertFalse(ResponseCache.keeps(listOf("rooms", "attention"), emptyList()))
        assertFalse(ResponseCache.keeps(listOf("sessions", "search"), listOf(URLQueryItem("q", "x"))))
        assertFalse(ResponseCache.keeps(listOf("me"), emptyList()))
    }

    @Test
    fun aFirstReadIsKeptAndReadBack() = runTest {
        val transport = FakeTransport({ req, _ -> """{"terminals":[],"agents":["codex"]}""".toByteArray() to httpResponse(req.url) })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "t")
        api.cache = ResponseCache(folder())
        assertNull(api.cached(listOf("terminals"), TerminalList.serializer()))
        api.terminals()
        val kept = assertNotNull(api.cached(listOf("terminals"), TerminalList.serializer()))
        assertEquals(listOf("codex"), kept.first.agents)
        assertTrue(System.currentTimeMillis() - kept.second < 60_000)
        api.cache?.clear()
        assertNull(api.cached(listOf("terminals"), TerminalList.serializer()))
    }

    @Test
    fun anErrorIsNotKept() = runTest {
        val transport = FakeTransport({ req, _ -> """{"error":"no"}""".toByteArray() to httpResponse(req.url, status = 500) })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "t")
        api.cache = ResponseCache(folder())
        runCatching { api.terminals() }
        assertNull(api.cache?.load(listOf("terminals")))
    }

    @Test
    fun theSameReadAskedTwiceGoesOutOnce() = runTest {
        val transport = FakeTransport({ req, _ -> delay(150); """{"terminals":[],"agents":[]}""".toByteArray() to httpResponse(req.url) })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "t")
        api.coalescer = ReadCoalescer()
        val a = async { api.terminals() }
        val b = async { api.terminals() }
        a.await(); b.await()
        assertEquals(1, transport.paths.count { it == "/terminals" })
        api.terminals()
        assertEquals(2, transport.paths.count { it == "/terminals" }, "one that comes after goes out again")
    }

    @Test
    fun aRequestWaitsAsLongAsThePathNeeds() = runTest {
        val slowPath = object : EndpointProviding {
            override suspend fun endpoint() = lan
            override suspend fun reportFailure(endpoint: APIEndpoint) {}
            override suspend fun timeout(base: Duration): Duration = base * 2
        }
        val transport = FakeTransport({ req, _ -> """{"terminals":[],"agents":[]}""".toByteArray() to httpResponse(req.url) })
        AgentSwitchAPI(endpoints = slowPath, transport = transport, token = "t").terminals()
        assertEquals(30.seconds, transport.requests.first().timeout)
    }
}

class LinkHealthTests {
    @Test
    fun timeoutsGrowWithTheRoundTripAndStopAtAMinute() {
        assertEquals(15.seconds, LinkHealth().timeout(15.seconds), "nothing known: the base")
        assertEquals(15.seconds, LinkHealth(rtt = 0.05).timeout(15.seconds))
        assertEquals(20.seconds, LinkHealth(rtt = 2.5).timeout(15.seconds), "eight round trips")
        assertEquals(60.seconds, LinkHealth(rtt = 20.0).timeout(15.seconds))
        assertEquals(100.seconds, LinkHealth(rtt = 20.0).timeout(100.seconds), "a longer base stays")
    }

    @Test
    fun givenUpAfterThreeInARowOrFortyFiveSeconds() {
        val t = 1_000_000L
        var h = LinkHealth()
        h.failed(t).let { (n, drop) -> h = n; assertFalse(drop) }
        h.failed(t + 1_000).let { (n, drop) -> h = n; assertFalse(drop) }
        assertTrue(h.failed(t + 2_000).second)
        val (once, first) = LinkHealth().failed(t)
        assertFalse(first)
        assertTrue(once.failed(t + 46_000).second, "failing for longer than 45 s")
    }

    @Test
    fun slowWhileFailingOrWhenAnswersTakeLong() {
        var h = LinkHealth()
        assertFalse(h.slow)
        h = h.answered(2.0)
        assertTrue(h.slow)
        repeat(10) { h = h.answered(0.05) }
        assertFalse(h.slow)
        h = h.failed().first
        assertTrue(h.slow)
    }
}
