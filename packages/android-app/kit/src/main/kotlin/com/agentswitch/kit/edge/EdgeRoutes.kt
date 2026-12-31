package com.agentswitch.kit.edge

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.SSEParser
import com.agentswitch.kit.api.URLQueryItem
import com.agentswitch.kit.api.idleGuarded
import com.agentswitch.kit.support.KitJson
import java.io.ByteArrayOutputStream
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.transformWhile
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

@Serializable
data class EdgeRegisterReply(
    val provider: JsonObject? = null,
) {
    val pairingEpoch: String?
        get() = provider?.get("pairingEpoch")?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
    val providerId: String?
        get() = provider?.get("providerId")?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
    val manifestHash: String?
        get() = provider?.get("manifestHash")?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
}

@Serializable
data class EdgeHeartbeatReply(
    val ok: Boolean = true,
    val availability: JsonObject? = null,
)

@Serializable
data class EdgeProgressReply(
    val ok: Boolean = true,
    val jobId: String = "",
    val executionState: String = "",
    val lastCompletedStep: String? = null,
)

/**
 * Explicit-null JSON bodies for `/edge/providers/register` and `/edge/heartbeat` ONLY (#6699/#6700):
 * global `KitJson` uses `explicitNulls = false`, which would omit `"networkEpoch": null` on disconnect and leave
 * Daemon holding the stale network epoch. Building explicit `JsonObject` bodies preserves `"networkEpoch": null`
 * without altering global serialization.
 */
