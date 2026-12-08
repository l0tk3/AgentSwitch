package com.agentswitch.kit.api

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

// A room's life (dispatch-rooms/phones.md, user #252/#253/#256): its members whose sessions have ended brought back at
// once (Resume / Resume All, the Mac's RoomsPage `needs`), and the time it dissolves by itself (`endsAt`), which the
// user may cancel. Setting or lengthening it is the dispatch's, not the phone's.

object RoomLife {
    /**
     * When a room dissolves by itself, said from [now]: `23 分钟后解散` under an hour, `5 小时后解散` under a day,
     * else `3 天后解散`; null when it does not.
     */
    fun says(endsAt: Long?, now: Long): String? {
        endsAt ?: return null
        val left = endsAt - now
        if (left <= 0) return "即将解散"
        val minute = 60_000L
        val hour = 60 * minute
        val day = 24 * hour
        return when {
            left < hour -> "${((left + minute - 1) / minute).coerceIn(1, 59)} 分钟后解散"
            left < day -> "${left / hour} 小时后解散"
            else -> "${left / day} 天后解散"
        }
    }

    /** The banner over an ended member or several: `@a @b 的会话已经结束。`; null when none has ended. */
    fun endedSays(detail: RoomDetail): String? = ended(detail).takeIf { it.isNotEmpty() }?.let { h -> h.joinToString(" ") { "@$it" } + " 的会话已经结束。" }

    /** The members seated now whose sessions have ended (the Mac's `.exited`). */
    fun ended(detail: RoomDetail): List<String> = detail.sessions.filter { it.state == SeatState.Exited }.map { it.handle }

    /** `Resume`, or `Resume All` for several. */
    fun resumeWord(count: Int): String = if (count > 1) "Resume All" else "Resume"

    const val resumeHelp = "用同一个会话、同一个目录恢复，席位不变。"
}

/** What `POST /rooms/:id/resume` did: the members brought back, and those that could not be with why. */
@Serializable
data class RoomResumed(val resumed: List<String> = emptyList(), val failed: List<Failure> = emptyList()) {
    @Serializable data class Failure(val handle: String, val error: String = "")

    /** Each one that failed, a line: `@handle：error`; null when none did. */
    val problem: String? get() = failed.takeIf { it.isNotEmpty() }?.joinToString("\n") { "@${it.handle}：${it.error}" }
}

@Serializable private class LifeReply(val room: RoomSummary)

/** Every member whose session has ended brought back (the same session, the same folder, the seat kept). */
suspend fun AgentSwitchAPI.resumeRoom(room: String): RoomResumed =
    perform("POST", listOf("rooms", room, "resume"), emptyList(), null, RoomResumed.serializer(), timeout = kotlin.time.Duration.parse("60s"))

/** The room no longer dissolves by itself (`{"endsAt": null}`). An older Mac says why it can not (400), as it said it. */
suspend fun AgentSwitchAPI.cancelDissolve(room: String): RoomSummary =
    send("PATCH", listOf("rooms", room), JsonObject(mapOf("endsAt" to JsonNull)), JsonObject.serializer(), LifeReply.serializer()).room
