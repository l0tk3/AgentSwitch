package com.agentswitch.kit.edge

import com.agentswitch.kit.support.KitJson
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer

/**
 * Per-node outgoing mobile Edge Tools authorization (`#7191` provider sovereignty).
 *
 * Each paired Mac/PC node defaults to OFF (`enabled = false`) and is bound to `(nodeFingerprint, deviceId, pairingEpoch)`:
 * - Upgrade from legacy global `edge.enabled` stays fail-closed (no node auto-enabled).
 * - Re-pairing with a different `deviceId` stays OFF until explicitly enabled again.
 * - Server `pairingEpoch` rotation while enabled immediately resets `enabled = false` and clears `pairingEpoch`.
 */
@Serializable
data class EdgeNodePermission(
    val enabled: Boolean = false,
    val deviceId: String,
    val pairingEpoch: String? = null,
    val updatedAt: Long = 0L,
)

object EdgeNodeAllowList {
    private val mapSerializer = MapSerializer(String.serializer(), EdgeNodePermission.serializer())

    /** Canonical lowercase key for a paired node's TLS certificate fingerprint. */
    fun normalizeFingerprint(nodeFingerprint: String): String = nodeFingerprint.trim().lowercase()

    /** Fail-closed decode: missing, blank, or corrupted JSON returns an empty allow-list (all nodes OFF). */
    fun decode(rawJson: String?): Map<String, EdgeNodePermission> {
        if (rawJson.isNullOrBlank()) return emptyMap()
        val parsed = runCatching { KitJson.decodeFromString(mapSerializer, rawJson) }.getOrNull() ?: return emptyMap()
        val out = LinkedHashMap<String, EdgeNodePermission>(parsed.size)
        for ((rawKey, value) in parsed) {
            val key = normalizeFingerprint(rawKey)
            if (key.isEmpty() || value.deviceId.isBlank()) continue
            out[key] = value.copy(pairingEpoch = value.pairingEpoch?.takeIf { it.isNotBlank() })
        }
        return out
    }

    fun encode(entries: Map<String, EdgeNodePermission>): String {
        val normalized = LinkedHashMap<String, EdgeNodePermission>(entries.size)
        for ((rawKey, value) in entries) {
            val key = normalizeFingerprint(rawKey)
            if (key.isEmpty() || value.deviceId.isBlank()) continue
            normalized[key] = value.copy(pairingEpoch = value.pairingEpoch?.takeIf { it.isNotBlank() })
        }
        return KitJson.encodeToString(mapSerializer, normalized)
    }

    /** True ONLY iff this exact `(nodeFingerprint, deviceId)` is explicitly enabled. */
    fun isNodeEnabled(
        entries: Map<String, EdgeNodePermission>,
        nodeFingerprint: String,
        deviceId: String,
    ): Boolean {
        val key = normalizeFingerprint(nodeFingerprint)
        if (key.isEmpty() || deviceId.isBlank()) return false
        val entry = entries[key] ?: return false
        return entry.enabled && entry.deviceId == deviceId
    }

    fun entryFor(entries: Map<String, EdgeNodePermission>, nodeFingerprint: String): EdgeNodePermission? {
        val key = normalizeFingerprint(nodeFingerprint)
        return if (key.isEmpty()) null else entries[key]
    }

    fun setNodeEnabled(
        entries: Map<String, EdgeNodePermission>,
        nodeFingerprint: String,
        deviceId: String,
        enabled: Boolean,
        nowMs: Long = System.currentTimeMillis(),
    ): Map<String, EdgeNodePermission> {
        val key = normalizeFingerprint(nodeFingerprint)
        if (key.isEmpty() || deviceId.isBlank()) return entries
        val existing = entries[key]
        val keptEpoch = if (enabled && existing != null && existing.enabled && existing.deviceId == deviceId) {
            existing.pairingEpoch
        } else {
            null
        }
        return entries + (key to EdgeNodePermission(
            enabled = enabled,
            deviceId = deviceId,
            pairingEpoch = keptEpoch,
            updatedAt = nowMs,
        ))
    }

    fun removeNode(
        entries: Map<String, EdgeNodePermission>,
        nodeFingerprint: String,
    ): Map<String, EdgeNodePermission> {
        val key = normalizeFingerprint(nodeFingerprint)
        if (key.isEmpty()) return entries
        return entries - key
    }

    sealed interface PairingEpochOutcome {
        data class Allowed(val entries: Map<String, EdgeNodePermission>, val persistedChange: Boolean) : PairingEpochOutcome
        data class RotatedReset(val entries: Map<String, EdgeNodePermission>) : PairingEpochOutcome
        data object NotEnabled : PairingEpochOutcome
    }

    /**
     * Binds `pairingEpoch` on the first successful registration for an enabled `(nodeFingerprint, deviceId)`.
     * If `pairingEpoch` was ALREADY bound and differs from [serverPairingEpoch], resets `enabled = false` and clears
     * `pairingEpoch` immediately (fail-closed on re-pair / epoch rotation; `#7191`).
     */
    fun verifyOrBindPairingEpoch(
        entries: Map<String, EdgeNodePermission>,
        nodeFingerprint: String,
        deviceId: String,
        serverPairingEpoch: String,
        nowMs: Long = System.currentTimeMillis(),
    ): PairingEpochOutcome {
        val key = normalizeFingerprint(nodeFingerprint)
        val epoch = serverPairingEpoch.trim()
        if (key.isEmpty() || deviceId.isBlank() || epoch.isEmpty()) return PairingEpochOutcome.NotEnabled
        val existing = entries[key] ?: return PairingEpochOutcome.NotEnabled
        if (!existing.enabled || existing.deviceId != deviceId) return PairingEpochOutcome.NotEnabled
        val bound = existing.pairingEpoch?.takeIf { it.isNotBlank() }
        return when {
            bound == null -> PairingEpochOutcome.Allowed(
                entries = entries + (key to existing.copy(pairingEpoch = epoch, updatedAt = nowMs)),
                persistedChange = true,
            )
            bound == epoch -> PairingEpochOutcome.Allowed(entries = entries, persistedChange = false)
            else -> PairingEpochOutcome.RotatedReset(
                entries = entries + (key to EdgeNodePermission(
                    enabled = false,
                    deviceId = deviceId,
                    pairingEpoch = null,
                    updatedAt = nowMs,
                )),
            )
        }
    }
}
