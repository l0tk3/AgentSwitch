package com.agentswitch.android.rooms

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
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/** The Topics page's unsent replies, each Mac's its own (review #4455): room r, topic 5 on both. */
class TopicReplyDraftsTest {
    private class Mac : HTTPTransport {
        val sent = mutableListOf<String>()
        val gate = CompletableDeferred<Unit>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 1, kind = EndpointKind.Lan)), transport = this, token = "made-up")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            sent += request.method + " " + java.net.URI(request.url).path
            gate.await()
            return """{"message":{"seq":9,"from":"web","text":"said","at":1}}""".toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private val a = TopicReplyDrafts.Key("a", "r", 5)
    private val b = TopicReplyDrafts.Key("b", "r", 5)

    @Test
    fun whatIsWrittenForOneMacWaitsForIt() {
        val rooms = RoomsStore()
        rooms.replyDrafts[a] = "for a"
        rooms.reset()
        assertEquals("", rooms.replyDrafts[b])
        rooms.replyDrafts[b] = "for b"
        rooms.reset()
        assertEquals("for a", rooms.replyDrafts[a])
        rooms.replyDrafts.forget("a")
        assertEquals("", rooms.replyDrafts[a])
        assertEquals("for b", rooms.replyDrafts[b])
    }

    @Test
    fun aSendAfterTheSwitchSendsNothing() = runBlocking {
        val drafts = TopicReplyDrafts()
        val mac = Mac()
        drafts[a] = "for a"
        assertFalse(drafts.send(a, mac.api, current = "b"))
        assertTrue(mac.sent.isEmpty())
        assertEquals("for a", drafts[a])
    }

    @Test
    fun anAnswerThatComesLateTakesOnlyWhatWasSent() = runBlocking {
        val drafts = TopicReplyDrafts()
        val mac = Mac()
        drafts[a] = "for a"
        val sending = launch(start = CoroutineStart.UNDISPATCHED) { assertTrue(drafts.send(a, mac.api, current = "a")) }
        assertEquals(listOf("POST /rooms/r/messages"), mac.sent)
        drafts[b] = "for b"
        mac.gate.complete(Unit)
        sending.join()
        assertEquals("", drafts[a])
        assertEquals("for b", drafts[b])
    }

    @Test
    fun whatWasWrittenSinceStays() = runBlocking {
        val drafts = TopicReplyDrafts()
        val mac = Mac()
        drafts[a] = "first"
        val sending = launch(start = CoroutineStart.UNDISPATCHED) { drafts.send(a, mac.api, current = "a") }
        drafts[a] = "second"
        mac.gate.complete(Unit)
        sending.join()
        assertEquals("second", drafts[a])
    }
}
