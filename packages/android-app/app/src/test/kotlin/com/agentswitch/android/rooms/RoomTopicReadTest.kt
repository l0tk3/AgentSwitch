package com.agentswitch.android.rooms

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import java.util.Collections
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import com.agentswitch.kit.storage.ReadCoalescer
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

/**
 * A reply sent to topic 5 and the room, its answer slow, which the room's read finds first (review #2984, #3037, #3039):
 * a read of the topic already on its way does not hold it, and does not take it off the topic's page — on the first
 * read too. A read sent after it says what it is, gone included.
 */
class RoomTopicReadTest {
    /** A Mac with topic 5; the reply's words are never answered here (its answer slow), its number is kept. */
    private class Mac : HTTPTransport {
        val asked: MutableList<String> = Collections.synchronizedList(mutableListOf())
        @Volatile var cid: String? = null
        /** The next read of the topic waits for this; [topicOut] once it has reached the Mac. */
        @Volatile var topicGate: CompletableDeferred<Unit>? = null
        val topicOut = CompletableDeferred<Unit>()
        /** How many of the next reads of the topic are lost on the way (asked, never answered). */
        @Volatile var topicLost = 0
        /** The reply deleted on the Mac. */
        @Volatile var deleted = false
        private val never = CompletableDeferred<Unit>()

        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val path = java.net.URI(request.url).path
            asked += request.method + " " + path
            val json = mapOf("Content-Type" to "application/json")
            if (request.method == "POST" && path == "/rooms/r/messages") {
                cid = request.headers["Idempotency-Key"]
                never.await()
            }
            if (request.method == "POST") return """{"readSeq":0}""".toByteArray() to HTTPResponse(200, json)
            val root = """{"seq":5,"from":"web","text":"root","at":1}"""
            if (path == "/rooms/r/messages") {
                if (topicLost > 0) { topicLost -= 1; throw APIError.Transport("lost") }
                val gate = topicGate
                topicGate = null
                // The topic as it was when the read was asked; its answer may come much later.
                val reply = reply()
                if (gate != null) { topicOut.complete(Unit); gate.await() }
                return """{"messages":[${listOfNotNull(root, reply).joinToString(",")}]}""".toByteArray() to HTTPResponse(200, json)
            }
            val body = """{"room":{"id":"r","name":"dev","lastSeq":18,"readSeq":18},"messages":[${listOfNotNull(root, reply()).joinToString(",")}]}"""
            return body.toByteArray() to HTTPResponse(200, json)
        }

