package com.agentswitch.android.files

import com.agentswitch.kit.api.MacFileDetails
import com.agentswitch.kit.api.MacFilePreview
import com.agentswitch.kit.api.MacFileSource
import com.agentswitch.kit.api.MacMade
import com.agentswitch.kit.api.MacMoved
import com.agentswitch.kit.api.MacUploaded
import com.agentswitch.kit.api.UploadConflict
import com.agentswitch.kit.api.VersionedFolder
import java.io.File
import java.nio.file.Files
import kotlin.test.AfterTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield

/** Files on their way to one Mac when another is chosen: none of them reaches the other (lead #4494). */
class FilesUploadSwitchTest {
    /** Takes a file once its gate is open; what it was asked to take, and whether the one under way was let go. */
    private class Mac : MacFileSource {
        val asked = mutableListOf<String>()
        val landed = mutableListOf<String>()
        var stopped = 0
        var gate = CompletableDeferred(Unit)
        override suspend fun upload(file: File, to: String, conflict: UploadConflict, progress: (Double) -> Unit): MacUploaded {
            asked += "$to ${conflict.rawValue}"
            try { gate.await() } catch (e: kotlinx.coroutines.CancellationException) { stopped += 1; throw e }
            landed += to
            return MacUploaded(path = to, name = file.name, size = file.length())
        }
        override suspend fun folder(path: String?, hidden: Boolean, etag: String?): VersionedFolder? = error("not used")
        override suspend fun fileDetails(path: String): MacFileDetails = error("not used")
        override suspend fun filePreview(path: String): MacFilePreview = error("not used")
        override suspend fun fileThumbnail(path: String): ByteArray = error("not used")
        override suspend fun downloadFile(path: String, to: File, progress: (Double) -> Unit) = error("not used")
        override suspend fun newFolder(path: String): MacMade = error("not used")
        override suspend fun newFile(path: String): MacMade = error("not used")
        override suspend fun rename(path: String, to: String, force: Boolean): String = error("not used")
        override suspend fun trash(paths: List<String>, force: Boolean, permanent: Boolean): List<MacMoved> = error("not used")
    }

    private val temp = Files.createTempDirectory("files-switch").toFile()

    @AfterTest
    fun clean() { temp.deleteRecursively() }

    private fun FilesStore.picked(vararg names: String) = names.map { File(holder(), it).apply { writeText(it) } }

    private fun scene(body: suspend (store: FilesStore, a: Mac, b: Mac, switch: () -> Unit, source: () -> MacFileSource?) -> Unit) = runBlocking {
        val scope = CoroutineScope(coroutineContext + Job())
        val store = FilesStore(scope, tempDir = temp)
        val a = Mac()
        val b = Mac()
        var now: Mac? = a
        // As AppModel does it: the reset first, then the other Mac's connection.
        body(store, a, b, { now = null; store.reset(); now = b }) { now }
        scope.cancel()
    }

    private suspend fun settle() = repeat(20) { yield() }

    @Test
    fun theRestOfTheQueueIsNotSentToTheOtherMac() = scene { store, a, b, switch, source ->
        val files = store.picked("one.txt", "two.txt", "three.txt")
        store.send(files.take(1), "/a/docs", emptySet(), source)
        settle()
        assertEquals(listOf("/a/docs/one.txt"), a.landed)
        a.gate = CompletableDeferred()
        store.send(files.drop(1), "/a/docs", emptySet(), source)
        settle()
        assertEquals(2, a.asked.size)
        switch()
        settle()
        a.gate.complete(Unit)
        settle()
        assertEquals(1, a.stopped)
        assertEquals(listOf("/a/docs/one.txt"), a.landed)
        assertTrue(b.asked.isEmpty(), b.asked.toString())
        assertTrue(store.uploads.isEmpty())
        assertTrue(files.none { it.exists() })
        // What is picked on the other Mac after goes to it, and only that.
        store.send(store.picked("four.txt"), "/b", emptySet(), source)
        settle()
        assertEquals(listOf("/b/four.txt fail"), b.asked)
        assertEquals(2, a.asked.size)
    }

    /** Replace chosen for one that waits its turn, and an answer or a retry that comes after the switch. */
    @Test
    fun replaceChosenForOneMacReplacesNothingOnTheOther() = scene { store, a, b, switch, source ->
        a.gate = CompletableDeferred()
        val asking = store.send(store.picked("one.txt", "two.txt", "three.txt"), "/docs", setOf("two.txt", "three.txt"), source)
        assertEquals(2, asking.size)
        store.answer(asking.take(1), UploadConflict.Replace, source)
        settle()
        assertEquals(listOf("/docs/one.txt fail"), a.asked)
        switch()
        store.answer(asking.drop(1), UploadConflict.Replace, source)
        store.retry(asking[0], source)
        settle()
        assertTrue(b.asked.isEmpty(), b.asked.toString())
        assertEquals(1, a.asked.size)
        assertFalse(store.uploads.any())
    }

    /** Switched before the first of them was begun. */
    @Test
    fun oneNotYetBegunGoesNowhere() = scene { store, a, b, switch, source ->
        store.send(store.picked("one.txt"), "/docs", emptySet(), source)
        switch()
        settle()
        assertTrue(a.asked.isEmpty() && b.asked.isEmpty())
    }

    /** How many were stopped is said: not one landed, nor one that failed and was told of already. */
    @Test
    fun thoseStoppedAreCounted() = scene { store, a, _, _, source ->
        assertEquals(0, store.reset())
        store.send(store.picked("landed.txt"), "/a", emptySet(), source)
        settle()
        assertEquals(0, store.reset())
        val big = File(store.holder(), "big.bin").also { f -> java.io.RandomAccessFile(f, "rw").use { it.setLength(FilesStore.MAX_FILE_SHARE + 1) } }
        a.gate = CompletableDeferred()
        // Too large, being sent, waiting, and asked about.
        store.send(listOf(big) + store.picked("one.txt", "two.txt", "taken.txt"), "/a", setOf("taken.txt"), source)
        settle()
        assertEquals(4, store.uploads.size)
        assertEquals(3, store.reset())
        assertEquals("3 个没传完的文件已停止上传", FilesStore.stoppedSays(3))
        assertEquals(null, FilesStore.stoppedSays(0))
    }
}
