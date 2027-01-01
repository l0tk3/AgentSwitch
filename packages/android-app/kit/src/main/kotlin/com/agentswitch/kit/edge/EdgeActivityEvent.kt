package com.agentswitch.kit.edge

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Terminal outcome classification for foreground Edge activity UI (`#8342`). */
enum class EdgeActivityOutcome {
    SUCCEEDED,
    BLOCKED,
    FAILED,
    CANCELED,
}

/**
 * Strictly desensitized in-memory execution lifecycle event for foreground Edge activity feedback (`#8342`).
 * NEVER persisted; NEVER carries target URLs, IPs, query params, headers, credentials, tokens, or payloads.
 */
sealed interface EdgeActivityEvent {
    val jobId: String
    val capabilityId: String
    val atMs: Long
    val nodeFingerprint: String?
    val pairingEpoch: String?
    val commandSummary: String?

    data class Started(
        override val jobId: String,
        override val capabilityId: String,
        override val atMs: Long,
        override val nodeFingerprint: String? = null,
        override val pairingEpoch: String? = null,
        override val commandSummary: String? = null,
    ) : EdgeActivityEvent

    data class Finished(
        override val jobId: String,
        override val capabilityId: String,
        val outcome: EdgeActivityOutcome,
        val errorCode: String? = null,
        override val atMs: Long,
        override val nodeFingerprint: String? = null,
        override val pairingEpoch: String? = null,
        /** True ONLY for same-generation confirmed pre-probe denials where `Started` was never emitted (#8374). */
        val preProbeDeny: Boolean = false,
        override val commandSummary: String? = null,
    ) : EdgeActivityEvent
}

/** Visual phase of the floating foreground Edge activity pill (`#8338`, `#8342`). */
enum class EdgePillPhase {
    RUNNING,
    DONE,
    BLOCKED,
}

/** One desensitized call item rendered inside the in-place expanded Edge activity card (`#8474`). */
data class EdgeActivityPillItem(
    val id: Long,
    val capabilityShort: String,
    val commandSummary: String,
    val status: EdgeActivityLogStatus,
    val startedAtMs: Long,
    val durationMs: Long? = null,
    val blockTag: String? = null,
)

/**
 * Pure in-memory, desensitized snapshot rendered by the floating Edge activity pill & in-place expanded card (`#8342`, `#8474`).
 * Contains ONLY node display name, short capability label, structured desensitized command summary, coalesced count,
 * elapsed/duration ms, fixed safe tag, expanded flag, and current burst items.
 */
data class EdgeActivityPillState(
    val phase: EdgePillPhase,
    val nodeName: String,
    val capabilityShort: String,
    val commandSummary: String = capabilityShort,
    val batchCount: Int = 1,
    val startedAtMs: Long,
    val durationMs: Long? = null,
    val blockTag: String? = null,
    val isFailure: Boolean = false,
    val expanded: Boolean = false,
    val batchItems: List<EdgeActivityPillItem> = emptyList(),
)

/**
 * Pure in-memory state machine for the Plan A floating Edge activity pill (`#8338`, `#8342`):
 * - Enforces a minimum `1.2s` visible running floor so instantaneous queries (`path`/`dns`) never flash unreadably.
 * - Coalesces concurrent or back-to-back calls (including calls arriving during the hold window) into `batchCount` (`×n`).
 * - Holds green `DONE` for `2.0s` and red `BLOCKED` for `3.5s` before auto-dismissing.
 * - Strictly monotonic `generation` prevents stale timers from mutating newer bursts after `dismiss()`/`reset()`.
 */