        /** The reply, once it is on the Mac (its words asked for) and not deleted. */
        private fun reply(): String? = cid?.takeIf { !deleted }?.let { """{"seq":18,"from":"you","text":"hi","at":2,"topic":5,"alsoRoom":true,"cid":"$it"}""" }

        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("no streams")
    }

    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun scene(body: suspend CoroutineScope.(Mac, AgentSwitchAPI, RoomsStore, RoomPageModel, RoomTopicModel) -> Unit) = runBlocking {
        val mac = Mac()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        // As the app's: the same read asked twice shares one (AppModel), but for those sent alone.
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = mac, token = "tok").also { it.coalescer = ReadCoalescer() }
        try {
            withTimeout(5_000) {
                val store = RoomsStore(scope) { api }
                val room = RoomPageModel("r", outbox = store.outbox)
                val topic = RoomTopicModel(room, 5)
                // Both pages open: each told of what the Mac takes from here (RoomPage, RoomTopicPage).
                store.listen("r") { room.took(it) }
                store.listen("r") { topic.took(it) }
                body(mac, api, store, room, topic)
            }
        } finally {
            scope.cancel()
        }
    }

    private fun seqs(topic: RoomTopicModel) = topic.messages?.map { it.seq }

    @Test
    fun aTopicReadOnItsWayBeforeTheRoomsReadFoundTheReplyKeepsIt() = scene { mac, api, store, room, topic ->
        topic.load(api)
        assertEquals(listOf(5), seqs(topic))
        // Read again (its last reply changed, say); this read is out before the reply goes.
        val gate = CompletableDeferred<Unit>().also { mac.topicGate = it }
        val reading = launch { topic.load(api, force = true) }
        mac.topicOut.await()
        topic.alsoRoom = true
        topic.draft = "hi"
        topic.send(store, api)
        assertTrue(mac.cid != null, "its words went; no answer yet")
        // The room's read has it: off the line, on both pages.
        room.refresh(api)
        assertTrue(store.outbox.items.value.isEmpty())
        assertEquals(listOf(5, 18), room.allMessages.map { it.seq })
        assertEquals(listOf(5, 18), seqs(topic))
        // The topic's read, sent before, comes back without it: it stays.
        gate.complete(Unit)
        reading.join()
        assertEquals(listOf(5, 18), seqs(topic), "review #3037")
        // A read sent after it is the truth: deleted on the Mac, it goes.
        mac.deleted = true
        topic.load(api, force = true)
        assertEquals(listOf(5), seqs(topic))
    }

    @Test
    fun onTheFirstReadToo() = scene { mac, api, store, room, topic ->
        // The page just opened: its first read out, Send already there (review #3039).
        val gate = CompletableDeferred<Unit>().also { mac.topicGate = it }
        val reading = launch { topic.load(api) }
        mac.topicOut.await()
        assertEquals(null, topic.messages, "not read yet")
        topic.alsoRoom = true
        topic.draft = "hi"
        topic.send(store, api)
        room.refresh(api)
        assertTrue(store.outbox.items.value.isEmpty())
        gate.complete(Unit)
        reading.join()
        assertEquals(listOf(5, 18), seqs(topic), "review #3039")
    }

    /**
     * Review #3051: the same topic open twice (a page each). A's read is out before B's reply goes; the room's read finds
     * the reply; B reads then. B's read is its own, not a share of A's from before: the reply stays on B's page.
     */
    @Test
    fun theSameTopicOpenTwiceDoesNotShareARead() = scene { mac, api, store, room, a ->
        val b = RoomTopicModel(room, 5)
        store.listen("r") { b.took(it) }
        a.load(api)
        b.load(api)
        val gate = CompletableDeferred<Unit>().also { mac.topicGate = it }
        val aReading = launch { a.load(api, force = true) }
        mac.topicOut.await()
        b.alsoRoom = true
        b.draft = "hi"
        b.send(store, api)
        room.refresh(api)
        assertTrue(store.outbox.items.value.isEmpty())
        val asked = mac.asked.count { it == "GET /rooms/r/messages" }
        val bReading = launch(start = CoroutineStart.UNDISPATCHED) { b.load(api, force = true) }
        gate.complete(Unit)
        aReading.join()
        bReading.join()
        assertEquals(listOf(5, 18), seqs(b), "review #3051")
        assertEquals(asked + 1, mac.asked.count { it == "GET /rooms/r/messages" }, "B's read went to the Mac itself")
        assertEquals(listOf(5, 18), seqs(a))
    }

    /**
     * Review #3059: as above, each page's read lost on the way and asked once more. The asking again is alone too: B's,
     * after the reply was found, is not a share of A's asking again from before.
     */
    @Test
    fun aReadAskedAgainIsAloneToo() = scene { mac, api, store, room, a ->
        val b = RoomTopicModel(room, 5)
        store.listen("r") { b.took(it) }
        a.load(api)
        b.load(api)
        // A's read is lost; its asking again is out before the reply goes.
        mac.topicLost = 1
        val gate = CompletableDeferred<Unit>().also { mac.topicGate = it }
        val aReading = launch { a.load(api, force = true) }
        mac.topicOut.await()
        b.alsoRoom = true
        b.draft = "hi"
        b.send(store, api)
        room.refresh(api)
        assertTrue(store.outbox.items.value.isEmpty())
        // B's read is lost too, and asked again while A's is still out.
        mac.topicLost = 1
        val asked = mac.asked.count { it == "GET /rooms/r/messages" }
        val bReading = launch(start = CoroutineStart.UNDISPATCHED) { b.load(api, force = true) }
        gate.complete(Unit)
        aReading.join()
        bReading.join()
        assertEquals(listOf(5, 18), seqs(b), "review #3059")
        assertEquals(asked + 2, mac.asked.count { it == "GET /rooms/r/messages" }, "both of B's askings went to the Mac")
        assertEquals(listOf(5, 18), seqs(a))
    }

    /** Another Mac shown while the room's page is still there: nothing is read into it from that one, or marked read on it (lead #4416). */
    @Test
    fun anotherMacIsNotReadIntoAnOpenRoom() = scene { _, _, _, _, _ ->
        var session = 1
        val other = Mac()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.6", port = 4713, kind = EndpointKind.Lan)), transport = other, token = "tok")
        val room = RoomPageModel("r", opened = 1, session = { session })
        val topic = RoomTopicModel(room, 5)
        session = 2
        room.refresh(api)
        room.loadFiles(api)
        topic.load(api, force = true)
        assertEquals(emptyList(), other.asked.toList())
        // On its own Mac it reads as before.
        session = 1
        room.refresh(api)
        topic.load(api)
        assertTrue("GET /rooms/r" in other.asked && "GET /rooms/r/messages" in other.asked, "${other.asked}")
    }
}
