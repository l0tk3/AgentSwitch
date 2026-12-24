package com.agentswitch.android.rooms

import com.agentswitch.kit.api.RoomAttentionItem
import com.agentswitch.kit.api.RoomSummary
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class RoomsMentionsFoldTest {

    @Test
    fun mentionsOfPlacesUrgentItemsFirstStably() {
        val items = listOf(
            RoomAttentionItem(room = "r1", roomName = "Alpha", kind = "question", handle = "a", seq = 1, text = "q1"),
            RoomAttentionItem(room = "r1", roomName = "Alpha", kind = "blocked", handle = "b", task = 2, text = "b1"),
            RoomAttentionItem(room = "r2", roomName = "Beta", kind = "question", handle = "c", seq = 3, text = "q2"),
            RoomAttentionItem(room = "r2", roomName = "Beta", kind = "permission", handle = "d", text = "p1"),
        )
        val rooms = listOf(
            RoomSummary(id = "r3", name = "Gamma", unread = 2, forYou = true, last = RoomSummary.Last(seq = 4, from = "e", text = "hi")),
        )

        val ordered = mentionsOf(items, rooms)
        assertEquals(listOf("blocked", "permission", "question", "question", null), ordered.map { it.item?.kind })
        assertEquals(listOf(true, true, false, false, false), ordered.map { it.urgent })
    }

    @Test
    fun sliceMentionsShowsAllWithoutToggleAtOrBelowLimit() {
        val list = (1..3).map { Mention("m$it", "r$it", "Room $it", "line $it", urgent = it == 1, item = null) }
        val slice = sliceMentions(list, expanded = false)
        assertEquals(list, slice.shown)
        assertEquals(0, slice.hiddenCount)
        assertNull(slice.toggleLabel)
    }

    @Test
    fun sliceMentionsFoldsPastLimitAndExpandsToShowLess() {
        val list = (1..5).map { Mention("m$it", "r$it", "Room $it", "line $it", urgent = it <= 2, item = null) }

        val collapsed = sliceMentions(list, expanded = false)
        assertEquals(list.take(3), collapsed.shown)
        assertEquals(2, collapsed.hiddenCount)
        assertEquals("Show 2 More", collapsed.toggleLabel)

        val expanded = sliceMentions(list, expanded = true)
        assertEquals(list, expanded.shown)
        assertEquals(0, expanded.hiddenCount)
        assertEquals("Show Less", expanded.toggleLabel)
    }
}
