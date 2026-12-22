package com.agentswitch.android.settings

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.ClashView
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.setClashNode
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** The Clash page shows what the last change left, however the answers and the page's own readings cross. */
class ClashModelTest {
    /** A Mac whose every answer waits to be given: its Clash version tells which was shown. */
    private class Mac : HTTPTransport {
        val asked = mutableListOf<CompletableDeferred<String>>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val gate = CompletableDeferred<String>().also { asked.add(it) }
            return ClashDemo.view().copy(version = gate.await()).let { KitJson.encodeToString(ClashView.serializer(), it) }.toByteArray() to
                HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private fun run(block: suspend CoroutineScope.(Mac, ClashModel) -> Unit) = runBlocking {
        withTimeout(5000) {
            val mac = Mac()
            val clash = ClashModel(this, mac.api, { throw it })
            val first = launch { clash.load() }
            until { mac.asked.size == 1 }
            mac.asked[0].complete("start")
            first.join()
            block(mac, clash)
        }
    }

    private suspend fun until(what: () -> Boolean) { while (!what()) yield() }

    @Test
    fun aReadingBegunBeforeAChangeIsNotShownOverIt() = run { mac, clash ->
        val reading = launch { clash.load() }
        until { mac.asked.size == 2 }
        clash.run { it.setClashNode("a", off = true) }
        until { mac.asked.size == 3 }
        mac.asked[2].complete("changed")
        until { clash.view?.version == "changed" }
        mac.asked[1].complete("before")
        reading.join()
        assertEquals("changed", clash.view?.version)
        assertFalse(clash.busy)
        // The next reading is shown.
        val next = launch { clash.load() }
        until { mac.asked.size == 4 }
        mac.asked[3].complete("later")
        next.join()
        assertEquals("later", clash.view?.version)
    }

    @Test
    fun twoChangesAnsweredTheOtherWayRoundShowTheLater() = run { mac, clash ->
        clash.run { it.setClashNode("a", off = true) }
        until { mac.asked.size == 2 }
        clash.run { it.setClashNode("b", off = true) }
        until { mac.asked.size == 3 }
        mac.asked[2].complete("both")
        until { clash.view?.version == "both" }
        mac.asked[1].complete("only a")
        until { !clash.busy }
        assertEquals("both", clash.view?.version)
    }
}
