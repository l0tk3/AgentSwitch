package com.agentswitch.kit.storage

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.RoomClear
import com.agentswitch.kit.api.URLQueryItem
import com.agentswitch.kit.support.KitJson
import java.io.File
import java.security.MessageDigest
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer

/**
 * The last answers to the reads a page opens with (docs/app-v0.md §5, 慢网络; user #804): the terminals, the
 * sessions, the rooms, a room with its latest messages, a session's latest record. Kept as the Mac sent them, one file
 * each, under the app's cache folder and the Mac's fingerprint, so a page shows the last copy at once — marked as old
 * — and takes the new one when it comes, and can still be read with no network. Other Macs' copies are not mixed in;
 * the system may clear the cache folder, which only costs the first paint. Swift's `ResponseCache`.
 */
class ResponseCache(val folder: File) {
    companion object {
        /** One for all: a Mac's folder may have more than one of these over it (its API made anew). */
        private val lock = Any()
        private const val FLOORS = "cleared.json"

        /** Under `/rooms`, but no room: nothing reads these back, and the topics hold what was said (review #4630). */
        private val notRooms = setOf("attention", "search", "avatars", "topics", "settings", "models")
        private val floorsOf = MapSerializer(String.serializer(), Int.serializer())

        /** The Mac's own folder under [caches] (the app's cache directory). */
        fun forMac(caches: File, fingerprint: String): ResponseCache =
            ResponseCache(File(File(caches, "responses"), fingerprint.take(16).lowercase()))

        /**
         * Whether a read is kept: a page's first read, not a later page of it (`before`), nor only what is new
         * (`after`, RoomReads: kept, it would be the room at the next start), nor anything else.
         */
        fun keeps(path: List<String>, query: List<URLQueryItem>): Boolean {
            if (query.any { it.name == "before" || it.name == "q" || it.name == "after" }) return false
            return when (path.size) {
                1 -> path[0] in setOf("terminals", "sessions", "rooms")
                2 -> path[0] == "rooms" && path[1] !in notRooms
                4 -> path[0] == "sessions" && path[3] == "record"
                else -> false
            }
        }
    }

    private fun file(path: List<String>): File {
        val digest = MessageDigest.getInstance("SHA-256").digest(path.joinToString("/").toByteArray()).joinToString("") { "%02x".format(it) }
        return File(folder, digest.take(32) + ".json")
    }

    /**
     * What is kept goes in by here. An answer from before a clearing ([cleared]) that comes after it does not put back
     * what is gone: the rooms' list without that room's last words, the room itself not at all.
     */
    fun save(data: ByteArray, path: List<String>) = synchronized(lock) {
        if (path == listOf("rooms")) dropTopics()
        current(data, path)?.let { write(it, file(path)) } ?: Unit
    }

    /** What a version before this one kept of the topics, by the same rule as a room. */
    private fun dropTopics() { file(listOf("rooms", "topics")).delete() }

    private fun current(data: ByteArray, path: List<String>): ByteArray? {
        if (path.firstOrNull() != "rooms") return data
        val floors = floors().ifEmpty { return data }
        return try {
            when (path.size) {
                1 -> RoomClear.inList(data, floors)
                2 -> floors[path[1]].let { if (it == null || RoomClear.upTo(data) >= it) data else null }
                else -> data
            }
        } catch (_: Exception) { null }
    }

    /**
     * [room]'s messages up to [upTo] were cleared (user #4555): what is kept from before goes from the disk, and is not
     * written again by an answer that comes late. Kept with this Mac's copies, over a restart; never back to a lower one.
     */
    fun cleared(room: String, upTo: Int) = synchronized(lock) {
        dropTopics()
        val floors = floors()
        if ((floors[room] ?: -1) >= upTo) return@synchronized
        write(KitJson.encodeToString(floorsOf, floors + (room to upTo)).toByteArray(), File(folder, FLOORS))
        for (path in listOf(listOf("rooms", room), listOf("rooms"))) {
            val target = file(path)
            if (!target.exists()) continue
            val at = target.lastModified()
            val left = try { current(target.readBytes(), path) } catch (_: Exception) { null }
            if (left == null) { target.delete(); continue }
            write(left, target)
            // As old as it was: the page says from when it is.
            target.setLastModified(at)
        }
    }

    /** How far each room of this Mac was cleared, as last known. */
    private fun floors(): Map<String, Int> = try {
        File(folder, FLOORS).takeIf { it.exists() }?.let { KitJson.decodeFromString(floorsOf, it.readText()) }.orEmpty()
    } catch (_: Exception) { emptyMap() }

