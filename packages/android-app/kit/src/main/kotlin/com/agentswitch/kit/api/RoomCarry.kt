package com.agentswitch.kit.api

import java.io.File
import kotlinx.serialization.Serializable

// A room carried to another node (user #328, #330; docs/chatroom-v0.md §13.5; the Mac's RoomCarry.swift): the whole of
// it as one zip from the node it is on, made a new room on another; the room it came from stays as it is. Its members
// come along with their names, faces and avatars, without sessions: one of the new node's takes a seat.

/** What an import made: the new room, how many files came with it, how many of its messages' files were gone. */
@Serializable
data class RoomImported(val room: RoomSummary, val files: Int = 0, val missing: Int = 0)

@Serializable private class TakeSeatBody(val terminal: String)
@Serializable private class TakenSeat(val seat: RoomSeat)

/** The room as one zip archive (`GET /rooms/:id/export`), to be imported on another node or kept. */
suspend fun AgentSwitchAPI.exportRoom(id: String): ByteArray = bytes(listOf("rooms", id, "export"))

/**
 * An archive made a new room on this node (`POST /rooms/import`); the room it came from is not touched. Sent from the
 * file as it is read, never whole in memory: the Mac takes up to [RoomCarry.maxArchive] (review #4395).
 */
suspend fun AgentSwitchAPI.importRoom(archive: File): RoomImported {
    val endpoint = endpoints.endpoint()
    val base = request("POST", endpoint, listOf("rooms", "import"), emptyList(), null, timeout = AgentSwitchAPI.fileSendTimeout)
    try {
        val (data, response) = transport.upload(base.copy(headers = base.headers + ("Content-Type" to "application/octet-stream")), archive) { }
        return AgentSwitchAPI.decode(data, response, RoomImported.serializer())
    } catch (error: APIError) {
        if (error.isNetworkFailure) endpoints.reportFailure(endpoint)
        throw error
    }
}

/** The same, of a room just exported from another node ([exportRoom]). */
suspend fun AgentSwitchAPI.importRoom(archive: ByteArray): RoomImported =
    perform("POST", listOf("rooms", "import"), emptyList(), archive, RoomImported.serializer(),
        timeout = AgentSwitchAPI.uploadTimeout, contentType = "application/octet-stream")

/** A session running on this node takes a seat brought from another node: its name, face and what it said stay. */
suspend fun AgentSwitchAPI.takeSeat(handle: String, room: String, terminal: String): RoomSeat =
    send("POST", listOf("rooms", room, "seats", handle, "terminal"), TakeSeatBody(terminal), TakeSeatBody.serializer(), TakenSeat.serializer()).seat

object RoomCarry {
    /** The most an archive may be (`MAX_ZIP`, the service's rooms/zip.ts). */
    const val maxArchive = 1024L * 1024 * 1024

    /** `<name>.agentswitch-room.zip`, as the service names it: what a file name may not hold made a space. */
    fun archiveName(room: String): String {
        val clean = room.map { if (it in "/\\:*?\"<>|" || it.isISOControl()) ' ' else it }.joinToString("")
            .split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
        return "${if (clean.isEmpty()) "room" else clean.take(80)}.agentswitch-room.zip"
    }

    /** What an import made, in a sentence. `at`: the node it was moved to; null: imported here from a file. */
    fun imported(done: RoomImported, at: String?): String = buildString {
        append(if (at != null) "已搬到 $at：新群“${done.room.name}”" else "已导入为新群“${done.room.name}”")
        if (done.files > 0) append("，带了 ${done.files} 个文件")
        append("。")
        if (done.missing > 0) append("有 ${done.missing} 个附件在原节点上已经不在了。")
        append("原来的成员保留名字和头像，还没有会话：点成员头像，给它换一个${if (at == null) "这个节点" else "那个节点"}上的会话。")
        if (at != null) append("这里的群保持原样。")
    }

    /** The members brought from another node that have no session here yet; empty: none. */
    fun brought(detail: RoomDetail): List<RoomSeat> = detail.sessions.filter { it.waitsForSession }

    /** `@a @b 是跟着群从 X 搬来的…` for the room's banner (the Mac's `needs`); null when there are none. */
    fun broughtSays(detail: RoomDetail): String? {
        val seats = brought(detail).takeIf { it.isNotEmpty() } ?: return null
        val nodes = seats.mapNotNull { it.from }.toSortedSet().joinToString("、")
        return seats.joinToString(" ") { "@${it.handle}" } + " 是跟着群从 $nodes 搬来的，这里还没有会话，消息送不到它们。"
    }

    const val broughtHelp = "点它的头像，在卡片里给它换一个这个节点上正在运行的会话；名字、头像和说过的话都不变。"

    /** On a brought member's card. */
    fun cardSays(from: String?): String = "跟着群从 ${from ?: "另一个节点"} 搬来，这里还没有它的会话。给它一个这个节点上正在运行的会话，名字、头像和说过的话都不变。"
}
