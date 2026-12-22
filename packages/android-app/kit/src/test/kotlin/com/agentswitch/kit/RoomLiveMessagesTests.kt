package com.agentswitch.kit

import com.agentswitch.kit.api.LiveRooms
import com.agentswitch.kit.api.RoomLiveMessages
import com.agentswitch.kit.api.notice
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class RoomLiveMessagesTests {
    private fun feed(now: Long, vararg rooms: LiveRooms.Room) = LiveRooms(rooms.toList(), now = now)
    private fun room(id: String, seq: Int, toYou: Boolean = true, at: Long = 0, name: String = "登录") =
        LiveRooms.Room(id, name, LiveRooms.Last(seq, "daemon", "好了", at, toYou))

    @Test
    fun aMessageForTheUserIsToldOnceAndNotAtTheFirstRead() {
        val said = RoomLiveMessages()
        // The first read: what is there is not news, even for the user.
        assertTrue(said.receive(feed(1_000, room("a", 3)), watching = null).isEmpty())
        // A newer one for the user: told, once.
        assertEquals(listOf("a"), said.receive(feed(2_000, room("a", 4)), watching = null).map { it.id })
        assertTrue(said.receive(feed(3_000, room("a", 4)), watching = null).isEmpty())
        // Not for the user: not told, and seen.
        assertTrue(said.receive(feed(4_000, room("a", 5, toYou = false)), watching = null).isEmpty())
        // In the room on screen: not told.
        assertTrue(said.receive(feed(5_000, room("a", 6)), watching = "a").isEmpty())
        assertTrue(said.receive(feed(6_000, room("a", 6)), watching = null).isEmpty())
        // Two rooms at once: both told.
        assertEquals(listOf("a", "b"), said.receive(feed(7_000, room("a", 7), room("b", 2, at = 6_500)), watching = null).map { it.id })
    }

    @Test
    fun aRoomSeenFirstLaterSaysOnlyWhatWasJustSaid() {
        val said = RoomLiveMessages()
        said.receive(feed(1_000), watching = null)
        assertTrue(said.receive(feed(100_000, room("old", 9, at = 1_000)), watching = null).isEmpty())
        assertEquals(1, said.receive(feed(100_000, room("new", 2, at = 95_000)), watching = null).size)
        // Another Mac: nothing seen, the first read again not news.
        said.reset()
        assertTrue(said.receive(feed(200_000, room("new", 3, at = 199_000)), watching = null).isEmpty())
    }

    @Test
    fun theLiveFeedsRoomsAreReadAndAnotherNodesLeft() {
        val f = KitJson.decodeFromString(LiveRooms.serializer(), """{"rows":[],"now":5000,"rooms":[
            {"id":"a","name":"登录","unread":1,"forYou":true,"last":{"seq":4,"from":"daemon","text":"好了","at":4000,"toYou":true,"face":null,"avatar":null},"faces":[]},
            {"id":"b","name":"别处","node":{"id":"n1","name":"Mini"},"last":{"seq":2,"from":"web","text":"x","at":4000,"toYou":true}},
            {"id":"c","name":"空","last":null}]}""")
        assertEquals(listOf("a", "c"), f.ownRooms.map { it.id })
        assertEquals("@daemon：好了", f.rooms[0].last!!.notice())
        val said = RoomLiveMessages()
        said.receive(f.copy(rooms = emptyList()), watching = null)
        assertEquals(listOf("a"), said.receive(f, watching = null).map { it.id })
    }
}