    /** Written whole (a temporary file renamed over the old one). */
    private fun write(data: ByteArray, target: File) {
        try {
            folder.mkdirs()
            val temp = File.createTempFile(".${target.name}", ".tmp", folder)
            temp.writeBytes(data)
            if (!temp.renameTo(target)) temp.delete()
        } catch (_: Exception) { }
    }

    /** The bytes kept for [path] and when they came (ms since 1970). */
    fun load(path: List<String>): Pair<ByteArray, Long>? = try {
        val f = file(path)
        if (f.exists()) synchronized(lock) { current(f.readBytes(), path) }?.let { it to f.lastModified() } else null
    } catch (_: Exception) { null }

    /** A Mac removed or paired again: nothing of it stays. */
    fun clear() {
        PhoneStorage.delete(folder)
    }
}

/**
 * Reads asked for again while the same one is on its way share its answer (user #804: 同一请求合并). And the reads of
 * the same thing are taken in the order they were sent (review #2590, #2593): one sent before and answered after a
 * later one (it went out on the network before, which was slow to give up) is not let over that later answer — its
 * caller gets the later one, and the cache keeps that; its failure is the later answer too, not an error to show.
 *
 * The order is that of the requests that go out, not of their callers (review #2622): a read that joins one on its
 * way gets what that one gives. A `304` says only that the version asked about is still the one (review #2622): it is
 * given to a read that asked about the same, and to another only with that version's whole answer; with neither, that
 * read is sent again. What is known of a thing is kept only while a read of it is out (review #2623): nothing older
 * is left to hold back once the last is in.
 */
class ReadCoalescer {
    private val lock = Any()
    private val running = HashMap<String, CompletableDeferred<Pair<ByteArray, HTTPResponse>>>()

    /** Counts the reads sent. */
    private var sent = 0L

    /** What is known of a thing read while reads of it are out. */
    private class Seen {
        /** The reads of it on their way. */
        val out = HashSet<Long>()

        /** The latest read of it whose answer was taken, and that answer (a 2xx or a 304). */
        var ticket = 0L
        var latest: Pair<ByteArray, HTTPResponse>? = null

        /** The version that answer says is the one: a 2xx's `ETag`, the `If-None-Match` a 304 said yes to. */
        var version: String? = null

        /** A 2xx of that version, when one came. */
        var whole: Pair<ByteArray, HTTPResponse>? = null
    }

    private val seen = HashMap<String, Seen>()

    /** How many things are known of now (tests: none once no read is out). */
    internal val known: Int get() = synchronized(lock) { seen.size }

    /**
     * A GET of [resource] (its path and query as they go out: [resource]) with the request [key] (address, headers):
     * one already on its way with the same key is joined; else [send] goes out, and its answer is taken in order.
     * [asked]: the request's `If-None-Match`. [keep] is told the 2xx taken as the latest (under the lock, so a late
     * one cannot write over it).
     */
    suspend fun read(
        key: String, resource: String, asked: String?,
        send: suspend (again: Boolean, bare: Boolean) -> Pair<ByteArray, HTTPResponse>,
        keep: (Pair<ByteArray, HTTPResponse>) -> Unit = {},
    ): Pair<ByteArray, HTTPResponse> =
        run(key) { inOrder(resource, asked, send, keep) }

    /**
     * What a read's answer comes to: [answer] for its caller, or (null) it is asked once more — [bare]: without
     * `If-None-Match` — or, [spent], it may be asked no more.
     */
    private class Next(val answer: Pair<ByteArray, HTTPResponse>?, val bare: Boolean = false, val spent: Boolean = false)

    private suspend fun inOrder(
        resource: String, asked: String?,
        send: suspend (again: Boolean, bare: Boolean) -> Pair<ByteArray, HTTPResponse>,
        keep: (Pair<ByteArray, HTTPResponse>) -> Unit,
    ): Pair<ByteArray, HTTPResponse> {
        var again = 0
        var asking = asked
        while (true) {
            val ticket = synchronized(lock) { (++sent).also { seen.getOrPut(resource) { Seen() }.out.add(it) } }
            try {
                val answer = try {
                    send(again > 0, asking == null && asked != null)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    // Overtaken (review #2593): the later answer stands; with none this read can be given, it asks again.
                    if (!overtaken(resource, ticket)) throw e
                    given(resource, asking)?.let { return it }
                    if (again++ >= tries) {
                        // Its last try lost on the way, after a later read was taken (review #2741): a page with a
                        // copy keeps it, as when that try brings what is known to be old; a first read is told.
                        if (asked != null && e is APIError.Transport) return ByteArray(0) to HTTPResponse(304)
                        throw e
                    }
                    continue
                }
                val next = take(resource, ticket, asking, answer, keep, last = again >= tries)
                next.answer?.let { return it }
                if (next.spent) {
                    // Asked again as often as it may be, and still overtaken (review #2652, #2716): what it brought is
                    // known to be old, and is not given. A caller with a copy keeps it (a 304); one with none (a first
                    // read) is told to read again, not that nothing changed.
                    if (asked != null) return ByteArray(0) to HTTPResponse(304)
                    throw APIError.Transport("读到的已过时，再读一次")
                }
                if (next.bare) asking = null
                again += 1
            } finally {
                synchronized(lock) {
                    val s = seen[resource]
                    if (s != null) {
                        s.out.remove(ticket)
                        if (s.out.isEmpty()) seen.remove(resource)
                    }
                }
            }
        }
    }

