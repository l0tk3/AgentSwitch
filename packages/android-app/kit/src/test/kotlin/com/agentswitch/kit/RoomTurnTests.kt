package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.retryFailedTurn
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.api.RetryLedger
import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.RoomTurn
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.TerminalStatus
import com.agentswitch.kit.api.TurnRead
import com.agentswitch.kit.api.lastRemoteTurn
import com.agentswitch.kit.api.lastTurn
import com.agentswitch.kit.api.remoteSeatModels
import com.agentswitch.kit.api.remoteSeatTerminal
import com.agentswitch.kit.api.retryRemoteSeatTurn
import com.agentswitch.kit.api.setRemoteSeatEffort
import com.agentswitch.kit.api.setRemoteSeatModel
import com.agentswitch.kit.api.terminal
import com.agentswitch.kit.feed.EffortDisplay
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** A member's turn on its card, and Retry (gap 3.2; the iPhone's `RoomPresenceTests`). */
class RoomTurnTests {
    private fun item(id: String, kind: RecordItem.Kind) = RecordItem(id = id, kind = kind)
    private fun seat(extra: String, terminal: String = "t1"): RoomSeat =
        KitJson.decodeFromString(RoomSeat.serializer(), """{"handle":"a","kind":"session","terminal":"$terminal","state":"idle"$extra}""")
    private fun api(transport: FakeTransport) =
        AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = transport, token = "fake")

    @Test
    fun aTurnIsFromWhatItWasLastAsked() {
        val items = listOf(item("1", RecordItem.Kind.User), item("2", RecordItem.Kind.Answer), item("3", RecordItem.Kind.User), item("4", RecordItem.Kind.Work), item("5", RecordItem.Kind.Answer))
        assertEquals(listOf("3", "4", "5"), RoomTurn.last(items).map { it.id })
        assertEquals(8, RoomTurn.last((1..8).map { item("$it", RecordItem.Kind.Answer) }).size, "nothing asked in what was read: all of it")
        assertEquals(0, RoomTurn.last(emptyList()).size)
    }

    @Test
    fun oneTerminalIsRead() = runTest {
        val transport = FakeTransport({ req, _ ->
            """{"terminal":{"id":"t1","harness":"codex","cwd":"/w","name":"x","status":"working","createdAt":1,"lastOutputAt":2,"agentSessionId":"s1"}}""".toByteArray() to httpResponse(req.url)
        })
        val t = api(transport).terminal("t1")
        assertEquals("s1", t.agentSessionId)
        assertEquals(TerminalStatus.Working, t.status)
        assertEquals(listOf("/terminals/t1"), transport.requests.map { it.path })
    }

    @Test
    fun aFailureSaysItsSession() {
        assertEquals(RoomSeat.Failed.Session("s1"), seat(""","failed":{"at":7,"line":"529","session":"s1"}""").failed?.session)
        assertEquals(RoomSeat.Failed.Session(null), seat(""","failed":{"at":7,"line":"529","session":null}""").failed?.session, "said: none yet")
        val old = assertNotNull(seat(""","failed":{"at":7,"line":"529"}""").failed)
        assertNull(old.session, "an older service does not say")
        assertEquals(7L to "529", old.at to old.line)
    }

    @Test
    fun retryGoesByItsOwnRouteAndSaysWhatCameOfIt() = runTest {
        suspend fun retried(status: Int, body: String, session: String? = "s1", fail: APIError? = null): Pair<RoomTurn.Retried, List<String>> {
            val sent = mutableListOf<String>()
            val transport = FakeTransport({ req, _ ->
                sent += "${req.method} ${java.net.URI(req.url).path} ${String(req.body!!)}"
                fail?.let { throw it }
                body.toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json"))
            })
            return api(transport).retryFailedTurn(RoomTurn.Failure("t1", session, 7)) to sent
        }
        assertEquals(RoomTurn.Retried.Sent to listOf("""POST /terminals/t1/retry {"session":"s1","failedAt":7}"""), retried(200, """{"ok":true}"""))
        assertEquals(listOf("""POST /terminals/t1/retry {"session":null,"failedAt":7}"""), retried(200, """{"ok":true}""", session = null).second)
        assertEquals("没有重试：输入框里有字", (retried(409, """{"error":"输入框里有字","code":"blocked"}""").first as RoomTurn.Retried.Refused).why)
        assertEquals(RoomTurn.gone, (retried(404, """{"error":"not found","code":"gone"}""").first as RoomTurn.Retried.Refused).why)
        // An older service: said so, and nothing typed in its place.
        val old = retried(404, """{"error":"not found"}""")
        assertEquals(RoomTurn.tooOld, (old.first as RoomTurn.Retried.Refused).why)
        assertEquals(1, old.second.size)
        assertEquals(RoomTurn.Retried.Unsure, retried(504, """{"error":"x","code":"unknown"}""").first)
        assertEquals(RoomTurn.Retried.Unsure, retried(502, "").first)
        assertEquals(RoomTurn.Retried.Unsure to 1, retried(0, "", fail = APIError.Transport("lost")).let { it.first to it.second.size }, "never sent again by itself")
        assertTrue(retried(0, "", fail = APIError.Transport("refused", unsent = true)).first is RoomTurn.Retried.Refused)
    }

    /** One question, then 45 steps, served a page at a time as the Mac does (`limit`, `before`). */
    private val items = listOf("""{"id":"0","type":"answer","ts":1,"text":"before"}""", """{"id":"1","type":"user","ts":2,"text":"go"}""") +
        (2..46).map { """{"id":"$it","type":"answer","ts":${it + 1},"text":"step $it"}""" }

    /**
     * The pages before are read until the question is there (review #1205); a turn longer than the pages read says it is
     * cut.
     */
    @Test
    fun aLongTurnIsReadBackToItsQuestion() = runTest {
        val transport = FakeTransport({ req, _ ->
            fun query(name: String) = Regex("[?&]$name=(\\d+)").find(req.url)?.groupValues?.get(1)?.toInt()
            val before = query("before") ?: items.size
            val start = maxOf(0, before - (query("limit") ?: 40))
            """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[${items.subList(start, before).joinToString(",")}],"more":${start > 0},"cursor":$start,"rev":"r"}""".toByteArray() to httpResponse(req.url)
        })
        val api = api(transport)
        val whole = api.lastTurn("codex", "s1", pageSize = 20)
        assertEquals("1", whole.items.first().id)
        assertEquals(46, whole.items.size)
        assertFalse(whole.cut)
        assertEquals(3, transport.requests.size)
        assertTrue(whole.isOf("codex", "s1"))
        assertFalse(whole.isOf("codex", "s2"))
        // Read again with what was read before: the last page alone, the rest kept.
        assertEquals(whole, api.lastTurn("codex", "s1", previous = whole, pageSize = 20))
        assertEquals(4, transport.requests.size)
        // Joined, still within what one reading may hold (review #1225): past it, the oldest go and it says so.
        val small = api.lastTurn("codex", "s1", previous = whole, pageSize = 20, pages = 2)
        assertEquals(40, small.items.size)
        assertEquals("46", small.items.last().id)
        assertTrue(small.cut)
        assertEquals(5, transport.requests.size)
        // Not over another session's.
        api.lastTurn("codex", "s1", previous = TurnRead("codex", "s0", whole.items, false), pageSize = 20)
        assertEquals(8, transport.requests.size)
        val cut = api.lastTurn("codex", "s1", pageSize = 20, pages = 2)
        assertTrue(cut.cut)
        assertEquals("7", cut.items.first().id)
        assertEquals(40, cut.items.size)
    }

    @Test
    fun aRetryPressedIsNotPressedAgainOnTheSameFailure() {
        fun key(mac: String, terminal: String, at: Long) = RetryLedger.Key(mac, RoomTurn.Failure(terminal, "s1", at))
        fun failing(terminal: String, at: Long?) = seat(at?.let { ""","failed":{"at":$it,"line":"x"}""" } ?: "", terminal)
        val a = key("mac-a", "t1", 7)
        val b = key("mac-a", "t2", 7)
        var ledger = assertNotNull(RetryLedger().begin(a))
        assertNull(ledger.begin(a), "on its way")
        ledger = ledger.end(a, RetryLedger.State.Unsure, at = 10)
        assertNotNull(ledger.begin(a), "ended: the service itself takes the same failure once")
        assertNotNull(ledger.begin(key("mac-a", "t1", 9)), "a later failure")
        assertNotNull(ledger.begin(key("mac-b", "t1", 7)), "another Mac's")
        assertNotNull(assertNotNull(ledger.begin(b)).end(b, null).begin(b), "nothing went: free again")
        ledger = assertNotNull(ledger.begin(b))
        // A reading asked before it ended says nothing of its end (review #1251): no failure, an earlier one.
        ledger = ledger.settle("mac-a", listOf(failing("t1", null)), askedAt = 5).settle("mac-a", listOf(failing("t1", 6)), askedAt = 5)
        assertEquals(RetryLedger.State.Unsure, ledger.state(a))
        // Asked after: the same failure, or an earlier one, is not its end; one on its way stays.
        ledger = ledger.settle("mac-a", listOf(failing("t1", 7), failing("t2", null)), askedAt = 11).settle("mac-a", listOf(failing("t1", 6)), askedAt = 11)
        assertEquals(RetryLedger.State.Unsure, ledger.state(a))
        assertEquals(RetryLedger.State.Sending, ledger.state(b))
        ledger = ledger.end(b, RetryLedger.State.Sent, at = 10)
        // Another Mac's room, or one its terminal is not in, says nothing of it.
        ledger = ledger.settle("mac-b", listOf(failing("t1", null)), askedAt = 11).settle("mac-a", listOf(failing("t9", null)), askedAt = 11)
        assertEquals(2, ledger.count)
        // Cleared, or a later failure: over.
        ledger = ledger.settle("mac-a", listOf(failing("t1", null), failing("t2", 9)), askedAt = 11)
        assertEquals(0, ledger.count)
    }

    @Test
    fun retryLedgerIsolatesLocalAndRemoteTerminalIds() {
        val localKey = RetryLedger.Key("mac-a", RoomTurn.Failure("t1", "s1", 7))
        val remoteKey = RetryLedger.Key("mac-a", RoomTurn.Failure("t1", "s2", 7, node = "node-studio"))
        var ledger = assertNotNull(RetryLedger().begin(localKey)).end(localKey, RetryLedger.State.Sent, at = 10)
        ledger = assertNotNull(ledger.begin(remoteKey)).end(remoteKey, RetryLedger.State.Sent, at = 10)

        val remoteCleared = seat(""","from":"Mac Studio","nodeId":"node-studio"""", terminal = "t1")
        val localStillFailed = seat(""","failed":{"at":7,"line":"500"}""", terminal = "t1")
        // Remote seat with same terminal id settles only remoteKey, never localKey.
        ledger = ledger.settle("mac-a", listOf(remoteCleared, localStillFailed), askedAt = 11)
        assertEquals(RetryLedger.State.Sent, ledger.state(localKey))
        assertNull(ledger.state(remoteKey))

        // Local seat clearing settles localKey.
        val localCleared = seat("", terminal = "t1")
        ledger = ledger.settle("mac-a", listOf(localCleared), askedAt = 12)
        assertEquals(0, ledger.count)
    }

    @Test
    fun remoteSeatProxyRoutesUseRoomScopedEndpointsAndHonorEtag304() = runTest {
        val seenHeaders = mutableListOf<Map<String, String>>()
        val sent = mutableListOf<String>()
        var recordCalls = 0
        val transport = FakeTransport({ req, _ ->
            val path = java.net.URI(req.url).path
            val query = java.net.URI(req.url).rawQuery
            seenHeaders += req.headers
            sent += "${req.method} $path${query?.let { "?$it" } ?: ""}${req.body?.let { " " + String(it) } ?: ""}"
            when {
                path == "/rooms/r1/seats/gpu/terminal" ->
                    """{"terminal":{"id":"term-9a","harness":"claude-code","cwd":"/ml","name":"gpu","status":"working","createdAt":1,"lastOutputAt":2,"agentSessionId":"s-gpu"}}""".toByteArray() to httpResponse(req.url)
                path == "/rooms/r1/seats/gpu/record" -> {
                    recordCalls += 1
                    if (req.headers["If-None-Match"] == "\"v1\"") {
                        ByteArray(0) to HTTPResponse(304, mapOf("ETag" to "\"v1\""))
                    } else {
                        """{"session":{"harness":"claude-code","id":"s-gpu","cwd":"/ml","title":"t","lastText":"","updatedAt":1,"active":true},"items":[{"id":"1","type":"user","ts":1,"text":"run eval"},{"id":"2","type":"answer","ts":2,"text":"done"}],"more":false,"cursor":0,"rev":"r"}""".toByteArray() to
                            HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to "\"v1\""))
                    }
                }
                path == "/rooms/r1/seats/gpu/retry" ->
                    """{"ok":true}""".toByteArray() to httpResponse(req.url)
                path == "/rooms/r1/seats/gpu/models" ->
                    """{"terminal":{"id":"term-9a","harness":"claude-code","cwd":"/ml","name":"gpu","status":"idle","createdAt":1,"lastOutputAt":2},"models":{"claude-code":[{"id":"opus","name":"Opus 5.5","efforts":["low","high","xhigh"]}]},"efforts":{"claude-code":["low","high"]},"profileModels":{"claude-code":{"p1":{"models":[{"id":"opus-p1","name":"Opus P1","efforts":["high","max"]}],"default":"opus-p1"}}}}""".toByteArray() to httpResponse(req.url)
                path == "/rooms/r1/seats/gpu/model" || path == "/rooms/r1/seats/gpu/effort" ->
                    """{"ok":true}""".toByteArray() to httpResponse(req.url)
                else -> error("unexpected path: $path")
            }
        })
        val client = api(transport)

        val term = client.remoteSeatTerminal("r1", "gpu")
        assertEquals("s-gpu", term.agentSessionId)

        val turn1 = client.lastRemoteTurn("r1", "gpu", "claude-code", "s-gpu")
        assertEquals(2, turn1.items.size)
        assertEquals("\"v1\"", turn1.etag)

        // Second poll passes If-None-Match and returns cached TurnRead on 304.
        val turn2 = client.lastRemoteTurn("r1", "gpu", "claude-code", "s-gpu", previous = turn1)
        assertEquals(turn1, turn2)
        assertEquals("\"v1\"", seenHeaders.last()["If-None-Match"])
        assertEquals(2, recordCalls)

        val retried = client.retryRemoteSeatTurn("r1", "gpu", RoomTurn.Failure("term-9a", "s-gpu", 99, node = "node-studio"))
        assertEquals(RoomTurn.Retried.Sent, retried)

        val models = client.remoteSeatModels("r1", "gpu")
        val list = models.asTerminalList()
        assertEquals("Opus P1", list.profileModelList("claude-code", "p1")?.models?.single()?.name)
        assertEquals(listOf("low", "high", "xhigh"), EffortDisplay.levelsCurrent(list, "claude-code", "opus"))

        client.setRemoteSeatModel("r1", "gpu", "opus")
        client.setRemoteSeatEffort("r1", "gpu", "xhigh")

        assertTrue(sent.any { it == """POST /rooms/r1/seats/gpu/retry {"session":"s-gpu","failedAt":99}""" })
        assertTrue(sent.any { it == """POST /rooms/r1/seats/gpu/model {"model":"opus"}""" })
        assertTrue(sent.any { it == """POST /rooms/r1/seats/gpu/effort {"effort":"xhigh"}""" })
    }
}