class EdgeActivityPillController(
    private val scope: CoroutineScope,
    private val nowMs: () -> Long = System::currentTimeMillis,
    private val delayFn: suspend (Long) -> Unit = { ms -> delay(ms) },
    private val onStateChanged: (EdgeActivityPillState?) -> Unit = {},
) {
    private data class ActiveJob(
        val capabilityId: String,
        val capabilityShort: String,
        val commandSummary: String,
        val startedAtMs: Long,
        val itemId: Long,
    )

    private data class BurstOutcomeRecord(
        val outcome: EdgeActivityOutcome,
        val errorCode: String?,
        val capabilityShort: String,
        val commandSummary: String,
        val durationMs: Long?,
    )

    private val lock = Any()
    // Dedicated dispatch lock guarantees strictly monotonic, in-order `onStateChanged` delivery (#8372).
    // Lock order is strictly `dispatchLock -> lock` (never reversed), preventing stale overwrites after `reset()`/`dismiss()`.
    private val dispatchLock = Any()
    private val activeJobs = LinkedHashMap<String, ActiveJob>()
    // Current burst items rendered in the expanded compact card (newest-first, bounded to MAX_BATCH_ITEMS, #8474).
    private val burstItems = ArrayDeque<EdgeActivityPillItem>()
    // Jobs explicitly dismissed by the user while still running so their late `Finished` never resurrects the pill (#8360).
    private val dismissedJobIds = LinkedHashSet<String>()
    // Jobs already finished so out-of-order/late `Started` events never resurrect or wedge the pill in RUNNING (#8367).
    private val finishedJobIds = LinkedHashSet<String>()
    private var nextItemId: Long = 1L
    private var currentState: EdgeActivityPillState? = null
    private var pendingTerminalState: EdgeActivityPillState? = null
    private var isExpanded: Boolean = false
    private var stateVersion: Long = 0L
    private var lastDispatchedVersion: Long = 0L
    private var burstCount: Int = 0
    private var burstStartedAtMs: Long = 0L
    // Preserves the highest-severity terminal outcome WITH its own capability, command & duration across concurrent bursts (#8364, #8477).
    private var burstBestOutcome: BurstOutcomeRecord? = null
    private var latestNodeName: String = "Mac"
    private var generation: Long = 0L
    private var pendingTimerJob: Job? = null

    val state: EdgeActivityPillState?
        get() = synchronized(lock) { currentState }

    private fun setStateLocked(next: EdgeActivityPillState?) {
        currentState = next
        stateVersion += 1L
    }

    private fun dispatchLatest() {
        synchronized(dispatchLock) {
            while (true) {
                val (ver, latest) = synchronized(lock) {
                    if (stateVersion == lastDispatchedVersion) return
                    stateVersion to currentState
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
                commandSummary = event.commandSummary,
            )
        }
    }

    fun onStarted(
        jobId: String,
        capabilityId: String,
        nodeName: String?,
        atMs: Long = nowMs(),
        commandSummary: String? = null,
    ) {
        val next: EdgeActivityPillState
        val timerToCancel: Job?
        synchronized(lock) {
            if (jobId in finishedJobIds || jobId in dismissedJobIds || jobId in activeJobs) {
                // Ignore duplicate/out-of-order Started for an already-active, finished, or dismissed job (#8367).
                return
            }
            timerToCancel = pendingTimerJob
            pendingTimerJob = null
            pendingTerminalState = null
            generation += 1L
            val safeNode = sanitizeNodeName(nodeName)
            latestNodeName = safeNode
            val capShort = shortCapabilityLabel(capabilityId)
            val safeSummary = EdgeActivityCommandSummary.sanitizeForDisplay(capabilityId, commandSummary)

            val prev = currentState
            if (prev == null || prev.phase == EdgePillPhase.BLOCKED) {
                // Start a fresh burst when hidden or leaving a red BLOCKED/FAILED hold so prior errors never bleed onto new calls (#8367).
                burstCount = 1
                burstStartedAtMs = atMs
                burstBestOutcome = null
                burstItems.clear()
                if (prev == null) isExpanded = false
            } else {
                burstCount += 1
                if (prev.phase != EdgePillPhase.RUNNING) {
                    // Resuming from green DONE hold into a new running call: coalesce ×n and restart the 1.2s running floor.
                    burstStartedAtMs = atMs
                    burstBestOutcome = null
                }
            }
            val itemId = nextItemId++
            burstItems.addFirst(
                EdgeActivityPillItem(
                    id = itemId,
                    capabilityShort = capShort,
                    commandSummary = safeSummary,
                    status = EdgeActivityLogStatus.RUNNING,
                    startedAtMs = atMs,
                    durationMs = null,
                    blockTag = null,
                ),
            )
            trimBurstItemsLocked()
            activeJobs[jobId] = ActiveJob(
                capabilityId = capabilityId,
                capabilityShort = capShort,
                commandSummary = safeSummary,
                startedAtMs = atMs,
                itemId = itemId,
            )
            next = EdgeActivityPillState(
                phase = EdgePillPhase.RUNNING,
                nodeName = safeNode,
                capabilityShort = capShort,
                commandSummary = safeSummary,
                batchCount = burstCount,
                startedAtMs = burstStartedAtMs,
                durationMs = null,
                blockTag = null,
                isFailure = false,
                expanded = isExpanded,
                batchItems = burstItems.toList(),
            )
            setStateLocked(next)
        }
        timerToCancel?.cancel()
        dispatchLatest()
    }

    fun onFinished(
        jobId: String,
        capabilityId: String,
        outcome: EdgeActivityOutcome,
        errorCode: String? = null,
        nodeName: String? = null,
        atMs: Long = nowMs(),
        allowUntracked: Boolean = false,
        commandSummary: String? = null,
    ) {
        var shouldDispatch = false
        val timerToCancel: Job?
        var scheduleFloorMs: Long? = null
        var scheduleTerminal: EdgeActivityPillState? = null
        var scheduleHoldMs: Long = 0L
        var scheduleGen: Long = 0L

        synchronized(lock) {
            if (jobId in finishedJobIds) {
                // Deduplicate terminal events: a finished or dismissed job can never trigger a second completion (#8374).
                return
            }
            rememberTrackedId(finishedJobIds, jobId)
            if (dismissedJobIds.remove(jobId)) {
                // Explicitly dismissed while running -> NEVER resurrect the pill on completion (#8360, #8374).
                return
            }
            val active = activeJobs.remove(jobId)
            val prev = currentState
            if (active == null) {
                // Late/untracked completions (e.g. from a prior Mac before `reset()`) MUST NEVER pollute the current
                // burst; ONLY explicit same-generation pre-probe denials (`allowUntracked = true`) may surface without `Started` (#8374).
                if (!allowUntracked || outcomeSeverity(outcome) < 2) {
                    return
                }
                if (prev == null || prev.phase != EdgePillPhase.RUNNING) {
                    latestNodeName = sanitizeNodeName(nodeName)
                    burstCount = 1
                    burstStartedAtMs = atMs
                    burstBestOutcome = null
                    burstItems.clear()
                    if (prev == null) isExpanded = false
                } else {
                    burstCount += 1
                }
            }

            if (nodeName != null) {
                latestNodeName = sanitizeNodeName(nodeName)
            }
            val jobCapShort = active?.capabilityShort ?: shortCapabilityLabel(capabilityId)
            val jobSummary = active?.commandSummary ?: if (allowUntracked) {
                // Pre-probe denial without validated Started falls back strictly to fixed short label (#8477).
                jobCapShort
            } else {
                EdgeActivityCommandSummary.sanitizeForDisplay(capabilityId, commandSummary)
            }
            val jobDurMs: Long? = if (active != null) (atMs - active.startedAtMs).coerceAtLeast(0L) else null
            val jobLogStatus = EdgeActivityLogController.toLogStatus(outcome)
            val jobTag = safeBlockTag(outcome, errorCode)

            // Update or record per-job desensitized command entry for the expanded card (#8474, #8477, #8488).
            if (active != null) {
                val idx = burstItems.indexOfFirst { it.id == active.itemId }
                if (idx >= 0) {
                    val cur = burstItems[idx]
                    burstItems[idx] = cur.copy(
                        status = jobLogStatus,
                        durationMs = jobDurMs,
                        blockTag = jobTag,
                    )
                } else {
                    // Slow job evicted past the 8-item display window -> re-insert at top on completion so red errors
                    // are always visible inside the expanded card (#8488 ③).
                    burstItems.addFirst(
                        EdgeActivityPillItem(
                            id = active.itemId,
                            capabilityShort = jobCapShort,
                            commandSummary = jobSummary,
                            status = jobLogStatus,
                            startedAtMs = active.startedAtMs,
                            durationMs = jobDurMs,
                            blockTag = jobTag,
                        ),
                    )
                    trimBurstItemsLocked()
                }
            } else {
                burstItems.addFirst(
                    EdgeActivityPillItem(
                        id = nextItemId++,
                        capabilityShort = jobCapShort,
                        commandSummary = jobSummary,
                        status = jobLogStatus,
                        startedAtMs = atMs,
                        durationMs = null,
                        blockTag = jobTag,
                    ),
                )
                trimBurstItemsLocked()
            }

            // Enforce strict severity precedence (BLOCKED > FAILED > SUCCEEDED > CANCELED) while preserving the
            // matching job's own capability label, command summary & duration (#8364, #8477).
            val newSev = outcomeSeverity(outcome)
            val curBest = burstBestOutcome
            val curSev = curBest?.let { outcomeSeverity(it.outcome) } ?: -1
            val shouldReplace = when {
                curBest == null -> true
                newSev > curSev -> true
                newSev == curSev && newSev >= 2 -> curBest.errorCode == null && errorCode != null
                newSev == curSev && newSev == 1 -> true
                else -> false
            }
            if (shouldReplace) {
                burstBestOutcome = BurstOutcomeRecord(
                    outcome = outcome,
                    errorCode = errorCode,
                    capabilityShort = jobCapShort,
                    commandSummary = jobSummary,
                    durationMs = jobDurMs,
                )
            }

            if (activeJobs.isNotEmpty()) {
                // Other concurrent jobs still running -> stay in RUNNING showing the active job's capability (#8364).
                val latestActive = activeJobs.values.last()
                val updated = EdgeActivityPillState(
                    phase = EdgePillPhase.RUNNING,
                    nodeName = latestNodeName,
                    capabilityShort = latestActive.capabilityShort,
                    commandSummary = latestActive.commandSummary,
                    batchCount = maxOf(1, burstCount),
                    startedAtMs = burstStartedAtMs,
                    durationMs = null,
                    blockTag = null,
                    isFailure = false,
                    expanded = isExpanded,
                    batchItems = burstItems.toList(),
                )
                setStateLocked(updated)
                shouldDispatch = true
                timerToCancel = null
            } else {
                timerToCancel = pendingTimerJob
                pendingTimerJob = null
                pendingTerminalState = null
                generation += 1L
                val myGen = generation
                val winner = burstBestOutcome ?: BurstOutcomeRecord(
                    outcome = outcome,
                    errorCode = errorCode,
                    capabilityShort = jobCapShort,
                    commandSummary = jobSummary,
                    durationMs = jobDurMs,
                )
                if (winner.outcome == EdgeActivityOutcome.CANCELED) {
                    // Entire burst was canceled without any succeeded/failed/blocked job -> clear cleanly instead of flashing DONE.
                    shouldDispatch = currentState != null
                    isExpanded = false
                    burstItems.clear()
                    if (shouldDispatch) setStateLocked(null)
                    burstCount = 0
                    burstStartedAtMs = 0L
                    burstBestOutcome = null
                } else {
                    val isBadBurst = outcomeSeverity(winner.outcome) >= 2
                    val terminalPhase = if (isBadBurst) EdgePillPhase.BLOCKED else EdgePillPhase.DONE
                    val terminalTag = if (isBadBurst) {
                        safeBlockTag(winner.outcome, winner.errorCode)
                    } else {
                        null
                    }
                    val terminalState = EdgeActivityPillState(
                        phase = terminalPhase,
                        nodeName = latestNodeName,
                        capabilityShort = winner.capabilityShort,
                        commandSummary = winner.commandSummary,
                        batchCount = maxOf(1, burstCount),
                        startedAtMs = burstStartedAtMs,
                        durationMs = winner.durationMs,
                        blockTag = terminalTag,
                        isFailure = winner.outcome == EdgeActivityOutcome.FAILED,
                        expanded = isExpanded,
                        batchItems = burstItems.toList(),
                    )
                    if (isExpanded) {
                        // Expanded card pauses auto-dismiss timers and updates live to terminal state (#8474, #8477).
                        setStateLocked(terminalState)
                        shouldDispatch = true
                    } else {
                        val elapsedSinceBurstStart = (atMs - burstStartedAtMs).coerceAtLeast(0L)
                        val floorWaitMs = if (active != null && prev?.phase == EdgePillPhase.RUNNING) {
                            (MIN_RUNNING_VISIBLE_MS - elapsedSinceBurstStart).coerceIn(0L, MIN_RUNNING_VISIBLE_MS)
                        } else {
                            0L
                        }
                        val holdMs = if (terminalPhase == EdgePillPhase.BLOCKED) BLOCKED_HOLD_MS else DONE_HOLD_MS

                        if (floorWaitMs == 0L) {
                            setStateLocked(terminalState)
                            shouldDispatch = true
                        } else {
                            // Keep RUNNING visible for floor remainder, but refresh batchItems snapshot & remember pendingTerminalState
                            // so tapping to expand during the floor immediately reveals the finished command & pauses fade-out (#8474).
                            pendingTerminalState = terminalState
                            prev?.let { cur ->
                                setStateLocked(cur.copy(batchItems = burstItems.toList()))
                                shouldDispatch = true
                            }
                        }
                        scheduleFloorMs = floorWaitMs
                        scheduleTerminal = terminalState
                        scheduleHoldMs = holdMs
                        scheduleGen = myGen
                    }
                }
            }
        }

        timerToCancel?.cancel()
        if (shouldDispatch) dispatchLatest()

        val terminal = scheduleTerminal ?: return
        val floorMs = scheduleFloorMs ?: 0L
        launchAutoDismissTimer(floorMs = floorMs, terminal = terminal, holdMs = scheduleHoldMs, myGen = scheduleGen)
    }

    /**
     * Expand or collapse the in-place floating pill card (`#8474`, `#8477`).
     * - Expanding pauses auto-dismiss timers (and promotes any floor-waiting terminal state immediately).
     * - Collapsing while jobs still run returns to the compact running pill; collapsing after completion resumes the
     *   standard hold timer (`2.0s` green / `3.5s` red) before auto-clearing.
     */
    fun setExpanded(expanded: Boolean) {
        val timerToCancel: Job?
        var shouldDispatch = false
        var resumeHoldMs: Long = 0L
        var resumeGen: Long = 0L
        var resumeTerminal: EdgeActivityPillState? = null

        synchronized(lock) {
            val cur = currentState ?: return
            if (isExpanded == expanded) return
            isExpanded = expanded
            timerToCancel = pendingTimerJob
            pendingTimerJob = null
            generation += 1L
            val myGen = generation

            if (expanded) {
                val base = pendingTerminalState ?: cur
                pendingTerminalState = null
                setStateLocked(base.copy(expanded = true, batchItems = burstItems.toList()))
                shouldDispatch = true
            } else {
                val collapsed = cur.copy(expanded = false, batchItems = burstItems.toList())
                setStateLocked(collapsed)
                shouldDispatch = true
                if (activeJobs.isEmpty() && collapsed.phase != EdgePillPhase.RUNNING) {
                    resumeHoldMs = if (collapsed.phase == EdgePillPhase.BLOCKED) BLOCKED_HOLD_MS else DONE_HOLD_MS
                    resumeGen = myGen
                    resumeTerminal = collapsed
                }
            }
        }
        timerToCancel?.cancel()
        if (shouldDispatch) dispatchLatest()
        val term = resumeTerminal ?: return
        launchAutoDismissTimer(floorMs = 0L, terminal = term, holdMs = resumeHoldMs, myGen = resumeGen)
    }

    /**
     * Convenience action for tapping outside or tapping the expanded card header (`#8474`):
     * collapses back to the compact pill if jobs are still running, or closes immediately if already finished.
     */
    fun collapseOrDismiss() {
        val isStillRunning = synchronized(lock) { activeJobs.isNotEmpty() && currentState?.phase == EdgePillPhase.RUNNING }
        if (isStillRunning) {
            setExpanded(false)
        } else {
            dismiss()
        }
    }

    private fun launchAutoDismissTimer(
        floorMs: Long,
        terminal: EdgeActivityPillState,
        holdMs: Long,
        myGen: Long,
    ) {
        val timerJob = scope.launch {
            try {
                if (floorMs > 0L) {
                    delayFn(floorMs)
                    val emitTerminal = synchronized(lock) {
                        if (generation != myGen || activeJobs.isNotEmpty() || isExpanded) {
                            false
                        } else {
                            pendingTerminalState = null
                            setStateLocked(terminal.copy(expanded = false, batchItems = burstItems.toList()))
                            true
                        }
                    }
                    if (!emitTerminal) return@launch
                    dispatchLatest()
                }
                delayFn(holdMs)
                val emitClear = synchronized(lock) {
                    if (generation != myGen || activeJobs.isNotEmpty() || isExpanded) {
                        false
                    } else {
                        pendingTerminalState = null
                        burstItems.clear()
                        setStateLocked(null)
                        burstCount = 0
                        burstBestOutcome = null
                        pendingTimerJob = null
                        true
                    }
                }
                if (emitClear) dispatchLatest()
            } catch (e: CancellationException) {
                throw e
            }
        }
        synchronized(lock) {
            if (generation == myGen && !isExpanded) {
                pendingTimerJob = timerJob
            } else {
                timerJob.cancel()
            }
        }
    }

    /** Explicitly dismiss the pill (tap or swipe-up); suppresses resurrection when those active jobs finish (#8360). */
    fun dismiss() {
        val timerToCancel: Job?
        val wasVisible: Boolean
        synchronized(lock) {
            generation += 1L
            timerToCancel = pendingTimerJob
            pendingTimerJob = null
            pendingTerminalState = null
            isExpanded = false
            wasVisible = currentState != null
            for (jobId in activeJobs.keys) {
                rememberTrackedId(dismissedJobIds, jobId)
            }
            activeJobs.clear()
            burstItems.clear()
            if (wasVisible) setStateLocked(null)
            burstCount = 0
            burstStartedAtMs = 0L
            burstBestOutcome = null
        }
        timerToCancel?.cancel()
        if (wasVisible) dispatchLatest()
    }

    /** Immediately clear all in-memory pill state & cancel pending timers (Mac switched, Edge off, locked, background). */
    fun reset() {
        val timerToCancel: Job?
        val wasVisible: Boolean
        synchronized(lock) {
            generation += 1L
            timerToCancel = pendingTimerJob
            pendingTimerJob = null
            pendingTerminalState = null
            isExpanded = false
            wasVisible = currentState != null
            activeJobs.clear()
            burstItems.clear()
            dismissedJobIds.clear()
            finishedJobIds.clear()
            if (wasVisible) setStateLocked(null)
            burstCount = 0
            burstStartedAtMs = 0L
            burstBestOutcome = null
        }
        timerToCancel?.cancel()
        if (wasVisible) dispatchLatest()
    }

    private fun trimBurstItemsLocked() {
        while (burstItems.size > MAX_BATCH_ITEMS) {
            burstItems.removeLast()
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
        const val MIN_RUNNING_VISIBLE_MS: Long = 1_200L
        const val DONE_HOLD_MS: Long = 2_000L
        const val BLOCKED_HOLD_MS: Long = 3_500L
        const val MAX_BATCH_ITEMS: Int = 8
        private const val MAX_TRACKED_JOB_IDS: Int = 256

        private fun outcomeSeverity(outcome: EdgeActivityOutcome): Int = when (outcome) {
            EdgeActivityOutcome.BLOCKED -> 3
            EdgeActivityOutcome.FAILED -> 2
            EdgeActivityOutcome.SUCCEEDED -> 1
            EdgeActivityOutcome.CANCELED -> 0
        }

        private val BLOCKED_ERROR_CODES = setOf(
            EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
            EdgeErrorCode.EDGE_DENIED.wire,
            EdgeErrorCode.EDGE_PERMISSION_DENIED.wire,
            EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire,
            EdgeErrorCode.EDGE_WITHHELD.wire,
            EdgeErrorCode.EDGE_DISABLED.wire,
            EdgeErrorCode.APPROVAL_UNAVAILABLE.wire,
        )

        /** Map coordinator final state + wire error code into a safe outcome bucket. */
        fun classifyOutcome(finalState: String, errorCode: String?): EdgeActivityOutcome = when {
            finalState == "succeeded" -> EdgeActivityOutcome.SUCCEEDED
            errorCode != null && errorCode in BLOCKED_ERROR_CODES -> EdgeActivityOutcome.BLOCKED
            finalState == "canceled" -> EdgeActivityOutcome.CANCELED
            else -> EdgeActivityOutcome.FAILED
        }

        /**
         * Compact, strictly allowlisted capability label (`#8338`, `#8342`, `#8364`).
         * Maps ONLY the 7 fixed [EdgeCapabilities] IDs; ANY unknown or malformed input
         * (including query params, paths, or arbitrary tokens) falls back strictly to `"edge"`.
         */
        fun shortCapabilityLabel(capabilityId: String): String = when (capabilityId.trim()) {
            EdgeCapabilities.MOBILE_NET_TCP_BATCH -> "tcp_batch"
            EdgeCapabilities.MOBILE_NET_PATH -> "net.path"
            EdgeCapabilities.MOBILE_NET_DIAG -> "net.diag"
            EdgeCapabilities.MOBILE_NET_HTTP -> "net.http"
            EdgeCapabilities.MOBILE_NET_TCP -> "net.tcp"
            EdgeCapabilities.MOBILE_NET_DNS -> "net.dns"
            EdgeCapabilities.MOBILE_NET_UDP -> "net.udp"
            else -> "edge"
        }

        /** Fixed safe reason tag (NEVER raw exception messages, URLs, IPs, or secrets). */
        fun safeBlockTag(outcome: EdgeActivityOutcome, errorCode: String?): String? = when {
            outcome == EdgeActivityOutcome.SUCCEEDED -> null
            errorCode == EdgeErrorCode.EDGE_SSRF_BLOCKED.wire -> "SSRF"
            errorCode == EdgeErrorCode.EDGE_PERMISSION_DENIED.wire -> "权限"
            errorCode == EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire -> "VPN"
            errorCode == EdgeErrorCode.EDGE_WITHHELD.wire -> "脱敏"
            errorCode == EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire -> "无Wi-Fi"
            errorCode == EdgeErrorCode.EDGE_DENIED.wire ||
                errorCode == EdgeErrorCode.EDGE_DISABLED.wire ||
                errorCode == EdgeErrorCode.APPROVAL_UNAVAILABLE.wire -> "策略"
            outcome == EdgeActivityOutcome.CANCELED -> "已取消"
            else -> "失败"
        }

        /** Code-point-safe, control-char-free node display name (max 20 code points). */
        fun sanitizeNodeName(raw: String?): String {
            val cleaned = raw.orEmpty()
                .filter { !it.isISOControl() }
                .trim()
            if (cleaned.isEmpty()) return "Mac"
            val maxCp = 20
            if (cleaned.codePointCount(0, cleaned.length) <= maxCp) return cleaned
            val endIdx = cleaned.offsetByCodePoints(0, maxCp - 1)
            return "${cleaned.substring(0, endIdx)}…"
        }

        /** Compact duration formatting: `14ms`, `380ms`, `1.2s`. */
        fun formatDuration(durationMs: Long): String {
            val clamped = durationMs.coerceAtLeast(0L)
            return if (clamped < 1_000L) {
                "${clamped}ms"
            } else {
                val tenths = (clamped + 50L) / 100L
                "${tenths / 10}.${tenths % 10}s"
            }
        }
    }
}
