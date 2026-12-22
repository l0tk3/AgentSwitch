package com.agentswitch.kit.api

import kotlin.time.Duration.Companion.seconds
import kotlinx.serialization.Serializable

// Settings › Storage (docs/files-v0.md §17, user #1031, #1034; the iPhone's `StorageRoutes.swift`): what the Mac's
// service measures and clears — each room's shared folder, its caches and what nobody owns any more. Said in the app's
// own words, by each place's `key` and each outcome's `code` (user #1752, lead #1758): the service's `label`, `busy`,
// `error` and `left` only for a key or a code the app does not know.

/** `GET /storage`. */
@Serializable
data class StorageReport(val rooms: List<Room> = emptyList(), val places: List<Place> = emptyList()) {
    @Serializable
    data class Room(val id: String, val name: String, val bytes: Long = 0, val files: Int = 0)

    /** `group`: `cache` or `orphan`. `busy`: why it cannot be cleared now (an update being downloaded); null: it can. */
    @Serializable
    data class Place(val key: String, val group: String, val label: String = "", val note: String = "", val bytes: Long = 0, val items: Int = 0, val busy: String? = null) {
        /** Its name as the app says it (user #1752): by its key; the service's label for one the app does not know. */
        val name: String get() = StorageWords.name(key) ?: label

        /** Why it cannot be cleared now, as the app says it: by its key; the service's words for another. */
        val busyWords: String? get() = busy?.let { if (key == "release-update") "Updating" else it }

        val clearable: Boolean get() = busy == null && bytes > 0
    }

    /** The rooms, the largest first (the service sorts them; kept so whatever it sends). */
    val roomsBySize: List<Room> get() = rooms.sortedWith(compareByDescending<Room> { it.bytes }.thenBy { it.name })
    val caches: List<Place> get() = places.filter { it.group == "cache" }
    val orphans: List<Place> get() = places.filter { it.group == "orphan" }
}

/** `POST /storage/clear`. */
@Serializable
data class StorageCleared(val results: List<Result> = emptyList(), val report: StorageReport = StorageReport()) {
    /**
     * [code]: why it was not cleared (lead #1758): `absent`, `starting`, `updating`, `failed`; null from a Mac before.
     * [left]: why some of it stayed; [held]: the same by code and count (`pictures`, `no-copies`, `unsure`, `trash`).
     */
    @Serializable
    data class Result(
        val key: String, val bytes: Long = 0, val items: Int = 0,
        val error: String? = null, val code: String? = null, val left: String? = null, val held: List<Held>? = null,
    )

    @Serializable
    data class Held(val code: String, val count: Int = 0)

    val freed: Long get() = results.sumOf { it.bytes }

    /** What to say of each place that did not all go: `Name: why` — by code, the service's words where the app knows none. */
    fun problems(names: Map<String, String>): List<String> = results.flatMap { r ->
        val name = names[r.key] ?: StorageWords.name(r.key) ?: r.key
        val error = r.error?.let { said -> r.code?.let(StorageWords::refused) ?: said }
        val known = r.held.orEmpty().mapNotNull { StorageWords.held(it.code, it.count) }
        val left = if (known.isNotEmpty() && known.size == r.held?.size) known.joinToString(" ") else r.left
        listOfNotNull(error, left).map { "$name: $it" }
    }
}

/** `POST /rooms/:id/files/remove`: each path's outcome, and what it freed. */
@Serializable
data class RoomFilesRemoved(val results: List<Result> = emptyList(), val freed: Long = 0) {
    /** [code]: why it was not deleted (lead #1808): `no-folder`, `bad-path`, `record`, `gone`, `not-file`, `failed`. */
    @Serializable
    data class Result(val path: String, val size: Long? = null, val error: String? = null, val code: String? = null) {
        /** Why it was not deleted, in the app's words; the service's for a code the app does not know. */
        val errorWords: String? get() = error?.let { said -> code?.let(StorageWords::notRemoved) ?: said }
    }
}

@Serializable
private data class StorageKeysBody(val keys: List<String>)

@Serializable
private data class RoomPathsBody(val paths: List<String>)

/** The Mac's storage, measured anew; a Mac from before it answers 404 ([StorageWords.older]). */
suspend fun AgentSwitchAPI.storage(): StorageReport =
    perform("GET", listOf("storage"), emptyList(), null, StorageReport.serializer(), timeout = 60.seconds, alone = true)

/** The places of [keys] cleared, in the service's own order; one clearing at a time (409 while another runs). */
suspend fun AgentSwitchAPI.clearStorage(keys: List<String>): StorageCleared =
    send("POST", listOf("storage", "clear"), StorageKeysBody(keys), StorageKeysBody.serializer(), StorageCleared.serializer(), timeout = 300.seconds)

/** Files of a room's shared folder deleted, by their paths as [roomFiles] lists them. */
suspend fun AgentSwitchAPI.removeRoomFiles(paths: List<String>, room: String): RoomFilesRemoved =
    send("POST", listOf("rooms", room, "files", "remove"), RoomPathsBody(paths), RoomPathsBody.serializer(), RoomFilesRemoved.serializer(), timeout = 120.seconds)

