package com.agentswitch.android.files

import android.content.Context
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import com.agentswitch.kit.storage.PhoneStorage
import java.io.File
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * The files a page fetched from the Mac: each download in a folder of its own under [dir], never one that was there
 * before. A copy handed to another app is read by it when it likes: the same path fetched again, from another Mac too,
 * must not become what that app was given (review #4518). They are the page's while it is open; then they go, but for one
 * handed out ([PhoneStorage.lend]), which goes at a later download or the app's next start. Main thread.
 */
class Downloads(private val dir: File) {
    private val mine = HashSet<File>()
    private var closed = false

    /** [fetch] writes the file called [name]: that file. One that does not come whole leaves nothing. */
    suspend fun take(name: String, fetch: suspend (File) -> Unit): File {
        if (closed) throw CancellationException("the page is closed")
        val file = File(File(dir, UUID.randomUUID().toString()), name)
        val own = file.parentFile!!
        PhoneStorage.hold(own)
        mine += own
        try {
            withContext(Dispatchers.IO) {
                // What was handed out long enough ago goes now.
                PhoneStorage.clear(listOf(dir))
                own.mkdirs()
            }
            fetch(file)
            if (closed) throw CancellationException("the page is closed")
            return file
        } catch (e: Throwable) {
            drop(file)
            throw e
        }
    }

    /** [file] is not needed any more. */
    fun drop(file: File) = letGo(file.parentFile!!)

    /** The page is closed. */
    fun close() {
        closed = true
        mine.toList().forEach(::letGo)
    }

    private fun letGo(own: File) {
        if (mine.remove(own)) PhoneStorage.release(own)
        PhoneStorage.clear(listOf(own))
    }
}

/** This page's [Downloads], let go as it closes. [kind]: whose they are, a folder under [FileCache.root]. */
@Composable
fun rememberDownloads(kind: String): Downloads {
    val context: Context = LocalContext.current
    val downloads = remember { Downloads(File(FileCache.root(context), kind)) }
    DisposableEffect(downloads) { onDispose { downloads.close() } }
    return downloads
}
