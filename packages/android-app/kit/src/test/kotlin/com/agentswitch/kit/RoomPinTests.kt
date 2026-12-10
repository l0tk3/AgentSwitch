package com.agentswitch.kit

import com.agentswitch.kit.api.RoomDetail
import com.agentswitch.kit.api.RoomList
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** A channel pinned to the top of the list (user #371): `pinnedAt` where the service sends it, in the order it sends. */
class RoomPinTests {
    @Test
    fun pinnedAtIsReadWhereItIsAndTheOrderIsKept() {
        val list = KitJson.decodeFromString(RoomList.serializer(), """{"rooms":[{"id":"d","desk":true},{"id":"b","name":"文档","pinnedAt":1800000900000},{"id":"a","name":"登录","pinnedAt":1800000600000},{"id":"c","name":"杂项"}]}""")
        assertEquals(listOf("d", "b", "a", "c"), list.rooms.map { it.id })
        assertEquals(1_800_000_900_000L, list.rooms[1].pinnedAt)
        assertTrue(list.rooms[2].pinned)
        assertNull(list.rooms[3].pinnedAt)
        assertFalse(list.rooms[3].pinned)
        val detail = KitJson.decodeFromString(RoomDetail.serializer(), """{"room":{"id":"a","pinnedAt":1800000600000}}""")
        assertEquals(1_800_000_600_000L, detail.room.pinnedAt)
        assertNull(KitJson.decodeFromString(RoomDetail.serializer(), """{"room":{"id":"c"}}""").room.pinnedAt)
    }
}
