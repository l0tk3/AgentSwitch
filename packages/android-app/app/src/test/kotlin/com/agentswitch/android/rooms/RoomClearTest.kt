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

/** A room cleared, and several messages done away with at once (user #4555, #4561). */
class RoomClearTest {
    private class Mac : HTTPTransport {
        val asked = mutableListOf<String>()
        var seqs: IntRange = 1..5
        var cleared: Int? = null
        /** The next answer waits for this, made as the request came. */
        var hold: CompletableDeferred<Unit>? = null
        var status = 200
        var reply = """{"ok":true}"""
        var lost = false
        var attention = """{"items":[]}"""

        var offline = false

        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            if (offline) throw APIError.Transport("offline", unsent = true)
            val uri = java.net.URI(request.url)
            val query = uri.rawQuery.orEmpty()
            asked += request.method + " " + uri.path + (request.body?.let { " " + String(it) } ?: "")
            val c = cleared?.let { ""","cleared":{"at":9,"seq":$it}""" } ?: ""
            val body = when {
                request.method != "GET" -> reply
                uri.path == "/rooms" -> """{"rooms":[{"id":"r","name":"dev","unread":2,"last":{"seq":${seqs.last},"from":"web","text":"m${seqs.last}"}$c}]}"""
                uri.path == "/rooms/topics" -> """{"topics":[{"room":"r","n":2},{"room":"r","n":12}]}"""
                uri.path == "/rooms/attention" -> attention
                else -> {
                    val after = Regex("after=(\\d+)").find(query)?.groupValues?.get(1)?.toInt() ?: 0
                    val before = Regex("before=(\\d+)").find(query)?.groupValues?.get(1)?.toInt() ?: Int.MAX_VALUE
                    val rows = seqs.filter { it > after && it < before }.joinToString(",") { """{"seq":$it,"from":"web","to":["you"],"text":"m$it","at":1}""" }
                    """{"room":{"id":"r","name":"dev","lastSeq":${seqs.last}$c},"messages":[$rows]}"""
                }
            }
            val code = if (request.method == "GET") 200 else status
            hold?.let { hold = null; it.await() }
            if (lost && request.method != "GET") throw APIError.Transport("timed out")
            return body.toByteArray() to HTTPResponse(code, mapOf("Content-Type" to "application/json", "ETag" to "E${asked.size}"))
        }

        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("no streams")
        val writes: List<String> get() = asked.filterNot { it.startsWith("GET") || "/read " in it }
    }

    private fun api(mac: Mac) = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)), transport = mac, token = "t")

    @Test
    fun clearedOnAnotherDeviceThePageEmptiesAndKeepsWhatIsWritten() = runBlocking {
        val mac = Mac(); val api = api(mac)
        var told: Int? = null
        val model = RoomPageModel("r", tellCleared = { told = it })
        model.refresh(api)
        model.draft = "写到一半"; model.replyTo = 4; model.jumpTo = 3; model.select(5); model.ask(listOf(model.message(2)!!))
        model.topicBox(2) {}.writing.text = "话题里的"
        mac.cleared = 5; mac.seqs = 6..7
        model.refresh(api)
        assertEquals(listOf(6, 7), model.allMessages.map { it.seq })
        assertEquals(listOf(6, 7), model.detail?.messages?.map { it.seq })
        assertEquals("写到一半", model.draft)
        assertNull(model.replyTo); assertNull(model.jumpTo); assertNull(model.picks); assertNull(model.asking)
        assertEquals("", model.topicBox(2) {}.writing.text)
        assertEquals(5, told)
        // The room begins again there: no page above is asked for.
        assertTrue(model.atBeginning)
        assertFalse(model.loadOlder(api))
        assertTrue(model.go(api, 3) is RoomPageModel.Went.Said)
    }

    @Test
    fun anAnswerFromBeforeTheClearingBringsNothingBack() = runBlocking {
        val mac = Mac(); val api = api(mac)
        var known: Int? = null
        val model = RoomPageModel("r", clearedElsewhere = { known })
        model.refresh(api)
        // A page above, asked for before, answered after.
        mac.seqs = 201..210
        val far = RoomPageModel("r", clearedElsewhere = { known })
        far.refresh(api)
        mac.seqs = 1..210
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val older = launch { far.loadOlder(api) }
        kotlinx.coroutines.yield()
        far.cleared(210)
        hold.complete(Unit); older.join()
        assertEquals(emptyList(), far.allMessages)
        // The room itself, read before the list told of the clearing.
        known = 210
        model.refresh(api)
        assertEquals(emptyList(), model.allMessages)
        assertEquals(emptyList(), model.detail?.messages)
    }

    @Test
    fun theListsLetGoOfItAndAnOlderAnswerIsNotTaken() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(CoroutineScope(Dispatchers.Unconfined + Job())) { api }
        val said = mutableListOf<String>(); store.notice = { said += it }
        store.refresh(api)
        assertEquals(listOf(2, 12), store.followed.map { it.n })
        store.outbox.demo(listOf(RoomOutgoing("a".repeat(32), "r", "t", topic = 2), RoomOutgoing("b".repeat(32), "r", "u", topic = 12), RoomOutgoing("c".repeat(32), "r", "v", replyTo = 2)))
        store.cleared("r", 5)
        assertEquals(listOf(12), store.followed.map { it.n })
        assertEquals(listOf("u", "v"), store.outbox.items.value.map { it.text })
        assertEquals(1, said.size)
        store.cleared("r", 5)
        assertEquals(1, said.size)
        val before = store.list
        store.refresh(api)
        assertTrue(before === store.list, "read before the clearing: not taken")
        mac.cleared = 5
        store.refresh(api)
        assertEquals(5, store.list?.rooms?.single()?.cleared?.seq)
        // Another Mac's room of the same number was not cleared.
        store.reset()
        assertNull(store.clearedUpTo("r"))
    }

    @Test
    fun aRecallGoesOnceAllTogetherAndNothingElseMeanwhile() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val deeds = RoomDeeds({ this }) { _, _ -> }
        val model = RoomPageModel("r"); model.refresh(api)
        mac.reply = """{"ok":true,"rewound":[{"handle":"web","ok":true},{"handle":"api","ok":false,"error":"没有记录"}]}"""
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        model.select(4); model.toggle(2)
        model.yes(deeds, api, RoomDeedKind.Recall, 2, 4)
        kotlinx.coroutines.yield()
        assertTrue(deeds.running("r"))
        assertFalse(deeds.start(api, "r", RoomDeedKind.Recall, listOf(2, 4)))
        assertFalse(deeds.start(api, "r", RoomDeedKind.Clear))
        hold.complete(Unit)
        while (deeds.running("r")) kotlinx.coroutines.delay(1)
        assertEquals(listOf("""POST /rooms/r/messages/delete {"seqs":[2,4],"rewind":true}"""), mac.writes)
        val deed = deeds.of("r")!!
        assertTrue(deed.done)
        assertEquals("已退回：@web\n这些成员没能退回：@api：没有记录", deed.says)
        // The Mac's own next answer says they are deleted; here the page's own mark, before it.
        mac.seqs = 6..6
        model.ended(deed, api)
        assertEquals(listOf(2, 4), model.allMessages.filter { it.deleted }.map { it.seq })
        assertNull(model.picks)
        // What it came to stays through the reads after it, until it is put away.
        model.refresh(api)
        assertTrue(deeds.of("r")!!.says != null)
        deeds.putAway("r")
        assertNull(deeds.of("r")!!.says)
    }

    @Test
    fun noAnswerIsNotSentAgainNorSaidToHaveFailed() = runBlocking {
        val mac = Mac().apply { lost = true }; val api = api(mac)
        val deeds = RoomDeeds({ this }) { _, _ -> }
        val model = RoomPageModel("r"); model.refresh(api)
        model.select(3)
        model.yes(deeds, api, RoomDeedKind.Recall, 3, 4)
        while (deeds.running("r")) kotlinx.coroutines.delay(1)
        assertEquals(1, mac.writes.size)
        assertTrue("没有收到确认" in deeds.of("r")!!.says!!)
        model.ended(deeds.of("r")!!, api)
        // Not marked by guess; still chosen, for the user to look and decide.
        assertTrue(model.allMessages.none { it.deleted })
        assertEquals(setOf(3, 4), model.picks)
    }

    @Test
    fun oneAloneGoesTheOldWayAndAnotherMacGetsNothing() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val deeds = RoomDeeds({ this }) { _, _ -> }
        var session = 0
        val model = RoomPageModel("r", session = { session }); model.refresh(api)
        model.yes(deeds, api, RoomDeedKind.Delete, 3)
        while (deeds.running("r")) kotlinx.coroutines.delay(1)
        assertEquals(listOf("DELETE /rooms/r/messages/3"), mac.writes)
        session = 1
        model.yes(deeds, api, RoomDeedKind.Clear)
        assertEquals(1, mac.writes.size)
        // One under way as the Mac changes says nothing of the next one's room.
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        deeds.start(api, "r", RoomDeedKind.Clear)
        kotlinx.coroutines.yield()
        deeds.reset(); hold.complete(Unit)
        kotlinx.coroutines.yield()
        assertNull(deeds.of("r"))
    }

    @Test
    fun aLateListOfWhatWaitsBringsBackNoQuestionThatIsGone() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(CoroutineScope(Dispatchers.Unconfined + Job())) { api }
        store.refreshAttention(api)
        store.cleared("r", 5)
        mac.attention = """{"items":[{"room":"r","kind":"question","seq":3,"handle":"web"},{"room":"r","kind":"blocked","task":1,"topic":2},{"room":"r","kind":"question","seq":6,"handle":"web"}]}"""
        // Neither listed nor told of; a stuck topic waits still, without the topic that is gone.
        val told = store.refreshAttention(api)
        assertEquals(listOf("blocked", "question"), store.attention!!.map { it.kind })
        assertEquals(listOf("blocked", "question"), told.map { it.kind })
        assertNull(store.attention!!.first().topic)
        assertEquals(6, store.attention!!.last().seq)
    }

    @Test
    fun anAnswerToWhatIsGoneIsRefusedOnceAndKeepsItsWords() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r", outbox = store.outbox, clearedElsewhere = { store.clearedUpTo("r") }); model.refresh(api)
        val says = "你回复的 #3 已随群消息一起清空。请去掉引用，写明 @谁 再发。"
        mac.status = 409; mac.reply = """{"error":"$says"}"""
        model.replyTo = 3; model.draft = "好，去吧"
        model.send(store, api)
        while (store.outbox.items.value.single().state == RoomOutgoing.State.Sending) kotlinx.coroutines.delay(1)
        kotlinx.coroutines.delay(30)
        val said = { mac.writes.filter { "/messages " in it } }
        assertEquals(1, said().size, "not sent again by itself")
        val one = store.outbox.items.value.single()
        assertEquals(says, one.why); assertEquals("好，去吧", one.text)
        // The list has not told of the clearing yet. Tapped: without the quote, by what the refusal said.
        assertNull(one.replyTo); assertNull(store.clearedUpTo("r"))
        store.outbox.retry(one.cid)
        while (said().size < 2 || store.outbox.items.value.single().state == RoomOutgoing.State.Sending) kotlinx.coroutines.delay(1)
        assertTrue("replyTo" in said()[0]); assertFalse("replyTo" in said()[1])
        // Or back in the box, after what is written there.
        model.draft = "@web"
        model.edit(store, store.outbox.items.value.single())
        assertEquals("@web\n好，去吧", model.draft)
        assertTrue(store.outbox.items.value.isEmpty())
        store.cleared("r", 5)
        // The list told of the clearing, the page has not read since: the quote does not go either.
        model.replyTo = 4; mac.asked.clear()
        model.send(store, api)
        while (said().isEmpty()) kotlinx.coroutines.delay(1)
        assertFalse("replyTo" in said().single())
        store.reset()
    }

    /** Review #4613: A's answer comes once B is shown. */
    @Test
    fun aClearingOnTheMacBeforeTouchesNothingOfThisOne() = runBlocking {
        val a = Mac().apply { cleared = 100; seqs = 101..102 }
        val old = api(a)
        var current = old
        var session = 0
        val store = RoomsStore(this) { current }
        val model = RoomPageModel("r", outbox = store.outbox, session = { session }, clearedElsewhere = { store.clearedUpTo("r") }, tellCleared = { store.cleared("r", it) })
        val topic = RoomTopicModel(model, 101)
        for (read in listOf<suspend () -> Unit>({ model.refresh(old) }, { topic.load(old, force = true) })) {
            session = 0; current = old
            val hold = CompletableDeferred<Unit>(); a.hold = hold
            val going = launch { read() }
            kotlinx.coroutines.yield()
            session = 1; current = api(Mac()); store.reset()
            store.outbox.demo(listOf(RoomOutgoing("a".repeat(32), "r", "B", topic = 2)))
            hold.complete(Unit); going.join()
            assertEquals(listOf("B"), store.outbox.items.value.map { it.text })
            assertNull(store.clearedUpTo("r"))
        }
        assertNull(model.detail); assertNull(topic.messages)
    }

    @Test
    fun aClearingTheListTellsOfWhileTheRoomIsReadStands() = runBlocking {
        val mac = Mac(); val api = api(mac)
        var known: Int? = null
        val model = RoomPageModel("r", clearedElsewhere = { known })
        val hold = CompletableDeferred<Unit>(); mac.hold = hold
        val read = launch { model.refresh(api) }
        kotlinx.coroutines.yield()
        known = 5
        hold.complete(Unit); read.join()
        assertEquals(emptyList(), model.allMessages)
    }

    @Test
    fun aTopicReadBeforeItWasClearedIsNotShown() = runBlocking {
        val mac = Mac(); val api = api(mac)
        var known: Int? = null
        val model = RoomPageModel("r", clearedElsewhere = { known })
        val topic = RoomTopicModel(model, 2)
        for (read in listOf<suspend () -> Unit>({ topic.load(api, force = true) }, { topic.bring(api, 4) })) {
            known = null
            val hold = CompletableDeferred<Unit>(); mac.hold = hold
            val going = launch { read() }
            kotlinx.coroutines.yield()
            known = 5
            hold.complete(Unit); going.join()
            assertNull(topic.messages)
        }
    }

    /** Asked, and yes. */
    private fun RoomPageModel.yes(deeds: RoomDeeds, api: AgentSwitchAPI, kind: RoomDeedKind, vararg seqs: Int) {
        if (kind == RoomDeedKind.Clear) askClear()
        else { select(null); select(seqs.first()); seqs.drop(1).forEach(::toggle); ask(picked, kind) }
        begin(deeds, api, asking!!, kind)
    }

    /** Review #4633: the box is still drawn as the list tells of a clearing, or the choice is another by the tap. */
    @Test
    fun aYesToWhatIsNoLongerSoSendsNothing() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r", clearedElsewhere = { store.clearedUpTo("r") })
        model.refresh(api)
        // Other messages chosen since.
        model.select(2); model.toggle(3); model.ask(model.picked, RoomDeedKind.Recall)
        val chosen = model.asking!!
        model.toggle(3)
        model.begin(store.deeds, api, chosen, RoomDeedKind.Recall)
        // Pressed under the ones drawn before, as many as now but others: nothing is asked (review #4647).
        model.toggle(3)
        val drawn = model.picked
        model.toggle(3); model.toggle(4)
        model.ask(drawn, RoomDeedKind.Recall)
        assertNull(model.asking)
        model.ask(model.picked, RoomDeedKind.Recall)
        assertEquals(listOf(2, 4), model.asking!!.messages.map { it.seq })
        // Cleared since, and the page not told yet: neither a clearing nor a deletion goes.
        model.select(null); model.askClear()
        val clear = model.asking!!
        model.ask(listOf(model.message(2)!!))
        val delete = model.asking!!
        store.cleared("r", 5); mac.seqs = 6..7
        model.begin(store.deeds, api, clear, RoomDeedKind.Clear)
        model.begin(store.deeds, api, delete, RoomDeedKind.Delete)
        kotlinx.coroutines.yield()
        assertNull(model.asking); assertFalse(store.deeds.running("r"))
        assertEquals(emptyList(), mac.writes)
        // Asked again, of what is there now: it goes.
        model.yes(store.deeds, api, RoomDeedKind.Clear)
        while (store.deeds.running("r")) kotlinx.coroutines.delay(1)
        assertEquals(1, mac.writes.size)
    }

    /** Lead #4640: cleared elsewhere while the yes was on its way: the service refuses, and what went goes here too. */
    @Test
    fun aClearingRefusedForAnotherSinceIsTakenNotSentAgain() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r", clearedElsewhere = { store.clearedUpTo("r") })
        model.refresh(api); store.refresh(api)
        mac.status = 409; mac.reply = """{"error":"这个群刚刚已经清空过，没有再清","cleared":{"at":9,"seq":5}}"""
        model.yes(store.deeds, api, RoomDeedKind.Clear)
        while (store.deeds.running("r")) kotlinx.coroutines.delay(1)
        assertEquals(listOf("""POST /rooms/r/clear {"after":0}"""), mac.writes)
        assertEquals(5, store.clearedUpTo("r")); assertNull(store.list?.rooms?.single()?.last)
        assertEquals("这个群刚刚已经清空过，没有再清", store.deeds.of("r")!!.says)
        mac.cleared = 5; mac.seqs = 6..7
        model.ended(store.deeds.of("r")!!, api)
        assertEquals(listOf(6, 7), model.allMessages.map { it.seq })
        assertEquals(1, mac.writes.size)
        // Asked again: with how far it is now. A refusal of another kind says nothing of a clearing.
        mac.reply = """{"error":"正在退回，等它完成再试"}"""
        model.yes(store.deeds, api, RoomDeedKind.Clear)
        while (store.deeds.running("r")) kotlinx.coroutines.delay(1)
        assertEquals("""POST /rooms/r/clear {"after":5}""", mac.writes.last())
        assertEquals(5, store.clearedUpTo("r")); assertTrue("正在退回" in store.deeds.of("r")!!.says!!)
    }

    /** Review #4651: only a clearing's own 409 says that the room was cleared. */
    @Test
    fun anotherErrorIsNotTakenForAClearing() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r", clearedElsewhere = { store.clearedUpTo("r") })
        model.refresh(api)
        mac.reply = """{"error":"x","cleared":{"at":9,"seq":5}}"""
        for ((status, kind) in listOf(500 to RoomDeedKind.Clear, 400 to RoomDeedKind.Clear, 409 to RoomDeedKind.Delete)) {
            mac.status = status
            model.yes(store.deeds, api, kind, 2, 3)
            while (store.deeds.running("r")) kotlinx.coroutines.delay(1)
            assertNull(store.clearedUpTo("r"), "$status $kind")
            assertTrue(store.deeds.of("r")!!.says != "x")
            assertEquals(5, model.allMessages.size)
        }
    }

    /** Review #4633: a picture asked for before is of before, in that room only; and a notification is of its own Mac. */
    @Test
    fun picturesAndNotificationsGoWithTheirOwnRoomOnly() {
        val eras = PictureEras()
        val r = eras.of("r"); val other = eras.of("other")
        eras.cleared("r")
        assertTrue(eras.of("r") != r); assertEquals(other, eras.of("other"))
        eras.anotherMac()
        assertTrue(eras.of("other") != other)
        fun goes(mac: String?, room: String?, seq: Int) = com.agentswitch.android.platform.Notifier.quotes(mac, room, seq, "B", "r", 5)
        assertTrue(goes("B", "r", 5))
        assertFalse(goes("A", "r", 5)); assertFalse(goes("B", "r", 6)); assertFalse(goes("B", "other", 5)); assertFalse(goes(null, null, 1))
    }

    /** Review #4632: the app started again, and a room says it was cleared before the list is read. */
    @Test
    fun aClearingKnownBeforeTheListReachesTheWidget() = runBlocking {
        for (kept in listOf(true, false)) {
            val tmp = kotlin.io.path.createTempDirectory().toFile()
            try {
                val mac = Mac()
                val api = api(mac).apply { if (kept) cache = com.agentswitch.kit.storage.ResponseCache.forMac(tmp, "deviceA") }
                var widget: com.agentswitch.kit.api.RoomList? = null
                RoomsStore(this) { api }.apply { onList = { widget = it } }.refresh(api)
                assertEquals("m5", widget?.rooms?.single()?.last?.text)
                val after = RoomsStore(this) { api }.apply { onList = { widget = it } }
                after.cleared("r", 5)
                assertNull(after.list)
                // The room stays in it when the list is kept, without its last words; else there is nothing to show.
                assertEquals(if (kept) listOf("r") else null, widget?.rooms?.map { it.id })
                assertNull(widget?.rooms?.single()?.last)
            } finally { tmp.deleteRecursively() }
        }
    }

    /** Review #4632: only the refusal that names the quote lets go of it. */
    @Test
    fun anotherRefusalKeepsTheQuote() = runBlocking {
        val mac = Mac(); val api = api(mac)
        val store = RoomsStore(this) { api }
        val model = RoomPageModel("r", outbox = store.outbox, clearedElsewhere = { store.clearedUpTo("r") })
        model.refresh(api)
        mac.status = 409
        for (says in listOf("正在退回，等它完成再试", "你回复的 #30 已随群消息一起清空。请去掉引用，写明 @谁 再发。")) {
            mac.reply = """{"error":"$says"}"""
            model.replyTo = 3; model.draft = "好"
            model.send(store, api)
            while (store.outbox.items.value.last().state == RoomOutgoing.State.Sending) kotlinx.coroutines.delay(1)
            assertEquals(says, store.outbox.items.value.last().why)
            assertEquals(3, store.outbox.items.value.last().replyTo)
        }
        store.reset()
    }

    /** Review #4615: cleared, then no network, then the app started again. */
    @Test
    fun whatWasClearedIsNotOnTheDiskAnyMore() = runBlocking {
        val tmp = kotlin.io.path.createTempDirectory().toFile()
        try {
            val mac = Mac()
            fun client() = api(mac).apply { cache = com.agentswitch.kit.storage.ResponseCache.forMac(tmp, "deviceA") }
            val api = client()
            val store = RoomsStore(this) { api }
            var widget: com.agentswitch.kit.api.RoomList? = null; store.onList = { widget = it }
            var told: Pair<String, Int>? = null; store.onCleared = { r, n -> told = r to n }
            store.refresh(api)
            val model = RoomPageModel("r", clearedElsewhere = { store.clearedUpTo("r") }); model.refresh(api)
            assertEquals(5, model.allMessages.size)
            fun onDisk() = tmp.walk().filter { it.isFile }.joinToString("\n") { it.readText() }
            assertTrue("m5" in onDisk())
            assertFalse("\"topics\"" in onDisk(), "the followed topics are not kept")
            mac.reply = """{"ok":true,"cleared":{"at":9,"seq":5}}"""
            model.yes(store.deeds, api, RoomDeedKind.Clear)
            while (store.deeds.running("r")) kotlinx.coroutines.delay(1)
            // At the answer itself: the disk, the widget and what is shown elsewhere.
            assertFalse("m5" in onDisk())
            assertNull(store.list!!.rooms.single().last); assertNull(widget!!.rooms.single().last)
            assertEquals("r" to 5, told)
            mac.offline = true
            val reopened = client()
            val next = RoomsStore(this) { reopened }
            next.refresh(reopened)
            assertEquals("dev", next.list!!.rooms.single().name)
            val page = RoomPageModel("r", clearedElsewhere = { next.clearedUpTo("r") }); page.refresh(reopened)
            assertEquals(emptyList(), page.allMessages)
        } finally { tmp.deleteRecursively() }
    }

    @Test
    fun noMoreThanTheServiceTakes() = runBlocking {
        val mac = Mac().apply { seqs = 1..201 }; val api = api(mac)
        val model = RoomPageModel("r"); model.refresh(api)
        model.select(1)
        for (n in 2..200) assertTrue(model.toggle(n))
        assertFalse(model.toggle(201))
        assertTrue(model.toggle(5)); assertTrue(model.toggle(201))
        assertEquals(200, model.picked.size)
    }
}
