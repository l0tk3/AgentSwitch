package com.agentswitch.kit.api

import com.agentswitch.kit.feed.ModelName
import com.agentswitch.kit.support.KitJson
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject

/**
 * One sub-agent of a session (`GET /sessions/:harness/:id/subagents`, daemon-5887): covers Claude Code, Codex,
 * Antigravity, OpenCode and Grok with live + historical merge and optional nested `parentId`.
 */
@Serializable(with = SubagentSummarySerializer::class)
data class SubagentSummary(
    val id: String,
    val parentId: String? = null,
    val name: String,
    val type: String = "",
    val status: Status = Status.Done,
    /** Milliseconds since 1970. */
    val startedAt: Long? = null,
    /** Milliseconds since 1970. */
    val updatedAt: Long? = null,
    val steps: Int? = null,
    val summary: String? = null,
    val model: String? = null,
    val activity: TerminalActivity? = null,
    /** Same-turn parallel dispatch group id from daemon-5984 (null on older daemons). */
    val batchId: String? = null,
) {
    sealed class Status {
        data object Running : Status()
        data object Done : Status()
        data object Error : Status()
        data class Other(val value: String) : Status()

        val rawValue: String
            get() = when (this) {
                Running -> "running"
                Done -> "done"
                Error -> "error"
                is Other -> value
            }

        companion object {
            operator fun invoke(raw: String): Status = when (raw.lowercase()) {
                "running", "working", "active" -> Running
                "done", "completed", "idle" -> Done
                "error", "failed" -> Error
                else -> Other(raw)
            }
        }
    }

    val isRunning: Boolean get() = status == Status.Running
    val isError: Boolean get() = status == Status.Error
    val displayName: String get() = name.ifBlank { type.ifBlank { id } }

    /** Secondary role/type label when distinct from [displayName]. */
    val subtitle: String?
        get() = type.takeIf { it.isNotBlank() && !it.equals(displayName, ignoreCase = true) }

    /** Current live activity line when running, else historical summary. */
    val detailLine: String?
        get() {
            val active = activity?.let { act ->
                act.note?.takeIf { it.isNotBlank() }
                    ?: act.phrase.takeIf { it.isNotBlank() }
                    ?: act.target.takeIf { it.isNotBlank() }
            }
            return if (isRunning) (active ?: summary) else (summary ?: active)
        }

    fun durationSeconds(now: Long): Int? {
        val start = startedAt ?: return null
        val end = if (isRunning) now else (updatedAt ?: now)
        return ((end - start) / 1000L).toInt().coerceAtLeast(0)
    }
}

internal object SubagentSummarySerializer : ObjectReader<SubagentSummary>("SubagentSummary") {
    override fun read(o: JsonObject): SubagentSummary {
        val id = o.requireString("id")
        val type = o.lenientString("type") ?: ""
        val name = o.lenientString("name")?.takeIf { it.isNotBlank() } ?: type.ifBlank { id }
        val startedAt = o.lenientLong("startedAt") ?: o.lenientDouble("startedAt")?.let { Math.round(it) }
        val updatedAt = o.lenientLong("updatedAt") ?: o.lenientDouble("updatedAt")?.let { Math.round(it) }
        return SubagentSummary(
            id = id,
            parentId = o.lenientString("parentId")?.takeIf { it.isNotBlank() },
            name = name,
            type = type,
            status = o.lenientString("status")?.let { SubagentSummary.Status(it) } ?: SubagentSummary.Status.Done,
            startedAt = startedAt,
            updatedAt = updatedAt,
            steps = o.lenientInt("steps")?.takeIf { it >= 0 },
            summary = o.lenientString("summary")?.takeIf { it.isNotBlank() },
            model = o.lenientString("model")?.takeIf { it.isNotBlank() },
            activity = o.lenient("activity", TerminalActivity.serializer()),
            batchId = o.lenientString("batchId")?.takeIf { it.isNotBlank() },
        )
    }
}

@Serializable(with = SubagentListSerializer::class)
internal data class SubagentList(val subagents: List<SubagentSummary>)

