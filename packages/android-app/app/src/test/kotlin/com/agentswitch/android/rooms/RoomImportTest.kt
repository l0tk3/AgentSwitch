package com.agentswitch.android.rooms

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.RoomAttentionItem
import com.agentswitch.kit.api.RoomImported
import com.agentswitch.kit.api.RoomSummary
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** Import Channel (gap 3.8): one at a time, only on the Mac it was picked for; and what `Mentions` lists (gap 3.10). */
class RoomImportTest {
    private val made = RoomImported(RoomSummary(id = "new", name = "周末小组"), files = 2)
    private fun run(body: suspend CoroutineScope.() -> Unit) = runBlocking { withTimeout(5_000) { body() } }
    private suspend fun settle() = repeat(50) { yield() }

    @Test
    fun aRoomIsMadeOnceAndTheListReadFirst() = run {
        val import = RoomImport(this)
        val gate = CompletableDeferred<Unit>()
        val log = mutableListOf<String>()
        repeat(2) { import.start(import.turn, "a.zip", { byteArrayOf(1) }, { log += "sent"; gate.await(); made }) { log += "list" } }
        settle()
        assertTrue(import.busy)
        assertNull(import.done)
        gate.complete(Unit)
        settle()
        assertEquals(listOf("sent", "list"), log)
        assertFalse(import.busy)
        assertEquals("new", import.done?.room)
        import.seen()
        assertNull(import.done)
    }

    @Test
    fun anotherMacIsNotSentItNorToldOfIt() = run {
        val import = RoomImport(this)
        // Another Mac chosen while the picker was open, while the file was read, while it was sent.
        val picked = import.turn
        import.reset()
        var sent = 0
        import.start(picked, "a.zip", { byteArrayOf(1) }, { sent += 1; made }) { }
        settle()
        val reading = CompletableDeferred<Unit>()
        import.start(import.turn, "a.zip", { reading.await(); byteArrayOf(1) }, { sent += 1; made }) { }
        settle()
        import.reset()
        assertFalse(import.busy)
        reading.complete(Unit)
        settle()
        assertEquals(0, sent)
        val sending = CompletableDeferred<Unit>()
        var listed = 0
        import.start(import.turn, "a.zip", { byteArrayOf(1) }, { sending.await(); made }) { listed += 1 }
        settle()
        import.reset()
        // One on the Mac chosen since is not undone by the one before.
        val next = CompletableDeferred<Unit>()
        import.start(import.turn, "b.zip", { byteArrayOf(1) }, { next.await(); made }) { }
        settle()
        sending.complete(Unit)
        settle()
        assertTrue(import.busy)
        assertNull(import.done)
        assertEquals(0, listed)
        next.complete(Unit)
        settle()
        assertEquals("new", import.done?.room)
    }

    @Test
    fun aRefusalIsSaidAndALostAnswerIsNotCalledOne() = run {
        val import = RoomImport(this)
        suspend fun words(e: Exception): String { import.start(import.turn, "a.zip", { byteArrayOf(1) }, { throw e }) { }; settle(); return assertNotNull(import.done).also { assertNull(it.room) }.words }
        assertEquals("导入 a.zip 失败：不是群的归档", words(APIError.Http(400, "不是群的归档")))
        assertTrue("可能已经导入" in words(APIError.Transport("lost")))
        assertTrue("失败" in words(APIError.Transport("refused", unsent = true)))
        import.start(import.turn, "a.zip", { throw java.io.IOException("读不了这个文件") }, { made }) { }
        settle()
        assertEquals("导入 a.zip 失败：读不了这个文件", import.done?.words)
        assertFalse(import.busy)
    }

    @Test
    fun theSessionsTalkingAmongThemselvesIsNoMention() {
        val rooms = listOf(RoomSummary(id = "r", name = "a", unread = 1, forYou = true), RoomSummary(id = "q", name = "b", unread = 1))
        val rounds = RoomAttentionItem(room = "r", kind = "rounds", text = "7")
        // Nor does it hold back the room's own message for the user.
        assertEquals(listOf("said|r"), mentionsOf(listOf(rounds), rooms).map { it.id })
        assertEquals(listOf("question"), mentionsOf(listOf(rounds, RoomAttentionItem(room = "r", kind = "question")), rooms).map { it.item?.kind })
    }
}
