package com.agentswitch.kit.api

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull

// The rooms' own settings on the Mac, one for all its rooms (`GET`/`PUT /rooms/settings`; docs/chatroom-v0.md, lead
// #2291, #4153): when a member Claude's safeguard flagged goes back (user #2286), and whether messages wait while an
// agent's input box holds text not sent (user #4150). The iPhone's `RoomSettings.swift`.

/**
 * `safeguardRewind`: a word this app does not know is the Mac's default (`stop`). `holdForDraft`: null from a Mac
 * before it — then there is no switch for it. `quietMentions`: global default for Reduce Interruptions in channels
 * (#5424; defaults to `false` on older Macs that omit it).
 */
@Serializable(with = RoomSettingsSerializer::class)
data class RoomSettings(
    val safeguardRewind: SafeguardRewind = SafeguardRewind.Stop,
    val holdForDraft: Boolean? = null,
    val quietMentions: Boolean = false,
) {
    /**
     * When a member Claude's safeguard flagged goes back to before the room's message it was answering: once the
     * safeguard has stopped its reply (`stop`, the Mac's default), or as soon as Claude Code falls back to another model
     * on the flag (`fallback`), going on with the model it had.
     */
    enum class SafeguardRewind(val raw: String) {
        Stop("stop"), Fallback("fallback");

        /** Its word, as the iPhone's and the Mac's pages say it. */
        val word: String get() = when (this) { Stop -> "After Stop"; Fallback -> "On Fallback" }

        /** What it does, in English as Settings is (user #4061, lead #4169). */
        val says: String get() = when (this) {
            Stop -> "When a safeguard stops a member's Claude Code, it goes back to before the room message it was answering, and that message isn't sent to it again. (Default)"
            Fallback -> "As soon as a safeguard makes a member's Claude Code switch models, it stops, goes back to before that message, and continues on the earlier model. If it can't switch, it goes back after the stop."
        }

        companion object {
            fun of(raw: String?): SafeguardRewind = entries.firstOrNull { it.raw == raw } ?: Stop
        }
    }

    /** One setting changed: only it is sent, so that what another device changed just now is not written over (lead #4153). */
    sealed class Change {
        data class Rewind(val to: SafeguardRewind) : Change()
        data class HoldForDraft(val on: Boolean) : Change()
        data class QuietMentions(val on: Boolean) : Change()

        internal val body: JsonObject get() = when (this) {
            is Rewind -> JsonObject(mapOf("safeguardRewind" to JsonPrimitive(to.raw)))
            is HoldForDraft -> JsonObject(mapOf("holdForDraft" to JsonPrimitive(on)))
            is QuietMentions -> JsonObject(mapOf("quietMentions" to JsonPrimitive(on)))
        }

        /** Whether `settings` already are so (nothing to send). */
        fun isIn(settings: RoomSettings): Boolean = when (this) {
            is Rewind -> settings.safeguardRewind == to
            is HoldForDraft -> settings.holdForDraft == on
            is QuietMentions -> settings.quietMentions == on
        }
    }

    companion object {
        /** Wait for Unsent Text (lead #4153). */
        const val holdWord = "Wait for Unsent Text"

        /** The sentence under it, for the way it is. */
        fun holdSays(on: Boolean): String =
            if (on) "Messages wait while an agent's input box has text you haven't sent."
            else "Messages are typed in right away, and text you haven't sent goes out with them. An unsent / command still holds them."

        /** Reduce Interruptions (#5424). */
        const val quietWord = "Reduce Interruptions"

        /** Short description under the global Reduce Interruptions switch. */
        fun quietSays(on: Boolean): String =
            if (on) "Agents only @you for key decisions, blockers, or direct replies. Individual channels can override this."
            else "Agents @you whenever they want your input. Turn on to limit @you to key decisions, blockers, or direct replies."
    }
}

internal object RoomSettingsSerializer : ObjectReader<RoomSettings>("RoomSettings") {
    override fun read(o: JsonObject) = RoomSettings(
        safeguardRewind = RoomSettings.SafeguardRewind.of(o.lenientString("safeguardRewind")),
        holdForDraft = (o["holdForDraft"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull,
        quietMentions = (o["quietMentions"] as? JsonPrimitive)?.takeIf { !it.isString }?.booleanOrNull ?: false,
    )
}

/**
 * The rooms' settings; null from a Mac before them (404: it has none). Read by itself (review #2333): one shared with a
 * reading begun before a change would answer with what was there before it.
 */
suspend fun AgentSwitchAPI.roomSettings(): RoomSettings? =
    try {
        get(listOf("rooms", "settings"), RoomSettings.serializer(), alone = true)
    } catch (e: APIError.Http) {
        if (e.status == 404) null else throw e
    }

/** One setting changed, alone; the settings as the Mac now has them. */
suspend fun AgentSwitchAPI.setRoomSetting(change: RoomSettings.Change): RoomSettings =
    send("PUT", listOf("rooms", "settings"), change.body, JsonObject.serializer(), RoomSettings.serializer())