internal object SubagentListSerializer : ObjectReader<SubagentList>("SubagentList") {
    override fun read(o: JsonObject): SubagentList {
        val array = o["subagents"] as? JsonArray ?: return SubagentList(emptyList())
        val items = array.mapNotNull { el ->
            try {
                KitJson.decodeFromJsonElement(SubagentSummary.serializer(), el)
            } catch (_: Exception) {
                null
            }
        }
        return SubagentList(items)
    }
}

/**
 * `GET /sessions/:harness/:id/subagents/:subId/record`: the sub-agent metadata paired with its standard
 * [SessionRecord] transcript so Simple View rows render verbatim.
 */
@Serializable(with = SubagentRecordSerializer::class)
data class SubagentRecord(
    val subagent: SubagentSummary?,
    val record: SessionRecord,
)

internal object SubagentRecordSerializer : ObjectReader<SubagentRecord>("SubagentRecord") {
    override fun read(o: JsonObject): SubagentRecord {
        val sub = o.lenient("subagent", SubagentSummary.serializer())
        val record = if (o["session"] != null) {
            SessionRecordSerializer.read(o)
        } else {
            val items = (o["items"] as? JsonArray)?.mapNotNull { el ->
                try {
                    KitJson.decodeFromJsonElement(RecordItem.serializer(), el)
                } catch (_: Exception) {
                    null
                }
            } ?: emptyList()
            val plan = (o["plan"] as? JsonArray)?.mapNotNull { el ->
                try {
                    KitJson.decodeFromJsonElement(PlanEntry.serializer(), el)
                } catch (_: Exception) {
                    null
                }
            } ?: emptyList()
            val fallbackSession = SessionSummary(
                harness = "",
                sessionId = sub?.id ?: "",
                cwd = "",
                title = sub?.displayName ?: "",
                updatedAt = sub?.updatedAt ?: sub?.startedAt ?: 0L,
                startedAt = sub?.startedAt,
                active = sub?.isRunning ?: false,
                model = sub?.model,
            )
            SessionRecord(
                session = fallbackSession,
                items = items,
                more = o.lenientBool("more") ?: false,
                cursor = o.lenientDouble("cursor")?.toLong() ?: 0L,
                rev = o.lenientString("rev") ?: "",
                plan = plan,
                usage = o.lenient("usage", RecordUsage.serializer()),
                mode = o.lenientString("mode"),
            )
        }
        return SubagentRecord(subagent = sub, record = record)
    }
}

/**
 * How the Option A sub-agent viewer scopes its top-level tab bar (#5984):
 * - [Running]: opened from the bottom "N subagents running" strip; pins the running ids active at open (so one
 *   finishing while reading stays visible and never jumps away) and folds in newly started running sub-agents,
 *   excluding older historical turns.
 * - [Turn]: opened from a timeline sub-agent entry; shows only same-`RecordItem` `.agent` peers and same non-blank
 *   `batchId` siblings (a solo sub-agent shows only itself, never earlier turns).
 */
sealed class SubagentSheetScope {
    data class Running(val pinnedIds: List<String>) : SubagentSheetScope()
    data class Turn(val peerIds: List<String>, val batchId: String? = null) : SubagentSheetScope()
}

/**
 * Pure hierarchy, live-merge, step-matching and compact formatting rules for Simple View sub-agent entries and the
 * Option A viewer sheet.
 */
