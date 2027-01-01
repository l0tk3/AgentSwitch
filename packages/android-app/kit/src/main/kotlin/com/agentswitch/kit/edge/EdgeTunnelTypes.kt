package com.agentswitch.kit.edge

import com.agentswitch.kit.api.AgentSwitchAPI
import kotlinx.serialization.Serializable

/** Non-terminal and terminal lifecycle states of an in-memory jump-host tunnel (`Edge-v1b-Contract-7846.md` §1.3, §4.1). */
enum class EdgeTunnelState(val wire: String, val isTerminal: Boolean) {
    PENDING_APPROVAL("pending_approval", false),
    ACCEPTED("accepted", false),
    OPENING("opening", false),
    ACTIVE("active", false),
    CLOSING("closing", false),
    CLOSED("closed", true),
    ;
}

/** Fixed error codes returned in `0x03 OPEN_ERR` frames (`Edge-v1b-Contract-7846.md` §2.2). */
enum class EdgeTunnelOpenErrorCode(val wire: String) {
    ACL_DENIED("acl_denied"),
    WIFI_UNAVAILABLE("wifi_unavailable"),
    VPN_LOCKDOWN("vpn_lockdown"),
    DNS_FAILED("dns_failed"),
    REFUSED("refused"),
    TIMEOUT("timeout"),
    UNREACHABLE("unreachable"),
    PERM_DENIED("perm_denied"),
    LIMIT_EXCEEDED("limit_exceeded"),
    INTERNAL("internal"),
    ;

    companion object {
        private val byWire = entries.associateBy { it.wire }
        fun fromWire(value: String?): EdgeTunnelOpenErrorCode? = value?.let(byWire::get)
    }
}

/** Allowed destination egress scope for an in-memory jump-host tunnel (`Edge-Public-Egress-Spec-8076.md` §0, §3). */
enum class EdgeTunnelEgressMode(val wire: String) {
    LAN_ONLY("lan_only"),
    PUBLIC_ONLY("public_only"),
    LAN_AND_PUBLIC("lan_and_public"),
    ;

    val allowsPublic: Boolean get() = this != LAN_ONLY
    val allowsLan: Boolean get() = this != PUBLIC_ONLY

    companion object {
        private val byWire = entries.associateBy { it.wire }
        fun fromWire(value: String?): EdgeTunnelEgressMode? = value?.trim()?.let(byWire::get)
    }
}

/** Fixed 1-byte reason codes for `0x09 RST` frames (`Edge-v1b-Contract-7846.md` §2.2). */
enum class EdgeTunnelRstReason(val byteValue: Byte, val wire: String) {
    EOF(0x00, "eof"),
    RESET(0x01, "reset"),
    IDLE_TIMEOUT(0x02, "idle_timeout"),
    ACL_DENIED(0x03, "acl_denied"),
    TUNNEL_CLOSING(0x04, "tunnel_closing"),
    PROTOCOL_ERROR(0x05, "protocol_error"),
    ;

    companion object {
        private val byByte = entries.associateBy { it.byteValue }
        fun fromByte(value: Byte): EdgeTunnelRstReason? = byByte[value]
    }
}

/**
 * Non-secret tunnel approval request delivered on SSE `tunnel_open_requested` (`Edge-v1b-Contract-7846.md` §1.2, §3.2).
 * NEVER carries `attachToken`. All informed-consent fields are required (no silent placeholder defaults).
 */
@Serializable
data class EdgeTunnelOpenRequest(
    val tunnelId: String,
    val pairingEpoch: String,
    val networkEpoch: String,
    val requesterName: String,
    val requesterLabel: String,
    val ttlSec: Int,
    val idleTimeoutSec: Int,
    val expiresAt: Long,
    val dnsServer: String? = null,
)

@Serializable
data class EdgeTunnelAcceptRequest(
    val decision: String,
    val errorCode: String? = null,
    val pairingEpoch: String,
    val networkEpoch: String? = null,
    val allowedSubnet: String? = null,
    val egressMode: String? = null,
)

