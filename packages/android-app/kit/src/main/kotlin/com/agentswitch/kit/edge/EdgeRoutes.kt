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
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull

@Serializable
data class EdgeRegisterReply(
    val provider: JsonObject? = null,
) {
    val pairingEpoch: String?
        get() = provider?.get("pairingEpoch")?.jsonPrimitive?.content?.takeIf { it.isNotBlank() }
    val providerId: String?
        get() = provider?.get("providerId")?.jsonPrimitive?.content?.takeIf { it.isNotBlank() }
    val manifestHash: String?
        get() = provider?.get("manifestHash")?.jsonPrimitive?.content?.takeIf { it.isNotBlank() }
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

/** Phone-only `/edge` client routes (`packages/daemon/src/api/edge.ts` §2). */
suspend fun AgentSwitchAPI.registerEdgeProvider(request: EdgeRegisterRequest): EdgeRegisterReply =
    post(listOf("edge", "providers", "register"), request, EdgeRegisterRequest.serializer(), EdgeRegisterReply.serializer())

suspend fun AgentSwitchAPI.edgeHeartbeat(request: EdgeHeartbeatRequest): EdgeHeartbeatReply =
    post(listOf("edge", "heartbeat"), request, EdgeHeartbeatRequest.serializer(), EdgeHeartbeatReply.serializer())

suspend fun AgentSwitchAPI.edgePendingJobs(): EdgePendingSnapshot =
    get(listOf("edge", "jobs", "pending"), EdgePendingSnapshot.serializer(), alone = true)

suspend fun AgentSwitchAPI.edgeNoticeAck(jobId: String): EdgeNoticeAckReply =
    send("POST", listOf("edge", "jobs", jobId, "notice-ack"), JsonObject(emptyMap()), JsonObject.serializer(), EdgeNoticeAckReply.serializer())

suspend fun AgentSwitchAPI.edgeSubmitApproval(jobId: String, request: EdgeApprovalRequest): EdgeApprovalReply =
    post(listOf("edge", "jobs", jobId, "approval"), request, EdgeApprovalRequest.serializer(), EdgeApprovalReply.serializer())

suspend fun AgentSwitchAPI.edgeClaimJob(jobId: String, dispatchEpoch: Int): EdgeClaimReply =
    post(listOf("edge", "jobs", jobId, "claim"), EdgeClaimRequest(dispatchEpoch), EdgeClaimRequest.serializer(), EdgeClaimReply.serializer())

suspend fun AgentSwitchAPI.edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep): EdgeProgressReply =
    post(listOf("edge", "jobs", jobId, "progress"), EdgeProgressRequest(dispatchEpoch, step.wire), EdgeProgressRequest.serializer(), EdgeProgressReply.serializer())

suspend fun AgentSwitchAPI.edgeSubmitResult(jobId: String, request: EdgeResultRequest): EdgeResultReply =
    post(listOf("edge", "jobs", jobId, "result"), request, EdgeResultRequest.serializer(), EdgeResultReply.serializer())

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
            "job_pending_approval", "job_queued" -> {
                val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: idHeader?.toLongOrNull() ?: 0L
                val payload = (obj["payload"] as? JsonObject) ?: obj
                val job = decodePendingJob(payload, fallbackJobId = obj["jobId"]?.jsonPrimitive?.content, fallbackPairingEpoch = obj["pairingEpoch"]?.jsonPrimitive?.content)
                    ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                if (eventType == "job_pending_approval") EdgeStreamEvent.JobPendingApproval(seq, job)
                else EdgeStreamEvent.JobQueued(seq, job)
            }
            "job_canceled" -> {
                val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: idHeader?.toLongOrNull() ?: 0L
                val payload = (obj["payload"] as? JsonObject) ?: obj
                val jobId = obj["jobId"]?.jsonPrimitive?.content
                    ?: payload["jobId"]?.jsonPrimitive?.content
                    ?: return EdgeStreamEvent.Ignored(eventType, rawElement)
                EdgeStreamEvent.JobCanceled(seq, jobId)
            }
            "revoked" -> {
                val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: idHeader?.toLongOrNull()
                EdgeStreamEvent.Revoked(seq)
            }
            else -> {
                val seq = obj["seq"]?.jsonPrimitive?.longOrNull ?: idHeader?.toLongOrNull() ?: 0L
                val payload = (obj["payload"] as? JsonObject) ?: obj
                val jobId = obj["jobId"]?.jsonPrimitive?.content ?: payload["jobId"]?.jsonPrimitive?.content
                EdgeStreamEvent.JobUpdated(seq, eventType, jobId, payload)
            }
        }
    }

    private fun decodePendingJob(
        payload: JsonObject,
        fallbackJobId: String?,
        fallbackPairingEpoch: String?,
    ): EdgePendingJob? {
        val jobId = payload["jobId"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() } ?: fallbackJobId ?: return null
        val providerId = payload["providerId"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() } ?: ""
        val pairingEpoch = payload["pairingEpoch"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() } ?: fallbackPairingEpoch ?: ""
        val capabilityId = payload["capabilityId"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() } ?: return null
        val manifestHash = payload["manifestHash"]?.jsonPrimitive?.content ?: ""
        val requesterScope = payload["requesterScope"]?.jsonPrimitive?.content ?: ""
        return EdgePendingJob(
            jobId = jobId,
            providerId = providerId,
            pairingEpoch = pairingEpoch,
            dispatchEpoch = payload["dispatchEpoch"]?.jsonPrimitive?.intOrNull ?: 0,
            execLeaseIssued = payload["execLeaseIssued"]?.jsonPrimitive?.booleanOrNull ?: false,
            capabilityId = capabilityId,
            manifestHash = manifestHash,
            requesterScope = requesterScope,
            requesterHandle = payload["requesterHandle"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() },
            targetOrigin = payload["targetOrigin"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() },
            executionState = payload["executionState"]?.jsonPrimitive?.content ?: "pending_approval",
            deliveryState = payload["deliveryState"]?.jsonPrimitive?.content ?: "pending",
            cancelRequestedAt = payload["cancelRequestedAt"]?.jsonPrimitive?.longOrNull,
            createdAt = payload["createdAt"]?.jsonPrimitive?.longOrNull ?: 0L,
            deadlineAt = payload["deadlineAt"]?.jsonPrimitive?.longOrNull ?: 0L,
            effectiveRisk = payload["effectiveRisk"]?.jsonPrimitive?.content ?: "scoped_read",
            method = payload["method"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() },
            targetIdentity = payload["targetIdentity"]?.jsonPrimitive?.content?.takeIf { it.isNotBlank() },
            canonicalActionPath = payload["canonicalActionPath"]?.jsonPrimitive?.content ?: "/",
            impactSummary = payload["impactSummary"]?.jsonPrimitive?.content ?: "",
            credentialRef = payload["credentialRef"]?.jsonPrimitive?.content ?: "none",
            credentialVersion = payload["credentialVersion"]?.jsonPrimitive?.content ?: "none",
            paramsDigest = payload["paramsDigest"]?.jsonPrimitive?.content ?: "",
            readOnlyUnverified = payload["readOnlyUnverified"]?.jsonPrimitive?.booleanOrNull ?: false,
        )
    }
}
