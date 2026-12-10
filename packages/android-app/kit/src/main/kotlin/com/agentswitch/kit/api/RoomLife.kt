package com.agentswitch.kit.api

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject

// A room's life (dispatch-rooms/phones.md, user #252/#253/#256): its members whose sessions have ended brought back at
// once (Resume / Resume All, the Mac's RoomsPage `needs`), and the time it dissolves by itself (`endsAt`), which the
// user may cancel. Setting or lengthening it is the dispatch's, not the phone's.

object RoomLife {
    /**
     * When a room dissolves by itself, said from [now] as the Mac says it (`Room.endsSays`): the minutes left, rounded,
     * at least 1 — `23 分钟后解散`; from 60 of them the hours, rounded — `5 小时后解散`; from 24 of those the days —
     * `3 天后解散`. Null when it does not.
     */
    fun says(endsAt: Long?, now: Long): String? {
        endsAt ?: return null
        val min = maxOf(1L, Math.round((endsAt - now) / 60_000.0))
        if (min < 60) return "$min 分钟后解散"
        val h = Math.round(min / 60.0)
        return if (h < 24) "$h 小时后解散" else "${Math.round(h / 24.0)} 天后解散"
    }

    /** The banner over an ended member or several: `@a @b 的会话已经结束。`; null when none has ended. */
    fun endedSays(detail: RoomDetail): String? = ended(detail).takeIf { it.isNotEmpty() }?.let { h -> h.joinToString(" ") { "@$it" } + " 的会话已经结束。" }

    /** The members seated now whose sessions have ended (the Mac's `.exited`); not those brought from another node, which had none here. */
    fun ended(detail: RoomDetail): List<String> = detail.sessions.filter { it.state == SeatState.Exited && !it.waitsForSession }.map { it.handle }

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
