package com.agentswitch.kit.edge

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

/** Foreground & lock gate: both system device lock and app lock must be unlocked to accept/approve new jobs (§1.3). */
data class EdgeGateState(
    val enabled: Boolean = false,
    val isForeground: Boolean = false,
    val isDeviceUnlocked: Boolean = false,
    val isAppUnlocked: Boolean = false,
) {
    val canAcceptNewJob: Boolean
        get() = enabled && isForeground && isDeviceUnlocked && isAppUnlocked
}

/** Snapshot of coordinator state observed by Android UI. */
data class EdgeUiSnapshot(
    val enabled: Boolean = false,
    val backhaulReady: String = "offline",
    val canAcceptNewJob: Boolean = false,
    val pairingEpoch: String? = null,
    val connectionEpoch: String? = null,
    val networkEpoch: String? = null,
    val lastHeartbeatAt: Long? = null,
    val capabilities: List<EdgeCapabilityManifest> = emptyList(),
    val pendingJobs: List<EdgePendingJob> = emptyList(),
    val activeJobIds: List<String> = emptyList(),
    val lastErrorCode: String? = null,
)

/**
 * Core Android mobile Edge provider coordinator (`docs/edge-tools-v0.md §1–§3`).
 *
 * Pure `:kit` implementation so the complete registration, atomic `pending -> stream?after=S`, `gap` reconciliation,
 * authenticated heartbeat, partitioned persistence, foreground approval + `ExecLease.canonicalParamsJson` single-source
 * verification, and idempotent result delivery are unit-tested deterministically without Android UI dependencies.
 */
