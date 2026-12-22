package com.agentswitch.android.terminals

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** A restart holds up only the Mac it was asked of (review #4213). */
class TerminalRestartsTest {
    /** A Mac that answers a plan at once or after `plans`, and a restart after `restarts`. */
    private class Mac(val id: String, val plans: CompletableDeferred<Unit> = CompletableDeferred(Unit), val restarts: CompletableDeferred<Unit> = CompletableDeferred(Unit), val status: Int = 200) : HTTPTransport {
        val bodies = mutableListOf<String>()
        val confirmed get() = bodies.count { "confirmed" in it }
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val body = String(assertNotNull(request.body))
            bodies.add(body)
            val confirm = "confirmed" in body
            (if (confirm) restarts else plans).await()
            val answer = when {
                confirm && status != 200 -> """{"error":"failed"}"""
                confirm -> """{"results":[{"id":"$id","name":"Example","ok":true,"terminal":"$id-new"}]}"""
                else -> """{"restarts":[{"id":"$id","name":"Example"}],"waits":[],"skipped":[]}"""
            }
            return answer.toByteArray() to HTTPResponse(if (confirm) status else 200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private class Phone(var mac: Mac, scope: CoroutineScope) {
        var turn = 1
        val store = TerminalsStore()
        val restarts = TerminalRestarts({ mac.api }, { turn }, scope, store, {})
        fun switch(to: Mac) { mac = to; turn += 1; store.reset(); restarts.keepTo(turn) }
    }

    private fun run(body: suspend CoroutineScope.() -> Unit) = runBlocking { withTimeout(5_000) { body() } }
    private suspend fun settle() = repeat(20) { yield() }

    @Test
    fun aSlowPlanFromTheMacBeforeHoldsUpNothingHere() = run {
        val slow = CompletableDeferred<Unit>()
        val a = Mac("a", plans = slow)
        val ours = CompletableDeferred<Unit>()
        val b = Mac("b", plans = ours)
        val phone = Phone(a, this)
        phone.restarts.ask(listOf("a"), "A")
        settle()
        assertFalse(phone.restarts.free)
        phone.switch(b)
        assertTrue(phone.restarts.free)
        phone.restarts.ask(listOf("b"), "B")
        settle()
        assertEquals(1, b.bodies.size)
        // A's answer while B is being asked: B still is.
        slow.complete(Unit)
        settle()
        assertFalse(phone.restarts.free)
        assertNull(phone.restarts.ask)
        ours.complete(Unit)
        settle()
        assertEquals("B", phone.restarts.ask?.head)
        assertTrue(phone.restarts.free)
    }

    @Test
    fun aSlowRestartOnTheMacBeforeHoldsUpNothingHere() = run {
        for (status in listOf(200, 500)) {
            val slow = CompletableDeferred<Unit>()
            val a = Mac("same", restarts = slow, status = status)
            val ours = CompletableDeferred<Unit>()
            val b = Mac("same", restarts = ours)
            val phone = Phone(a, this)
            phone.restarts.ask(listOf("same"), "A")
            settle()
            phone.restarts.restart(assertNotNull(phone.restarts.ask))
            settle()
            assertEquals(1, a.confirmed)
            phone.switch(b)
            phone.restarts.ask(listOf("same"), "B")
            settle()
            phone.restarts.restart(assertNotNull(phone.restarts.ask))
            settle()
            assertEquals(1, b.confirmed)
            slow.complete(Unit)
            settle()
            // Neither B's mark nor its hold goes with A's answer, and nothing of A's is said here.
            assertEquals(setOf("same"), phone.store.restarting)
            assertFalse(phone.restarts.free)
            assertTrue(phone.store.restarted.isEmpty())
            assertNull(phone.restarts.said)
            ours.complete(Unit)
            settle()
            assertTrue(phone.store.restarting.isEmpty() && phone.restarts.free)
            assertEquals(mapOf("same" to "same-new"), phone.store.restarted)
        }
    }
}
