package com.agentswitch.android.settings

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.RoomFiles
import com.agentswitch.kit.api.RoomFilesRemoved
import com.agentswitch.kit.api.StorageCleared
import com.agentswitch.kit.api.StorageReport
import com.agentswitch.kit.api.StorageWords
import com.agentswitch.kit.storage.PhoneStorage
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

private fun words(e: Exception): String = e.message ?: e.javaClass.simpleName

/**
 * Settings › Storage as the phone shows and clears it (user #1032, #1035; docs/files-v0.md §17), kept past the page: a
 * clearing takes minutes, and a page left and opened again still knows of it. What the Mac says is taken only in the
 * turn it was asked in ([turn]: the app's count of Mac changes), and a clearing goes only to the Mac its rows are from
 * (review #1149).
 */
@Stable
class StorageHolder(private val scope: CoroutineScope, private val turn: () -> Int) {
    var report by mutableStateOf<StorageReport?>(null)
        private set

    /** The Mac's service has no `/storage`. */
    var older by mutableStateOf(false)
        private set

    /** Why the Mac's could not be read. */
    var problem by mutableStateOf<String?>(null)
        private set

    /** What the last clearing came to: what it freed, then what stayed and why. */
    var said by mutableStateOf<Said?>(null)
        private set

    data class Said(val freed: String?, val problems: List<String>)

    /** This phone's own, by part; empty: not measured yet. */
    var phone by mutableStateOf<Map<PhoneStorage.Part, Long>>(emptyMap())
        private set

    /** The turn what is shown is of: what a question is asked in, and [clear] answers to. */
    var ticket by mutableStateOf<Int?>(null)
        private set

    /** The Mac's rows with the turn they are of: taken together as they are drawn, so a tap never sends one Mac's to the next (review #4333). */
    data class Rows(val report: StorageReport, val ticket: Int)
    val rows: Rows? get() { val report = report ?: return null; return Rows(report, ticket ?: return null) }

    /** The turns a clearing is under way in: a Mac's holds back only that Mac's. */
    private var clearingIn by mutableStateOf<Set<Int>>(emptySet())
    private var clearingPhone by mutableStateOf(false)
    val clearing: Boolean get() = clearingPhone || ticket in clearingIn

    private var asked = 0

    /** Nothing of another turn's is shown, nor stays to be cleared. */
    fun show() {
        val now = turn()
        if (ticket == now) return
        ticket = now
        report = null
        older = false
        problem = null
        said = null
    }

    /** The page is opened: what was said of a clearing before is over. */
    fun opened() { said = null }

    suspend fun load(read: suspend () -> StorageReport) {
        show()
        val mine = turn()
        val n = ++asked
        val got = try {
            Result.success(read())
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }
        // Another Mac, or one read (or cleared) since: not this answer.
        if (turn() != mine || asked != n) return
        got.fold(
            onSuccess = { report = it; older = false; problem = null },
            onFailure = { e ->
                if (e is APIError.Http && e.status == 404) { report = null; older = true; problem = null }
                else problem = "Could not read the Mac's storage: ${words(e as Exception)}"
            },
        )
    }

    /** [places] cleared with [send], as asked in turn [from]; [read]: read again when it is not known what went. */
    fun clear(places: List<StorageReport.Place>, from: Int, send: suspend (List<String>) -> StorageCleared, read: suspend () -> StorageReport) {
        if (turn() != from || ticket != from || clearing || places.isEmpty()) return
        clearingIn = clearingIn + from
        said = null
        scope.launch {
            try {
                val done = send(places.map { it.key })
                if (turn() != from) return@launch
                asked += 1 // a reading begun before is of before
                report = done.report
                problem = null
                said = Said(StorageWords.freed(done.freed), done.problems(places.associate { it.key to it.name }))
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                if (turn() != from) return@launch
                // One clearing at a time (409): said in the app's words; another refusal as the service says it.
                said = Said(null, listOf(when {
                    e is APIError.Http && e.status == 409 -> StorageWords.refused("clearing") ?: words(e)
                    e is APIError.Http -> words(e)
                    else -> StorageWords.failure(e, "Not cleared")
                }))
                load(read)
            } finally {
                clearingIn = clearingIn - from
            }
        }
    }