object SubagentDisplay {
    /**
     * Merges historical/polled [listed] sub-agents with live SSE [live] sub-agents (from `TerminalInfo.subagents`):
     * matching ids are elevated to [SubagentSummary.Status.Running] with live doing text preserved when the polled
     * list has no activity yet; brand-new live sub-agents not yet flushed to disk are appended so the docked strip
     * and sheet always show them immediately.
     */
    fun mergeLive(listed: List<SubagentSummary>, live: List<TerminalSubagent>): List<SubagentSummary> {
        if (live.isEmpty()) return listed
        val liveById = live.associateBy { it.id }
        val seen = HashSet<String>(listed.size)
        val out = ArrayList<SubagentSummary>(listed.size + live.size)
        for (item in listed) {
            seen.add(item.id)
            val active = liveById[item.id]
            if (active != null) {
                val liveDoing = active.doing.takeIf { it.isNotBlank() }
                out.add(
                    item.copy(
                        name = item.name.ifBlank { active.name.ifBlank { active.type } },
                        type = item.type.ifBlank { active.type },
                        status = SubagentSummary.Status.Running,
                        summary = if (item.activity == null && liveDoing != null) liveDoing else item.summary,
                    ),
                )
            } else {
                out.add(item)
            }
        }
        for (active in live) {
            if (active.id in seen) continue
            out.add(
                SubagentSummary(
                    id = active.id,
                    parentId = null,
                    name = active.name.ifBlank { active.type.ifBlank { active.id } },
                    type = active.type,
                    status = SubagentSummary.Status.Running,
                    summary = active.doing.takeIf { it.isNotBlank() },
                ),
            )
        }
        return out
    }

    /**
     * Resolves a `RecordStep` (`kind == Agent`) to its [SubagentSummary]: prefers exact `subagentId`, falling back
     * to a case-insensitive name match (for older daemons without `subagentId`).
     */
    fun matchStep(step: RecordStep, subagents: List<SubagentSummary>): SubagentSummary? {
        if (step.kind != RecordStep.Kind.Agent || subagents.isEmpty()) return null
        val linkedId = step.subagentId
        if (!linkedId.isNullOrEmpty()) {
            subagents.firstOrNull { it.id == linkedId }?.let { return it }
        }
        val candidates = listOfNotNull(step.note?.trim(), step.text.trim()).filter { it.isNotEmpty() }
        for (needle in candidates) {
            subagents.firstOrNull { it.displayName.equals(needle, ignoreCase = true) }?.let { return it }
        }
        for (needle in candidates) {
            val hits = subagents.filter {
                val n = it.displayName
                n.length >= 2 && (needle.contains(n, ignoreCase = true) || n.contains(needle, ignoreCase = true))
            }
            if (hits.size == 1) return hits[0]
        }
        return null
    }

    /**
     * Siblings sharing the same effective parent as [targetId], in list order.
     * Any `parentId` not present in [all] (such as Daemon's `rootSessionId` on top-level sub-agents) is normalized to
     * top-level (`null`) so polled top-level sub-agents and live-merged SSE sub-agents always stay in one sibling bar.
     */
    fun siblingsOf(targetId: String, all: List<SubagentSummary>): List<SubagentSummary> {
        val target = all.firstOrNull { it.id == targetId } ?: return emptyList()
        val ids = all.mapTo(HashSet()) { it.id }
        fun effectiveParent(s: SubagentSummary): String? = s.parentId?.takeIf { it in ids }
        val want = effectiveParent(target)
        return all.filter { effectiveParent(it) == want }
    }

    /** Builds a [SubagentSheetScope.Turn] when opening [targetId] from a `RecordItem`'s matched `.agent` peers. */
    fun turnScope(targetId: String, itemPeerIds: List<String>, all: List<SubagentSummary>): SubagentSheetScope.Turn {
        val peers = LinkedHashSet<String>(itemPeerIds.size + 1)
        for (id in itemPeerIds) if (id.isNotBlank()) peers.add(id)
        peers.add(targetId)
        val batchId = all.firstOrNull { it.id == targetId }?.batchId?.takeIf { it.isNotBlank() }
        return SubagentSheetScope.Turn(peerIds = peers.toList(), batchId = batchId)
    }

