package com.agentswitch.kit.edge

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject

/**
 * Fixed safe error codes returned on remote `/edge` routes (`packages/daemon/src/edge/types.ts`).
 * Remote error payloads MUST ONLY transmit these fixed enum strings (never raw URLs, hostnames, params, or secrets).
 */
enum class EdgeErrorCode(val wire: String) {
    EDGE_DENIED("edge_denied"),
    EDGE_EXPIRED("edge_expired"),
    EDGE_SSRF_BLOCKED("edge_ssrf_blocked"),
    EDGE_REDIRECT_BLOCKED("edge_redirect_blocked"),
    EDGE_WITHHELD("edge_withheld"),
    APPROVAL_UNAVAILABLE("approval_unavailable"),
    EDGE_DISABLED("edge_disabled"),
    EDGE_UNAUTHORIZED("edge_unauthorized"),
    EDGE_FORBIDDEN("edge_forbidden"),
    EDGE_NOT_FOUND("edge_not_found"),
    EDGE_CONFLICT("edge_conflict"),
    EDGE_BAD_REQUEST("edge_bad_request"),
    EDGE_CAPABILITY_UNAVAILABLE("edge_capability_unavailable"),
    EDGE_STALE_EPOCH("edge_stale_epoch"),
    EDGE_INTERNAL_ERROR("edge_internal_error"),
    EDGE_WIFI_UNAVAILABLE("edge_wifi_unavailable"),
    EDGE_VPN_LOCKDOWN("edge_vpn_lockdown"),
    EDGE_PERMISSION_DENIED("edge_permission_denied"),
    ;

    companion object {
        private val byWire = entries.associateBy { it.wire }
        fun fromWire(value: String?): EdgeErrorCode? = value?.let(byWire::get)
    }
}

/** Fixed safe progress step codes (§1.3, #6637): arbitrary free-form step text is rejected by Daemon. */
enum class EdgeProgressStep(val wire: String) {
    STARTED("started"),
    EXECUTING("executing"),
    DNS_RESOLVED("dns_resolved"),
    TCP_CONNECTED("tcp_connected"),
    TLS_VERIFIED("tls_verified"),
    REQUEST_SENT("request_sent"),
    RESPONSE_RECEIVED("response_received"),
    REDACTING("redacting"),
    UPLOADING("uploading"),
    RECONCILING("reconciling"),
    ;

    companion object {
        private val byWire = entries.associateBy { it.wire }
        fun fromWire(value: String?): EdgeProgressStep? = value?.let(byWire::get)
    }
}

enum class EdgeRiskLevel(val wire: String, val rank: Int) {
    OBSERVE("observe", 0),
    SCOPED_READ("scoped_read", 1),
    MUTATING("mutating", 2),
    ;

    companion object {
        fun fromWire(value: String?): EdgeRiskLevel = entries.firstOrNull { it.wire == value } ?: SCOPED_READ
    }
}

enum class EdgeRuntimeStatus(val wire: String) {
    AVAILABLE("available"),
    NEEDS_USER_ACTION("needs_user_action"),
    UNAVAILABLE("unavailable"),
    ;

    companion object {
        fun fromWire(value: String?): EdgeRuntimeStatus = entries.firstOrNull { it.wire == value } ?: UNAVAILABLE
    }
}

enum class EdgeExecutionState(val wire: String, val isTerminal: Boolean) {
    PENDING_APPROVAL("pending_approval", false),
    QUEUED("queued", false),
    ACCEPTED("accepted", false),
    RUNNING("running", false),
    RECONCILING("reconciling", false),
    SUCCEEDED("succeeded", true),
    FAILED("failed", true),
    DENIED("denied", true),
    CANCELED("canceled", true),
    EXPIRED("expired", true),
    INTERRUPTED("interrupted", true),
    UNKNOWN("unknown", true),
    ;

    companion object {
        fun fromWire(value: String?): EdgeExecutionState = entries.firstOrNull { it.wire == value } ?: UNKNOWN
    }
}

class EdgeException(
    val code: EdgeErrorCode,
    val localDetail: String? = null,
    val responseReceived: Boolean = false,
    val requestSent: Boolean = false,
    val targetUnreachable: Boolean = false,
) : Exception(localDetail ?: code.wire)

@Serializable
data class EdgeCapabilityTargetSpec(
    val required: Boolean,
    val kind: String,
    val schemes: List<String>? = null,
    val identityPinning: List<String>? = null,
)

@Serializable
data class EdgeCapabilityLimits(
    val maxTimeoutSec: Int,
    val maxRequestBytes: Int,
    val maxResponseBytes: Int,
)

@Serializable
data class EdgeRuntimeAvailability(
    val status: String,
    val reason: String? = null,
)

@Serializable
data class EdgeApprovalTemplate(
    val action: String,
    val extraFields: List<String>? = null,
)

