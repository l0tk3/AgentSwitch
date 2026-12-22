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
    fun aClearedNumberIsNoLink() {
        val known = RoomRefs.Known(50, cleared = 40)
        assertFalse(known.has(40))
        assertTrue(known.has(41))
    }
}
