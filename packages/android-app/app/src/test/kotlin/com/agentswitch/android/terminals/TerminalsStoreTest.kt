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
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/** The profiles offered in New Terminal are the Mac's shown (review #4473). */
class TerminalsStoreTest {
    /** Two Codex profiles, `<name>1` offered; answers once [gate] is open. */
    private class Mac(val name: String) : HTTPTransport {
        val asked = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 1, kind = EndpointKind.Lan)), transport = this, token = "made-up")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            asked += java.net.URI(request.url).path
            gate.await()
            return """{"sessions":[],"agents":{"codex":{"current":"${name}1","profiles":[{"id":"${name}1","name":"One"},{"id":"${name}2","name":"Two"}]}}}""".toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    @Test
    fun anotherMacHasNoneOfThem() = runBlocking {
        val store = TerminalsStore()
        val a = Mac("a").apply { gate.complete(Unit) }
        store.refreshSessions(a.api)
        assertEquals("a1", store.profiles["codex"]?.offered?.id)
        store.reset()
        assertTrue(store.profiles.isEmpty())
    }

    @Test
    fun sessionsAnsweredAfterTheSwitchAskForNoProfiles() = runBlocking {
        val store = TerminalsStore()
        val a = Mac("a")
        val b = Mac("b").apply { gate.complete(Unit) }
        val late = launch(start = CoroutineStart.UNDISPATCHED) { store.refreshSessions(a.api) }
        store.reset()
        store.refreshSessions(b.api)
        a.gate.complete(Unit)
        late.join()
        assertEquals(1, a.asked.size)
        assertEquals("b1", store.profiles["codex"]?.offered?.id)
    }

    /** The whole read, its list answered after the switch: nothing more is asked of the Mac before. */
    @Test
    fun aListAnsweredAfterTheSwitchAsksForNothingMore() = runBlocking {
        val store = TerminalsStore()
        val a = Mac("a")
        val late = launch(start = CoroutineStart.UNDISPATCHED) { store.refresh(a.api, sessions = true) }
        assertEquals(listOf("/terminals"), a.asked)
        store.reset()
        a.gate.complete(Unit)
        late.join()
        assertTrue(a.asked.none { it == "/sessions" || it == "/profiles" || it.contains("git") }, a.asked.toString())
        assertTrue(store.profiles.isEmpty())
    }
}