    /**
     * Scoped tabs for the Option A sheet header (#5984):
     * - When viewing a nested child (`parentId` points to another sub-agent in [all]), always shows that parent's
     *   direct children alongside the breadcrumb.
     * - At top level, narrows strictly to [scope] (`Running` pinned + live running, or `Turn` same-item + same
     *   non-blank `batchId`), never leaking historical sub-agents from earlier turns.
     */
    fun scopedTabs(targetId: String, all: List<SubagentSummary>, scope: SubagentSheetScope): List<SubagentSummary> {
        val target = all.firstOrNull { it.id == targetId } ?: return emptyList()
        val ids = all.mapTo(HashSet()) { it.id }
        fun effectiveParent(s: SubagentSummary): String? = s.parentId?.takeIf { it in ids }
        val parent = effectiveParent(target)
        if (parent != null) {
            return all.filter { effectiveParent(it) == parent }
        }
        return when (scope) {
            is SubagentSheetScope.Running -> {
                val pinned = scope.pinnedIds.toHashSet()
                all.filter { s -> effectiveParent(s) == null && (s.id == targetId || s.id in pinned || s.isRunning) }
            }
            is SubagentSheetScope.Turn -> {
                val peers = scope.peerIds.toHashSet()
                val batches = HashSet<String>()
                scope.batchId?.takeIf { it.isNotBlank() }?.let { batches.add(it) }
                for (s in all) {
                    if (s.id == targetId || s.id in peers) {
                        s.batchId?.takeIf { it.isNotBlank() }?.let { batches.add(it) }
                    }
                }
                all.filter { s ->
                    effectiveParent(s) == null && (s.id == targetId || s.id in peers || (s.batchId != null && s.batchId in batches))
                }
            }
        }
    }

    /** Direct nested children of [parentId]. */
    fun childrenOf(parentId: String, all: List<SubagentSummary>): List<SubagentSummary> =
        all.filter { it.parentId == parentId }

    /** Root-to-target breadcrumb for nested `parentId` chains (cycle-safe). */
    fun breadcrumbFor(targetId: String, all: List<SubagentSummary>): List<SubagentSummary> {
        val byId = all.associateBy { it.id }
        val chain = ArrayList<SubagentSummary>()
        val visited = HashSet<String>()
        var cursor: String? = targetId
        while (cursor != null && visited.add(cursor)) {
            val node = byId[cursor] ?: break
            chain.add(node)
            cursor = node.parentId
        }
        chain.reverse()
        return chain
    }

    /** Top-level sub-agents (those whose `parentId` is null or missing from [all]). */
    fun topLevel(all: List<SubagentSummary>): List<SubagentSummary> {
        val ids = all.mapTo(HashSet()) { it.id }
        return all.filter { it.parentId == null || it.parentId !in ids }
    }

    fun runningOf(all: List<SubagentSummary>): List<SubagentSummary> = all.filter { it.isRunning }

    fun formatDuration(seconds: Int?): String? {
        val s = seconds?.takeIf { it >= 0 } ?: return null
        if (s < 60) return "${s}s"
        val m = s / 60
        val rem = s % 60
        return if (rem == 0) "${m}m" else "${m}m ${rem}s"
    }

    /** Compact right-aligned stats for an inline row: `6 steps · 24s`. */
    fun compactStats(subagent: SubagentSummary, now: Long): String {
        val parts = ArrayList<String>(2)
        subagent.steps?.takeIf { it > 0 }?.let { n -> parts.add(if (n == 1) "1 step" else "$n steps") }
        formatDuration(subagent.durationSeconds(now))?.let { parts.add(it) }
        return parts.joinToString(" · ")
    }

    /** Metadata line under the Option A sheet tab bar: `Claude Code · Opus 5.5 · 6 steps · 24s`. */
    fun metaLine(subagent: SubagentSummary, harness: String, now: Long): String {
        val parts = ArrayList<String>(4)
        if (harness.isNotBlank()) parts.add(ModelName.harness(harness))
        subagent.model?.takeIf { it.isNotBlank() }?.let { parts.add(ModelName.display(it)) }
        subagent.steps?.takeIf { it > 0 }?.let { n -> parts.add(if (n == 1) "1 step" else "$n steps") }
        formatDuration(subagent.durationSeconds(now))?.let { parts.add(it) }
        return parts.joinToString(" · ")
    }
}
