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
 * Pure in-memory, strictly desensitized record for Settings › Edge Tools › Recent Activity (`#8394`).
 * NEVER persisted; NEVER stores raw jobId, URLs, query params, IPs, credentials, tokens, or raw exception messages.
 */
data class EdgeActivityLogEntry(
    val id: Long,
    val nodeName: String,
    val capabilityShort: String,
    val status: EdgeActivityLogStatus,
    val startedAtMs: Long,
    val finishedAtMs: Long? = null,
    val durationMs: Long? = null,
    val blockTag: String? = null,
)

/**
 * Pure in-memory ring buffer (max 30 newest-first) for Plan C Edge Tools recent activity (`#8394`):
 * - Strict 7-item capability allowlist via [EdgeActivityPillController.shortCapabilityLabel] (unknown -> `"edge"`).
 * - Fixed safe block tags via [EdgeActivityPillController.safeBlockTag] (never raw error text/URLs/IPs).
 * - In-place `Started -> Finished` upgrade; only explicit same-generation `preProbeDeny` may append without `Started`
 *   (with `durationMs = null` so no duration is ever fabricated).
 * - Monotonic ordered dispatch (`dispatchLock -> lock` + `stateVersion`) prevents concurrent stale overwrites after
 *   `clear()` or `reset()`.
 */
class EdgeActivityLogController(
    private val maxEntries: Int = MAX_ENTRIES,
    private val onStateChanged: (List<EdgeActivityLogEntry>) -> Unit = {},
) {
    private val lock = Any()
    // Dedicated dispatch lock guarantees strictly monotonic in-order delivery (`dispatchLock -> lock`, never reversed).
    private val dispatchLock = Any()

    private val entries = ArrayDeque<EdgeActivityLogEntry>()
    // Active jobId -> entry.id for in-place completion upgrades.
    private val activeJobToEntryId = LinkedHashMap<String, Long>()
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
    ) {
        synchronized(lock) {
            if (jobId in finishedJobIds || jobId in suppressedJobIds || jobId in activeJobToEntryId) {
                return
            }
            val id = nextEntryId++
            val entry = EdgeActivityLogEntry(
                id = id,
                nodeName = EdgeActivityPillController.sanitizeNodeName(nodeName),
                capabilityShort = EdgeActivityPillController.shortCapabilityLabel(capabilityId),
                status = EdgeActivityLogStatus.RUNNING,
                startedAtMs = atMs,
                finishedAtMs = null,
                durationMs = null,
                blockTag = null,
            )
            entries.addFirst(entry)
            activeJobToEntryId[jobId] = id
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
            val entryId = activeJobToEntryId.remove(jobId)
            val status = toLogStatus(outcome)
            val tag = EdgeActivityPillController.safeBlockTag(outcome, errorCode)
            if (entryId != null) {
                val idx = entries.indexOfFirst { it.id == entryId }
                if (idx >= 0) {
                    val prev = entries[idx]
                    val safeNode = if (nodeName != null) EdgeActivityPillController.sanitizeNodeName(nodeName) else prev.nodeName
                    entries[idx] = prev.copy(
                        nodeName = safeNode,
                        status = status,
                        finishedAtMs = atMs,
                        durationMs = (atMs - prev.startedAtMs).coerceAtLeast(0L),
                        blockTag = tag,
                    )
                    commitSnapshotLocked()
                    changed = true
                }
            } else if (allowUntracked && (outcome == EdgeActivityOutcome.BLOCKED || outcome == EdgeActivityOutcome.FAILED)) {
                // Confirmed same-generation pre-probe deny without Started: keep durationMs = null (never fabricate 0ms).
                val id = nextEntryId++
                val entry = EdgeActivityLogEntry(
                    id = id,
                    nodeName = EdgeActivityPillController.sanitizeNodeName(nodeName),
                    capabilityShort = EdgeActivityPillController.shortCapabilityLabel(capabilityId),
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

    /** User-triggered Clear: empties displayed rows and suppresses late completions of currently active jobs. */
    fun clear() {
        var changed = false
        synchronized(lock) {
            for (jobId in activeJobToEntryId.keys) {
                rememberTrackedId(suppressedJobIds, jobId)
            }
            activeJobToEntryId.clear()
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
            activeJobToEntryId.clear()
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
            val evicted = entries.removeLast()
            val iter = activeJobToEntryId.entries.iterator()
            while (iter.hasNext()) {
                if (iter.next().value == evicted.id) {
                    iter.remove()
                    break
                }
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
