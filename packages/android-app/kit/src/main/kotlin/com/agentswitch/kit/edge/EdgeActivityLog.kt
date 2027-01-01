package com.agentswitch.kit.edge

/** Terminal or in-flight status of an in-memory Plan C Edge activity log row (`#8394`). */
enum class EdgeActivityLogStatus {
    RUNNING,
    SUCCEEDED,
    BLOCKED,
    FAILED,
    CANCELED,
}

/**
 * Pure in-memory, strictly desensitized record for Settings › Edge Tools › Recent Activity (`#8394`, `#8474`).
 * NEVER persisted; NEVER stores raw jobId, URLs with query/userinfo/fragment, headers, body, credentials, tokens,
 * or raw exception messages.
 */
data class EdgeActivityLogEntry(
    val id: Long,
    val nodeName: String,
    val capabilityShort: String,
    val commandSummary: String = capabilityShort,
    val status: EdgeActivityLogStatus,
    val startedAtMs: Long,
    val finishedAtMs: Long? = null,
    val durationMs: Long? = null,
    val blockTag: String? = null,
)

/**
 * Pure in-memory ring buffer (max 30 newest-first) for Plan C Edge Tools recent activity (`#8394`, `#8474`, `#8477`):
 * - Strict 7-item capability allowlist via [EdgeActivityPillController.shortCapabilityLabel] (unknown -> `"edge"`) and
 *   structured desensitized summary via [EdgeActivityCommandSummary.sanitizeForDisplay].
 * - Fixed safe block tags via [EdgeActivityPillController.safeBlockTag] (never raw error text/URLs/IPs).
 * - In-flight job tracking (`activeJobMeta`) is decoupled from the 30-entry display window so slow jobs pushed out of
 *   the window still finalize cleanly with original `startedAtMs`/`commandSummary` when not cleared, and are fully
 *   suppressed on `clear()` without resurrecting (#8477).
 * - Only explicit same-generation `preProbeDeny` may append without `Started` (with `durationMs = null` and fixed
 *   short capability label so unvalidated input is never echoed).
 * - Monotonic ordered dispatch (`dispatchLock -> lock` + `stateVersion`) prevents concurrent stale overwrites after
 *   `clear()` or `reset()`.
 */