/**
 * Synchronous response to `POST /edge/tunnels/:id/accept` (§1.2, §3.2).
 * [attachToken] is single-use, kept strictly in memory, sent ONLY in `X-Edge-Tunnel-Token`, and NEVER logged or persisted.
 */
@Serializable
data class EdgeTunnelAcceptReply(
    val ok: Boolean = false,
    val tunnelId: String = "",
    val attachToken: String? = null,
    val wsPath: String = "/edge/tunnel/ws",
    val expiresAt: Long = 0L,
    val idleTimeoutSec: Int = 0,
    val egressMode: String? = null,
) {
    override fun toString(): String =
        "EdgeTunnelAcceptReply(ok=$ok, tunnelId=$tunnelId, wsPath=$wsPath, expiresAt=$expiresAt, idleTimeoutSec=$idleTimeoutSec, egressMode=$egressMode)"
}

@Serializable
data class EdgeTunnelCloseRequest(
    val reason: String? = null,
    val pairingEpoch: String? = null,
)

@Serializable
data class EdgeTunnelCloseReply(
    val ok: Boolean = true,
    val tunnelId: String = "",
    val state: String = "closed",
)

@Serializable
data class EdgeTunnelOpenPayload(
    val host: String,
    val port: Int,
    val hostType: String,
)

@Serializable
data class EdgeTunnelOpenOkPayload(
    val connectedIp: String,
    val connectedPort: Int,
)

@Serializable
data class EdgeTunnelOpenErrPayload(
    val code: String,
)

/** Non-secret UI view of one in-memory tunnel (NEVER exposes `attachToken`). */
data class EdgeTunnelUiItem(
    val tunnelId: String,
    val state: EdgeTunnelState,
    val requesterName: String,
    val requesterLabel: String,
    val allowedSubnet: String?,
    val egressMode: EdgeTunnelEgressMode = EdgeTunnelEgressMode.LAN_ONLY,
    val canOptIntoPublicEgress: Boolean = false,
    val publicEgressEpoch: Long = 0L,
    val networkTransport: String = "unknown",
    val networkEpoch: String,
    val ttlSec: Int,
    val idleTimeoutSec: Int,
    val dnsServer: String?,
    val activeStreams: Int,
    val bytesIn: Long,
    val bytesOut: Long,
    val approvalRemainingMs: Long,
    val expiresAt: Long,
    val keepAliveInBackground: Boolean = false,
    val isHotspotLan: Boolean = false,
)

data class EdgeTunnelSnapshot(
    val pendingApproval: EdgeTunnelUiItem? = null,
    val activeTunnels: List<EdgeTunnelUiItem> = emptyList(),
    val lastCloseReason: String? = null,
    val closeEventSeq: Long = 0L,
) {
    val primaryActive: EdgeTunnelUiItem? get() = activeTunnels.firstOrNull()
}

/** Minimal WebSocket transport interface for deterministic `:kit` tests and OkHttp production wiring. */
interface EdgeTunnelWebSocket {
    fun sendBinary(bytes: ByteArray): Boolean
    fun close(code: Int, reason: String = ""): Boolean
    fun cancel()
    fun queueSize(): Long = 0L
}

interface EdgeTunnelWebSocketListener {
    fun onOpen(socket: EdgeTunnelWebSocket)
    fun onBinaryMessage(socket: EdgeTunnelWebSocket, bytes: ByteArray)
    fun onTextMessage(socket: EdgeTunnelWebSocket, text: String) {}
    fun onClosing(socket: EdgeTunnelWebSocket, code: Int, reason: String) {}
    fun onClosed(socket: EdgeTunnelWebSocket, code: Int, reason: String)
    fun onFailure(socket: EdgeTunnelWebSocket, error: Throwable, responseCode: Int?)
}

fun interface EdgeTunnelWebSocketConnector {
    suspend fun connect(
        api: AgentSwitchAPI,
        wsPath: String,
        headers: Map<String, String>,
        connectTimeoutMs: Long,
        listener: EdgeTunnelWebSocketListener,
    ): EdgeTunnelWebSocket
}