@Serializable
data class EdgeCapabilityManifest(
    val id: String,
    val version: String,
    val title: String,
    val summary: String,
    val riskFloor: String,
    val modes: List<String>,
    val cancelable: Boolean,
    val supportsStream: Boolean,
    val targetSpec: EdgeCapabilityTargetSpec,
    val authModes: List<String>,
    val limits: EdgeCapabilityLimits,
    val runtimeAvailability: EdgeRuntimeAvailability,
    val paramsSchema: JsonObject,
    val resultSchema: JsonObject,
    val approvalTemplate: EdgeApprovalTemplate,
)

@Serializable
data class EdgeActiveJobSummary(
    val jobId: String,
    val resumable: Boolean,
)

/**
 * Strict non-PII hardware/OS metadata sent on `POST /edge/providers/register` (`#7603`/`#7620`).
 * Dynamic provider metadata only — NEVER included in `manifestHash`.
 */
@Serializable
data class EdgeDeviceInfo(
    val deviceType: String,
    val model: String? = null,
    val osVersion: String? = null,
) {
    companion object {
        const val TYPE_ANDROID_PHONE = "android_phone"
        const val TYPE_ANDROID_TABLET = "android_tablet"
        const val MAX_MODEL_LENGTH = 80
        const val MAX_OS_VERSION_LENGTH = 64

        /**
         * Build sanitized non-PII Android `EdgeDeviceInfo`:
         * - `deviceType`: `"android_tablet"` when [isTablet] (`smallestScreenWidthDp >= 600`), else `"android_phone"`.
         * - `model`: deduplicated `"$manufacturer $model"` with control chars stripped and clamped to ≤ 80 chars.
         * - `osVersion`: `"Android $osRelease"` with control chars stripped and clamped to ≤ 64 chars.
         */
        fun android(
            isTablet: Boolean,
            manufacturer: String?,
            model: String?,
            osRelease: String?,
        ): EdgeDeviceInfo {
            val cleanManufacturer = sanitize(manufacturer)
            val cleanModel = sanitize(model)
            val combinedModel = when {
                cleanModel.isEmpty() -> cleanManufacturer
                cleanManufacturer.isEmpty() -> cleanModel
                cleanModel.startsWith(cleanManufacturer, ignoreCase = true) -> cleanModel
                else -> "$cleanManufacturer $cleanModel"
            }.take(MAX_MODEL_LENGTH).trim().ifEmpty { null }

            val cleanRelease = sanitize(osRelease)
            val osVersion = if (cleanRelease.isEmpty()) {
                null
            } else {
                val prefixed = if (cleanRelease.startsWith("Android", ignoreCase = true)) {
                    cleanRelease
                } else {
                    "Android $cleanRelease"
                }
                prefixed.take(MAX_OS_VERSION_LENGTH).trim().ifEmpty { null }
            }

            return EdgeDeviceInfo(
                deviceType = if (isTablet) TYPE_ANDROID_TABLET else TYPE_ANDROID_PHONE,
                model = combinedModel,
                osVersion = osVersion,
            )
        }

        internal fun sanitize(raw: String?): String {
            if (raw.isNullOrBlank()) return ""
            val sb = StringBuilder(raw.length)
            for (ch in raw) {
                when {
                    ch.isWhitespace() -> sb.append(' ')
                    !ch.isISOControl() -> sb.append(ch)
                }
            }
            return sb.toString().replace(Regex("\\s+"), " ").trim()
        }
    }
}

@Serializable
data class EdgeRegisterRequest(
    val platform: String = "android",
    val capabilities: List<EdgeCapabilityManifest>,
    val canAcceptNewJob: Boolean,
    val activeJobs: List<EdgeActiveJobSummary> = emptyList(),
    val networkEpoch: String? = null,
    val deviceInfo: EdgeDeviceInfo? = null,
)

@Serializable
data class EdgeHeartbeatRequest(
    val pairingEpoch: String,
    val connectionEpoch: String,
    val canAcceptNewJob: Boolean,
    val activeJobs: List<EdgeActiveJobSummary> = emptyList(),
    val networkEpoch: String? = null,
)

/**
 * Sanitized pending job metadata returned by `GET /edge/jobs/pending` or SSE events.
 * Strictly contains NO raw execution `params` (A1 / #6641).
 */
