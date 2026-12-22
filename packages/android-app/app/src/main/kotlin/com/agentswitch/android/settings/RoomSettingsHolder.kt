package com.agentswitch.android.settings

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.RoomSettings
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * The rooms' settings on the current Mac as the phone shows and sets them (lead #2291, #4153; the iPhone's
 * `RoomSettingsHolder`), kept past the pages that show them: a page made anew still knows a change on its way. What
 * comes back is taken only while the Mac's turn is the one it was asked in (`turn`: the app's count of Mac changes — to
 * another Mac and back is another turn) and nothing was asked of that Mac since; one change at a time on a Mac, waited
 * for by its next reading whatever the turn. A Mac before them (404) has none: the section goes; any other failure is
 * said.
 */
@Stable
class RoomSettingsHolder(private val scope: CoroutineScope, private val turn: () -> Int) {
    /** As last read or set in this turn; null: not yet, or not to be. */
    var settings by mutableStateOf<RoomSettings?>(null)
        private set

    /** The Mac has none (404). */
    var unsupported by mutableStateOf(false)
        private set

    /** What went wrong reading or setting them; gone once either works. */
    var problem by mutableStateOf<String?>(null)
        private set

    private class Changing(val change: RoomSettings.Change, val job: Job)

    /** Each Mac's change on its way, by its fingerprint. */
    private var changing by mutableStateOf<Map<String, Changing>>(emptyMap())

    /** The turn and the Mac shown. */
    private var shown: Pair<Int, String>? = null

    /** Each Mac's asking, counted up as it is read or set: an answer to one before is not taken. */
    private val asked = HashMap<String, Int>()

    /** The change on its way to the Mac shown, till it answers — one asked in a turn before included. */
    val setting: RoomSettings.Change? get() = shown?.let { changing[it.second]?.change }

    /** What is shown is of Mac `mac` in the turn now: nothing of another turn's. */
    fun show(mac: String) {
        val now = turn() to mac
        if (shown == now) return
        shown = now
        settings = null
        unsupported = false
        problem = null
    }

    /** Read from Mac `mac` with `read` (null: it has none). */
    suspend fun load(mac: String, read: suspend () -> RoomSettings?) {
        val ticket = turn()
        show(mac)
        // A change on its way to it first, from whatever turn: what it answers then is what is there.
        changing[mac]?.job?.join()
        if (turn() != ticket || changing[mac] != null) return
        val mine = next(mac)
        try {
            val got = read()
            if (turn() != ticket || asked[mac] != mine) return
            settings = got
            unsupported = got == null
            problem = null
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (turn() != ticket || asked[mac] != mine) return
            unsupported = false
            problem = e.message ?: e.javaClass.simpleName
        }
    }

    /** `change` set on Mac `mac` with `write`, as it is when picked; `failed` only while that is still the turn. */
    fun set(change: RoomSettings.Change, mac: String, write: suspend () -> RoomSettings, failed: (Exception) -> Unit = {}) {
        val ticket = turn()
        val now = settings ?: return
        if (shown != (ticket to mac) || changing[mac] != null || change.isIn(now)) return
        problem = null
        val mine = next(mac)
        lateinit var job: Job
        job = scope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            // However it ends — answered, failed or called off (review #4170 ①) — the Mac is free to change again, and
            // only once its answer is shown: no longer being set means what came back is there.
            try {
                val answer = try {
                    Result.success(write())
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    Result.failure(e)
                }
                if (turn() != ticket || asked[mac] != mine) return@launch
                answer.fold(
                    onSuccess = { settings = it; problem = null },
                    onFailure = { e -> problem = e.message ?: e.javaClass.simpleName; failed(e as Exception) },
                )
            } finally {
                release(mac, job)
            }
        }
        changing = changing + (mac to Changing(change, job))
        job.start()
        // A scope already gone never runs it: free the Mac all the same.
        if (job.isCompleted) release(mac, job)
    }

    /** Mac `mac` no longer waits on `job` — only if it is still the one it waits on. */
    private fun release(mac: String, job: Job) {
        if (changing[mac]?.job === job) changing = changing - mac
    }

    /** The demo, with no Mac. */
    fun demo(settings: RoomSettings) {
        this.settings = settings
        unsupported = false
        problem = null
    }

    private fun next(mac: String): Int {
        val n = (asked[mac] ?: 0) + 1
        asked[mac] = n
        return n
    }
}
