package com.agentswitch.kit.edge

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.doubleOrNull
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
 * Frozen execution context pinned BEFORE `/approval` or `/claim` and re-verified after every suspension point,
 * before field DNS/socket I/O, and before deferred credential unseal (#6699/#6700).
 */
private data class PinnedExecutionContext(
    val api: AgentSwitchAPI,
    val partition: EdgePartitionKey,
    val sessionGeneration: Long,
    val nodePurgeGen: Long,
    val connectionEpoch: String?,
    val binding: EdgeNetworkBinding?,
    val networkEpoch: String?,
    val requireNetwork: Boolean,
    val autoApproved: Boolean = false,
    val gateGeneration: Long = 0L,
)

/**
 * Core Android mobile Edge provider coordinator (`docs/edge-tools-v0.md §1–§3`).
 *
 * Pure `:kit` implementation so registration, atomic `pending -> stream?after=S`, `gap` reconciliation,
 * authenticated heartbeat, partitioned persistence, foreground approval + `ExecLease.canonicalParamsJson` single-source
 * verification, pinned-network execution, and idempotent result delivery are unit-tested deterministically.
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
    /**
     * Optional per-node pairing-epoch gate (`#7191`): called BEFORE committing a partition or accepting work whenever
     * the server reports a `pairingEpoch`. Returning `false` (e.g. rotated pairingEpoch reset the node to OFF) aborts
     * registration immediately and tears down the session.
     */
    private val onPairingEpochObserved: (nodeFingerprint: String, deviceId: String, serverPairingEpoch: String) -> Boolean = { _, _, _ -> true },
    /**
     * When `true` (production mobile provider mode `#7393`/`#7400`), eligible `credentialRef == "none"` `pending_approval`
     * jobs auto-probe TLS if needed and execute automatically while foreground & unlocked without popping a prompt.
     * Credentialed jobs (`credentialRef != "none"`) ALWAYS require explicit manual approval.
     */
    private val autoApproveNonCredentialed: Boolean = false,
    private val deviceInfoProvider: () -> EdgeDeviceInfo? = { null },
    private val onTunnelStreamEvent: (suspend (AgentSwitchAPI, EdgePartitionKey, EdgeStreamEvent) -> Unit)? = null,
    private val onTunnelSessionInvalidated: ((String) -> Unit)? = null,
    private val allowPublicEgressProvider: () -> Boolean = { false },
    private val publicEgressEpochProvider: () -> Long = { 0L },
    private val onActivityEvent: (EdgeActivityEvent) -> Unit = {},
    private val onStateChanged: (EdgeUiSnapshot) -> Unit = {},
) {
    private val mutex = Mutex()
    // Monotonic session/sync/reconcile/gate/network generations invalidate stale syncs, queued launches, probes, and auto-approved jobs (#6733/#7433/#7458/#7462).
    private val sessionGeneration = AtomicLong(0L)
    private val syncGeneration = AtomicLong(0L)
    private val reconcileGeneration = AtomicLong(0L)
    private val committedReconcileGeneration = AtomicLong(0L)
    private val gateGeneration = AtomicLong(0L)
    private val networkGeneration = AtomicLong(0L)
    private val autoAttemptSeq = AtomicLong(0L)
    // Monotonic per-scope foreground approval sequence prevents late `/approval` replies from overwriting newer grants (#6912).
    private val approvalSeqCounter = AtomicLong(0L)
    private val latestScopeApprovalSeq = HashMap<Pair<EdgePartitionKey, String>, Long>()
    private val scopePreexistingPendingIds = HashMap<Pair<EdgePartitionKey, String>, Set<String>>()
    // Partition-scoped running jobs so Mac A's jobs NEVER leak into Mac B's activeJobs registration (#6701).
    private val runningJobs = LinkedHashMap<Pair<EdgePartitionKey, String>, Job>()
    // Keys inside `runningJobs` that were launched via auto-approve and must abort immediately on background/lock (#7433).
    private val autoApprovedRunningKeys = HashSet<Pair<EdgePartitionKey, String>>()
    private data class TrackedAutoApprove(
        val job: Job,
        val attemptKey: Pair<EdgePartitionKey, String>,
        val attemptToken: Long,
        val permanentFailureCommitted: java.util.concurrent.atomic.AtomicBoolean = java.util.concurrent.atomic.AtomicBoolean(false),
    )
    // Partition-scoped in-flight auto-approval coroutines (cancelled immediately on lock/disable/cancel/forget/reconcile/net-change; #7393/#7458/#7462).
    private val autoApproveJobs = LinkedHashMap<Pair<EdgePartitionKey, String>, TrackedAutoApprove>()
    // Bounded per-(partition, jobId, dispatchEpoch) auto-approval attempt ownership map to prevent retry storms and cross-attempt release races (#7393/#7458).
    private val autoApprovalAttempted = LinkedHashMap<Pair<EdgePartitionKey, String>, Long>()
    // Tracks `/approval` and `/claim` HTTP calls currently in-flight in THIS process so reconciliation never interrupts them (#6802).
    private val inFlightLeaseRequests = HashSet<Pair<EdgePartitionKey, String>>()
    // In-memory partition-scoped claim suppression fallback if disk save fails on `409 edge_expired` (#6943/#6952).
    private val memoryBlockedClaimKeys = HashSet<Pair<EdgePartitionKey, String>>()
    private val lastFlushAtByPartition = LinkedHashMap<String, Long>()
    private val lastLeaseReconcileAtByPartition = LinkedHashMap<String, Long>()
    @Volatile
    private var sessionScope: CoroutineScope? = null

    @Volatile
    private var gate: EdgeGateState = EdgeGateState()
    @Volatile
    private var activePartition: EdgePartitionKey? = null
    @Volatile
    private var activeApi: AgentSwitchAPI? = null
    private var activeProviderId: String? = null
    @Volatile
    private var activeConnectionEpoch: String? = null
    @Volatile
    private var sessionRevoked: Boolean = false
    private var lastRegisteredAvailability: Pair<EdgeRuntimeAvailability, EdgeRuntimeAvailability>? = null
    private var lastRegisteredKey: EdgePartitionKey? = null
    private var backhaulReady: String = "offline"
    private var lastHeartbeatAt: Long? = null
    private var lastErrorCode: String? = null
    @Volatile
    private var reconciling: Boolean = false
    private val gapBuffer = ArrayList<EdgeStreamEvent>()
    // Highest unreached `Gap.notice.cursor` required before thawing auto-approval on a given partition (#7500/#7506).
    private val pendingGapMinCursorByPartition = HashMap<EdgePartitionKey, Long>()
    private val nodePurgeCounters = java.util.concurrent.ConcurrentHashMap<String, AtomicLong>()
    // Cancelables bound strictly to public-egress `tcp_batch` sockets (private LAN jobs are NEVER touched on toggle; #8536 ①).
    private val publicEgressCancelLock = Any()
    private val publicEgressCancelables = LinkedHashSet<() -> Unit>()

    /** Immediately revoke in-flight/queued public `tcp_batch` probes when public egress toggle/epoch changes (#8536 ①). */
    fun onPublicEgressChanged() {
        val toCancel = synchronized(publicEgressCancelLock) {
            publicEgressCancelables.toList()
        }
        for (c in toCancel) runCatching { c() }
    }

    private fun registerPublicEgressCancelable(
        batchEnabled: Boolean,
        batchEpoch: Long,
        cancel: () -> Unit,
    ): () -> Unit {
        fun stillValid(): Boolean =
            batchEnabled && allowPublicEgressProvider() && publicEgressEpochProvider() == batchEpoch
        if (!stillValid()) {
            runCatching { cancel() }
            return {}
        }
        synchronized(publicEgressCancelLock) {
            if (!stillValid()) {
                runCatching { cancel() }
                return {}
            }
            publicEgressCancelables.add(cancel)
        }
        return {
            synchronized(publicEgressCancelLock) { publicEgressCancelables.remove(cancel) }
        }
    }

    private fun isReconciliationSettled(): Boolean =
        !reconciling && reconcileGeneration.get() == committedReconcileGeneration.get()

    private fun nodePurgeCount(nodeFingerprint: String): Long =
        nodePurgeCounters[EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)]?.get() ?: 0L

    private fun isAutoApproveEligibleCredential(job: EdgePendingJob): Boolean =
        (job.credentialRef.isBlank() || job.credentialRef == "none") && job.credentialVersion != "pending_device"

    /** All capabilities except pure-observation `mobile.net.path` perform field I/O and require a pinned network binding. */
    private fun capabilityRequiresNetwork(capabilityId: String, targetOrigin: String?): Boolean =
        targetOrigin != null || capabilityId != EdgeCapabilities.MOBILE_NET_PATH

    /** Hard-reject any non-`none` credential on capabilities whose contract strictly declares `authModes = ["none"]` (§1.3). */
    private fun assertCredentialAllowedForCapability(capabilityId: String, credentialRef: String?, credentialVersion: String? = null) {
        if (capabilityId in EdgeCapabilities.NO_CREDENTIAL_CAPABILITIES) {
            val ref = credentialRef?.trim().orEmpty()
            val ver = credentialVersion?.trim().orEmpty()
            if ((ref.isNotEmpty() && ref != "none") || ver == "pending_device") {
                throw EdgeException(EdgeErrorCode.EDGE_DENIED, "credentials are forbidden for $capabilityId")
            }
        }
    }

    private fun autoAttemptKey(key: EdgePartitionKey, job: EdgePendingJob): Pair<EdgePartitionKey, String> =
        key to "${job.jobId}|${job.dispatchEpoch}"

    private fun clearAutoApprovalAttemptedForNode(normFp: String) {
        synchronized(autoApprovalAttempted) {
            val iter = autoApprovalAttempted.entries.iterator()
            while (iter.hasNext()) {
                if (EdgeNodeAllowList.normalizeFingerprint(iter.next().key.first.nodeFingerprint) == normFp) {
                    iter.remove()
                }
            }
        }
    }

    private fun clearAutoApprovalAttemptedForPartition(key: EdgePartitionKey) {
        synchronized(autoApprovalAttempted) {
            val iter = autoApprovalAttempted.entries.iterator()
            while (iter.hasNext()) {
                if (iter.next().key.first == key) {
                    iter.remove()
                }
            }
        }
    }

    private fun clearAllAutoApprovalAttempted() {
        synchronized(autoApprovalAttempted) {
            autoApprovalAttempted.clear()
        }
    }

    private fun releaseOwnedAutoAttemptIfNotSubmitted(
        key: EdgePartitionKey,
        jobId: String,
        attemptKey: Pair<EdgePartitionKey, String>,
        attemptToken: Long,
    ): Boolean {
        val st = runCatching { store.load(key) }.getOrNull() ?: return false
        if (jobId in st.pendingLeaseRequests ||
            jobId in st.activeLeases ||
            jobId in st.completedJobIds ||
            jobId in st.canceledJobIds
        ) {
            return false
        }
        return synchronized(autoApprovalAttempted) {
            if (autoApprovalAttempted[attemptKey] == attemptToken) {
                autoApprovalAttempted.remove(attemptKey)
                true
            } else {
                false
            }
        }
    }

    private fun cancelAutoApproveJobsLocked(
        onlyPartition: EdgePartitionKey? = null,
        includeInFlight: Boolean = false,
        releaseUncommittedAttempts: Boolean = true,
    ): List<Job> {
        val cancelled = ArrayList<Job>()
        val iter = autoApproveJobs.entries.iterator()
        while (iter.hasNext()) {
            val entry = iter.next()
            if (onlyPartition != null && entry.key.first != onlyPartition) continue
            if (!includeInFlight && entry.key in inFlightLeaseRequests) continue
            val tracked = entry.value
            cancelled.add(tracked.job)
            iter.remove()
            if (releaseUncommittedAttempts && !tracked.permanentFailureCommitted.get() && entry.key !in inFlightLeaseRequests) {
                releaseOwnedAutoAttemptIfNotSubmitted(
                    key = entry.key.first,
                    jobId = entry.key.second,
                    attemptKey = tracked.attemptKey,
                    attemptToken = tracked.attemptToken,
                )
            }
        }
        return cancelled
    }

    /**
     * Synchronous forget-node barrier (`#7191`/`#7239`): increments this node's purge generation so any late
     * in-flight async callback (sync, outbox flush, result submit) refuses to write files back to disk, and
     * immediately invalidates the active session if it belongs to [nodeFingerprint].
     */
    fun purgeNodeNow(nodeFingerprint: String): Long {
        val norm = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        if (norm.isEmpty()) return 0L
        val nextGen = nodePurgeCounters.computeIfAbsent(norm) { AtomicLong(0L) }.incrementAndGet()
        clearAutoApprovalAttemptedForNode(norm)
        val cur = activePartition
        if (cur == null || EdgeNodeAllowList.normalizeFingerprint(cur.nodeFingerprint) == norm) {
            invalidateSessionNow()
        }
        return nextGen
    }

    /**
     * Full mutex-serialized forget-node cleanup (`#7191`/`#7239`): cancels any running jobs for [nodeFingerprint],
     * clears matching active session state, and deletes all on-disk partitions for [nodeFingerprint] under `mutex`.
     */
    suspend fun purgeNode(nodeFingerprint: String, expectedPurgeGen: Long? = null) {
        val norm = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        if (norm.isEmpty()) return
        val targetGen = expectedPurgeGen ?: purgeNodeNow(norm)
        val toCancel = ArrayList<Job>()
        try {
            mutex.withLock {
                clearAutoApprovalAttemptedForNode(norm)
                pendingGapMinCursorByPartition.entries.removeAll { EdgeNodeAllowList.normalizeFingerprint(it.key.nodeFingerprint) == norm }
                val iter = runningJobs.entries.iterator()
                while (iter.hasNext()) {
                    val entry = iter.next()
                    if (EdgeNodeAllowList.normalizeFingerprint(entry.key.first.nodeFingerprint) == norm) {
                        toCancel.add(entry.value)
                        autoApprovedRunningKeys.remove(entry.key)
                        iter.remove()
                    }
                }
                val autoIter = autoApproveJobs.entries.iterator()
                while (autoIter.hasNext()) {
                    val entry = autoIter.next()
                    if (EdgeNodeAllowList.normalizeFingerprint(entry.key.first.nodeFingerprint) == norm) {
                        toCancel.add(entry.value.job)
                        autoIter.remove()
                    }
                }
                val cur = activePartition
                if (cur != null && EdgeNodeAllowList.normalizeFingerprint(cur.nodeFingerprint) == norm) {
                    sessionGeneration.incrementAndGet()
                    syncGeneration.incrementAndGet()
                    activeApi = null
                    activePartition = null
                    activeProviderId = null
                    activeConnectionEpoch = null
                    backhaulReady = "offline"
                    lastHeartbeatAt = null
                    reconciling = false
                    gapBuffer.clear()
                }
                if (lastRegisteredKey?.let { EdgeNodeAllowList.normalizeFingerprint(it.nodeFingerprint) == norm } == true) {
                    lastRegisteredKey = null
                    lastRegisteredAvailability = null
                }
                if (nodePurgeCount(norm) == targetGen) {
                    store.clearNode(norm)
                }
            }
        } finally {
            for (j in toCancel) j.cancel()
        }
        publish()
    }

    /** Synchronous invalidation hook for stopStream / Mac switch before suspend cleanup runs (#6733). */
    fun invalidateSessionNow(errorCode: String? = null) {
        sessionGeneration.incrementAndGet()
        syncGeneration.incrementAndGet()
        gateGeneration.incrementAndGet()
        clearAllAutoApprovalAttempted()
        activeApi = null
        activePartition = null
        activeProviderId = null
        activeConnectionEpoch = null
        backhaulReady = "offline"
        lastHeartbeatAt = null
        if (errorCode != null) {
            lastErrorCode = errorCode
        }
        onTunnelSessionInvalidated?.invoke(errorCode ?: "session_invalidated")
    }

    /** Full session invalidation: rotates generations, clears active session/cards, cancels running/queued jobs (#6733). */
    suspend fun invalidateSession(errorCode: String? = null, revoked: Boolean = false) {
        val toCancel = ArrayList<Job>()
        mutex.withLock {
            sessionGeneration.incrementAndGet()
            syncGeneration.incrementAndGet()
            clearAllAutoApprovalAttempted()
            activeApi = null
            activePartition = null
            activeProviderId = null
            activeConnectionEpoch = null
            lastRegisteredAvailability = null
            lastRegisteredKey = null
            backhaulReady = "offline"
            lastHeartbeatAt = null
            sessionRevoked = revoked
            if (errorCode != null) {
                lastErrorCode = errorCode
            }
            reconciling = false
            gapBuffer.clear()
            toCancel.addAll(runningJobs.values)
            runningJobs.clear()
            autoApprovedRunningKeys.clear()
            autoApproveJobs.values.forEach { toCancel.add(it.job) }
            autoApproveJobs.clear()
        }
        for (j in toCancel) j.cancel()
        publish()
    }

    /**
     * Partition- and generation-guarded session invalidation on authoritative `401`/`403` (`edge_disabled` /
     * `edge_unauthorized`) from `/progress`, `/heartbeat`, or `/pending` (#6974).
     * A late 401/403 from an OLD partition or superseded session NEVER disturbs the active new partition.
     */
    private suspend fun invalidateIfSameSession(
        api: AgentSwitchAPI,
        key: EdgePartitionKey?,
        expectedSessionGen: Long? = null,
        expectedConnEpoch: String? = null,
        errorCode: String,
        excludeJobId: String? = null,
    ): Boolean {
        val toCancel = ArrayList<Job>()
        val invalidated = mutex.withLock {
            val genOk = expectedSessionGen == null || sessionGeneration.get() == expectedSessionGen
            val apiOk = activeApi === api
            val keyOk = key == null || activePartition == null || activePartition == key
            val connOk = expectedConnEpoch == null || activeConnectionEpoch == expectedConnEpoch
            if (!genOk || !apiOk || !keyOk || !connOk) {
                false
            } else {
                sessionGeneration.incrementAndGet()
                syncGeneration.incrementAndGet()
                activeApi = null
                activePartition = null
                activeProviderId = null
                activeConnectionEpoch = null
                lastRegisteredAvailability = null
                lastRegisteredKey = null
                backhaulReady = "offline"
                lastHeartbeatAt = null
                sessionRevoked = true
                lastErrorCode = errorCode
                reconciling = false
                gapBuffer.clear()
                clearAllAutoApprovalAttempted()
                val iter = runningJobs.entries.iterator()
                while (iter.hasNext()) {
                    val entry = iter.next()
                    if (excludeJobId != null && entry.key.first == key && entry.key.second == excludeJobId) {
                        continue
                    }
                    toCancel.add(entry.value)
                    iter.remove()
                }
                val autoIter = autoApproveJobs.entries.iterator()
                while (autoIter.hasNext()) {
                    val entry = autoIter.next()
                    if (excludeJobId != null && entry.key.first == key && entry.key.second == excludeJobId) {
                        continue
                    }
                    toCancel.add(entry.value.job)
                    autoIter.remove()
                }
                true
            }
        }
        if (invalidated) {
            for (j in toCancel) j.cancel()
            publish()
        }
        return invalidated
    }

    /**
     * When an active-session `/pending` (or `/register`) response returns a different non-blank `pairingEpoch`,
     * immediately freeze/invalidate the old partition (rotate `sessionGeneration`, cancel old running jobs, clear
     * active partition) so unsent old-epoch tasks NEVER execute — while late old-request responses never harm a new
     * partition (#6975/#6995).
     */
    private suspend fun freezeOnPairingEpochChange(
        api: AgentSwitchAPI,
        expectedKey: EdgePartitionKey?,
        expectedSessionGen: Long,
        observedPairingEpoch: String?,
        onlyIfSyncGen: Long? = null,
        bumpSyncGen: Boolean = true,
    ): Boolean {
        val observed = observedPairingEpoch?.takeIf { it.isNotBlank() } ?: return false
        val toCancel = ArrayList<Job>()
        val froze = mutex.withLock {
            val syncOk = onlyIfSyncGen == null || syncGeneration.get() == onlyIfSyncGen
            val cur = activePartition
            val keyMatch = expectedKey == null || cur == expectedKey
            if (!syncOk ||
                sessionGeneration.get() != expectedSessionGen ||
                activeApi !== api ||
                cur == null ||
                !keyMatch ||
                cur.pairingEpoch == observed
            ) {
                false
            } else {
                sessionGeneration.incrementAndGet()
                if (bumpSyncGen) {
                    syncGeneration.incrementAndGet()
                    activeApi = null
                }
                activePartition = null
                activeProviderId = null
                activeConnectionEpoch = null
                lastRegisteredAvailability = null
                lastRegisteredKey = null
                backhaulReady = "offline"
                lastHeartbeatAt = null
                lastErrorCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire
                reconciling = false
                gapBuffer.clear()
                pendingGapMinCursorByPartition.remove(cur)
                clearAutoApprovalAttemptedForPartition(cur)
                val iter = runningJobs.entries.iterator()
                while (iter.hasNext()) {
                    val entry = iter.next()
                    if (entry.key.first == cur) {
                        toCancel.add(entry.value)
                        iter.remove()
                    }
                }
                val autoIter = autoApproveJobs.entries.iterator()
                while (autoIter.hasNext()) {
                    val entry = autoIter.next()
                    if (entry.key.first == cur) {
                        toCancel.add(entry.value.job)
                        autoIter.remove()
                    }
                }
                true
            }
        }
        if (froze) {
            for (j in toCancel) j.cancel()
            onTunnelSessionInvalidated?.invoke("pairing_epoch_changed")
            if (expectedKey != null) {
                onPairingEpochObserved(expectedKey.nodeFingerprint, expectedKey.deviceId, observed)
            }
            publish()
        }
        return froze
    }

    private fun extractEdgeErrorCode(error: APIError.Http): EdgeErrorCode? {
        val raw = error.code?.takeIf { it.isNotBlank() } ?: error.message?.takeIf { it.isNotBlank() } ?: return null
        val norm = raw.trim().lowercase()
        return EdgeErrorCode.entries.firstOrNull { it.wire == norm }
    }

    /**
     * Unified Edge control-plane wrapper (#6984): every control request routes through here so any authoritative
     * `401` (`APIError.Unauthorized`) or `403` (`edge_disabled` / `edge_forbidden`) immediately invalidates the
     * matching active partition & sessionGeneration (stopping sibling unsent jobs before field I/O), while late errors
     * from an old partition or superseded session NEVER disturb the active new partition.
     */
    private suspend fun <T> callEdgeControl(
        api: AgentSwitchAPI,
        key: EdgePartitionKey?,
        expectedSessionGen: Long? = null,
        expectedConnEpoch: String? = null,
        excludeJobId: String? = null,
        onlyIfSyncGen: Long? = null,
        block: suspend () -> T,
    ): T {
        return try {
            block()
        } catch (e: CancellationException) {
            throw e
        } catch (e: APIError.Unauthorized) {
            if (onlyIfSyncGen == null || syncGeneration.get() == onlyIfSyncGen) {
                invalidateIfSameSession(
                    api = api,
                    key = key,
                    expectedSessionGen = expectedSessionGen,
                    expectedConnEpoch = expectedConnEpoch,
                    errorCode = EdgeErrorCode.EDGE_UNAUTHORIZED.wire,
                    excludeJobId = excludeJobId,
                )
            }
            throw e
        } catch (e: APIError.Http) {
            if (e.status == 403 && (onlyIfSyncGen == null || syncGeneration.get() == onlyIfSyncGen)) {
                invalidateIfSameSession(
                    api = api,
                    key = key,
                    expectedSessionGen = expectedSessionGen,
                    expectedConnEpoch = expectedConnEpoch,
                    errorCode = extractEdgeErrorCode(e)?.wire ?: EdgeErrorCode.EDGE_DISABLED.wire,
                    excludeJobId = excludeJobId,
                )
            }
            throw e
        }
    }

    fun currentSnapshot(): EdgeUiSnapshot {
        val part = activePartition?.let(store::load)
        val (pathAvail, localAvail) = availabilityProvider()
        val caps = EdgeCapabilities.phase1Manifests(
            pathAvailability = pathAvail,
            localNetworkAvailability = localAvail,
            hasLocalDeviceSecrets = credentialProvider?.hasEnrolledCredentials() == true,
        )
        val netEpoch = networkProvider()?.networkEpoch
        val heartbeatFresh = lastHeartbeatAt != null && (nowMs() - lastHeartbeatAt!!) <= EdgeConstants.DEFAULT_HEARTBEAT_STALE_MS
        val effectiveBackhaul = when {
            backhaulReady == "ready" && heartbeatFresh -> "ready"
            backhaulReady == "ready" -> "unknown"
            else -> backhaulReady
        }
        val partitionHealthy = part?.corrupted != true
        val now = nowMs()
        val pending = if (partitionHealthy && part != null && activePartition != null) {
            val activeKey = activePartition!!
            part.pendingJobs.values
                .filter { job ->
                    job.jobId !in part.canceledJobIds &&
                        job.jobId !in part.completedJobIds &&
                        job.jobId !in part.pendingLeaseRequests &&
                        job.jobId !in part.activeLeases &&
                        (
                            (job.state == EdgeExecutionState.PENDING_APPROVAL &&
                                !(autoApproveNonCredentialed && isAutoApproveEligibleCredential(job))) ||
                                (job.state == EdgeExecutionState.QUEUED && queuedRequiresForegroundConfirmation(part, activeKey, job, netEpoch, now))
                            )
                }
                .sortedBy { it.createdAt }
        } else {
            emptyList()
        }
        return EdgeUiSnapshot(
            enabled = gate.enabled,
            backhaulReady = effectiveBackhaul,
            canAcceptNewJob = gate.canAcceptNewJob && partitionHealthy && !sessionRevoked,
            pairingEpoch = activePartition?.pairingEpoch,
            connectionEpoch = activeConnectionEpoch,
            networkEpoch = netEpoch,
            lastHeartbeatAt = lastHeartbeatAt,
            capabilities = caps,
            pendingJobs = pending,
            activeJobIds = activePartition?.let { key ->
                runningJobs.keys.filter { it.first == key }.map { it.second }
            } ?: emptyList(),
            lastErrorCode = if (!partitionHealthy) EdgeErrorCode.EDGE_INTERNAL_ERROR.wire else lastErrorCode,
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
        var queuedToResume: List<EdgePendingJob> = emptyList()
        val autoToCancel = ArrayList<Job>()
        val resumeScope: CoroutineScope?
        try {
            mutex.withLock {
                prevCanAccept = gate.canAcceptNewJob
                gate = next
                api = activeApi
                part = activePartition
                connEpoch = activeConnectionEpoch
                resumeScope = sessionScope
                if (!next.canAcceptNewJob) {
                    gateGeneration.incrementAndGet()
                    autoToCancel.addAll(cancelAutoApproveJobsLocked(includeInFlight = true, releaseUncommittedAttempts = true))
                    val autoRunIter = autoApprovedRunningKeys.iterator()
                    while (autoRunIter.hasNext()) {
                        val rk = autoRunIter.next()
                        runningJobs.remove(rk)?.let { autoToCancel.add(it) }
                        autoRunIter.remove()
                    }
                }
                if (!next.isDeviceUnlocked || !next.isAppUnlocked) {
                    // Mark active leases reconciling rather than falsely marking interrupted (§1.3).
                    part?.let { key ->
                        store.update(key) { st ->
                            if (st.activeLeases.isEmpty()) st
                            else st.copy(activeLeases = st.activeLeases.mapValues { (_, v) -> v.copy(reconciling = true) })
                        }
                    }
                } else if (!prevCanAccept && next.canAcceptNewJob && part != null && !reconciling && !sessionRevoked) {
                    val st = store.load(part)
                    if (!st.corrupted) {
                        queuedToResume = st.pendingJobs.values.filter { j ->
                            j.state == EdgeExecutionState.QUEUED &&
                                j.cancelRequestedAt == null &&
                                j.jobId !in st.completedJobIds &&
                                j.jobId !in st.activeLeases &&
                                j.jobId !in st.canceledJobIds &&
                                (j.deadlineAt <= 0L || nowMs() < j.deadlineAt)
                        }
                    }
                }
            }
        } finally {
            for (j in autoToCancel) j.cancel()
        }
        publish()
        if (prevCanAccept != next.canAcceptNewJob && api != null && part != null && connEpoch != null) {
            sendHeartbeatSafe(api, part, connEpoch)
        }
        // Resume pre-approved queued jobs and auto-approve eligible non-credentialed jobs once unlocked in foreground (#6701/#7393).
        if (api != null && part != null && resumeScope != null && gate.canAcceptNewJob && !reconciling && !sessionRevoked) {
            for (job in queuedToResume) {
                claimAndExecuteQueued(api, part, job, resumeScope)
            }
            if (!prevCanAccept) {
                autoApproveEligiblePendingJobs(api, part, resumeScope)
            }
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
        sessionScope = scope
        // Pin monotonic sync + reconcile generations and immediately freeze uncommitted auto-approvals so an older
        // queued auto-approval NEVER posts `/approval` during `/register` or `/pending` reconciliation (#6733/#7458).
        val mySyncGen = syncGeneration.incrementAndGet()
        val myReconcileGen = reconcileGeneration.incrementAndGet()
        val myNodePurgeGen = nodePurgeCount(nodeFingerprint)
        val (pathAvail, localAvail) = availabilityProvider()
        val caps = EdgeCapabilities.phase1Manifests(
            pathAvailability = pathAvail,
            localNetworkAvailability = localAvail,
            hasLocalDeviceSecrets = credentialProvider?.hasEnrolledCredentials() == true,
        )
        val netEpoch = networkProvider()?.networkEpoch
        // Never send another Mac's running jobIds during registration before pairingEpoch is confirmed (#6701).
        val preSyncAutoToCancel = ArrayList<Job>()
        val (registerActiveJobs, preKnownCorrupted) = try {
            mutex.withLock {
                if (syncGeneration.get() == mySyncGen) {
                    preSyncAutoToCancel.addAll(cancelAutoApproveJobsLocked(includeInFlight = false, releaseUncommittedAttempts = true))
                }
                val cur = activePartition
                if (cur != null && cur.nodeFingerprint == nodeFingerprint && cur.deviceId == deviceId) {
                    currentActiveJobSummaries(cur) to store.load(cur).corrupted
                } else {
                    emptyList<EdgeActiveJobSummary>() to false
                }
            }
        } finally {
            for (j in preSyncAutoToCancel) j.cancel()
        }

        val preSessionGen = sessionGeneration.get()
        val registerReply = callEdgeControl(
            api = api,
            key = activePartition,
            expectedSessionGen = preSessionGen,
            onlyIfSyncGen = mySyncGen,
        ) {
            api.registerEdgeProvider(
                EdgeRegisterRequest(
                    platform = "android",
                    capabilities = caps,
                    canAcceptNewJob = gate.canAcceptNewJob && !preKnownCorrupted,
                    activeJobs = registerActiveJobs,
                    networkEpoch = netEpoch,
                    deviceInfo = deviceInfoProvider(),
                ),
            )
        }
        // Verify per-node pairingEpoch binding BEFORE accepting `/pending` or committing partition (#7191).
        val regEpochPre = registerReply.pairingEpoch?.takeIf { it.isNotBlank() }
        if (regEpochPre != null) {
            if (syncGeneration.get() != mySyncGen) throw CancellationException("edge sync superseded")
            if (!onPairingEpochObserved(nodeFingerprint, deviceId, regEpochPre)) {
                invalidateSessionNow()
                withContext(NonCancellable) {
                    invalidateSession(errorCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire, revoked = true)
                }
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "pairing epoch rotated; node Edge Tools reset to off")
            }
        }
        // If server already reports a rotated pairingEpoch (P1 -> P2), freeze P1 BEFORE `/pending` so a subsequent
        // `/pending` 503 NEVER lets stale P1 work proceed, while keeping `mySyncGen` valid for P2 commit (#6975).
        if (regEpochPre != null) {
            val staleP1Jobs = ArrayList<Job>()
            val frozeP1 = mutex.withLock {
                val cur = activePartition
                if (syncGeneration.get() == mySyncGen &&
                    sessionGeneration.get() == preSessionGen &&
                    cur != null &&
                    cur.nodeFingerprint == nodeFingerprint &&
                    cur.deviceId == deviceId &&
                    cur.pairingEpoch != regEpochPre
                ) {
                    sessionGeneration.incrementAndGet()
                    activePartition = null
                    activeProviderId = null
                    activeConnectionEpoch = null
                    backhaulReady = "offline"
                    lastHeartbeatAt = null
                    lastErrorCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire
                    val iter = runningJobs.entries.iterator()
                    while (iter.hasNext()) {
                        val entry = iter.next()
                        if (entry.key.first == cur) {
                            staleP1Jobs.add(entry.value)
                            iter.remove()
                        }
                    }
                    val autoIter = autoApproveJobs.entries.iterator()
                    while (autoIter.hasNext()) {
                        val entry = autoIter.next()
                        if (entry.key.first == cur) {
                            staleP1Jobs.add(entry.value.job)
                            autoIter.remove()
                        }
                    }
                    clearAutoApprovalAttemptedForPartition(cur)
                    pendingGapMinCursorByPartition.remove(cur)
                    true
                } else {
                    false
                }
            }
            if (frozeP1) {
                for (j in staleP1Jobs) j.cancel()
                publish()
            }
        }
        // Snapshot ONLY already-finished (non-inFlight) intents BEFORE `/pending` so any in-flight or brand-new intent
        // that finishes during `/pending` is NEVER pruned by an older snapshot (#6852/#6853).
        val (prePendingPartition, prePendingFinishedIntents) = mutex.withLock {
            val cur = activePartition
            if (cur != null && cur.nodeFingerprint == nodeFingerprint && cur.deviceId == deviceId) {
                cur to store.load(cur).pendingLeaseRequests.filterKeys { (cur to it) !in inFlightLeaseRequests }
            } else {
                null to emptyMap()
            }
        }
        val pendingSessionGen = sessionGeneration.get()
        val pendingSnap = callEdgeControl(
            api = api,
            key = activePartition,
            expectedSessionGen = pendingSessionGen,
            onlyIfSyncGen = mySyncGen,
        ) {
            api.edgePendingJobs()
        }
        val regEpoch = registerReply.pairingEpoch?.takeIf { it.isNotBlank() }
        val snapEpoch = pendingSnap.pairingEpoch.takeIf { it.isNotBlank() }
        if (snapEpoch != null) {
            freezeOnPairingEpochChange(
                api = api,
                expectedKey = activePartition,
                expectedSessionGen = pendingSessionGen,
                observedPairingEpoch = snapEpoch,
                onlyIfSyncGen = mySyncGen,
                bumpSyncGen = regEpoch != null && regEpoch != snapEpoch,
            )
        }
        if (regEpoch != null && snapEpoch != null && regEpoch != snapEpoch) {
            if (syncGeneration.get() == mySyncGen && !onPairingEpochObserved(nodeFingerprint, deviceId, snapEpoch)) {
                invalidateSessionNow()
                withContext(NonCancellable) {
                    invalidateSession(errorCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire, revoked = true)
                }
            }
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "pending snapshot pairingEpoch does not match register pairingEpoch")
        }
        val pairingEpoch = snapEpoch ?: regEpoch
            ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "missing pairingEpoch")
        if (regEpoch == null) {
            if (syncGeneration.get() != mySyncGen) throw CancellationException("edge sync superseded")
            if (!onPairingEpochObserved(nodeFingerprint, deviceId, pairingEpoch)) {
                invalidateSessionNow()
                withContext(NonCancellable) {
                    invalidateSession(errorCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire, revoked = true)
                }
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "pairing epoch rotated; node Edge Tools reset to off")
            }
        }
        val expectedProviderId = registerReply.providerId ?: "device:$deviceId"
        val key = EdgePartitionKey(nodeFingerprint = nodeFingerprint, deviceId = deviceId, pairingEpoch = pairingEpoch)

        val newlyNoticed = ArrayList<String>()
        val queuedToClaim = ArrayList<EdgePendingJob>()
        val crashedLeasesToReportUnknown = ArrayList<EdgeActiveLeaseRecord>()
        val lostLeaseRequestsToReportInterrupted = ArrayList<EdgePendingLeaseRequest>()
        val oldJobsToCancel = ArrayList<Job>()
        var syncSnapshotAuthoritative = false
        val committedState: EdgePartitionState? = mutex.withLock {
            // Abort commit if a newer syncAndReconcile, invalidation, or forgetNode superseded this request (#6733/#7239).
            if (syncGeneration.get() != mySyncGen || nodePurgeCount(nodeFingerprint) != myNodePurgeGen) {
                return@withLock null
            }
            val switchingSession = (activePartition != null && activePartition != key) || (activeApi != null && activeApi !== api)
            if (switchingSession) {
                // Switching Mac/partition rotates sessionGeneration and cancels prior partition work (#6701/#6733).
                sessionGeneration.incrementAndGet()
                val oldKey = activePartition
                if (oldKey != null) {
                    clearAutoApprovalAttemptedForPartition(oldKey)
                    pendingGapMinCursorByPartition.remove(oldKey)
                    val iter = runningJobs.entries.iterator()
                    while (iter.hasNext()) {
                        val entry = iter.next()
                        if (entry.key.first == oldKey) {
                            oldJobsToCancel.add(entry.value)
                            iter.remove()
                        }
                    }
                    val autoIter = autoApproveJobs.entries.iterator()
                    while (autoIter.hasNext()) {
                        val entry = autoIter.next()
                        if (entry.key.first == oldKey) {
                            oldJobsToCancel.add(entry.value.job)
                            autoIter.remove()
                        }
                    }
                }
                activeConnectionEpoch = null
                backhaulReady = "offline"
                lastHeartbeatAt = null
            }
            sessionRevoked = false
            activeApi = api
            activePartition = key
            activeProviderId = registerReply.providerId ?: "device:$deviceId"
            lastRegisteredAvailability = pathAvail to localAvail
            lastRegisteredKey = key
            val loaded = store.load(key)
            if (loaded.corrupted) {
                lastErrorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire
                loaded
            } else {
                lastErrorCode = null
                store.update(key) { prev ->
                    val nextPending = LinkedHashMap<String, EdgePendingJob>()
                    val nextCanceled = LinkedHashSet(prev.canceledJobIds)
                    val requiredCursor = maxOf(
                        prev.cursor,
                        prev.pendingGapMinCursor ?: 0L,
                        pendingGapMinCursorByPartition[key] ?: 0L,
                    )
                    val snapshotFresh = pendingSnap.cursor >= requiredCursor
                    syncSnapshotAuthoritative = snapshotFresh
                    for (job in pendingSnap.jobs) {
                        // Reject snapshot rows belonging to another pairingEpoch or provider (#6788).
                        if (job.pairingEpoch.isNotBlank() && job.pairingEpoch != key.pairingEpoch) continue
                        if (job.providerId.isNotBlank() && job.providerId != expectedProviderId && job.providerId != "device:${key.deviceId}") continue
                        // Check orphan local leases & lost `/approval`/`/claim` reply intents FIRST even when cancelRequestedAt != null (#6733/#6802/#6803):
                        if (job.state == EdgeExecutionState.RECONCILING || job.state == EdgeExecutionState.ACCEPTED || job.state == EdgeExecutionState.RUNNING) {
                            if (job.cancelRequestedAt != null) {
                                nextCanceled.add(job.jobId)
                            }
                            val orphan = prev.activeLeases[job.jobId]
                            if (orphan != null && (key to job.jobId) !in runningJobs && job.jobId !in prev.pendingResults && orphan.dispatchEpoch == job.dispatchEpoch) {
                                crashedLeasesToReportUnknown.add(orphan)
                            } else if (orphan == null && job.execLeaseIssued) {
                                val lostReq = prev.pendingLeaseRequests[job.jobId]
                                if (lostReq != null &&
                                    (key to job.jobId) !in inFlightLeaseRequests &&
                                    (key to job.jobId) !in runningJobs &&
                                    job.jobId !in prev.pendingResults &&
                                    lostReq.pairingEpoch == key.pairingEpoch &&
                                    lostReq.expectedDispatchEpoch == job.dispatchEpoch &&
                                    (lostReq.providerId.isBlank() || job.providerId.isBlank() || lostReq.providerId == job.providerId)
                                ) {
                                    lostLeaseRequestsToReportInterrupted.add(lostReq)
                                }
                            }
                            continue
                        }
                        if (job.cancelRequestedAt != null) {
                            nextCanceled.add(job.jobId)
                            continue
                        }
                        if (!snapshotFresh) continue
                        nextPending[job.jobId] = job
                        // Retry notice-ack whenever server still reports deliveryState == "pending" (#6738).
                        if (job.state == EdgeExecutionState.PENDING_APPROVAL && (job.deliveryState == "pending" || job.jobId !in prev.pendingJobs)) {
                            newlyNoticed.add(job.jobId)
                        }
                        if (job.state == EdgeExecutionState.QUEUED && job.jobId !in prev.completedJobIds && job.jobId !in prev.activeLeases) {
                            queuedToClaim.add(job)
                        }
                    }
                    val now = nowMs()
                    val newlyPendingResults = LinkedHashMap(prev.pendingResults)
                    val nextActiveLeases = LinkedHashMap(prev.activeLeases)
                    val nextCompleted = LinkedHashSet(prev.completedJobIds)
                    val matchedLostIds = HashSet<String>()
                    // Atomically hand off matched orphans (`activeLeases` -> `pendingResults`) and lost requests (`pendingLeaseRequests` -> `pendingResults`)
                    // in the SAME `store.update` so a crash/IO failure NEVER drops recovery evidence (#6820).
                    for (orphan in crashedLeasesToReportUnknown) {
                        val req = EdgeResultRequest(
                            dispatchEpoch = orphan.dispatchEpoch,
                            state = "unknown",
                            errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                        )
                        newlyPendingResults[orphan.jobId] = EdgePendingResult(orphan.jobId, req, now)
                        nextActiveLeases.remove(orphan.jobId)
                        nextCompleted.add(orphan.jobId)
                    }
                    for (lostReq in lostLeaseRequestsToReportInterrupted) {
                        val req = EdgeResultRequest(
                            dispatchEpoch = lostReq.expectedDispatchEpoch,
                            state = "interrupted",
                            errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                        )
                        newlyPendingResults[lostReq.jobId] = EdgePendingResult(lostReq.jobId, req, now)
                        matchedLostIds.add(lostReq.jobId)
                        nextCompleted.add(lostReq.jobId)
                    }
                    if (!snapshotFresh) {
                        // Older /pending snapshot MUST NOT discard newer SSE events, activeLeases, or pendingLeaseRequests (#6733/#6820/#6830),
                        // and MUST backfill any unreached in-memory Gap watermark to disk after a transient pre-Gap write failure (#7517).
                        prev.copy(
                            pendingGapMinCursor = maxOf(
                                prev.pendingGapMinCursor ?: 0L,
                                pendingGapMinCursorByPartition[key] ?: 0L,
                            ).takeIf { it > 0L },
                            canceledJobIds = nextCanceled,
                        )
                    } else {
                        // Reconcile 404/409 outbox items absent (or superseded by newer dispatchEpoch) in authoritative `/pending` (#6742/#6771).
                        val serverActive = pendingSnap.jobs.mapTo(HashSet()) { it.jobId to it.dispatchEpoch }
                        val reconciledResults = newlyPendingResults.filterValues { item ->
                            !item.reconcileNeeded || (item.jobId to item.request.dispatchEpoch) in serverActive
                        }
                        val droppedIds = newlyPendingResults.keys - reconciledResults.keys
                        // Prune ONLY intents that were ALREADY finished BEFORE `/pending` and unchanged (#6802/#6820/#6852/#6853).
                        val prunedGrantsFromExpiredClaims = HashSet<String>()
                        val mergedBlocked = LinkedHashSet(prev.blockedClaimKeys)
                        synchronized(memoryBlockedClaimKeys) {
                            for ((k, bk) in memoryBlockedClaimKeys) {
                                if (k == key) mergedBlocked.add(bk)
                            }
                        }
                        val keptLeaseRequests = prev.pendingLeaseRequests.filter { (id, req) ->
                            val keep = if (id in matchedLostIds) false
                            else if ((key to id) in inFlightLeaseRequests) true
                            else prePendingPartition == key && prePendingFinishedIntents[id] != req
                            if (!keep && id !in matchedLostIds) {
                                // Authoritative fresh `/pending` confirmed no lease was issued on this epoch (#6952).
                                req.pendingExpiredGrantId?.takeIf { it.isNotBlank() }?.let { prunedGrantsFromExpiredClaims.add(it) }
                                req.pendingExpiredBlockKey?.takeIf { it.isNotBlank() }?.let { mergedBlocked.add(it) }
                            }
                            keep
                        }
                        prev.copy(
                            cursor = pendingSnap.cursor,
                            pendingGapMinCursor = null,
                            pendingJobs = nextPending,
                            canceledJobIds = nextCanceled,
                            activeLeases = nextActiveLeases,
                            completedJobIds = nextCompleted,
                            blockedClaimKeys = mergedBlocked,
                            pendingLeaseRequests = keptLeaseRequests,
                            pendingResults = reconciledResults,
                            savedApprovals = prev.savedApprovals - droppedIds,
                            localGrants = prev.localGrants.filter { (gid, g) -> now < g.expiresAt && gid !in prunedGrantsFromExpiredClaims },
                        )
                    }
                }.also {
                    if (syncSnapshotAuthoritative) {
                        val curReq = pendingGapMinCursorByPartition[key] ?: 0L
                        if (pendingSnap.cursor >= curReq) {
                            pendingGapMinCursorByPartition.remove(key)
                        }
                    }
                    if (reconcileGeneration.get() == myReconcileGen) {
                        reconciling = false
                        gapBuffer.clear()
                        // Only thaw auto-approval when `/pending` is at least as fresh as local cursor & any unreached Gap watermark (#7500/#7506).
                        if (syncSnapshotAuthoritative) {
                            committedReconcileGeneration.set(myReconcileGen)
                        }
                    }
                }
            }
        }
        for (j in oldJobsToCancel) j.cancel()
        if (committedState == null) {
            return key to 0L
        }
        publish()
        if (committedState.corrupted || syncGeneration.get() != mySyncGen) {
            return key to committedState.cursor
        }

        // Notice-ack ONLY AFTER pending jobs have been atomically persisted (§1.1 #3, #6738).
        val postSyncSessionGen = sessionGeneration.get()
        for (jobId in newlyNoticed) {
            if (syncGeneration.get() != mySyncGen) return key to committedState.cursor
            runCatching {
                callEdgeControl(api, key, expectedSessionGen = postSyncSessionGen, onlyIfSyncGen = mySyncGen) {
                    api.edgeNoticeAck(jobId)
                }
            }
        }
        // Flush any terminal results (including atomically queued `unknown` orphans & `interrupted` lost-reply intents) until `deliveryAcked`!
        if (syncGeneration.get() == mySyncGen) {
            flushPendingResults(api, key)
        }
        // Claim pre-approved queued jobs and auto-approve eligible non-credentialed jobs when unlocked & in foreground (#6701/#7393/#7500).
        if (syncGeneration.get() == mySyncGen && gate.canAcceptNewJob && isReconciliationSettled() && !sessionRevoked) {
            for (job in queuedToClaim) {
                if (syncGeneration.get() != mySyncGen) break
                claimAndExecuteQueued(api, key, job, scope)
            }
            if (syncGeneration.get() == mySyncGen) {
                autoApproveEligiblePendingJobs(api, key, scope)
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
        // If `/pending` returned a stale/behind snapshot that did not satisfy the local cursor or persisted Gap
        // watermark (on a healthy partition), exit immediately so the outer backoff loop reconnects and re-syncs
        // instead of sticking to a heartbeat-only SSE stream while auto-approval stays frozen (#7519).
        val loaded = store.load(key)
        if (!loaded.corrupted &&
            (!isReconciliationSettled() || (loaded.pendingGapMinCursor != null && loaded.cursor < loaded.pendingGapMinCursor))
        ) {
            return
        }
        val streamSessionGen = sessionGeneration.get()
        try {
            callEdgeControl(api, key, expectedSessionGen = streamSessionGen) {
                api.edgeStream(afterSeq = cursor) { event ->
                    handleStreamEvent(api, key, event, scope)
                }
            }
        } finally {
            mutex.withLock {
                if (activeApi === api && activePartition == key) {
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
        // Require a live matching session (NEVER accept events after stopStream / invalidateSession / Revoked; #6700/#6788).
        sessionScope = scope
        val streamStillActive = mutex.withLock {
            !sessionRevoked && activeApi === api && activePartition == key
        }
        if (!streamStillActive) return false

        // Enforce SSE envelope ownership (`deviceId` / `pairingEpoch`) BEFORE advancing cursor or mutating state (#6733).
        val envDevice = event.deviceId
        val envEpoch = event.pairingEpoch
        if (envDevice != null && envDevice != key.deviceId) {
            return if (event is EdgeStreamEvent.Heartbeat) false else true
        }
        if (envEpoch != null && envEpoch != key.pairingEpoch) {
            return if (event is EdgeStreamEvent.Heartbeat || event is EdgeStreamEvent.Gap) false else true
        }

        when (event) {
            is EdgeStreamEvent.Heartbeat -> {
                val c = event.challenge
                if (c.deviceId != key.deviceId || c.pairingEpoch != key.pairingEpoch) {
                    return false
                }
                // Bind connectionEpoch only; NEVER publish `backhaulReady = "ready"` before POST /edge/heartbeat succeeds (#6699).
                mutex.withLock {
                    if (activeApi === api && (activePartition == null || activePartition == key)) {
                        activeConnectionEpoch = c.connectionEpoch
                    }
                }
                sendHeartbeatSafe(api, key, c.connectionEpoch)
                val stillAlive = !sessionRevoked && activeApi === api && activePartition == key
                if (stillAlive && gate.canAcceptNewJob && !reconciling) {
                    autoApproveEligiblePendingJobs(api, key, scope)
                }
                return !sessionRevoked && activeApi === api && activePartition == key
            }
            is EdgeStreamEvent.Gap -> {
                if (store.load(key).corrupted) {
                    publish()
                    return true
                }
                val mySyncGen = syncGeneration.get()
                val mySessionGen = sessionGeneration.get()
                var myReconcileGen = 0L
                val gapAutoToCancel = ArrayList<Job>()
                // Freeze ONLY already-finished (non-inFlight) intents BEFORE `/pending` (#6852/#6853),
                // and cancel any uncommitted auto-approval coroutines so nothing sends `/approval` during Gap (#7458).
                val preGapFinishedIntents = mutex.withLock {
                    if (syncGeneration.get() != mySyncGen || sessionGeneration.get() != mySessionGen ||
                        sessionRevoked || activeApi !== api || activePartition != key
                    ) {
                        return false
                    }
                    reconciling = true
                    myReconcileGen = reconcileGeneration.incrementAndGet()
                    if (event.notice.cursor > 0L) {
                        val prevReq = pendingGapMinCursorByPartition[key] ?: 0L
                        if (event.notice.cursor > prevReq) {
                            pendingGapMinCursorByPartition[key] = event.notice.cursor
                        }
                        // Persist highest unreached Gap watermark on this partition without advancing `cursor` (#7506/#7510).
                        runCatching {
                            store.update(key) { prev ->
                                if (prev.corrupted) prev
                                else {
                                    val nextMin = maxOf(prev.pendingGapMinCursor ?: 0L, event.notice.cursor)
                                    if (prev.pendingGapMinCursor == nextMin) prev
                                    else prev.copy(pendingGapMinCursor = nextMin)
                                }
                            }
                        }
                    }
                    gapAutoToCancel.addAll(cancelAutoApproveJobsLocked(onlyPartition = key, includeInFlight = false, releaseUncommittedAttempts = true))
                    try {
                        store.load(key).pendingLeaseRequests.filterKeys { (key to it) !in inFlightLeaseRequests }
                    } finally {
                        for (j in gapAutoToCancel) j.cancel()
                    }
                }
                try {
                    val snap = try {
                        callEdgeControl(api, key, expectedSessionGen = mySessionGen, onlyIfSyncGen = mySyncGen) {
                            api.edgePendingJobs()
                        }
                    } catch (e: APIError.Unauthorized) {
                        return false
                    } catch (e: APIError.Http) {
                        if (e.status == 403) return false
                        throw e
                    }
                    if (snap.pairingEpoch != key.pairingEpoch) {
                        freezeOnPairingEpochChange(
                            api = api,
                            expectedKey = key,
                            expectedSessionGen = mySessionGen,
                            observedPairingEpoch = snap.pairingEpoch,
                            onlyIfSyncGen = mySyncGen,
                        )
                        return false
                    }
                    val toNotice = ArrayList<String>()
                    val toClaim = ArrayList<EdgePendingJob>()
                    val crashedOrphans = ArrayList<EdgeActiveLeaseRecord>()
                    val lostLeaseReqs = ArrayList<EdgePendingLeaseRequest>()
                    var buffered: List<EdgeStreamEvent> = emptyList()
                    val requiredGapCursor = if (event.notice.cursor > 0L) event.notice.cursor else 0L
                    var gapSnapshotAuthoritative = false
                    val committed = mutex.withLock {
                        if (syncGeneration.get() != mySyncGen || sessionGeneration.get() != mySessionGen ||
                            sessionRevoked || activeApi !== api || activePartition != key
                        ) {
                            if (reconcileGeneration.get() == myReconcileGen) {
                                reconciling = false
                                gapBuffer.clear()
                            }
                            return false
                        }
                        if (store.load(key).corrupted) {
                            if (reconcileGeneration.get() == myReconcileGen) {
                                reconciling = false
                                gapBuffer.clear()
                            }
                            return@withLock false
                        }
                        val expectedProviderId = activeProviderId ?: "device:${key.deviceId}"
                        store.update(key) { prev ->
                            val nextPending = LinkedHashMap<String, EdgePendingJob>()
                            val nextCanceled = LinkedHashSet(prev.canceledJobIds)
                            val requiredCursor = maxOf(
                                prev.cursor,
                                prev.pendingGapMinCursor ?: 0L,
                                pendingGapMinCursorByPartition[key] ?: 0L,
                                requiredGapCursor,
                            )
                            val gapCaughtUp = snap.cursor >= requiredCursor
                            gapSnapshotAuthoritative = gapCaughtUp
                            for (j in snap.jobs) {
                                if (j.pairingEpoch.isNotBlank() && j.pairingEpoch != key.pairingEpoch) continue
                                if (j.providerId.isNotBlank() && j.providerId != expectedProviderId && j.providerId != "device:${key.deviceId}") continue
                                if (j.state == EdgeExecutionState.RECONCILING || j.state == EdgeExecutionState.ACCEPTED || j.state == EdgeExecutionState.RUNNING) {
                                    if (j.cancelRequestedAt != null) {
                                        nextCanceled.add(j.jobId)
                                    }
                                    val orphan = prev.activeLeases[j.jobId]
                                    if (orphan != null && (key to j.jobId) !in runningJobs && j.jobId !in prev.pendingResults && orphan.dispatchEpoch == j.dispatchEpoch) {
                                        crashedOrphans.add(orphan)
                                    } else if (orphan == null && j.execLeaseIssued) {
                                        val lostReq = prev.pendingLeaseRequests[j.jobId]
                                        if (lostReq != null &&
                                            (key to j.jobId) !in inFlightLeaseRequests &&
                                            (key to j.jobId) !in runningJobs &&
                                            j.jobId !in prev.pendingResults &&
                                            lostReq.pairingEpoch == key.pairingEpoch &&
                                            lostReq.expectedDispatchEpoch == j.dispatchEpoch &&
                                            (lostReq.providerId.isBlank() || j.providerId.isBlank() || lostReq.providerId == j.providerId)
                                        ) {
                                            lostLeaseReqs.add(lostReq)
                                        }
                                    }
                                    continue
                                }
                                if (j.cancelRequestedAt != null) {
                                    nextCanceled.add(j.jobId)
                                    continue
                                }
                                if (!gapCaughtUp) continue
                                nextPending[j.jobId] = j
                                if (j.state == EdgeExecutionState.PENDING_APPROVAL && (j.deliveryState == "pending" || j.jobId !in prev.pendingJobs)) {
                                    toNotice.add(j.jobId)
                                }
                                if (j.state == EdgeExecutionState.QUEUED && j.jobId !in prev.completedJobIds && j.jobId !in prev.activeLeases) {
                                    toClaim.add(j)
                                }
                            }
                            val now = nowMs()
                            val newlyPendingResults = LinkedHashMap(prev.pendingResults)
                            val nextActiveLeases = LinkedHashMap(prev.activeLeases)
                            val nextCompleted = LinkedHashSet(prev.completedJobIds)
                            val matchedLostIds = HashSet<String>()
                            for (orphan in crashedOrphans) {
                                val req = EdgeResultRequest(
                                    dispatchEpoch = orphan.dispatchEpoch,
                                    state = "unknown",
                                    errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                                )
                                newlyPendingResults[orphan.jobId] = EdgePendingResult(orphan.jobId, req, now)
                                nextActiveLeases.remove(orphan.jobId)
                                nextCompleted.add(orphan.jobId)
                            }
                            for (lostReq in lostLeaseReqs) {
                                val req = EdgeResultRequest(
                                    dispatchEpoch = lostReq.expectedDispatchEpoch,
                                    state = "interrupted",
                                    errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                                )
                                newlyPendingResults[lostReq.jobId] = EdgePendingResult(lostReq.jobId, req, now)
                                matchedLostIds.add(lostReq.jobId)
                                nextCompleted.add(lostReq.jobId)
                            }
                            if (!gapCaughtUp) {
                                // Stale or behind-notice snapshot MUST NOT discard newer SSE events, activeLeases, or pendingLeaseRequests,
                                // and MUST NOT thaw auto-approval until a caught-up full reconcile succeeds (#6820/#6830/#7500/#7510).
                                val persistedMin = maxOf(
                                    prev.pendingGapMinCursor ?: 0L,
                                    pendingGapMinCursorByPartition[key] ?: 0L,
                                    requiredGapCursor,
                                ).takeIf { it > 0L }
                                prev.copy(
                                    pendingGapMinCursor = persistedMin,
                                    canceledJobIds = nextCanceled,
                                )
                            } else {
                                val serverActive = snap.jobs.mapTo(HashSet()) { it.jobId to it.dispatchEpoch }
                                val reconciledResults = newlyPendingResults.filterValues { item ->
                                    !item.reconcileNeeded || (item.jobId to item.request.dispatchEpoch) in serverActive
                                }
                                val droppedIds = newlyPendingResults.keys - reconciledResults.keys
                                val prunedGrantsFromExpiredClaims = HashSet<String>()
                                val mergedBlocked = LinkedHashSet(prev.blockedClaimKeys)
                                synchronized(memoryBlockedClaimKeys) {
                                    for ((k, bk) in memoryBlockedClaimKeys) {
                                        if (k == key) mergedBlocked.add(bk)
                                    }
                                }
                                val keptLeaseRequests = prev.pendingLeaseRequests.filter { (id, req) ->
                                    val keep = if (id in matchedLostIds) false
                                    else if ((key to id) in inFlightLeaseRequests) true
                                    else preGapFinishedIntents[id] != req
                                    if (!keep && id !in matchedLostIds) {
                                        req.pendingExpiredGrantId?.takeIf { it.isNotBlank() }?.let { prunedGrantsFromExpiredClaims.add(it) }
                                        req.pendingExpiredBlockKey?.takeIf { it.isNotBlank() }?.let { mergedBlocked.add(it) }
                                    }
                                    keep
                                }
                                prev.copy(
                                    cursor = snap.cursor,
                                    pendingGapMinCursor = null,
                                    pendingJobs = nextPending,
                                    canceledJobIds = nextCanceled,
                                    activeLeases = nextActiveLeases,
                                    completedJobIds = nextCompleted,
                                    blockedClaimKeys = mergedBlocked,
                                    pendingLeaseRequests = keptLeaseRequests,
                                    pendingResults = reconciledResults,
                                    savedApprovals = prev.savedApprovals - droppedIds,
                                    localGrants = prev.localGrants.filter { (gid, g) -> now < g.expiresAt && gid !in prunedGrantsFromExpiredClaims },
                                )
                            }
                        }
                        if (gapSnapshotAuthoritative) {
                            val curReq = pendingGapMinCursorByPartition[key] ?: 0L
                            if (snap.cursor >= curReq) {
                                pendingGapMinCursorByPartition.remove(key)
                            }
                        }
                        if (reconcileGeneration.get() == myReconcileGen) {
                            if (gapSnapshotAuthoritative) {
                                committedReconcileGeneration.set(myReconcileGen)
                            }
                            reconciling = false
                        }
                        buffered = gapBuffer.toList()
                        gapBuffer.clear()
                        true
                    }
                    if (!committed) return false
                    publish()
                    for (id in toNotice) {
                        runCatching {
                            callEdgeControl(api, key, expectedSessionGen = mySessionGen, onlyIfSyncGen = mySyncGen) {
                                api.edgeNoticeAck(id)
                            }
                        }
                    }
                    flushPendingResults(api, key)
                    if (!gapSnapshotAuthoritative) {
                        // Snapshot did not catch up to local cursor or `notice.cursor`: keep auto-approve frozen and close stream to trigger full re-sync (#7500).
                        return false
                    }
                    if (gate.canAcceptNewJob && !sessionRevoked && isReconciliationSettled()) {
                        for (j in toClaim) claimAndExecuteQueued(api, key, j, scope)
                        autoApproveEligiblePendingJobs(api, key, scope)
                    }
                    for (b in buffered) {
                        handleStreamEvent(api, key, b, scope)
                    }
                } finally {
                    mutex.withLock {
                        if (reconcileGeneration.get() == myReconcileGen) {
                            reconciling = false
                        }
                    }
                }
                return true
            }
            is EdgeStreamEvent.Revoked -> {
                // Drop already-consumed/stale sequenced revoked/device_disabled events (`seq <= cursor`) inside lock (#6995).
                // Otherwise rotate entire session generation, drop active session/cards, close new jobs, cancel running jobs (#6733).
                val toCancel = ArrayList<Job>()
                var ignoredStale = false
                mutex.withLock {
                    if (activeApi === null || (activeApi === api && (activePartition == null || activePartition == key))) {
                        val seq = event.seq
                        if (seq != null && seq > 0L) {
                            val prev = store.load(key)
                            if (seq <= prev.cursor) {
                                ignoredStale = true
                                return@withLock
                            }
                            if (!prev.corrupted) {
                                runCatching { store.save(prev.copy(cursor = maxOf(prev.cursor, seq))) }
                            }
                        }
                        sessionGeneration.incrementAndGet()
                        syncGeneration.incrementAndGet()
                        activeApi = null
                        activePartition = null
                        activeProviderId = null
                        activeConnectionEpoch = null
                        lastRegisteredAvailability = null
                        lastRegisteredKey = null
                        backhaulReady = "offline"
                        lastHeartbeatAt = null
                        sessionRevoked = true
                        lastErrorCode = EdgeErrorCode.EDGE_UNAUTHORIZED.wire
                        reconciling = false
                        gapBuffer.clear()
                        val iter = runningJobs.entries.iterator()
                        while (iter.hasNext()) {
                            val entry = iter.next()
                            if (entry.key.first == key) {
                                toCancel.add(entry.value)
                                iter.remove()
                            }
                        }
                        val autoIter = autoApproveJobs.entries.iterator()
                        while (autoIter.hasNext()) {
                            val entry = autoIter.next()
                            if (entry.key.first == key) {
                                toCancel.add(entry.value.job)
                                autoIter.remove()
                            }
                        }
                        clearAutoApprovalAttemptedForPartition(key)
                        pendingGapMinCursorByPartition.remove(key)
                    }
                }
                if (ignoredStale) return true
                for (j in toCancel) j.cancel()
                onTunnelSessionInvalidated?.invoke("session_revoked")
                publish()
                return false
            }
            is EdgeStreamEvent.TunnelOpenRequested -> {
                if (event.request.pairingEpoch.isBlank() || event.request.pairingEpoch != key.pairingEpoch) {
                    return true
                }
                val accepted = mutex.withLock {
                    if (sessionRevoked || activeApi !== api || activePartition != key) return false
                    if (store.load(key).corrupted) return@withLock false
                    if (event.seq > 0L) {
                        var advanced = false
                        store.update(key) { prev ->
                            if (prev.corrupted || event.seq <= prev.cursor) {
                                prev
                            } else {
                                advanced = true
                                prev.copy(cursor = maxOf(prev.cursor, event.seq))
                            }
                        }
                        advanced
                    } else {
                        true
                    }
                }
                if (accepted) {
                    onTunnelStreamEvent?.invoke(api, key, event)
                }
                return !sessionRevoked && activeApi === api && activePartition == key
            }
            is EdgeStreamEvent.TunnelClosed -> {
                if (event.pairingEpoch.isNullOrBlank() || event.pairingEpoch != key.pairingEpoch) {
                    return true
                }
                val accepted = mutex.withLock {
                    if (sessionRevoked || activeApi !== api || activePartition != key) return false
                    if (store.load(key).corrupted) return@withLock false
                    if (event.seq > 0L) {
                        var advanced = false
                        store.update(key) { prev ->
                            if (prev.corrupted || event.seq <= prev.cursor) {
                                prev
                            } else {
                                advanced = true
                                prev.copy(cursor = maxOf(prev.cursor, event.seq))
                            }
                        }
                        advanced
                    } else {
                        true
                    }
                }
                if (accepted) {
                    onTunnelStreamEvent?.invoke(api, key, event)
                }
                return !sessionRevoked && activeApi === api && activePartition == key
            }
            is EdgeStreamEvent.JobPendingApproval -> {
                if (event.job.pairingEpoch.isNotBlank() && event.job.pairingEpoch != key.pairingEpoch) {
                    return true
                }
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                // Guard `seq <= cursor`, active session, and corrupted partition inside the SAME critical section (#6700/#6738/#6788).
                val accepted = mutex.withLock {
                    if (sessionRevoked || activeApi !== api || activePartition != key) return false
                    if (store.load(key).corrupted) return@withLock false
                    var applied = false
                    store.update(key) { prev ->
                        if (prev.corrupted || (event.seq > 0L && event.seq <= prev.cursor)) {
                            prev
                        } else {
                            applied = true
                            prev.copy(
                                cursor = maxOf(prev.cursor, event.seq),
                                pendingJobs = prev.pendingJobs + (event.job.jobId to event.job),
                            )
                        }
                    }
                    applied
                }
                if (!accepted) return true
                val noticeSessionGen = sessionGeneration.get()
                publish()
                runCatching {
                    callEdgeControl(api, key, expectedSessionGen = noticeSessionGen) {
                        api.edgeNoticeAck(event.job.jobId)
                    }
                }
                if (!sessionRevoked && activeApi === api && activePartition == key && gate.canAcceptNewJob && !reconciling) {
                    autoApproveEligiblePendingJobs(api, key, scope)
                }
                return !sessionRevoked && activeApi === api && activePartition == key
            }
            is EdgeStreamEvent.JobQueued -> {
                if (event.job != null && event.job.pairingEpoch.isNotBlank() && event.job.pairingEpoch != key.pairingEpoch) {
                    return true
                }
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                var mergedJob: EdgePendingJob? = null
                val shouldClaim = mutex.withLock {
                    if (sessionRevoked || activeApi !== api || activePartition != key) return false
                    val prev = store.load(key)
                    if (prev.corrupted || (event.seq > 0L && event.seq <= prev.cursor)) {
                        false
                    } else {
                        val existing = prev.pendingJobs[event.jobId]
                        val resolved = event.job ?: existing?.copy(
                            executionState = "queued",
                            dispatchEpoch = if (event.dispatchEpoch > 0) event.dispatchEpoch else existing.dispatchEpoch,
                        )
                        mergedJob = resolved
                        val nextPending = if (resolved != null) prev.pendingJobs + (resolved.jobId to resolved) else prev.pendingJobs
                        store.save(
                            prev.copy(
                                cursor = maxOf(prev.cursor, event.seq),
                                pendingJobs = nextPending,
                            ),
                        )
                        resolved != null &&
                            gate.canAcceptNewJob &&
                            !sessionRevoked &&
                            resolved.jobId !in prev.completedJobIds &&
                            resolved.jobId !in prev.activeLeases &&
                            resolved.jobId !in prev.canceledJobIds &&
                            resolved.cancelRequestedAt == null
                    }
                }
                val jobToClaim = mergedJob ?: return true
                publish()
                if (shouldClaim) {
                    claimAndExecuteQueued(api, key, jobToClaim, scope)
                }
                return true
            }
            is EdgeStreamEvent.JobCanceled -> {
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                var running: Job? = null
                var autoJob: Job? = null
                val applied = mutex.withLock {
                    if (sessionRevoked || activeApi !== api || activePartition != key) return false
                    if (store.load(key).corrupted) return@withLock false
                    var ok = false
                    store.update(key) { prev ->
                        if (prev.corrupted || (event.seq > 0L && event.seq <= prev.cursor)) {
                            prev
                        } else {
                            ok = true
                            prev.copy(
                                cursor = maxOf(prev.cursor, event.seq),
                                pendingJobs = prev.pendingJobs - event.jobId,
                                canceledJobIds = prev.canceledJobIds + event.jobId,
                            )
                        }
                    }
                    if (ok) {
                        running = runningJobs.remove(key to event.jobId)
                        autoJob = autoApproveJobs.remove(key to event.jobId)?.job
                    }
                    ok
                }
                if (!applied) return true
                running?.cancel()
                autoJob?.cancel()
                publish()
                return true
            }
            is EdgeStreamEvent.JobExpired -> {
                if (reconciling) {
                    mutex.withLock { gapBuffer.add(event) }
                    return true
                }
                var running: Job? = null
                var autoJob: Job? = null
                val applied = mutex.withLock {
                    if (sessionRevoked || activeApi !== api || activePartition != key) return false
                    if (store.load(key).corrupted) return@withLock false
                    var ok = false
                    store.update(key) { prev ->
                        if (prev.corrupted || (event.seq > 0L && event.seq <= prev.cursor)) {
                            prev
                        } else {
                            ok = true
                            prev.copy(
                                cursor = maxOf(prev.cursor, event.seq),
                                pendingJobs = prev.pendingJobs - event.jobId,
                                completedJobIds = prev.completedJobIds + event.jobId,
                            )
                        }
                    }
                    if (ok) {
                        running = runningJobs.remove(key to event.jobId)
                        autoJob = autoApproveJobs.remove(key to event.jobId)?.job
                    }
                    ok
                }
                if (!applied) return true
                running?.cancel()
                autoJob?.cancel()
                publish()
                return true
            }
            is EdgeStreamEvent.JobUpdated -> {
                if (event.seq > 0L) {
                    mutex.withLock {
                        if (sessionRevoked || activeApi !== api || activePartition != key) return false
                        if (store.load(key).corrupted) return@withLock
                        store.update(key) { prev ->
                            if (prev.corrupted || event.seq <= prev.cursor) prev else prev.copy(cursor = event.seq)
                        }
                    }
                }
                return true
            }
            is EdgeStreamEvent.Ignored -> return true
        }
    }

    /**
     * Returns true when a server `queued` job lacks unambiguous local authorization (e.g., G2 reply lost, unknown
     * `grantId`, or conflicting historical local grants) and must surface for explicit foreground single-use confirmation
     * rather than silently waiting for timeout (#6911).
     */
    private fun queuedRequiresForegroundConfirmation(
        state: EdgePartitionState,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        currentNetEpoch: String?,
        now: Long,
    ): Boolean {
        if (job.cancelRequestedAt != null) return false
        if (job.deadlineAt > 0L && now >= job.deadlineAt) return false
        if (isClaimBlocked(key, state, job)) return false
        val expectedProviderId = activeProviderId ?: "device:${key.deviceId}"
        if (job.providerId.isNotBlank() && job.providerId != expectedProviderId && job.providerId != "device:${key.deviceId}") {
            return false
        }
        val requireNetwork = capabilityRequiresNetwork(job.capabilityId, job.targetOrigin)
        val hasSaved = state.savedApprovals[job.jobId]?.let {
            savedApprovalMatchesJob(it, key, job, currentNetEpoch, requireNetwork, now)
        } == true
        if (hasSaved) return false
        val hasGrant = findMatchingLocalGrant(state.localGrants.values, key, job, currentNetEpoch, requireNetwork, now) != null
        return !hasGrant
    }

    /** Foreground user denies a pending (or unverified queued) job; denied queued jobs never re-pop (#6911). */
    suspend fun denyJob(jobId: String) {
        val (api, key) = requireActiveSession()
        val myPurgeGen = nodePurgeCount(key.nodeFingerprint)
        if (!gate.canAcceptNewJob) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device and app must be unlocked in foreground")
        }
        val existing = store.load(key).pendingJobs[jobId]
        val denySessionGen = sessionGeneration.get()
        if (existing?.state != EdgeExecutionState.QUEUED) {
            callEdgeControl(api, key, expectedSessionGen = denySessionGen) {
                api.edgeSubmitApproval(jobId, EdgeApprovalRequest(decision = "deny"))
            }
        }
        val purged = mutex.withLock {
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) {
                true
            } else {
                store.update(key) { prev ->
                    prev.copy(
                        pendingJobs = prev.pendingJobs - jobId,
                        canceledJobIds = prev.canceledJobIds + jobId,
                        completedJobIds = prev.completedJobIds + jobId,
                    )
                }
                false
            }
        }
        if (purged) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten during deny")
        }
        publish()
    }

    /** Read-only TLS certificate probe so the user can inspect `tls_sha256:` before approving an HTTPS target (#6676/#6738). */
    suspend fun probeTargetIdentity(
        targetOrigin: String,
        allowApprovedPrivate: Boolean = false,
        deadlineMs: Long = nowMs() + 10_000L,
    ): String {
        if (!gate.canAcceptNewJob || sessionRevoked) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device and app must be unlocked in foreground to probe TLS")
        }
        val (api, key) = requireActiveSession()
        if (store.load(key).corrupted) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "edge partition storage corrupted")
        }
        val (_, localAvail) = availabilityProvider()
        if (localAvail.status != EdgeRuntimeStatus.AVAILABLE.wire) {
            val code = if (localAvail.reason == "permission_denied") {
                EdgeErrorCode.EDGE_PERMISSION_DENIED
            } else {
                EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE
            }
            throw EdgeException(code, "local network unavailable: ${localAvail.status}")
        }
        val binding = networkProvider()
            ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "no bound network")
        val pinnedEpoch = binding.networkEpoch
        if (binding.isLost() || pinnedEpoch.isNullOrBlank()) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost before TLS probe")
        }
        val mySessionGen = sessionGeneration.get()
        val pinnedConn = activeConnectionEpoch
        val identity = probeTargetIdentityOn(binding, targetOrigin, allowPrivateForTarget(targetOrigin, allowApprovedPrivate), deadlineMs)
        // Re-verify gate, runtime availability, session, and pinned network before returning identity to cache (#6738).
        if (!gate.canAcceptNewJob || sessionRevoked) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device or app locked during TLS probe")
        }
        if (sessionGeneration.get() != mySessionGen || activeApi !== api || activePartition != key ||
            (pinnedConn != null && activeConnectionEpoch != pinnedConn)
        ) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "session changed during TLS probe")
        }
        if (availabilityProvider().second.status != EdgeRuntimeStatus.AVAILABLE.wire) {
            throw EdgeException(EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE, "local network became unavailable during TLS probe")
        }
        if (binding.isLost() || networkProvider()?.networkEpoch != pinnedEpoch) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "network changed during TLS probe")
        }
        return identity
    }

    private suspend fun probeTargetIdentityOn(
        binding: EdgeNetworkBinding,
        targetOrigin: String,
        allowApprovedPrivate: Boolean,
        deadlineMs: Long,
    ): String {
        if (binding.isLost()) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "bound network lost before TLS probe")
        }
        val probed = withContext(ioDispatcher) {
            EdgeFieldTransport.executeNetDiag(
                targetOrigin = targetOrigin,
                binding = binding,
                policy = EdgeSsrfGuard.Policy(
                    forbiddenPorts = forbiddenPortsProvider(),
                    allowApprovedPrivate = allowApprovedPrivate,
                    allowHttp = false,
                    localInterfaceIps = binding.localInterfaceIps(),
                    testAllowLoopbackHosts = testAllowLoopbackHosts,
                ),
                timeoutMs = 10_000,
                deadlineMs = deadlineMs,
                nowMs = nowMs,
                customTls = customTls,
            )
        }
        return probed.tlsIdentity?.takeIf { it.startsWith("tls_sha256:") }
            ?: throw EdgeException(EdgeErrorCode.EDGE_DENIED, "unable to verify tls_sha256 identity")
    }

    /**
     * Foreground user approves a pending job with complete frozen snapshot (`Approve Once` or scoped `Grant TTL`),
     * pinning the active network binding & partition BEFORE `/approval`, verifying the returned `ExecLease` against
     * `savedApproval.paramsDigest` using ONLY `canonicalParamsJson`, and re-verifying all preconditions before launch.
     */
    suspend fun approveJob(
        jobId: String,
        scope: CoroutineScope,
        grantTtlSec: Int? = null,
        confirmedTargetIdentity: String? = null,
        allowApprovedPrivate: Boolean = false,
        autoApproved: Boolean = false,
        expectedSyncGen: Long? = null,
        expectedReconcileGen: Long? = null,
        expectedDispatchEpoch: Int? = null,
        expectedGateGen: Long? = null,
        expectedNetworkGen: Long? = null,
        onPreSubmitStoreFailure: (() -> Unit)? = null,
        onApprovalSubmitStarted: (() -> Unit)? = null,
        onTlsProbeFailed: (() -> Unit)? = null,
    ): EdgeApprovalReply {
        val (api, key) = requireActiveSession()
        val myPurgeGen = nodePurgeCount(key.nodeFingerprint)
        val myGateGen = expectedGateGen ?: gateGeneration.get()
        if (!gate.canAcceptNewJob) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device and app must be unlocked in foreground to approve")
        }
        if (autoApproved) {
            if (gateGeneration.get() != myGateGen) {
                throw EdgeException(EdgeErrorCode.EDGE_DENIED, "gate changed before auto-approval")
            }
            if (!isReconciliationSettled() ||
                (expectedSyncGen != null && syncGeneration.get() != expectedSyncGen) ||
                (expectedReconcileGen != null && reconcileGeneration.get() != expectedReconcileGen)
            ) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "reconciliation active or superseded before auto-approval")
            }
            if (expectedNetworkGen != null && networkGeneration.get() != expectedNetworkGen) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "network changed before auto-approval")
            }
        }
        val state = store.load(key)
        if (state.corrupted) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "edge partition storage corrupted")
        }
        // Refuse blind retry while a prior `/approval` for this job has an unresolved outcome awaiting reconciliation (#6818).
        if (jobId in state.pendingLeaseRequests) {
            throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "previous approval request is awaiting reconciliation")
        }
        val job = state.pendingJobs[jobId]
            ?: throw EdgeException(EdgeErrorCode.EDGE_NOT_FOUND, "pending job not found")
        if (autoApproved) {
            if (job.state != EdgeExecutionState.PENDING_APPROVAL || !isAutoApproveEligibleCredential(job)) {
                throw EdgeException(EdgeErrorCode.EDGE_DENIED, "job no longer eligible for auto-approval")
            }
            if (expectedDispatchEpoch != null && job.dispatchEpoch != expectedDispatchEpoch) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "job dispatchEpoch changed before auto-approval")
            }
        }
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
        assertCredentialAllowedForCapability(job.capabilityId, job.credentialRef, job.credentialVersion)

        // Pin partition, connectionEpoch, and single-network binding BEFORE any probe or approval request (#6699/#6700).
        val requireNetwork = capabilityRequiresNetwork(job.capabilityId, job.targetOrigin)
        val pinnedBinding = networkProvider()
        val pinnedNetworkEpoch = pinnedBinding?.networkEpoch
        if (requireNetwork && (pinnedBinding == null || pinnedBinding.isLost() || pinnedNetworkEpoch.isNullOrBlank())) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "networkEpoch required for network capability")
        }
        val pinned = PinnedExecutionContext(
            api = api,
            partition = key,
            sessionGeneration = sessionGeneration.get(),
            nodePurgeGen = myPurgeGen,
            connectionEpoch = activeConnectionEpoch,
            binding = pinnedBinding,
            networkEpoch = pinnedNetworkEpoch,
            requireNetwork = requireNetwork,
            autoApproved = autoApproved,
            gateGeneration = myGateGen,
        )

        // Resolve concrete `tls_sha256:` identity for https targets on the PINNED binding before submitting approval.
        // Never trust remote `job.allowApprovedPrivate`; explicit local opt-in or per-node auto-approve passes `allowApprovedPrivate` (#6804/#7393).
        val allowPrivate = allowPrivateForTarget(job.targetOrigin, explicitlyApproved = allowApprovedPrivate)
        var targetIdentity = confirmedTargetIdentity?.takeIf { it.isNotBlank() } ?: job.targetIdentity
        if (job.targetOrigin != null && job.targetOrigin.startsWith("https://", ignoreCase = true) && targetIdentity.isNullOrBlank()) {
            val activeBinding = pinnedBinding ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "no bound network")
            targetIdentity = try {
                probeTargetIdentityOn(
                    binding = activeBinding,
                    targetOrigin = job.targetOrigin,
                    allowApprovedPrivate = allowPrivate,
                    deadlineMs = if (job.deadlineAt > 0L) job.deadlineAt else now + 10_000L,
                )
            } catch (e: Throwable) {
                if (e !is CancellationException) onTlsProbeFailed?.invoke()
                throw e
            }
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten during TLS probe")
            }
            // Re-verify gate, partition, cancellation, deadline, and pinned network after TLS probe (#6699/#6700).
            verifyPinnedPreconditions(pinned, jobId, job.capabilityId, if (job.deadlineAt > 0L) job.deadlineAt else Long.MAX_VALUE, requireForeground = true)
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
            networkEpoch = pinnedNetworkEpoch,
            paramsDigest = job.paramsDigest,
            credentialRef = job.credentialRef.ifBlank { "none" },
            credentialVersion = credentialVersion,
            allowApprovedPrivate = if (allowPrivate) true else null,
            expiresAt = expiresAt,
        )
        val saved = EdgeSavedApproval(
            jobId = jobId,
            paramsDigest = job.paramsDigest,
            snapshot = snapshot,
            approvedAt = now,
        )
        val isQueuedConfirmation = job.state == EdgeExecutionState.QUEUED
        val expectedDispatchEpoch = if (isQueuedConfirmation) job.dispatchEpoch else job.dispatchEpoch + 1
        val leaseIntent = EdgePendingLeaseRequest(
            jobId = jobId,
            providerId = providerId,
            pairingEpoch = key.pairingEpoch,
            expectedDispatchEpoch = expectedDispatchEpoch,
            kind = if (isQueuedConfirmation) "claim" else "approval",
            createdAt = now,
        )
        val approvedJobForPrune = job.copy(
            providerId = snapshot.providerId,
            targetIdentity = snapshot.targetIdentity,
            credentialRef = snapshot.credentialRef,
            credentialVersion = snapshot.credentialVersion,
        )
        val requestingNewGrant = !isQueuedConfirmation && grantTtlSec != null && grantTtlSec > 0
        val scopeKey = key to grantScopeKey(key, approvedJobForPrune, snapshot)
        var myApprovalSeq = 0L
        var preexistingAtStart: Set<String> = emptySet()
        // Persist local approval snapshot AND expected lease request intent BEFORE sending POST (#6802/#6803/#6818/#6911).
        // For pending_approval jobs, prune stale same-scope local grants BEFORE POST (#6890/#6893), while preserving a
        // still-valid grant when clicking Approve Once on a sibling card that was ALREADY pending before the grant (#6912 ①).
        mutex.withLock {
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten before approval")
            }
            if (sessionRevoked || sessionGeneration.get() != pinned.sessionGeneration || activeApi !== api || activePartition != key) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "session changed before approval")
            }
            if (autoApproved) {
                if (!gate.canAcceptNewJob || gateGeneration.get() != pinned.gateGeneration) {
                    throw EdgeException(EdgeErrorCode.EDGE_DENIED, "gate changed before auto-approval commit")
                }
                if (!isReconciliationSettled() ||
                    (expectedSyncGen != null && syncGeneration.get() != expectedSyncGen) ||
                    (expectedReconcileGen != null && reconcileGeneration.get() != expectedReconcileGen)
                ) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "reconciliation active or superseded before auto-approval commit")
                }
                if (expectedNetworkGen != null && networkGeneration.get() != expectedNetworkGen) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "network changed before auto-approval commit")
                }
            }
            val latest = store.load(key)
            if (latest.corrupted) {
                throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "edge partition storage corrupted")
            }
            if (autoApproved) {
                val persistedGapMin = latest.pendingGapMinCursor
                if (persistedGapMin != null && latest.cursor < persistedGapMin) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "persisted gap watermark not yet reached before auto-approval commit")
                }
                val currentJob = latest.pendingJobs[jobId]
                val nowCommit = nowMs()
                if (currentJob == null ||
                    currentJob.state != EdgeExecutionState.PENDING_APPROVAL ||
                    currentJob.cancelRequestedAt != null ||
                    jobId in latest.canceledJobIds ||
                    jobId in latest.completedJobIds ||
                    jobId in latest.activeLeases ||
                    jobId in latest.pendingResults ||
                    currentJob.dispatchEpoch != job.dispatchEpoch ||
                    currentJob.paramsDigest != job.paramsDigest ||
                    !isAutoApproveEligibleCredential(currentJob) ||
                    (currentJob.deadlineAt > 0L && nowCommit >= currentJob.deadlineAt)
                ) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "pending job changed before auto-approval commit")
                }
            }
            if (jobId in latest.pendingLeaseRequests || !inFlightLeaseRequests.add(key to jobId)) {
                throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "approval request already in flight or awaiting reconciliation")
            }
            val prevScopeSeq = latestScopeApprovalSeq[scopeKey]
            val prevScopePreexisting = scopePreexistingPendingIds[scopeKey]
            try {
                if (!isQueuedConfirmation) {
                    val wasPreexistingForInFlight = prevScopePreexisting != null && jobId in prevScopePreexisting
                    preexistingAtStart = latest.pendingJobs.keys - jobId
                    if (requestingNewGrant || !wasPreexistingForInFlight) {
                        myApprovalSeq = approvalSeqCounter.incrementAndGet()
                        latestScopeApprovalSeq[scopeKey] = myApprovalSeq
                        if (requestingNewGrant) {
                            scopePreexistingPendingIds[scopeKey] = preexistingAtStart
                        } else {
                            scopePreexistingPendingIds.remove(scopeKey)
                        }
                    }
                }
                store.update(key) { prev ->
                    val prunedGrants = if (isQueuedConfirmation) {
                        prev.localGrants.filterValues { now < it.expiresAt }
                    } else {
                        prev.localGrants.filterValues { existing ->
                            if (now >= existing.expiresAt) return@filterValues false
                            val sameScope = grantMatchesJob(existing, key, approvedJobForPrune, snapshot.networkEpoch, requireNetwork, now)
                            if (!sameScope) return@filterValues true
                            if (!requestingNewGrant) {
                                val preexistingById = jobId in existing.preexistingPendingJobIds
                                val preexistingByServerClock = existing.serverIssuedAt > 0L && job.createdAt > 0L && job.createdAt < existing.serverIssuedAt
                                preexistingById || preexistingByServerClock
                            } else {
                                false
                            }
                        }
                    }
                    prev.copy(
                        savedApprovals = prev.savedApprovals + (jobId to saved),
                        pendingLeaseRequests = prev.pendingLeaseRequests + (jobId to leaseIntent),
                        localGrants = prunedGrants,
                    )
                }
                onApprovalSubmitStarted?.invoke()
            } catch (e: Exception) {
                if (prevScopeSeq == null) latestScopeApprovalSeq.remove(scopeKey) else latestScopeApprovalSeq[scopeKey] = prevScopeSeq
                if (prevScopePreexisting == null) scopePreexistingPendingIds.remove(scopeKey) else scopePreexistingPendingIds[scopeKey] = prevScopePreexisting
                inFlightLeaseRequests.remove(key to jobId)
                onPreSubmitStoreFailure?.invoke()
                throw e
            }
        }
        publish()

        // Keep `(key to jobId)` in `inFlightLeaseRequests` until AFTER atomic handoff to `activeLeases`/`pendingResults` or failure exit (#6850).
        // Foreground confirmation of an unverified `queued` job calls `/claim` on its original dispatchEpoch and NEVER creates a TTL grant (#6911).
        val reply = try {
            if (isQueuedConfirmation) {
                val claimReply = try {
                    callEdgeControl(api, key, expectedSessionGen = pinned.sessionGeneration) {
                        api.edgeClaimJob(jobId, expectedDispatchEpoch, pinnedNetworkEpoch)
                    }
                } catch (e: Exception) {
                    withContext(NonCancellable) {
                        if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withContext
                        if (isClaimExpired409(e)) {
                            handleClaimExpired409(api, key, job, leaseIntent, expectedPurgeGen = myPurgeGen)
                        } else {
                            val definiteClientRejection = e is APIError.Http && e.status in 400..499
                            mutex.withLock {
                                if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock
                                store.update(key) { prev ->
                                    val shouldClearIntent = definiteClientRejection && prev.pendingLeaseRequests[jobId] == leaseIntent
                                    prev.copy(
                                        savedApprovals = prev.savedApprovals - jobId,
                                        pendingLeaseRequests = if (shouldClearIntent) prev.pendingLeaseRequests - jobId else prev.pendingLeaseRequests,
                                    )
                                }
                            }
                            publish()
                        }
                    }
                    throw e
                }
                if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten during queued confirmation")
                }
                // When job.grantId was known before `/claim`, missing/malformed/mismatched echoed grantId MUST refuse execution while keeping pendingLeaseRequests (#6920/#6943).
                val replyGrantMalformed = claimReply.grantId != null && (claimReply.grantId.isBlank() || claimReply.grantId != claimReply.grantId.trim())
                val grantIdMismatch = replyGrantMalformed || (!job.grantId.isNullOrBlank() && claimReply.grantId != job.grantId)
                if (!claimReply.ok || claimReply.jobId != jobId || claimReply.executionState != EdgeExecutionState.ACCEPTED.wire || grantIdMismatch) {
                    mutex.withLock {
                        if (nodePurgeCount(key.nodeFingerprint) == myPurgeGen) {
                            store.update(key) { prev -> prev.copy(savedApprovals = prev.savedApprovals - jobId) }
                        }
                    }
                    throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "claim reply not accepted for job")
                }
                launchVerifiedLease(pinned, job, saved, claimReply.lease, expectedDispatchEpoch, isAutoClaim = true, hasLocalAuthorization = true, scope = scope)
                EdgeApprovalReply(
                    ok = true,
                    jobId = claimReply.jobId,
                    executionState = claimReply.executionState,
                    dispatchEpoch = expectedDispatchEpoch,
                    lease = claimReply.lease,
                )
            } else {
                val res = try {
                    callEdgeControl(api, key, expectedSessionGen = pinned.sessionGeneration) {
                        api.edgeSubmitApproval(
                            jobId,
                            EdgeApprovalRequest(
                                decision = "approve",
                                grantTtlSec = grantTtlSec?.takeIf { it > 0 },
                                snapshot = snapshot,
                            ),
                        )
                    }
                } catch (e: Exception) {
                    val definiteClientRejection = e is APIError.Http && e.status in 400..499
                    // Roll back unsent/rejected savedApproval; keep pendingLeaseRequests on 5xx/IO so lost-reply reconciliation closes it (#6742/#6802/#6818).
                    withContext(NonCancellable) {
                        if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withContext
                        mutex.withLock {
                            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock
                            store.update(key) { prev ->
                                val shouldClearIntent = definiteClientRejection && prev.pendingLeaseRequests[jobId] == leaseIntent
                                prev.copy(
                                    savedApprovals = prev.savedApprovals - jobId,
                                    pendingLeaseRequests = if (shouldClearIntent) prev.pendingLeaseRequests - jobId else prev.pendingLeaseRequests,
                                )
                            }
                        }
                        publish()
                    }
                    throw e
                }
                if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten during approval")
                }
                // Verify outer `/approval` envelope (`ok`, `jobId`, `executionState == "accepted"`) BEFORE trusting lease (#6798/#6801/#6811/#6820).
                if (!res.ok || res.jobId != jobId || res.executionState != EdgeExecutionState.ACCEPTED.wire) {
                    mutex.withLock {
                        if (nodePurgeCount(key.nodeFingerprint) == myPurgeGen) {
                            store.update(key) { prev -> prev.copy(savedApprovals = prev.savedApprovals - jobId) }
                        }
                    }
                    throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "approval reply not accepted for job")
                }
                val lease = res.lease ?: run {
                    mutex.withLock {
                        if (nodePurgeCount(key.nodeFingerprint) == myPurgeGen) {
                            store.update(key) { prev -> prev.copy(savedApprovals = prev.savedApprovals - jobId) }
                        }
                    }
                    throw EdgeException(EdgeErrorCode.EDGE_CONFLICT, "daemon approved without issuing ExecLease")
                }
                // `/approval` advances dispatchEpoch by +1 and must match both reply.dispatchEpoch and lease.dispatchEpoch (#6673).
                if (res.dispatchEpoch != expectedDispatchEpoch) {
                    mutex.withLock {
                        if (nodePurgeCount(key.nodeFingerprint) == myPurgeGen) {
                            store.update(key) { prev -> prev.copy(savedApprovals = prev.savedApprovals - jobId) }
                        }
                    }
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "approval reply dispatchEpoch mismatch")
                }
                launchVerifiedLease(pinned, job, saved, lease, expectedDispatchEpoch, isAutoClaim = false, hasLocalAuthorization = true, scope = scope)
                res
            }
        } finally {
            withContext(NonCancellable) {
                mutex.withLock { inFlightLeaseRequests.remove(key to jobId) }
            }
        }

        // Persist scoped local grant ONLY for foreground `/approval` (NEVER for queued single-use confirmation; #6911).
        val requestedGrantTtl = if (isQueuedConfirmation) null else grantTtlSec?.takeIf { it > 0 }
        val serverGrantId = reply.grantId?.takeIf { it.isNotBlank() }
        val serverGrantExpiresAt = reply.grantExpiresAt?.takeIf { it > now }
        val grantAllowedForTarget = job.capabilityId !in EdgeCapabilities.NON_GRANTABLE_CAPABILITIES &&
            snapshot.targetOrigin?.startsWith("http://") != true &&
            (snapshot.targetOrigin == null || (snapshot.targetOrigin.startsWith("https://") && !snapshot.networkEpoch.isNullOrBlank() && snapshot.targetIdentity?.startsWith("tls_sha256:") == true)) &&
            (snapshot.credentialRef == "none" || snapshot.targetIdentity?.startsWith("tls_sha256:") == true)
        val newLocalGrant = if (grantAllowedForTarget && requestedGrantTtl != null && serverGrantId != null && serverGrantExpiresAt != null) {
            val maxTtlSec = if (job.risk == EdgeRiskLevel.MUTATING) EdgeConstants.MAX_MUTATING_GRANT_TTL_SEC else 24 * 3600
            val boundedTtlSec = requestedGrantTtl.coerceIn(1, maxTtlSec)
            val grantExpiresAt = minOf(serverGrantExpiresAt, now + boundedTtlSec * 1000L)
            val serverIssuedAt = (serverGrantExpiresAt - boundedTtlSec * 1000L).coerceAtLeast(0L)
            EdgeLocalGrant(
                grantId = serverGrantId,
                requesterScope = snapshot.requesterScope,
                providerId = snapshot.providerId,
                pairingEpoch = snapshot.pairingEpoch,
                capabilityId = snapshot.capabilityId,
                manifestHash = snapshot.manifestHash,
                effectiveRisk = job.effectiveRisk,
                method = job.method?.uppercase(),
                canonicalActionPath = job.canonicalActionPath,
                paramsDigest = snapshot.paramsDigest,
                targetOrigin = snapshot.targetOrigin,
                targetIdentity = snapshot.targetIdentity,
                networkEpoch = snapshot.networkEpoch,
                credentialRef = snapshot.credentialRef,
                credentialVersion = snapshot.credentialVersion,
                allowApprovedPrivate = snapshot.allowApprovedPrivate == true,
                expiresAt = grantExpiresAt,
                serverIssuedAt = serverIssuedAt,
                preexistingPendingJobIds = preexistingAtStart,
            )
        } else {
            null
        }
        if (newLocalGrant != null) {
            mutex.withLock {
                // Late reply from an earlier approval MUST NOT overwrite or prune a newer approval on the same scope (#6912 ②)
                // or recreate partition state for a forgotten node (#7257).
                if (!sessionRevoked &&
                    nodePurgeCount(key.nodeFingerprint) == myPurgeGen &&
                    sessionGeneration.get() == pinned.sessionGeneration &&
                    myApprovalSeq > 0L &&
                    latestScopeApprovalSeq[scopeKey] == myApprovalSeq
                ) {
                    store.update(key) { prev ->
                        val pruned = prev.localGrants.filterValues { existing ->
                            now < existing.expiresAt &&
                                !grantMatchesJob(existing, key, approvedJobForPrune, snapshot.networkEpoch, requireNetwork, now)
                        }
                        prev.copy(localGrants = pruned + (newLocalGrant.grantId to newLocalGrant))
                    }
                }
            }
        }
        return reply
    }

    private fun grantScopeKey(
        key: EdgePartitionKey,
        job: EdgePendingJob,
        snapshot: EdgeApprovalSnapshot,
    ): String = listOf(
        key.storageId,
        snapshot.requesterScope,
        snapshot.providerId,
        snapshot.capabilityId,
        snapshot.manifestHash,
        snapshot.targetOrigin.orEmpty(),
        snapshot.targetIdentity.orEmpty(),
        snapshot.networkEpoch.orEmpty(),
        snapshot.credentialRef,
        snapshot.credentialVersion,
        job.method?.uppercase().orEmpty(),
        job.canonicalActionPath,
        snapshot.paramsDigest,
    ).joinToString("|")

    /** Claim a pre-approved `queued` job ONLY after matching a valid local grant/approval BEFORE calling `/claim` (#6771). */
    private suspend fun claimAndExecuteQueued(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        scope: CoroutineScope,
    ) {
        val myPurgeGen = nodePurgeCount(key.nodeFingerprint)
        if (!gate.canAcceptNewJob || sessionRevoked) return
        if (job.cancelRequestedAt != null) return
        val preState = store.load(key)
        if (preState.corrupted) return
        if (job.jobId in preState.completedJobIds || job.jobId in preState.activeLeases || job.jobId in preState.canceledJobIds || job.jobId in preState.pendingLeaseRequests) return
        if (isClaimBlocked(key, preState, job)) return
        val requireNetwork = capabilityRequiresNetwork(job.capabilityId, job.targetOrigin)
        val pinnedBinding = networkProvider()
        val pinnedNetworkEpoch = pinnedBinding?.networkEpoch
        if (requireNetwork && (pinnedBinding == null || pinnedBinding.isLost() || pinnedNetworkEpoch.isNullOrBlank())) {
            return
        }

        // Verify local authorization & job deadline/provider BEFORE calling `/claim` (#6771/#6801/#6811).
        val preNow = nowMs()
        if (job.deadlineAt > 0L && preNow >= job.deadlineAt) return
        val expectedProviderId = activeProviderId ?: "device:${key.deviceId}"
        if (job.providerId.isNotBlank() && job.providerId != expectedProviderId && job.providerId != "device:${key.deviceId}") return
        val preSavedApproval = preState.savedApprovals[job.jobId]?.takeIf {
            savedApprovalMatchesJob(it, key, job, pinnedNetworkEpoch, requireNetwork, preNow)
        }
        val preMatchingGrant = if (preSavedApproval == null) {
            findMatchingLocalGrant(preState.localGrants.values, key, job, pinnedNetworkEpoch, requireNetwork, preNow)
        } else {
            null
        }
        if (preSavedApproval == null && preMatchingGrant == null) {
            return
        }

        val pinned = PinnedExecutionContext(
            api = api,
            partition = key,
            sessionGeneration = sessionGeneration.get(),
            nodePurgeGen = myPurgeGen,
            connectionEpoch = activeConnectionEpoch,
            binding = pinnedBinding,
            networkEpoch = pinnedNetworkEpoch,
            requireNetwork = requireNetwork,
        )

        val claimIntent = EdgePendingLeaseRequest(
            jobId = job.jobId,
            providerId = expectedProviderId,
            pairingEpoch = key.pairingEpoch,
            expectedDispatchEpoch = job.dispatchEpoch,
            kind = "claim",
            createdAt = preNow,
        )
        // Persist expected claim lease intent BEFORE sending `/claim`, rejecting concurrent/unresolved duplicate requests (#6802/#6818).
        val entered = mutex.withLock {
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock false
            val latest = store.load(key)
            if (job.jobId in latest.pendingLeaseRequests || !inFlightLeaseRequests.add(key to job.jobId)) {
                false
            } else {
                try {
                    store.update(key) { prev ->
                        prev.copy(pendingLeaseRequests = prev.pendingLeaseRequests + (job.jobId to claimIntent))
                    }
                    true
                } catch (e: Exception) {
                    inFlightLeaseRequests.remove(key to job.jobId)
                    throw e
                }
            }
        }
        if (!entered) return

        // Keep `(key to job.jobId)` in `inFlightLeaseRequests` until AFTER atomic handoff to `activeLeases`/`pendingResults` or exit (#6850).
        try {
            val reply = try {
                callEdgeControl(api, key, expectedSessionGen = pinned.sessionGeneration) {
                    api.edgeClaimJob(job.jobId, job.dispatchEpoch, pinnedNetworkEpoch)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                withContext(NonCancellable) {
                    if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withContext
                    if (isClaimExpired409(e)) {
                        handleClaimExpired409(api, key, job, claimIntent, expectedPurgeGen = myPurgeGen)
                    } else {
                        val definiteClientRejection = e is APIError.Http && e.status in 400..499
                        if (definiteClientRejection) {
                            mutex.withLock {
                                if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock
                                store.update(key) { prev ->
                                    val shouldClear = prev.pendingLeaseRequests[job.jobId] == claimIntent
                                    if (shouldClear) prev.copy(pendingLeaseRequests = prev.pendingLeaseRequests - job.jobId) else prev
                                }
                            }
                        }
                    }
                }
                return
            }
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) {
                return
            }
            // Verify outer `/claim` envelope (`ok`, `jobId`, `executionState == "accepted"`, echoed `grantId`) BEFORE trusting lease (#6798/#6801/#6811/#6820/#6900/#6920/#6943).
            // If `job.grantId` was known before `/claim`, a missing/malformed/mismatched `reply.grantId` MUST refuse execution while keeping `pendingLeaseRequests` for reconciliation (#6920).
            val replyGrantMalformed = reply.grantId != null && (reply.grantId.isBlank() || reply.grantId != reply.grantId.trim())
            val claimGrantMismatch = replyGrantMalformed || (!job.grantId.isNullOrBlank() && reply.grantId != job.grantId)
            if (!reply.ok || reply.jobId != job.jobId || reply.executionState != EdgeExecutionState.ACCEPTED.wire || claimGrantMismatch) {
                return
            }

            // Re-verify local authorization AFTER `/claim` suspension against current partition state & time (#6801/#6900).
            val effectiveJob = if (!reply.grantId.isNullOrBlank()) job.copy(grantId = reply.grantId) else job
            val state = store.load(key)
            val now = nowMs()
            val savedApproval = state.savedApprovals[job.jobId]?.takeIf {
                savedApprovalMatchesJob(it, key, effectiveJob, pinnedNetworkEpoch, requireNetwork, now)
            }
            val matchingGrant = if (savedApproval == null) {
                findMatchingLocalGrant(state.localGrants.values, key, effectiveJob, pinnedNetworkEpoch, requireNetwork, now)
            } else {
                null
            }
            val saved = savedApproval ?: matchingGrant?.let { g ->
                EdgeSavedApproval(
                    jobId = job.jobId,
                    paramsDigest = job.paramsDigest,
                    snapshot = EdgeApprovalSnapshot(
                        requesterScope = g.requesterScope,
                        providerId = g.providerId.ifBlank { job.providerId.ifBlank { activeProviderId ?: "device:${key.deviceId}" } },
                        pairingEpoch = key.pairingEpoch,
                        capabilityId = g.capabilityId,
                        manifestHash = g.manifestHash,
                        targetOrigin = g.targetOrigin,
                        targetIdentity = g.targetIdentity,
                        networkEpoch = g.networkEpoch,
                        paramsDigest = g.paramsDigest.ifBlank { job.paramsDigest },
                        credentialRef = g.credentialRef,
                        credentialVersion = g.credentialVersion,
                        allowApprovedPrivate = if (g.allowApprovedPrivate) true else null,
                        expiresAt = minOf(g.expiresAt, if (job.deadlineAt > 0L) job.deadlineAt else g.expiresAt),
                    ),
                    approvedAt = now,
                )
            } ?: EdgeSavedApproval(
                jobId = job.jobId,
                paramsDigest = job.paramsDigest,
                snapshot = EdgeApprovalSnapshot(
                    requesterScope = job.requesterScope,
                    providerId = job.providerId.ifBlank { activeProviderId ?: "device:${key.deviceId}" },
                    pairingEpoch = key.pairingEpoch,
                    capabilityId = job.capabilityId,
                    manifestHash = job.manifestHash,
                    targetOrigin = job.targetOrigin,
                    targetIdentity = null,
                    networkEpoch = pinnedNetworkEpoch,
                    paramsDigest = job.paramsDigest,
                    credentialRef = job.credentialRef.ifBlank { "none" },
                    credentialVersion = job.credentialVersion.ifBlank { "none" },
                    expiresAt = job.deadlineAt,
                ),
                approvedAt = now,
            )
            // `/claim` keeps the queued job's exact dispatchEpoch (#6673/#6737/#6742/#6771).
            runCatching {
                launchVerifiedLease(
                    pinned = pinned,
                    job = job,
                    saved = saved,
                    lease = reply.lease,
                    expectedDispatchEpoch = job.dispatchEpoch,
                    isAutoClaim = true,
                    hasLocalAuthorization = savedApproval != null || matchingGrant != null,
                    scope = scope,
                )
            }
        } finally {
            withContext(NonCancellable) {
                mutex.withLock { inFlightLeaseRequests.remove(key to job.jobId) }
            }
        }
    }

    /** Verify a persisted per-job approval snapshot against expiry, registered provider, network, scope, HTTPS pin, credentials, and digest (#6801/#6811). */
    private fun savedApprovalMatchesJob(
        saved: EdgeSavedApproval,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        pinnedNetworkEpoch: String?,
        requireNetwork: Boolean,
        now: Long,
    ): Boolean {
        val snap = saved.snapshot
        val expectedProviderId = activeProviderId ?: "device:${key.deviceId}"
        if (saved.jobId != job.jobId) return false
        if (snap.expiresAt <= 0L || now >= snap.expiresAt) return false
        if (job.deadlineAt > 0L && now >= job.deadlineAt) return false
        if (saved.paramsDigest.isBlank() || saved.paramsDigest != job.paramsDigest || snap.paramsDigest != job.paramsDigest) return false
        if (snap.requesterScope != job.requesterScope) return false
        // Require non-blank provider matching the currently registered provider AND the job's provider (#6811).
        if (snap.providerId.isBlank() || snap.providerId != expectedProviderId) return false
        if (job.providerId.isNotBlank() && job.providerId != expectedProviderId) return false
        if (snap.pairingEpoch != key.pairingEpoch) return false
        if (snap.capabilityId != job.capabilityId) return false
        if (snap.manifestHash != job.manifestHash) return false
        if (snap.targetOrigin != job.targetOrigin) return false
        val jobCredRef = job.credentialRef.ifBlank { "none" }
        val jobCredVer = job.credentialVersion.ifBlank { "none" }
        if (snap.credentialRef != jobCredRef || snap.credentialVersion != jobCredVer) return false
        if (requireNetwork) {
            if (snap.networkEpoch.isNullOrBlank() || pinnedNetworkEpoch.isNullOrBlank() || snap.networkEpoch != pinnedNetworkEpoch) {
                return false
            }
            if (snap.targetOrigin?.startsWith("https://") == true) {
                if (snap.targetIdentity.isNullOrBlank() || !snap.targetIdentity.startsWith("tls_sha256:")) return false
                if (!job.targetIdentity.isNullOrBlank() && !EdgeCanonicalJson.digestEquals(snap.targetIdentity, job.targetIdentity)) {
                    return false
                }
            }
        }
        return true
    }

    /** Exact 1:1 mirror of Daemon `policy.ts:grantMatchesSnapshot` (§2.2, #6635, #6771, #6889/#6890). */
    private fun findMatchingLocalGrant(
        grants: Collection<EdgeLocalGrant>,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        pinnedNetworkEpoch: String?,
        requireNetwork: Boolean,
        now: Long,
    ): EdgeLocalGrant? {
        // When server echoes an explicit matched `grantId`, resolve ONLY that exact untrimmed local grant (#6889/#6890/#6943).
        if (job.grantId != null) {
            if (job.grantId.isBlank() || job.grantId != job.grantId.trim()) return null
            val exact = grants.firstOrNull { it.grantId == job.grantId } ?: return null
            return exact.takeIf { grantMatchesJob(it, key, job, pinnedNetworkEpoch, requireNetwork, now) }
        }
        val matches = grants.filter { grantMatchesJob(it, key, job, pinnedNetworkEpoch, requireNetwork, now) }
        if (matches.isEmpty()) return null
        // Fail closed when multiple historical local grants match with conflicting permissions (e.g. allowApprovedPrivate; #6890).
        if (matches.size > 1) {
            val distinctPrivate = matches.map { it.allowApprovedPrivate }.distinct()
            val distinctRisk = matches.map { it.effectiveRisk }.distinct()
            val distinctPin = matches.map { it.targetIdentity }.distinct()
            if (distinctPrivate.size > 1 || distinctRisk.size > 1 || distinctPin.size > 1) {
                return null
            }
        }
        return matches.maxByOrNull { it.expiresAt }
    }

    private fun grantMatchesJob(
        g: EdgeLocalGrant,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        pinnedNetworkEpoch: String?,
        requireNetwork: Boolean,
        now: Long,
    ): Boolean {
        val jobCredRef = job.credentialRef.ifBlank { "none" }
        val jobCredVer = job.credentialVersion.ifBlank { "none" }
        val jobMethod = job.method?.uppercase()
        if (now >= g.expiresAt) return false
        if (g.requesterScope != job.requesterScope) return false
        if (g.providerId.isNotBlank() && job.providerId.isNotBlank() && g.providerId != job.providerId) return false
        if (g.pairingEpoch.isNotBlank() && g.pairingEpoch != key.pairingEpoch) return false
        if (g.capabilityId != job.capabilityId) return false
        if (g.manifestHash != job.manifestHash) return false
        if (EdgeRiskLevel.fromWire(g.effectiveRisk).rank < job.risk.rank) return false

        // Pure observation without target or credentials (e.g. `mobile.net.path`).
        if (job.risk == EdgeRiskLevel.OBSERVE && job.targetOrigin == null && jobCredRef == "none") {
            return g.credentialRef == "none" && g.targetOrigin == null
        }

        // Non-HTTPS raw L4 / host_port primitives and plaintext http:// targets NEVER qualify for persistent grant reuse (§1.3).
        if (job.capabilityId in EdgeCapabilities.NON_GRANTABLE_CAPABILITIES) return false
        if (job.targetOrigin?.startsWith("http://") == true) return false
        if (jobCredRef != "none" && (g.targetIdentity.isNullOrBlank() || !g.targetIdentity.startsWith("tls_sha256:"))) {
            return false
        }

        if (requireNetwork) {
            if (g.networkEpoch.isNullOrBlank() || pinnedNetworkEpoch.isNullOrBlank() || g.networkEpoch != pinnedNetworkEpoch) {
                return false
            }
            if (g.targetIdentity.isNullOrBlank() || !g.targetIdentity.startsWith("tls_sha256:")) {
                return false
            }
            if (job.targetIdentity.isNullOrBlank() || !EdgeCanonicalJson.digestEquals(g.targetIdentity, job.targetIdentity)) {
                return false
            }
        } else if (g.targetOrigin != null) {
            return false
        }

        if (g.targetOrigin != job.targetOrigin) return false
        if (g.credentialRef != jobCredRef) return false
        if (g.credentialVersion != jobCredVer) return false
        if (jobMethod != null || g.method != null) {
            if (jobMethod != g.method?.uppercase()) return false
        }
        // Exact canonical action path & exact paramsDigest match — NEVER `startsWith` or wildcard (#6771).
        if (g.canonicalActionPath.isBlank() || g.canonicalActionPath != job.canonicalActionPath) return false
        if (g.paramsDigest.isBlank() || g.paramsDigest != job.paramsDigest) return false
        return true
    }

    private fun claimBlockKey(jobId: String, dispatchEpoch: Int, grantId: String?): String =
        "$jobId|$dispatchEpoch|${grantId.orEmpty()}"

    private fun isClaimBlocked(key: EdgePartitionKey, state: EdgePartitionState, job: EdgePendingJob): Boolean {
        val blockKey = claimBlockKey(job.jobId, job.dispatchEpoch, job.grantId)
        return blockKey in state.blockedClaimKeys || synchronized(memoryBlockedClaimKeys) { (key to blockKey) in memoryBlockedClaimKeys }
    }

    private fun isClaimExpired409(error: Exception): Boolean {
        if (error !is APIError.Http || error.status != 409) return false
        val code = error.code?.trim()?.lowercase()
        val msg = error.message?.trim()?.lowercase()
        return code == EdgeErrorCode.EDGE_EXPIRED.wire || msg == EdgeErrorCode.EDGE_EXPIRED.wire
    }

    /**
     * Authoritatively closes out a queued job whose `/claim` returned `409 edge_expired` (#6919/#6952):
     * 1) Immediately suppresses repeat auto-claims in memory (`memoryBlockedClaimKeys`) and on disk (`blockedClaimKeys`)
     *    for `(jobId, dispatchEpoch, grantId)` even if storage save transiently fails (#6943).
     * 2) Fetches `/pending` and verifies partition + freshness (`pairingEpoch == key.pairingEpoch && cursor >= localCursor`).
     * 3) If `/pending` failed, belonged to another partition, or was stale — OR confirmed a lease was already issued —
     *    PRESERVES `pendingLeaseRequests` (marking `pendingExpiredGrantId`) so subsequent authoritative reconciliation
     *    either reports `interrupted` (when duplicate `/claim` had already issued a lease) or prunes the expired grant
     *    only after confirming no lease was issued (#6952).
     * 4) Only when an authoritative fresh `/pending` confirms no lease was issued on this epoch do we clear
     *    `pendingLeaseRequests` and prune the expired local grant immediately.
     */
    private suspend fun handleClaimExpired409(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        job: EdgePendingJob,
        intent: EdgePendingLeaseRequest,
        expectedPurgeGen: Long = nodePurgeCount(key.nodeFingerprint),
    ) {
        if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return
        val blockKey = claimBlockKey(job.jobId, job.dispatchEpoch, job.grantId)
        val expiredGrantId = job.grantId?.takeIf { it.isNotBlank() && it == it.trim() }
        synchronized(memoryBlockedClaimKeys) { memoryBlockedClaimKeys.add(key to blockKey) }

        // Persist `blockedClaimKeys` + marked `pendingLeaseRequests` BEFORE calling `/pending` so a cold crash while
        // `/pending` is in flight NEVER forgets 409 suppression or loses recovery evidence (#6965).
        val markedIntent = intent.copy(
            pendingExpiredGrantId = expiredGrantId,
            pendingExpiredBlockKey = blockKey,
        )
        runCatching {
            mutex.withLock {
                if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return@withLock
                store.update(key) { prev ->
                    val nextIntents = if (prev.pendingLeaseRequests[job.jobId] == intent) {
                        prev.pendingLeaseRequests + (job.jobId to markedIntent)
                    } else {
                        prev.pendingLeaseRequests
                    }
                    prev.copy(
                        pendingJobs = prev.pendingJobs - job.jobId,
                        savedApprovals = prev.savedApprovals - job.jobId,
                        pendingLeaseRequests = nextIntents,
                        blockedClaimKeys = prev.blockedClaimKeys + blockKey,
                    )
                }
            }
        }
        publish()
        if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return

        val pre409SessionGen = sessionGeneration.get()
        val authoritative = runCatching {
            callEdgeControl(api, key, expectedSessionGen = pre409SessionGen) {
                api.edgePendingJobs()
            }
        }.getOrNull()
        if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return
        if (authoritative != null && authoritative.pairingEpoch.isNotBlank() && authoritative.pairingEpoch != key.pairingEpoch) {
            freezeOnPairingEpochChange(
                api = api,
                expectedKey = key,
                expectedSessionGen = pre409SessionGen,
                observedPairingEpoch = authoritative.pairingEpoch,
            )
            return
        }
        val currentState = runCatching { store.load(key) }.getOrNull()
        val snapshotValid = authoritative != null &&
            currentState != null &&
            !currentState.corrupted &&
            authoritative.pairingEpoch.isNotBlank() &&
            authoritative.pairingEpoch == key.pairingEpoch &&
            authoritative.cursor >= currentState.cursor &&
            !sessionRevoked &&
            activePartition == key
        if (!snapshotValid) return

        val serverRow = authoritative.jobs.firstOrNull { it.jobId == job.jobId }
        val leaseAlreadyIssued = serverRow != null && (
            serverRow.execLeaseIssued ||
                serverRow.state in setOf(EdgeExecutionState.ACCEPTED, EdgeExecutionState.RUNNING, EdgeExecutionState.RECONCILING)
            )

        runCatching {
            mutex.withLock {
                if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return@withLock
                store.update(key) { prev ->
                    val mergedBlocked = prev.blockedClaimKeys + blockKey
                    val currentIntent = prev.pendingLeaseRequests[job.jobId]
                    val matchesOurIntent = currentIntent == markedIntent || currentIntent == intent
                    if (leaseAlreadyIssued) {
                        // Confirmed lease was already issued on this epoch: keep intent for `interrupted` reconciliation and do NOT prune grant (#6952).
                        val updatedIntent = if (matchesOurIntent) {
                            intent.copy(pendingExpiredGrantId = null, pendingExpiredBlockKey = blockKey)
                        } else {
                            currentIntent
                        }
                        val nextIntents = if (updatedIntent != null) {
                            prev.pendingLeaseRequests + (job.jobId to updatedIntent)
                        } else {
                            prev.pendingLeaseRequests
                        }
                        prev.copy(
                            pendingJobs = prev.pendingJobs - job.jobId,
                            savedApprovals = prev.savedApprovals - job.jobId,
                            pendingLeaseRequests = nextIntents,
                            blockedClaimKeys = mergedBlocked,
                        )
                    } else {
                        // Authoritative fresh `/pending` confirmed no lease was issued on this epoch: clear intent and prune expired grant (#6919/#6952).
                        prev.copy(
                            pendingJobs = prev.pendingJobs - job.jobId,
                            savedApprovals = prev.savedApprovals - job.jobId,
                            pendingLeaseRequests = if (matchesOurIntent) prev.pendingLeaseRequests - job.jobId else prev.pendingLeaseRequests,
                            localGrants = if (expiredGrantId != null) prev.localGrants - expiredGrantId else prev.localGrants,
                            blockedClaimKeys = mergedBlocked,
                        )
                    }
                }
            }
        }
        publish()
    }

    private suspend fun launchVerifiedLease(
        pinned: PinnedExecutionContext,
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        expectedDispatchEpoch: Int,
        isAutoClaim: Boolean,
        hasLocalAuthorization: Boolean,
        scope: CoroutineScope,
    ) {
        val api = pinned.api
        val key = pinned.partition
        if (nodePurgeCount(key.nodeFingerprint) != pinned.nodePurgeGen) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten before lease launch")
        }
        val current = store.load(key)
        if (current.corrupted) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "edge partition storage corrupted")
        }
        if (job.jobId in current.completedJobIds || job.jobId in current.activeLeases) return

        val effectiveDeadlineMs = effectiveDeadline(lease, job, saved.snapshot)
        // Re-verify gate, foreground+dual-unlock, partition, sessionGeneration, connectionEpoch, pinned network,
        // local grant authorization (#6742), lease.networkEpoch (#6736/#6737), cancellation, and canonicalParamsJson (#6699/#6700).
        val canonicalParams: JsonObject = try {
            verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = true)
            if (isAutoClaim && !hasLocalAuthorization) {
                throw EdgeException(EdgeErrorCode.EDGE_DENIED, "no matching unexpired local grant or approval for queued job")
            }
            if (pinned.requireNetwork) {
                val echoed = lease.networkEpoch?.takeIf { it.isNotBlank() }
                if (isAutoClaim) {
                    // Auto-claimed network jobs MUST echo matching lease.networkEpoch (old protocol without evidence refuses auto-exec; #6737).
                    if (echoed == null || echoed != pinned.networkEpoch) {
                        throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "claim lease networkEpoch missing or mismatched")
                    }
                } else if (echoed != null && echoed != pinned.networkEpoch) {
                    throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "approval lease networkEpoch mismatched")
                }
            }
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
            if (nodePurgeCount(key.nodeFingerprint) != pinned.nodePurgeGen) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten before lease failure report")
            }
            val req = EdgeResultRequest(
                dispatchEpoch = lease.dispatchEpoch,
                state = "failed",
                errorCode = e.code.wire,
            )
            submitAndPersistResult(api, key, job.jobId, req, expectedPurgeGen = pinned.nodePurgeGen)
            throw e
        }

        val leaseRecord = EdgeActiveLeaseRecord(
            jobId = job.jobId,
            dispatchEpoch = lease.dispatchEpoch,
            leaseExpiresAt = lease.leaseExpiresAt,
            startedAt = nowMs(),
        )
        // Atomic handoff: `pendingLeaseRequests` -> `activeLeases` in ONE `store.update` (zero crash gap; #6820).
        val handedOff = mutex.withLock {
            if (nodePurgeCount(key.nodeFingerprint) != pinned.nodePurgeGen) return@withLock false
            store.update(key) { prev ->
                prev.copy(
                    pendingJobs = prev.pendingJobs - job.jobId,
                    pendingLeaseRequests = prev.pendingLeaseRequests - job.jobId,
                    activeLeases = prev.activeLeases + (job.jobId to leaseRecord),
                )
            }
            true
        }
        if (!handedOff) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "node forgotten before lease handoff")
        }
        publish()

        val execJob = scope.launch(start = CoroutineStart.LAZY) {
            executeJobWithLease(pinned, job, saved.snapshot, lease, canonicalParams)
        }
        val cancelOnGateClose = pinned.autoApproved || job.capabilityId in EdgeCapabilities.NON_GRANTABLE_CAPABILITIES
        val cancelImmediately = mutex.withLock {
            val staleAuto = cancelOnGateClose && (!gate.canAcceptNewJob || gateGeneration.get() != pinned.gateGeneration)
            val staleSession = sessionRevoked ||
                sessionGeneration.get() != pinned.sessionGeneration ||
                nodePurgeCount(key.nodeFingerprint) != pinned.nodePurgeGen
            if (staleAuto || staleSession) {
                true
            } else {
                runningJobs[key to job.jobId] = execJob
                if (cancelOnGateClose) {
                    autoApprovedRunningKeys.add(key to job.jobId)
                }
                false
            }
        }
        if (cancelImmediately) {
            execJob.cancel()
            val req = EdgeResultRequest(
                dispatchEpoch = lease.dispatchEpoch,
                state = "failed",
                errorCode = EdgeErrorCode.EDGE_DENIED.wire,
            )
            submitAndPersistResult(api, key, job.jobId, req, expectedPurgeGen = pinned.nodePurgeGen)
            publish()
            return
        }
        execJob.start()
        publish()
    }

    /**
     * Re-check every execution precondition: enabled, dual-unlock (+ foreground when starting new work),
     * same active partition & connectionEpoch, not canceled, not expired, and pinned network still alive on exact epoch.
     */
    private fun verifyPinnedPreconditions(
        pinned: PinnedExecutionContext,
        jobId: String,
        capabilityId: String,
        deadlineMs: Long,
        requireForeground: Boolean,
    ) {
        val g = gate
        if (!g.enabled) {
            throw EdgeException(EdgeErrorCode.EDGE_DISABLED, "edge disabled before execution")
        }
        if (!g.isDeviceUnlocked || !g.isAppUnlocked) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "device or app locked before execution")
        }
        if ((requireForeground || pinned.autoApproved || capabilityId in EdgeCapabilities.NON_GRANTABLE_CAPABILITIES) && !g.isForeground) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "app left foreground before execution")
        }
        if ((pinned.autoApproved || capabilityId in EdgeCapabilities.NON_GRANTABLE_CAPABILITIES) && gateGeneration.get() != pinned.gateGeneration) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "gate closed during foreground-bound job")
        }
        val (pathAvail, localAvail) = availabilityProvider()
        val capAvail = if (capabilityId == EdgeCapabilities.MOBILE_NET_PATH) pathAvail else localAvail
        if (capAvail.status != EdgeRuntimeStatus.AVAILABLE.wire) {
            val code = if (capAvail.reason == "permission_denied") {
                EdgeErrorCode.EDGE_PERMISSION_DENIED
            } else {
                EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE
            }
            throw EdgeException(code, "capability runtime availability is ${capAvail.status}")
        }
        if (sessionRevoked || sessionGeneration.get() != pinned.sessionGeneration) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "session revoked or invalidated")
        }
        if (activeApi !== pinned.api || activePartition != pinned.partition) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "active Mac or partition changed")
        }
        if (pinned.connectionEpoch != null && activeConnectionEpoch != pinned.connectionEpoch) {
            throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "active connectionEpoch changed")
        }
        val st = store.load(pinned.partition)
        if (st.corrupted) {
            throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "edge partition corrupted")
        }
        if (jobId in st.canceledJobIds) {
            throw EdgeException(EdgeErrorCode.EDGE_DENIED, "job canceled before execution")
        }
        if (nowMs() >= deadlineMs) {
            throw EdgeException(EdgeErrorCode.EDGE_EXPIRED, "lease or job deadline expired")
        }
        if (pinned.requireNetwork) {
            val b = pinned.binding
            if (b == null || b.isLost()) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "pinned network lost")
            }
            val currentNet = networkProvider()?.networkEpoch
            if (pinned.networkEpoch.isNullOrBlank() || b.networkEpoch != pinned.networkEpoch || currentNet != pinned.networkEpoch) {
                throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "networkEpoch changed since approval/claim")
            }
        }
    }

    /**
     * Private LAN destinations are permitted ONLY when explicitly approved (`allowApprovedPrivate == true`) or when the
     * user-approved target origin itself names an explicit private LAN IP literal / `.local` host — NEVER allowing a
     * public domain name to DNS-rebind into RFC1918 / ULA private space (U2, §2.3).
     */
    private fun allowPrivateForTarget(targetOrigin: String?, explicitlyApproved: Boolean): Boolean {
        if (explicitlyApproved) return true
        if (targetOrigin.isNullOrBlank()) return false
        val host = runCatching { EdgeSsrfGuard.parseStructuredTarget(targetOrigin, "/", allowHttp = true).hostname }.getOrNull()
            ?: runCatching { EdgeSsrfGuard.parseHostPortTarget(targetOrigin).hostname }.getOrNull()
            ?: return false
        if (host.endsWith(".local")) return true
        val norm = EdgeSsrfGuard.normalizeIp(host) ?: return false
        return EdgeSsrfGuard.classifyIp(norm.ip, emptySet()) == EdgeSsrfGuard.IpClass.PRIVATE_LAN
    }

    /** Earliest expiry across lease, job deadline, and local approval/grant snapshot so expired grants NEVER run (#6801). */
    private fun effectiveDeadline(lease: EdgeExecLease, job: EdgePendingJob, snapshot: EdgeApprovalSnapshot): Long =
        listOfNotNull(
            lease.leaseExpiresAt.takeIf { it > 0L },
            job.deadlineAt.takeIf { it > 0L },
            snapshot.expiresAt.takeIf { it > 0L },
        ).minOrNull() ?: lease.leaseExpiresAt

    private suspend fun executeJobWithLease(
        pinned: PinnedExecutionContext,
        job: EdgePendingJob,
        snapshot: EdgeApprovalSnapshot,
        lease: EdgeExecLease,
        params: JsonObject,
    ) {
        val api = pinned.api
        val key = pinned.partition
        val effectiveDeadlineMs = effectiveDeadline(lease, job, snapshot)
        suspend fun step(s: EdgeProgressStep) {
            try {
                callEdgeControl(
                    api = api,
                    key = key,
                    expectedSessionGen = pinned.sessionGeneration,
                    excludeJobId = job.jobId,
                ) {
                    api.edgeReportProgress(job.jobId, lease.dispatchEpoch, s)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: APIError.Unauthorized) {
                if (s != EdgeProgressStep.UPLOADING) {
                    throw EdgeException(EdgeErrorCode.EDGE_UNAUTHORIZED, "edge unauthorized during ${s.wire}")
                }
            } catch (e: APIError.Http) {
                when (e.status) {
                    403 -> {
                        if (s != EdgeProgressStep.UPLOADING) {
                            val code = extractEdgeErrorCode(e) ?: EdgeErrorCode.EDGE_DISABLED
                            throw EdgeException(code, "edge disabled/forbidden during ${s.wire}")
                        }
                    }
                    404, 409 -> {
                        if (s != EdgeProgressStep.UPLOADING) {
                            val code = extractEdgeErrorCode(e) ?: EdgeErrorCode.EDGE_STALE_EPOCH
                            throw EdgeException(code, "edge progress rejected (${e.status}) during ${s.wire}")
                        }
                    }
                    else -> {
                        // Transient 5xx / non-fatal HTTP errors do not block field execution (#6974).
                    }
                }
            } catch (_: Exception) {
                // Transient transport/network errors on control-plane progress do not block field execution (#6974).
            }
        }
        val reportStepSync: (EdgeProgressStep) -> Unit = { _ -> /* steps reported at key boundaries below */ }

        // Guarded credential provider re-verifies all preconditions right before deferred unseal (#6700/#6801).
        val guardedCredentials: EdgeFieldCredentialProvider? = credentialProvider?.let { delegate ->
            object : EdgeFieldCredentialProvider {
                override fun versionOf(credentialRef: String): String? = delegate.versionOf(credentialRef)
                override fun revealAfterVerify(credentialRef: String, expectedVersion: String): EdgeFieldCredentialProvider.RevealedSecret {
                    verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = false)
                    return delegate.revealAfterVerify(credentialRef, expectedVersion)
                }
            }
        }

        // Only trust local approval/grant `snapshot.allowApprovedPrivate` (NEVER remote `job.allowApprovedPrivate`; #6804).
        val allowPrivate = allowPrivateForTarget(snapshot.targetOrigin, explicitlyApproved = snapshot.allowApprovedPrivate == true)
        var fieldIoEntered = false
        val activityCommandSummary = EdgeActivityCommandSummary.build(
            capabilityId = job.capabilityId,
            targetOrigin = snapshot.targetOrigin ?: job.targetOrigin,
            method = stringParam(params, "method") ?: job.method,
            relativePath = stringParam(params, "path"),
            params = params,
            validated = true,
        )
        var activityFinished = false
        fun emitActivityFinished(outcome: EdgeActivityOutcome, errorCode: String? = null) {
            if (activityFinished) return
            activityFinished = true
            runCatching {
                onActivityEvent(
                    EdgeActivityEvent.Finished(
                        jobId = job.jobId,
                        capabilityId = job.capabilityId,
                        outcome = outcome,
                        errorCode = errorCode,
                        atMs = nowMs(),
                        nodeFingerprint = key.nodeFingerprint,
                        pairingEpoch = key.pairingEpoch,
                        commandSummary = activityCommandSummary,
                    ),
                )
            }
        }
        runCatching {
            onActivityEvent(
                EdgeActivityEvent.Started(
                    jobId = job.jobId,
                    capabilityId = job.capabilityId,
                    atMs = nowMs(),
                    nodeFingerprint = key.nodeFingerprint,
                    pairingEpoch = key.pairingEpoch,
                    commandSummary = activityCommandSummary,
                ),
            )
        }

        try {
            assertCredentialAllowedForCapability(job.capabilityId, job.credentialRef, job.credentialVersion)
            assertCredentialAllowedForCapability(job.capabilityId, snapshot.credentialRef, snapshot.credentialVersion)
            verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = false)
            step(EdgeProgressStep.STARTED)
            verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = false)
            step(EdgeProgressStep.EXECUTING)
            // Mandatory check AFTER all suspension points and IMMEDIATELY BEFORE field I/O (DNS/TCP/TLS/HTTP; #6700/#6801).
            verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = false)

            // Strictly use the PINNED binding (NEVER fall back to a new default network!).
            val binding = pinned.binding
                ?: throw EdgeException(EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE, "no pinned network binding")

            val resultPair: Pair<JsonObject, EdgeTargetReachableReport?> = withContext(ioDispatcher) {
                verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = false)
                fieldIoEntered = true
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
                        val timeoutSec = (params["timeoutSec"] as? kotlinx.serialization.json.JsonPrimitive)?.doubleOrNull?.toInt()?.coerceIn(1, 30) ?: 15
                        val diag = EdgeFieldTransport.executeNetDiag(
                            targetOrigin = origin,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = allowPrivate,
                                allowHttp = true,
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            timeoutMs = timeoutSec * 1000,
                            deadlineMs = effectiveDeadlineMs,
                            expectedTlsIdentity = snapshot.targetIdentity,
                            nowMs = nowMs,
                            onStep = reportStepSync,
                            customTls = customTls,
                        )
                        diag.toJson() to EdgeTargetReachableReport(origin = origin, status = "reachable", networkEpoch = pinned.networkEpoch)
                    }
                    EdgeCapabilities.MOBILE_NET_HTTP -> {
                        val origin = snapshot.targetOrigin
                            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "mobile.net.http requires targetOrigin")
                        val method = stringParam(params, "method") ?: "GET"
                        val path = stringParam(params, "path") ?: "/"
                        // Safe header extraction: ignore non-string / null entries rather than crashing (U5).
                        val headersMap = (params["headers"] as? JsonObject)?.entries?.mapNotNull { (k, v) ->
                            val str = (v as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content ?: return@mapNotNull null
                            k to str
                        }?.toMap() ?: emptyMap()
                        val body = stringParam(params, "body")
                        val authScheme = stringParam(params, "authScheme")
                        val httpRes = EdgeFieldTransport.executeNetHttp(
                            targetOrigin = origin,
                            method = method,
                            relativePath = path,
                            headers = headersMap,
                            body = body,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = allowPrivate,
                                allowHttp = snapshot.credentialRef == "none" && origin.startsWith("http://"),
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            expectedTlsIdentity = snapshot.targetIdentity,
                            credentialRef = snapshot.credentialRef,
                            expectedCredentialVersion = snapshot.credentialVersion,
                            authScheme = authScheme,
                            credentialProvider = guardedCredentials,
                            maxRequestBytes = 65536,
                            maxResponseBytes = EdgeConstants.MAX_EDGE_RESULT_BYTES,
                            timeoutMs = 30_000,
                            deadlineMs = effectiveDeadlineMs,
                            nowMs = nowMs,
                            onStep = reportStepSync,
                            verifyBeforeSend = {
                                verifyPinnedPreconditions(pinned, job.jobId, job.capabilityId, effectiveDeadlineMs, requireForeground = false)
                            },
                            customTls = customTls,
                        )
                        httpRes.toJson() to EdgeTargetReachableReport(origin = origin, status = "reachable", networkEpoch = pinned.networkEpoch)
                    }
                    EdgeCapabilities.MOBILE_NET_TCP_BATCH -> {
                        val batchPublicAllowed = allowPublicEgressProvider()
                        val batchPublicEpoch = publicEgressEpochProvider()
                        val batchRes = EdgeNetPrimitives.executeTcpBatch(
                            params = params,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = true,
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            deadlineMs = effectiveDeadlineMs,
                            nowMs = nowMs,
                            ioDispatcher = ioDispatcher,
                            customTls = customTls,
                            allowPublicTargets = batchPublicAllowed,
                            publicEgressAuthorized = {
                                batchPublicAllowed &&
                                    allowPublicEgressProvider() &&
                                    publicEgressEpochProvider() == batchPublicEpoch
                            },
                            registerPublicEgressCancelable = { cancel ->
                                registerPublicEgressCancelable(batchPublicAllowed, batchPublicEpoch, cancel)
                            },
                        )
                        batchRes to null
                    }
                    EdgeCapabilities.MOBILE_NET_TCP -> {
                        val hostPort = snapshot.targetOrigin
                            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "mobile.net.tcp requires host_port targetOrigin")
                        val tcpRes = EdgeNetPrimitives.executeNetTcp(
                            targetHostPort = hostPort,
                            params = params,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = allowPrivate,
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            deadlineMs = effectiveDeadlineMs,
                            nowMs = nowMs,
                            ioDispatcher = ioDispatcher,
                            customTls = customTls,
                        )
                        tcpRes to null
                    }
                    EdgeCapabilities.MOBILE_NET_DNS -> {
                        val dnsRes = EdgeNetPrimitives.executeNetDns(
                            params = params,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = allowPrivate || snapshot.allowApprovedPrivate != false,
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            deadlineMs = effectiveDeadlineMs,
                            nowMs = nowMs,
                            ioDispatcher = ioDispatcher,
                        )
                        dnsRes to null
                    }
                    EdgeCapabilities.MOBILE_NET_UDP -> {
                        val hostPort = snapshot.targetOrigin
                            ?: throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "mobile.net.udp requires host_port targetOrigin")
                        val udpRes = EdgeNetPrimitives.executeNetUdp(
                            targetHostPort = hostPort,
                            params = params,
                            binding = binding,
                            policy = EdgeSsrfGuard.Policy(
                                forbiddenPorts = forbiddenPortsProvider(),
                                allowApprovedPrivate = allowPrivate,
                                localInterfaceIps = binding.localInterfaceIps(),
                                testAllowLoopbackHosts = testAllowLoopbackHosts,
                            ),
                            deadlineMs = effectiveDeadlineMs,
                            nowMs = nowMs,
                            ioDispatcher = ioDispatcher,
                        )
                        udpRes to null
                    }
                    else -> throw EdgeException(EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE, "unsupported mobile capability")
                }
            }

            // Enforce final serialized JSON UTF-8 size <= 512 KiB BEFORE queuing/uploading (#6711).
            val serializedSize = EdgeCanonicalJson.stringify(resultPair.first).toByteArray(Charsets.UTF_8).size
            if (serializedSize > EdgeConstants.MAX_EDGE_RESULT_BYTES) {
                throw EdgeException(
                    EdgeErrorCode.EDGE_WITHHELD,
                    "serialized result exceeds 512 KiB limit",
                    responseReceived = true,
                    requestSent = true,
                )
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
                expectedPurgeGen = pinned.nodePurgeGen,
            )
            emitActivityFinished(EdgeActivityOutcome.SUCCEEDED)
        } catch (e: CancellationException) {
            if (nodePurgeCount(key.nodeFingerprint) == pinned.nodePurgeGen) {
                val isCanceled = job.jobId in store.load(key).canceledJobIds
                val isWrite = job.risk == EdgeRiskLevel.MUTATING ||
                    (job.capabilityId == EdgeCapabilities.MOBILE_NET_HTTP && job.method?.uppercase() !in setOf("GET", "HEAD"))
                if (isCanceled) {
                    emitActivityFinished(EdgeActivityOutcome.CANCELED, EdgeErrorCode.EDGE_DENIED.wire)
                    withContext(NonCancellable) {
                        submitAndPersistResult(
                            api,
                            key,
                            job.jobId,
                            EdgeResultRequest(
                                lease.dispatchEpoch,
                                if (isWrite) "unknown" else "canceled",
                                errorCode = EdgeErrorCode.EDGE_DENIED.wire,
                            ),
                            expectedPurgeGen = pinned.nodePurgeGen,
                        )
                    }
                } else if ((pinned.autoApproved || job.capabilityId in EdgeCapabilities.NON_GRANTABLE_CAPABILITIES) && gateGeneration.get() != pinned.gateGeneration) {
                    emitActivityFinished(EdgeActivityOutcome.CANCELED, EdgeErrorCode.EDGE_DENIED.wire)
                    withContext(NonCancellable) {
                        submitAndPersistResult(
                            api,
                            key,
                            job.jobId,
                            EdgeResultRequest(
                                lease.dispatchEpoch,
                                if (fieldIoEntered && isWrite) "unknown" else "failed",
                                errorCode = EdgeErrorCode.EDGE_DENIED.wire,
                            ),
                            expectedPurgeGen = pinned.nodePurgeGen,
                        )
                    }
                }
            }
            emitActivityFinished(EdgeActivityOutcome.CANCELED)
            throw e
        } catch (e: EdgeException) {
            if (nodePurgeCount(key.nodeFingerprint) != pinned.nodePurgeGen) {
                emitActivityFinished(EdgeActivityOutcome.CANCELED)
                return
            }
            val isCanceled = job.jobId in store.load(key).canceledJobIds
            val isWrite = job.risk == EdgeRiskLevel.MUTATING ||
                (job.capabilityId == EdgeCapabilities.MOBILE_NET_HTTP && job.method?.uppercase() !in setOf("GET", "HEAD"))
            val finalState = when {
                isWrite && (e.requestSent || e.responseReceived) -> "unknown"
                e.responseReceived && e.code == EdgeErrorCode.EDGE_WITHHELD -> "unknown"
                isCanceled -> "canceled"
                else -> "failed"
            }
            emitActivityFinished(
                outcome = EdgeActivityPillController.classifyOutcome(finalState, e.code.wire),
                errorCode = e.code.wire,
            )
            // Report `unreachable` ONLY when bound field network is still alive (!isLost) and DNS/TCP/TLS/HTTP failed (#6742).
            val unreachableReport = if (
                pinned.requireNetwork &&
                snapshot.targetOrigin != null &&
                e.targetUnreachable &&
                !e.responseReceived &&
                pinned.binding?.isLost() == false
            ) {
                EdgeTargetReachableReport(origin = snapshot.targetOrigin, status = "unreachable", networkEpoch = pinned.networkEpoch)
            } else {
                null
            }
            submitAndPersistResult(
                api,
                key,
                job.jobId,
                EdgeResultRequest(
                    dispatchEpoch = lease.dispatchEpoch,
                    state = finalState,
                    errorCode = e.code.wire,
                    targetReachable = unreachableReport,
                ),
                expectedPurgeGen = pinned.nodePurgeGen,
            )
        } catch (_: Exception) {
            if (nodePurgeCount(key.nodeFingerprint) != pinned.nodePurgeGen) {
                emitActivityFinished(EdgeActivityOutcome.CANCELED)
                return
            }
            emitActivityFinished(EdgeActivityOutcome.FAILED, EdgeErrorCode.EDGE_INTERNAL_ERROR.wire)
            submitAndPersistResult(
                api,
                key,
                job.jobId,
                EdgeResultRequest(
                    dispatchEpoch = lease.dispatchEpoch,
                    state = "failed",
                    errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                ),
                expectedPurgeGen = pinned.nodePurgeGen,
            )
        } finally {
            emitActivityFinished(EdgeActivityOutcome.CANCELED)
            withContext(NonCancellable) {
                mutex.withLock {
                    runningJobs.remove(key to job.jobId)
                    autoApprovedRunningKeys.remove(key to job.jobId)
                }
                publish()
            }
        }
    }

    private fun stringParam(params: JsonObject, key: String): String? =
        (params[key] as? kotlinx.serialization.json.JsonPrimitive)?.takeIf { it.isString }?.content

    /** Persist terminal result in partition outbox first, then submit until `deliveryAcked == true && jobId == jobId` (§1.1 #3, #6701). */
    private suspend fun submitAndPersistResult(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        jobId: String,
        request: EdgeResultRequest,
        expectedPurgeGen: Long,
    ) {
        if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return
        val pending = EdgePendingResult(jobId = jobId, request = request, createdAt = nowMs())
        // Atomic handoff: `activeLeases`/`pendingLeaseRequests` -> `pendingResults` outbox in ONE `store.update` (#6820).
        val persisted = mutex.withLock {
            if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return@withLock false
            store.update(key) { prev ->
                prev.copy(
                    activeLeases = prev.activeLeases - jobId,
                    pendingLeaseRequests = prev.pendingLeaseRequests - jobId,
                    completedJobIds = prev.completedJobIds + jobId,
                    pendingResults = prev.pendingResults + (jobId to pending),
                )
            }
            true
        }
        if (!persisted || nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return
        val resultSessionGen = sessionGeneration.get()
        try {
            val reply = callEdgeControl(api, key, expectedSessionGen = resultSessionGen, excludeJobId = jobId) {
                api.edgeSubmitResult(jobId, request)
            }
            if (reply.deliveryAcked && reply.jobId == jobId) {
                mutex.withLock {
                    if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return@withLock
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
            // Keep in outbox until reconciled (#6704), marking 404/409 so reconciliation clears confirmed-gone items (#6742).
            if (e.status == 404 || e.status == 409) {
                mutex.withLock {
                    if (nodePurgeCount(key.nodeFingerprint) != expectedPurgeGen) return@withLock
                    store.update(key) { prev ->
                        val existing = prev.pendingResults[jobId] ?: return@update prev
                        prev.copy(pendingResults = prev.pendingResults + (jobId to existing.copy(reconcileNeeded = true)))
                    }
                }
            }
        } catch (_: Exception) {
            // Keep in `pendingResults` outbox for idempotent retry / reconciliation (#6704).
        }
        publish()
    }

    /** Re-submit any unacked retryable results in the current partition until `deliveryAcked == true && reply.jobId == item.jobId`. */
    suspend fun flushPendingResults(api: AgentSwitchAPI, key: EdgePartitionKey) {
        val myPurgeGen = nodePurgeCount(key.nodeFingerprint)
        val outbox = store.load(key).pendingResults.values.filter { !it.reconcileNeeded }
        if (outbox.isEmpty()) return
        mutex.withLock { lastFlushAtByPartition[key.storageId] = nowMs() }
        val flushSessionGen = sessionGeneration.get()
        for (item in outbox) {
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return
            try {
                val reply = callEdgeControl(api, key, expectedSessionGen = flushSessionGen) {
                    api.edgeSubmitResult(item.jobId, item.request)
                }
                if (reply.deliveryAcked && reply.jobId == item.jobId) {
                    mutex.withLock {
                        if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock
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
                // Keep in outbox until reconciled (#6704), marking 404/409 to avoid infinite 10s retry loops (#6742).
                if (e.status == 404 || e.status == 409) {
                    mutex.withLock {
                        if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock
                        store.update(key) { prev ->
                            val existing = prev.pendingResults[item.jobId] ?: return@update prev
                            prev.copy(pendingResults = prev.pendingResults + (item.jobId to existing.copy(reconcileNeeded = true)))
                        }
                    }
                }
            } catch (_: Exception) {
                // Keep in outbox until reconciled (#6704).
            }
        }
    }

    /** Reconcile outbox items previously rejected with 404/409 against `/pending` (matching `jobId` + `dispatchEpoch`; #6742/#6771). */
    private suspend fun reconcilePendingOutbox(api: AgentSwitchAPI, key: EdgePartitionKey) {
        val myPurgeGen = nodePurgeCount(key.nodeFingerprint)
        val mySessionGen = sessionGeneration.get()
        mutex.withLock { lastFlushAtByPartition[key.storageId] = nowMs() }
        val snap = runCatching {
            callEdgeControl(api, key, expectedSessionGen = mySessionGen) {
                api.edgePendingJobs()
            }
        }.getOrNull() ?: return
        if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return
        if (snap.pairingEpoch != key.pairingEpoch) {
            freezeOnPairingEpochChange(
                api = api,
                expectedKey = key,
                expectedSessionGen = mySessionGen,
                observedPairingEpoch = snap.pairingEpoch,
            )
            return
        }
        val serverActive = snap.jobs.mapTo(HashSet()) { it.jobId to it.dispatchEpoch }
        mutex.withLock {
            if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock
            store.update(key) { prev ->
                if (prev.corrupted || snap.cursor < prev.cursor) {
                    prev
                } else {
                    val kept = prev.pendingResults.filterValues { item ->
                        !item.reconcileNeeded || (item.jobId to item.request.dispatchEpoch) in serverActive
                    }
                    val dropped = prev.pendingResults.keys - kept.keys
                    prev.copy(
                        pendingResults = kept,
                        savedApprovals = prev.savedApprovals - dropped,
                    )
                }
            }
        }
    }

    /** Re-register provider manifest/runtimeAvailability when permissions or capabilities change (#6706/#6738). */
    suspend fun onCapabilitiesChanged() {
        val (api, key) = mutex.withLock { activeApi to activePartition }
        publish()
        if (api != null && key != null && !sessionRevoked) {
            val (pathAvail, localAvail) = availabilityProvider()
            val caps = EdgeCapabilities.phase1Manifests(
                pathAvailability = pathAvail,
                localNetworkAvailability = localAvail,
                hasLocalDeviceSecrets = credentialProvider?.hasEnrolledCredentials() == true,
            )
            val corrupted = store.load(key).corrupted
            val capSessionGen = sessionGeneration.get()
            val regReply = runCatching {
                callEdgeControl(api, key, expectedSessionGen = capSessionGen) {
                    api.registerEdgeProvider(
                        EdgeRegisterRequest(
                            platform = "android",
                            capabilities = caps,
                            canAcceptNewJob = gate.canAcceptNewJob && !corrupted,
                            activeJobs = currentActiveJobSummaries(key),
                            networkEpoch = networkProvider()?.networkEpoch,
                            deviceInfo = deviceInfoProvider(),
                        ),
                    )
                }
            }.getOrNull()
            if (regReply != null) {
                val observedEpoch = regReply.pairingEpoch?.takeIf { it.isNotBlank() }
                if (observedEpoch != null && observedEpoch != key.pairingEpoch) {
                    freezeOnPairingEpochChange(
                        api = api,
                        expectedKey = key,
                        expectedSessionGen = capSessionGen,
                        observedPairingEpoch = observedEpoch,
                    )
                    return
                }
                mutex.withLock {
                    if (activeApi === api && activePartition == key && sessionGeneration.get() == capSessionGen) {
                        lastRegisteredAvailability = pathAvail to localAvail
                        lastRegisteredKey = key
                    }
                }
            }
        }
    }

    /**
     * Notify Daemon immediately when active network changes (sends explicit `networkEpoch: null` when disconnected)
     * and re-registers capabilities whenever runtimeAvailability changes (#6738).
     */
    /**
     * Automatically probe TLS (when needed) and approve eligible `credentialRef == "none"` `pending_approval` jobs
     * while foreground & unlocked for a Mac the user explicitly enabled (`#7393`/`#7400`).
     *
     * - Credentialed jobs (`credentialRef != "none"`) are NEVER auto-approved.
     * - Attempts are bounded to at most once per `(partition, jobId, dispatchEpoch)` to prevent retry storms.
     * - Runs in tracked per-job coroutines so slow TLS probes never stall SSE cancellation/revocation handling.
     */
    private suspend fun autoApproveEligiblePendingJobs(
        api: AgentSwitchAPI,
        key: EdgePartitionKey,
        scope: CoroutineScope,
    ) {
        if (!autoApproveNonCredentialed) return
        if (!gate.canAcceptNewJob || sessionRevoked || !isReconciliationSettled()) return
        val binding = networkProvider()
        val initialNetworkEpoch = binding?.takeIf { !it.isLost() }?.networkEpoch?.takeIf { it.isNotBlank() }
        val netAvailable = initialNetworkEpoch != null
        val (pathAvail, localAvail) = availabilityProvider()
        val eligible = ArrayList<Triple<EdgePendingJob, Pair<EdgePartitionKey, String>, Long>>()
        val toStart = ArrayList<Job>()
        val mySessionGen = sessionGeneration.get()
        val mySyncGen = syncGeneration.get()
        val myReconcileGen = reconcileGeneration.get()
        val myGateGen = gateGeneration.get()
        val myNetworkGen = networkGeneration.get()
        val myPurgeGen = nodePurgeCount(key.nodeFingerprint)
        mutex.withLock {
            if (sessionRevoked ||
                !isReconciliationSettled() ||
                !gate.canAcceptNewJob ||
                activeApi !== api ||
                activePartition != key ||
                sessionGeneration.get() != mySessionGen ||
                syncGeneration.get() != mySyncGen ||
                reconcileGeneration.get() != myReconcileGen ||
                gateGeneration.get() != myGateGen ||
                networkGeneration.get() != myNetworkGen
            ) {
                return
            }
            val state = store.load(key)
            if (state.corrupted) return
            val persistedGapMin = state.pendingGapMinCursor
            if (persistedGapMin != null && state.cursor < persistedGapMin) return
            val now = nowMs()
            val candidates = state.pendingJobs.values.sortedBy { it.createdAt }
            for (job in candidates) {
                if (job.state != EdgeExecutionState.PENDING_APPROVAL) continue
                if (job.cancelRequestedAt != null) continue
                if (job.pairingEpoch.isNotBlank() && job.pairingEpoch != key.pairingEpoch) continue
                if (job.jobId in state.completedJobIds ||
                    job.jobId in state.canceledJobIds ||
                    job.jobId in state.activeLeases ||
                    job.jobId in state.pendingResults ||
                    job.jobId in state.pendingLeaseRequests ||
                    (key to job.jobId) in inFlightLeaseRequests ||
                    (key to job.jobId) in runningJobs ||
                    (key to job.jobId) in autoApproveJobs
                ) {
                    continue
                }
                if (job.deadlineAt > 0L && now >= job.deadlineAt) continue
                if (job.paramsDigest.isBlank()) continue
                // HARD RULE: credentialed jobs MUST NEVER auto-approve (#7393).
                if (!isAutoApproveEligibleCredential(job)) continue
                if (capabilityRequiresNetwork(job.capabilityId, job.targetOrigin)) {
                    if (!netAvailable || localAvail.status != EdgeRuntimeStatus.AVAILABLE.wire) continue
                } else {
                    if (pathAvail.status != EdgeRuntimeStatus.AVAILABLE.wire) continue
                }
                val attemptKey = autoAttemptKey(key, job)
                val attemptToken = synchronized(autoApprovalAttempted) {
                    if (attemptKey in autoApprovalAttempted) {
                        null
                    } else {
                        val tok = autoAttemptSeq.incrementAndGet()
                        autoApprovalAttempted[attemptKey] = tok
                        tok
                    }
                } ?: continue
                eligible.add(Triple(job, attemptKey, attemptToken))
            }
            for ((job, attemptKey, attemptToken) in eligible) {
                fun releaseAndMaybeRescan(allowRescan: Boolean) {
                    val released = releaseOwnedAutoAttemptIfNotSubmitted(key, job.jobId, attemptKey, attemptToken)
                    if (released &&
                        allowRescan &&
                        !sessionRevoked &&
                        isReconciliationSettled() &&
                        gate.canAcceptNewJob &&
                        activeApi === api &&
                        activePartition == key &&
                        nodePurgeCount(key.nodeFingerprint) == myPurgeGen
                    ) {
                        val rescanScope = sessionScope ?: scope
                        rescanScope.launch {
                            autoApproveEligiblePendingJobs(api, key, rescanScope)
                        }
                    }
                }
                val permanentFailureCommitted = java.util.concurrent.atomic.AtomicBoolean(false)
                val launcher = scope.launch(start = CoroutineStart.LAZY) {
                    val myJob = currentCoroutineContext()[Job]
                    var preSubmitStoreFailed = false
                    var approvalSubmitStarted = false
                    var tlsProbeFailed = false
                    fun isSupersededOrInactive(): Boolean =
                        sessionGeneration.get() != mySessionGen ||
                            syncGeneration.get() != mySyncGen ||
                            reconcileGeneration.get() != myReconcileGen ||
                            !isReconciliationSettled() ||
                            gateGeneration.get() != myGateGen ||
                            networkGeneration.get() != myNetworkGen ||
                            nodePurgeCount(key.nodeFingerprint) != myPurgeGen ||
                            !gate.canAcceptNewJob ||
                            sessionRevoked ||
                            activeApi !== api ||
                            activePartition != key
                    fun networkStillPinned(): Boolean {
                        if (!capabilityRequiresNetwork(job.capabilityId, job.targetOrigin)) return true
                        val cur = networkProvider()
                        return cur != null &&
                            !cur.isLost() &&
                            !cur.networkEpoch.isNullOrBlank() &&
                            cur.networkEpoch == initialNetworkEpoch
                    }
                    suspend fun reportPermanentPreProbeFailure(wireCode: String) {
                        if (approvalSubmitStarted || preSubmitStoreFailed) return
                        if (isSupersededOrInactive() || !networkStillPinned()) return
                        val canSend = mutex.withLock {
                            if (isSupersededOrInactive() || !networkStillPinned()) return@withLock false
                            val latest = store.load(key)
                            if (latest.corrupted) return@withLock false
                            val persistedGapMin = latest.pendingGapMinCursor
                            if (persistedGapMin != null && latest.cursor < persistedGapMin) return@withLock false
                            val curJob = latest.pendingJobs[job.jobId] ?: return@withLock false
                            if (curJob.state != EdgeExecutionState.PENDING_APPROVAL ||
                                curJob.dispatchEpoch != job.dispatchEpoch ||
                                curJob.cancelRequestedAt != null ||
                                !isAutoApproveEligibleCredential(curJob) ||
                                job.jobId in latest.canceledJobIds ||
                                job.jobId in latest.completedJobIds ||
                                job.jobId in latest.activeLeases ||
                                job.jobId in latest.pendingLeaseRequests ||
                                job.jobId in latest.pendingResults ||
                                (key to job.jobId) in inFlightLeaseRequests
                            ) {
                                return@withLock false
                            }
                            permanentFailureCommitted.set(true)
                            true
                        }
                        if (!canSend) return
                        suspend fun cleanupLocalPendingAfterPreProbeDeny(markTerminal: Boolean): Boolean {
                            val cleaned = withContext(NonCancellable) {
                                mutex.withLock {
                                    if (nodePurgeCount(key.nodeFingerprint) != myPurgeGen) return@withLock false
                                    val latest = runCatching { store.load(key) }.getOrNull() ?: return@withLock false
                                    if (latest.corrupted) return@withLock false
                                    // Swallow cleanup disk I/O errors so they NEVER escape to CoroutineExceptionHandler (#7625);
                                    // `attemptKey` stays committed (no duplicate deny) and next reconciliation clears it.
                                    var removedPending = false
                                    val saved = runCatching {
                                        store.update(key) { prev ->
                                            val curJob = prev.pendingJobs[job.jobId]
                                            val samePending = curJob != null &&
                                                curJob.state == EdgeExecutionState.PENDING_APPROVAL &&
                                                curJob.dispatchEpoch == job.dispatchEpoch &&
                                                (curJob.pairingEpoch.isBlank() || curJob.pairingEpoch == key.pairingEpoch) &&
                                                job.jobId !in prev.activeLeases &&
                                                job.jobId !in prev.pendingLeaseRequests
                                            if (!samePending) {
                                                prev
                                            } else {
                                                removedPending = true
                                                if (markTerminal) {
                                                    prev.copy(
                                                        pendingJobs = prev.pendingJobs - job.jobId,
                                                        canceledJobIds = prev.canceledJobIds + job.jobId,
                                                        completedJobIds = prev.completedJobIds + job.jobId,
                                                    )
                                                } else {
                                                    prev.copy(pendingJobs = prev.pendingJobs - job.jobId)
                                                }
                                            }
                                        }
                                    }.isSuccess
                                    saved && removedPending
                                }
                            }
                            if (cleaned) publish()
                            return cleaned
                        }
                        val reply200 = try {
                            callEdgeControl(
                                api = api,
                                key = key,
                                expectedSessionGen = mySessionGen,
                                onlyIfSyncGen = mySyncGen,
                            ) {
                                api.edgeSubmitApproval(
                                    job.jobId,
                                    EdgeApprovalRequest(
                                        decision = "deny",
                                        errorCode = wireCode,
                                    ),
                                )
                            }
                        } catch (ce: CancellationException) {
                            throw ce
                        } catch (http: APIError.Http) {
                            if (http.status == 409 || http.status == 404) {
                                cleanupLocalPendingAfterPreProbeDeny(markTerminal = false)
                            }
                            return
                        } catch (_: Exception) {
                            return
                        }
                        // Only accept HTTP 200 terminal confirmation when ok=true, jobId & dispatchEpoch match,
                        // no ExecLease was issued, and executionState is terminal `failed` or `denied` (#7625).
                        val validTerminal200 = reply200.ok &&
                            reply200.jobId == job.jobId &&
                            reply200.lease == null &&
                            reply200.dispatchEpoch == job.dispatchEpoch &&
                            (reply200.executionState == EdgeExecutionState.FAILED.wire ||
                                reply200.executionState == EdgeExecutionState.DENIED.wire)
                        if (validTerminal200) {
                            val cleaned = cleanupLocalPendingAfterPreProbeDeny(markTerminal = true)
                            if (cleaned && !isSupersededOrInactive()) {
                                val execState = reply200.executionState.ifBlank { EdgeExecutionState.DENIED.wire }
                                runCatching {
                                    onActivityEvent(
                                        EdgeActivityEvent.Finished(
                                            jobId = job.jobId,
                                            capabilityId = job.capabilityId,
                                            outcome = EdgeActivityPillController.classifyOutcome(execState, wireCode),
                                            errorCode = wireCode,
                                            atMs = nowMs(),
                                            nodeFingerprint = key.nodeFingerprint,
                                            pairingEpoch = key.pairingEpoch,
                                            preProbeDeny = true,
                                            commandSummary = EdgeActivityCommandSummary.build(
                                                capabilityId = job.capabilityId,
                                                validated = false,
                                            ),
                                        ),
                                    )
                                }
                            }
                        }
                    }
                    try {
                        val superseded =
                            sessionGeneration.get() != mySessionGen ||
                                syncGeneration.get() != mySyncGen ||
                                reconcileGeneration.get() != myReconcileGen ||
                                gateGeneration.get() != myGateGen ||
                                networkGeneration.get() != myNetworkGen
                        if (superseded ||
                            !isReconciliationSettled() ||
                            nodePurgeCount(key.nodeFingerprint) != myPurgeGen ||
                            !gate.canAcceptNewJob ||
                            sessionRevoked ||
                            activeApi !== api ||
                            activePartition != key
                        ) {
                            // Never orphan a hidden auto-eligible job if gate/reconcile/network changed before `/approval` (#7435/#7458/#7462).
                            releaseAndMaybeRescan(allowRescan = superseded)
                            return@launch
                        }
                        approveJob(
                            jobId = job.jobId,
                            scope = scope,
                            grantTtlSec = null,
                            confirmedTargetIdentity = job.targetIdentity,
                            allowApprovedPrivate = true,
                            autoApproved = true,
                            expectedSyncGen = mySyncGen,
                            expectedReconcileGen = myReconcileGen,
                            expectedDispatchEpoch = job.dispatchEpoch,
                            expectedGateGen = myGateGen,
                            expectedNetworkGen = myNetworkGen,
                            onPreSubmitStoreFailure = {
                                // Only reclaim this unsubmitted auto-approval slot when persisting `pendingLeaseRequests`
                                // fails BEFORE `/approval` is sent; do NOT spin-retry immediately or auto-deny (#7481/#7589).
                                preSubmitStoreFailed = true
                                releaseOwnedAutoAttemptIfNotSubmitted(key, job.jobId, attemptKey, attemptToken)
                            },
                            onApprovalSubmitStarted = {
                                approvalSubmitStarted = true
                            },
                            onTlsProbeFailed = {
                                tlsProbeFailed = true
                            },
                        )
                    } catch (e: CancellationException) {
                        // If cancelled BEFORE permanent failure commitment or posting `/approval`, release owned token and rescan when ready (#7393/#7435/#7458/#7462).
                        if (!permanentFailureCommitted.get()) {
                            releaseAndMaybeRescan(allowRescan = true)
                        }
                        throw e
                    } catch (e: EdgeException) {
                        // Recoverable pre-/approval transitions must not orphan hidden jobs (#7435/#7458/#7462);
                        // permanent non-preempted pre-probe failures fast-fail via `/approval` `decision="deny"` + `errorCode` (#7589).
                        val superseded =
                            sessionGeneration.get() != mySessionGen ||
                                syncGeneration.get() != mySyncGen ||
                                reconcileGeneration.get() != myReconcileGen ||
                                gateGeneration.get() != myGateGen ||
                                networkGeneration.get() != myNetworkGen
                        if (preSubmitStoreFailed) {
                            // Already reclaimed slot in `onPreSubmitStoreFailure`; never auto-deny on disk error (#7481/#7589).
                        } else if (superseded) {
                            releaseAndMaybeRescan(allowRescan = true)
                        } else if (approvalSubmitStarted) {
                            // `/approval` already attempted; keep `attemptKey` committed and never send follow-up deny.
                        } else if (tlsProbeFailed) {
                            val transientNetworkOrGate =
                                !networkStillPinned() ||
                                    !gate.canAcceptNewJob ||
                                    sessionRevoked ||
                                    e.code == EdgeErrorCode.EDGE_STALE_EPOCH ||
                                    e.code == EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE ||
                                    e.code == EdgeErrorCode.EDGE_DISABLED ||
                                    (e.code == EdgeErrorCode.EDGE_INTERNAL_ERROR && !e.targetUnreachable)
                            if (transientNetworkOrGate) {
                                releaseAndMaybeRescan(allowRescan = false)
                            } else {
                                reportPermanentPreProbeFailure(e.code.wire)
                            }
                        } else {
                            // Non-probe pre-approval error: NEVER auto-deny outside the TLS pre-probe failure branch (#7594).
                            val recoverable = !e.targetUnreachable &&
                                (e.code == EdgeErrorCode.EDGE_DENIED ||
                                    e.code == EdgeErrorCode.EDGE_CAPABILITY_UNAVAILABLE ||
                                    e.code == EdgeErrorCode.EDGE_STALE_EPOCH)
                            if (recoverable) {
                                releaseAndMaybeRescan(allowRescan = false)
                            }
                        }
                    } catch (_: Exception) {
                        // Keep `attemptKey` in `autoApprovalAttempted` so 400/403/409/probe/SSRF failures never storm.
                        // Fast-fail unexpected non-EdgeException during unpreempted TLS pre-probe with `"edge_denied"` (#7589).
                        if (tlsProbeFailed && !preSubmitStoreFailed && !approvalSubmitStarted && !isSupersededOrInactive() && networkStillPinned()) {
                            reportPermanentPreProbeFailure(EdgeErrorCode.EDGE_DENIED.wire)
                        }
                    } finally {
                        withContext(NonCancellable) {
                            mutex.withLock {
                                if (autoApproveJobs[key to job.jobId]?.job === myJob) {
                                    autoApproveJobs.remove(key to job.jobId)
                                }
                            }
                        }
                    }
                }
                val tracked = TrackedAutoApprove(launcher, attemptKey, attemptToken, permanentFailureCommitted)
                // Also fires when cancelled BEFORE the coroutine body starts executing (#7435/#7458).
                launcher.invokeOnCompletion { cause ->
                    if (cause is CancellationException && !permanentFailureCommitted.get()) {
                        releaseAndMaybeRescan(allowRescan = true)
                    }
                }
                autoApproveJobs[key to job.jobId] = tracked
                toStart.add(launcher)
            }
        }
        for (j in toStart) j.start()
    }

    suspend fun onNetworkChanged() {
        val avail = availabilityProvider()
        networkGeneration.incrementAndGet()
        val autoToCancel = ArrayList<Job>()
        val (api, key, connEpoch, needRegister) = mutex.withLock {
            val k = activePartition
            if (k != null) {
                autoToCancel.addAll(cancelAutoApproveJobsLocked(onlyPartition = k, includeInFlight = false, releaseUncommittedAttempts = true))
            }
            val changed = k != null && (lastRegisteredKey != k || lastRegisteredAvailability != avail)
            Quad(activeApi, k, activeConnectionEpoch, changed)
        }
        for (j in autoToCancel) j.cancel()
        publish()
        if (needRegister && api != null && key != null && !sessionRevoked) {
            onCapabilitiesChanged()
        }
        if (api != null && key != null && connEpoch != null && !sessionRevoked) {
            sendHeartbeatSafe(api, key, connEpoch)
        }
        val scope = sessionScope
        if (api != null && key != null && scope != null && !sessionRevoked && isReconciliationSettled() && gate.canAcceptNewJob) {
            autoApproveEligiblePendingJobs(api, key, scope)
        }
    }

    private data class Quad<A, B, C, D>(val a: A, val b: B, val c: C, val d: D)

    /**
     * Rate-limited live-stream reconciliation for finished `/approval`/`/claim` requests whose replies were lost (503/IO)
     * while SSE remained continuously connected (#6827/#6846).
     *
     * Strictly scoped to the pre-fetch [targetIntentIds]: NEVER advances `prev.cursor`, NEVER drops or modifies unrelated
     * jobs in `prev.pendingJobs`, and NEVER clears any newer `pendingLeaseRequests` created while `/pending` was in flight,
     * so concurrent SSE events for new jobs are delivered, ACKed, and claimed normally (#6846).
     */
    private suspend fun reconcileUnresolvedLeaseIntents(api: AgentSwitchAPI, key: EdgePartitionKey) {
        val mySyncGen = syncGeneration.get()
        val mySessionGen = sessionGeneration.get()
        val now = nowMs()
        val targetIntents: Map<String, EdgePendingLeaseRequest> = mutex.withLock {
            lastLeaseReconcileAtByPartition[key.storageId] = now
            val loaded = store.load(key)
            if (loaded.corrupted) emptyMap()
            else loaded.pendingLeaseRequests.filterValues { intent ->
                (key to intent.jobId) !in inFlightLeaseRequests && (now - intent.createdAt >= 2_000L)
            }
        }
        if (targetIntents.isEmpty()) return

        val snap = runCatching {
            callEdgeControl(api, key, expectedSessionGen = mySessionGen, onlyIfSyncGen = mySyncGen) {
                api.edgePendingJobs()
            }
        }.getOrNull() ?: return
        if (snap.pairingEpoch != key.pairingEpoch) {
            freezeOnPairingEpochChange(
                api = api,
                expectedKey = key,
                expectedSessionGen = mySessionGen,
                observedPairingEpoch = snap.pairingEpoch,
                onlyIfSyncGen = mySyncGen,
            )
            return
        }

        val expectedProviderId = activeProviderId ?: "device:${key.deviceId}"
        val snapJobsById = LinkedHashMap<String, EdgePendingJob>()
        for (j in snap.jobs) {
            if (j.pairingEpoch.isNotBlank() && j.pairingEpoch != key.pairingEpoch) continue
            if (j.providerId.isNotBlank() && j.providerId != expectedProviderId && j.providerId != "device:${key.deviceId}") continue
            snapJobsById[j.jobId] = j
        }

        val queuedToRetry = ArrayList<EdgePendingJob>()
        val scope = sessionScope
        val committed = mutex.withLock {
            if (syncGeneration.get() != mySyncGen || sessionGeneration.get() != mySessionGen ||
                sessionRevoked || activeApi !== api || activePartition != key || reconciling
            ) {
                return@withLock false
            }
            val loaded = store.load(key)
            if (loaded.corrupted || snap.cursor < loaded.cursor) {
                return@withLock false
            }
            store.update(key) { prev ->
                val nextResults = LinkedHashMap(prev.pendingResults)
                val nextCompleted = LinkedHashSet(prev.completedJobIds)
                val nextPending = LinkedHashMap(prev.pendingJobs)
                val nextIntents = LinkedHashMap(prev.pendingLeaseRequests)
                val nextGrants = LinkedHashMap(prev.localGrants)
                val nextBlocked = LinkedHashSet(prev.blockedClaimKeys)
                synchronized(memoryBlockedClaimKeys) {
                    for ((k, bk) in memoryBlockedClaimKeys) {
                        if (k == key) nextBlocked.add(bk)
                    }
                }
                for ((id, frozenIntent) in targetIntents) {
                    if ((key to id) in inFlightLeaseRequests) continue
                    val lostReq = prev.pendingLeaseRequests[id]
                    if (lostReq == null || lostReq != frozenIntent) continue
                    val j = snapJobsById[id]
                    if (j != null && (j.state == EdgeExecutionState.RECONCILING || j.state == EdgeExecutionState.ACCEPTED || j.state == EdgeExecutionState.RUNNING)) {
                        if (j.execLeaseIssued &&
                            id !in prev.activeLeases &&
                            (key to id) !in runningJobs &&
                            id !in nextResults &&
                            lostReq.pairingEpoch == key.pairingEpoch &&
                            lostReq.expectedDispatchEpoch == j.dispatchEpoch &&
                            (lostReq.providerId.isBlank() || j.providerId.isBlank() || lostReq.providerId == j.providerId)
                        ) {
                            val req = EdgeResultRequest(
                                dispatchEpoch = lostReq.expectedDispatchEpoch,
                                state = "interrupted",
                                errorCode = EdgeErrorCode.EDGE_INTERNAL_ERROR.wire,
                            )
                            nextResults[id] = EdgePendingResult(id, req, now)
                            nextCompleted.add(id)
                            nextPending.remove(id)
                            nextIntents.remove(id)
                        }
                    } else if (j != null && j.state == EdgeExecutionState.PENDING_APPROVAL && j.cancelRequestedAt == null) {
                        nextPending[id] = j
                        nextIntents.remove(id)
                    } else if (j != null && j.state == EdgeExecutionState.QUEUED && j.cancelRequestedAt == null &&
                        id !in nextCompleted && id !in prev.activeLeases && id !in prev.canceledJobIds
                    ) {
                        lostReq.pendingExpiredGrantId?.takeIf { it.isNotBlank() }?.let { nextGrants.remove(it) }
                        lostReq.pendingExpiredBlockKey?.takeIf { it.isNotBlank() }?.let { nextBlocked.add(it) }
                        nextIntents.remove(id)
                        val blocked = claimBlockKey(j.jobId, j.dispatchEpoch, j.grantId) in nextBlocked
                        if (!blocked) {
                            nextPending[id] = j
                            queuedToRetry.add(j)
                        } else {
                            nextPending.remove(id)
                        }
                    } else {
                        lostReq.pendingExpiredGrantId?.takeIf { it.isNotBlank() }?.let { nextGrants.remove(it) }
                        lostReq.pendingExpiredBlockKey?.takeIf { it.isNotBlank() }?.let { nextBlocked.add(it) }
                        nextPending.remove(id)
                        nextIntents.remove(id)
                    }
                }
                // Preserve `prev.cursor`, unrelated `pendingJobs`, and any newly created `pendingLeaseRequests` (#6846).
                prev.copy(
                    pendingJobs = nextPending,
                    completedJobIds = nextCompleted,
                    blockedClaimKeys = nextBlocked,
                    pendingLeaseRequests = nextIntents,
                    pendingResults = nextResults,
                    localGrants = nextGrants,
                )
            }
            true
        }
        if (!committed) return
        publish()
        flushPendingResults(api, key)
        if (queuedToRetry.isNotEmpty() && scope != null && gate.canAcceptNewJob && !sessionRevoked && !reconciling) {
            for (j in queuedToRetry) {
                if (syncGeneration.get() != mySyncGen) break
                claimAndExecuteQueued(api, key, j, scope)
            }
        }
    }

    private suspend fun sendHeartbeatSafe(api: AgentSwitchAPI, key: EdgePartitionKey, connEpoch: String) {
        var shouldFlushOutbox = false
        var shouldReconcileOutbox = false
        var shouldReconcileIntents = false
        try {
            val corrupted = store.load(key).corrupted
            val reply = callEdgeControl(api, key, expectedConnEpoch = connEpoch) {
                api.edgeHeartbeat(
                    EdgeHeartbeatRequest(
                        pairingEpoch = key.pairingEpoch,
                        connectionEpoch = connEpoch,
                        canAcceptNewJob = gate.canAcceptNewJob && !corrupted && !sessionRevoked,
                        activeJobs = currentActiveJobSummaries(key),
                        networkEpoch = networkProvider()?.networkEpoch,
                    ),
                )
            }
            // Require HTTP 200 AND `reply.ok == true` before marking `backhaulReady = "ready"` (#6699/#6733).
            if (!reply.ok) {
                mutex.withLock {
                    if (activeApi === api && activeConnectionEpoch == connEpoch) {
                        backhaulReady = "unknown"
                    }
                }
                publish()
                return
            }
            val now = nowMs()
            mutex.withLock {
                if (activeApi === api && (activePartition == null || activePartition == key) && activeConnectionEpoch == connEpoch && !sessionRevoked) {
                    lastHeartbeatAt = now
                    backhaulReady = "ready"
                    val loaded = store.load(key)
                    if (!loaded.corrupted) {
                        if (loaded.pendingResults.isNotEmpty()) {
                            val lastFlush = lastFlushAtByPartition[key.storageId] ?: 0L
                            if (now - lastFlush >= 10_000L) {
                                val hasRetryable = loaded.pendingResults.values.any { !it.reconcileNeeded }
                                if (hasRetryable) shouldFlushOutbox = true
                                else shouldReconcileOutbox = true
                            }
                        }
                        val hasAgedUnresolvedIntent = loaded.pendingLeaseRequests.values.any { intent ->
                            (key to intent.jobId) !in inFlightLeaseRequests && (now - intent.createdAt >= 2_000L)
                        }
                        if (hasAgedUnresolvedIntent) {
                            val lastCheck = lastLeaseReconcileAtByPartition[key.storageId] ?: 0L
                            if (now - lastCheck >= 3_000L) {
                                shouldReconcileIntents = true
                            }
                        }
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: APIError.Unauthorized) {
            return
        } catch (e: APIError.Http) {
            if (e.status == 403) return
            mutex.withLock {
                if (activeApi === api && activeConnectionEpoch == connEpoch) {
                    backhaulReady = "unknown"
                }
            }
        } catch (_: Exception) {
            mutex.withLock {
                if (activeApi === api && activeConnectionEpoch == connEpoch) {
                    backhaulReady = "unknown"
                }
            }
        }
        publish()
        // Periodically retry unacked receipts, reconcile 404/409 items, or resolve uncertain finished lease intents (#6704/#6742/#6827).
        if (shouldReconcileIntents) {
            reconcileUnresolvedLeaseIntents(api, key)
        }
        if (shouldFlushOutbox) {
            flushPendingResults(api, key)
        } else if (shouldReconcileOutbox) {
            reconcilePendingOutbox(api, key)
        }
    }

    private fun currentActiveJobSummaries(forKey: EdgePartitionKey): List<EdgeActiveJobSummary> =
        runningJobs.keys.filter { it.first == forKey }.map { EdgeActiveJobSummary(jobId = it.second, resumable = false) }

    private fun requireActiveSession(): Pair<AgentSwitchAPI, EdgePartitionKey> {
        val api = activeApi ?: throw EdgeException(EdgeErrorCode.EDGE_UNAUTHORIZED, "not connected to paired Mac")
        val key = activePartition ?: throw EdgeException(EdgeErrorCode.EDGE_STALE_EPOCH, "edge partition not initialized")
        return api to key
    }
}
