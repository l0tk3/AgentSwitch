package com.agentswitch.android.rooms

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.RoomCarry
import com.agentswitch.kit.api.RoomImported
import com.agentswitch.kit.api.tooLarge
import com.agentswitch.kit.storage.PhoneStorage
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * A room exported from a node (`.agentswitch-room.zip`) made a new room on the Mac shown (chatroom-v0 §13.5; the
 * iPhone's Import Channel, gap 3.8). Kept past the tab: a large archive takes a while. One at a time; another Mac
 * chosen meanwhile, nothing of it is said nor opened (review #1136, #1169).
 */
@Stable
class RoomImport(private val scope: CoroutineScope) {
    /** What it came to: the words, and the room it made; no room: it was not brought in, or that is not known. */
    data class Done(val words: String, val room: String? = null)

    var busy by mutableStateOf(false)
        private set
    var done by mutableStateOf<Done?>(null)
        private set

    /** Which Mac's turn it is, for a picker opened before and answered after. */
    var turn = 0
        private set
    private var run = 0

    /** Which Mac the open picker is for; null: none is open, or another Mac was chosen since (review #4394). */
    private var picking: Int? = null

    /** A picker is opened for the Mac shown. */
    fun pick() { picking = turn }

    /** What it was opened for, once; null when that is not known any more: what it picked is sent nowhere. */
    fun picked(): Int? = picking.also { picking = null }

    /** Something was picked, but for which Mac is not known: said, not guessed. */
    fun unbound() { if (!busy) done = Done("没有导入：选文件的时候 App 重新打开过，或者换了 Mac。请再选一次。") }

    /** Another Mac. */
    fun reset() { turn += 1; run += 1; picking = null; busy = false; done = null }

    /** Read by the user. */
    fun seen() { done = null }

    /**
     * [read] the archive, named [name], and [send] it; [refresh] the list before what came of it is said. What was read
     * is let go by [drop], sent or not.
     */
    fun <A> start(from: Int, name: String, read: suspend () -> A, send: suspend (A) -> RoomImported, drop: (A) -> Unit = {}, refresh: suspend () -> Unit) {
        if (from != turn || busy) return
        val mine = ++run
        busy = true
        done = null
        scope.launch {
            try {
                val came = bring(name, read, send, drop) { run == mine } ?: return@launch
                if (came.sent) refresh()
                if (run == mine) done = came.done
            } finally {
                // Cancelled too: the next is not held up. One begun for another Mac since keeps its own.
                if (run == mine) busy = false
            }
        }
    }

    private class Came(val done: Done, val sent: Boolean)

    /** Null: another Mac was chosen ([still]). */
    private suspend fun <A> bring(name: String, read: suspend () -> A, send: suspend (A) -> RoomImported, drop: (A) -> Unit, still: () -> Boolean): Came? {
        // Past this the Mac may have it, whatever is heard back.
        var sending = false
        val done = try {
            val archive = read()
            try {
                // Picked on one Mac, read as another was chosen: not sent.
                if (!still()) return null
                sending = true
                val made = send(archive)
                Done(RoomCarry.imported(made, at = null), made.room.id)
            } finally {
                drop(archive)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            val lost = sending && unsure(e)
            Done(if (lost) "没有收到 Mac 的回答，$name 可能已经导入，请先看群列表再决定要不要重试。" else "导入 $name 失败：${e.message ?: e.javaClass.simpleName}")
        }
        return if (still()) Came(done, sending) else null
    }
}

/** An archive was on its way and no answer of the Mac's came back: it may have it. */
private fun unsure(e: Exception): Boolean =
    e is APIError.Transport && !e.unsent || e is APIError.Decoding || e is APIError.Http && e.status in 502..504

/** A room carried to another node (user #330) by way of a file in [dir]: [export]ed into it, then [import]ed there. */
suspend fun carryRoom(dir: File, title: String, node: String, export: suspend (File) -> Unit, import: suspend (File) -> RoomImported): RoomImport.Done {
    val file = withContext(Dispatchers.IO) { RoomArchiveFile.new(dir) }
    var sending = false
    return try {
        export(file)
        sending = true
        val made = import(file)
        RoomImport.Done(RoomCarry.imported(made, at = node), made.room.id)
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        RoomImport.Done(
            if (sending && unsure(e)) "没有收到 $node 的回答，“$title”可能已经搬过去，请先到 $node 上看群列表再决定要不要重试。"
            else "搬到 $node 失败：${e.message ?: e.javaClass.simpleName}",
        )
    } finally {
        RoomArchiveFile.drop(file)
    }
}

/** A picked archive copied into the app's cache, to be sent from there: a picker's stream may be anything, of any length. */
object RoomArchiveFile {
    /**
     * [open]'s bytes in a file of its own in [dir], in use (PhoneStorage) until [drop]. No more than [limit] is taken,
     * whatever [size] the picker's app gave (-1: none): it may be wrong. Blocking: on an IO thread.
     */
    fun take(dir: File, size: Long, limit: Long = RoomCarry.maxArchive, room: Long? = null, open: () -> InputStream?): File {
        if (size > limit) throw tooLarge(limit)
        val file = new(dir)
        try {
            if (size > (room ?: dir.usableSpace)) throw IOException("手机空间不够")
            (open() ?: throw IOException("读不了这个文件")).use { from ->
                file.outputStream().use { to ->
                    val chunk = ByteArray(64 * 1024)
                    var taken = 0L
                    while (true) {
                        val n = from.read(chunk)
                        if (n < 0) break
                        taken += n
                        if (taken > limit) throw tooLarge(limit)
                        to.write(chunk, 0, n)
                    }
                }
            }
            return file
        } catch (e: Throwable) {
            drop(file)
            throw e
        }
    }

    /** A place in [dir] for one archive, in use until [drop]; what one cut short left there before goes. */
    fun new(dir: File): File {
        // One still being sent is in use and stays.
        PhoneStorage.clear(listOf(dir))
        val file = File(dir, UUID.randomUUID().toString() + ".zip")
        PhoneStorage.hold(file)
        dir.mkdirs()
        return file
    }

    fun dir(caches: File): File = File(caches, "room-imports")

    /** [take] on an IO thread; cancelled as the file is handed back, nobody has it: let go here (review #4412). */
    suspend fun handed(take: suspend () -> File): File {
        var file: File? = null
        try {
            return withContext(Dispatchers.IO) { take().also { file = it } }
        } catch (e: Throwable) {
            file?.let(::drop)
            throw e
        }
    }

    fun drop(file: File) { file.delete(); PhoneStorage.release(file) }
}
