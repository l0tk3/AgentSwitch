package com.agentswitch.kit.edge

import com.agentswitch.kit.support.KitJson
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import kotlinx.serialization.Serializable

/**
 * Partition key isolating local mobile Edge state per `(fullNodeFingerprint, deviceId, pairingEpoch)` (§1.1 #4).
 * Switching Macs A → B → A keeps A and B strictly isolated; re-pairing the same Mac changes `pairingEpoch` and
 * produces a brand-new empty partition.
 */
@Serializable
data class EdgePartitionKey(
    val nodeFingerprint: String,
    val deviceId: String,
    val pairingEpoch: String,
) {
    val storageId: String
        get() = EdgeCanonicalJson.sha256Hex("$nodeFingerprint|$deviceId|$pairingEpoch")
}

@Serializable
data class EdgeSavedApproval(
    val jobId: String,
    val paramsDigest: String,
    val snapshot: EdgeApprovalSnapshot,
    val approvedAt: Long,
)

@Serializable
data class EdgeActiveLeaseRecord(
    val jobId: String,
    val dispatchEpoch: Int,
    val leaseExpiresAt: Long,
    val startedAt: Long,
    val reconciling: Boolean = false,
)

@Serializable
data class EdgePendingResult(
    val jobId: String,
    val request: EdgeResultRequest,
    val createdAt: Long,
    /** Set when Daemon returned 404/409 so next `/pending` reconciliation cleans up confirmed-terminal items (#6742). */
    val reconcileNeeded: Boolean = false,
)

/** Locally persisted scoped grant aligned 1:1 with Daemon `policy.ts` so queued jobs are NEVER blindly trusted (#6742/#6771). */
@Serializable
data class EdgeLocalGrant(
    val grantId: String,
    val requesterScope: String,
    val providerId: String = "",
    val pairingEpoch: String = "",
    val capabilityId: String,
    val manifestHash: String,
    val effectiveRisk: String = "scoped_read",
    val method: String? = null,
    val canonicalActionPath: String = "/",
    val paramsDigest: String = "",
    val targetOrigin: String? = null,
    val targetIdentity: String? = null,
    val networkEpoch: String? = null,
    val credentialRef: String = "none",
    val credentialVersion: String = "none",
    val allowApprovedPrivate: Boolean = false,
    val expiresAt: Long,
    /** Daemon-side issuance timestamp inferred from `grantExpiresAt - boundedTtlMs` (`0L` if unknown; #6912). */
    val serverIssuedAt: Long = 0L,
    /** Pending job IDs already present when this grant was issued — approving one once does not prove revocation (#6912). */
    val preexistingPendingJobIds: Set<String> = emptySet(),
)

/** Persisted in-flight `/approval` or `/claim` intent so a 503-after-commit lost reply reconciles cleanly (#6802/#6803). */
@Serializable
data class EdgePendingLeaseRequest(
    val jobId: String,
    val providerId: String,
    val pairingEpoch: String,
    val expectedDispatchEpoch: Int,
    val kind: String,
    val createdAt: Long,
    /** Set when `/claim` got `409 edge_expired` before an authoritative `/pending` confirmed no lease was issued (#6952). */
    val pendingExpiredGrantId: String? = null,
    val pendingExpiredBlockKey: String? = null,
)

@Serializable
data class EdgePartitionState(
    val key: EdgePartitionKey,
    val cursor: Long = 0L,
    val pendingJobs: Map<String, EdgePendingJob> = emptyMap(),
    val savedApprovals: Map<String, EdgeSavedApproval> = emptyMap(),
    val localGrants: Map<String, EdgeLocalGrant> = emptyMap(),
    val pendingLeaseRequests: Map<String, EdgePendingLeaseRequest> = emptyMap(),
    val activeLeases: Map<String, EdgeActiveLeaseRecord> = emptyMap(),
    val completedJobIds: Set<String> = emptySet(),
    val canceledJobIds: Set<String> = emptySet(),
    /** Persisted `(jobId|dispatchEpoch|grantId)` suppression keys after authoritative `409 edge_expired` with no issued lease (#6919). */
    val blockedClaimKeys: Set<String> = emptySet(),
    val pendingResults: Map<String, EdgePendingResult> = emptyMap(),
    /** True when the on-disk partition file was corrupt/unreadable — fail closed instead of silently resetting (U5). */
    val corrupted: Boolean = false,
)

/**
 * Partitioned persistence for mobile Edge cursor, pending jobs, frozen approvals, active lease dedup table,
 * cancellations, and result outbox.
 *
 * CRITICAL (§1.1 #3): Never trust `SSEParser.lastId` as a persisted cursor — callers MUST persist the full event
 * first via [update] and only then advance `cursor`.
 */
interface EdgePartitionStore {
    fun load(key: EdgePartitionKey): EdgePartitionState
    fun save(state: EdgePartitionState)
    fun update(key: EdgePartitionKey, transform: (EdgePartitionState) -> EdgePartitionState): EdgePartitionState
    fun clear(key: EdgePartitionKey)
}

class MemoryEdgePartitionStore : EdgePartitionStore {
    private val map = LinkedHashMap<String, EdgePartitionState>()

    @Synchronized
    override fun load(key: EdgePartitionKey): EdgePartitionState =
        map[key.storageId] ?: EdgePartitionState(key)

    @Synchronized
    override fun save(state: EdgePartitionState) {
        map[state.key.storageId] = state
    }

    @Synchronized
    override fun update(key: EdgePartitionKey, transform: (EdgePartitionState) -> EdgePartitionState): EdgePartitionState {
        val next = transform(load(key))
        save(next)
        return next
    }

    @Synchronized
    override fun clear(key: EdgePartitionKey) {
        map.remove(key.storageId)
    }
}

class FileEdgePartitionStore(private val rootDir: File) : EdgePartitionStore {
    private fun fileFor(key: EdgePartitionKey): File {
        val dir = File(rootDir, "edge/partitions")
        if (!dir.exists()) dir.mkdirs()
        return File(dir, "${key.storageId}.json")
    }

    @Synchronized
    override fun load(key: EdgePartitionKey): EdgePartitionState {
        val file = fileFor(key)
        if (!file.isFile) return EdgePartitionState(key)
        return try {
            val decoded = KitJson.decodeFromString(EdgePartitionState.serializer(), file.readText(Charsets.UTF_8))
            if (decoded.key == key) decoded else EdgePartitionState(key, corrupted = true)
        } catch (_: Exception) {
            // Fail closed on corrupt partition file rather than silently clearing dedup/cancel history (U5).
            EdgePartitionState(key, corrupted = true)
        }
    }

    @Synchronized
    override fun save(state: EdgePartitionState) {
        // NEVER overwrite an on-disk corrupt partition file (#6738).
        if (state.corrupted) return
        val file = fileFor(state.key)
        val tmp = File(file.parentFile, "${file.name}.tmp")
        tmp.writeText(KitJson.encodeToString(EdgePartitionState.serializer(), state), Charsets.UTF_8)
        try {
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } catch (_: Exception) {
            Files.move(tmp.toPath(), file.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }

    @Synchronized
    override fun update(key: EdgePartitionKey, transform: (EdgePartitionState) -> EdgePartitionState): EdgePartitionState {
        val current = load(key)
        if (current.corrupted) return current
        val next = transform(current)
        if (!next.corrupted) save(next)
        return next
    }

    @Synchronized
    override fun clear(key: EdgePartitionKey) {
        fileFor(key).delete()
    }
}
