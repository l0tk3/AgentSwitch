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
}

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
        if (plan.restarts.isNotEmpty()) parts.add("Now: ${names(plan.restarts)}.")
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

    private fun names(items: List<RestartPlan.Item>, named: Int = 5): String {
        val shown = items.take(named).joinToString(", ") { it.name.ifEmpty { it.id } }
        return if (items.size > named) "$shown and ${items.size - named} more" else shown
    }

    private fun reasoned(items: List<RestartPlan.Item>, named: Int = 5): String {
        val shown = items.take(named).joinToString(", ") { i ->
            val name = i.name.ifEmpty { i.id }
            i.reason?.takeIf { it.isNotBlank() }?.let { "$name ($it)" } ?: name
        }
        return if (items.size > named) "$shown and ${items.size - named} more" else shown
    }
}
