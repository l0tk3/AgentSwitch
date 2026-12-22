package com.agentswitch.kit.api

import kotlin.time.Duration
import kotlin.time.Duration.Companion.minutes
import kotlinx.serialization.Serializable

// Restarted on the agent's version there is now (docs/terminal-v0.md「agent 更新后重启到新版本」, user #4059, lead #4085):
// a terminal still running the build its agent had before an update says `outdated`; asked first (`restartPlan`), the
// Mac says which restart now, which wait for their rest and which are left as they are; confirmed (`restart`), each at
// rest goes on with the same conversation on the new build, a busy one once it rests (`restartPending`, called off
// with `cancelRestart`). The words are English, as the Mac's (lead #4062).

/** What a restart would do, before it is confirmed. */
@Serializable
data class RestartPlan(
    val restarts: List<Item> = emptyList(),
    val waits: List<Item> = emptyList(),
    val skipped: List<Item> = emptyList(),
    /** The Mac's own words for what happens. */
    val confirm: String? = null,
) {
    /** A terminal in the plan; `reason`: why it waits or is left (English, the Mac's). */
    @Serializable
    data class Item(val id: String, val name: String = "", val code: String? = null, val reason: String? = null)

    /** The terminals a confirm asks for: those restarted now and those that wait for their rest. */
    val ids: List<String> get() = (restarts + waits).map { it.id }

    /**
     * Only the terminals that were asked about (review #4112): the Mac's plan may hold more than the list counted —
     * one already waiting for its rest, one that came since — and a confirm restarts no more than was shown and asked.
     */
    fun within(asked: Collection<String>): RestartPlan {
        val set = asked.toSet()
        return copy(restarts = restarts.filter { it.id in set }, waits = waits.filter { it.id in set }, skipped = skipped.filter { it.id in set })
    }
}

/**
 * The terminals `Restart All` is about: those running on an older build and not already waiting for their rest, as
 * the list counts them (review #4112: one waiting already is not asked again, nor brought back after its `Cancel`).
 */
fun List<TerminalInfo>.toRestart(): List<TerminalInfo> = filter { it.isRunning && it.outdated && !it.restartPending }

/** How each restart went. */
@Serializable
data class RestartResult(
    val id: String,
    val name: String = "",
    val ok: Boolean = false,
    /** The terminal it goes on in (it has a new id). */
    val terminal: String? = null,
    /** Busy: it is restarted once it rests. */
    val pending: Boolean = false,
    val code: String? = null,
    val error: String? = null,
)

@Serializable
internal class RestartBody(val ids: List<String>? = null, val confirmed: Boolean? = null)

@Serializable
internal class RestartReply(val results: List<RestartResult> = emptyList())

/** Restarts go one after the other, each waiting for its agent to be ready. */
val restartTimeout: Duration = 5.minutes

/** What restarting `ids` (null: every terminal on an older build) would do. */
suspend fun AgentSwitchAPI.restartPlan(ids: List<String>? = null): RestartPlan =
    send("POST", listOf("terminals", "restart"), RestartBody(ids = ids), RestartBody.serializer(), RestartPlan.serializer())

/** Restarts `ids` (a plan's): those at rest now, the busy ones once they rest. */
suspend fun AgentSwitchAPI.restartTerminals(ids: List<String>): List<RestartResult> =
    send("POST", listOf("terminals", "restart"), RestartBody(ids = ids, confirmed = true), RestartBody.serializer(),
        RestartReply.serializer(), timeout = restartTimeout).results

/** A restart that waits for the terminal's rest, called off (409 once it is already under way). */
suspend fun AgentSwitchAPI.cancelRestart(id: String) {
    perform("POST", listOf("terminals", id, "restart", "cancel"), emptyList(), "{}".toByteArray(), OKReply.serializer())
}

/** The words of restarting (English, as the Mac's). */
object RestartWords {
    const val one = "Restart on New Version"
    const val all = "Restart All on New Version"
    const val pending = "Restarts when idle"
    const val cancel = "Cancel"
    const val outdated = "Old Version"
    const val restarting = "Restarting"

    /** A terminal's restart mark, in its row and its page's title; null when it runs the version installed now. */
    fun mark(t: TerminalInfo, restarting: Boolean): String? = when {
        restarting -> this.restarting
        t.restartPending -> pending
        t.outdated -> outdated
        else -> null
    }

