package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Clear Messages and several messages at once (user #4555, #4561). */
class RoomClearTests {
    private fun detail(json: String): RoomDetail = KitJson.decodeFromString(RoomDetail.serializer(), json)

    private val room = """{"room":{"id":"r","name":"周末小组","lastSeq":9},
        "seats":[{"handle":"you","kind":"user"},{"handle":"web","kind":"session"},{"handle":"api","kind":"session"},{"handle":"old","kind":"session","left":5}],
        "messages":[{"seq":3,"from":"you","to":["web","api"],"text":"a"},{"seq":4,"from":"web","to":["you"],"text":"b"},{"seq":5,"from":"old","to":["you"],"text":"c"},{"seq":8,"from":"you","text":"d"}],
        "receipts":{"3":{"web":"delivered","api":"queued"},"8":{"web":"sent"}},"reads":{"5":["api"]},
        "topics":{"3":{"replies":1},"8":{"replies":2}},
        "tasks":[{"n":1,"title":"x","state":"done","topic":3},{"n":2,"title":"y","topic":8}]}"""

    @Test
    fun readFromTheServiceAndLeftOutByAnOlderOne() {
        assertNull(detail(room).room.cleared)
        assertEquals(RoomCleared(17, 40), detail("""{"room":{"id":"r","cleared":{"at":17,"seq":40}}}""").room.cleared)
        assertEquals(40, KitJson.decodeFromString(RoomSummary.serializer(), """{"id":"r","cleared":{"at":17,"seq":40}}""").cleared?.seq)
    }

    @Test
    fun whatWasSaidGoesAndTheRestStays() {
        val left = detail(room).clearedUpTo(5)
        assertEquals(listOf(8), left.messages.map { it.seq })
        assertEquals(setOf(8), left.topics.keys)
        assertEquals(setOf(8), left.receipts.keys)
        assertEquals(emptyMap(), left.reads)
        assertEquals(4, left.seats.size)
        // A done task stays on the board, with no topic to open.
        assertEquals(listOf(null, 8), left.tasks.map { it.topic })
        assertEquals(5, left.room.cleared?.seq)
        // Never back to an earlier one.
        assertEquals(5, left.clearedUpTo(2).room.cleared?.seq)
    }

    @Test
    fun whoGoesBackAsTheServiceDecides() {
        val d = detail(room)
        val by = d.messages.associateBy { it.seq }
        // One still on its way to `api` is withdrawn: only `web`, which had it, goes back.
        assertEquals(listOf("web"), RoomPicks.takenBack(d, listOf(by[3]!!)))
        // Its sender; one that read it by itself; not one that has left.
        assertEquals(listOf("web", "api"), RoomPicks.takenBack(d, listOf(by[4]!!, by[5]!!)))
        assertEquals(emptyList(), RoomPicks.takenBack(d, listOf(by[8]!!, by[3]!!.asDeleted())))
        assertTrue("@web、@api" in RoomPicks.asks(RoomDeedKind.Recall, 2, listOf("web", "api")))
        // The others are spoken of only while 全选 stands as it was given (lead #4811).
        assertTrue("更早的 1 条没有选上，这次不会删" in RoomPicks.asks(RoomDeedKind.Delete, 5000, emptyList(), left = 1))
        assertTrue("没有选上" !in RoomPicks.asks(RoomDeedKind.Tell, 5000, emptyList()))
    }

    @Test
    fun anOlderServiceIsToldFromARefusalAndFromNoAnswer() {
        val old = "没有清空：这个群所在那台 Mac 的服务版本较旧，请先更新"
        assertEquals(old, RoomDeedKind.Clear.why(APIError.Http(404, "")))
        assertEquals(old, RoomDeedKind.Clear.why(APIError.Http(404, "not found")))
        assertEquals("没有清空：正在退回，等它完成再试", RoomDeedKind.Clear.why(APIError.Http(409, "正在退回，等它完成再试")))
        assertEquals("没有删除：没有 #4 这条消息", RoomDeedKind.Delete.why(APIError.Http(404, "没有 #4 这条消息")))
        assertTrue("没有收到确认" in RoomDeedKind.Recall.why(APIError.Transport("timeout")))
        assertTrue("没有收到确认" in RoomDeedKind.Clear.why(APIError.Http(502, "node")))
        assertFalse("没有收到确认" in RoomDeedKind.Recall.why(APIError.Transport("refused", unsent = true)))
    }

    @Test
    fun oneReadUnaskedMayBeRecalled() {
        val m = listOf(RoomMessage(1, "you"), RoomMessage(2, "you"))
        val d = RoomDetail(RoomInfo("r"), listOf(RoomSeat("web")), m, reads = mapOf("1" to listOf("web")))
        val back = RoomPicks.takenBack(d, m)
        assertEquals(listOf("web"), back)
        assertTrue(RoomPicks.offers(RoomDeedKind.Recall, m, back))
        assertFalse(RoomPicks.offers(RoomDeedKind.Recall, m, emptyList()))
        // Who could not be is named with why, and no more is said of them (one that sent it is not told).
        assertEquals("这些成员没能退回：@web：没有记录", RoomRecalled(missed = listOf(RoomRecallMiss("web", "没有记录"))).says)
    }

    @Test
    fun theDiskTakesNothingFromBeforeAClearing() {
        val tmp = kotlin.io.path.createTempDirectory().toFile()
        try {
            fun cache(mac: String = "a") = com.agentswitch.kit.storage.ResponseCache.forMac(tmp, mac)
            fun list(more: String) = """{"rooms":[{"id":"r","name":"dev","later":7$more},{"id":"s","last":{"seq":3,"text":"other"}}]}""".toByteArray()
            val old = ""","unread":2,"last":{"seq":5,"text":"secret"}"""
            val room = """{"room":{"id":"r"},"messages":[{"seq":5,"text":"secret"}]}""".toByteArray()
            for (mac in listOf("a", "b")) { cache(mac).save(list(old), listOf("rooms")); cache(mac).save(room, listOf("rooms", "r")) }
            cache().cleared("r", 5)
            fun kept(mac: String = "a") = String(cache(mac).load(listOf("rooms"))!!.first)
            // Twice: what was there, and the same come late, after a restart (another instance).
            repeat(2) {
                assertNull(cache().load(listOf("rooms", "r")))
                assertFalse("secret" in kept()); assertFalse("unread" in kept())
                assertTrue("other" in kept() && "later" in kept(), "the rest as the Mac sent it")
                cache().save(list(old), listOf("rooms")); cache().save(room, listOf("rooms", "r"))
            }
            // The topics are no room: not kept, and what a version before kept of them goes.
            for (n in listOf("topics", "settings", "models", "attention", "search", "avatars")) assertFalse(com.agentswitch.kit.storage.ResponseCache.keeps(listOf("rooms", n), emptyList()), n)
            assertTrue(com.agentswitch.kit.storage.ResponseCache.keeps(listOf("rooms", "r"), emptyList()))
            for (then in listOf({ cache().save(list(""), listOf("rooms")) }, { cache().cleared("r", 5) })) {
                cache().save("secret topic".toByteArray(), listOf("rooms", "topics"))
                then()
                assertTrue(tmp.walk().none { it.isFile && "secret topic" in it.readText() })
            }
            // Never back to a lower one; what is said since is kept; another Mac's room of the same number is its own.
            cache().cleared("r", 2); cache().save(room, listOf("rooms", "r"))
            assertNull(cache().load(listOf("rooms", "r")))
            cache().save("""{"room":{"id":"r","cleared":{"at":1,"seq":5}},"messages":[{"seq":6,"text":"new"}]}""".toByteArray(), listOf("rooms", "r"))
            cache().save(list(""","cleared":{"at":1,"seq":5},"last":{"seq":6,"text":"new"}"""), listOf("rooms"))
            assertTrue("new" in String(cache().load(listOf("rooms", "r"))!!.first) && "new" in kept())
            assertTrue("secret" in kept("b") && cache("b").load(listOf("rooms", "r")) != null)
        } finally { tmp.deleteRecursively() }
    }

    @Test
    fun aClearedNumberIsNoLink() {
        val known = RoomRefs.Known(50, cleared = 40)
        assertFalse(known.has(40))
        assertTrue(known.has(41))
    }

    /** 选到这里 (user #4742): once the first chosen is out of sight, for the message at the edge away from it. */
    @Test
    fun toHereIsOfferedAwayFromTheFirstChosen() {
        val picks = com.agentswitch.kit.api.RoomPicks
        assertNull(picks.reach(null, listOf(1, 2), listOf(1, 2), emptySet()))
        assertNull(picks.reach(5, listOf(4, 5, 6), listOf(4, 5, 6), setOf(5)))
        assertEquals(com.agentswitch.kit.api.RoomPicks.Reach(2, up = true), picks.reach(9, listOf(1, 2, 3), listOf(2, 3), setOf(9)))
        assertEquals(com.agentswitch.kit.api.RoomPicks.Reach(8, up = false), picks.reach(1, listOf(7, 8, 9), listOf(7, 8), setOf(1)))
        assertNull(picks.reach(9, listOf(1, 2, 3), listOf(2, 3), setOf(9, 2)))
        assertNull(picks.reach(9, listOf(1), emptyList(), setOf(9)))
        assertTrue("更早的 1000 条没有选上" in picks.asks(com.agentswitch.kit.api.RoomDeedKind.Delete, 5000, emptyList(), left = 1000))
        assertFalse("没有选上" in picks.asks(com.agentswitch.kit.api.RoomDeedKind.Delete, 5000, emptyList(), left = 0))
        assertTrue("其中 3 条没加载到手机上" in picks.asks(com.agentswitch.kit.api.RoomDeedKind.Recall, 5, listOf("web"), unread = 3))
    }

    /** Local `agy` seats rewind in place, while `grok` and cross-node remote seats stay excluded (`#6813`, `#6834`, `7ef5e052`). */
    @Test
    fun recallAllowsLocalAgyAndExcludesGrokAndRemoteSeats() {
        val agy = RoomSeat(handle = "agy", terminal = "t-a", card = com.agentswitch.kit.api.SeatCard(agent = "agy"))
        val agyRemote = RoomSeat(handle = "agy-remote", terminal = "t-r", nodeId = "peer-b", from = "Mac B", card = com.agentswitch.kit.api.SeatCard(agent = "agy", node = "Mac B"))
        val grok = RoomSeat(handle = "grok", terminal = "t-g", card = com.agentswitch.kit.api.SeatCard(agent = "grok"))
        val claude = RoomSeat(handle = "claude", terminal = "t-c", card = com.agentswitch.kit.api.SeatCard(agent = "claude-code"))

        assertTrue(RoomPicks.canRewind(agy))
        assertFalse(RoomPicks.canRewind(grok))
        assertTrue(agyRemote.isRemote)
        assertFalse(RoomPicks.canRewind(agyRemote))
        assertTrue(RoomPicks.canRewind(claude))

        // Local agy alone offers Recall and is included in takenBack.
        val mAgy = RoomMessage(seq = 1, from = "agy", to = listOf("you"))
        val dLocalAgy = RoomDetail(RoomInfo("r1"), listOf(agy), listOf(mAgy))
        val agyBack = RoomPicks.takenBack(dLocalAgy, listOf(mAgy))
        assertEquals(listOf("agy"), agyBack)
        assertTrue(RoomPicks.offers(RoomDeedKind.Recall, listOf(mAgy), agyBack))

        // Local grok alone does not offer Recall.
        val mGrok = RoomMessage(seq = 2, from = "grok", to = listOf("you"))
        val dGrok = RoomDetail(RoomInfo("r2"), listOf(grok), listOf(mGrok))
        val grokBack = RoomPicks.takenBack(dGrok, listOf(mGrok))
        assertEquals(emptyList(), grokBack)
        assertFalse(RoomPicks.offers(RoomDeedKind.Recall, listOf(mGrok), grokBack))

        // Remote agy alone omits Recall and is excluded from takenBack.
        val mRemote = RoomMessage(seq = 3, from = "you", to = listOf("agy-remote"))
        val dRemote = RoomDetail(RoomInfo("r3"), listOf(agyRemote), listOf(mRemote))
        val remoteBack = RoomPicks.takenBack(dRemote, listOf(mRemote))
        assertEquals(emptyList(), remoteBack)
        assertFalse(RoomPicks.offers(RoomDeedKind.Recall, listOf(mRemote), remoteBack))

        // Mixed local agy + remote agy + local grok + local claude rewinds ONLY local agy & local claude.
        val mAll = RoomMessage(seq = 4, from = "you", to = listOf("agy", "agy-remote", "grok", "claude"))
        val dMixed = RoomDetail(RoomInfo("r4"), listOf(agy, agyRemote, grok, claude), listOf(mAll))
        val mixedBack = RoomPicks.takenBack(dMixed, listOf(mAll))
        assertEquals(listOf("agy", "claude"), mixedBack)
        assertTrue(RoomPicks.offers(RoomDeedKind.Recall, listOf(mAll), mixedBack))
        assertFalse("@agy-remote" in RoomPicks.asks(RoomDeedKind.Recall, 1, mixedBack))
        assertFalse("@grok" in RoomPicks.asks(RoomDeedKind.Recall, 1, mixedBack))
    }
}