    private var measured = 0

    suspend fun measure(sizes: suspend () -> Map<PhoneStorage.Part, Long>) {
        val n = ++measured
        val got = sizes()
        if (n == measured) phone = got // else one begun later, or a clearing, has the figures (review #4333)
    }

    /** This phone's cleared with [wipe], then measured. */
    fun clearPhone(wipe: suspend () -> Unit, sizes: suspend () -> Map<PhoneStorage.Part, Long>) {
        if (clearing) return
        clearingPhone = true
        said = null
        scope.launch {
            try {
                measured += 1
                val before = sizes().values.sum()
                wipe()
                val left = sizes()
                measured += 1 // so has one begun while it went on
                phone = left
                val kept = (left[PhoneStorage.Part.Files] ?: 0) > 0 || (left[PhoneStorage.Part.Temporary] ?: 0) > 0
                said = Said(StorageWords.freed(maxOf(0, before - left.values.sum())), if (kept) listOf(inUse) else emptyList())
            } finally {
                clearingPhone = false
            }
        }
    }

    /** The demo, with no Mac. */
    fun demo(report: StorageReport?, phone: Map<PhoneStorage.Part, Long>, said: Said? = null) {
        show()
        this.report = report
        this.phone = phone
        this.said = said
    }

    companion object {
        /** A file handed to another app is left to it for a while (PhoneStorage.lend): so are open ones. */
        const val inUse = "Files open now, or opened or shared in the last 10 minutes, were kept."
    }
}

/**
 * One room's shared folder on the Mac (docs/files-v0.md §17): its files, those picked, and what deleting them came to.
 * All of it in the turn the room was opened in ([ticket], review #1149).
 */
@Stable
class RoomStorageHolder(private val scope: CoroutineScope, val ticket: Int, private val turn: () -> Int) {
    var files by mutableStateOf<RoomFiles?>(null)
        private set
    var picked by mutableStateOf<Set<String>>(emptySet())

    /** The list could not be read. */
    var problem by mutableStateOf<String?>(null)
        private set

    /** The last deleting: what it freed and which stayed; or why none went (review #1150: kept apart from the list). */
    var results by mutableStateOf<RoomFilesRemoved?>(null)
        private set
    var refused by mutableStateOf<String?>(null)
        private set
    var working by mutableStateOf(false)
        private set

    private var asked = 0

    val isNow: Boolean get() = turn() == ticket
    val pickedBytes: Long get() = files?.files.orEmpty().filter { it.path in picked }.sumOf { it.size }

    fun toggle(path: String) { picked = if (path in picked) picked - path else picked + path }

    suspend fun load(read: suspend () -> RoomFiles) {
        if (!isNow) return
        val n = ++asked
        try {
            val got = read()
            if (!isNow || asked != n) return
            files = got
            problem = null
            // What is gone is no longer picked.
            val there = got.files.mapTo(HashSet()) { it.path }
            picked = picked.filterTo(LinkedHashSet()) { it in there }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            if (isNow && asked == n) problem = "Could not read the shared folder: ${words(e)}"
        }
    }

    /** [paths], as they were when asked about, deleted with [send]; the list read again, and [after] once it is done. */
    fun remove(paths: Set<String>, send: suspend (List<String>) -> RoomFilesRemoved, read: suspend () -> RoomFiles, after: suspend () -> Unit) {
        if (!isNow || working || paths.isEmpty()) return
        working = true
        results = null
        refused = null
        scope.launch {
            try {
                try {
                    val done = send(paths.sorted())
                    if (!isNow) return@launch
                    results = done
                    picked = picked - paths
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    if (!isNow) return@launch
                    refused = if (e is APIError.Http && e.status == 404) StorageWords.olderFiles else StorageWords.failure(e, "Not deleted")
                }
                load(read)
                if (isNow) after()
            } finally {
                working = false
            }
        }
    }

    /** The demo, with no Mac. */
    fun demo(files: RoomFiles, picked: Set<String>) { this.files = files; this.picked = picked }
}
