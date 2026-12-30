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
)

@Serializable
data class EdgePartitionState(
    val key: EdgePartitionKey,
    val cursor: Long = 0L,
    val pendingJobs: Map<String, EdgePendingJob> = emptyMap(),
    val savedApprovals: Map<String, EdgeSavedApproval> = emptyMap(),
    val activeLeases: Map<String, EdgeActiveLeaseRecord> = emptyMap(),
    val completedJobIds: Set<String> = emptySet(),
    val canceledJobIds: Set<String> = emptySet(),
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
        val next = transform(load(key))
        save(next)
        return next
    }

    @Synchronized
    override fun clear(key: EdgePartitionKey) {
        fileFor(key).delete()
    }
}