class EdgeCoordinator(
    private val store: EdgePartitionStore,
    private val networkProvider: () -> EdgeNetworkBinding?,
    private val availabilityProvider: () -> Pair<EdgeRuntimeAvailability, EdgeRuntimeAvailability>,
    private val credentialProvider: EdgeFieldCredentialProvider? = null,
    private val forbiddenPortsProvider: () -> Set<Int> = { EdgeSsrfGuard.DEFAULT_CONTROL_PORTS },
    private val nowMs: () -> Long = System::currentTimeMillis,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val customTls: EdgeFieldTransport.TlsConfig? = null,
    private val testAllowLoopbackHosts: Set<String> = emptySet(),
    private val onStateChanged: (EdgeUiSnapshot) -> Unit = {},
) {
    private val mutex = Mutex()
    private val runningJobs = LinkedHashMap<String, Job>()

    private var gate: EdgeGateState = EdgeGateState()
    private var activePartition: EdgePartitionKey? = null
    private var activeApi: AgentSwitchAPI? = null
    private var activeProviderId: String? = null
    private var activeConnectionEpoch: String? = null
    private var backhaulReady: String = "offline"
    private var lastHeartbeatAt: Long? = null
    private var lastErrorCode: String? = null
    private var reconciling: Boolean = false
    private val gapBuffer = ArrayList<EdgeStreamEvent>()

    fun currentSnapshot(): EdgeUiSnapshot {
        val part = activePartition?.let(store::load)
        val (pathAvail, localAvail) = availabilityProvider()
        val caps = EdgeCapabilities.phase1Manifests(pathAvail, localAvail)
        val netEpoch = networkProvider()?.networkEpoch
        val heartbeatFresh = lastHeartbeatAt != null && (nowMs() - lastHeartbeatAt!!) <= EdgeConstants.DEFAULT_HEARTBEAT_STALE_MS
        val effectiveBackhaul = when {
            backhaulReady == "ready" && heartbeatFresh -> "ready"
            backhaulReady == "ready" -> "unknown"
            else -> backhaulReady
        }
        val pending = part?.pendingJobs?.values
            ?.filter { it.jobId !in part.canceledJobIds && it.jobId !in part.completedJobIds && it.state == EdgeExecutionState.PENDING_APPROVAL }
            ?.sortedBy { it.createdAt }
            ?: emptyList()
        return EdgeUiSnapshot(
            enabled = gate.enabled,
            backhaulReady = effectiveBackhaul,
            canAcceptNewJob = gate.canAcceptNewJob,
            pairingEpoch = activePartition?.pairingEpoch,
            connectionEpoch = activeConnectionEpoch,
            networkEpoch = netEpoch,
            lastHeartbeatAt = lastHeartbeatAt,
            capabilities = caps,
            pendingJobs = pending,
            activeJobIds = runningJobs.keys.toList(),
            lastErrorCode = lastErrorCode,
        )
    }

    private fun publish() {
        onStateChanged(currentSnapshot())
    }

    /** Update foreground/lock/enabled gate; when locked or backgrounded, drops `canAcceptNewJob` immediately. */
    suspend fun updateGate(next: EdgeGateState) {
        val prevCanAccept: Boolean
        val api: AgentSwitchAPI?
        val part: EdgePartitionKey?
        val connEpoch: String?
        mutex.withLock {
            prevCanAccept = gate.canAcceptNewJob
            gate = next
            api = activeApi
            part = activePartition
            connEpoch = activeConnectionEpoch
            if (!next.isDeviceUnlocked || !next.isAppUnlocked) {
                // Mark any active leases reconciling rather than falsely marking interrupted (§1.3).
                part?.let { key ->
                    store.update(key) { st ->
                        if (st.activeLeases.isEmpty()) st
                        else st.copy(activeLeases = st.activeLeases.mapValues { (_, v) -> v.copy(reconciling = true) })
                    }
                }
            }
        }
        publish()
        if (prevCanAccept != next.canAcceptNewJob && api != null && part != null && connEpoch != null) {
            sendHeartbeatSafe(api, part, connEpoch)
        }
    }

    /**
     * Register provider, run atomic `GET /edge/jobs/pending` reconciliation, flush any unacked results, and return
     * the committed partition key + cursor `S` ready for `GET /edge/stream?after=S`.
     */
    suspend fun syncAndReconcile(
        api: AgentSwitchAPI,
        nodeFingerprint: String,
        deviceId: String,
        scope: CoroutineScope,
    ): Pair<EdgePartitionKey, Long> {
        val (pathAvail, localAvail) = availabilityProvider()
        val caps = EdgeCapabilities.phase1Manifests(pathAvail, localAvail)
        val netEpoch = networkProvider()?.networkEpoch

        val registerReply = api.registerEdgeProvider(
            EdgeRegisterRequest(
                platform = "android",
                capabilities = caps,
                canAcceptNewJob = gate.canAcceptNewJob,
                activeJobs = currentActiveJobSummaries(),
                networkEpoch = netEpoch,
            ),
        )
        val pendingSnap = api.edgePendingJobs()
        val pairingEpoch = pendingSnap.pairingEpoch.ifBlank {
            registerReply.pairingEpoch ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "missing pairingEpoch")
        }
        val key = EdgePartitionKey(nodeFingerprint = nodeFingerprint, deviceId = deviceId, pairingEpoch = pairingEpoch)

        val newlyNoticed = ArrayList<String>()
        val queuedToClaim = ArrayList<EdgePendingJob>()
        val committedState = mutex.withLock {
            activeApi = api
            activePartition = key
            activeProviderId = registerReply.providerId ?: "device:$deviceId"
            lastErrorCode = null
            store.update(key) { prev ->
                val nextPending = LinkedHashMap<String, EdgePendingJob>()
                val nextCanceled = LinkedHashSet(prev.canceledJobIds)
                for (job in pendingSnap.jobs) {
                    if (job.cancelRequestedAt != null) {
                        nextCanceled.add(job.jobId)
                        continue
                    }
                    // Post-restart `reconciling` items may omit approval fields (#6673/#6677): NEVER re-approve or re-execute them.
                    if (job.state == EdgeExecutionState.RECONCILING || job.state == EdgeExecutionState.ACCEPTED || job.state == EdgeExecutionState.RUNNING) {
                        continue
                    }
                    nextPending[job.jobId] = job
                    if (job.jobId !in prev.pendingJobs && job.state == EdgeExecutionState.PENDING_APPROVAL) {
                        newlyNoticed.add(job.jobId)
                    }
                    if (job.state == EdgeExecutionState.QUEUED && job.jobId !in prev.completedJobIds && job.jobId !in prev.activeLeases) {
                        queuedToClaim.add(job)
                    }
                }
                prev.copy(
                    cursor = maxOf(prev.cursor, pendingSnap.cursor),
                    pendingJobs = nextPending,
                    canceledJobIds = nextCanceled,
                )
            }
        }
        publish()

        // Notice-ack ONLY AFTER pending jobs have been atomically persisted (§1.1 #3).
        for (jobId in newlyNoticed) {
            runCatching { api.edgeNoticeAck(jobId) }
        }
        // Flush any terminal results whose `deliveryAcked` was not yet received.
        flushPendingResults(api, key)
        // Claim pre-approved queued jobs ONLY when unlocked & in foreground and not reconciling.
        if (gate.canAcceptNewJob && !reconciling) {
            for (job in queuedToClaim) {
                claimAndExecuteQueued(api, key, job, scope)
            }
        }
        return key to committedState.cursor
    }

    /**
     * Run one complete `syncAndReconcile` -> `GET /edge/stream?after=S` session until the stream closes, is revoked,
     * or cancelled. Never trusts `SSEParser.lastId`; persists events before advancing cursor `S`.
     */
    suspend fun runSession(
        api: AgentSwitchAPI,
        nodeFingerprint: String,
        deviceId: String,
        scope: CoroutineScope,
    ) {
        val (key, cursor) = syncAndReconcile(api, nodeFingerprint, deviceId, scope)
        try {
            api.edgeStream(afterSeq = cursor) { event ->
                handleStreamEvent(api, key, event, scope)
            }
        } finally {
            mutex.withLock {
                if (activeApi === api) {
                    backhaulReady = "unknown"
                    activeConnectionEpoch = null
                    store.update(key) { st ->
                        if (st.activeLeases.isEmpty()) st
                        else st.copy(activeLeases = st.activeLeases.mapValues { (_, v) -> v.copy(reconciling = true) })
                    }
                }
            }
            publish()
        }
    }

    /** Handle one parsed SSE frame; returns false to close the stream. */
    suspend fun handleStreamEvent(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        event: EdgeStreamEvent,
        scope: CoroutineScope,
    ): Boolean {
        when (event) {
            is EdgeStreamEvent.Heartbeat -> {
                val c = event.challenge
                if (c.deviceId != key.deviceId || c.pairingEpoch != key.pairingEpoch) {
                    return false
                }
                mutex.withLock {
                    activeConnectionEpoch = c.connectionEpoch
                    lastHeartbeatAt = nowMs()
                    backhaulReady = "ready"
                }
                publish()
                sendHeartbeatSafe(api, key, c.connectionEpoch)
                return true
            }
            is EdgeStreamEvent.Gap -> {
                // Full reconciliation on gap: buffer incoming events and NEVER start old jobs before reconcile finishes (§1.1 #1).
                mutex.withLock { reconciling = true }
                try {
                    val snap = api.edgePendingJobs()
                    if (snap.pairingEpoch != key.pairingEpoch) return false
                    val toNotice = ArrayList<String>()
                    val toClaim = ArrayList<EdgePendingJob>()
                    val buffered: List<EdgeStreamEvent>
                    mutex.withLock {
                        store.update(key) { prev ->
                            val nextPending = LinkedHashMap<String, EdgePendingJob>()
                            val nextCanceled = LinkedHashSet(prev.canceledJobIds)
                            for (j in snap.jobs) {
                                if (j.cancelRequestedAt != null) {
                                    nextCanceled.add(j.jobId)
                                } else if (j.state == EdgeExecutionState.RECONCILING || j.state == EdgeExecutionState.ACCEPTED || j.state == EdgeExecutionState.RUNNING) {
                                    // Reconcile/flush only; never re-execute.
                                } else {
                                    nextPending[j.jobId] = j
                                    if (j.jobId !in prev.pendingJobs && j.state == EdgeExecutionState.PENDING_APPROVAL) {
                                        toNotice.add(j.jobId)
                                    }
                                    if (j.state == EdgeExecutionState.QUEUED && j.jobId !in prev.completedJobIds && j.jobId !in prev.activeLeases) {
                                        toClaim.add(j)
                                    }
                                }
                            }
                            prev.copy(
                                cursor = maxOf(prev.cursor, snap.cursor),
                                pendingJobs = nextPending,
                                canceledJobIds = nextCanceled,
                            )
                        }
                        reconciling = false
                        buffered = gapBuffer.toList()
                        gapBuffer.clear()
                    }
                    publish()
                    for (id in toNotice) runCatching { api.edgeNoticeAck(id) }
                    flushPendingResults(api, key)
                    if (gate.canAcceptNewJob) {
                        for (j in toClaim) claimAndExecuteQueued(api, key, j, scope)
                    }
                    val afterCursor = store.load(key).cursor
                    for (b in buffered) {
                        val bSeq = when (b) {
                            is EdgeStreamEvent.JobPendingApproval -> b.seq
                            is EdgeStreamEvent.JobQueued -> b.seq
                            is EdgeStreamEvent.JobCanceled -> b.seq
                            is EdgeStreamEvent.JobUpdated -> b.seq
                            else -> Long.MAX_VALUE
                        }
                        if (bSeq > afterCursor) handleStreamEvent(api, key, b, scope)
                    }
                } finally {
                    mutex.withLock { reconciling = false }
                }
                return true
            }
            is EdgeStreamEvent.Revoked -> {
                mutex.withLock {
                    backhaulReady = "offline"
                    activeConnectionEpoch = null
                    lastErrorCode = EdgeErrorCode.EDGE_UNAUTHORIZED.wire
                }
                publish()
                return false
            }
            is EdgeStreamEvent.JobPendingApproval -> {
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                // Persist event atomically FIRST, advance cursor SECOND, then send notice-ack (never grants execution!).
                mutex.withLock {
                    store.update(key) { prev ->
                        prev.copy(
                            cursor = maxOf(prev.cursor, event.seq),
                            pendingJobs = prev.pendingJobs + (event.job.jobId to event.job),
                        )
                    }
                }
                publish()
                runCatching { api.edgeNoticeAck(event.job.jobId) }
                return true
            }
            is EdgeStreamEvent.JobQueued -> {
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                val shouldClaim = mutex.withLock {
                    val prev = store.load(key)
                    store.save(
                        prev.copy(
                            cursor = maxOf(prev.cursor, event.seq),
                            pendingJobs = prev.pendingJobs + (event.job.jobId to event.job),
                        ),
                    )
                    gate.canAcceptNewJob &&
                        event.job.jobId !in prev.completedJobIds &&
                        event.job.jobId !in prev.activeLeases &&
                        event.job.jobId !in prev.canceledJobIds
                }
                publish()
                if (shouldClaim) {
                    claimAndExecuteQueued(api, key, event.job, scope)
                }
                return true
            }
            is EdgeStreamEvent.JobCanceled -> {
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                val running = mutex.withLock {
                    store.update(key) { prev ->
                        prev.copy(
                            cursor = maxOf(prev.cursor, event.seq),
                            pendingJobs = prev.pendingJobs - event.jobId,
                            canceledJobIds = prev.canceledJobIds + event.jobId,
                        )
                    }
                    runningJobs.remove(event.jobId)
                }
                running?.cancel()
                publish()
                return true
            }
            is EdgeStreamEvent.JobUpdated -> {
                if (event.seq > 0L) {
                    mutex.withLock {
                        store.update(key) { prev -> prev.copy(cursor = maxOf(prev.cursor, event.seq)) }
                    }
                }
                return true
            }
            is EdgeStreamEvent.Ignored -> return true
        }
    }

    /** Foreground user denies a pending job. */
    suspend fun denyJob(jobId: String) {
        val (api, key) = requireActiveSession()
        if (!gate.canAcceptNewJob) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device and app must be unlocked in foreground")
        }
        api.edgeSubmitApproval(jobId, EdgeApprovalRequest(decision = "deny"))
        mutex.withLock {
            store.update(key) { prev ->
                prev.copy(
                    pendingJobs = prev.pendingJobs - jobId,
                    completedJobIds = prev.completedJobIds + jobId,
                )
            }
        }
        publish()
    }

    /** Read-only TLS certificate probe so the user can inspect `tls_sha256:` before approving an HTTPS target (#6676). */
    suspend fun probeTargetIdentity(targetOrigin: String, deadlineMs: Long = nowMs() + 10_000L): String {
        val activeBinding = networkProvider()
            ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "no bound network")
        val probed = withContext(ioDispatcher) {
            EdgeFieldTransport.executeNetDiag(
                targetOrigin = targetOrigin,
                binding = activeBinding,
                policy = EdgeSsrfGuard.Policy(
                    forbiddenPorts = forbiddenPortsProvider(),
                    allowApprovedPrivate = true,
                    allowHttp = false,
                    localInterfaceIps = activeBinding.localInterfaceIps(),
                    testAllowLoopbackHosts = testAllowLoopbackHosts,
                ),
                timeoutMs = 10_000,
                deadlineMs = deadlineMs,
                nowMs = nowMs,
                customTls = customTls,
            )
        }
        return probed.tlsIdentity
            ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "unable to verify tls_sha256 identity")
    }

    /**
     * Foreground user approves a pending job with complete frozen snapshot (`Approve Once` or scoped `Grant TTL`),
     * verifies the returned `ExecLease` against `savedApproval.paramsDigest` using ONLY `canonicalParamsJson`,
     * and launches execution.
     */
    suspend fun approveJob(
        jobId: String,
        scope: CoroutineScope,
        grantTtlSec: Int? = null,
        confirmedTargetIdentity: String? = null,
    ): EdgeApprovalReply {
        val (api, key) = requireActiveSession()
        if (!gate.canAcceptNewJob) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device and app must be unlocked in foreground to approve")
        }
        val state = store.load(key)
        val job = state.pendingJobs[jobId]
            ?: throw EdgeException(EdgeErrorCode.EDGE_NOT_FOUND, "pending job not found")
        if (jobId in state.canceledJobIds || job.cancelRequestedAt != null) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "job already canceled")
        }
        val now = nowMs()
        if (job.deadlineAt > 0L && now >= job.deadlineAt) {
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "job deadline already passed")
        }
        if (job.paramsDigest.isBlank()) {
            throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "pending job missing paramsDigest")
        }

        val binding = networkProvider()
        val netEpoch = binding?.networkEpoch
        if (job.targetOrigin != null && netEpoch.isNullOrBlank()) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "networkEpoch required for network capability")
        }

        // Resolve concrete `tls_sha256:` identity for https targets before submitting approval snapshot.
        var targetIdentity = confirmedTargetIdentity?.takeIf { it.isNotBlank() } ?: job.targetIdentity
        if (job.targetOrigin != null && job.targetOrigin.startsWith("https://") && targetIdentity.isNullOrBlank()) {
            val activeBinding = binding ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "no bound network")
            val probed = withContext(ioDispatcher) {
                EdgeFieldTransport.executeNetDiag(
                    targetOrigin = job.targetOrigin,
                    binding = activeBinding,
                    policy = EdgeSsrfGuard.Policy(
                        forbiddenPorts = forbiddenPortsProvider(),
                        allowApprovedPrivate = true,
                        allowHttp = false,
                        localInterfaceIps = activeBinding.localInterfaceIps(),
                        testAllowLoopbackHosts = testAllowLoopbackHosts,
                    ),
                    timeoutMs = 10_000,
                    deadlineMs = if (job.deadlineAt > 0L) job.deadlineAt else now + 10_000L,
                    nowMs = nowMs,
                    customTls = customTls,
                )
            }
            targetIdentity = probed.tlsIdentity
                ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "unable to verify tls_sha256 identity")
        }

        val credentialVersion = if (job.credentialRef != "none" && job.credentialVersion == "pending_device") {
            credentialProvider?.versionOf(job.credentialRef)
                ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "local credential unavailable or device locked")
        } else {
            job.credentialVersion.ifBlank { "none" }
        }

        val providerId = job.providerId.ifBlank { activeProviderId ?: "device:${key.deviceId}" }
        val expiresAt = if (job.deadlineAt > 0L) job.deadlineAt else now + 60_000L
        val snapshot = EdgeApprovalSnapshot(
            requesterScope = job.requesterScope,
            providerId = providerId,
            pairingEpoch = key.pairingEpoch,
            capabilityId = job.capabilityId,
            manifestHash = job.manifestHash,
            targetOrigin = job.targetOrigin,
            targetIdentity = targetIdentity,
            networkEpoch = netEpoch,
            paramsDigest = job.paramsDigest,
            credentialRef = job.credentialRef.ifBlank { "none" },
            credentialVersion = credentialVersion,
            expiresAt = expiresAt,
        )
        val saved = EdgeSavedApproval(
            jobId = jobId,
            paramsDigest = job.paramsDigest,
            snapshot = snapshot,
            approvedAt = now,
        )
        // Persist local approval snapshot BEFORE sending approval POST so ExecLease verification is bound to it.
        mutex.withLock {
            store.update(key) { prev ->
                prev.copy(savedApprovals = prev.savedApprovals + (jobId to saved))
            }
        }

        val reply = api.edgeSubmitApproval(
            jobId,
            EdgeApprovalRequest(
                decision = "approve",
                grantTtlSec = grantTtlSec?.takeIf { it > 0 },
                snapshot = snapshot,
            ),
        )
        val lease = reply.lease
            ?: throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "daemon approved without issuing ExecLease")
        // `/approval` advances dispatchEpoch by +1 and must match both reply.dispatchEpoch and lease.dispatchEpoch (#6673).
        val expectedDispatchEpoch = job.dispatchEpoch + 1
        if (reply.dispatchEpoch != expectedDispatchEpoch) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "approval reply dispatchEpoch mismatch")
        }

        launchVerifiedLease(api, key, job, saved, lease, expectedDispatchEpoch, scope)
        return reply
    }

    /** Claim a pre-approved `queued` job and verify single-source `ExecLease` before executing. */
    private suspend fun claimAndExecuteQueued(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        scope: CoroutineScope,
    ) {
        if (!gate.canAcceptNewJob) return
        if (job.cancelRequestedAt != null) return
        val reply = try {
            api.edgeClaimJob(job.jobId, job.dispatchEpoch)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            return
        }
        val state = store.load(key)
        val saved = state.savedApprovals[job.jobId] ?: EdgeSavedApproval(
            jobId = job.jobId,
            paramsDigest = job.paramsDigest,
            snapshot = EdgeApprovalSnapshot(
                requesterScope = job.requesterScope,
                providerId = job.providerId.ifBlank { activeProviderId ?: "device:${key.deviceId}" },
                pairingEpoch = key.pairingEpoch,
                capabilityId = job.capabilityId,
                manifestHash = job.manifestHash,
                targetOrigin = job.targetOrigin,
                targetIdentity = job.targetIdentity,
                networkEpoch = networkProvider()?.networkEpoch,
                paramsDigest = job.paramsDigest,
                credentialRef = job.credentialRef.ifBlank { "none" },
                credentialVersion = job.credentialVersion.ifBlank { "none" },
                expiresAt = job.deadlineAt,
            ),
            approvedAt = nowMs(),
        )
        // `/claim` keeps the queued job's exact dispatchEpoch (#6673).
        launchVerifiedLease(api, key, job, saved, reply.lease, job.dispatchEpoch, scope)
    }

    private suspend fun launchVerifiedLease(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        expectedDispatchEpoch: Int,
        scope: CoroutineScope,
    ) {
        val current = store.load(key)
        if (job.jobId in current.completedJobIds || job.jobId in current.activeLeases) return

        // Single-source ExecLease verification (#6641 / #6649 / #6661 / #6673): ONLY parse `lease.canonicalParamsJson`!
        val canonicalParams: JsonObject = try {
            EdgeLeaseVerifier.verifyAndParseParams(
                lease = lease,
                expectedJobId = job.jobId,
                expectedPairingEpoch = key.pairingEpoch,
                expectedDispatchEpoch = expectedDispatchEpoch,
                expectedParamsDigest = saved.paramsDigest,
                nowMs = nowMs(),
                isCanceled = job.jobId in current.canceledJobIds || job.cancelRequestedAt != null,
            )
        } catch (e: EdgeException) {
            val req = EdgeResultRequest(
                dispatchEpoch = lease.dispatchEpoch,
                state = "failed",
                errorCode = e.code.wire,
            )
            submitAndPersistResult(api, key, job.jobId, req)
            throw e
        }

        val leaseRecord = EdgeActiveLeaseRecord(
            jobId = job.jobId,
            dispatchEpoch = lease.dispatchEpoch,
            leaseExpiresAt = lease.leaseExpiresAt,
            startedAt = nowMs(),
        )
        mutex.withLock {
            store.update(key) { prev ->
                prev.copy(
                    pendingJobs = prev.pendingJobs - job.jobId,
                    activeLeases = prev.activeLeases + (job.jobId to leaseRecord),
                )
            }
        }
        publish()

        val execJob = scope.launch {
            executeJobWithLease(api, key, job, saved.snapshot, lease, canonicalParams)
        }
        mutex.withLock { runningJobs[job.jobId] = execJob }
        publish()
    }

    private suspend fun executeJobWithLease(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        snapshot: EdgeApprovalSnapshot,
        lease: EdgeExecLease,
        params: JsonObject,
    ) {
        suspend fun step(s: EdgeProgressStep) {
            runCatching { api.edgeReportProgress(job.jobId, lease.dispatchEpoch, s) }
        }
        val reportStepSync: (EdgeProgressStep) -> Unit = { _ -> /* steps reported at key boundaries below */ }

        try {
            step(EdgeProgressStep.STARTED)
            val stateCheck = store.load(key)
            if (job.jobId in stateCheck.canceledJobIds) {
                submitAndPersistResult(api, key, job.jobId, EdgeResultRequest(lease.dispatchEpoch, "canceled", errorCode = EdgeErrorCode.EDGE_DENIED.wire))
                return
            }
            if (nowMs() >= lease.leaseExpiresAt) {
                submitAndPersistResult(api, key, job.jobId, EdgeResultRequest(lease.dispatchEpoch, "failed", errorCode = EdgeErrorCode.EDGE_EXPIRED.wire))
                return
            }

            step(EdgeProgressStep.EXECUTING)
            val binding = networkProvider()
                ?: throw EdgeException(EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE, "no active network binding")
            val resultPair: Pair<JsonObject, EdgeTargetReachableReport?> = withContext(ioDispatcher) {
                when (job.capabilityId) {
                    EdgeCapabilities.MOBILE_NET_PATH -> {
                        val observed = binding.observeNetPath()
                        val redacted = EdgeRedactor().redactJson(observed)
                        if (redacted !is EdgeRedactor.Outcome.Ok) {
                            throw EdgeException(EdgeErrorCode.EDGE_WITHHELD, "mobile.net.path output withheld")
                        }
                        (redacted.value as JsonObject) to null
                    }
                    EdgeCapabilities.MOBILE_NET_DIAG -> {
                        val origin = snapshot.targetOrigin
                            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "mobile.net.diag requires targetOrigin")
                        val timeoutSec = params["timeoutSec"]?.jsonPrimitive?.doubleOrNull?.toInt()?.coerceIn(1, 30) ?: 15
                        val diag = EdgeFieldTransport.executeNetDiag(
                            targetOrigin = origin,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = true,
                                allowHttp = true,
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            timeoutMs = timeoutSec * 1000,
                            deadlineMs = lease.leaseExpiresAt,
                            expectedTlsIdentity = snapshot.targetIdentity,
                            nowMs = nowMs,
                            onStep = reportStepSync,
                            customTls = customTls,
                        )
                        diag.toJson() to EdgeTargetReachableReport(origin = origin, status = "reachable", networkEpoch = binding.networkEpoch)
                    }
                    EdgeCapabilities.MOBILE_NET_HTTP -> {
                        val origin = snapshot.targetOrigin
                            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "mobile.net.http requires targetOrigin")
                        val method = params["method"]?.jsonPrimitive?.content ?: "GET"
                        val path = params["path"]?.jsonPrimitive?.content ?: "/"
                        val headersMap = (params["headers"] as? JsonObject)?.entries?.associate { (k, v) -> k to v.jsonPrimitive.content } ?: emptyMap()
                        val body = params["body"]?.jsonPrimitive?.content
                        val authScheme = params["authScheme"]?.jsonPrimitive?.content
                        val httpRes = EdgeFieldTransport.executeNetHttp(
                            targetOrigin = origin,
                            method = method,
                            relativePath = path,
                            headers = headersMap,
                            body = body,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = true,
                                allowHttp = snapshot.credentialRef == "none" && origin.startsWith("http://"),
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            expectedTlsIdentity = snapshot.targetIdentity,
                            credentialRef = snapshot.credentialRef,
                            expectedCredentialVersion = snapshot.credentialVersion,
                            authScheme = authScheme,
                            credentialProvider = credentialProvider,
                            maxRequestBytes = 65536,
                            maxResponseBytes = EdgeConstants.MAX_EDGE_RESULT_BYTES,
                            timeoutMs = 30_000,
                            deadlineMs = lease.leaseExpiresAt,
                            nowMs = nowMs,
                            onStep = reportStepSync,
                            customTls = customTls,
                        )
                        httpRes.toJson() to EdgeTargetReachableReport(origin = origin, status = "reachable", networkEpoch = binding.networkEpoch)
                    }
                    else -> throw EdgeException(EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE, "unsupported mobile capability")
                }
            }

            step(EdgeProgressStep.UPLOADING)
            submitAndPersistResult(
                api,
                key,
                job.jobId,
                EdgeResultRequest(
                    dispatchEpoch = lease.dispatchEpoch,
                    state = "succeeded",
                    result = resultPair.first,
                    errorCode = null,
                    targetReachable = resultPair.second,
                ),
            )
        } catch (e: CancellationException) {
            val isCanceled = job.jobId in store.load(key).canceledJobIds
            if (isCanceled) {
                submitAndPersistResult(
                    api,
                    key,
                    job.jobId,
                    EdgeResultRequest(lease.dispatchEpoch, "canceled", errorCode = EdgeErrorCode.EDGE_DENIED.wire),
                )
            }
            throw e
        } catch (e: EdgeException) {
            // Preserve `responseReceived` fail-closed semantics: withheld after receiving response reports `unknown` (#6660).
            val finalState = if (e.responseReceived && e.code == EdgeErrorCode.EDGE_WITHHELD) "unknown" else "failed"
            submitAndPersistResult(
                api,
                key,
                job.jobId,
                EdgeResultRequest(
                    dispatchEpoch = lease.dispatchEpoch,
                    state = finalState,
                    errorCode = e.code.wire,
                ),
            )
        } catch (_: Exception) {
            submitAndPersistResult(
                api,
                key,
                job.jobId,
                EdgeResultRequest(
                    dispatchEpoch = lease.dispatchEpoch,
                    state = "failed",
                    errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                ),
            )
        } finally {
            mutex.withLock { runningJobs.remove(job.jobId) }
            publish()
        }
    }

    /** Persist terminal result in partition outbox first, then submit until `deliveryAcked == true` (§1.1 #3). */
    private suspend fun submitAndPersistResult(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        jobId: String,
        request: EdgeResultRequest,
    ) {
        val pending = EdgePendingResult(jobId = jobId, request = request, createdAt = nowMs())
        mutex.withLock {
            store.update(key) { prev ->
                prev.copy(
                    activeLeases = prev.activeLeases - jobId,
                    completedJobIds = prev.completedJobIds + jobId,
                    pendingResults = prev.pendingResults + (jobId to pending),
                )
            }
        }
        try {
            val reply = api.edgeSubmitResult(jobId, request)
            if (reply.deliveryAcked) {
                mutex.withLock {
                    store.update(key) { prev ->
                        prev.copy(
                            pendingResults = prev.pendingResults - jobId,
                            savedApprovals = prev.savedApprovals - jobId,
                        )
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: APIError.Http) {
            // Terminal/stale-epoch 404 or 409 means Daemon will never accept this epoch; drop outbox entry cleanly.
            if (e.status == 404 || e.status == 409) {
                mutex.withLock {
                    store.update(key) { prev -> prev.copy(pendingResults = prev.pendingResults - jobId) }
                }
            }
        } catch (_: Exception) {
            // Keep in `pendingResults` outbox for idempotent retry on reconnect.
        }
        publish()
    }

    /** Re-submit any unacked results in the current partition until `deliveryAcked == true`. */
    suspend fun flushPendingResults(api: AgentSwitchAPI, key: EdgePartitionKey) {
        val outbox = store.load(key).pendingResults.values.toList()
        for (item in outbox) {
            try {
                val reply = api.edgeSubmitResult(item.jobId, item.request)
                if (reply.deliveryAcked) {
                    mutex.withLock {
                        store.update(key) { prev ->
                            prev.copy(
                                pendingResults = prev.pendingResults - item.jobId,
                                savedApprovals = prev.savedApprovals - item.jobId,
                            )
                        }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: APIError.Http) {
                if (e.status == 404 || e.status == 409) {
                    mutex.withLock {
                        store.update(key) { prev -> prev.copy(pendingResults = prev.pendingResults - item.jobId) }
                    }
                }
            } catch (_: Exception) {
                // Retry on next reconcile.
            }
        }
    }

    /** Notify Daemon immediately when active network changes (triggers server grant revocation on network switch). */
    suspend fun onNetworkChanged() {
        val (api, key, connEpoch) = mutex.withLock { Triple(activeApi, activePartition, activeConnectionEpoch) }
        publish()
        if (api != null && key != null && connEpoch != null) {
            sendHeartbeatSafe(api, key, connEpoch)
        }
    }

    private suspend fun sendHeartbeatSafe(api: AgentSwitchAPI, key: EdgePartitionKey, connEpoch: String) {
        try {
            api.edgeHeartbeat(
                EdgeHeartbeatRequest(
                    pairingEpoch = key.pairingEpoch,
                    connectionEpoch = connEpoch,
                    canAcceptNewJob = gate.canAcceptNewJob,
                    activeJobs = currentActiveJobSummaries(),
                    networkEpoch = networkProvider()?.networkEpoch,
                ),
            )
            mutex.withLock {
                lastHeartbeatAt = nowMs()
                backhaulReady = "ready"
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            mutex.withLock { backhaulReady = "unknown" }
        }
        publish()
    }

    private fun currentActiveJobSummaries(): List<EdgeActiveJobSummary> =
        runningJobs.keys.map { EdgeActiveJobSummary(jobId = it, resumable = false) }

    private fun requireActiveSession(): Pair<AgentSwitchAPI, EdgePartitionKey> {
        val api = activeApi ?: throw EdgeException(EdgeErrorCode.EDGE_UNAUTHORIZED, "not connected to paired Mac")
        val key = activePartition ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "edge partition not initialized")
        return api to key
    }
}
