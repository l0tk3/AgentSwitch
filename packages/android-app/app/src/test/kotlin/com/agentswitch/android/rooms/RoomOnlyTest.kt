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
import com.agentswitch.kit.api.putRewindFiles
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
        /** The versions those came with. */
        val versions = mutableListOf<String?>()
        var hold: CompletableDeferred<Unit>? = null
        var most = 5000
        /** No answer to anything; [answers]: only to so many more reads of the room. */
        var failing = false
        /** From before `live`: the deleted ones are given with the others. */
        var noLive = old
        /** The last time `web` was taken back, and those whose files were put back. */
        var rewound = 7L
        val back = mutableListOf<Long>()
        var answers: Int? = null
        /** The next read of the room is refused, once this is done. */
        var refusal: CompletableDeferred<Unit>? = null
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
            versions += request.headers.entries.firstOrNull { it.key.equals("If-None-Match", ignoreCase = true) }?.value
            fun met(m: Said) = m.seq > (cleared ?: 0) && (q["from"]?.let { it == m.from } ?: true) && (q["main"] != "1" || m.topic == null) && (q["live"] != "1" || noLive || !m.deleted) &&
                (q["before"]?.toInt()?.let { m.seq < it } ?: true) && (q["after"]?.toInt()?.let { m.seq > it } ?: true) && (q["topic"]?.toInt()?.let { m.topic == it || m.seq == it } ?: true)
            if (failing) throw java.io.IOException("no route")
            if (uri.path == "/rooms/r") refusal?.let { refusal = null; it.await(); return """{"error":"offline"}""".toByteArray() to HTTPResponse(503, mapOf("Content-Type" to "application/json")) }
            if (uri.path == "/rooms/r") answers?.let { if (it == 0) throw java.io.IOException("no route"); answers = it - 1 }
            var code = 200
            val c = cleared?.let { ""","cleared":{"at":9,"seq":$it}""" }.orEmpty()
            // Nor by the name alone (lead #4786).
            val bare = uri.path.endsWith("/numbers") && q["from"] != null && q["member"] == null
            val name = q["from"] ?: uri.path.substringAfter("/seats/", "").substringBefore('/')
            val another = q["member"]?.let { """"handle":"$name"[^}]*"member":"$it"}""".toRegex().containsMatchIn(seats) } == false
            val body = when {
                bare && !old -> { code = 400; """{"error":"from: with member, as the room gives it"}""" }
                another && !old -> { code = 409; """{"error":"@$name 已经不是刚才那位成员，请重新打开"}""" }
                uri.path.endsWith("/rewind/files") && q["rewound"]?.let { it.toLong() != rewound } == true -> { code = 409; """{"error":"@$name 又退回过一次，请重新预览"}""" }
                uri.path.endsWith("/rewind/files") && request.method == "GET" -> """{"files":[{"path":"m-$rewound"}]${if (old) "" else ",\"rewound\":$rewound"}}"""
                uri.path.endsWith("/rewind/files") -> { back += rewound; """{"restored":["m-$rewound"]}""" }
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
                else -> """{"room":{"id":"r","name":"dev","lastSeq":${said.last().seq}$c},"seats":$seats,"messages":[${said.filter { met(it) && it.topic == null }.let { if (q["after"] != null) it.take(1000) else it.takeLast(200) }.joinToString(",", transform = ::json)}]}"""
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
        assertEquals(499, asked.seqs.size); assertEquals(0, asked.left)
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
        assertEquals(15, model.asking!!.left)
        // Any change of it after, one more or one less, here or deleted elsewhere: nothing is said of the others (lead #4811).
        for (change in listOf<suspend () -> Unit>(
            { model.toggle(40) }, { model.toggle(2) }, { model.selectTo(api, 28) }, { model.select(40) },
            { mac.said.first { it.seq == 36 }.deleted = true; model.only!!.refresh(api) },
        )) {
            model.selectAll(api); model.askChosen(model.chosen, RoomDeedKind.Delete)
            assertEquals(15, model.asking!!.left)
            change(); model.askChosen(model.chosen, RoomDeedKind.Delete)
            assertEquals(0, model.asking!!.left)
        }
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
        // In the order it went, up from the first: with that one deleted, the one after it is next (lead #4802).
        assertEquals((990 downTo 985) + (991..995), model.picks!!.toList())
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
        for (meanwhile in listOf<() -> Unit>({ model.toggle(300) }, { model.toggle(298) }, { model.select(null) }, { model.lookAt(null) }, { model.lookAt("you") }, { known = 100 }, { session = 1 })) {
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
        mac.seats = """[{"handle":"you","kind":"user","joinedAt":1},{"handle":"web","terminal":"t1","left":5,"joinedAt":1,"member":"A"}]"""; model.readWhole(); model.refresh(api)
        model.selectAll(api)
        assertEquals(50, model.chosen.size)
    }

    private val swapped = """[{"handle":"you","kind":"user","joinedAt":1,"member":"Y"},{"handle":"web-2","terminal":"t1","joinedAt":1,"member":"A"},{"handle":"web","terminal":"t2","joinedAt":1,"member":"B"}]"""

    private fun Mac.swap(says: Boolean) {
        said.filter { it.from == "web" }.forEach { it.from = "web-2" }
        seats = swapped
        if (says) said += Said(said.last().seq + 1, "web")
    }

    /** Review #4777, #4779: what was drawn with the old names, pressed once they are others', does nothing. */
    @Test
    fun whatWasDrawnWithTheOldNamesDoesNothingOnceTheyAreOthers() = runBlocking {
        val mac = Mac(500); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api); model.loadOlder(api)
        val row = model.message(150)!!; val drawn = model.round
        assertEquals("web", row.from)
        val look = { model.pressed(drawn) { model.lookAt(row.from) } }
        val choose = { model.pressed(drawn) { model.select(row.seq) } }
        look(); assertEquals("web", model.only!!.from); model.lookAt(null)
        model.ask(listOf(row)); val asked = model.asking!!
        mac.swap(says = true); model.refresh(api)
        assertEquals(drawn + 1, model.round)
        // The old page is gone; what is shown has the names of now.
        assertNull(model.message(150)); assertEquals("web-2", model.message(400)!!.from); assertNull(model.asking)
        look(); choose(); assertNull(model.only); assertNull(model.picks)
        model.begin(store.deeds, api, asked, RoomDeedKind.Delete)
        assertEquals(emptyList(), mac.writes)
        // Drawn again, the row is the one's that said it.
        model.loadOlder(api)
        model.lookAt(model.message(150)!!.from); model.only!!.refresh(api); model.selectAll(api)
        assertTrue(150 in model.chosen); assertFalse(501 in model.chosen)
        store.reset()
    }

    /** Lead #4780: a rename alone, nothing said, seen by a read of only what is new. */
    @Test
    fun aRenameAloneHasTheRoomReadWholeAndWhatWasOnItsWayIsLetGo() = runBlocking {
        val mac = Mac(700); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api); model.loadOlder(api)
        val late = ArrayList<Job>(); val holds = ArrayList<CompletableDeferred<Unit>>()
        suspend fun held(work: suspend () -> Unit) {
            val hold = CompletableDeferred<Unit>(); holds += hold; mac.hold = hold
            late += launch { work() }; while (mac.hold != null) kotlinx.coroutines.yield()
        }
        // A page above, numbers, and the room itself, answered with the names of before.
        held { model.loadOlder(api) }
        model.select(690); held { model.selectTo(api, 100) }
        held { model.refresh(api) }
        mac.said.filter { it.from == "web" }.forEach { it.from = "web-2" }
        mac.seats = """[{"handle":"you","kind":"user","joinedAt":1,"member":"Y"},{"handle":"web-2","terminal":"t1","joinedAt":1,"member":"A"}]"""
        val n = mac.asked.size
        model.refresh(api)
        val reads = (n until mac.asked.size).filter { mac.asked[it].startsWith("GET /rooms/r?") }
        assertEquals(listOf("GET /rooms/r?main=1&after=700", "GET /rooms/r?main=1"), reads.map { mac.asked[it] })
        assertNull(mac.versions[reads.last()])
        assertEquals(1, model.round); assertNull(model.picks); assertFalse(model.gathering)
        holds.forEach { it.complete(Unit) }; late.forEach { it.join() }
        assertEquals((501..700).toList(), model.allMessages.map { it.seq })
        assertTrue(model.allMessages.none { it.from == "web" }); assertTrue(model.detail!!.messages.none { it.from == "web" })
        assertEquals(1, model.round); assertNull(model.picks)
        // The next is of what is new again; nothing goes round.
        model.refresh(api); assertEquals("GET /rooms/r?main=1&after=700", mac.asked.last { "/rooms/r?" in it })
        // One that only leaves, or another that comes: as it was.
        mac.seats = """[{"handle":"you","kind":"user","joinedAt":1,"member":"Y"},{"handle":"web-2","terminal":"t1","joinedAt":1,"left":9,"member":"A"},{"handle":"new","terminal":"t5","joinedAt":9,"member":"N"}]"""
        mac.said += Said(701, "new"); model.refresh(api)
        assertEquals(1, model.round); assertEquals(201, model.allMessages.size)
    }

    /** Review #4785: opened from a room kept by a service without `member`, the new one's answer still on its way. */
    @Test
    fun aRoomKeptFromBeforeTheNumberAsksForNoneByNameAlone() = runBlocking {
        val before = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
        val same = """[{"handle":"web","terminal":"t1","joinedAt":1,"member":"A"}]"""
        val other = """[{"handle":"web-2","terminal":"t1","joinedAt":1,"left":2,"member":"A"},{"handle":"web","terminal":"t2","joinedAt":1,"member":"B"}]"""
        for (now in listOf(same, other)) {
            val dir = kotlin.io.path.createTempDirectory("kept").toFile()
            try {
                val mac = Mac(400); val api = api(mac); mac.seats = before
                api.cache = com.agentswitch.kit.storage.ResponseCache(dir)
                RoomPageModel("r").refresh(api)
                if (now == other) { mac.said.filter { it.from == "web" }.forEach { it.from = "web-2" }; mac.said += Said(401, "web"); mac.said += Said(402, "web") }
                mac.seats = now
                val model = RoomPageModel("r")
                val hold = CompletableDeferred<Unit>(); mac.hold = hold
                val live = launch { model.refresh(api) }
                while (mac.hold != null) kotlinx.coroutines.yield()
                model.askNumbers(api); assertEquals(true, model.numbers); assertTrue(model.numbered)
                model.lookAt("web"); model.only!!.refresh(api)
                // Nothing of that name is asked for before the Mac said whose it is (lead #4804).
                assertFalse(model.numbered); assertFalse(model.heard); assertFalse(model.only!!.read)
                assertEquals(emptyList(), model.only!!.messages)
                assertEquals("群成员的信息还没读到，等刷新完再试", model.selectAll(api))
                assertNull(model.selectTo(api, 2)); assertNull(model.picks)
                assertTrue(mac.asked.none { "from=" in it })
                hold.complete(Unit); live.join()
                assertTrue(model.heard); model.only?.refresh(api)
                if (now == other) { assertNull(model.only); assertNull(model.picks) } else {
                    assertTrue(model.numbered); assertNull(model.selectAll(api)); assertEquals(200, model.chosen.size)
                    assertTrue(mac.numbers.last().endsWith("numbers?from=web&member=A"))
                }
            } finally { dir.deleteRecursively() }
        }
    }

    /** The Mac does not answer: still waiting, and read once it does; an older service's too, by its room (lead #4804). */
    @Test
    fun aMemberOfAKeptRoomIsReadOnlyOnceTheMacAnswered() = runBlocking {
        val dir = kotlin.io.path.createTempDirectory("kept").toFile()
        try {
            val mac = Mac(100, old = true); val api = api(mac)
            mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
            api.cache = com.agentswitch.kit.storage.ResponseCache(dir)
            RoomPageModel("r").refresh(api)
            val model = RoomPageModel("r"); mac.failing = true
            model.refresh(api); model.lookAt("web"); model.only!!.refresh(api)
            assertTrue(model.message(100) != null); assertFalse(model.heard); assertFalse(model.only!!.read)
            assertTrue(mac.asked.none { "from=" in it })
            mac.failing = false
            model.refresh(api); model.only!!.refresh(api)
            assertTrue(model.only!!.read); assertEquals(50, model.only!!.messages.size)
            model.askNumbers(api); model.select(100); assertNull(model.selectTo(api, 90))
            assertEquals(listOf(90, 92, 94, 96, 98, 100), model.chosen); assertTrue(mac.numbers.none { "from=" in it })
        } finally { dir.deleteRecursively() }
    }

    /** Review #4808, lead #4809: names gone to others are over at once, though the room can not be read again after. */
    @Test
    fun namesGoneToOthersAreOverThoughTheNextReadFails() = runBlocking {
        for (many in listOf(1, 1000)) for (view in listOf(true, false)) {
            val mac = Mac(400); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
            if (view) { model.lookAt("web"); model.only!!.refresh(api) }
            model.select(400); model.askChosen(model.chosen, RoomDeedKind.Delete)
            val only = model.only; val round = model.round
            val hold = CompletableDeferred<Unit>(); mac.hold = hold
            val late = launch { if (only != null) only.older(api) else model.loadOlder(api) }
            while (mac.hold != null) kotlinx.coroutines.yield()
            mac.said.filter { it.from == "web" }.forEach { it.from = "web-2" }
            mac.seats = """[{"handle":"web-2","terminal":"t1","joinedAt":1,"left":2,"member":"A"},{"handle":"web","terminal":"t2","joinedAt":3,"member":"B"}]"""
            for (n in 401..400 + many) mac.said += Said(n, "web")
            mac.answers = 1
            model.refresh(api)
            assertTrue(mac.asked.last().endsWith("main=1"), "whole: ${mac.asked.last()}")
            assertNull(model.only, "$many"); assertNull(model.picks); assertNull(model.asking); assertEquals(round + 1, model.round)
            hold.complete(Unit); late.join()
            assertEquals(emptyList(), model.allMessages)
            mac.answers = null
            model.refresh(api)
            assertTrue(model.allMessages.none { it.from == "web" && it.seq <= 400 }); assertEquals(400 + many, model.allMessages.last().seq)
        }
    }

    /** Review #4810: a press that comes late on one deleted since does not choose it, nor once its page is let go. */
    @Test
    fun oneKnownToBeDeletedIsNotChosen() = runBlocking {
        val mac = Mac(100); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api)
        model.select(50)
        mac.said.first { it.seq == 2 }.deleted = true
        model.readWhole(); model.refresh(api)
        assertTrue(model.toggle(2)); assertEquals(setOf(50), model.picks)
        for (n in 101..400) mac.said += Said(n, "web")
        model.readWhole(); model.refresh(api)
        assertNull(model.message(2))
        assertTrue(model.toggle(2)); assertEquals(setOf(50), model.picks)
        model.select(2); assertNull(model.picks)
    }

    /** Review #4829 ①: a clearing told of with a thousand new ones is taken, though the room can not be read again after. */
    @Test
    fun aClearingToldOfWithAThousandNewIsTakenThoughTheNextReadFails() = runBlocking {
        val mac = Mac(400); val api = api(mac); val told = mutableListOf<Int>()
        val model = RoomPageModel("r", tellCleared = { told += it }); model.refresh(api); model.askNumbers(api)
        model.lookAt("web"); model.only!!.refresh(api); model.select(400); model.askChosen(model.chosen, RoomDeedKind.Delete)
        mac.cleared = 400
        for (n in 401..1400) mac.said += Said(n, "web")
        mac.answers = 1; model.refresh(api)
        assertEquals(listOf(400), told); assertEquals(400, model.clearedUpTo)
        assertNull(model.picks); assertNull(model.asking); assertNull(model.only!!.message(400))
    }

    /** Review #4829 ② ③: a press from before a clearing chooses nothing; 全选 that comes back less one speaks of no others. */
    @Test
    fun whatIsClearedOrDeletedMeanwhileIsNotChosen() = runBlocking {
        val mac = Mac(140).apply { most = 5 }; val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
        val drawn = model.round
        model.cleared(100)
        model.pressed(drawn) { model.select(80) }; assertNull(model.picks)
        model.select(120); model.toggle(80); assertEquals(setOf(120), model.picks)
        mac.cleared = 100; model.lookAt("web"); model.only!!.refresh(api)
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val all = launch { assertNull(model.selectAll(api)) }
        while (mac.hold != null) kotlinx.coroutines.yield()
        mac.said.first { it.seq == 140 }.deleted = true; model.only!!.refresh(api)
        hold.complete(Unit); all.join()
        assertEquals(listOf(132, 134, 136, 138), model.chosen)
        model.askChosen(model.chosen, RoomDeedKind.Delete); assertEquals(0, model.asking!!.left)
    }

    /** The topic's page too has the names of then: read again, an answer from before let go. */
    @Test
    fun aTopicsPageIsReadAgainOnceNamesAreOthers() = runBlocking {
        val mac = Mac(40); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api)
        val topic = RoomTopicModel(model, 1); topic.load(api)
        assertEquals(listOf(1 to "you", 10 to "web", 20 to "web"), topic.messages!!.sortedBy { it.seq }.map { it.seq to it.from })
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val late = launch { topic.load(api, force = true) }
        while (mac.hold != null) kotlinx.coroutines.yield()
        mac.swap(says = false); model.refresh(api)
        assertNull(topic.messages)
        hold.complete(Unit); late.join()
        assertNull(topic.messages); assertNull(topic.error)
        topic.load(api)
        assertEquals(listOf("web-2", "web-2"), topic.messages!!.filter { it.seq > 1 }.map { it.from })
    }

    /** Review #4777: the first chosen was deleted elsewhere: from the next that is there, the deleted not counted. */
    @Test
    fun toHereGoesFromTheFirstChosenThatIsThere() = runBlocking {
        val mac = Mac(200); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
        model.select(2); model.toggle(80)
        mac.said.first { it.seq == 2 }.deleted = true
        model.readWhole(); model.refresh(api)
        assertEquals(listOf(80), model.chosen); assertEquals(80, model.firstPick)
        assertNull(model.selectTo(api, 90))
        assertEquals((80..90).toList(), model.chosen); assertEquals(80, model.firstPick)
        // None of them is there any more: nothing to go from.
        model.select(2); assertNull(model.picks); assertNull(model.selectTo(api, 90)); assertNull(model.picks)
    }

    /** Review #4795: pressed, and names others' before its turn comes: nothing is sent; after its answer: not its page's. */
    @Test
    fun whatWaitsItsTurnIsNotDoneOnceNamesAreOthers() = runBlocking {
        for (when_ in listOf("before", "after", "never")) {
            val mac = Mac(100); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
            val drawn = model.round
            var done: Boolean? = null
            val turn = CompletableDeferred<Unit>()
            val put = launch { turn.await(); done = model.run(api, drawn) { it.putRewindFiles("web", "r", true); if (when_ == "after") mac.swap(says = false) } }
            if (when_ == "before") { mac.swap(says = false); model.refresh(api) }
            turn.complete(Unit); put.join()
            assertEquals(if (when_ == "before") emptyList() else listOf("POST /rooms/r/seats/web/rewind/files {\"force\":true}"), mac.writes)
            assertEquals(when_ == "never", done)
            // 全选 and 选到这里 the same way.
            val asked = mac.asked.size
            assertEquals(if (when_ == "never") "x" else null, model.inTurn(drawn) { model.select(100); model.selectTo(api, 99); "x" })
            if (when_ != "never") { assertEquals(asked, mac.asked.size); assertNull(model.picks) }
        }
    }

    /** Review #4816 #4817, lead #4820: files go back only of the member and the time they were shown of. */
    @Test
    fun filesGoBackOnlyAsTheyWereShown() = runBlocking {
        val mac = Mac(100); val api = api(mac); mac.rewound = 7
        val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
        model.refresh(api)
        val drawn = model.round
        val shown = model.filesBack(api, drawn, "web")!!
        assertEquals(listOf("m-7"), shown.files.map { it.path }); assertEquals("A", shown.member); assertEquals(7L, shown.rewound)
        assertTrue(model.putFilesBack(api, drawn, "web", shown, false)); assertEquals(listOf(7L), mac.back)
        // Taken back again since: nothing is put back, its page goes, and why is said.
        mac.rewound = 8
        assertTrue(model.putFilesBack(api, drawn, "web", shown, true)); assertEquals(listOf(7L), mac.back)
        assertEquals(listOf("@web 又退回过一次，请重新预览"), told); assertNull(model.error)
        // The name another's, before the page has read of it: neither put back nor shown.
        val again = model.filesBack(api, drawn, "web")!!; assertEquals(8L, again.rewound)
        mac.swap(says = false)
        assertTrue(model.putFilesBack(api, drawn, "web", again, false)); assertNull(model.filesBack(api, drawn, "web"))
        assertEquals(listOf(7L), mac.back); assertEquals(3, told.size)
        // And once it has: nothing is asked. A no answer leaves the page, to be tried again.
        model.refresh(api); val asked = mac.asked.size
        assertNull(model.filesBack(api, drawn, "web")); assertFalse(model.putFilesBack(api, drawn, "web", again, false)); assertEquals(asked, mac.asked.size)
        mac.failing = true
        assertFalse(model.putFilesBack(api, model.round, "web", again, false)); assertEquals(3, told.size)
        // A service from before: neither is known, neither is sent.
        val before = Mac(10, old = true).apply { seats = """[{"handle":"web","terminal":"t1","joinedAt":1}]""" }; val oldApi = api(before)
        val page = RoomPageModel("r"); page.refresh(oldApi)
        assertTrue(page.putFilesBack(oldApi, page.round, "web", page.filesBack(oldApi, page.round, "web")!!, false))
        assertEquals(listOf("POST /rooms/r/seats/web/rewind/files {\"force\":false}"), before.writes)
    }

    /** Review #4851 ①: a card of a room kept from before: whose the name is first, and nothing while the Mac does not say. */
    @Test
    fun aKeptCardDoesNothingBeforeTheMacSaidWhoseItIs() = runBlocking {
        val before = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
        for (another in listOf(true, false)) {
            val dir = kotlin.io.path.createTempDirectory("kept").toFile()
            try {
                val mac = Mac(100); val api = api(mac); mac.seats = before
                api.cache = com.agentswitch.kit.storage.ResponseCache(dir)
                RoomPageModel("r").refresh(api)
                mac.seats = if (another) """[{"handle":"web","terminal":"t2","joinedAt":3,"member":"B"}]""" else """[{"handle":"web","terminal":"t1","joinedAt":1,"member":"A"}]"""
                val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
                mac.answers = 0; model.refresh(api)
                assertTrue(model.detail?.seat("web") != null); assertFalse(model.heard)
                val drawn = model.round
                assertNull(model.filesBack(api, drawn, "web"))
                assertFalse(model.run(api, drawn) { it.putRewindFiles("web", "r", true) })
                assertTrue(mac.asked.none { "/seats/" in it }); assertTrue(model.error != null)
                // It answers: the same one's are shown, with its number; another's are not.
                mac.answers = null
                val shown = model.filesBack(api, drawn, "web")
                if (another) {
                    assertNull(shown); assertEquals(1, told.size); assertTrue(mac.asked.none { "/seats/" in it })
                } else {
                    assertEquals("A", shown!!.member); assertTrue(mac.asked.any { it.endsWith("/seats/web/rewind/files?member=A") }); assertEquals(emptyList(), told)
                }
            } finally { dir.deleteRecursively() }
        }
    }

    /** Review #4853: the Mac updated while the page is open: what was asked by the name alone is not shown. */
    @Test
    fun aPreviewByTheNameAloneOfAnUpdatedMacIsNotShown() = runBlocking {
        val before = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
        for (now in listOf("same", "another", "offline")) {
            val mac = Mac(100); val api = api(mac); mac.seats = before
            val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
            model.refresh(api); val drawn = model.round
            assertTrue(model.heard); assertNull(model.detail?.seat("web")?.member)
            when (now) {
                "same" -> mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":1,"member":"A"}]"""
                "another" -> mac.seats = """[{"handle":"web","terminal":"t2","joinedAt":3,"member":"B"}]"""
                else -> mac.answers = 0
            }
            val shown = model.filesBack(api, drawn, "web")
            if (now == "same") {
                assertEquals("A", shown!!.member); assertEquals(7L, shown.rewound); assertEquals(emptyList(), told)
                assertEquals(listOf("", "member=A"), mac.asked.filter { "/rewind/files" in it }.map { it.substringAfter('?', "") })
            } else assertNull(shown, now)
            if (now == "another") assertEquals(1, told.size)
            if (now == "offline") { assertTrue(model.error != null); assertEquals(1, mac.asked.count { "/rewind/files" in it }) }
        }
    }

    /** Lead #4860: a card an older service opened: the room is read again before anything is put back. */
    @Test
    fun filesShownByAnOlderServiceGoBackOnlyOnceTheRoomIsReadAgain() = runBlocking {
        fun back(at: Int, terminal: String = "t1") = """[{"handle":"web","terminal":"$terminal","joinedAt":1,"rewound":{"at":$at,"why":"recall","seq":2,"marked":true}}]"""
        for (now in listOf("old", "same", "another", "another time", "another terminal", "offline", "again", "again, read", "again there", "moved")) for (force in listOf(false, true)) {
            val mac = Mac(100, old = true); val api = api(mac); mac.seats = back(7)
            val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
            model.refresh(api); val drawn = model.round
            val shown = model.filesBack(api, drawn, "web")!!
            assertEquals(listOf("m-7"), shown.files.map { it.path }); assertNull(shown.member); assertNull(shown.rewound)
            when (now) {
                // The same one, taken back again (review #4868): its own terminal is another then, and the files are others.
                "again", "again, read" -> { mac.seats = back(8, "t2"); mac.rewound = 8; if (now != "again") { model.readWhole(); model.refresh(api); assertEquals(drawn, model.round) } }
                "again there" -> { mac.seats = back(8); mac.rewound = 8 }
                "moved" -> mac.seats = back(7, "t2")
                "same" -> mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":1,"member":"A"}]"""
                "another" -> mac.seats = """[{"handle":"web","terminal":"t2","joinedAt":3,"member":"B"}]"""
                "another time" -> mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":3,"member":"B"}]"""
                "another terminal" -> mac.seats = """[{"handle":"web","terminal":"t2","joinedAt":1,"member":"B"}]"""
                "offline" -> mac.answers = 0
            }
            val over = model.putFilesBack(api, drawn, "web", shown, force)
            assertEquals(if (now == "old") listOf(7L) else emptyList(), mac.back, now)
            assertEquals(if (now == "old") 0 else 1, told.size, now)
            // Not read: the page stays, to be tried again.
            assertEquals(now != "offline", over, now)
        }
    }

    /** Review #4864: an answer sent before the name was another's, come while the room is read again, is not that read's. */
    @Test
    fun anEarlierReadsAnswerDoesNotStandForTheReadBeforeFilesGoBack() = runBlocking {
        for (whole in listOf(false, true)) {
            val mac = Mac(100); val api = api(mac); mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
            val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
            model.refresh(api); val drawn = model.round
            if (whole) model.readWhole()
            val poll = CompletableDeferred<Unit>(); mac.hold = poll
            val polling = launch { model.refresh(api) }
            while (mac.hold != null) kotlinx.coroutines.yield()
            mac.seats = """[{"handle":"web","terminal":"t2","joinedAt":3,"member":"B"}]"""
            val again = CompletableDeferred<Unit>(); mac.refusal = again
            var over: Boolean? = null
            val put = launch { over = model.putFilesBack(api, drawn, "web", com.agentswitch.kit.api.RewindPreview(listOf(com.agentswitch.kit.api.RewindFile("m-7"))), true) }
            while (mac.refusal != null) kotlinx.coroutines.yield()
            poll.complete(Unit); polling.join(); assertNull(over); assertTrue(model.heard)
            again.complete(Unit); put.join()
            assertEquals(false, over); assertEquals(emptyList(), mac.back); assertEquals(1, told.size)
        }
    }

    /** The same (#4873) as a preview is asked for: with the earlier read's answer alone it is not asked again, nor shown. */
    @Test
    fun anEarlierReadsAnswerDoesNotStandForTheReadBeforeAPreviewIsAskedAgain() = runBlocking {
        for (another in listOf(true, false)) for (whole in listOf(false, true)) {
            val mac = Mac(100); val api = api(mac); mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
            val model = RoomPageModel("r"); model.refresh(api); val drawn = model.round
            if (whole) model.readWhole()
            val poll = CompletableDeferred<Unit>(); mac.hold = poll
            val polling = launch { model.refresh(api) }
            while (mac.hold != null) kotlinx.coroutines.yield()
            mac.seats = if (another) """[{"handle":"web","terminal":"t2","joinedAt":3,"member":"B"}]""" else """[{"handle":"web","terminal":"t1","joinedAt":1,"member":"A"}]"""
            val again = CompletableDeferred<Unit>(); mac.refusal = again
            var shown: com.agentswitch.kit.api.RewindPreview? = null
            val look = launch { shown = model.filesBack(api, drawn, "web") }
            while (mac.refusal != null) kotlinx.coroutines.yield()
            poll.complete(Unit); polling.join(); again.complete(Unit); look.join()
            assertNull(shown); assertTrue(model.error != null)
            assertEquals(1, mac.asked.count { "/rewind/files" in it })
        }
    }

    /** Review #4851 ②: the no to a preview that comes once its card has closed is said all the same. */
    @Test
    fun aRefusedPreviewIsSaidThoughItsCardHasClosed() = runBlocking {
        val mac = Mac(100); val api = api(mac)
        val model = RoomPageModel("r"); val told = mutableListOf<String>(); model.tell = { told += it }
        model.refresh(api); val drawn = model.round
        mac.swap(says = false)
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val going = launch { assertNull(model.filesBack(api, drawn, "web")) }
        while (mac.hold != null) kotlinx.coroutines.yield()
        model.refresh(api); assertEquals(drawn + 1, model.round); assertEquals(emptyList(), told)
        hold.complete(Unit); going.join()
        assertEquals(listOf("@web 已经不是刚才那位成员，请重新打开"), told); assertNull(model.error)
    }

    /** Review #4793 ①: the first chosen deleted, then let go with the pages: it is not gone from again. */
    @Test
    fun aDeletedFirstChosenDoesNotComeBackOnceItsPageIsLetGo() = runBlocking {
        val mac = Mac(100); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
        model.select(2); model.toggle(80)
        mac.said.first { it.seq == 2 }.deleted = true
        model.readWhole(); model.refresh(api)
        assertEquals(setOf(80), model.picks)
        for (n in 101..400) mac.said += Said(n, "web")
        model.readWhole(); model.refresh(api)
        assertNull(model.message(2)); assertEquals(80, model.firstPick)
        assertNull(model.selectTo(api, 390))
        assertEquals("GET /rooms/r/messages/numbers?main=1&after=80&before=390", mac.numbers.last())
        assertEquals((80..390).toList(), model.chosen)
    }

    /** Review #4793 ②, lead #4794: whichever read says one chosen is deleted, numbers on their way are not taken. */
    @Test
    fun oneChosenIsDeletedWhileNumbersAreAskedFor() = runBlocking {
        for (read in listOf("room", "view", "topic")) for (all in listOf(false, true)) {
            val mac = Mac(100); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api)
            model.lookAt("web"); model.only!!.refresh(api); model.select(10); model.toggle(80)
            val hold = CompletableDeferred<Unit>(); mac.hold = hold
            val going = launch { assertNull(if (all) model.selectAll(api) else model.selectTo(api, 90)) }
            while (mac.hold != null) kotlinx.coroutines.yield()
            // #10 is in topic 1: the room's own talk does not have it.
            val gone = if (read == "room") 80 else 10
            mac.said.first { it.seq == gone }.deleted = true
            when (read) {
                "room" -> { model.readWhole(); model.refresh(api) }
                "view" -> model.only!!.refresh(api)
                else -> RoomTopicModel(model, 1).load(api)
            }
            assertFalse(model.gathering)
            hold.complete(Unit); going.join()
            assertEquals(setOf(10, 80) - gone, model.picks, "$read $all")
            // The last of them too: nothing is being chosen.
            mac.said.first { it.seq == 90 - gone }.deleted = true
            model.only!!.refresh(api)
            assertNull(model.picks)
        }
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

    /** User #4907: a deleted one is not in one member's view; gone at once whoever tells of it, from the chosen too. */
    @Test
    fun deletedOnesAreNotInOneMembersView() = runBlocking {
        for (noLive in listOf(false, true)) {
            val mac = Mac(500); mac.noLive = noLive; val api = api(mac)
            fun delete(seqs: Iterable<Int>) { for (m in mac.said) if (m.seq in seqs) m.deleted = true }
            delete(listOf(490, 492))
            val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api); model.lookAt("web"); val only = model.only!!
            only.refresh(api)
            assertTrue(only.messages.none { it.deleted }); assertEquals(if (noLive) 98 else 100, only.messages.size); assertFalse(only.atBeginning)
            // Told of by the view's own read: a service that leaves them out does not name it.
            model.select(500); model.toggle(20); model.toggle(488)
            delete(listOf(488)); only.refresh(api)
            assertNull(only.message(488)); assertEquals(setOf(500, 20), model.picks)
            // By the room's; the room's own talk keeps its place.
            delete(listOf(500)); model.readWhole(); model.refresh(api)
            assertNull(only.message(500)); assertEquals(setOf(20), model.picks); assertTrue(model.message(500)!!.deleted)
            // Back to the first, none missed and none twice.
            while (!only.atBeginning) only.older(api)
            assertEquals((2..498 step 2).toList() - listOf(488, 490, 492), only.messages.map { it.seq })
            // Read again: those before stay.
            only.refresh(api); assertEquals(246, only.messages.size)
        }
    }

    /** An older service's page of deleted ones alone is not "none", nor the first; on from the oldest that came. */
    @Test
    fun aPageOfDeletedOnesAloneIsReadPast() = runBlocking {
        for (old in listOf(false, true)) {
            val mac = Mac(1000, old = old); mac.noLive = true; val api = api(mac)
            // `web` says the even ones: the newest 250 of them deleted, and those from #202 to #400.
            for (m in mac.said) if (m.from == "web" && (m.seq > 500 || m.seq in 202..400)) m.deleted = true
            val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!
            mac.asked.clear(); only.refresh(api)
            assertEquals((402..500 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.atBeginning)
            assertEquals(listOf(null, 802, 602), mac.asked.map { Regex("before=(\\d+)").find(it)?.groupValues?.get(1)?.toInt() })
            only.older(api)
            assertEquals((2..200 step 2).toList() + (402..500 step 2), only.messages.map { it.seq })
            // Read again, the newest page all deleted: those before stay.
            only.refresh(api)
            assertEquals(150, only.messages.size)
        }
    }

    /** All of those read are deleted, and there are more before them. */
    @Test
    fun allThatWasReadDeletedIsReadOn() = runBlocking {
        for (noLive in listOf(false, true)) {
            val mac = Mac(400); mac.noLive = noLive; val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!; only.refresh(api)
            assertFalse(only.ranOut)
            for (m in mac.said) if (m.seq > 200 && m.from == "web") m.deleted = true
            model.readWhole(); model.refresh(api)
            assertTrue(only.ranOut); assertFalse(only.atBeginning)
            only.refresh(api)
            assertEquals((2..200 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.ranOut)
            for (m in mac.said) if (m.from == "web") m.deleted = true
            // An older service's newest page does not reach those: seen as the view is opened anew.
            if (noLive) { model.lookAt(null); model.lookAt("web") }
            val now = model.only!!
            now.refresh(api)
            assertEquals(emptyList(), now.messages); assertTrue(now.atBeginning); assertFalse(now.ranOut)
        }
    }

    /** Lead #4940: one deleted elsewhere, further up than the newest page: seen by the numbers of those that stand. */
    @Test
    fun oneFurtherUpDeletedElsewhereIsSeenByTheNumbers() = runBlocking {
        val mac = Mac(1000); val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api); model.askNumbers(api); model.lookAt("web"); val only = model.only!!
        only.check(api); assertEquals(emptyList(), mac.numbers.filter { "from=" in it })
        only.refresh(api); only.older(api); only.older(api)
        assertEquals(402, only.messages.first().seq)
        fun delete(vararg seqs: Int) { for (m in mac.said) if (m.seq in seqs) m.deleted = true }
        model.select(410); model.toggle(1000)
        delete(410); only.refresh(api); assertTrue(only.message(410) != null)
        only.check(api)
        assertNull(only.message(410)); assertEquals(setOf(1000), model.picks); assertEquals(299, only.messages.size)
        // Nothing gone: nothing changes. Another page read, and one said, while they are asked for: neither is taken for gone.
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val going = launch { only.check(api) }
        while (mac.hold != null) kotlinx.coroutines.yield()
        mac.said += Said(1002, "web"); only.older(api); only.refresh(api)
        hold.complete(Unit); going.join()
        assertEquals(400, only.messages.size); assertTrue(only.message(1002) != null && only.message(202) != null)
        // Not all the numbers are given: nothing is said of those before them.
        mac.most = 50; delete(300, 980); only.check(api)
        assertNull(only.message(980)); assertTrue(only.message(300) != null && only.message(850) != null)
        assertEquals(399, only.messages.size)
        // No answer: nothing goes. The name another's: left.
        mac.failing = true; only.check(api); assertEquals(399, only.messages.size); assertNull(only.error); mac.failing = false
        mac.swap(says = false); only.check(api); assertNull(model.only)
        // Without its number an older service is not asked.
        val before = Mac(100, old = true).apply { seats = """[{"handle":"web","terminal":"t1","joinedAt":1}]""" }; val oldApi = api(before)
        val page = RoomPageModel("r"); page.refresh(oldApi); page.lookAt("web"); page.only!!.refresh(oldApi)
        page.only!!.check(oldApi); assertEquals(emptyList(), before.numbers); assertEquals(50, page.only!!.messages.size)
    }

    /** Review #4944: many deleted elsewhere while the page is open (including with an older page in flight). */
    @Test
    fun manyDeletedElsewhereBringEarlierOnesAndDropAStaleOlderPage() = runBlocking {
        // Fewer than a page left: the earlier surviving ones join and the page knows it reached the start.
        run {
            val mac = Mac(500); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!
            only.refresh(api); assertFalse(only.atBeginning)
            for (m in mac.said) if (m.from == "web" && m.seq > 54) m.deleted = true
            only.refresh(api)
            assertEquals((2..54 step 2).toList(), only.messages.map { it.seq }); assertTrue(only.atBeginning)
        }
        // A middle page already loaded, many newer ones deleted, >= PAGE surviving: earlier ones fill in with no gap.
        run {
            val mac = Mac(800); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!
            only.refresh(api); only.older(api)
            assertEquals((402..800 step 2).toList(), only.messages.map { it.seq })
            for (m in mac.said) if (m.from == "web" && m.seq > 402) m.deleted = true
            only.refresh(api)
            assertEquals((204..402 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.atBeginning)
            while (!only.atBeginning) only.older(api)
            assertEquals((2..402 step 2).toList(), only.messages.map { it.seq })
        }
        // older() in flight when >= PAGE survive after heavy deletions: refresh moves oldest earlier (low < oldest),
        // so the stale older() response is dropped without resurrecting deleted messages or regressing oldest.
        run {
            val mac = Mac(800); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!
            only.refresh(api)
            assertEquals((602..800 step 2).toList(), only.messages.map { it.seq })
            val hold = CompletableDeferred<Unit>(); mac.hold = hold
            val late = launch { only.older(api) }
            while (mac.hold != null) kotlinx.coroutines.yield()
            // Snapshot #402..#600 is already in flight; delete #502..#800 (150 msgs) leaving 250 (>= PAGE).
            for (m in mac.said) if (m.from == "web" && m.seq >= 502) m.deleted = true
            only.refresh(api)
            assertEquals((302..500 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.atBeginning)
            hold.complete(Unit); late.join()
            assertEquals((302..500 step 2).toList(), only.messages.map { it.seq }); assertFalse(only.atBeginning)
            mac.asked.clear()
            while (!only.atBeginning) only.older(api)
            assertEquals(302, Regex("before=(\\d+)").find(mac.asked.first())?.groupValues?.get(1)?.toInt())
            assertEquals((2..500 step 2).toList(), only.messages.map { it.seq })
        }
        // Normal refresh (low >= oldest) does not cancel an in-flight older() page.
        run {
            val mac = Mac(800); val api = api(mac)
            val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!
            only.refresh(api)
            val hold = CompletableDeferred<Unit>(); mac.hold = hold
            val going = launch { only.older(api) }
            while (mac.hold != null) kotlinx.coroutines.yield()
            mac.said += Said(802, "web")
            only.refresh(api)
            hold.complete(Unit); going.join()
            assertEquals((402..802 step 2).toList(), only.messages.map { it.seq })
        }
    }

    /** An older service gives nothing of a name that was changed: its messages stand all the same. */
    @Test
    fun aChangedNameOfAnOlderServiceDeletesNothing() = runBlocking {
        val mac = Mac(100, old = true); val api = api(mac); mac.seats = """[{"handle":"web","terminal":"t1","joinedAt":1}]"""
        val model = RoomPageModel("r"); model.refresh(api); model.lookAt("web"); val only = model.only!!; only.refresh(api)
        mac.said.filter { it.from == "web" }.forEach { it.from = "site" }
        only.refresh(api)
        assertEquals(emptyList(), only.messages)
        model.lookAt(null); model.select(100)
        assertEquals(setOf(100), model.picks)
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
