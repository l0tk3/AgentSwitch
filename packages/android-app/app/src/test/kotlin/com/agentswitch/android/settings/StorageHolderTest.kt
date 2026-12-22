package com.agentswitch.android.settings

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.RoomFile
import com.agentswitch.kit.api.RoomFiles
import com.agentswitch.kit.api.RoomFilesRemoved
import com.agentswitch.kit.api.StorageCleared
import com.agentswitch.kit.api.StorageReport
import com.agentswitch.kit.api.StorageWords
import com.agentswitch.kit.storage.PhoneStorage
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/** Settings › Storage as the phone keeps it: bound to the Mac its figures are from (review #1149), one clearing at a time. */
class StorageHolderTest {
    private val uploads = StorageReport.Place("uploads", "orphan", bytes = 100, items = 1)
    private fun report(bytes: Long) = StorageReport(places = listOf(uploads.copy(bytes = bytes)))
    private val turn = intArrayOf(1)

    private fun run(block: suspend CoroutineScope.(CoroutineScope) -> Unit) = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob(coroutineContext[Job]))
        try { withTimeout(5000) { block(scope) } } finally { scope.cancel() }
    }

    private suspend fun until(what: () -> Boolean) { while (!what()) yield() }

    @Test
    fun aClearingGoesOnlyToTheMacItsRowsAreFrom() = run { scope ->
        val holder = StorageHolder(scope) { turn[0] }
        holder.load { report(100) }
        val sent = mutableListOf<List<String>>()
        // The question was asked of Mac A; it is B now.
        turn[0] = 2
        holder.clear(listOf(uploads), from = 1, send = { sent.add(it); StorageCleared() }) { report(0) }
        yield()
        assertEquals(emptyList(), sent)
        holder.load { report(7) }
        assertEquals(7, holder.report?.places?.first()?.bytes)
        assertFalse(holder.clearing)
    }

    @Test
    fun anAnswerOfAnotherMacsClearingIsNotShownNorHoldsThisOneBack() = run { scope ->
        val holder = StorageHolder(scope) { turn[0] }
        holder.load { report(100) }
        val gate = CompletableDeferred<StorageCleared>()
        holder.clear(listOf(uploads), 1, send = { gate.await() }) { report(0) }
        assertTrue(holder.clearing)
        // One at a time.
        var second = false
        holder.clear(listOf(uploads), 1, send = { second = true; StorageCleared() }) { report(0) }
        turn[0] = 2
        holder.load { report(7) }
        assertFalse(holder.clearing)
        gate.complete(StorageCleared(listOf(StorageCleared.Result("uploads", 100, 1)), report(0)))
        repeat(5) { yield() }
        assertFalse(second)
        assertNull(holder.said)
        assertEquals(7, holder.report?.places?.first()?.bytes)
    }

    @Test
    fun aReadingBegunBeforeAClearingIsNotShownOverIt() = run { scope ->
        val holder = StorageHolder(scope) { turn[0] }
        holder.load { report(100) }
        val late = CompletableDeferred<StorageReport>()
        val reading = launch { holder.load { late.await() } }
        yield()
        holder.clear(listOf(uploads), 1, send = { StorageCleared(listOf(StorageCleared.Result("uploads", 100, 1)), report(0)) }) { report(0) }
        until { holder.said != null }
        late.complete(report(100))
        reading.join()
        assertEquals(0, holder.report?.places?.first()?.bytes)
        assertEquals("Freed 100 B.", holder.said?.freed)
    }

    @Test
    fun whatDidNotGoIsSaidAndReadAgain() = run { scope ->
        val holder = StorageHolder(scope) { turn[0] }
        holder.load { report(100) }
        holder.clear(listOf(uploads), 1, send = { throw APIError.Http(409, "忙") }) { report(50) }
        until { !holder.clearing }
        assertEquals(StorageHolder.Said(null, listOf("Already clearing. Try again in a moment.")), holder.said)
        assertEquals(50, holder.report?.places?.first()?.bytes)
        // Sent and not answered: not said to have cleared nothing; the sizes are read again.
        holder.clear(listOf(uploads), 1, send = { throw APIError.Transport("timeout") }) { report(0) }
        until { !holder.clearing }
        assertTrue(holder.said!!.problems.single().startsWith("No answer from the Mac"))
        assertEquals(0, holder.report?.places?.first()?.bytes)
        // A Mac before `/storage`; another failure keeps what was read.
        holder.load { throw APIError.Http(500, "x") }
        assertEquals("Could not read the Mac's storage: x", holder.problem)
        assertEquals(0, holder.report?.places?.first()?.bytes)
        holder.load { throw APIError.Http(404, "") }
        assertTrue(holder.older)
        assertNull(holder.report)
    }

    @Test
    fun thisPhonesOwnSaysWhatWasKept() = run { scope ->
        val holder = StorageHolder(scope) { turn[0] }
        var now = mapOf(PhoneStorage.Part.Files to 300L, PhoneStorage.Part.Pages to 200L)
        holder.clearPhone({ now = mapOf(PhoneStorage.Part.Files to 100L, PhoneStorage.Part.Pages to 0L) }) { now }
        until { !holder.clearing && holder.said != null }
        assertEquals(StorageHolder.Said("Freed 400 B.", listOf(StorageHolder.inUse)), holder.said)
    }

    @Test
    fun aRoomsFilesAreDeletedAsAskedAndTheListReadAgain() = run { scope ->
        val holder = RoomStorageHolder(scope, ticket = 1) { turn[0] }
        val all = RoomFiles("/f", listOf(RoomFile("a.png", 70), RoomFile("b.md", 5), RoomFile("c.md", 6)))
        holder.load { all }
        holder.toggle("a.png"); holder.toggle("b.md")
        assertEquals(75, holder.pickedBytes)
        var sent: List<String>? = null
        var after = false
        holder.remove(holder.picked, send = { sent = it; RoomFilesRemoved(listOf(RoomFilesRemoved.Result("a.png", 70)), 70) }, read = { all.copy(files = all.files.drop(1)) }) { after = true }
        until { !holder.working }
        assertEquals(listOf("a.png", "b.md"), sent)
        assertTrue(after)
        assertEquals(listOf("b.md", "c.md"), holder.files?.files?.map { it.path })
        assertEquals(emptySet(), holder.picked)
        // An older Mac: said so, what was picked stays picked.
        holder.toggle("c.md")
        holder.remove(holder.picked, send = { throw APIError.Http(404, "") }, read = { all }) {}
        until { !holder.working }
        assertEquals(StorageWords.olderFiles, holder.refused)
        assertEquals(setOf("c.md"), holder.picked)
        // Another Mac: nothing is sent.
        turn[0] = 2
        sent = null
        holder.remove(holder.picked, send = { sent = it; RoomFilesRemoved() }, read = { all }) {}
        yield()
        assertNull(sent)
    }

    // review #4333
    @Test fun latePhoneMeasure() = run { scope ->
        val holder = StorageHolder(scope){turn[0]}
        val slow = CompletableDeferred<Unit>()
        var size=100L
        val old=launch { holder.measure { val snapshot=size;slow.await(); mapOf(PhoneStorage.Part.Files to snapshot) } }
        yield()
        holder.clearPhone({size=0L}) { mapOf(PhoneStorage.Part.Files to size) }
        until {holder.said!=null}
        assertEquals(0L,holder.phone[PhoneStorage.Part.Files])
        slow.complete(Unit)
        old.join()
        assertEquals(0L,holder.phone[PhoneStorage.Part.Files])
    }

    @Test fun oldCallbackMustNotUseNewTicket() = run {scope->
        val holder=StorageHolder(scope){turn[0]}
        holder.load{report(100)}
        // As the page draws them: the rows with their turn.
        val rows = holder.rows!!
        turn[0]=2
        holder.load{report(500)}
        var sent=false
        holder.clear(rows.report.places,rows.ticket,send={sent=true;StorageCleared(emptyList(),report(0))}){report(0)}
        until{!holder.clearing}
        assertFalse(sent)
    }
}
