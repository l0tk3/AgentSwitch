package com.agentswitch.kit

import com.agentswitch.kit.api.RoomMessage
import com.agentswitch.kit.api.RoomPictureSet
import com.agentswitch.kit.api.RoomTextFiles
import kotlin.test.Test
import kotlin.test.assertEquals

/** What the picture viewer pages through (the iPhone's tests of `RoomPictureSet`, the same cases). */
class RoomPictureSetTests {
    private val none = { _: String -> null }

    @Test
    fun theRoomsPicturesInTheOrderSent() {
        val messages = listOf(
            RoomMessage(seq = 1, from = "alpha", at = 1000, files = listOf("/f/a.png", "/f/notes.md")),
            RoomMessage(seq = 2, from = "beta", at = 2000, files = listOf("/f/gone.png")).asDeleted(),
            RoomMessage(seq = 3, from = "you", at = 3000, files = listOf("/f/c.JPG", "/f/a.png")),
            RoomMessage(seq = 4, from = "gamma", at = 4000, files = listOf("/f/d.heic")),
        )
        val set = RoomPictureSet.of(messages, "/f/c.JPG", messages[2], none)
        assertEquals(listOf("/f/a.png", "/f/c.JPG", "/f/d.heic"), set.items.map { it.path })
        assertEquals(listOf(1, 3, 4), set.items.map { it.seq })
        assertEquals(1, set.start)
        // Sent again: one page, where it first was, said as the one tapped.
        val again = RoomPictureSet.of(messages, "/f/a.png", messages[2], none)
        assertEquals(3, again.items.size)
        assertEquals(0, again.start)
        assertEquals("you" to 3000L, again.items[0].from to again.items[0].at)
        // One the messages do not have comes last, and is opened on.
        val reply = RoomPictureSet.of(messages, "/w/shot.png", RoomMessage(seq = 9, from = "delta", at = 9000), none)
        assertEquals(3, reply.start)
        assertEquals(RoomPictureSet.Item("/w/shot.png", "delta", 9000, 9), reply.items.last())
    }

    @Test
    fun thoseNamedInWordsArePagedThroughToo() {
        val messages = listOf(
            RoomMessage(seq = 11, from = "alpha", text = "![](/w/first.png)", at = 1),
            RoomMessage(seq = 23, from = "beta", text = "see shots/b.jpg and notes.md", at = 2, topic = 11),
            RoomMessage(seq = 24, from = "beta", text = "/w/gone.png", at = 3, topic = 11).asDeleted(),
            RoomMessage(seq = 32, from = "alpha", text = "again /w/first.png", at = 4, files = listOf("/w/end.png"), topic = 11),
        )
        val folders = mapOf("alpha" to "/w", "beta" to "/b")
        assertEquals(listOf("/w/end.png", "/w/first.png"), RoomTextFiles.shown(messages[3], "/w"))
        assertEquals(emptyList(), RoomTextFiles.shown(messages[2], "/b"))
        for ((tapped, message, start) in listOf(Triple("/w/first.png", 0, 0), Triple("/b/shots/b.jpg", 1, 1), Triple("/w/end.png", 3, 2))) {
            val set = RoomPictureSet.of(messages, tapped, messages[message]) { folders[it] }
            assertEquals(listOf("/w/first.png", "/b/shots/b.jpg", "/w/end.png"), set.items.map { it.path })
            assertEquals(listOf("alpha", "beta", "alpha"), set.items.map { it.from })
            assertEquals(start, set.start)
        }
    }
}