    /** The list's line over its terminals: how many run an older build. */
    fun summary(count: Int): String = if (count == 1) "1 terminal runs an older version" else "$count terminals run an older version"

    /** The word that restarts them from the list's line. */
    fun allWord(count: Int): String = if (count == 1) one else all

    /**
     * The question before a restart: which go now, which once they rest, which are left and why; null when there is
     * nothing to restart (then `nothing` says why).
     */
    fun question(plan: RestartPlan): String? {
        if (plan.restarts.isEmpty() && plan.waits.isEmpty()) return null
        val parts = mutableListOf<String>()
        if (plan.restarts.isNotEmpty()) parts.add("Now: ${reasoned(plan.restarts)}.")
        if (plan.waits.isNotEmpty()) parts.add("Once idle: ${reasoned(plan.waits)}.")
        if (plan.skipped.isNotEmpty()) parts.add("Left as they are: ${reasoned(plan.skipped)}.")
        parts.add(plan.confirm?.takeIf { it.isNotBlank() }?.let { if (it.endsWith(".")) it else "$it." }
            ?: "Each goes on with the same conversation on the version installed now.")
        return parts.joinToString("\n")
    }

    /** Why nothing is restarted. */
    fun nothing(plan: RestartPlan): String =
        if (plan.skipped.isEmpty()) "No terminal runs an older version now." else "Nothing to restart: ${reasoned(plan.skipped)}."

    /** What did not go as asked; null when every one restarted or waits for its rest. */
    fun failed(results: List<RestartResult>): String? {
        val failed = results.filter { !it.ok && !it.pending }
        if (failed.isEmpty()) return null
        return failed.joinToString("\n") { r -> "${r.name.ifEmpty { r.id }}: ${r.error?.takeIf { it.isNotBlank() } ?: "Not restarted"}" }
    }

    /** Every one by name, with its reason where it has one (the box scrolls; none is left out, review #4112). */
    private fun reasoned(items: List<RestartPlan.Item>): String = items.joinToString(", ") { i ->
        val name = i.name.ifEmpty { i.id }
        i.reason?.takeIf { it.isNotBlank() }?.let { "$name ($it)" } ?: name
    }
}

/**
 * The terminal that took `old`'s session when the Mac restarted it (once it rested, or asked elsewhere): the same
 * agent's, running, with the same session (lead #4183; the iPhone's `followRestart`).
 */
fun List<TerminalInfo>.successor(old: TerminalInfo): TerminalInfo? {
    val session = old.agentSessionId ?: return null
    return firstOrNull { it.id != old.id && it.isRunning && it.harness == old.harness && it.agentSessionId == session }
}

/**
 * A restart asked of one Mac stays with that Mac (review #4116): the plan, its question and the confirm go to the Mac
 * that was asked, and none of it is kept once the app is on another — a plan that comes back after the switch is
 * dropped, a confirm then sends nothing, and what came of a restart is not said over the other Mac's list.
 * `session` is the app's count of Mac changes.
 */
class RestartAsked(val plan: RestartPlan, val head: String, val question: String, val api: AgentSwitchAPI?, val session: Int) {
    /** Still the Mac it was asked of. */
    fun isOn(api: AgentSwitchAPI?, session: Int): Boolean = api != null && api === this.api && session == this.session
}

object RestartFlow {
    sealed class Asked {
        class Question(val asked: RestartAsked) : Asked()
        /** Nothing to restart, and why. */
        class Nothing(val words: String) : Asked()
    }

    /** What restarting `ids` would do, asked of `api`: about those terminals only (review #4112). */
    suspend fun ask(api: AgentSwitchAPI, session: Int, ids: List<String>, head: String): Asked {
        val plan = api.restartPlan(ids).within(ids)
        val question = RestartWords.question(plan) ?: return Asked.Nothing(RestartWords.nothing(plan))
        return Asked.Question(RestartAsked(plan, head, question, api, session))
    }

    /** Confirmed, on the Mac it was asked of; null — nothing sent — when the app is on another Mac now. */
    suspend fun confirm(asked: RestartAsked, api: AgentSwitchAPI?, session: Int): List<RestartResult>? {
        if (!asked.isOn(api, session)) return null
        return api!!.restartTerminals(asked.plan.ids)
    }
}