@Serializable
data class EdgePendingJob(
    val jobId: String,
    val providerId: String,
    val pairingEpoch: String,
    val dispatchEpoch: Int = 0,
    val execLeaseIssued: Boolean = false,
    val capabilityId: String,
    val manifestHash: String,
    val requesterScope: String,
    val requesterHandle: String? = null,
    val targetOrigin: String? = null,
    val executionState: String = "pending_approval",
    val deliveryState: String = "pending",
    val cancelRequestedAt: Long? = null,
    val createdAt: Long = 0L,
    val deadlineAt: Long = 0L,
    val effectiveRisk: String = "scoped_read",
    val method: String? = null,
    val targetIdentity: String? = null,
    val canonicalActionPath: String = "/",
    val impactSummary: String = "",
    val credentialRef: String = "none",
    val credentialVersion: String = "none",
    val paramsDigest: String = "",
    val readOnlyUnverified: Boolean = false,
    val allowApprovedPrivate: Boolean = false,
    val grantId: String? = null,
) {
    val state: EdgeExecutionState get() = EdgeExecutionState.fromWire(executionState)
    val risk: EdgeRiskLevel get() = EdgeRiskLevel.fromWire(effectiveRisk)
}

@Serializable
data class EdgePendingSnapshot(
    val snapshot: Boolean = true,
    val cursor: Long = 0L,
    val pairingEpoch: String,
    val jobs: List<EdgePendingJob> = emptyList(),
)

/** Complete mandatory frozen approval snapshot submitted to `POST /edge/jobs/:id/approval` (§2.2, #6636, #6646). */
@Serializable
data class EdgeApprovalSnapshot(
    val requesterScope: String,
    val providerId: String,
    val pairingEpoch: String,
    val capabilityId: String,
    val manifestHash: String,
    val targetOrigin: String? = null,
    val targetIdentity: String? = null,
    val networkEpoch: String? = null,
    val paramsDigest: String,
    val credentialRef: String,
    val credentialVersion: String,
    val allowApprovedPrivate: Boolean? = null,
    val expiresAt: Long,
)

@Serializable
data class EdgeApprovalRequest(
    val decision: String,
    val grantTtlSec: Int? = null,
    val snapshot: EdgeApprovalSnapshot? = null,
    val errorCode: String? = null,
)

/**
 * Server-issued one-time execution lease (#6641 / #6649 / #6661).
 * Execution MUST verify `SHA-256(UTF-8(canonicalParamsJson)) == savedApproval.paramsDigest` and parse ONLY
 * `canonicalParamsJson` (never `params`).
 */
@Serializable
data class EdgeExecLease(
    val jobId: String,
    val approvalDigest: String,
    val pairingEpoch: String,
    val dispatchEpoch: Int,
    val leaseExpiresAt: Long,
    val networkEpoch: String? = null,
    val params: JsonObject? = null,
    val canonicalParamsJson: String? = null,
)

@Serializable
data class EdgeApprovalReply(
    val ok: Boolean = false,
    val jobId: String,
    val executionState: String,
    val dispatchEpoch: Int = 0,
    val lease: EdgeExecLease? = null,
    val grantId: String? = null,
    val grantExpiresAt: Long? = null,
)

@Serializable
data class EdgeClaimRequest(
    val dispatchEpoch: Int,
    val networkEpoch: String? = null,
)

@Serializable
data class EdgeClaimReply(
    val ok: Boolean = false,
    val jobId: String,
    val executionState: String,
    val lease: EdgeExecLease,
    val grantId: String? = null,
)

@Serializable
data class EdgeProgressRequest(
    val dispatchEpoch: Int,
    val step: String,
)

@Serializable
data class EdgeTargetReachableReport(
    val origin: String,
    val status: String,
    val networkEpoch: String? = null,
)

@Serializable
data class EdgeResultRequest(
    val dispatchEpoch: Int,
    val state: String,
    val result: JsonObject? = null,
    val errorCode: String? = null,
    val targetReachable: EdgeTargetReachableReport? = null,
)

@Serializable
data class EdgeResultReply(
    val ok: Boolean = true,
    val deliveryAcked: Boolean = false,
    val alreadyTerminal: Boolean = false,
    val jobId: String,
    val executionState: String,
)

@Serializable
data class EdgeNoticeAckReply(
    val ok: Boolean = true,
    val jobId: String,
    val deliveryState: String = "delivered",
)

@Serializable
data class EdgeHeartbeatChallenge(
    val deviceId: String,
    val pairingEpoch: String,
    val connectionEpoch: String,
    val ts: Long = 0L,
)

@Serializable
data class EdgeGapNotice(
    val cursor: Long = 0L,
    val pairingEpoch: String = "",
    val requireFullReconcile: Boolean = true,
)

sealed interface EdgeStreamEvent {
    val deviceId: String? get() = null
    val pairingEpoch: String? get() = null