/** The page's sentences, in the app's words (user #1752), and the quick picks of a room's files. */
object StorageWords {
    data class Question(val title: String, val message: String)

    /** `1.2 GB · 34 files`. */
    fun room(room: StorageReport.Room): String = "${FileSize.short(room.bytes)} · ${count(room.files, "file")}"

    fun freed(bytes: Long): String = "Freed ${FileSize.short(bytes)}."

    /** A Mac whose service has no `/storage`. */
    const val older = "Update the Mac to see and clear its storage here."

    /** A Mac whose service cannot delete a room's files. */
    const val olderFiles = "Update the Mac to delete a channel's files here."

    /** A place's name by its key (user #1752); null for one the app does not know. */
    fun name(key: String): String? = when (key) {
        "release-update" -> "Downloaded Updates"
        "kept-pictures" -> "Session Image Copies"
        "attachments" -> "Closed Terminal Attachments"
        "uploads" -> "Unsent Uploads"
        "terminal-files" -> "Closed Terminal Config Files"
        "room-folders" -> "Deleted Channel Folders"
        else -> null
    }

    /** Why a place was not cleared, by its code (lead #1758); null for one the app does not know. */
    fun refused(code: String): String? = when (code) {
        "clearing" -> "Already clearing. Try again in a moment."
        "absent" -> "Not on this Mac."
        "starting" -> "The Mac is still reconnecting its terminals. Try again in a moment."
        "updating" -> "An update is downloading or waiting to install. Try again once it is installed."
        "failed" -> "Could not be cleared."
        else -> null
    }

    /** Why some of a place stayed, by its code and how many (lead #1758); null for a code the app does not know. */
    fun held(code: String, n: Int): String? = when (code) {
        "pictures" -> "Kept attachments from ${count(n, "terminal")}: they hold pictures no copy could be made of."
        "no-copies" -> "Kept attachments from ${count(n, "terminal")}: they hold pictures this Mac keeps no copies of, and old sessions would lose them."
        "unsure" -> "Kept the files of ${count(n, "terminal")} that may still be in use."
        "trash" -> "${count(n, "folder")} could not be moved to the Trash and stayed."
        else -> null
    }

    /** Why a file of a room's shared folder was not deleted, by its code (lead #1808); null for one the app does not know. */
    fun notRemoved(code: String): String? = when (code) {
        "no-folder" -> "The channel has no shared folder yet."
        "bad-path" -> "Not a path in the shared folder."
        "record" -> "The channel's own record; not deleted."
        "gone" -> "Already gone."
        "not-file" -> "Not a file."
        "failed" -> "Could not be deleted."
        else -> null
    }

    /**
     * Why a clearing or a deleting did not go through. Sent but not answered (the network went, or it took too long),
     * the Mac may have done it all the same: said so, not that nothing went. [not]: `Not cleared`, `Not deleted`.
     */
    fun failure(e: Exception, not: String): String {
        val why = e.message ?: e.javaClass.simpleName
        return if (e is APIError.Transport && !e.unsent) "No answer from the Mac; it may still have finished. $why" else "$not: $why"
    }

    /** `1 file`, `3 files`. */
    internal fun count(n: Int, one: String): String = "$n $one${if (n == 1) "" else "s"}"

    /** The question before a place is cleared: the shared folders of deleted rooms go to the Trash, the rest is gone. */
    fun clearQuestion(places: List<StorageReport.Place>): Question {
        val title = if (places.size == 1) "Clear ${places[0].name}?" else "Clear These ${places.size} Items?"
        val trash = places.any { it.key == "room-folders" }
        val gone = places.any { it.key != "room-folders" }
        val then = when {
            trash && gone -> "Deleted channel folders go to the Trash; the rest cannot be recovered."
            trash -> "The folders go to the Trash, where they can be restored."
            else -> "This cannot be undone."
        }
        return Question(title, "About ${FileSize.short(places.sumOf { it.bytes })} will be freed. $then")
    }

    /** `Move to Trash` when all that goes is the shared folders of deleted rooms. */
    fun clearWord(places: List<StorageReport.Place>): String =
        if (places.isNotEmpty() && places.all { it.key == "room-folders" }) "Move to Trash" else "Clear"

    fun removeQuestion(count: Int, bytes: Long): Question =
        Question("Delete ${count(count, "file")} (${FileSize.short(bytes)})?", "This cannot be undone.")

    /** `All Pictures`: the pictures among the files. */
    fun pictures(files: List<RoomFile>): Set<String> = files.filter { RoomFilePath.isPicture(it.path) }.mapTo(HashSet()) { it.path }

    /** `Older Than 30 Days`: the files last changed 30 days or more before [now] (ms since 1970). */
    fun older(files: List<RoomFile>, days: Int = 30, now: Long = System.currentTimeMillis()): Set<String> {
        val edge = now - days * 86_400_000L
        return files.filter { it.modifiedAt <= edge }.mapTo(HashSet()) { it.path }
    }
}