class EdgeActivityLogController(
    private val maxEntries: Int = MAX_ENTRIES,
    private val onStateChanged: (List<EdgeActivityLogEntry>) -> Unit = {},
) {
    private data class ActiveLogJob(
        val entryId: Long,
        val nodeName: String,
        val capabilityShort: String,
        val commandSummary: String,
        val startedAtMs: Long,
    )

    private val lock = Any()
    // Dedicated dispatch lock guarantees strictly monotonic in-order delivery (`dispatchLock -> lock`, never reversed).
    private val dispatchLock = Any()

    private val entries = ArrayDeque<EdgeActivityLogEntry>()
    // Decoupled in-flight metadata: preserved across 30-item display trimming so slow jobs never lose ownership (#8477).
    private val activeJobMeta = LinkedHashMap<String, ActiveLogJob>()
    // Jobs active when user tapped Clear so their late Finished never resurrects cleared rows.
    private val suppressedJobIds = LinkedHashSet<String>()
    // Deduplicate terminal events & ignore out-of-order late Started after Finished.
    private val finishedJobIds = LinkedHashSet<String>()

    private var nextEntryId: Long = 1L
    private var stateVersion: Long = 0L
    private var lastDispatchedVersion: Long = 0L
    private var snapshot: List<EdgeActivityLogEntry> = emptyList()

    val currentEntries: List<EdgeActivityLogEntry>
        get() = synchronized(lock) { snapshot }

    private fun commitSnapshotLocked() {
        snapshot = entries.toList()
        stateVersion += 1L
    }

    private fun dispatchLatest() {
        synchronized(dispatchLock) {
            while (true) {
                val (ver, latest) = synchronized(lock) {
                    if (stateVersion == lastDispatchedVersion) return
                    stateVersion to snapshot
                }
                lastDispatchedVersion = ver
                onStateChanged(latest)
                val upToDate = synchronized(lock) { stateVersion == lastDispatchedVersion }
                if (upToDate) return
            }
        }
    }

    fun onEvent(event: EdgeActivityEvent, nodeName: String?) {
        when (event) {
            is EdgeActivityEvent.Started -> onStarted(
                jobId = event.jobId,
                capabilityId = event.capabilityId,
                nodeName = nodeName,
                atMs = event.atMs,
                commandSummary = event.commandSummary,
            )
            is EdgeActivityEvent.Finished -> onFinished(
                jobId = event.jobId,
                capabilityId = event.capabilityId,
                outcome = event.outcome,
                errorCode = event.errorCode,
                nodeName = nodeName,
                atMs = event.atMs,
                allowUntracked = event.preProbeDeny,
            )
        }
    }

    fun onStarted(
        jobId: String,
        capabilityId: String,
        nodeName: String?,
        atMs: Long,
        commandSummary: String? = null,
    ) {
        synchronized(lock) {
            if (jobId in finishedJobIds || jobId in suppressedJobIds || jobId in activeJobMeta) {
                return
            }
            val id = nextEntryId++
            val safeNode = EdgeActivityPillController.sanitizeNodeName(nodeName)
            val capShort = EdgeActivityPillController.shortCapabilityLabel(capabilityId)
            val safeSummary = EdgeActivityCommandSummary.sanitizeForDisplay(capabilityId, commandSummary)
            val entry = EdgeActivityLogEntry(
                id = id,
                nodeName = safeNode,
                capabilityShort = capShort,
                commandSummary = safeSummary,
                status = EdgeActivityLogStatus.RUNNING,
                startedAtMs = atMs,
                finishedAtMs = null,
                durationMs = null,
                blockTag = null,
            )
            entries.addFirst(entry)
            activeJobMeta[jobId] = ActiveLogJob(
                entryId = id,
                nodeName = safeNode,
                capabilityShort = capShort,
                commandSummary = safeSummary,
                startedAtMs = atMs,
            )
            trimActiveMetaLocked()
            trimToCapacityLocked()
            commitSnapshotLocked()
        }
        dispatchLatest()
    }

    fun onFinished(
        jobId: String,
        capabilityId: String,
        outcome: EdgeActivityOutcome,
        errorCode: String? = null,
        nodeName: String? = null,
        atMs: Long,
        allowUntracked: Boolean = false,
    ) {
        var changed = false
        synchronized(lock) {
            if (jobId in finishedJobIds) {
                return
            }
            rememberTrackedId(finishedJobIds, jobId)
            if (suppressedJobIds.remove(jobId)) {
                return
            }
            val meta = activeJobMeta.remove(jobId)
            val status = toLogStatus(outcome)
            val tag = EdgeActivityPillController.safeBlockTag(outcome, errorCode)
            if (meta != null) {
                val safeNode = if (nodeName != null) EdgeActivityPillController.sanitizeNodeName(nodeName) else meta.nodeName
                val durMs = (atMs - meta.startedAtMs).coerceAtLeast(0L)
                val idx = entries.indexOfFirst { it.id == meta.entryId }
                if (idx >= 0) {
                    val prev = entries[idx]
                    entries[idx] = prev.copy(
                        nodeName = safeNode,
                        status = status,
                        finishedAtMs = atMs,
                        durationMs = durMs,
                        blockTag = tag,
                    )
                } else {
                    // Slow in-flight job had scrolled past the 30-item window without Clear/Reset: surface at top preserving original startedAtMs/command (#8477).
                    entries.addFirst(
                        EdgeActivityLogEntry(
                            id = meta.entryId,
                            nodeName = safeNode,
                            capabilityShort = meta.capabilityShort,
                            commandSummary = meta.commandSummary,
                            status = status,
                            startedAtMs = meta.startedAtMs,
                            finishedAtMs = atMs,
                            durationMs = durMs,
                            blockTag = tag,
                        ),
                    )
                    trimToCapacityLocked()
                }
                commitSnapshotLocked()
                changed = true
            } else if (allowUntracked && (outcome == EdgeActivityOutcome.BLOCKED || outcome == EdgeActivityOutcome.FAILED)) {
                // Confirmed same-generation pre-probe deny without Started: keep durationMs = null and fixed short label (#8477).
                val capShort = EdgeActivityPillController.shortCapabilityLabel(capabilityId)
                val entry = EdgeActivityLogEntry(
                    id = nextEntryId++,
                    nodeName = EdgeActivityPillController.sanitizeNodeName(nodeName),
                    capabilityShort = capShort,
                    commandSummary = capShort,
                    status = status,
                    startedAtMs = atMs,
                    finishedAtMs = atMs,
                    durationMs = null,
                    blockTag = tag,
                )
                entries.addFirst(entry)
                trimToCapacityLocked()
                commitSnapshotLocked()
                changed = true
            }
        }
        if (changed) dispatchLatest()
    }

    /** User-triggered Clear: empties displayed rows and suppresses late completions of ALL in-flight jobs (even evicted ones). */
    fun clear() {
        var changed = false
        synchronized(lock) {
            for (jobId in activeJobMeta.keys) {
                rememberTrackedId(suppressedJobIds, jobId)
            }
            activeJobMeta.clear()
            if (entries.isNotEmpty() || snapshot.isNotEmpty()) {
                entries.clear()
                commitSnapshotLocked()
                changed = true
            }
        }
        if (changed) dispatchLatest()
    }

    /** Immediate lifecycle reset on Mac switch, node disable/forget, lock, disconnect, or session revoke. */
    fun reset() {
        var changed = false
        synchronized(lock) {
            activeJobMeta.clear()
            suppressedJobIds.clear()
            finishedJobIds.clear()
            if (entries.isNotEmpty() || snapshot.isNotEmpty()) {
                entries.clear()
                commitSnapshotLocked()
                changed = true
            }
        }
        if (changed) dispatchLatest()
    }

    private fun trimToCapacityLocked() {
        val cap = maxEntries.coerceAtLeast(1)
        while (entries.size > cap) {
            entries.removeLast()
        }
    }

    private fun trimActiveMetaLocked() {
        while (activeJobMeta.size > MAX_TRACKED_JOB_IDS) {
            val it = activeJobMeta.entries.iterator()
            if (it.hasNext()) {
                it.next()
                it.remove()
            } else {
                break
            }
        }
    }

    private fun rememberTrackedId(set: LinkedHashSet<String>, id: String) {
        set.add(id)
        while (set.size > MAX_TRACKED_JOB_IDS) {
            val it = set.iterator()
            if (it.hasNext()) {
                it.next()
                it.remove()
            } else {
                break
            }
        }
    }

    companion object {
        const val MAX_ENTRIES: Int = 30
        private const val MAX_TRACKED_JOB_IDS: Int = 256

        fun toLogStatus(outcome: EdgeActivityOutcome): EdgeActivityLogStatus = when (outcome) {
            EdgeActivityOutcome.SUCCEEDED -> EdgeActivityLogStatus.SUCCEEDED
            EdgeActivityOutcome.BLOCKED -> EdgeActivityLogStatus.BLOCKED
            EdgeActivityOutcome.FAILED -> EdgeActivityLogStatus.FAILED
            EdgeActivityOutcome.CANCELED -> EdgeActivityLogStatus.CANCELED
        }
    }
}
