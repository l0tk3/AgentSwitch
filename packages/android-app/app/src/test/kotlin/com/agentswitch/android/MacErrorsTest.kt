package com.agentswitch.android

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.clash
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** A call's failure is said of the Mac that was asked, and of no other. */
class MacErrorsTest {
    /** A Mac that answers every call with [status], when [gate] opens. */
    private class Mac(private val status: Int) : HTTPTransport {
        val gate = CompletableDeferred<Unit>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            gate.await()
            return """{"error":"said $status"}""".toByteArray() to HTTPResponse(status, emptyMap())
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private var current: AgentSwitchAPI? = null
    private val said = mutableListOf<String>()
    private val errors = MacErrors({ current }, { said += "unauthorized" }, { said += it })

    /** A page's call, as they are made: the Mac is taken when it is asked. */
    private suspend fun ask() {
        val api = current ?: return
        try { api.clash() } catch (e: Exception) { errors.handle(e, api) }
    }

    private fun lateAnswer(status: Int, switch: Boolean): List<String> = runBlocking {
        withTimeout(5_000) {
            val a = Mac(status)
            current = a.api
            val call = launch { ask() }
            repeat(20) { yield() }
            if (switch) current = Mac(200).api
            a.gate.complete(Unit)
            call.join()
            said.toList()
        }
    }

    @Test
    fun anEarlierMacsLate401IsNotSaidOfThePresentOne() = assertEquals(emptyList(), lateAnswer(401, switch = true))

    @Test
    fun anEarlierMacsOtherFailureIsNotSaidEither() = assertEquals(emptyList(), lateAnswer(500, switch = true))

    @Test
    fun aMacChosenAgainIsNotTheOneAskedBefore() {
        val a = Mac(200)
        current = a.api
        assertTrue(errors.isCurrent(a.api))
        // B, then A once more: a connection of its own.
        current = Mac(200).api
        assertFalse(errors.isCurrent(a.api))
        current = Mac(200).api
        assertFalse(errors.isCurrent(a.api))
    }

    @Test
    fun thePresentMacs401IsSaid() = assertEquals(listOf("unauthorized"), lateAnswer(401, switch = false))
}
