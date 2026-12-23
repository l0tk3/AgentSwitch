package com.agentswitch.kit.api

import kotlinx.serialization.Serializable

/**
 * `GET /settings/trusted-folders/check?cwd=&harness=`: is the folder trusted already, may it be, and was it by the
 * user's word (`listed`; null from a service before it said so). A phone may ask this one thing only (lead #4523): the
 * list itself is the Mac's.
 */
@Serializable
data class TrustCheck(val trusted: Boolean = false, val allowed: Boolean, val listed: Boolean? = null)

suspend fun AgentSwitchAPI.trustCheck(cwd: String, harness: String): TrustCheck =
    get(listOf("settings", "trusted-folders", "check"), TrustCheck.serializer(), listOf(URLQueryItem("cwd", cwd), URLQueryItem("harness", harness)))

/**
 * The `Trust This Folder` box under a new session's folder (user #4186; the Mac's `NewSessionTrust`): ticked unless the
 * user took the tick off, greyed where there is nothing to choose. The folder opened is trusted by the service unless
 * the request says `trust: false` — which a service from before it ignores, trusting the folder all the same: only one
 * that says `listed: false` lets the tick be taken off.
 */
object NewSessionTrust {
    enum class Box {
        /** Not shown: an agent that does not ask, or no folder. */
        Hidden,

        /** Asked of the service, not answered yet. */
        Checking,

        /** The user's to tick. */
        Open,

        /** Ticked and greyed: trusted by the user's word already. */
        Listed,

        /** Unticked and greyed: not to be trusted as a whole. */
        Refused,

        /** The service cannot leave the folder untrusted, does not let a phone ask, or did not answer. */
        Unsure,
    }

    const val title = "Trust This Folder"

    /** The agents that ask about a folder themselves; the others start without the question. */
    fun asks(harness: String): Boolean = harness in setOf("claude-code", "codex", "grok", "agy", "antigravity", "pi")

    fun box(agent: String, folder: String, answered: Boolean, check: TrustCheck?): Box = when {
        !asks(agent) || folder.isEmpty() -> Box.Hidden
        !answered -> Box.Checking
        check == null -> Box.Unsure
        !check.allowed -> Box.Refused
        check.listed == null -> Box.Unsure
        check.listed -> Box.Listed
        else -> Box.Open
    }

    /** What is said beside the box. */
    fun note(box: Box): String? = when (box) {
        Box.Refused -> "This folder can't be trusted as a whole."
        Box.Unsure -> "Update the service on this Mac to change this."
        else -> null
    }

    fun shownTicked(box: Box, ticked: Boolean): Boolean = when (box) {
        Box.Listed -> true
        Box.Refused -> false
        else -> ticked
    }

    /** Taken off for an earlier folder, and not known to hold for this one: nothing is started, or it would be trusted. */
    fun blocks(box: Box, ticked: Boolean): Boolean = !ticked && (box == Box.Checking || box == Box.Unsure)

    /** The tick is taken off only where that holds; put back, always. */
    fun mayToggle(box: Box, ticked: Boolean): Boolean = box == Box.Open || blocks(box, ticked)

    /** What the start request carries: `false` only where the box could be unticked and was; null otherwise. */
    fun request(box: Box, ticked: Boolean): Boolean? = if (box == Box.Open && !ticked) false else null
}