internal fun encodeEdgeRegisterBody(request: EdgeRegisterRequest): JsonObject = buildJsonObject {
    put("platform", JsonPrimitive(request.platform))
    put(
        "capabilities",
        JsonArray(request.capabilities.map { KitJson.encodeToJsonElement(EdgeCapabilityManifest.serializer(), it) }),
    )
    put("canAcceptNewJob", JsonPrimitive(request.canAcceptNewJob))
    put(
        "activeJobs",
        JsonArray(request.activeJobs.map { KitJson.encodeToJsonElement(EdgeActiveJobSummary.serializer(), it) }),
    )
    put("networkEpoch", request.networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
    request.deviceInfo?.let { info ->
        put(
            "deviceInfo",
            buildJsonObject {
                put("deviceType", JsonPrimitive(info.deviceType))
                EdgeDeviceInfo.sanitize(info.model).take(EdgeDeviceInfo.MAX_MODEL_LENGTH).trim()
                    .takeIf { it.isNotEmpty() }
                    ?.let { put("model", JsonPrimitive(it)) }
                EdgeDeviceInfo.sanitize(info.osVersion).take(EdgeDeviceInfo.MAX_OS_VERSION_LENGTH).trim()
                    .takeIf { it.isNotEmpty() }
                    ?.let { put("osVersion", JsonPrimitive(it)) }
            },
        )
    }
}

internal fun encodeEdgeHeartbeatBody(request: EdgeHeartbeatRequest): JsonObject = buildJsonObject {
    put("pairingEpoch", JsonPrimitive(request.pairingEpoch))
    put("connectionEpoch", JsonPrimitive(request.connectionEpoch))
    put("canAcceptNewJob", JsonPrimitive(request.canAcceptNewJob))
    put(
        "activeJobs",
        JsonArray(request.activeJobs.map { KitJson.encodeToJsonElement(EdgeActiveJobSummary.serializer(), it) }),
    )
    put("networkEpoch", request.networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
}

internal fun encodeEdgeClaimBody(request: EdgeClaimRequest): JsonObject = buildJsonObject {
    put("dispatchEpoch", JsonPrimitive(request.dispatchEpoch))
    put("networkEpoch", request.networkEpoch?.let { JsonPrimitive(it) } ?: JsonNull)
}

/**
 * Explicit-null JSON encoder for `POST /edge/local-approvals/:id/decision` (`#7191`):
 * - Omits `grantTtlSec` for one-time approvals (Daemon Zod rejects `0` with `400 edge_bad_request`).
 * - Always emits all 11 frozen `snapshot` fields when present, preserving explicit `null` for `targetOrigin` & `method`
 *   so global `KitJson` (`explicitNulls = false`) never drops required nullable fields.
 */
internal fun encodeEdgeLocalApprovalDecisionBody(request: EdgeLocalApprovalDecisionRequest): JsonObject = buildJsonObject {
    put("decision", JsonPrimitive(request.decision))
    request.grantTtlSec?.takeIf { it > 0 }?.let { put("grantTtlSec", JsonPrimitive(it)) }
    if (request.targetIdentity != null) {
        put("targetIdentity", JsonPrimitive(request.targetIdentity))
    }
    if (request.allowApprovedPrivate != null) {
        put("allowApprovedPrivate", JsonPrimitive(request.allowApprovedPrivate))
    }
    request.snapshot?.let { snap ->
        put(
            "snapshot",
            buildJsonObject {
                put("capabilityId", JsonPrimitive(snap.capabilityId))
                put("manifestHash", JsonPrimitive(snap.manifestHash))
                put("paramsDigest", JsonPrimitive(snap.paramsDigest))
                put("effectiveRisk", JsonPrimitive(snap.effectiveRisk))
                put("requesterScope", JsonPrimitive(snap.requesterScope))
                put("targetOrigin", snap.targetOrigin?.let { JsonPrimitive(it) } ?: JsonNull)
                put("method", snap.method?.let { JsonPrimitive(it) } ?: JsonNull)
                put("canonicalActionPath", JsonPrimitive(snap.canonicalActionPath))
                put("credentialRef", JsonPrimitive(snap.credentialRef))
                put("credentialVersion", JsonPrimitive(snap.credentialVersion))
                put("pairingEpoch", JsonPrimitive(snap.pairingEpoch))
            },
        )
    }
}

/** Phone-only `/edge` client routes (`packages/daemon/src/api/edge.ts` §2). */
suspend fun AgentSwitchAPI.registerEdgeProvider(request: EdgeRegisterRequest): EdgeRegisterReply =
    post(listOf("edge", "providers", "register"), encodeEdgeRegisterBody(request), JsonObject.serializer(), EdgeRegisterReply.serializer())

suspend fun AgentSwitchAPI.edgeHeartbeat(request: EdgeHeartbeatRequest): EdgeHeartbeatReply =
    post(listOf("edge", "heartbeat"), encodeEdgeHeartbeatBody(request), JsonObject.serializer(), EdgeHeartbeatReply.serializer())

suspend fun AgentSwitchAPI.edgePendingJobs(): EdgePendingSnapshot =
    get(listOf("edge", "jobs", "pending"), EdgePendingSnapshot.serializer(), alone = true)

suspend fun AgentSwitchAPI.edgeNoticeAck(jobId: String): EdgeNoticeAckReply =
    send("POST", listOf("edge", "jobs", jobId, "notice-ack"), JsonObject(emptyMap()), JsonObject.serializer(), EdgeNoticeAckReply.serializer())

suspend fun AgentSwitchAPI.edgeSubmitApproval(jobId: String, request: EdgeApprovalRequest): EdgeApprovalReply =
    post(listOf("edge", "jobs", jobId, "approval"), request, EdgeApprovalRequest.serializer(), EdgeApprovalReply.serializer())

suspend fun AgentSwitchAPI.edgeClaimJob(jobId: String, dispatchEpoch: Int, networkEpoch: String? = null): EdgeClaimReply =
    post(listOf("edge", "jobs", jobId, "claim"), encodeEdgeClaimBody(EdgeClaimRequest(dispatchEpoch, networkEpoch)), JsonObject.serializer(), EdgeClaimReply.serializer())

suspend fun AgentSwitchAPI.edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep): EdgeProgressReply =
    post(listOf("edge", "jobs", jobId, "progress"), EdgeProgressRequest(dispatchEpoch, step.wire), EdgeProgressRequest.serializer(), EdgeProgressReply.serializer())

suspend fun AgentSwitchAPI.edgeSubmitResult(jobId: String, request: EdgeResultRequest): EdgeResultReply =
    post(listOf("edge", "jobs", jobId, "result"), request, EdgeResultRequest.serializer(), EdgeResultReply.serializer())

/** Phone-only remote approval routes for local PC (`providerId == "local"`) Edge jobs (`#7191`). */
suspend fun AgentSwitchAPI.edgeLocalApprovalsPending(): EdgeLocalPendingReply =
    get(listOf("edge", "local-approvals", "pending"), EdgeLocalPendingReply.serializer(), alone = true)

suspend fun AgentSwitchAPI.edgeLocalApprovalDecide(
    jobId: String,
    request: EdgeLocalApprovalDecisionRequest,
): EdgeLocalApprovalDecisionReply =
    post(
        listOf("edge", "local-approvals", jobId, "decision"),
        encodeEdgeLocalApprovalDecisionBody(request),
        JsonObject.serializer(),
        EdgeLocalApprovalDecisionReply.serializer(),
    )

/** Phone-only jump-host tunnel control routes (`Edge-v1b-Contract-7846.md` §3.2). */
suspend fun AgentSwitchAPI.edgeTunnelAccept(
    tunnelId: String,
    request: EdgeTunnelAcceptRequest,
): EdgeTunnelAcceptReply =
    post(
        listOf("edge", "tunnels", tunnelId, "accept"),
        request,
        EdgeTunnelAcceptRequest.serializer(),
        EdgeTunnelAcceptReply.serializer(),
    )

suspend fun AgentSwitchAPI.edgeTunnelClose(
    tunnelId: String,
    request: EdgeTunnelCloseRequest = EdgeTunnelCloseRequest(),
): EdgeTunnelCloseReply =
    post(
        listOf("edge", "tunnels", tunnelId, "close"),
        request,
        EdgeTunnelCloseRequest.serializer(),
        EdgeTunnelCloseReply.serializer(),
    )

/**
 * Authenticated reverse-SSE stream (`GET /edge/stream?after=S`).
 *
 * CRITICAL (§1.1 #3): Never treats `SSEParser.lastId` as a persisted cursor. Each complete event frame is parsed into
 * [EdgeStreamEvent] and delivered to [onEvent]; the caller MUST persist the event atomically BEFORE advancing its
 * partitioned cursor `S`.
 */
suspend fun AgentSwitchAPI.edgeStream(
    afterSeq: Long,
    idleTimeout: Duration = 70.seconds,
    onEvent: suspend (EdgeStreamEvent) -> Boolean,
) {
    val endpoint = endpoints.endpoint()
    val query = listOf(URLQueryItem("after", afterSeq.coerceAtLeast(0L).toString()))
    val req = request(
        method = "GET",
        endpoint = endpoint,
        path = listOf("edge", "stream"),
        query = query,
        body = null,
        accept = "text/event-stream",
        timeout = idleTimeout,
    )
    try {
        transport.stream(req) { response, body ->
            if (response.statusCode !in 200..299) {
                val data = ByteArrayOutputStream()
                body.collect { chunk -> if (data.size() < 64 * 1024) data.write(chunk) }
                AgentSwitchAPI.check(data.toByteArray(), response)
            }
            val parser = SSEParser()
            var stop = false
            AgentSwitchAPI.idleGuarded(body, limit = idleTimeout).transformWhile<ByteArray, Unit> { chunk ->
                for (msg in parser.feed(chunk)) {
                    val event = EdgeStreamParser.parse(msg.event, msg.data, msg.id)
                    if (!onEvent(event)) {
                        stop = true
                        break
                    }
                }
                !stop
            }.collect()
        }
    } catch (error: APIError) {
        if (error.isNetworkFailure) endpoints.reportFailure(endpoint)
        throw error
    }
}

object EdgeStreamParser {
    fun parse(eventType: String, data: String, idHeader: String?): EdgeStreamEvent {
        val rawElement = runCatching { KitJson.parseToJsonElement(data) }.getOrNull()
        val obj = rawElement as? JsonObject ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
        val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: idHeader?.toLongOrNull() ?: 0L
        val payload = (obj["payload"] as? JsonObject) ?: obj
        val topJobId = obj["jobId"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
        val payloadJobId = payload["jobId"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
        val resolvedJobId = payloadJobId ?: topJobId
        val envelopeDeviceId = obj["deviceId"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }
        val envelopePairingEpoch = obj["pairingEpoch"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() }

        return when (eventType) {
            "heartbeat" -> {
                val challenge = runCatching { KitJson.decodeFromJsonElement(EdgeHeartbeatChallenge.serializer(), obj) }.getOrNull()
                    ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                EdgeStreamEvent.Heartbeat(challenge)
            }
            "gap" -> {
                val notice = runCatching { KitJson.decodeFromJsonElement(EdgeGapNotice.serializer(), obj) }.getOrNull()
                    ?: EdgeGapNotice()
                EdgeStreamEvent.Gap(notice)
            }
            "job_pending_approval" -> {
                val job = decodePendingJob(payload, fallbackJobId = resolvedJobId, fallbackPairingEpoch = envelopePairingEpoch)
                    ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                EdgeStreamEvent.JobPendingApproval(
                    seq = seq,
                    job = job,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
            "job_queued" -> {
                val job = decodePendingJob(payload, fallbackJobId = resolvedJobId, fallbackPairingEpoch = envelopePairingEpoch)
                val jobId = job?.jobId ?: resolvedJobId ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                val dispatchEpoch = payload["dispatchEpoch"]?.jsonPrimitive?.intOrNull ?: job?.dispatchEpoch ?: 0
                EdgeStreamEvent.JobQueued(
                    seq = seq,
                    job = job,
                    jobId = jobId,
                    dispatchEpoch = dispatchEpoch,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
            "job_cancel_requested", "job_canceled" -> {
                val jobId = resolvedJobId ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                EdgeStreamEvent.JobCanceled(
                    seq = seq,
                    jobId = jobId,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
            "job_expired" -> {
                val jobId = resolvedJobId ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                EdgeStreamEvent.JobExpired(
                    seq = seq,
                    jobId = jobId,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
            "revoked", "device_disabled" -> {
                EdgeStreamEvent.Revoked(
                    seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: idHeader?.toLongOrNull(),
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
            "tunnel_open_requested" -> {
                val req = decodeTunnelOpenRequest(
                    payload = payload,
                    envelope = obj,
                    fallbackPairingEpoch = envelopePairingEpoch,
                ) ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                EdgeStreamEvent.TunnelOpenRequested(
                    seq = seq,
                    request = req,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
            "tunnel_closed", "tunnel_canceled", "tunnel_expired" -> {
                val tunnelId = strictNonBlankString(payload, "tunnelId")
                    ?: strictNonBlankString(obj, "tunnelId")
                    ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                val pairingEpoch = strictNonBlankString(payload, "pairingEpoch")
                    ?: strictNonBlankString(obj, "pairingEpoch")
                val reason = strictNonBlankString(payload, "reason")
                    ?: strictNonBlankString(payload, "closeReason")
                    ?: eventType
                EdgeStreamEvent.TunnelClosed(
                    seq = seq,
                    tunnelId = tunnelId,
                    reason = reason,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = pairingEpoch,
                )
            }
            else -> {
                EdgeStreamEvent.JobUpdated(
                    seq = seq,
                    eventType = eventType,
                    jobId = resolvedJobId,
                    payload = payload,
                    deviceId = envelopeDeviceId,
                    pairingEpoch = envelopePairingEpoch,
                )
            }
        }
    }

    /**
     * Shares `EdgePendingJob.serializer()` with `GET /edge/jobs/pending` (using `contentOrNull` for envelope fallbacks
     * so JSON `null` is NEVER decoded as the literal string `"null"`; #6699).
     */
    private fun decodePendingJob(
        payload: JsonObject,
        fallbackJobId: String?,
        fallbackPairingEpoch: String?,
    ): EdgePendingJob? {
        val jobId = payload["jobId"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() } ?: fallbackJobId ?: return null
        val capId = payload["capabilityId"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotBlank() } ?: return null
        val merged = LinkedHashMap(payload)
        merged["jobId"] = JsonPrimitive(jobId)
        merged["capabilityId"] = JsonPrimitive(capId)
        if (merged["providerId"]?.jsonPrimitive?.contentOrNull.isNullOrBlank()) {
            merged["providerId"] = JsonPrimitive("")
        }
        if (merged["pairingEpoch"]?.jsonPrimitive?.contentOrNull.isNullOrBlank()) {
            merged["pairingEpoch"] = JsonPrimitive(fallbackPairingEpoch ?: "")
        }
        if (merged["manifestHash"]?.jsonPrimitive?.contentOrNull == null) {
            merged["manifestHash"] = JsonPrimitive("")
        }
        if (merged["requesterScope"]?.jsonPrimitive?.contentOrNull == null) {
            merged["requesterScope"] = JsonPrimitive("")
        }
        return runCatching {
            KitJson.decodeFromJsonElement(EdgePendingJob.serializer(), JsonObject(merged))
        }.getOrNull()
    }

    /**
     * Strictly parses non-secret `tunnel_open_requested` metadata (`Edge-v1b-Contract-7846.md` §1.2, §3.2).
     * Never reads or forwards any `attachToken` field from SSE, never invents placeholder values, and strictly checks
     * JSON primitive types (`isString` for strings, `!isString` for integers) so JSON booleans/numbers like `false`/`123`
     * are NEVER coerced into requester names or labels (`#7942 ①`, `#7961`).
     */
    private fun decodeTunnelOpenRequest(
        payload: JsonObject,
        envelope: JsonObject,
        fallbackPairingEpoch: String?,
    ): EdgeTunnelOpenRequest? {
        val tunnelId = strictNonBlankString(payload, "tunnelId")
            ?: strictNonBlankString(envelope, "tunnelId")
            ?: return null
        val pairingEpoch = strictNonBlankString(payload, "pairingEpoch")
            ?: strictNonBlankString(envelope, "pairingEpoch")
            ?: return null
        val networkEpoch = strictNonBlankString(payload, "networkEpoch")
            ?: strictNonBlankString(envelope, "networkEpoch")
            ?: return null
        val requesterName = strictNonBlankString(payload, "requesterName") ?: return null
        val requesterLabel = strictNonBlankString(payload, "requesterLabel") ?: return null
        val ttlSec = strictInt(payload, "ttlSec") ?: return null
        val idleTimeoutSec = strictInt(payload, "idleTimeoutSec") ?: return null
        val expiresAt = strictLong(payload, "expiresAt") ?: return null
        if (ttlSec !in EdgeTunnelManager.MIN_TTL_SEC..EdgeTunnelManager.MAX_TTL_SEC) return null
        if (idleTimeoutSec !in EdgeTunnelManager.MIN_IDLE_TIMEOUT_SEC..EdgeTunnelManager.MAX_IDLE_TIMEOUT_SEC) return null
        if (expiresAt <= 0L) return null
        val rawDnsEl = payload["dnsServer"]
        val dnsServer = when {
            rawDnsEl == null || rawDnsEl is JsonNull -> null
            else -> strictNonBlankString(payload, "dnsServer") ?: return null
        }
        return EdgeTunnelOpenRequest(
            tunnelId = tunnelId,
            pairingEpoch = pairingEpoch,
            networkEpoch = networkEpoch,
            requesterName = requesterName,
            requesterLabel = requesterLabel,
            ttlSec = ttlSec,
            idleTimeoutSec = idleTimeoutSec,
            expiresAt = expiresAt,
            dnsServer = dnsServer,
        )
    }

    private fun strictNonBlankString(obj: JsonObject, key: String): String? {
        val prim = obj[key] as? JsonPrimitive ?: return null
        if (!prim.isString) return null
        return prim.content.trim().takeIf { it.isNotEmpty() }
    }

    private fun strictInt(obj: JsonObject, key: String): Int? {
        val prim = obj[key] as? JsonPrimitive ?: return null
        if (prim.isString) return null
        return prim.intOrNull
    }

    private fun strictLong(obj: JsonObject, key: String): Long? {
        val prim = obj[key] as? JsonPrimitive ?: return null
        if (prim.isString) return null
        return prim.longOrNull
    }
}
