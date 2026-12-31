package com.agentswitch.kit.storage

import java.io.File
import java.nio.file.Files
import java.util.UUID

/**
 * What the app keeps on this phone that can go (user #1032: 手机 设置 里也加「存储」; the iPhone's `PhoneStorage.swift`):
 * copies of what the Mac has, read again when needed. Not the pairing, the settings, the passwords' lock, nor a file on
 * its way to the Mac (`uploads`).
 */
object PhoneStorage {
    enum class Part {
        /**
         * Files opened from the Mac or shared to another app (`agentswitch-files`; emptied at each start too), and a
         * room's archive on its way to the Mac (`room-imports`), in use until it is sent.
         */
        Files,

        /** The pages' last answers, shown at once and with no network ([ResponseCache], `responses`). */
        Pages,

        /** Pictures of a session's record opened whole; what a clearing moved aside and did not get to delete. */
        Temporary,
    }

    /** The folders of [part], under the app's cache directory. */
    fun folders(part: Part, caches: File): List<File> = when (part) {
        Part.Files -> listOf(File(caches, "agentswitch-files"), File(caches, "room-imports"))
        Part.Pages -> listOf(File(caches, "responses"))
        Part.Temporary -> listOf(File(caches, "record-pictures"), File(caches, "app-updates")) + caches.listFiles().orEmpty().filter { isAside(it.name) }
    }

    /** What the files under [folders] hold. A link counts nothing: what it leads to is kept elsewhere (review #4332). */
    fun bytes(folders: List<File>): Long = folders.sumOf(::bytes)

    private fun bytes(file: File): Long = when {
        isLink(file) -> 0
        file.isDirectory -> file.listFiles().orEmpty().sumOf(::bytes)
        else -> file.length()
    }

    private fun isLink(file: File): Boolean = Files.isSymbolicLink(file.toPath())

    /** [file] and all in it deleted; of a link, the link alone, never what it leads to (review #4332). */
    fun delete(file: File) {
        if (!isLink(file)) file.listFiles()?.forEach(::delete)
        file.delete()
    }

    /**
     * Gone, each folder whole — but what is in use ([hold], [lend]) and the folders it is in stay (review #1116, #1299).
     * What is in use is asked again for each thing as it is taken, not once at the start (review #1311): a picture opened
     * while the clearing is under way stays too. [before]: called as each thing is come to (tests).
     */
    fun clear(folders: List<File>, before: ((File) -> Unit)? = null) {
        for (folder in folders) take(folder, before)
    }

    private fun take(file: File, before: ((File) -> Unit)?) {
        before?.invoke(file)
        // A link by its own name, not by where it leads.
        val path = File(key(file.absoluteFile.parentFile), file.name).path
        // Asked and moved aside under the lock a hold takes: a hold either came first, and it stays, or comes after, and
        // finds the place empty to make again. The deleting, which may be long, is outside.
        var inside = false
        val gone = synchronized(lock) {
            val now = clock()
            lent.values.removeAll { it <= now }
            val used = held.keys + lent.keys
            // A folder it is in may have been taken into use since it was come to (review #4332).
            if (used.any { it == path || path.startsWith("$it/") }) return
            inside = !isLink(file) && used.any { it.startsWith("$path/") }
            if (inside) null else aside(file)
        }
        if (inside) file.listFiles().orEmpty().forEach { take(it, before) } else gone?.let(::delete)
    }

    private const val asidePrefix = ".cleared-"
    private val asideName = Regex("""\.cleared-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}""")

    /** A name [aside] gives, and only that (review #1329). */
    internal fun isAside(name: String): Boolean = asideName.matches(name)

    /** [file] renamed beside itself, out of every path a hold may name; null when it is not there. */
    private fun aside(file: File): File? = File(file.absoluteFile.parentFile, asidePrefix + UUID.randomUUID()).takeIf { file.renameTo(it) }

    // MARK: in use

    private val lock = Any()
    private val held = HashMap<String, Int>()

    /** Until when each file handed to another app is left to it. */
    private val lent = HashMap<String, Long>()
    internal var clock: () -> Long = System::currentTimeMillis

    /** [file] — a file or a folder, there yet or not — is in use until [release]: a clearing leaves it. */
    fun hold(file: File) { val k = key(file); synchronized(lock) { held[k] = (held[k] ?: 0) + 1 } }

    fun release(file: File) {
        val k = key(file)
        synchronized(lock) { val n = held[k] ?: 0; if (n > 1) held[k] = n - 1 else held.remove(k) }
    }

    /**
     * [file] was handed to another app (its viewer, the share sheet), which reads it when it likes and never says it is
     * done: left to it for [ms]. The iPhone's viewer is within the app and says so.
     */
    fun lend(file: File, ms: Long = lentFor) { val k = key(file); synchronized(lock) { lent[k] = maxOf(lent[k] ?: 0, clock() + ms) } }

    /** How long a file handed to another app is kept for it. */
    const val lentFor = 10 * 60_000L

    /** One path for one place, its folders' links followed, whether it is there yet or not. */
    internal fun key(file: File): String = file.canonicalPath
}
