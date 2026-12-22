package com.agentswitch.android.rooms

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.RoomSeat
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** A member's turn on its card and Retry (gap 3.2): only on the failure pressed, once, on the Mac the card came up on. */
class SeatTurnTest {
    private class Mac : HTTPTransport {
        var status = "idle"
        var session = "s1"
        var failedAt: Long? = 7
        var lost = false
        var inputLost = false

        /** Holds the answer of the next path that ends so. */
        val gates = HashMap<String, CompletableDeferred<Unit>>()
        val asked = mutableListOf<String>()
        val inputs = mutableListOf<String>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val path = java.net.URI(request.url).path
            asked += path
            if (lost) throw APIError.Transport("lost")
            val body = when {
                path.endsWith("/input") -> { inputs += String(assertNotNull(request.body)); if (inputLost) throw APIError.Transport("lost"); """{"ok":true}""" }
                path.endsWith("/record") -> """{"session":{"harness":"codex","id":"$session","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[{"id":"1","type":"user","ts":1,"text":"go $session"}],"more":false,"cursor":0,"rev":"r"}"""
                path.startsWith("/terminals/") -> """{"terminal":{"id":"t1","harness":"codex","cwd":"/w","name":"x","status":"$status","createdAt":1,"lastOutputAt":2,"agentSessionId":"$session"}}"""
                else -> """{"room":{"id":"r","name":"dev","lastSeq":0,"readSeq":0},"seats":[{"handle":"a","terminal":"t1","state":"idle"${failedAt?.let { ""","failed":{"at":$it,"line":"529"}""" } ?: ""}}],"messages":[]}"""
            }
            gates.entries.firstOrNull { path.endsWith(it.key) }?.value?.await()
            return body.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private class Phone(var mac: Mac, val scope: CoroutineScope) {
        var session = 1
        val rooms = RoomsStore()
        var refreshed = 0
        fun card() = SeatTurn("r", "a", "t1", "mac-a", { mac.api }, { session }, scope, rooms) { refreshed += 1 }
        fun switch(to: Mac) { mac = to; session += 1 }
    }

    private val seat = RoomSeat(handle = "a", terminal = "t1", stateName = "idle", failed = RoomSeat.Failed(at = 7, line = "529"))
    private fun run(body: suspend CoroutineScope.(Mac, Phone) -> Unit) = runBlocking { withTimeout(5_000) { val mac = Mac(); body(mac, Phone(mac, this)) } }
    private suspend fun settle() = repeat(50) { yield() }

    @Test
    fun retrySendsContinueOnce() = run { mac, phone ->
        val card = phone.card()
        assertFalse(card.canRetry(seat), "its terminal not read yet")
        card.look()
        assertTrue(card.canRetry(seat))
        card.retry(seat)
        card.retry(seat)
        settle()
        assertEquals(1, mac.inputs.size)
        assertTrue("\"continue\"" in mac.inputs.single())
        assertEquals("已发送 continue。", card.retrySays(seat))
        assertEquals(1, phone.refreshed)
        // From a card opened again: not on the same failure.
        val again = phone.card().also { it.look() }
        assertFalse(again.canRetry(seat))
        again.retry(seat)
        settle()
        assertEquals(1, mac.inputs.size)
    }

    @Test
    fun nothingGoesWhereTheFailureIsOver() = run { mac, phone ->
        val card = phone.card()
        card.look()
        mac.failedAt = null
        card.retry(seat)
        settle()
        assertEquals("它已经不在这次出错的状态了，没有发送。", card.retrySays(seat))
        mac.failedAt = 7
        mac.status = "working"
        card.retry(seat)
        settle()
        assertEquals(0, mac.inputs.size)
        // Not read: said, and free to be pressed again.
        mac.lost = true
        card.retry(seat)
        settle()
        assertTrue(card.retrySays(seat).orEmpty().startsWith("没重试"))
        assertTrue(card.canRetry(seat))
    }

    @Test
    fun aSendWithNoAnswerIsNotPressedOnAgain() = run { mac, phone ->
        val card = phone.card()
        card.look()
        mac.inputLost = true
        card.retry(seat)
        settle()
        assertEquals("未能确认 continue 是否已发送，请先打开终端查看。", card.retrySays(seat))
        val sent = mac.inputs.size
        phone.card().also { it.look() }.retry(seat)
        settle()
        assertEquals(sent, mac.inputs.size)
    }

    @Test
    fun onAnotherMacNothingIsSentNorKept() = run { mac, phone ->
        for (held in listOf("/rooms/r", "/terminals/t1")) {
            phone.switch(mac)
            val card = phone.card()
            card.look()
            val gate = CompletableDeferred<Unit>()
            mac.gates[held] = gate
            card.retry(seat)
            settle()
            val other = Mac()
            phone.switch(other)
            gate.complete(Unit)
            settle()
            assertEquals(0, mac.inputs.size, held)
            assertEquals(emptyList(), other.asked, held)
            assertFalse(card.canRetry(seat))
            card.look()
            card.retry(seat)
            settle()
            assertEquals(emptyList(), other.asked, held)
            mac.gates.clear()
            // Nothing went: back on the first one it may be pressed.
            phone.switch(mac)
            assertTrue(phone.card().also { it.look() }.canRetry(seat), held)
        }
    }

    @Test
    fun anotherSessionsTurnIsNeverShown() = run { mac, phone ->
        val card = phone.card()
        card.look()
        assertEquals("go s1", card.shown?.items?.single()?.text)
        // A /resume in the terminal: the other's turn goes before this one's is read.
        mac.session = "s2"
        val gate = CompletableDeferred<Unit>()
        mac.gates["/record"] = gate
        val reading = launch { card.look() }
        settle()
        assertNull(card.shown)
        gate.complete(Unit)
        reading.join()
        assertEquals("go s2", card.shown?.items?.single()?.text)
        // A reading that fails leaves what was read, and says so.
        mac.lost = true
        card.look()
        assertNotNull(card.shown)
        assertNotNull(card.stale)
        assertNull(card.problem)
    }

    @Test
    fun theRoomSaysWhichFailuresAreOver() = run { mac, phone ->
        val room = RoomPageModel("r")
        val told = mutableListOf<Long?>()
        room.seatsRead = { seats, _ -> told += seats.single().failed?.at }
        room.refresh(mac.api)
        mac.failedAt = null
        room.refresh(mac.api)
        mac.lost = true
        room.refresh(mac.api)
        assertEquals(listOf(7L, null), told)
    }
}