    data class Heartbeat(val challenge: EdgeHeartbeatChallenge) : EdgeStreamEvent {
        override val deviceId: String get() = challenge.deviceId
        override val pairingEpoch: String get() = challenge.pairingEpoch
    }
    data class Gap(val notice: EdgeGapNotice) : EdgeStreamEvent {
        override val pairingEpoch: String? get() = notice.pairingEpoch.takeIf { it.isNotBlank() }
    }
    data class JobPendingApproval(
        val seq: Long,
        val job: EdgePendingJob,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class JobQueued(
        val seq: Long,
        val job: EdgePendingJob?,
        val jobId: String = job?.jobId.orEmpty(),
        val dispatchEpoch: Int = job?.dispatchEpoch ?: 0,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class JobCanceled(
        val seq: Long,
        val jobId: String,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class JobExpired(
        val seq: Long,
        val jobId: String,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class JobUpdated(
        val seq: Long,
        val eventType: String,
        val jobId: String?,
        val payload: JsonObject,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class Revoked(
        val seq: Long?,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class TunnelOpenRequested(
        val seq: Long,
        val request: EdgeTunnelOpenRequest,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class TunnelClosed(
        val seq: Long,
        val tunnelId: String,
        val reason: String? = null,
        override val deviceId: String? = null,
        override val pairingEpoch: String? = null,
    ) : EdgeStreamEvent
    data class Ignored(val eventType: String, val raw: JsonElement?) : EdgeStreamEvent
}

object EdgeConstants {
    const val MAX_EDGE_RESULT_BYTES = 512 * 1024
    const val HARD_EDGE_REDACT_CAP_BYTES = 4 * 1024 * 1024
    const val MAX_MUTATING_GRANT_TTL_SEC = 10 * 60
    const val MAX_READ_GRANT_TTL_SEC = 24 * 60 * 60
    /** Matches Daemon's 45s mobile heartbeat freshness threshold (#6704). */
    const val DEFAULT_HEARTBEAT_STALE_MS = 45_000L
}

/**
 * Exact 11-field frozen approval snapshot passed back untouched to Daemon `POST /edge/local-approvals/:id/decision`
 * when a paired phone approves a Mac's local `pc.*` job remotely (`#7191`).
 * Never mixed with mobile `EdgePendingJob` or mobile `ExecLease` execution.
 */
@Serializable
data class EdgeLocalApprovalSnapshot(
    val capabilityId: String,
    val manifestHash: String,
    val paramsDigest: String,
    val effectiveRisk: String,
    val requesterScope: String,
    val targetOrigin: String? = null,
    val method: String? = null,
    val canonicalActionPath: String,
    val credentialRef: String,
    val credentialVersion: String,
    val pairingEpoch: String,
)

/** One pending local PC (`providerId == "local"`) Edge approval fetched from `GET /edge/local-approvals/pending` (#7191). */
@Serializable
data class EdgeLocalPendingApproval(
    val jobId: String,
    val providerId: String = "local",
    val capabilityId: String,
    val effectiveRisk: String = "scoped_read",
    val targetOrigin: String? = null,
    val targetIdentity: String? = null,
    val method: String? = null,
    val canonicalActionPath: String = "/",
    val impactSummary: String = "",
    val credentialRef: String = "none",
    val credentialVersion: String = "none",
    val requesterScope: String = "",
    val requesterHandle: String? = null,
    val pairingEpoch: String = "local",
    val manifestHash: String = "",
    val paramsDigest: String = "",
    val createdAt: Long = 0L,
    val deadlineAt: Long = 0L,
    val allowApprovedPrivate: Boolean = false,
    val readOnlyUnverified: Boolean = false,
) {
    val risk: EdgeRiskLevel get() = EdgeRiskLevel.fromWire(effectiveRisk)

    /** Returns the exact untouched 11-field snapshot required by Daemon on `decision == "approve"`. */
    fun toFrozenSnapshot(): EdgeLocalApprovalSnapshot = EdgeLocalApprovalSnapshot(
        capabilityId = capabilityId,
        manifestHash = manifestHash,
        paramsDigest = paramsDigest,
        effectiveRisk = effectiveRisk,
        requesterScope = requesterScope,
        targetOrigin = targetOrigin,
        method = method,
        canonicalActionPath = canonicalActionPath,
        credentialRef = credentialRef,
        credentialVersion = credentialVersion,
        pairingEpoch = pairingEpoch,
    )
}

@Serializable
data class EdgeLocalPendingReply(
    val enabled: Boolean = false,
    val pending: List<EdgeLocalPendingApproval> = emptyList(),
)

@Serializable
data class EdgeLocalApprovalDecisionRequest(
    val decision: String,
    val grantTtlSec: Int? = null,
    val targetIdentity: String? = null,
    val allowApprovedPrivate: Boolean? = null,
    val snapshot: EdgeLocalApprovalSnapshot? = null,
)

@Serializable
data class EdgeLocalApprovalDecisionReply(
    val ok: Boolean = false,
    val jobId: String = "",
    val executionState: String = "",
    val grantId: String? = null,
    val grantExpiresAt: Long? = null,
)
