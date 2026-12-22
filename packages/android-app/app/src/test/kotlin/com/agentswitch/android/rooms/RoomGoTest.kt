package com.agentswitch.android.rooms

import com.agentswitch.android.rooms.RoomPageModel.Went
import com.agentswitch.android.rooms.RoomTopicModel.Brought
import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** A `#n` followed (lead #4183, gap 3.3): to where the message is, or saying why not; only the last one asked for. */
class RoomGoTest {
    /**
     * A room of 600 messages, the page having the last 100; topic 10's replies are 501…560 but 550, and the Mac gives
     * 20 of a topic at once ([atOnce]). 300, 507 and 556 are deleted.
     */
    private class Mac : HTTPTransport {
        val gates = HashMap<Int, CompletableDeferred<Unit>>()
        var lost = false
        var atOnce = 20
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        private fun reply(n: Int) = n in 501..560 && n != 550
        private fun message(n: Int) = """{"seq":$n,"from":"web","text":"m$n","at":$n${if (reply(n)) ""","topic":10""" else ""}${if (n in setOf(300, 507, 556)) ""","deleted":{"at":1,"by":"you"}""" else ""}}"""
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val uri = java.net.URI(request.url)
            val query = uri.query.orEmpty().split("&").associate { it.substringBefore("=") to it.substringAfter("=") }
            if (lost) throw APIError.Transport("lost")
            val main = (1..600).filter { !reply(it) }
            val seqs = when {
                "topic" in query -> {
                    val at = query.getValue("topic").toInt()
                    gates[at]?.await()
                    if (lost) throw APIError.Transport("lost")
                    val replies = (501..560).filter(::reply)
                    if (at == 10) listOf(10) + replies.takeLast(atOnce) else if (reply(at)) replies.filter { it in at - 10..at + 10 } else listOf(at)
                }
                "before" in query -> {
                    val before = query.getValue("before").toInt()
                    if (query["main"] == null) gates[before - 1]?.await()
                    (if (query["main"] == "1") main else (1..600).toList()).filter { it < before }.takeLast(query.getValue("limit").toInt())
                }
                else -> null
            }
            val body = if (seqs != null) """{"messages":[${seqs.joinToString(",", transform = ::message)}]}"""
            else """{"room":{"id":"r","name":"dev","lastSeq":600,"readSeq":600},"messages":[${main.takeLast(100).joinToString(",", transform = ::message)}]}"""
            return body.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private fun scene(body: suspend CoroutineScope.(Mac, RoomPageModel) -> Unit) = runBlocking {
        withTimeout(5_000) { val mac = Mac(); val room = RoomPageModel("r"); room.refresh(mac.api); body(mac, room) }
    }

    @Test
    fun toWhereItIsOrWhyNot() = scene { mac, room ->
        assertEquals<Went>(Went.Here, room.go(mac.api, 550))
        assertEquals(550, room.jumpTo)
        assertNull(room.message(5))
        assertEquals<Went>(Went.Here, room.go(mac.api, 5))
        assertEquals(5, room.jumpTo)
        assertEquals(5, room.message(5)?.seq)
        assertEquals<Went>(Went.Topic(10), room.go(mac.api, 501))
        assertEquals<Went>(Went.Said("#300 已删除"), room.go(mac.api, 300))
        assertEquals<Went>(Went.Said("没有 #700 这条消息"), room.go(mac.api, 700))
        mac.lost = true
        assertEquals<Went>(Went.Said("没能读到 #502，稍后再试"), room.go(mac.api, 502))
        assertEquals(5, room.jumpTo)
    }

    @Test
    fun onlyTheLastAskedForGoesOn() = scene { mac, room ->
        val slow = CompletableDeferred<Unit>().also { mac.gates[501] = it }
        val first = async { room.go(mac.api, 501) }
        repeat(5) { yield() }
        assertEquals<Went>(Went.Here, room.go(mac.api, 590))
        slow.complete(Unit)
        assertEquals<Went>(Went.Late, first.await())
        assertEquals(590, room.jumpTo)
    }

    @Test
    fun aLongTopicIsReadAroundTheOneAskedFor() = scene { mac, room ->
        val topic = RoomTopicModel(room, 10)
        topic.load(mac.api)
        assertEquals(560, topic.messages?.last()?.seq)
        assertEquals(Brought.Here, topic.bring(mac.api, 505))
        assertEquals(505, topic.focus)
        // Under the message it hangs from, which that part does not hold.
        assertEquals(listOf(10, 501), topic.messages?.take(2)?.map { it.seq })
        topic.load(mac.api, force = true)
        assertEquals(515, topic.messages?.last()?.seq)
        assertEquals(Brought.Elsewhere, topic.bring(mac.api, 20))
        assertEquals(515, topic.messages?.last()?.seq)
        mac.lost = true
        assertEquals(Brought.Failed, topic.bring(mac.api, 530))
    }

    @Test
    fun aTopicOpenedAtAMessage() = scene { mac, room ->
        val topic = RoomTopicModel(room, 10, at = 505)
        topic.load(mac.api)
        assertEquals(505, topic.focus)
        assertEquals(515, topic.messages?.last()?.seq)
        // One that is not in it: its latest, and said so.
        val other = RoomTopicModel(room, 10, at = 20)
        other.load(mac.api)
        assertEquals("话题里找不到 #20", other.told)
        assertNull(other.focus)
        assertEquals(560, other.messages?.last()?.seq)
        // Read for one asked before another: let go.
        val slow = CompletableDeferred<Unit>().also { mac.gates[505] = it }
        val first = async { other.bring(mac.api, 505) }
        repeat(5) { yield() }
        assertEquals(Brought.Here, other.bring(mac.api, 555))
        slow.complete(Unit)
        assertEquals(Brought.Late, first.await())
        assertEquals(555, other.focus)
    }

    /** A read of the topic that was on its way when another message was asked for (review #4247). */
    @Test
    fun aReadFromBeforeNeitherTakesAwayNorFailsTheOneAskedFor() = scene { mac, room ->
        val topic = RoomTopicModel(room, 10)
        topic.load(mac.api)
        val target = topic.messages!![1].seq
        // The Mac's next answer no longer holds the oldest of them.
        mac.atOnce = 5
        var slow = CompletableDeferred<Unit>().also { mac.gates[10] = it }
        var poll = async { topic.load(mac.api, force = true) }
        repeat(5) { yield() }
        assertEquals(Brought.Here, topic.bring(mac.api, target))
        slow.complete(Unit)
        poll.await()
        assertEquals(target, topic.messages!![1].seq)
        // Nor does the read after it: what the page had above stays, once each.
        topic.load(mac.api)
        assertEquals(target, topic.messages!![1].seq)
        assertEquals(topic.messages!!.map { it.seq }.distinct().sorted(), topic.messages!!.map { it.seq })
        assertEquals(560, topic.messages!!.last().seq)
        // One that fails after the page went to another part says nothing over it.
        slow = CompletableDeferred<Unit>().also { mac.gates[10] = it }
        poll = async { topic.load(mac.api, force = true) }
        repeat(5) { yield() }
        assertEquals(Brought.Here, topic.bring(mac.api, 505))
        mac.lost = true
        slow.complete(Unit)
        poll.await()
        assertEquals(505, topic.focus)
        assertNull(topic.error)
    }

    /** One deleted is said so: nothing is brought into sight, the page stays where it is (review #4247). */
    @Test
    fun oneDeletedInATopicIsSaidSo() = scene { mac, room ->
        val topic = RoomTopicModel(room, 10)
        topic.load(mac.api)
        val before = topic.messages
        assertEquals(Brought.Deleted, topic.bring(mac.api, 556))
        assertEquals(Brought.Deleted, topic.bring(mac.api, 507))
        assertNull(topic.focus)
        assertEquals(before, topic.messages)
        // Opened at it: its latest.
        val opened = RoomTopicModel(room, 10, at = 507)
        opened.load(mac.api)
        assertNull(opened.focus)
        assertEquals("#507 已删除", opened.told)
        assertEquals(560, opened.messages?.last()?.seq)
    }
}
