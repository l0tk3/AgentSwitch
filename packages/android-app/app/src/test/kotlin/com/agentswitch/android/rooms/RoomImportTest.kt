package com.agentswitch.android.rooms

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.AvatarChoice
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.RoomAttentionItem
import com.agentswitch.kit.api.RoomImported
import com.agentswitch.kit.api.RoomSummary
import com.agentswitch.kit.api.setSeatAvatar
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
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
    fun aPickerWhoseMacIsNotKnownSendsNothing() = run {
        val import = RoomImport(this)
        import.pick()
        assertEquals(import.turn, import.picked())
        // Once: and not after another Mac was chosen, nor in an app started again.
        assertNull(import.picked())
        import.pick()
        import.reset()
        assertNull(import.picked())
        import.unbound()
        assertNull(assertNotNull(import.done).room)
    }

    @Test
    fun oneCutShortHoldsUpNoOther() = run {
        val import = RoomImport(this)
        var dropped = 0
        import.start(import.turn, "a.zip", { throw CancellationException("read") }, { _: ByteArray -> made }) { }
        settle()
        assertFalse(import.busy)
        import.start(import.turn, "a.zip", { byteArrayOf(1) }, { made }, { dropped += 1 }) { throw CancellationException("refresh") }
        settle()
        assertFalse(import.busy)
        // Cut short after another Mac was chosen: the import begun there goes on.
        val gate = CompletableDeferred<Unit>()
        import.start(import.turn, "a.zip", { gate.await(); throw CancellationException("read") }, { _: ByteArray -> made }) { }
        settle()
        import.reset()
        val next = CompletableDeferred<Unit>()
        import.start(import.turn, "b.zip", { byteArrayOf(1) }, { next.await(); made }, { dropped += 1 }) { }
        settle()
        gate.complete(Unit)
        settle()
        assertTrue(import.busy)
        next.complete(Unit)
        settle()
        assertFalse(import.busy)
        assertEquals(2, dropped)
    }

    @Test
    fun anArchiveIsTakenUpToTheLimitWhateverSizeIsSaid() {
        val dir = java.nio.file.Files.createTempDirectory("imports").toFile()
        try {
            val whole = RoomArchiveFile.take(dir, size = -1, limit = 100_000) { ByteArray(100_000).inputStream() }
            assertEquals(100_000, whole.length())
            // One in use stays when the next is taken; let go, it is deleted.
            fun refused(size: Long, room: Long? = null, open: () -> java.io.InputStream?) =
                assertFailsWith<java.io.IOException> { RoomArchiveFile.take(dir, size, limit = 100_000, room = room, open = open) }.message.orEmpty()
            assertTrue("太大了" in refused(-1) { ByteArray(100_001).inputStream() })
            assertTrue("太大了" in refused(5) { ByteArray(100_001).inputStream() })
            assertTrue("太大了" in refused(100_001) { error("not opened") })
            assertTrue("空间不够" in refused(10, room = 9) { error("not opened") })
            assertEquals("读不了这个文件", refused(-1) { null })
            assertEquals(listOf(whole), dir.listFiles().orEmpty().toList())
            RoomArchiveFile.drop(whole)
            assertEquals(0, dir.listFiles().orEmpty().size)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun anArchiveCancelledAsItIsHandedBackIsLetGo() = run {
        val dir = java.nio.file.Files.createTempDirectory("imports").toFile()
        try {
            val job = launch {
                RoomArchiveFile.handed { RoomArchiveFile.take(dir, 1) { byteArrayOf(1).inputStream() }.also { this@launch.cancel() } }
            }
            job.join()
            assertTrue(job.isCancelled)
            assertEquals(0, dir.listFiles().orEmpty().size)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun aRoomIsCarriedByAFileThatIsGoneAfter() = run {
        val dir = java.nio.file.Files.createTempDirectory("carried").toFile()
        try {
            var sent: ByteArray? = null
            suspend fun carry(export: suspend (java.io.File) -> Unit = { it.writeBytes(byteArrayOf(1, 2)) }, import: suspend (java.io.File) -> RoomImported) =
                carryRoom(dir, "周末小组", "Studio", export, import).also { assertEquals(0, dir.listFiles().orEmpty().size) }
            assertEquals("new", carry { sent = it.readBytes(); made }.room)
            assertEquals(listOf<Byte>(1, 2), sent?.toList())
            // Not out of this Mac: nothing was sent; no answer from the other: it may have it.
            sent = null
            assertTrue("失败" in carry({ throw APIError.Transport("lost") }) { sent = it.readBytes(); made }.words)
            assertNull(sent)
            assertTrue("可能已经搬过去" in carry { throw APIError.Transport("lost") }.words)
            assertEquals("搬到 Studio 失败：太大了", carry { throw APIError.Http(413, "太大了") }.words)
            assertFailsWith<CancellationException> { carry { throw CancellationException("left") } }
            assertEquals(0, dir.listFiles().orEmpty().size)
        } finally {
            dir.deleteRecursively()
        }
    }

    /** A Mac with one room, [id]; a change of it waits for [gate]. */
    private class Mac(private val id: String, private val refuses: Boolean = false) : HTTPTransport {
        val gate = CompletableDeferred<Unit>()
        val asked = mutableListOf<String>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            asked += request.method + " " + java.net.URI(request.url).path
            if (request.method == "PATCH") {
                gate.await()
                if (refuses) return """{"error":"no"}""".toByteArray() to HTTPResponse(400)
            }
            val body = when {
                request.method == "PATCH" -> """{"room":{"id":"$id"}}"""
                request.url.endsWith("/rooms") -> """{"rooms":[{"id":"$id"}]}"""
                else -> """{"topics":[]}"""
            }
            return body.toByteArray() to HTTPResponse(200)
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private fun pinnedAsAnotherIsChosen(refuses: Boolean) = run {
        val a = Mac("A", refuses)
        val b = Mac("B")
        var active = a.api
        val store = RoomsStore(this) { active }
        var said: String? = null
        val pin = launch { said = store.pin(a.api, "A", true) }
        settle()
        store.reset()
        active = b.api
        store.refresh(b.api)
        a.gate.complete(Unit)
        pin.join()
        assertEquals(listOf("B"), store.rooms.map { it.id })
        assertEquals(listOf("PATCH /rooms/A"), a.asked)
        assertNull(said)
        // Pressed as the other was chosen already: not sent.
        store.pin(a.api, "A", false)
        assertEquals(1, a.asked.size)
    }

    @Test
    fun aPinAnsweredAfterAnotherMacWasChosenLeavesItsList() = pinnedAsAnotherIsChosen(refuses = false)

    @Test
    fun aPinRefusedAfterAnotherMacWasChosenIsNotSaid() = pinnedAsAnotherIsChosen(refuses = true)

    @Test
    fun whatIsWrittenInARoomIsNotSaidOnAnotherMac() = run {
        val b = Mac("B")
        var session = 1
        val store = RoomsStore(this) { b.api }
        val room = RoomPageModel("r", opened = session, session = { session })
        val topic = RoomTopicModel(room, 7)
        room.writing.text = "in the room"
        topic.writing.text = "in the topic"
        session += 1
        room.send(store, b.api)
        topic.send(store, b.api)
        settle()
        assertEquals(emptyList(), b.asked)
        assertEquals("in the room", room.writing.text)
        assertEquals("in the topic", topic.writing.text)
        assertNotNull(topic.error)
    }

    @Test
    fun whatIsAskedInARoomGoesToNoOtherMac() = run {
        val asked = mutableListOf<String>()
        val b = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), token = "fake", transport = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> { asked += request.url; return "{}".toByteArray() to HTTPResponse(200) }
            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
        })
        var session = 1
        val model = RoomPageModel("r", opened = session, session = { session })
        // Reset pressed on A; the coroutine runs when B is the one connected.
        session += 1
        assertFalse(model.run(b) { it.setSeatAvatar("r", "ada", AvatarChoice.Reset, AvatarChoice.Reset) })
        model.delete(b)
        assertEquals(emptyList(), asked)
        assertFalse(model.gone)
        assertNotNull(model.error)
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
