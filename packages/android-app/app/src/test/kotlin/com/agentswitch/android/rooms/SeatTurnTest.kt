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
        var refusal: Pair<Int, String>? = null

        /** What the session's routes answer in place of its record. */
        var recordRefusal: Pair<Int, String>? = null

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
                path.endsWith("/input") -> error("never typed blindly")
                path.endsWith("/retry") -> { inputs += String(assertNotNull(request.body)); if (inputLost) throw APIError.Transport("lost"); """{"ok":true}""" }
                path.endsWith("/record") -> {
                    if (request.headers["If-None-Match"] == "\"e1\"") return ByteArray(0) to HTTPResponse(304, mapOf("ETag" to "\"e1\""))
                    """{"session":{"harness":"codex","id":"$session","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[{"id":"1","type":"user","ts":1,"text":"go $session"}],"more":false,"cursor":0,"rev":"r"}"""
                }
                path.startsWith("/terminals/") || path.endsWith("/terminal") -> """{"terminal":{"id":"t1","harness":"codex","cwd":"/w","name":"x","status":"$status","createdAt":1,"lastOutputAt":2,"agentSessionId":"$session"}}"""
                else -> """{"room":{"id":"r","name":"dev","lastSeq":0,"readSeq":0},"seats":[{"handle":"a","terminal":"t1","state":"idle"${failedAt?.let { ""","failed":{"at":$it,"line":"529","session":"s1"}""" } ?: ""}}],"messages":[]}"""
            }
            gates.entries.firstOrNull { path.endsWith(it.key) }?.value?.await()
            recordRefusal?.takeIf { path.startsWith("/sessions/") || path.endsWith("/record") }?.let { (status, words) -> return words.toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json")) }
            refusal?.takeIf { path.endsWith("/retry") }?.let { (status, words) -> return words.toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json")) }
            val headers = if (path.endsWith("/record")) mapOf("Content-Type" to "application/json", "ETag" to "\"e1\"") else mapOf("Content-Type" to "application/json")
            return body.toByteArray() to HTTPResponse(200, headers)
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private class Phone(var mac: Mac, val scope: CoroutineScope) {
        var session = 1
        val rooms = RoomsStore()
        var refreshed = 0
        /** As the room was opened: a card opened later from its page is still of that Mac. */
        var opened = 1
        fun card(isRemote: Boolean = false) = SeatTurn("r", "a", "t1", "mac-a", { mac.api }, { session }, scope, rooms, opened, { refreshed += 1 }, isRemote = isRemote)
        fun switch(to: Mac) { mac = to; session += 1 }
        fun reopen() { opened = session }
    }

    private val seat = RoomSeat(handle = "a", terminal = "t1", stateName = "idle", failed = RoomSeat.Failed(at = 7, line = "529", session = RoomSeat.Failed.Session("s1")))
    private fun run(body: suspend CoroutineScope.(Mac, Phone) -> Unit) = runBlocking { withTimeout(5_000) { val mac = Mac(); body(mac, Phone(mac, this)) } }
    private suspend fun settle() = repeat(50) { yield() }

    /** A member just seated, nothing said to it yet: its session has no record, which is no fault (lead #4440). */
    @Test
    fun aSessionWithNothingSaidYetHasDoneNothing() = run { mac, phone ->
        val card = phone.card()
        mac.recordRefusal = 404 to """{"error":"no such session"}"""
        card.look()
        assertEquals(null, card.problem)
        assertEquals(emptyList(), card.shown?.items)
        // Something said: its turn. The record gone after that is said, over what was read.
        mac.recordRefusal = null
        card.look()
        assertEquals(1, card.shown?.items?.size)
        mac.recordRefusal = 404 to """{"error":"no such session"}"""
        card.look()
        assertEquals(1, card.shown?.items?.size)
        assertTrue(card.stale != null)
        // Any other refusal is one.
        val other = phone.card()
        mac.recordRefusal = 500 to """{"error":"broken"}"""
        other.look()
        assertEquals("broken", other.problem)
    }

    @Test
    fun retryIsAskedOnceWhileItIsOnItsWay() = run { mac, phone ->
        val card = phone.card()
        val gate = CompletableDeferred<Unit>()
        mac.gates["/retry"] = gate
        card.retry(seat)
        card.retry(seat)
        settle()
        assertFalse(card.canRetry(seat))
        phone.card().retry(seat) // a card opened again
        settle()
        assertEquals(listOf("""{"session":"s1","failedAt":7}"""), mac.inputs)
        gate.complete(Unit)
        settle()
        assertEquals("已重试。", card.retrySays(seat))
        assertEquals(1, phone.refreshed)
        assertTrue(card.canRetry(seat), "the service takes the same failure once; pressed again, it decides")
    }

    @Test
    fun whatTheServiceRefusesIsSaid() = run { mac, phone ->
        val card = phone.card()
        mac.refusal = 409 to """{"error":"输入框里有字","code":"blocked"}"""
        card.retry(seat)
        settle()
        assertEquals("没有重试：输入框里有字", card.retrySays(seat))
        assertTrue(card.canRetry(seat))
        // A service of before the route: nothing is typed in its place, and one that names no session is not even asked.
        mac.refusal = 404 to """{"error":"not found"}"""
        card.retry(seat)
        settle()
        assertEquals(com.agentswitch.kit.api.RoomTurn.tooOld, card.retrySays(seat))
        val sent = mac.inputs.size
        val old = seat.copy(failed = RoomSeat.Failed(at = 7, line = "529"))
        card.retry(old)
        settle()
        assertEquals(com.agentswitch.kit.api.RoomTurn.tooOld, card.retrySays(old))
        assertEquals(sent, mac.inputs.size)
    }

    @Test
    fun aSendWithNoAnswerSaysItMayHaveGone() = run { mac, phone ->
        val card = phone.card()
        mac.inputLost = true
        card.retry(seat)
        settle()
        assertEquals("可能已经重试，请先打开终端查看。", card.retrySays(seat))
        assertEquals("可能已经重试，请先打开终端查看。", phone.card().retrySays(seat), "on a card opened again too")
        assertEquals(1, mac.inputs.size, "not sent again by itself")
        mac.inputLost = false
        mac.refusal = 504 to """{"error":"x","code":"unknown"}"""
        card.retry(seat)
        settle()
        assertEquals("可能已经重试，请先打开终端查看。", card.retrySays(seat))
    }

    @Test
    fun onAnotherMacNothingIsAskedNorSent() = run { mac, phone ->
        val card = phone.card()
        card.look()
        val gate = CompletableDeferred<Unit>()
        mac.gates["/retry"] = gate
        card.retry(seat)
        settle()
        val other = Mac()
        phone.switch(other)
        gate.complete(Unit)
        settle()
        // The card there, and one opened since from the old room's page (review #4310).
        for (c in listOf(card, phone.card())) {
            assertFalse(c.canRetry(seat))
            c.look()
            c.retry(seat)
            settle()
        }
        assertEquals(emptyList(), other.asked)
        assertEquals(0, phone.refreshed)
        // The room opened on the Mac there now: it is that one's.
        phone.reopen()
        assertTrue(phone.card().canRetry(seat))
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

    // review #4374, #4375
    @Test
    fun refusalForSevenArrivingAfterEightIsNotAboutEight() = run { mac, phone ->
        val card = phone.card()
        val gate = CompletableDeferred<Unit>()
        mac.gates["/retry"] = gate
        mac.refusal = 409 to """{"error":"这次失败已经过去了","code":"changed"}"""
        card.retry(seat)
        settle()
        assertEquals(1, mac.inputs.size)
        val next = seat.copy(failed = seat.failed!!.copy(at = 8))
        card.failureChanged() // LaunchedEffect(turn, seat.failed?.at)
        assertNull(card.retrySays(next))
        gate.complete(Unit)
        settle()
        assertNull(card.retrySays(next), "failure 8 has never been retried")
    }

    @Test
    fun lateSevenDoesNotHideTheReasonForEight() = run { mac, phone ->
        val card = phone.card()
        val gate = CompletableDeferred<Unit>()
        mac.gates["/retry"] = gate
        card.retry(seat)
        settle()
        assertEquals(1, mac.inputs.size)
        val next = seat.copy(failed = seat.failed!!.copy(at = 8))
        card.failureChanged()
        mac.gates.clear()
        mac.refusal = 409 to """{"error":"输入框里有字","code":"blocked"}"""
        card.retry(next)
        settle()
        assertEquals("没有重试：输入框里有字", card.retrySays(next))
        mac.refusal = 409 to """{"error":"这次失败已经过去了","code":"changed"}"""
        gate.complete(Unit)
        settle()
        assertEquals("没有重试：输入框里有字", card.retrySays(next))
    }

    @Test
    fun leavingAndComingBackKeepsOldCardSilent() = run { a, phone ->
        val old = phone.card()
        val b = Mac()
        phone.switch(b)
        phone.switch(a)
        old.look()
        old.retry(seat)
        phone.card().retry(seat)
        settle()
        assertTrue(a.asked.isEmpty() && b.asked.isEmpty())
        phone.reopen()
        phone.card().retry(seat.copy(failed = seat.failed!!.copy(session = RoomSeat.Failed.Session(null))))
        settle()
        assertEquals(listOf("""{"session":null,"failedAt":7}"""), a.inputs)
    }

    @Test
    fun timeoutAndGoneDoNotWriteToInput() = run { a, phone ->
        val card = phone.card()
        a.refusal = 504 to """{"error":"timeout","code":"unknown"}"""
        card.retry(seat)
        settle()
        assertTrue(card.retrySays(seat)!!.contains("可能已经重试"))
        a.refusal = 404 to """{"error":"not found","code":"gone"}"""
        card.retry(seat)
        settle()
        assertTrue(card.retrySays(seat)!!.contains("终端已经不在"))
        assertEquals(listOf("/terminals/t1/retry","/terminals/t1/retry"), a.asked)
    }

    @Test
    fun remoteSeatUsesRoomScopedProxyRoutesAndRespectsElsewhere() = run { mac, phone ->
        val remoteSeat = seat.copy(from = "Mac Studio", nodeId = "node-studio")
        val card = phone.card(isRemote = true)
        card.look()
        assertEquals("go s1", card.shown?.items?.single()?.text)
        // Second look hits ETag 304 and keeps shown intact.
        card.look()
        assertEquals("go s1", card.shown?.items?.single()?.text)
        // Remote retry uses room-scoped /rooms/r/seats/a/retry.
        card.retry(remoteSeat)
        settle()
        assertEquals("已重试。", card.retrySays(remoteSeat))
        assertEquals(
            listOf(
                "/rooms/r/seats/a/terminal",
                "/rooms/r/seats/a/record",
                "/rooms/r/seats/a/terminal",
                "/rooms/r/seats/a/record",
                "/rooms/r/seats/a/retry",
            ),
            mac.asked,
        )
        // Elsewhere suppresses failure & retry on the seat.
        val elsewhereSeat = remoteSeat.copy(elsewhere = true)
        assertNull(card.failure(elsewhereSeat))
        assertFalse(card.canRetry(elsewhereSeat))
    }
}
