package com.agentswitch.android.rooms

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.RoomDeedKind
import com.agentswitch.kit.api.RoomPicks
import com.agentswitch.kit.api.RoomOutgoing
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/** One member's messages alone, all of them chosen, and 选到这里 (user #4742). */
class RoomOnlyTest {
    private class Said(val seq: Int, var from: String, val topic: Int? = null, var deleted: Boolean = false)

    /** A room as the service keeps it: `web` says the even ones, #10 and #20 in topic 1. */
    private class Mac(count: Int, val old: Boolean = false) : HTTPTransport {
        val said = (1..count).map { Said(it, if (it % 2 == 0) "web" else "you", if (it == 10 || it == 20) 1 else null) }.toMutableList()
        val asked = mutableListOf<String>()
        var hold: CompletableDeferred<Unit>? = null
        var most = 5000
        var cleared: Int? = null
        var seats = """[{"handle":"you","kind":"user","joinedAt":1},{"handle":"web","terminal":"t1","joinedAt":1,"member":"A"}]"""

        private fun json(m: Said): String {
            val topic = m.topic?.let { ",\"topic\":$it" }.orEmpty()
            val gone = if (m.deleted) ",\"deleted\":{\"at\":2,\"by\":\"you\"}" else ""
            return """{"seq":${m.seq},"from":"${m.from}","to":["you"],"text":"m${m.seq}","at":1$topic$gone}"""
        }

        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val uri = java.net.URI(request.url)
            val q = uri.rawQuery.orEmpty().split('&').filter { '=' in it }.associate { it.substringBefore('=') to it.substringAfter('=') }
            asked += request.method + " " + uri.path + (if (uri.rawQuery == null) "" else "?" + uri.rawQuery) + (request.body?.let { " " + String(it) } ?: "")
            fun met(m: Said) = m.seq > (cleared ?: 0) && (q["from"]?.let { it == m.from } ?: true) && (q["main"] != "1" || m.topic == null) &&
                (q["before"]?.toInt()?.let { m.seq < it } ?: true) && (q["after"]?.toInt()?.let { m.seq > it } ?: true)
            var code = 200
            val c = cleared?.let { ""","cleared":{"at":9,"seq":$it}""" }.orEmpty()
            val another = q["member"]?.let { """"handle":"${q["from"]}"[^}]*"member":"$it"}""".toRegex().containsMatchIn(seats) } == false
            val body = when {
                another && !old -> { code = 409; """{"error":"@${q["from"]} 已经不是刚才那位成员，请重新打开"}""" }
                uri.path.endsWith("/messages/numbers") -> if (old) { code = 404; """{"error":"not found"}""" } else {
                    val all = said.filter { met(it) && !it.deleted }.map { it.seq }
                    """{"seqs":${all.takeLast(most)},"total":${all.size}}"""
                }
                uri.path.endsWith("/messages/delete") -> {
                    val seqs = Regex("\\[([\\d,]+)]").find(String(request.body!!))!!.groupValues[1].split(',').map { it.toInt() }.toSet()
                    for (m in said) if (m.seq in seqs) m.deleted = true
                    """{"ok":true,"reached":[],"withdrawn":[]}"""
                }
                uri.path.endsWith("/messages") -> """{"messages":[${said.filter(::met).takeLast(q["limit"]?.toInt() ?: 200).reversed().joinToString(",", transform = ::json)}]}"""
                request.method != "GET" -> """{"ok":true}"""
                else -> """{"room":{"id":"r","name":"dev","lastSeq":${said.last().seq}$c},"seats":$seats,"messages":[${said.filter { met(it) && it.topic == null }.takeLast(200).joinToString(",", transform = ::json)}]}"""
            }
            hold?.let { hold = null; it.await() }
            return body.toByteArray() to HTTPResponse(code, mapOf("Content-Type" to "application/json", "ETag" to "E${asked.size}"))
        }

        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("no streams")
        val writes: List<String> get() = asked.filterNot { it.startsWith("GET") || "/read " in it }
        val numbers: List<String> get() = asked.filter { "/numbers" in it }
    }

    private fun api(mac: Mac) = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)), transport = mac, token = "t")
    private suspend fun RoomDeeds.end() { while (running("r")) kotlinx.coroutines.delay(1) }

    @Test
    fun aSampleRoomOpensWithItsMessages() {
        val detail = com.agentswitch.kit.support.KitJson.decodeFromString(com.agentswitch.kit.api.RoomDetail.serializer(), """{"room":{"id":"r","name":"dev","lastSeq":2},"messages":[{"seq":1,"from":"you","to":[],"text":"a","at":1},{"seq":2,"from":"web","to":[],"text":"b","at":1}]}""")
        val model = RoomPageModel("r", detail)
        assertEquals(listOf(1, 2), model.allMessages.map { it.seq })
        model.lookAt("web")
        runBlocking { model.only!!.refresh(null) }
        assertEquals(listOf(2), model.only!!.messages.map { it.seq })
    }

    @Test
    fun oneMembersMessagesPageByPageWithThoseInTopics() = runBlocking {
        val mac = Mac(500); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api)
        model.lookAt("web")
        val only = model.only!!
        assertTrue(only.refresh(api))
        assertEquals((302..500 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.atBeginning)
        only.older(api); only.older(api)
        assertEquals((2..500 step 2).toList(), only.messages.map { it.seq }); assertTrue(only.atBeginning)
        assertEquals(1, only.message(10)!!.topic)
        // The room's own talk is as it was, and what comes joins the view.
        assertNull(model.allMessages.firstOrNull { it.topic != null })
        mac.said += Said(501, "you"); mac.said += Said(502, "web")
        only.refresh(api)
        assertEquals(502, only.messages.last().seq); assertEquals(251, only.messages.size)
        // More than a page came since: not joined to what was read before.
        for (n in 503..900) mac.said += Said(n, if (n % 2 == 0) "web" else "you")
        only.refresh(api)
        assertEquals((702..900 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.atBeginning)
        // Its answer after the view was left, or another's shown: nothing.
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val late = launch { only.older(api) }
        kotlinx.coroutines.yield(); model.lookAt("you"); hold.complete(Unit); late.join()
        assertEquals(100, only.messages.size); assertEquals("you", model.only!!.from)
    }

    @Test
    fun allOfOneMembersAreCountedAskedAndDeletedAndNoneThatCameSince() = runBlocking {
        val mac = Mac(1000); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r"); model.refresh(api)
        model.lookAt("web"); model.only!!.refresh(api); model.askNumbers(api)
        assertEquals(true, model.numbers)
        assertNull(model.selectAll(api))
        assertEquals((2..1000 step 2).toList(), model.chosen)
        assertEquals(100, model.picked.size)
        // Too many to recall: not asked, and the button says so.
        assertFalse(RoomPicks.offers(RoomDeedKind.Recall, model.picked, listOf("web"), model.chosen.size - model.picked.size))
        model.askChosen(model.chosen, RoomDeedKind.Recall); assertNull(model.asking)
        model.toggle(1000)
        model.askChosen(model.chosen, RoomDeedKind.Delete)
        val asked = model.asking!!
        assertEquals(499, asked.seqs.size); assertNull(asked.total)
        // Said while the box is open.
        mac.said += Said(1001, "you"); mac.said += Said(1002, "web"); model.refresh(api); model.only!!.refresh(api)
        model.begin(store.deeds, api, asked, RoomDeedKind.Delete); store.deeds.end()
        assertTrue(store.deeds.of("r")!!.done)
        assertEquals(listOf(1000, 1002), mac.said.filter { it.from == "web" && !it.deleted }.map { it.seq })
        assertTrue(mac.said.none { it.from == "you" && it.deleted })
        model.ended(store.deeds.of("r")!!, api)
        assertNull(model.picks)
        assertEquals(listOf(1000, 1002), model.only!!.messages.filterNot { it.deleted }.map { it.seq })
        store.reset()
    }

    @Test
    fun moreThanGoAtOnceIsSaid() = runBlocking {
        val mac = Mac(40).apply { most = 5 }; val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api)
        model.lookAt("web"); model.only!!.refresh(api); model.askNumbers(api)
        model.selectAll(api)
        assertEquals(listOf(32, 34, 36, 38, 40), model.chosen)
        model.askChosen(model.chosen, RoomDeedKind.Delete)
        assertEquals(20, model.asking!!.total)
        // Chosen by hand after: not of all of them any more.
        model.select(40); model.askChosen(model.chosen, RoomDeedKind.Delete)
        assertNull(model.asking!!.total)
    }

    @Test
    fun toHereTakesWhatIsShownAndAsksForWhatIsNot() = runBlocking {
        val mac = Mac(1000); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
        mac.asked.clear()
        // Both here: up or down from the first chosen, nothing asked.
        model.select(990); model.selectTo(api, 985)
        assertEquals((985..990).toList(), model.chosen)
        model.selectTo(api, 995)
        assertEquals((985..995).toList(), model.chosen); assertEquals(990, model.firstPick)
        assertEquals(emptyList(), mac.numbers)
        // The first chosen is not on the page any more (it began again): the numbers between, of the room's own talk.
        for (n in 1001..2000) mac.said += Said(n, "web")
        mac.said.first { it.seq == 1500 }.deleted = true
        model.readWhole(); model.refresh(api)
        assertNull(model.message(990))
        assertNull(model.selectTo(api, 1990))
        assertEquals(listOf("GET /rooms/r/messages/numbers?main=1&after=990&before=1990"), mac.numbers)
        assertEquals((985..1990).toList() - 1500, model.chosen)
        // In one member's view, that member's alone, what it said in topics too.
        model.lookAt("web"); assertNull(model.picks)
        model.only!!.refresh(api); model.select(2)
        mac.asked.clear()
        model.selectTo(api, 1990)
        assertEquals(listOf("GET /rooms/r/messages/numbers?from=web&member=A&after=2&before=1990"), mac.numbers)
        assertTrue(10 in model.chosen && 1000 in model.chosen); assertFalse(11 in model.chosen || 1500 in model.chosen)
    }

    @Test
    fun numbersThatComeLateAreNotAddedToAnotherChoice() = runBlocking {
        val mac = Mac(300); val api = api(mac)
        var known: Int? = null; var session = 0
        val model = RoomPageModel("r", session = { session }, clearedElsewhere = { known }); model.refresh(api); model.askNumbers(api)
        for (meanwhile in listOf<() -> Unit>({ model.toggle(300) }, { model.select(null) }, { model.lookAt(null) }, { model.lookAt("you") }, { known = 100 }, { session = 1 })) {
            model.lookAt(null); model.lookAt("web"); model.only!!.refresh(api); model.select(298)
            val hold = CompletableDeferred<Unit>(); mac.hold = hold
            val going = launch { assertNull(model.selectAll(api)) }
            kotlinx.coroutines.yield(); assertTrue(model.gathering)
            meanwhile(); hold.complete(Unit); going.join()
            assertTrue((model.picks?.size ?: 0) <= 2); assertFalse(model.gathering)
        }
    }

    @Test
    fun anOlderServiceTakesTwoHundredAndGivesNoNumbers() = runBlocking {
        val mac = Mac(600, old = true); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.loadOlder(api)
        model.askNumbers(api)
        assertEquals(false, model.numbers); assertEquals(200, model.mostPicks)
        model.select(600)
        assertEquals("一次最多选 200 条，选到这里有 201 条", model.selectTo(api, 400))
        assertEquals(listOf(600), model.chosen)
        assertNull(model.selectTo(api, 401))
        assertEquals(200, model.chosen.size); assertFalse(model.toggle(400))
        // One member's can be looked at all the same.
        model.lookAt("web"); model.only!!.refresh(api)
        assertEquals(100, model.only!!.messages.size)
    }

    /** Review #4760: the user's own stands here at once, before what others said ahead of it is read. */
    @Test
    fun toOnesOwnJustSaidMissesNothing() = runBlocking {
        for (old in listOf(false, true)) {
            val mac = Mac(100, old); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
            mac.said += Said(101, "web"); mac.said += Said(102, "you")
            model.took(com.agentswitch.kit.api.RoomMessage(seq = 102, from = "you", text = "m102"))
            model.select(100)
            val says = model.selectTo(api, 102)
            assertEquals(if (old) listOf(100) else listOf(100, 101, 102), model.chosen)
            assertEquals(if (old) "中间还有消息没读到，等刷新完再试" else null, says)
            model.refresh(api); assertNull(model.selectTo(api, 102))
            assertEquals(listOf(100, 101, 102), model.chosen)
        }
    }

    /** Review #4760: the name goes to another member, or the member to another name. */
    @Test
    fun aNameThatIsAnothersIsNotLookedAtAnyMore() = runBlocking {
        val another = """[{"handle":"web-2","terminal":"t1","joinedAt":1,"member":"A"},{"handle":"web","terminal":"t2","joinedAt":1,"member":"B"}]"""
        val renamed = """[{"handle":"web-2","terminal":"t1","joinedAt":1,"member":"A"}]"""
        val again = """[{"handle":"web","terminal":"t1","joinedAt":3,"member":"C"}]"""
        for (seats in listOf(another, renamed, again)) for (found in listOf("page", "全选", "选到这里", "newest", "older")) {
            val mac = Mac(300); val api = api(mac)
            val store = RoomsStore(this) { api }
            val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
            model.refresh(api); model.askNumbers(api); model.lookAt("web"); model.only!!.refresh(api)
            model.select(300); model.askChosen(model.chosen, RoomDeedKind.Delete)
            val asked = model.asking!!
            mac.said.filter { it.from == "web" }.forEach { it.from = "web-2" }
            mac.seats = seats; mac.said += Said(301, "web")
            // Read by the page, or the Mac's no before the page has read it.
            val view = model.only!!
            when (found) {
                "page" -> { model.readWhole(); model.refresh(api) }
                "全选" -> assertNull(model.selectAll(api))
                "选到这里" -> assertNull(model.selectTo(api, 290))
                "newest" -> assertTrue(view.refresh(api))
                else -> { assertFalse(view.atBeginning); view.older(api) }
            }
            assertNull(model.only); assertNull(model.picks); assertNull(model.asking); assertEquals(1, told.size)
            assertTrue((if (found == "page") "已退出" else "请重新打开") in told.single())
            model.begin(store.deeds, api, asked, RoomDeedKind.Delete)
            assertEquals(emptyList(), mac.writes)
            store.reset()
        }
        // Gone, and the name nobody's: what it said can still be looked at and chosen.
        val mac = Mac(100); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); model.only!!.refresh(api)
        mac.seats = """[{"handle":"web","terminal":"t1","left":5,"joinedAt":1,"member":"A"}]"""; model.readWhole(); model.refresh(api)
        model.selectAll(api)
        assertEquals(50, model.chosen.size)
    }

    /** A service from before a member's own number: none is sent, and the room's detail tells it (review #4769, lead #4775). */
    @Test
    fun withoutTheMembersNumberTheRoomTellsWhoItIs() = runBlocking {
        val before = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
        suspend fun opened(mac: Mac, api: AgentSwitchAPI): RoomPageModel {
            mac.seats = before
            return RoomPageModel("r").also { it.refresh(api); it.lookAt("web"); it.only!!.refresh(api); it.select(100) }
        }
        suspend fun RoomPageModel.reads(mac: Mac, api: AgentSwitchAPI, seats: String) { mac.seats = seats; readWhole(); refresh(api) }
        for (another in listOf(
            // Both came at one time.
            """[{"handle":"web-2","terminal":"t1","joinedAt":1},{"handle":"web","terminal":"t2","joinedAt":1}]""",
            """[{"handle":"web-2","terminal":"t1","joinedAt":1}]""",
            """[{"handle":"web","terminal":"t1","joinedAt":2}]""",
        )) {
            val mac = Mac(100, old = true); val api = api(mac); val model = opened(mac, api)
            assertTrue(mac.asked.none { "member=" in it })
            model.reads(mac, api, another)
            assertNull(model.only); assertNull(model.picks)
        }
        // Taken back into a new terminal it is the same one; the Mac updated meanwhile, its number goes along from then.
        val mac = Mac(100); val api = api(mac); val model = opened(mac, api)
        model.reads(mac, api, """[{"handle":"web","terminal":"t9","joinedAt":1}]""")
        assertEquals(listOf(100), model.chosen)
        model.reads(mac, api, """[{"handle":"web","terminal":"t9","joinedAt":1,"member":"A"}]""")
        model.selectAll(api)
        assertEquals(50, model.chosen.size)
        assertTrue(mac.numbers.last().endsWith("numbers?from=web&member=A"))
    }

    @Test
    fun clearedWhileShown() = runBlocking {
        val mac = Mac(300); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api)
        model.lookAt("web"); model.only!!.refresh(api); model.select(298); model.toggle(150)
        mac.cleared = 200; model.refresh(api)
        assertEquals((202..300 step 2).toList(), model.only!!.messages.map { it.seq })
        assertEquals(listOf(298), model.chosen); assertTrue(model.only!!.atBeginning)
    }
}
