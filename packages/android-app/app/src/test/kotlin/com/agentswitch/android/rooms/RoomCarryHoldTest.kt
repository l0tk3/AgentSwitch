package com.agentswitch.android.rooms

import com.agentswitch.kit.storage.PhoneStorage
import com.agentswitch.kit.api.*
import kotlin.test.*
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.nio.file.Files
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.*

/** The place a room is carried by: let go when Move is cancelled as it is handed over, kept while it is in use (review #4442). */
class RoomCarryHoldTest {
    @Test fun cancelAfterAcquiringCacheBeforeHandOff() {
        val root = Files.createTempDirectory("carry").toFile()
        val dir = RoomArchiveFile.dir(root)
        val tasks = LinkedBlockingQueue<Runnable>()
        val queue = object: CoroutineDispatcher() {
            override fun dispatch(context: CoroutineContext, block: Runnable) { tasks.add(block) }
        }
        val scope=CoroutineScope(queue + SupervisorJob())
        var exported = false
        try {
            // The file made before this thread came to wait for it: nothing is handed over, and the whole Move has run
            // (once in some 20,000; CI of 1.5.31). Not what is looked at here: begun again.
            var job: Job
            var tries = 0
            do {
                exported = false
                job = scope.launch(start=CoroutineStart.UNDISPATCHED) {
                    carryRoom(dir, "synthetic", "B", {exported = true}, {error("must not send")})
                }
            } while (job.isCompleted && ++tries < 100)
            val handoff = assertNotNull(tasks.poll(5, TimeUnit.SECONDS))
            assertTrue(dir.exists())
            job.cancel()
            handoff.run()
            while(!tasks.isEmpty()) tasks.remove().run()
            assertFalse(exported)
            assertTrue(job.isCompleted)
            PhoneStorage.clear(listOf(dir))
            assertFalse(dir.exists(), "empty room-imports directory still held after cancelling Move")
        } finally {scope.cancel();root.deleteRecursively()}
    }
    @Test fun clearDuringMove() = runBlocking {
        val root = Files.createTempDirectory("carry-ok").toFile()
        val dir = RoomArchiveFile.dir(root)
        try {
            val result=carryRoom(dir,"synthetic","B", { f ->
                f.writeBytes(byteArrayOf(1,2,3))
                PhoneStorage.clear(listOf(dir))
                assertEquals(3L,f.length())
            }, { f ->
                PhoneStorage.clear(listOf(dir))
                assertEquals(3L,f.length())
                throw APIError.Transport("lost")
            })
            assertTrue("可能" in result.words)
            assertTrue(dir.listFiles().orEmpty().isEmpty())
            PhoneStorage.clear(listOf(dir))
            assertFalse(dir.exists())
        } finally {root.deleteRecursively()}
    }
}
