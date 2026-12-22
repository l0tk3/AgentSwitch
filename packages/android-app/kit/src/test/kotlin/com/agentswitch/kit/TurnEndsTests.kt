package com.agentswitch.kit

import com.agentswitch.kit.api.LiveRooms
import com.agentswitch.kit.api.TurnEnds
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** Which of `GET /live`'s ends are told as notifications (lead #4183, gap 2.4; iOS LiveResults, LiveEndNotice). */
class TurnEndsTests {
    private fun feed(vararg ends: String) =
        KitJson.decodeFromString(LiveRooms.serializer(), """{"rows":[],"rooms":[],"now":100000,"ended":[${ends.joinToString(",")}]}""")
    private fun end(id: String, at: Long, ok: Boolean = true, more: String = "") =
        """{"kind":"terminal","id":"$id","title":"api","line":"x","ok":$ok,"at":$at$more}"""
    private fun TurnEnds.told(vararg ends: String) = receive(feed(*ends)).map { it.id to it.ok }

    @Test
    fun eachEndIsToldOnceAsItWent() {
        val ends = TurnEnds()
        assertEquals(emptyList(), ends.told(end("a", 1_000)), "what is there at the first read is not news")
        assertEquals(listOf("b" to false), ends.told(end("b", 2_000, ok = false), end("a", 1_000)))
        assertEquals(emptyList(), ends.told(end("b", 2_000, ok = false)))
        assertEquals(listOf("a" to true, "c" to true), ends.told(end("c", 4_000), end("a", 3_000)), "the next turn, and another at once")
        // The Mac's clock to a fraction, no list from an older service.
        assertEquals(1, ends.receive(feed("""{"id":"a","ok":true,"at":5000.25}""")).size)
        assertEquals(emptyList(), KitJson.decodeFromString(LiveRooms.serializer(), """{"rooms":[],"now":1}""").ended)
    }

    @Test
    fun aRoomsTurnAndAnotherNodesAreNotTold() {
        val ends = TurnEnds()
        ends.told()
        assertEquals(emptyList(), ends.told(end("a", 1_000, ok = false, more = ""","byRoom":true"""), end("b", 1_000, more = ""","node":{"id":"n2"}""")))
    }

    @Test
    fun anEndTheMacKeepsBackIsWaitedFor() {
        val ends = TurnEnds()
        assertFalse(ends.waits(0))
        // Seen to come to rest; being looked at whether to try again: not among the ends yet.
        ends.rested(listOf("a"), now = 1_000)
        assertEquals(emptyList(), ends.told())
        assertTrue(ends.waits(6_000))
        assertEquals(listOf("a" to false), ends.told(end("a", 900, ok = false)))
        assertFalse(ends.waits(6_000))
        // One that never comes (a room's turn that went well is not said) is not waited for long.
        ends.rested(listOf("b"), now = 10_000)
        assertTrue(ends.waits(10_000 + TurnEnds.waitMs - 1))
        assertFalse(ends.waits(10_000 + TurnEnds.waitMs))
    }

    @Test
    fun aTerminalSeenAtWorkIsToldEvenAtTheFirstRead() {
        val ends = TurnEnds()
        ends.rested(listOf("a"), now = 1_000)
        assertEquals(listOf("a" to true), ends.told(end("a", 900), end("b", 800)))
    }
}
