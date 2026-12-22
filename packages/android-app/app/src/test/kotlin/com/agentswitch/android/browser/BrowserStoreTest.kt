package com.agentswitch.android.browser

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

class BrowserStoreTest {
    /** A Mac with the shared browser and one of a profile's, answering once [gate] is open. */
    private class Mac(val key: String) : HTTPTransport {
        val gate = CompletableDeferred<Unit>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 1, kind = EndpointKind.Lan)), transport = this, token = "made-up")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            gate.await()
            return """{"browsers":[{"name":"shared"},{"key":"$key","name":"$key"}]}""".toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    /** The browsers of the Mac before, answered late, are not this one's, nor take away the one shown (review #4455). */
    @Test
    fun theBrowsersOfTheMacBeforeAreDropped() = runBlocking {
        val store = BrowserStore(this)
        val a = Mac("a")
        val b = Mac("b")
        val late = launch(start = CoroutineStart.UNDISPATCHED) { store.refreshBrowsers(a.api) }
        store.reset()
        b.gate.complete(Unit)
        store.refreshBrowsers(b.api)
        store.show("b")
        a.gate.complete(Unit)
        late.join()
        assertEquals("b", store.browsers.last().key)
        assertEquals("b", store.key)
    }
}