    private fun overtaken(resource: String, ticket: Long): Boolean = synchronized(lock) { (seen[resource]?.ticket ?: 0L) > ticket }

    private fun given(resource: String, asked: String?): Pair<ByteArray, HTTPResponse>? = synchronized(lock) { seen[resource]?.let { given(it, asked) } }

    /** What [ticket]'s read gives, or that it is asked once more. */
    private fun take(
        resource: String, ticket: Long, asked: String?, answer: Pair<ByteArray, HTTPResponse>,
        keep: (Pair<ByteArray, HTTPResponse>) -> Unit, last: Boolean,
    ): Next =
        synchronized(lock) {
            val s = seen.getOrPut(resource) { Seen() }
            val status = answer.second.statusCode
            val ok = status in 200..299 || status == 304
            if (ticket > s.ticket) {
                if (!ok) return Next(answer)
                if (status == 304) {
                    // Another version came in whole while this was out (review #2655): what this one asked about is the
                    // one again, and a page may have taken the other — read whole.
                    if (!last && s.version != null && s.version != asked) return Next(null, bare = true)
                    if (asked == null || s.version != asked) s.whole = null
                    s.version = asked
                } else {
                    s.version = answer.second.header("ETag")
                    s.whole = answer
                    keep(answer)
                }
                s.ticket = ticket
                s.latest = answer
                return Next(answer)
            }
            // A later read was taken meanwhile: this one stands only when it says the same version.
            val version = s.version
            if (ok && version != null) {
                if (status == 304 && asked == version) return Next(answer)
                if (status != 304 && answer.second.header("ETag") == version) {
                    if (s.whole == null) { s.whole = answer; keep(answer) }
                    return Next(answer)
                }
            }
            given(s, asked)?.let { return Next(it) }
            Next(null, spent = last)
        }

    /** What a read overtaken by [s]'s latest is given: that answer, or the whole answer of its version; null: neither fits. */
    private fun given(s: Seen, asked: String?): Pair<ByteArray, HTTPResponse>? {
        val latest = s.latest ?: return null
        if (latest.second.statusCode != 304) return latest
        if (asked != null && asked == s.version) return latest
        return s.whole
    }

    companion object {
        /** How many times a read overtaken by an answer it cannot be given asks again before it is given its own. */
        private const val tries = 2

        /**
         * What is read, wherever from: the path and the query as they go out, encoded (review #2624: a folder named
         * `/docs&hidden=1` is not `/docs` with `hidden=1`), without the address.
         */
        fun resource(url: String): String {
            val host = url.indexOf("://").let { if (it < 0) 0 else it + 3 }
            val path = url.indexOf('/', host)
            return if (path < 0) "/" else url.substring(path)
        }
    }

    private suspend fun run(key: String, body: suspend () -> Pair<ByteArray, HTTPResponse>): Pair<ByteArray, HTTPResponse> {
        val (deferred, mine) = synchronized(lock) {
            running[key]?.let { it to false } ?: CompletableDeferred<Pair<ByteArray, HTTPResponse>>().also { running[key] = it }.let { it to true }
        }
        if (!mine) {
            return try {
                deferred.await()
            } catch (e: CancellationException) {
                // The one who asked first gave up (left its page): ask it ourselves, unless we are going too.
                if (!currentCoroutineContext().isActive) throw e
                run(key, body)
            }
        }
        try {
            val answer = body()
            deferred.complete(answer)
            return answer
        } catch (e: CancellationException) {
            deferred.cancel(e)
            throw e
        } catch (e: Throwable) {
            deferred.completeExceptionally(e)
            throw e
        } finally {
            synchronized(lock) { if (running[key] === deferred) running.remove(key) }
        }
    }
}

/** The sessions list as last read (ResponseCache). */
fun com.agentswitch.kit.api.AgentSwitchAPI.cachedSessions(): List<com.agentswitch.kit.api.SessionSummary>? =
    cached(listOf("sessions"), com.agentswitch.kit.api.SessionList.serializer())?.first?.sessions
