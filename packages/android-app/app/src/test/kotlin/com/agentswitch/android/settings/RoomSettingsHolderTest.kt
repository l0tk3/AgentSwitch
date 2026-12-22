package com.agentswitch.android.settings

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.RoomSettings
import com.agentswitch.kit.api.RoomSettings.Change
import com.agentswitch.kit.api.RoomSettings.SafeguardRewind
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield

/**
 * Settings › Rooms on Mac as the phone keeps them (lead #2291, #4153; the iPhone's RoomSettingsHolder tests): one change
 * at a time on a Mac; an answer taken only in the turn it was asked; another Mac's or turn's never shown.
 */
class RoomSettingsHolderTest {
    private val on = RoomSettings(SafeguardRewind.Stop, holdForDraft = true)

    private fun <T> withHolder(block: suspend CoroutineScope.(RoomSettingsHolder, IntArray) -> T): T = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val turn = intArrayOf(1)
        try {
            withTimeout(5000) { block(RoomSettingsHolder(scope) { turn[0] }, turn) }
        } finally {
            scope.cancel()
        }
    }

    private suspend fun until(what: () -> Boolean) { while (!what()) yield() }

    @Test
    fun readThenOneChangeAtATimeOnlyItSent() = withHolder { holder, _ ->
        holder.load("A") { on }
        assertEquals(on, holder.settings)
        val gate = CompletableDeferred<RoomSettings>()
        val sent = mutableListOf<Change>()
        holder.set(Change.HoldForDraft(false), "A", write = { sent.add(Change.HoldForDraft(false)); gate.await() })
        // On its way: shown as being set; another change waits its turn (none is started).
        assertEquals(Change.HoldForDraft(false), holder.setting)
        holder.set(Change.Rewind(SafeguardRewind.Fallback), "A", write = { sent.add(Change.Rewind(SafeguardRewind.Fallback)); on })
        // The same as it is already: nothing to send.
        gate.complete(on.copy(holdForDraft = false))
        until { holder.setting == null }
        assertEquals(false, holder.settings?.holdForDraft)
        holder.set(Change.HoldForDraft(false), "A", write = { sent.add(Change.HoldForDraft(false)); on })
        yield()
        assertEquals(listOf<Change>(Change.HoldForDraft(false)), sent)
    }

    @Test
    fun anAnswerFromAnotherTurnIsNotShownAndTheNextReadingWaitsForIt() = withHolder { holder, turn ->
        holder.load("A") { on }
        val gate = CompletableDeferred<RoomSettings>()
        var failed = false
        holder.set(Change.HoldForDraft(false), "A", write = { gate.await() }) { failed = true }
        // To Mac B (another turn): A's change is not shown there.
        turn[0] = 2
        holder.load("B") { RoomSettings(SafeguardRewind.Fallback, null) }
        assertNull(holder.setting)
        assertEquals(SafeguardRewind.Fallback, holder.settings?.safeguardRewind)
        // Back to A in a third turn: its reading waits for the change still on its way, and reads what is there then.
        turn[0] = 3
        var read = 0
        val reading = launch { holder.load("A") { read += 1; on.copy(holdForDraft = false) } }
        yield()
        assertEquals(0, read)
        assertEquals(Change.HoldForDraft(false), holder.setting)
        gate.complete(on.copy(holdForDraft = false))
        reading.join()
        assertEquals(1, read)
        assertEquals(false, holder.settings?.holdForDraft)
        assertFalse(failed)
    }

    @Test
    fun aMacWithoutThemHasNoneAndAFailureIsSaid() = withHolder { holder, _ ->
        holder.load("A") { null }
        assertTrue(holder.unsupported)
        holder.load("A") { throw APIError.Http(500, "boom") }
        assertFalse(holder.unsupported)
        assertEquals("boom", holder.problem)
        holder.load("A") { on }
        assertNull(holder.problem)
        // A failed change is said, in its turn, and the setting stays as it was.
        var said: Exception? = null
        holder.set(Change.HoldForDraft(false), "A", write = { throw APIError.Http(409, "busy") }) { said = it }
        until { holder.setting == null && holder.problem != null }
        assertEquals("busy", holder.problem)
        assertEquals("busy", said?.message)
        assertEquals(true, holder.settings?.holdForDraft)
    }
}
