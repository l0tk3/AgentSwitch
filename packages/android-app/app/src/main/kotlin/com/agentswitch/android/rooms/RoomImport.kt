package com.agentswitch.android.rooms

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.RoomCarry
import com.agentswitch.kit.api.RoomImported
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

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

    /** Another Mac. */
    fun reset() { turn += 1; run += 1; busy = false; done = null }

    /** Read by the user. */
    fun seen() { done = null }

    /** [read] the archive, named [name], and [send] it; [refresh] the list before what came of it is said. */
    fun start(from: Int, name: String, read: suspend () -> ByteArray, send: suspend (ByteArray) -> RoomImported, refresh: suspend () -> Unit) {
        if (from != turn || busy) return
        val mine = ++run
        busy = true
        done = null
        scope.launch {
            // Past this the Mac may have it, whatever is heard back.
            var sending = false
            val came = try {
                val archive = read()
                // Picked on one Mac, read as another was chosen: not sent.
                if (run != mine) return@launch
                sending = true
                val made = send(archive)
                Done(RoomCarry.imported(made, at = null), made.room.id)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val lost = sending && (e is APIError.Transport && !e.unsent || e is APIError.Decoding || e is APIError.Http && e.status in 502..504)
                Done(if (lost) "没有收到 Mac 的回答，$name 可能已经导入，请先看群列表再决定要不要重试。" else "导入 $name 失败：${e.message ?: e.javaClass.simpleName}")
            }
            if (run != mine) return@launch
            if (sending) refresh()
            if (run != mine) return@launch
            busy = false
            done = came
        }
    }
}
