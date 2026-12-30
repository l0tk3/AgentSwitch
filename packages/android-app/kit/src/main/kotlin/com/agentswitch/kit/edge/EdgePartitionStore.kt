package com.agentswitch.kit.edge

import com.agentswitch.kit.support.KitJson
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer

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
    /** Highest unreached `Gap.notice.cursor` persisted for this partition; cleared atomically once a caught-up snapshot commits (#7506/#7510). */
    val pendingGapMinCursor: Long? = null,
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

    /** Removes all partitions belonging to [nodeFingerprint] (across all `deviceId` / `pairingEpoch`; `#7191`). */
    fun clearNode(nodeFingerprint: String) {}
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

    @Synchronized
    override fun clearNode(nodeFingerprint: String) {
        val target = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        if (target.isEmpty()) return
        val iter = map.entries.iterator()
        while (iter.hasNext()) {
            if (EdgeNodeAllowList.normalizeFingerprint(iter.next().value.key.nodeFingerprint) == target) {
                iter.remove()
            }
        }
    }
}

class FileEdgePartitionStore(private val rootDir: File) : EdgePartitionStore {
    private val indexSerializer = MapSerializer(String.serializer(), String.serializer())

    private fun partitionsDir(): File {
        val dir = File(rootDir, "edge/partitions")
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    private fun fileFor(key: EdgePartitionKey): File = File(partitionsDir(), "${key.storageId}.json")

    private fun indexFile(): File = File(partitionsDir(), INDEX_FILE)

    private fun readIndex(): LinkedHashMap<String, String> {
        val f = indexFile()
        if (!f.isFile) return LinkedHashMap()
        val parsed = runCatching { KitJson.decodeFromString(indexSerializer, f.readText(Charsets.UTF_8)) }.getOrNull()
        return if (parsed != null) LinkedHashMap(parsed) else LinkedHashMap()
    }

    private fun writeIndex(index: Map<String, String>) {
        val f = indexFile()
        val tmp = File(f.parentFile, "${f.name}.tmp")
        runCatching {
            tmp.writeText(KitJson.encodeToString(indexSerializer, index), Charsets.UTF_8)
            try {
                Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
            } catch (_: Exception) {
                Files.move(tmp.toPath(), f.toPath(), StandardCopyOption.REPLACE_EXISTING)
            }
        }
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
        val fp = EdgeNodeAllowList.normalizeFingerprint(state.key.nodeFingerprint)
        if (fp.isNotEmpty()) {
            val index = readIndex()
            if (index[state.key.storageId] != fp) {
                index[state.key.storageId] = fp
                writeIndex(index)
            }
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
        val index = readIndex()
        if (index.remove(key.storageId) != null) {
            writeIndex(index)
        }
    }

    @Synchronized
    override fun clearNode(nodeFingerprint: String) {
        val target = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        if (target.isEmpty()) return
        val dir = File(rootDir, "edge/partitions")
        if (!dir.isDirectory) return
        val index = readIndex()
        var indexChanged = false
        // 1) Remove every indexed partition (including corrupted files whose JSON cannot be decoded).
        val iter = index.entries.iterator()
        while (iter.hasNext()) {
            val (storageId, fp) = iter.next()
            if (EdgeNodeAllowList.normalizeFingerprint(fp) == target) {
                File(dir, "$storageId.json").delete()
                File(dir, "$storageId.json.tmp").delete()
                iter.remove()
                indexChanged = true
            }
        }
        // 2) Scan legacy unindexed partition files on disk and delete those matching `nodeFingerprint`.
        val files = dir.listFiles() ?: emptyArray()
        for (file in files) {
            if (!file.isFile || file.name == INDEX_FILE || !file.name.endsWith(".json")) continue
            val decoded = runCatching {
                KitJson.decodeFromString(EdgePartitionState.serializer(), file.readText(Charsets.UTF_8))
            }.getOrNull()
            if (decoded != null && EdgeNodeAllowList.normalizeFingerprint(decoded.key.nodeFingerprint) == target) {
                file.delete()
                File(dir, "${file.name}.tmp").delete()
                if (index.remove(decoded.key.storageId) != null) indexChanged = true
            }
        }
        if (indexChanged) {
            writeIndex(index)
        }
    }

    companion object {
        private const val INDEX_FILE = "_index.json"
    }
}
