package com.agentswitch.kit.edge

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.PinnedSessionTransport
import java.io.EOFException
import java.io.IOException
import java.net.ConnectException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NoRouteToHostException
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.time.Duration.Companion.milliseconds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import okio.ByteString.Companion.toByteString

/**
 * Production OkHttp WebSocket connector reusing [PinnedSessionTransport]'s paired TLS pin and direct route
 * (`Edge-v1b-Contract-7846.md` §1.2, §2). Sends `attachToken` strictly via `X-Edge-Tunnel-Token` header (NEVER query).
 */
class OkHttpEdgeTunnelWebSocketConnector : EdgeTunnelWebSocketConnector {
    override suspend fun connect(
        api: AgentSwitchAPI,
        wsPath: String,
        headers: Map<String, String>,
        connectTimeoutMs: Long,
        listener: EdgeTunnelWebSocketListener,
    ): EdgeTunnelWebSocket {
        val segments = parseSafeRelativeWsSegments(wsPath)
        val pinned = api.transport as? PinnedSessionTransport
            ?: throw EdgeException(EdgeErrorCode.EDGE_INTERNAL_ERROR, "WebSocket requires PinnedSessionTransport")
        val endpoint = api.endpoints.endpoint()
        val baseReq = api.request(
            method = "GET",
            endpoint = endpoint,
            path = segments,
            query = emptyList(),
            body = null,
            accept = "*/*",
            timeout = connectTimeoutMs.coerceAtLeast(1_000L).milliseconds,
        )
        val mergedHeaders = LinkedHashMap<String, String>(baseReq.headers.size + headers.size).apply {
            putAll(baseReq.headers)
            putAll(headers)
        }
        val wsReq = baseReq.copy(headers = mergedHeaders)
        val wrapperRef = java.util.concurrent.atomic.AtomicReference<EdgeTunnelWebSocket?>(null)
        val okWs = pinned.openWebSocket(
            wsReq,
            object : WebSocketListener() {
                private fun wrap(ws: WebSocket): EdgeTunnelWebSocket =
                    wrapperRef.get() ?: OkHttpWebSocketAdapter(ws).also { wrapperRef.compareAndSet(null, it) }

                override fun onOpen(webSocket: WebSocket, response: Response) {
                    listener.onOpen(wrap(webSocket))
                }

                override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                    listener.onBinaryMessage(wrap(webSocket), bytes.toByteArray())
                }

                override fun onMessage(webSocket: WebSocket, text: String) {
                    listener.onTextMessage(wrap(webSocket), text)
                }

                override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                    listener.onClosing(wrap(webSocket), code, reason)
                }

                override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                    listener.onClosed(wrap(webSocket), code, reason)
                }

                override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                    listener.onFailure(wrap(webSocket), t, response?.code)
                }
            },
        )
        return wrapperRef.get() ?: OkHttpWebSocketAdapter(okWs).also { wrapperRef.compareAndSet(null, it) }
    }

    private class OkHttpWebSocketAdapter(private val ws: WebSocket) : EdgeTunnelWebSocket {
        override fun sendBinary(bytes: ByteArray): Boolean = ws.send(bytes.toByteString())
        override fun close(code: Int, reason: String): Boolean = ws.close(code, reason)
        override fun cancel() = ws.cancel()
        override fun queueSize(): Long = ws.queueSize()
    }

    companion object {
        const val EXPECTED_WS_PATH: String = "/edge/tunnel/ws"

        internal fun parseSafeRelativeWsSegments(wsPath: String): List<String> {
            val trimmed = wsPath.trim()
            if (trimmed != EXPECTED_WS_PATH) {
                throw EdgeException(EdgeErrorCode.EDGE_BAD_REQUEST, "tunnel wsPath must be exactly $EXPECTED_WS_PATH")
            }
            return listOf("edge", "tunnel", "ws")
        }
    }
}

/**
 * Strictly in-memory reverse jump-host L4 TCP tunnel manager for Android (`Edge-v1b-Contract-7846.md` Rev 5).
 *
 * Security & lifecycle invariants:
 * - Default OFF / explicit foreground user approval for EVERY tunnel (`pending_approval` -> `accepted` -> `opening` -> `active`).
 * - Strictly in-memory (ZERO disk/SQLite persistence; cold start restores 0 tunnels) and completely decoupled from
 *   short-job `canAcceptNewJob` slots; max 2 non-terminal tunnels globally.
 * - Independent sleep-inclusive, NTP-immune monotonic clock (`bootMonoMs`, backed by `SystemClock.elapsedRealtime()` on
 *   Android) with fail-closed revocation (`clock_untrusted`) if the clock throws, returns < 0, or moves backwards.
 * - Synchronous inline `assertFresh()` runs FIRST at every entry point and callback (ahead of timers and before updating
 *   `lastActivityMonoMs` or `lastPongMonoMs`) so post-sleep wake callbacks forward 0 bytes and perform 0 renewal.
 * - Independent phone-side Hard ACL + physical Wi-Fi RFC 1035 DNS (zero `getaddrinfo` fallback) + pinned IP dial +
 *   post-connect `verifyConnectedPeer` on every `OPEN` frame.
 * - Zero leaked sockets, FDs, WebSockets, or watchdog timers across Stop, deny, timeout, lock, background, network
 *   change, Wi-Fi loss, revocation, clock fault, or repeated/concurrent `close()`.
 */
class EdgeTunnelManager(
    private val scope: CoroutineScope,
    private val networkProvider: () -> EdgeNetworkBinding?,
    private val forbiddenPortsProvider: () -> Set<Int> = { EdgeSsrfGuard.DEFAULT_CONTROL_PORTS },
    private val bootMonoMs: () -> Long,
    private val wallNowMs: () -> Long = System::currentTimeMillis,
    private val wsConnector: EdgeTunnelWebSocketConnector = OkHttpEdgeTunnelWebSocketConnector(),
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val watchdogIntervalMs: Long = DEFAULT_WATCHDOG_INTERVAL_MS,
    private val dialConnectTimeoutMs: Int = DEFAULT_DIAL_CONNECT_TIMEOUT_MS,
    private val dnsQueryTimeoutMs: Int = DEFAULT_DNS_QUERY_TIMEOUT_MS,
    /** Tests ONLY: allow dialing local loopback test servers on non-control ports (empty in production). */
    private val testAllowedLoopbackTargets: Set<String> = emptySet(),
    /** Tests ONLY: allow dialing local loopback test servers as simulated public unicast targets (empty in production). */
    private val testAllowedPublicLoopbackTargets: Set<String> = emptySet(),
    /** Tests ONLY: optional override for DNS server port (default 53). */
    private val testDnsPort: Int = 53,
    /** Tests ONLY: optional explicit DNS server override when testing local loopback DNS servers. */
    private val testAllowLoopbackDnsServer: Boolean = false,
    private val onStateChanged: (EdgeTunnelSnapshot) -> Unit = {},
) {
    private val stateLock = Any()

    // Fail-closed sleep-inclusive monotonic clock tracker.
    private var lastBootMonoSample: Long = Long.MIN_VALUE
    @Volatile
    private var clockUntrusted: Boolean = false

    private var gate: EdgeGateState = EdgeGateState()
    /** True ONLY while Android's `FollowService` foreground hold is actively running (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.2). */
    private var backgroundServiceActive: Boolean = false
    /** Master Settings opt-in (`Edge-Public-Egress-Spec-8076.md` §0; default false). */
    private var allowPublicEgress: Boolean = false
    /** Monotonic toggle epoch incremented on every master-switch transition to invalidate stale UI callbacks (#8081 ①, #8083 5). */
    private var publicEgressEpoch: Long = 0L
    private val tunnels = LinkedHashMap<String, TunnelSession>()
    // Bounded in-memory tombstones so stopped/denied/closed tunnelIds can never be re-queued on duplicate SSE (#7947 A1).
    private val closedTunnelIds = LinkedHashSet<String>()
    private var lastCloseReason: String? = null
    private var closeEventSeq: Long = 0L
    private var watchdogJob: Job? = null
    private val pingNonceCounter = AtomicLong(0L)

    // Test-observable counters/inspectors.
    val activeNonTerminalCount: Int
        get() = synchronized(stateLock) { tunnels.size }

    val hasWatchdogRunning: Boolean
        get() = synchronized(stateLock) { watchdogJob?.isActive == true }

    fun snapshot(): EdgeTunnelSnapshot {
        val (snap, teardowns) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val plans = assertFreshLocked(nowMono)
            buildSnapshotLocked(nowMono) to plans
        }
        executeTeardowns(teardowns)
        return snap
    }

    /** Inline wake check (`ON_RESUME`, screen-on, user-present) ahead of periodic timers (§4.2). */
    fun onWake() {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = assertFreshLocked(nowMono)
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /** Manual/watchdog sweep — safe to call at any time. */
    fun sweep() {
        val (plans, pings, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = assertFreshLocked(nowMono)
            val pingFrames = ArrayList<Pair<EdgeTunnelWebSocket, ByteArray>>()
            if (nowMono != null) {
                for (session in tunnels.values) {
                    if (session.state == EdgeTunnelState.ACTIVE) {
                        val ws = session.ws
                        if (ws != null && nowMono - session.lastPingSentMonoMs >= PING_INTERVAL_MS) {
                            session.lastPingSentMonoMs = nowMono
                            val nonce = pingNonceCounter.incrementAndGet()
                            pingFrames.add(ws to EdgeTunnelCodec.encodePing(nonce))
                        }
                    }
                }
            }
            Quad(td, pingFrames, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        for ((ws, frame) in pings) {
            runCatching { ws.sendBinary(frame) }
        }
        if (changed) onStateChanged(snap)
    }

    /**
     * Update foreground/lock/enabled gate (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.2):
     * - ALL `PENDING_APPROVAL` requests are immediately rejected on background/lock/disable.
     * - Foreground-only tunnels (`keepAliveInBackground == false`) are immediately revoked on background/lock.
     * - Opted-in tunnels (`keepAliveInBackground == true`) survive background/lock ONLY while
     *   `backgroundServiceActive == true && enabled && localNetwork == granted && wifi.available && !vpnLockdown`.
     */
    fun onGateChanged(next: EdgeGateState) {
        val (plans, changed, snap) = synchronized(stateLock) {
            gate = next
            val nowMono = sampleBootMonoLocked()
            val td = assertFreshLocked(nowMono)
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /**
     * Report whether the OS foreground keep-alive service (`FollowService`) is actively holding the process
     * (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.2–§1.3). Flipping `true -> false` while backgrounded/locked immediately
     * revokes opted-in tunnels fail-closed with `background_service_stopped`.
     */
    fun updateBackgroundService(active: Boolean) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val dropped = backgroundServiceActive && !active
            backgroundServiceActive = active
            val nowMono = sampleBootMonoLocked()
            val td = assertFreshLocked(nowMono, serviceJustDropped = dropped)
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /**
     * Update the phone Settings master switch for cellular/public tunnel egress (`Edge-Public-Egress-Spec-8076.md` §0, §3).
     * - Increments [publicEgressEpoch] on every transition so stale UI toggles or delayed click callbacks can NEVER
     *   silently re-authorize public egress after an OFF -> ON bounce (`#8081 ①`, `#8083 5)`).
     * - Turning `true -> false` immediately revokes ALL pending, in-flight (`ACCEPTED`/`OPENING`), and `ACTIVE` tunnels
     *   whose `egressMode != LAN_ONLY` with `reason = "egress_disabled"` (`notifyServer = true`), leaving `LAN_ONLY`
     *   tunnels untouched.
     */
    fun updateAllowPublicEgress(enabled: Boolean) {
        val (plans, changed, snap) = synchronized(stateLock) {
            if (allowPublicEgress == enabled) {
                return@synchronized Triple(emptyList<TeardownPlan>(), false, buildSnapshotLocked(sampleBootMonoNoMutateLocked()))
            }
            allowPublicEgress = enabled
            publicEgressEpoch += 1L
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            if (!enabled) {
                val iter = tunnels.values.iterator()
                while (iter.hasNext()) {
                    val s = iter.next()
                    if (s.egressMode != EdgeTunnelEgressMode.LAN_ONLY) {
                        iter.remove()
                        td.add(
                            detachSessionLocked(
                                session = s,
                                reason = "egress_disabled",
                                notifyServer = true,
                                sendDenyDecision = s.state == EdgeTunnelState.PENDING_APPROVAL,
                            ),
                        )
                    }
                }
                if (tunnels.isEmpty()) stopWatchdogLocked()
            }
            Triple(td, true, buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /** Revoke all LAN-capable tunnels (`LAN_ONLY` / `LAN_AND_PUBLIC`) when OS local-network permission is denied, sparing pure `PUBLIC_ONLY`. */
    fun onLocalNetworkPermissionDenied() {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            val iter = tunnels.values.iterator()
            while (iter.hasNext()) {
                val s = iter.next()
                if (s.egressMode.allowsLan) {
                    iter.remove()
                    td.add(
                        detachSessionLocked(
                            session = s,
                            reason = EdgeErrorCode.EDGE_PERMISSION_DENIED.wire,
                            notifyServer = true,
                            sendDenyDecision = s.state == EdgeTunnelState.PENDING_APPROVAL,
                        ),
                    )
                }
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /** Called on any network change or Wi-Fi loss; immediately revokes tunnels bound to a lost or different networkEpoch (§4.3). */
    fun onNetworkChanged() {
        val currentBinding = networkProvider()
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            val curEpoch = currentBinding?.networkEpoch
            val curWifi = currentBinding?.wifiInfo()
            val curHotspot = currentBinding?.hotspotInfo()
            val iter = tunnels.values.iterator()
            while (iter.hasNext()) {
                val s = iter.next()
                val baseDrifted = s.binding.isLost() ||
                    currentBinding == null ||
                    currentBinding.isLost() ||
                    curEpoch != s.networkEpoch ||
                    currentBinding.isVpnLockdown()
                val drifted = baseDrifted || when {
                    s.egressMode == EdgeTunnelEgressMode.PUBLIC_ONLY -> false
                    s.lanKind == TunnelLanKind.WIFI ->
                        s.binding.isWifiLost() ||
                            curWifi == null ||
                            !curWifi.available ||
                            curWifi.vpnLockdown ||
                            computeAllowedSubnet(curWifi) != s.allowedSubnet
                    s.lanKind == TunnelLanKind.HOTSPOT ->
                        s.binding.isHotspotLost() ||
                            curHotspot == null ||
                            !curHotspot.available ||
                            currentBinding.hotspotSocketFactory == null ||
                            computeAllowedHotspotSubnet(curHotspot) != s.allowedSubnet
                    else -> true
                }
                if (drifted) {
                    iter.remove()
                    td.add(detachSessionLocked(s, reason = "network_changed", notifyServer = true))
                }
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /** Tear down all non-terminal tunnels (session revoked, Mac switched, Edge disabled, or shutdown). Idempotent. */
    fun closeAll(reason: String, notifyServer: Boolean = true) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val td = ArrayList<TeardownPlan>(tunnels.size)
            val iter = tunnels.values.iterator()
            while (iter.hasNext()) {
                val s = iter.next()
                iter.remove()
                td.add(detachSessionLocked(s, reason = reason, notifyServer = notifyServer))
            }
            stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(sampleBootMonoNoMutateLocked()))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /** Tear down all tunnels belonging to a specific forgotten Mac fingerprint. */
    fun closeForNode(nodeFingerprint: String, reason: String = "node_forgotten") {
        val norm = EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint)
        if (norm.isEmpty()) return
        val (plans, changed, snap) = synchronized(stateLock) {
            val td = ArrayList<TeardownPlan>()
            val iter = tunnels.values.iterator()
            while (iter.hasNext()) {
                val s = iter.next()
                if (EdgeNodeAllowList.normalizeFingerprint(s.nodeFingerprint) == norm) {
                    iter.remove()
                    td.add(detachSessionLocked(s, reason = reason, notifyServer = false))
                }
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(sampleBootMonoNoMutateLocked()))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /** Handle server-initiated `tunnel_closed`/`tunnel_canceled`/`tunnel_expired` SSE event. */
    fun onTunnelClosedFromServer(tunnelId: String, reason: String?) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            val s = tunnels.remove(tunnelId)
            if (s != null) {
                td.add(detachSessionLocked(s, reason = reason ?: "server_closed", notifyServer = false))
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /**
     * Handle incoming SSE `tunnel_open_requested` (`Edge-v1b-Contract-7846.md` §1.1, §1.2, §1.5).
     * NEVER auto-approves; displays foreground confirmation sheet ONLY when enabled, foreground, unlocked,
     * active physical Wi-Fi subnet is valid, and global non-terminal tunnel count < 2.
     */
    fun onTunnelOpenRequested(
        api: AgentSwitchAPI,
        nodeFingerprint: String,
        pairingEpoch: String,
        request: EdgeTunnelOpenRequest,
    ) {
        val tunnelId = request.tunnelId.trim()
        if (tunnelId.isEmpty()) return
        val binding = networkProvider()
        val wifi = binding?.wifiInfo()
        val hotspot = binding?.hotspotInfo()

        var immediateDenyCode: String? = null
        var immediateDenyPairingEpoch: String = pairingEpoch
        var immediateDenyNetworkEpoch: String? = binding?.networkEpoch

        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))

            if (nowMono == null) {
                immediateDenyCode = "clock_untrusted"
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(null))
            }
            val requesterName = request.requesterName.trim()
            val requesterLabel = request.requesterLabel.trim()
            if (requesterName.isEmpty() ||
                requesterLabel.isEmpty() ||
                request.ttlSec !in MIN_TTL_SEC..MAX_TTL_SEC ||
                request.idleTimeoutSec !in MIN_IDLE_TIMEOUT_SEC..MAX_IDLE_TIMEOUT_SEC ||
                request.expiresAt <= 0L
            ) {
                immediateDenyCode = EdgeErrorCode.EDGE_BAD_REQUEST.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            val wallNow = wallNowMs()
            val wallRemainingMs = request.expiresAt - wallNow
            if (wallRemainingMs <= 0L) {
                immediateDenyCode = EdgeErrorCode.EDGE_EXPIRED.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            if (request.pairingEpoch.isBlank() || request.pairingEpoch != pairingEpoch) {
                immediateDenyCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            if (!gate.canAcceptNewJob) {
                immediateDenyCode = EdgeErrorCode.APPROVAL_UNAVAILABLE.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            if (binding == null || binding.isLost()) {
                immediateDenyCode = EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            if (binding.isVpnLockdown()) {
                immediateDenyCode = EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            val currentNetEpoch = binding.networkEpoch
            if (currentNetEpoch.isNullOrBlank() || request.networkEpoch.isBlank() || request.networkEpoch != currentNetEpoch) {
                immediateDenyCode = EdgeErrorCode.EDGE_STALE_EPOCH.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }

            val activeWifi = wifi?.takeIf { !binding.isWifiLost() && it.available }
            val wifiAllowedSubnet = computeAllowedSubnet(activeWifi)
            val activeHotspot = hotspot?.takeIf { !binding.isHotspotLost() && it.available && binding.hotspotSocketFactory != null }
            val hotspotAllowedSubnet = computeAllowedHotspotSubnet(activeHotspot)
            val initialMode: EdgeTunnelEgressMode
            val lanKind: TunnelLanKind
            val allowedSubnet: String?
            val validatedDns: String?

            if (activeWifi != null && wifiAllowedSubnet != null) {
                if (binding.localNetworkPermission() != "granted") {
                    immediateDenyCode = EdgeErrorCode.EDGE_PERMISSION_DENIED.wire
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                val localIps = collectOwnIps(binding, activeWifi, activeHotspot)
                validatedDns = request.dnsServer?.let { rawDns ->
                    validateExplicitDnsServer(rawDns, activeWifi, localIps)
                }
                if (request.dnsServer != null && validatedDns == null) {
                    immediateDenyCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                initialMode = EdgeTunnelEgressMode.LAN_ONLY
                lanKind = TunnelLanKind.WIFI
                allowedSubnet = wifiAllowedSubnet
            } else if (activeHotspot != null && hotspotAllowedSubnet != null) {
                if (binding.localNetworkPermission() != "granted") {
                    immediateDenyCode = EdgeErrorCode.EDGE_PERMISSION_DENIED.wire
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                val localIps = collectOwnIps(binding, activeWifi, activeHotspot)
                validatedDns = request.dnsServer?.let { rawDns ->
                    validateExplicitHotspotDnsServer(rawDns, activeHotspot, localIps)
                }
                if (request.dnsServer != null && validatedDns == null) {
                    immediateDenyCode = EdgeErrorCode.EDGE_SSRF_BLOCKED.wire
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                initialMode = EdgeTunnelEgressMode.LAN_ONLY
                lanKind = TunnelLanKind.HOTSPOT
                allowedSubnet = hotspotAllowedSubnet
            } else {
                // No active private Wi-Fi or hotspot LAN: fail closed with `edge_wifi_unavailable` unless Settings opt-in is enabled.
                if (!allowPublicEgress) {
                    immediateDenyCode = EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                // Private LAN DNS server is meaningless without Wi-Fi/hotspot -> reject `edge_bad_request` (§0.3, #8083 3).
                if (request.dnsServer != null) {
                    immediateDenyCode = EdgeErrorCode.EDGE_BAD_REQUEST.wire
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                initialMode = EdgeTunnelEgressMode.PUBLIC_ONLY
                lanKind = TunnelLanKind.NONE
                allowedSubnet = null
                validatedDns = null
            }

            if (tunnelId in tunnels || tunnelId in closedTunnelIds || tunnels.size >= MAX_NON_TERMINAL_TUNNELS) {
                immediateDenyCode = EdgeErrorCode.EDGE_CONFLICT.wire
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }

            // Never permit local approval window to outlive either the 30s monotonic limit or the server's advertised expiresAt (#7942 ①).
            val approvalBudgetMs = minOf(APPROVAL_TIMEOUT_MS, wallRemainingMs)
            val session = TunnelSession(
                tunnelId = tunnelId,
                api = api,
                nodeFingerprint = nodeFingerprint,
                pairingEpoch = pairingEpoch,
                networkEpoch = currentNetEpoch,
                networkTransport = binding.networkTransport(),
                lanKind = lanKind,
                requesterName = requesterName,
                requesterLabel = requesterLabel,
                ttlSec = request.ttlSec,
                idleTimeoutSec = request.idleTimeoutSec,
                expiresAtWall = request.expiresAt,
                dnsServer = validatedDns,
                allowedSubnet = allowedSubnet,
                egressMode = initialMode,
                approvedPublicEgressEpoch = publicEgressEpoch,
                binding = binding,
                state = EdgeTunnelState.PENDING_APPROVAL,
                createdMonoMs = nowMono,
                approvalDeadlineMonoMs = nowMono + approvalBudgetMs,
            )
            val unregister = binding.registerCancelable {
                onNetworkChanged()
            }
            session.unregisterNetworkCancelable = unregister
            tunnels[tunnelId] = session
            ensureWatchdogLocked()
            Triple(td, true, buildSnapshotLocked(nowMono))
        }

        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
        immediateDenyCode?.let { code ->
            sendDenyBestEffort(
                api = api,
                tunnelId = tunnelId,
                errorCode = code,
                pairingEpoch = immediateDenyPairingEpoch,
                networkEpoch = immediateDenyNetworkEpoch,
            )
        }
    }

    /**
     * Explicit foreground user approval (`Allow` button tap).
     * Runs synchronous inline `assertFresh()` FIRST; returns `false` without activating if expired, locked,
     * backgrounded, network-drifted, clock-untrusted, or carrying a stale [expectedPublicEgressEpoch] (`#8081 ①`).
     *
     * - [keepAliveInBackground] defaults to `false` (fail-closed) and only takes effect when opted in on the approval UI
     *   AND `FollowService` is actively running (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.1–§1.2).
     * - [allowPublicEgress] defaults to `false` (fail-closed); on Wi-Fi, upgrades `LAN_ONLY` -> `LAN_AND_PUBLIC` ONLY when
     *   both the phone Settings master switch is ON and [expectedPublicEgressEpoch] (if supplied) matches current epoch.
     */
    fun approveTunnel(
        tunnelId: String,
        keepAliveInBackground: Boolean = false,
        allowPublicEgress: Boolean = false,
        expectedPublicEgressEpoch: Long? = null,
    ): Boolean {
        var acceptArgs: AcceptDispatch? = null
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            if (nowMono == null) {
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(null))
            }
            val session = tunnels[tunnelId]
                ?: return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            if (session.state != EdgeTunnelState.PENDING_APPROVAL) {
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            if (!gate.canAcceptNewJob) {
                tunnels.remove(tunnelId)
                td.add(detachSessionLocked(session, reason = EdgeErrorCode.APPROVAL_UNAVAILABLE.wire, notifyServer = true))
                if (tunnels.isEmpty()) stopWatchdogLocked()
                return@synchronized Triple(td, true, buildSnapshotLocked(nowMono))
            }
            val curBinding = networkProvider()
            val curWifi = curBinding?.wifiInfo()
            val curHotspot = curBinding?.hotspotInfo()
            if (session.binding.isLost() ||
                curBinding == null ||
                curBinding.isLost() ||
                curBinding.networkEpoch != session.networkEpoch ||
                curBinding.isVpnLockdown()
            ) {
                tunnels.remove(tunnelId)
                val reason = if (curBinding?.isVpnLockdown() == true) {
                    EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire
                } else {
                    EdgeErrorCode.EDGE_STALE_EPOCH.wire
                }
                td.add(detachSessionLocked(session, reason = reason, notifyServer = true))
                if (tunnels.isEmpty()) stopWatchdogLocked()
                return@synchronized Triple(td, true, buildSnapshotLocked(nowMono))
            }
            if (session.expiresAtWall <= 0L || wallNowMs() >= session.expiresAtWall) {
                tunnels.remove(tunnelId)
                td.add(detachSessionLocked(session, reason = EdgeErrorCode.EDGE_EXPIRED.wire, notifyServer = false))
                if (tunnels.isEmpty()) stopWatchdogLocked()
                return@synchronized Triple(td, true, buildSnapshotLocked(nowMono))
            }

            if (session.egressMode == EdgeTunnelEgressMode.PUBLIC_ONLY) {
                if (!this.allowPublicEgress) {
                    tunnels.remove(tunnelId)
                    td.add(detachSessionLocked(session, reason = "egress_disabled", notifyServer = true, sendDenyDecision = true))
                    if (tunnels.isEmpty()) stopWatchdogLocked()
                    return@synchronized Triple(td, true, buildSnapshotLocked(nowMono))
                }
                if (expectedPublicEgressEpoch != null && expectedPublicEgressEpoch != this.publicEgressEpoch) {
                    return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                }
                // Re-verify network did not morph into a private Wi-Fi or hotspot LAN without an epoch change.
                val curHasPrivateWifi = !curBinding.isWifiLost() && curWifi != null && curWifi.available && computeAllowedSubnet(curWifi) != null
                val curHasPrivateHotspot = !curBinding.isHotspotLost() && curHotspot != null && curHotspot.available &&
                    curBinding.hotspotSocketFactory != null && computeAllowedHotspotSubnet(curHotspot) != null
                if (curHasPrivateWifi || curHasPrivateHotspot) {
                    tunnels.remove(tunnelId)
                    td.add(detachSessionLocked(session, reason = EdgeErrorCode.EDGE_STALE_EPOCH.wire, notifyServer = true, sendDenyDecision = true))
                    if (tunnels.isEmpty()) stopWatchdogLocked()
                    return@synchronized Triple(td, true, buildSnapshotLocked(nowMono))
                }
                session.approvedPublicEgressEpoch = this.publicEgressEpoch
            } else {
                val lanValid = when (session.lanKind) {
                    TunnelLanKind.WIFI -> !session.binding.isWifiLost() &&
                        curWifi != null &&
                        curWifi.available &&
                        !curWifi.vpnLockdown &&
                        computeAllowedSubnet(curWifi) == session.allowedSubnet
                    TunnelLanKind.HOTSPOT -> !session.binding.isHotspotLost() &&
                        curHotspot != null &&
                        curHotspot.available &&
                        curBinding.hotspotSocketFactory != null &&
                        computeAllowedHotspotSubnet(curHotspot) == session.allowedSubnet
                    TunnelLanKind.NONE -> false
                }
                if (curBinding.localNetworkPermission() != "granted" || !lanValid) {
                    tunnels.remove(tunnelId)
                    val reason = if (curBinding.localNetworkPermission() != "granted") {
                        EdgeErrorCode.EDGE_PERMISSION_DENIED.wire
                    } else {
                        EdgeErrorCode.EDGE_STALE_EPOCH.wire
                    }
                    td.add(detachSessionLocked(session, reason = reason, notifyServer = true))
                    if (tunnels.isEmpty()) stopWatchdogLocked()
                    return@synchronized Triple(td, true, buildSnapshotLocked(nowMono))
                }
                if (allowPublicEgress) {
                    // Reject stale UI callback if master switch was toggled OFF (or OFF -> ON) since the sheet rendered (#8081 ①, #8083 5),
                    // and never permit upgrading a pure-hotspot or VPN-only binding into public egress (#8535 ②).
                    if (!this.allowPublicEgress ||
                        session.networkTransport == "hotspot" ||
                        session.networkTransport == "vpn" ||
                        (expectedPublicEgressEpoch != null && expectedPublicEgressEpoch != this.publicEgressEpoch)
                    ) {
                        return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
                    }
                    session.egressMode = EdgeTunnelEgressMode.LAN_AND_PUBLIC
                    session.approvedPublicEgressEpoch = this.publicEgressEpoch
                } else {
                    session.egressMode = EdgeTunnelEgressMode.LAN_ONLY
                }
            }

            session.state = EdgeTunnelState.ACCEPTED
            session.keepAliveInBackground = keepAliveInBackground
            session.acceptedMonoMs = nowMono
            session.activeExpiresAtWall = wallNowMs() + session.ttlSec * 1_000L
            session.attachDeadlineMonoMs = nowMono + ATTACH_TIMEOUT_MS
            session.hardDeadlineMonoMs = nowMono + session.ttlSec * 1_000L
            session.lastActivityMonoMs = nowMono
            session.lastPongMonoMs = nowMono
            session.lastPingSentMonoMs = nowMono

            val job = scope.launch(ioDispatcher, start = CoroutineStart.LAZY) {
                runAcceptAndConnect(session)
            }
            session.acceptJob = job
            acceptArgs = AcceptDispatch(job)
            Triple(td, true, buildSnapshotLocked(nowMono))
        }

        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
        acceptArgs?.job?.start()
        return acceptArgs != null
    }

    /** Explicit foreground user denial (`Deny` button tap). Immediately closes and sends `decision="deny"`. */
    fun denyTunnel(tunnelId: String) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            val session = tunnels.remove(tunnelId)
            if (session != null) {
                td.add(
                    detachSessionLocked(
                        session,
                        reason = EdgeErrorCode.EDGE_DENIED.wire,
                        notifyServer = true,
                        sendDenyDecision = session.state == EdgeTunnelState.PENDING_APPROVAL,
                    ),
                )
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    /**
     * Explicit user `Stop` action (or idempotent close across any non-terminal state).
     * Once stopped, NEVER auto-reopens.
     */
    fun closeTunnel(tunnelId: String, reason: String = "user_stopped", notifyServer: Boolean = true) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            val session = tunnels.remove(tunnelId)
            if (session != null) {
                td.add(
                    detachSessionLocked(
                        session,
                        reason = reason,
                        notifyServer = notifyServer,
                        sendDenyDecision = session.state == EdgeTunnelState.PENDING_APPROVAL,
                    ),
                )
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    // -------------------------------------------------------------------------
    // Accept -> WebSocket attach flow
    // -------------------------------------------------------------------------

    private suspend fun runAcceptAndConnect(session: TunnelSession) {
        val approvedMode = synchronized(stateLock) { session.egressMode }
        val reply = try {
            session.api.edgeTunnelAccept(
                tunnelId = session.tunnelId,
                request = EdgeTunnelAcceptRequest(
                    decision = "approve",
                    pairingEpoch = session.pairingEpoch,
                    networkEpoch = session.networkEpoch,
                    allowedSubnet = session.allowedSubnet,
                    egressMode = approvedMode.wire,
                ),
            )
        } catch (e: CancellationException) {
            throw e
        } catch (e: APIError.Http) {
            // Distinguish HTTP 400 rejection on PUBLIC_ONLY (e.g. v1.8.8 Daemon requiring allowedSubnet or invalid params)
            // from generic accept failures without falsely blaming every 400 on version mismatch (#8084, #8093).
            val reason = if (approvedMode == EdgeTunnelEgressMode.PUBLIC_ONLY && e.status == 400) {
                "public_egress_rejected"
            } else {
                "accept_failed"
            }
            closeTunnel(session.tunnelId, reason = reason, notifyServer = false)
            return
        } catch (_: Throwable) {
            closeTunnel(session.tunnelId, reason = "accept_failed", notifyServer = false)
            return
        }

        val attachToken = reply.attachToken?.takeIf { it.isNotBlank() }
        val wsPath = reply.wsPath.ifBlank { "/edge/tunnel/ws" }
        val (shouldConnect, preConnectTeardowns) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            if (nowMono == null || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACCEPTED) {
                return@synchronized false to td
            }
            if (!reply.ok || attachToken == null || wsPath.trim() != OkHttpEdgeTunnelWebSocketConnector.EXPECTED_WS_PATH) {
                tunnels.remove(session.tunnelId)
                td.add(detachSessionLocked(session, reason = "accept_rejected", notifyServer = false))
                if (tunnels.isEmpty()) stopWatchdogLocked()
                return@synchronized false to td
            }
            // Reconcile server-confirmed egressMode (#8081 ③, #8083 4): older v1.8.8 Daemons omit `egressMode`
            // -> safely downgrade `LAN_AND_PUBLIC` to `LAN_ONLY`, reject `PUBLIC_ONLY`, and NEVER allow server escalation.
            val confirmedMode = reconcileServerEgressMode(session.egressMode, reply.egressMode)
            if (confirmedMode == null) {
                tunnels.remove(session.tunnelId)
                val reason = if (session.egressMode == EdgeTunnelEgressMode.PUBLIC_ONLY && reply.egressMode == null) {
                    "egress_unsupported"
                } else {
                    "accept_rejected"
                }
                td.add(detachSessionLocked(session, reason = reason, notifyServer = false))
                if (tunnels.isEmpty()) stopWatchdogLocked()
                return@synchronized false to td
            }
            if (confirmedMode.allowsPublic && (!allowPublicEgress || session.approvedPublicEgressEpoch != publicEgressEpoch)) {
                tunnels.remove(session.tunnelId)
                td.add(detachSessionLocked(session, reason = "egress_disabled", notifyServer = false))
                if (tunnels.isEmpty()) stopWatchdogLocked()
                return@synchronized false to td
            }
            session.egressMode = confirmedMode
            // Apply server-clamped idleTimeoutSec/expiresAt if smaller; NEVER extend beyond approved TTL!
            if (reply.idleTimeoutSec in MIN_IDLE_TIMEOUT_SEC until session.idleTimeoutSec) {
                session.idleTimeoutSec = reply.idleTimeoutSec
            }
            if (reply.expiresAt > wallNowMs() && (session.activeExpiresAtWall <= 0L || reply.expiresAt < session.activeExpiresAtWall)) {
                session.activeExpiresAtWall = reply.expiresAt
            }
            session.state = EdgeTunnelState.OPENING
            true to td
        }
        executeTeardowns(preConnectTeardowns)

        if (!shouldConnect || attachToken == null) {
            // If tunnel was closed/revoked while `/accept` was in flight, best-effort notify server close.
            if (reply.ok) {
                sendCloseBestEffort(session.api, session.tunnelId, "aborted_before_attach", session.pairingEpoch)
            }
            publishNow()
            return
        }
        publishNow()

        val wsHeaders = linkedMapOf(
            "X-Edge-Tunnel-Id" to session.tunnelId,
            "X-Edge-Tunnel-Token" to attachToken,
            "X-Edge-Pairing-Epoch" to session.pairingEpoch,
            "X-Edge-Network-Epoch" to session.networkEpoch,
        )
        val listener = object : EdgeTunnelWebSocketListener {
            override fun onOpen(socket: EdgeTunnelWebSocket) {
                handleWsOpen(session, socket)
            }

            override fun onBinaryMessage(socket: EdgeTunnelWebSocket, bytes: ByteArray) {
                handleWsBinaryMessage(session, socket, bytes)
            }

            override fun onTextMessage(socket: EdgeTunnelWebSocket, text: String) {
                // Binary mux strictly rejects unexpected text frames with WS 1002.
                handleWsProtocolViolation(session, socket, EdgeTunnelCodec.WS_CLOSE_PROTOCOL_ERROR, "unexpected_text_frame")
            }

            override fun onClosing(socket: EdgeTunnelWebSocket, code: Int, reason: String) {
                handleWsClosed(session, socket, "ws_closing_$code")
            }

            override fun onClosed(socket: EdgeTunnelWebSocket, code: Int, reason: String) {
                handleWsClosed(session, socket, "ws_closed_$code")
            }

            override fun onFailure(socket: EdgeTunnelWebSocket, error: Throwable, responseCode: Int?) {
                handleWsClosed(session, socket, "ws_failure")
            }
        }

        val remainingAttachMs = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked() ?: return@synchronized 0L
            (session.attachDeadlineMonoMs - nowMono).coerceAtLeast(0L)
        }
        if (remainingAttachMs <= 0L) {
            closeTunnel(session.tunnelId, reason = "attach_timeout", notifyServer = true)
            return
        }

        val ws = try {
            wsConnector.connect(
                api = session.api,
                wsPath = wsPath,
                headers = wsHeaders,
                connectTimeoutMs = remainingAttachMs.coerceAtMost(ATTACH_TIMEOUT_MS),
                listener = listener,
            )
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            closeTunnel(session.tunnelId, reason = "ws_connect_failed", notifyServer = true)
            return
        }

        val (keepWs, postConnectTeardowns) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = assertFreshLocked(nowMono)
            if (nowMono != null && tunnels[session.tunnelId] === session &&
                (session.state == EdgeTunnelState.OPENING || session.state == EdgeTunnelState.ACTIVE)
            ) {
                if (session.ws == null) {
                    session.ws = ws
                }
                true to td
            } else {
                false to td
            }
        }
        executeTeardowns(postConnectTeardowns)
        if (!keepWs) {
            runCatching { ws.close(EdgeTunnelCodec.WS_CLOSE_NORMAL, "aborted") }
            runCatching { ws.cancel() }
        }
    }

    // -------------------------------------------------------------------------
    // WebSocket callbacks (ALL run synchronous inline assertFresh() FIRST!)
    // -------------------------------------------------------------------------

    private fun handleWsOpen(session: TunnelSession, socket: EdgeTunnelWebSocket) {
        var rejectWs = false
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            if (nowMono == null || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.OPENING) {
                rejectWs = true
                return@synchronized Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
            }
            session.ws = socket
            session.state = EdgeTunnelState.ACTIVE
            session.lastActivityMonoMs = nowMono
            session.lastPongMonoMs = nowMono
            session.lastPingSentMonoMs = nowMono
            Triple(td, true, buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (rejectWs) {
            runCatching { socket.close(EdgeTunnelCodec.WS_CLOSE_NORMAL, "stale") }
            runCatching { socket.cancel() }
        }
        if (changed) onStateChanged(snap)
    }

    private fun handleWsClosed(session: TunnelSession, socket: EdgeTunnelWebSocket, reason: String) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            if (tunnels[session.tunnelId] === session && (session.ws == null || session.ws === socket)) {
                tunnels.remove(session.tunnelId)
                td.add(detachSessionLocked(session, reason = reason, notifyServer = false))
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        if (changed) onStateChanged(snap)
    }

    private fun handleWsProtocolViolation(
        session: TunnelSession,
        socket: EdgeTunnelWebSocket,
        closeCode: Int,
        reason: String,
    ) {
        val (plans, changed, snap) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = ArrayList(assertFreshLocked(nowMono))
            if (tunnels[session.tunnelId] === session) {
                tunnels.remove(session.tunnelId)
                td.add(detachSessionLocked(session, reason = reason, notifyServer = true, wsCloseCode = closeCode))
            }
            if (tunnels.isEmpty()) stopWatchdogLocked()
            Triple(td, td.isNotEmpty(), buildSnapshotLocked(nowMono))
        }
        executeTeardowns(plans)
        runCatching { socket.close(closeCode, reason) }
        if (changed) onStateChanged(snap)
    }

    private fun handleWsBinaryMessage(session: TunnelSession, socket: EdgeTunnelWebSocket, bytes: ByteArray) {
        // STEP 1: Synchronous inline `assertFresh()` BEFORE decoding or touching lastActivity/lastPong (§4.2)!
        val (nowMono, freshPlans, isAlive) = synchronized(stateLock) {
            val mono = sampleBootMonoLocked()
            val td = assertFreshLocked(mono)
            val alive = mono != null &&
                tunnels[session.tunnelId] === session &&
                session.state == EdgeTunnelState.ACTIVE &&
                session.ws === socket
            Triple(mono, td, alive)
        }
        if (freshPlans.isNotEmpty()) {
            executeTeardowns(freshPlans)
            publishNow()
        }
        if (!isAlive || nowMono == null) {
            // Never forward bytes or renew after expiry/revocation.
            return
        }

        // STEP 2: Decode 9-byte binary frame.
        when (val decoded = EdgeTunnelCodec.decode(bytes)) {
            is EdgeTunnelCodec.DecodeResult.TunnelProtocolError -> {
                handleWsProtocolViolation(session, socket, decoded.closeCode, "protocol_error")
                return
            }
            is EdgeTunnelCodec.DecodeResult.StreamProtocolError -> {
                destroyStreamAndSendRst(session, decoded.streamId, EdgeTunnelRstReason.PROTOCOL_ERROR)
                return
            }
            is EdgeTunnelCodec.DecodeResult.Ok -> {
                dispatchFrame(session, socket, decoded.frame, nowMono)
            }
        }
    }

    private fun dispatchFrame(
        session: TunnelSession,
        socket: EdgeTunnelWebSocket,
        frame: EdgeTunnelCodec.Frame,
        nowMono: Long,
    ) {
        when (frame) {
            is EdgeTunnelCodec.Frame.Ping -> {
                // Inbound PING must NEVER refresh `lastPongMonoMs` (which tracks peer PONG liveness) or `lastActivityMonoMs` (§4.2, #7947 A3).
                val alive = synchronized(stateLock) {
                    tunnels[session.tunnelId] === session && session.state == EdgeTunnelState.ACTIVE
                }
                if (alive) {
                    socket.sendBinary(EdgeTunnelCodec.encodePong(frame.nonce))
                }
            }
            is EdgeTunnelCodec.Frame.Pong -> {
                synchronized(stateLock) {
                    if (tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) return
                    session.lastPongMonoMs = nowMono
                }
            }
            is EdgeTunnelCodec.Frame.Open -> {
                handleOpenFrame(session, socket, frame.streamId, frame.payload, nowMono)
            }
            is EdgeTunnelCodec.Frame.Data -> {
                handleDataFrame(session, frame.streamId, frame.data, nowMono)
            }
            is EdgeTunnelCodec.Frame.Window -> {
                handleWindowFrame(session, frame.streamId, frame.delta)
            }
            is EdgeTunnelCodec.Frame.Fin -> {
                handleFinFrame(session, frame.streamId)
            }
            is EdgeTunnelCodec.Frame.Rst -> {
                destroyStream(session, frame.streamId, sendRst = null)
            }
            is EdgeTunnelCodec.Frame.OpenOk, is EdgeTunnelCodec.Frame.OpenErr -> {
                // Phone never expects OPEN_OK/OPEN_ERR from Daemon -> protocol error.
                destroyStreamAndSendRst(session, frame.streamId, EdgeTunnelRstReason.PROTOCOL_ERROR)
            }
        }
    }

    // -------------------------------------------------------------------------
    // Stream multiplexing: OPEN, DATA, WINDOW, FIN, RST
    // -------------------------------------------------------------------------

    private fun handleOpenFrame(
        session: TunnelSession,
        socket: EdgeTunnelWebSocket,
        streamId: Long,
        payload: EdgeTunnelOpenPayload,
        nowMono: Long,
    ) {
        var immediateErr: EdgeTunnelOpenErrorCode? = null
        var sendProtocolRst = false
        var tearDownMaxStreamId = false
        var dialJobToStart: Job? = null

        val snap: EdgeTunnelSnapshot? = synchronized(stateLock) {
            if (tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) return
            // Update idle activity timestamp ONLY after inline assertFresh() passed (§4.2).
            session.lastActivityMonoMs = nowMono

            // Strictly monotonically increasing StreamId, NEVER reused (§2.2).
            if (streamId !in 1L..EdgeTunnelCodec.MAX_STREAM_ID || streamId <= session.lastOpenedStreamId) {
                sendProtocolRst = true
                return@synchronized null
            }
            session.lastOpenedStreamId = streamId
            if (streamId == EdgeTunnelCodec.MAX_STREAM_ID) {
                tearDownMaxStreamId = true
                return@synchronized null
            }
            if (session.streams.size >= EdgeTunnelCodec.MAX_CONCURRENT_STREAMS) {
                immediateErr = EdgeTunnelOpenErrorCode.LIMIT_EXCEEDED
                return@synchronized null
            }

            val stream = TunnelStream(streamId = streamId, session = session)
            session.streams[streamId] = stream
            val job = scope.launch(ioDispatcher, start = CoroutineStart.LAZY) {
                dialAndRunStream(session, stream, payload)
            }
            stream.dialJob = job
            dialJobToStart = job
            buildSnapshotLocked(nowMono)
        }

        if (tearDownMaxStreamId) {
            closeTunnel(session.tunnelId, reason = "stream_id_exhausted", notifyServer = true)
            return
        }
        if (sendProtocolRst) {
            socket.sendBinary(EdgeTunnelCodec.encodeRst(streamId, EdgeTunnelRstReason.PROTOCOL_ERROR))
            return
        }
        immediateErr?.let { code ->
            socket.sendBinary(EdgeTunnelCodec.encodeOpenErr(streamId, code))
            return
        }
        snap?.let(onStateChanged)
        dialJobToStart?.start()
    }

    private fun handleDataFrame(session: TunnelSession, streamId: Long, data: ByteArray, nowMono: Long) {
        var protocolError = false
        var enqueueTarget: TunnelStream? = null

        synchronized(stateLock) {
            if (tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) return
            session.lastActivityMonoMs = nowMono
            val stream = session.streams[streamId] ?: return
            if (stream.closed || !stream.openConfirmed || stream.remoteFinReceived) {
                protocolError = true
                return@synchronized
            }
            if (data.size > EdgeTunnelCodec.MAX_DATA_PAYLOAD || data.size > stream.peerRemainingCredit) {
                protocolError = true
                return@synchronized
            }
            stream.peerRemainingCredit -= data.size
            session.bytesIn += data.size.toLong()
            enqueueTarget = stream
        }

        if (protocolError) {
            destroyStreamAndSendRst(session, streamId, EdgeTunnelRstReason.PROTOCOL_ERROR)
            return
        }
        val stream = enqueueTarget ?: return
        if (data.isNotEmpty()) {
            val sent = stream.writeChannel.trySend(StreamWriteItem.Data(data))
            if (sent.isFailure) {
                destroyStreamAndSendRst(session, streamId, EdgeTunnelRstReason.RESET)
            }
        }
    }

    private fun handleWindowFrame(session: TunnelSession, streamId: Long, delta: Long) {
        var protocolError = false
        var signalStream: TunnelStream? = null

        synchronized(stateLock) {
            if (tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) return
            val stream = session.streams[streamId] ?: return
            if (stream.closed) return
            val nextWindow = stream.sendWindow + delta
            // Tight overflow guard (§2.2, #7900 ②): delta == 0 or sendWindow + delta > 262_144 -> RST(protocol_error).
            if (delta <= 0L || nextWindow > EdgeTunnelCodec.MAX_STREAM_WINDOW.toLong()) {
                protocolError = true
                return@synchronized
            }
            stream.sendWindow = nextWindow.toInt()
            signalStream = stream
        }

        if (protocolError) {
            destroyStreamAndSendRst(session, streamId, EdgeTunnelRstReason.PROTOCOL_ERROR)
            return
        }
        signalStream?.sendWindowSignal?.trySend(Unit)
    }

    private fun handleFinFrame(session: TunnelSession, streamId: Long) {
        var enqueueTarget: TunnelStream? = null
        var protocolError = false

        synchronized(stateLock) {
            if (tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) return
            val stream = session.streams[streamId] ?: return
            if (stream.closed) return
            if (!stream.openConfirmed || stream.remoteFinReceived) {
                protocolError = true
                return@synchronized
            }
            stream.remoteFinReceived = true
            enqueueTarget = stream
        }

        if (protocolError) {
            destroyStreamAndSendRst(session, streamId, EdgeTunnelRstReason.PROTOCOL_ERROR)
            return
        }
        enqueueTarget?.writeChannel?.trySend(StreamWriteItem.Fin)
    }

    private suspend fun dialAndRunStream(
        session: TunnelSession,
        stream: TunnelStream,
        payload: EdgeTunnelOpenPayload,
    ) {
        val resolved = try {
            resolveAndValidateTarget(session, payload)
        } catch (e: CancellationException) {
            throw e
        } catch (e: OpenFailException) {
            failOpenAndRemove(session, stream, e.code)
            return
        } catch (_: Throwable) {
            failOpenAndRemove(session, stream, EdgeTunnelOpenErrorCode.INTERNAL)
            return
        }

        // Re-check inline freshness, stream liveness, and public egress authorization after DNS resolution.
        if (!isStreamStillAlive(session, stream)) {
            return
        }
        val isLanRoute = resolved.route != TunnelDialRoute.PUBLIC_DEFAULT
        val publicStillAllowed = synchronized(stateLock) {
            isLanRoute ||
                (session.egressMode.allowsPublic && allowPublicEgress && session.approvedPublicEgressEpoch == publicEgressEpoch)
        }
        if (!publicStillAllowed) {
            failOpenAndRemove(session, stream, EdgeTunnelOpenErrorCode.ACL_DENIED)
            return
        }

        val binding = session.binding
        val dialFactory = when (resolved.route) {
            TunnelDialRoute.WIFI_LAN -> binding.wifiSocketFactory
                ?: run {
                    failOpenAndRemove(session, stream, EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                    return
                }
            TunnelDialRoute.HOTSPOT_LAN -> binding.hotspotSocketFactoryForFamily(resolved.pinnedNorm.family)
                ?: run {
                    failOpenAndRemove(session, stream, EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                    return
                }
            TunnelDialRoute.PUBLIC_DEFAULT -> binding.socketFactory
        }

        var sock: Socket? = null
        val closeSock = { runCatching { sock?.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            val connectedSock: Socket = withCancellableClose(onClose = closeSock) {
                val created = try {
                    EdgeFieldTransport.createDirectSocket(dialFactory)
                } catch (e: EdgeException) {
                    if (e.code == EdgeErrorCode.EDGE_VPN_LOCKDOWN) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                    }
                    throw OpenFailException(if (isLanRoute) EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE else EdgeTunnelOpenErrorCode.UNREACHABLE)
                } catch (t: Throwable) {
                    if (EdgeNetPrimitives.isVpnLockdownFailure(t)) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                    }
                    throw OpenFailException(EdgeTunnelOpenErrorCode.INTERNAL)
                }
                sock = created
                synchronized(stateLock) {
                    if (stream.closed || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) {
                        throw CancellationException("stream closed during dial")
                    }
                    stream.socket = created
                }

                val remainingTtlMs = synchronized(stateLock) {
                    val nowMono = sampleBootMonoLocked() ?: return@synchronized 0L
                    (session.hardDeadlineMonoMs - nowMono).coerceAtLeast(0L)
                }
                if (remainingTtlMs <= 0L) {
                    throw CancellationException("tunnel expired before connect")
                }
                val connectMs = minOf(dialConnectTimeoutMs.toLong(), remainingTtlMs).coerceAtLeast(1L).toInt()
                try {
                    created.connect(InetSocketAddress(InetAddress.getByName(resolved.pinnedIp), resolved.port), connectMs)
                } catch (t: Throwable) {
                    currentCoroutineContext().ensureActive()
                    throw OpenFailException(mapDialConnectError(t))
                }
                runCatching { created.tcpNoDelay = true }

                // Re-verify connected peer IP & port BEFORE replying OPEN_OK or forwarding a single byte (§1.5, #8083 3)!
                if (binding.isVpnLockdown()) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                }
                val routeLost = binding.isLost() ||
                    (resolved.route == TunnelDialRoute.WIFI_LAN && binding.isWifiLost()) ||
                    (resolved.route == TunnelDialRoute.HOTSPOT_LAN && binding.isHotspotLost())
                if (routeLost) {
                    throw OpenFailException(if (isLanRoute) EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE else EdgeTunnelOpenErrorCode.UNREACHABLE)
                }
                val actualIp = created.inetAddress?.let { EdgeSsrfGuard.normalizeIp(it)?.ip }
                if (actualIp != resolved.pinnedNorm.ip || created.port != resolved.port) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                created
            }

            // Transition stream to confirmed-open and launch reader/writer coroutines atomically under lock.
            val (ws, jobsToStart, dialTeardowns) = synchronized(stateLock) {
                val nowMono = sampleBootMonoLocked()
                val td = assertFreshLocked(nowMono)
                if (nowMono == null || stream.closed || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) {
                    return@synchronized Triple(null, emptyList<Job>(), td)
                }
                stream.openConfirmed = true
                stream.unregisterNetwork = unregisterNet
                val writer = scope.launch(ioDispatcher, start = CoroutineStart.LAZY) {
                    runStreamWriter(session, stream, connectedSock)
                }
                val reader = scope.launch(ioDispatcher, start = CoroutineStart.LAZY) {
                    runStreamReader(session, stream, connectedSock)
                }
                stream.writerJob = writer
                stream.readerJob = reader
                Triple(session.ws, listOf(writer, reader), td)
            }
            if (dialTeardowns.isNotEmpty()) {
                executeTeardowns(dialTeardowns)
                publishNow()
            }

            if (ws == null || jobsToStart.isEmpty()) {
                closeSock()
                unregisterNet()
                return
            }

            // Send OPEN_OK before starting LAN read loop so Daemon receives OPEN_OK strictly before any DATA frame.
            val okSent = ws.sendBinary(
                EdgeTunnelCodec.encodeOpenOk(
                    streamId = stream.streamId,
                    connectedIp = resolved.displayIp,
                    connectedPort = resolved.port,
                ),
            )
            if (!okSent) {
                destroyStream(session, stream.streamId, sendRst = null)
                return
            }
            for (j in jobsToStart) j.start()
        } catch (e: CancellationException) {
            closeSock()
            unregisterNet()
            throw e
        } catch (e: OpenFailException) {
            closeSock()
            unregisterNet()
            failOpenAndRemove(session, stream, e.code)
        } catch (_: Throwable) {
            closeSock()
            unregisterNet()
            failOpenAndRemove(session, stream, EdgeTunnelOpenErrorCode.INTERNAL)
        }
    }

    private suspend fun runStreamReader(session: TunnelSession, stream: TunnelStream, socket: Socket) {
        val inp = try {
            socket.getInputStream()
        } catch (_: Throwable) {
            destroyStreamAndSendRst(session, stream.streamId, EdgeTunnelRstReason.RESET)
            return
        }
        val buf = ByteArray(EdgeTunnelCodec.MAX_DATA_PAYLOAD)
        try {
            while (true) {
                currentCoroutineContext().ensureActive()
                // Pause reading from LAN socket while sendWindow == 0 (§2.2 backpressure).
                var allowedChunk = 0
                while (true) {
                    val (state, waitTeardowns) = synchronized(stateLock) {
                        val nowMono = sampleBootMonoLocked()
                        val td = assertFreshLocked(nowMono)
                        val chunk = if (nowMono == null || stream.closed || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) {
                            -1
                        } else {
                            minOf(stream.sendWindow, EdgeTunnelCodec.MAX_DATA_PAYLOAD)
                        }
                        chunk to td
                    }
                    if (waitTeardowns.isNotEmpty()) {
                        executeTeardowns(waitTeardowns)
                        publishNow()
                    }
                    if (state < 0) return
                    if (state > 0) {
                        allowedChunk = state
                        break
                    }
                    // Wait for WINDOW replenishment or channel close.
                    val sig = stream.sendWindowSignal.receiveCatching()
                    if (sig.isClosed) return
                }

                val n = inp.read(buf, 0, allowedChunk)
                if (n < 0) {
                    // LAN server closed its write side -> send FIN (preserving Daemon -> LAN half if still open).
                    val (ws, bothClosed, eofTeardowns) = synchronized(stateLock) {
                        val nowMono = sampleBootMonoLocked()
                        val td = assertFreshLocked(nowMono)
                        if (nowMono == null || stream.closed || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) {
                            return@synchronized Triple(null, false, td)
                        }
                        stream.localFinSent = true
                        Triple(session.ws, stream.localFinSent && stream.remoteFinApplied, td)
                    }
                    if (eofTeardowns.isNotEmpty()) {
                        executeTeardowns(eofTeardowns)
                        publishNow()
                    }
                    ws?.sendBinary(EdgeTunnelCodec.encodeFin(stream.streamId))
                    if (bothClosed) {
                        destroyStream(session, stream.streamId, sendRst = null)
                    }
                    return
                }
                if (n == 0) continue

                // STEP 1: Synchronous inline `assertFresh()` BEFORE updating lastActivity or sending a single byte (§4.2)!
                val (ws, freshPlans, shouldSend) = synchronized(stateLock) {
                    val nowMono = sampleBootMonoLocked()
                    val td = assertFreshLocked(nowMono)
                    val ok = nowMono != null &&
                        !stream.closed &&
                        tunnels[session.tunnelId] === session &&
                        session.state == EdgeTunnelState.ACTIVE &&
                        stream.sendWindow >= n
                    if (ok) {
                        session.lastActivityMonoMs = nowMono
                        stream.sendWindow -= n
                        session.bytesOut += n.toLong()
                    }
                    Triple(session.ws, td, ok)
                }
                if (freshPlans.isNotEmpty()) {
                    executeTeardowns(freshPlans)
                    publishNow()
                }
                if (!shouldSend || ws == null) return

                val sent = ws.sendBinary(EdgeTunnelCodec.encodeData(stream.streamId, buf, 0, n))
                if (!sent) {
                    destroyStream(session, stream.streamId, sendRst = null)
                    return
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            currentCoroutineContext().ensureActive()
            val stillOpen = synchronized(stateLock) { !stream.closed && tunnels[session.tunnelId] === session }
            if (stillOpen) {
                destroyStreamAndSendRst(session, stream.streamId, EdgeTunnelRstReason.RESET)
            }
        }
    }

    private suspend fun runStreamWriter(session: TunnelSession, stream: TunnelStream, socket: Socket) {
        val out = try {
            socket.getOutputStream()
        } catch (_: Throwable) {
            destroyStreamAndSendRst(session, stream.streamId, EdgeTunnelRstReason.RESET)
            return
        }
        try {
            for (item in stream.writeChannel) {
                currentCoroutineContext().ensureActive()
                when (item) {
                    is StreamWriteItem.Data -> {
                        // Inline freshness check before writing to LAN socket.
                        if (!isStreamStillAlive(session, stream)) return
                        out.write(item.bytes)
                        out.flush()

                        // Re-check inline freshness AFTER blocking `out.write()` before sending WINDOW credit (§4.2, #7947 A2).
                        val (ws, grantDelta, postWriteTeardowns) = synchronized(stateLock) {
                            val nowMono = sampleBootMonoLocked()
                            val td = assertFreshLocked(nowMono)
                            if (nowMono == null || stream.closed || tunnels[session.tunnelId] !== session || session.state != EdgeTunnelState.ACTIVE) {
                                return@synchronized Triple(null, 0L, td)
                            }
                            stream.unackedWrittenBytes += item.bytes.size
                            if (!stream.remoteFinReceived && stream.unackedWrittenBytes >= EdgeTunnelCodec.WINDOW_REPLENISH_THRESHOLD) {
                                val delta = stream.unackedWrittenBytes
                                stream.unackedWrittenBytes = 0
                                stream.peerRemainingCredit += delta
                                Triple(session.ws, delta.toLong(), td)
                            } else {
                                Triple(null, 0L, td)
                            }
                        }
                        if (postWriteTeardowns.isNotEmpty()) {
                            executeTeardowns(postWriteTeardowns)
                            publishNow()
                        }
                        if (grantDelta > 0L && ws != null) {
                            ws.sendBinary(EdgeTunnelCodec.encodeWindow(stream.streamId, grantDelta))
                        }
                    }
                    is StreamWriteItem.Fin -> {
                        runCatching { socket.shutdownOutput() }
                        val (bothClosed, finTeardowns) = synchronized(stateLock) {
                            val nowMono = sampleBootMonoLocked()
                            val td = assertFreshLocked(nowMono)
                            if (nowMono == null || stream.closed || tunnels[session.tunnelId] !== session) {
                                return@synchronized false to td
                            }
                            stream.remoteFinApplied = true
                            (stream.localFinSent && stream.remoteFinApplied) to td
                        }
                        if (finTeardowns.isNotEmpty()) {
                            executeTeardowns(finTeardowns)
                            publishNow()
                        }
                        if (bothClosed) {
                            destroyStream(session, stream.streamId, sendRst = null)
                        }
                        return
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            currentCoroutineContext().ensureActive()
            val stillOpen = synchronized(stateLock) { !stream.closed && tunnels[session.tunnelId] === session }
            if (stillOpen) {
                destroyStreamAndSendRst(session, stream.streamId, EdgeTunnelRstReason.RESET)
            }
        }
    }

    // -------------------------------------------------------------------------
    // Phone-side Independent Hard ACL + Mode-Specific DNS & Dial Selection (§1.5, #8076, #8083)
    // -------------------------------------------------------------------------

    internal enum class TunnelLanKind {
        NONE,
        WIFI,
        HOTSPOT,
    }

    internal enum class TunnelDialRoute {
        WIFI_LAN,
        HOTSPOT_LAN,
        PUBLIC_DEFAULT,
    }

    private data class ResolvedDialTarget(
        val pinnedIp: String,
        val displayIp: String,
        val pinnedNorm: EdgeSsrfGuard.NormalizedIp,
        val port: Int,
        val route: TunnelDialRoute,
    )

    private class OpenFailException(val code: EdgeTunnelOpenErrorCode) : Exception(code.wire)

    private suspend fun resolveAndValidateTarget(
        session: TunnelSession,
        payload: EdgeTunnelOpenPayload,
    ): ResolvedDialTarget {
        val (mode, publicAuthorized) = synchronized(stateLock) {
            val m = session.egressMode
            val ok = !m.allowsPublic || (allowPublicEgress && session.approvedPublicEgressEpoch == publicEgressEpoch)
            m to ok
        }
        if (!publicAuthorized) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        }

        val port = payload.port
        if (port !in 1..65535) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        }
        val forbiddenPorts = forbiddenPortsProvider()
        if (port in forbiddenPorts) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        }

        val rawHost = payload.host
        if (rawHost.isEmpty() || rawHost != rawHost.trim() ||
            rawHost.any { it.isWhitespace() || it.isISOControl() } ||
            "://" in rawHost || '/' in rawHost || '?' in rawHost || '#' in rawHost ||
            '@' in rawHost || '\\' in rawHost || '%' in rawHost
        ) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        }

        val binding = session.binding
        val wifi = binding.wifiInfo()
        val hotspot = binding.hotspotInfo()
        if (binding.isVpnLockdown()) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
        }
        if (binding.isLost() || binding.networkEpoch != session.networkEpoch) {
            throw OpenFailException(if (mode.allowsLan) EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE else EdgeTunnelOpenErrorCode.UNREACHABLE)
        }
        if (mode.allowsLan) {
            val lanAlive = when (session.lanKind) {
                TunnelLanKind.WIFI -> !binding.isWifiLost() && wifi != null && wifi.available
                TunnelLanKind.HOTSPOT -> !binding.isHotspotLost() && hotspot != null && hotspot.available && binding.hotspotSocketFactory != null
                TunnelLanKind.NONE -> false
            }
            if (!lanAlive) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
            }
        }

        val localIps = collectOwnIps(binding, wifi, hotspot)

        return when (payload.hostType) {
            "ipv4" -> {
                if (':' in rawHost || EdgeSsrfGuard.hasAmbiguousIpSpelling(rawHost)) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                val norm = EdgeSsrfGuard.normalizeIp(rawHost)
                    ?.takeIf { it.family == 4 }
                    ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                val route = classifyDialRoute(norm, mode, session.lanKind, wifi, hotspot, localIps)
                    ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                ResolvedDialTarget(
                    pinnedIp = norm.ip,
                    displayIp = norm.ip,
                    pinnedNorm = norm,
                    port = port,
                    route = route,
                )
            }
            "ipv6" -> {
                val stripped = rawHost.removePrefix("[").removeSuffix("]")
                if (':' !in stripped) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                val norm = EdgeSsrfGuard.normalizeIp(stripped)
                    // Reject IPv4-mapped IPv6 (`::ffff:...`, which normalizeIp maps to family == 4) (§1.5)!
                    ?.takeIf { it.family == 6 }
                    ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                val route = classifyDialRoute(norm, mode, session.lanKind, wifi, hotspot, localIps)
                    ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                val groups = norm.ip.split(':').map { it.toInt(16) }.toIntArray()
                val canonicalV6 = EdgeSsrfGuard.formatCanonicalIpv6(groups)
                ResolvedDialTarget(
                    pinnedIp = canonicalV6,
                    displayIp = canonicalV6,
                    pinnedNorm = norm,
                    port = port,
                    route = route,
                )
            }
            "domain" -> {
                val hostLower = rawHost.lowercase()
                if (hostLower == "localhost" || hostLower.endsWith(".localhost")) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                if (mode == EdgeTunnelEgressMode.PUBLIC_ONLY && (hostLower == "local" || hostLower.endsWith(".local"))) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                if (EdgeSsrfGuard.hasAmbiguousIpSpelling(hostLower) || !EdgeSsrfGuard.isValidAsciiHostname(hostLower)) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                val resolvedIps = resolveDomainForMode(session, mode, hostLower, binding, wifi, hotspot, localIps)
                if (resolvedIps.isEmpty()) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                // Validate EVERY resolved A/AAAA IP against mode Hard ACL: if ANY is disallowed -> ACL_DENIED (§1.5, #8083 3)!
                val validatedList = ArrayList<Pair<EdgeSsrfGuard.NormalizedIp, TunnelDialRoute>>(resolvedIps.size)
                for (rawIp in resolvedIps) {
                    val norm = EdgeSsrfGuard.normalizeIp(rawIp)
                        ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                    // Reject IPv4-mapped IPv6 answers if an AAAA record encodes ::ffff:...
                    if (':' in rawIp && norm.family != 6) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                    }
                    val route = classifyDialRoute(norm, mode, session.lanKind, wifi, hotspot, localIps)
                        ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                    validatedList.add(norm to route)
                }
                val (chosen, route) = validatedList.first()
                val display = if (chosen.family == 6) {
                    EdgeSsrfGuard.formatCanonicalIpv6(chosen.ip.split(':').map { it.toInt(16) }.toIntArray())
                } else {
                    chosen.ip
                }
                ResolvedDialTarget(
                    pinnedIp = display,
                    displayIp = display,
                    pinnedNorm = chosen,
                    port = port,
                    route = route,
                )
            }
            else -> throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        }
    }

    private suspend fun resolveDomainForMode(
        session: TunnelSession,
        mode: EdgeTunnelEgressMode,
        hostname: String,
        binding: EdgeNetworkBinding,
        wifi: EdgeWifiInfo?,
        hotspot: EdgeHotspotInfo?,
        localIps: Set<String>,
    ): List<String> = when (mode) {
        EdgeTunnelEgressMode.LAN_ONLY -> when (session.lanKind) {
            TunnelLanKind.WIFI -> {
                val w = wifi ?: throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                resolveDomainViaPhysicalWifiDns(session, hostname, binding, w, localIps)
            }
            TunnelLanKind.HOTSPOT -> {
                val hs = hotspot ?: throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                val explicitDns = session.dnsServer
                    ?: throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                resolveDomainViaHotspotDns(explicitDns, hostname, binding, hs, localIps)
            }
            TunnelLanKind.NONE -> throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
        }
        EdgeTunnelEgressMode.PUBLIC_ONLY -> {
            resolveDomainViaBoundSystemDns(hostname, binding)
        }
        EdgeTunnelEgressMode.LAN_AND_PUBLIC -> when (session.lanKind) {
            TunnelLanKind.WIFI -> {
                val w = wifi ?: throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                val wifiServers = selectPhysicalWifiDnsServers(session.dnsServer, w, localIps)
                if (wifiServers.isNotEmpty()) {
                    val viaWifi = try {
                        resolveDomainViaPhysicalWifiDns(session, hostname, binding, w, localIps)
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: OpenFailException) {
                        if (e.code == EdgeTunnelOpenErrorCode.VPN_LOCKDOWN ||
                            e.code == EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE ||
                            e.code == EdgeTunnelOpenErrorCode.ACL_DENIED ||
                            session.dnsServer != null
                        ) {
                            throw e
                        }
                        emptyList()
                    }
                    if (viaWifi.isNotEmpty()) return viaWifi
                }
                if (session.dnsServer != null) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                resolveDomainViaBoundSystemDns(hostname, binding)
            }
            TunnelLanKind.HOTSPOT -> {
                val hs = hotspot ?: throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                val explicitDns = session.dnsServer
                if (explicitDns != null) {
                    resolveDomainViaHotspotDns(explicitDns, hostname, binding, hs, localIps)
                } else {
                    resolveDomainViaBoundSystemDns(hostname, binding)
                }
            }
            TunnelLanKind.NONE -> throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
        }
    }

    private suspend fun resolveDomainViaHotspotDns(
        explicitDns: String,
        hostname: String,
        binding: EdgeNetworkBinding,
        hotspot: EdgeHotspotInfo,
        localIps: Set<String>,
    ): List<String> {
        val validServer = validateExplicitHotspotDnsServer(explicitDns, hotspot, localIps)
            ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        val serverNorm = EdgeSsrfGuard.normalizeIp(validServer)
            ?: throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
        val serverAddr = runCatching { InetAddress.getByName(validServer) }.getOrNull()
            ?: throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        val collected = LinkedHashSet<String>()
        var anyOk = false
        for (rt in listOf(EdgeDnsCodec.RecordType.A, EdgeDnsCodec.RecordType.AAAA)) {
            val encoded = try {
                EdgeDnsCodec.encodeQuery(hostname, rt)
            } catch (_: Throwable) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
            }
            val resp = try {
                val udpResp = sendHotspotDnsUdp(encoded, serverAddr, serverNorm.family, binding)
                if (!udpResp.truncated) udpResp else sendHotspotDnsTcp(encoded, serverAddr, serverNorm.family, binding)
            } catch (e: CancellationException) {
                throw e
            } catch (e: OpenFailException) {
                if (e.code == EdgeTunnelOpenErrorCode.VPN_LOCKDOWN || e.code == EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE) {
                    throw e
                }
                null
            }
            if (resp != null) {
                anyOk = true
                for (ans in resp.answers) {
                    if (ans.type == "A" || ans.type == "AAAA") {
                        collected.add(ans.value)
                    }
                }
            }
        }
        if (!anyOk || collected.isEmpty()) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        }
        return collected.toList()
    }

    private suspend fun sendHotspotDnsUdp(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        serverFamily: Int,
        binding: EdgeNetworkBinding,
    ): EdgeDnsCodec.DecodedResponse {
        var sock: DatagramSocket? = null
        val closeSock = { runCatching { sock?.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            return withCancellableClose(onClose = closeSock) {
                val created = try {
                    binding.createHotspotDatagramSocket(serverFamily)
                } catch (_: EdgeException) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                } catch (_: Throwable) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                sock = created
                created.soTimeout = dnsQueryTimeoutMs
                created.connect(serverAddr, testDnsPort)
                created.send(DatagramPacket(encoded.packet, encoded.packet.size))
                val recvBuf = ByteArray(4096)
                val recvPkt = DatagramPacket(recvBuf, recvBuf.size)
                created.receive(recvPkt)
                val payload = recvBuf.copyOf(recvPkt.length)
                EdgeDnsCodec.decodeResponse(payload, encoded.transactionId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: OpenFailException) {
            throw e
        } catch (_: Throwable) {
            currentCoroutineContext().ensureActive()
            if (binding.isLost() || binding.isHotspotLost()) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
            }
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        } finally {
            closeSock()
            unregisterNet()
        }
    }

    private suspend fun sendHotspotDnsTcp(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        serverFamily: Int,
        binding: EdgeNetworkBinding,
    ): EdgeDnsCodec.DecodedResponse {
        val factory = binding.hotspotSocketFactoryForFamily(serverFamily)
            ?: throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
        var sock: Socket? = null
        val closeSock = { runCatching { sock?.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            return withCancellableClose(onClose = closeSock) {
                val created = try {
                    EdgeFieldTransport.createDirectSocket(factory)
                } catch (_: EdgeException) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                } catch (_: Throwable) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                sock = created
                created.soTimeout = dnsQueryTimeoutMs
                created.connect(InetSocketAddress(serverAddr, testDnsPort), dnsQueryTimeoutMs)
                val out = created.getOutputStream()
                val len = encoded.packet.size
                val framed = ByteArray(2 + len)
                framed[0] = ((len ushr 8) and 0xFF).toByte()
                framed[1] = (len and 0xFF).toByte()
                System.arraycopy(encoded.packet, 0, framed, 2, len)
                out.write(framed)
                out.flush()

                val inp = created.getInputStream()
                val hdr = readExactBytes(inp, 2)
                val respLen = ((hdr[0].toInt() and 0xFF) shl 8) or (hdr[1].toInt() and 0xFF)
                if (respLen < 12 || respLen > 65535) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                val respBytes = readExactBytes(inp, respLen)
                EdgeDnsCodec.decodeResponse(respBytes, encoded.transactionId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: OpenFailException) {
            throw e
        } catch (_: Throwable) {
            currentCoroutineContext().ensureActive()
            if (binding.isLost() || binding.isHotspotLost()) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
            }
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        } finally {
            closeSock()
            unregisterNet()
        }
    }

    private suspend fun resolveDomainViaBoundSystemDns(
        hostname: String,
        binding: EdgeNetworkBinding,
    ): List<String> = withContext(ioDispatcher) {
        val addrs = try {
            binding.resolveAll(hostname)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        }
        if (addrs.isEmpty()) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        }
        addrs.mapNotNull { it.hostAddress }
    }

    /**
     * Resolve `domain` strictly via physical Wi-Fi RFC 1035 DNS (`EdgeDnsCodec` over `bindWifiDatagramSocket` /
     * `wifiSocketFactory`). NEVER falls back to OS `getaddrinfo()` / `InetAddress.getAllByName()` (§1.5).
     */
    private suspend fun resolveDomainViaPhysicalWifiDns(
        session: TunnelSession,
        hostname: String,
        binding: EdgeNetworkBinding,
        wifi: EdgeWifiInfo,
        localIps: Set<String>,
    ): List<String> {
        val dnsServers = selectPhysicalWifiDnsServers(session.dnsServer, wifi, localIps)
        if (dnsServers.isEmpty()) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        }

        val collected = LinkedHashSet<String>()
        var anyQuerySucceeded = false
        for (serverIp in dnsServers) {
            val serverAddr = runCatching { InetAddress.getByName(serverIp) }.getOrNull() ?: continue
            var serverResponded = false
            for (rt in listOf(EdgeDnsCodec.RecordType.A, EdgeDnsCodec.RecordType.AAAA)) {
                val encoded = try {
                    EdgeDnsCodec.encodeQuery(hostname, rt)
                } catch (_: Throwable) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.ACL_DENIED)
                }
                val resp = try {
                    sendWifiDnsQuery(encoded, serverAddr, binding)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: OpenFailException) {
                    if (e.code == EdgeTunnelOpenErrorCode.VPN_LOCKDOWN || e.code == EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE) {
                        throw e
                    }
                    null
                }
                if (resp != null) {
                    serverResponded = true
                    anyQuerySucceeded = true
                    for (ans in resp.answers) {
                        if (ans.type == "A" || ans.type == "AAAA") {
                            collected.add(ans.value)
                        }
                    }
                }
            }
            if (serverResponded) break
        }

        if (!anyQuerySucceeded || collected.isEmpty()) {
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        }
        return collected.toList()
    }

    private suspend fun sendWifiDnsQuery(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        binding: EdgeNetworkBinding,
    ): EdgeDnsCodec.DecodedResponse {
        val udpResp = sendWifiDnsUdp(encoded, serverAddr, binding)
        if (!udpResp.truncated) return udpResp
        return sendWifiDnsTcp(encoded, serverAddr, binding)
    }

    private suspend fun sendWifiDnsUdp(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        binding: EdgeNetworkBinding,
    ): EdgeDnsCodec.DecodedResponse {
        val sock = DatagramSocket()
        val closeSock = { runCatching { sock.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            return withCancellableClose(onClose = closeSock) {
                try {
                    binding.bindWifiDatagramSocket(sock)
                } catch (e: EdgeException) {
                    if (e.code == EdgeErrorCode.EDGE_VPN_LOCKDOWN) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                    }
                    throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                } catch (t: Throwable) {
                    if (EdgeNetPrimitives.isVpnLockdownFailure(t)) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                    }
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                sock.soTimeout = dnsQueryTimeoutMs
                sock.connect(serverAddr, testDnsPort)
                sock.send(DatagramPacket(encoded.packet, encoded.packet.size))
                val recvBuf = ByteArray(4096)
                val recvPkt = DatagramPacket(recvBuf, recvBuf.size)
                sock.receive(recvPkt)
                val payload = recvBuf.copyOf(recvPkt.length)
                EdgeDnsCodec.decodeResponse(payload, encoded.transactionId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: OpenFailException) {
            throw e
        } catch (t: Throwable) {
            currentCoroutineContext().ensureActive()
            if (binding.isLost() || binding.isWifiLost()) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
            }
            if (EdgeNetPrimitives.isVpnLockdownFailure(t)) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
            }
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        } finally {
            closeSock()
            unregisterNet()
        }
    }

    private suspend fun sendWifiDnsTcp(
        encoded: EdgeDnsCodec.EncodedQuery,
        serverAddr: InetAddress,
        binding: EdgeNetworkBinding,
    ): EdgeDnsCodec.DecodedResponse {
        val factory = binding.wifiSocketFactory
            ?: throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
        var sock: Socket? = null
        val closeSock = { runCatching { sock?.close() }; Unit }
        val unregisterNet = binding.registerCancelable(closeSock)
        try {
            return withCancellableClose(onClose = closeSock) {
                val created = try {
                    EdgeFieldTransport.createDirectSocket(factory)
                } catch (e: EdgeException) {
                    if (e.code == EdgeErrorCode.EDGE_VPN_LOCKDOWN) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                    }
                    throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
                } catch (t: Throwable) {
                    if (EdgeNetPrimitives.isVpnLockdownFailure(t)) {
                        throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
                    }
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                sock = created
                created.soTimeout = dnsQueryTimeoutMs
                created.connect(InetSocketAddress(serverAddr, testDnsPort), dnsQueryTimeoutMs)
                val out = created.getOutputStream()
                val len = encoded.packet.size
                val framed = ByteArray(2 + len)
                framed[0] = ((len ushr 8) and 0xFF).toByte()
                framed[1] = (len and 0xFF).toByte()
                System.arraycopy(encoded.packet, 0, framed, 2, len)
                out.write(framed)
                out.flush()

                val inp = created.getInputStream()
                val hdr = readExactBytes(inp, 2)
                val respLen = ((hdr[0].toInt() and 0xFF) shl 8) or (hdr[1].toInt() and 0xFF)
                if (respLen < 12 || respLen > 65535) {
                    throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
                }
                val respBytes = readExactBytes(inp, respLen)
                EdgeDnsCodec.decodeResponse(respBytes, encoded.transactionId)
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: OpenFailException) {
            throw e
        } catch (t: Throwable) {
            currentCoroutineContext().ensureActive()
            if (binding.isLost() || binding.isWifiLost()) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.WIFI_UNAVAILABLE)
            }
            if (EdgeNetPrimitives.isVpnLockdownFailure(t)) {
                throw OpenFailException(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN)
            }
            throw OpenFailException(EdgeTunnelOpenErrorCode.DNS_FAILED)
        } finally {
            closeSock()
            unregisterNet()
        }
    }

    internal fun classifyDialRoute(
        norm: EdgeSsrfGuard.NormalizedIp,
        mode: EdgeTunnelEgressMode,
        lanKind: TunnelLanKind,
        wifi: EdgeWifiInfo?,
        hotspot: EdgeHotspotInfo?,
        localIps: Set<String>,
    ): TunnelDialRoute? = when (mode) {
        EdgeTunnelEgressMode.LAN_ONLY -> when (lanKind) {
            TunnelLanKind.WIFI -> if (wifi != null && isAllowedTunnelIp(norm, wifi, localIps)) TunnelDialRoute.WIFI_LAN else null
            TunnelLanKind.HOTSPOT -> if (hotspot != null && isAllowedHotspotTunnelIp(norm, hotspot, localIps)) TunnelDialRoute.HOTSPOT_LAN else null
            TunnelLanKind.NONE -> null
        }
        EdgeTunnelEgressMode.PUBLIC_ONLY ->
            if (isAllowedPublicTunnelIp(norm, localIps)) TunnelDialRoute.PUBLIC_DEFAULT else null
        EdgeTunnelEgressMode.LAN_AND_PUBLIC -> when {
            lanKind == TunnelLanKind.WIFI && wifi != null && isAllowedTunnelIp(norm, wifi, localIps) -> TunnelDialRoute.WIFI_LAN
            lanKind == TunnelLanKind.HOTSPOT && hotspot != null && isAllowedHotspotTunnelIp(norm, hotspot, localIps) -> TunnelDialRoute.HOTSPOT_LAN
            isAllowedPublicTunnelIp(norm, localIps) -> TunnelDialRoute.PUBLIC_DEFAULT
            else -> null
        }
    }

    /**
     * Decide whether [norm] is permitted under [mode] and which socket route it must use:
     * - Returns `true` -> allowed LAN target (MUST dial bound to physical Wi-Fi `wifiSocketFactory`)
     * - Returns `false` -> allowed public unicast target (MUST dial via default `binding.socketFactory`)
     * - Returns `null` -> FORBIDDEN (`OPEN_ERR(acl_denied)`)
     */
    internal fun classifyAllowedTargetRoute(
        norm: EdgeSsrfGuard.NormalizedIp,
        mode: EdgeTunnelEgressMode,
        wifi: EdgeWifiInfo?,
        localIps: Set<String>,
    ): Boolean? = when (classifyDialRoute(norm, mode, if (wifi != null) TunnelLanKind.WIFI else TunnelLanKind.NONE, wifi, null, localIps)) {
        TunnelDialRoute.WIFI_LAN -> true
        TunnelDialRoute.HOTSPOT_LAN -> true
        TunnelDialRoute.PUBLIC_DEFAULT -> false
        null -> null
    }

    internal fun isAllowedPublicTunnelIp(
        norm: EdgeSsrfGuard.NormalizedIp,
        localIps: Set<String>,
    ): Boolean {
        if (norm.ip in testAllowedPublicLoopbackTargets &&
            (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")
        ) {
            return true
        }
        if (norm.ip in localIps) return false
        if (norm.ip == "255.255.255.255") return false
        if (EdgeSsrfGuard.isFakeIp(norm.ip)) return false
        if (EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip)) return false
        // EdgeSsrfGuard.classifyIp returns PUBLIC ONLY for routable public unicast IPv4/IPv6 (rejects loopback,
        // link-local/metadata, 100.100.100.200, CGNAT 100.64/10, Fake-IP 198.18/15, RFC1918, ULA, multicast,
        // broadcast, unspecified, reserved, NAT64, 6to4, Teredo, etc.).
        return EdgeSsrfGuard.classifyIp(norm.ip, localIps) == EdgeSsrfGuard.IpClass.PUBLIC
    }

    internal fun isAllowedTunnelIp(
        norm: EdgeSsrfGuard.NormalizedIp,
        wifi: EdgeWifiInfo,
        localIps: Set<String>,
    ): Boolean {
        if (norm.ip in testAllowedLoopbackTargets &&
            (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")
        ) {
            return true
        }
        if (norm.ip in localIps) return false
        if (EdgeSsrfGuard.classifyIp(norm.ip, localIps) != EdgeSsrfGuard.IpClass.PRIVATE_LAN) return false
        if (!EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip)) return false
        if (EdgeSsrfGuard.isFakeIp(norm.ip)) return false
        if (EdgeSsrfGuard.isDirectedBroadcast(norm.ip, wifi.ipv4, wifi.prefixLength)) return false
        return EdgeSsrfGuard.isInEffectiveScanSubnet(norm.ip, wifi.ipv4, wifi.prefixLength, wifi.ipv6)
    }

    private fun validateExplicitDnsServer(
        rawDns: String,
        wifi: EdgeWifiInfo,
        localIps: Set<String>,
    ): String? {
        val trimmed = rawDns.trim()
        if (trimmed.isEmpty() || EdgeSsrfGuard.hasAmbiguousIpSpelling(trimmed)) return null
        val norm = EdgeSsrfGuard.normalizeIp(trimmed) ?: return null
        // Reject IPv4-mapped IPv6 (`::ffff:...`).
        if (':' in trimmed && norm.family != 6) return null
        if (testAllowLoopbackDnsServer && (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")) {
            return if (norm.family == 6) "::1" else norm.ip
        }
        if (!isAllowedTunnelIp(norm, wifi, localIps)) return null
        return if (norm.family == 6) {
            EdgeSsrfGuard.formatCanonicalIpv6(norm.ip.split(':').map { it.toInt(16) }.toIntArray())
        } else {
            norm.ip
        }
    }

    private fun selectPhysicalWifiDnsServers(
        explicitDns: String?,
        wifi: EdgeWifiInfo,
        localIps: Set<String>,
    ): List<String> {
        if (explicitDns != null) {
            val valid = validateExplicitDnsServer(explicitDns, wifi, localIps)
            return if (valid != null) listOf(valid) else emptyList()
        }
        val out = LinkedHashSet<String>()
        for (raw in wifi.dnsServers) {
            val trimmed = raw.trim()
            if (trimmed.isEmpty() || EdgeSsrfGuard.hasAmbiguousIpSpelling(trimmed)) continue
            val norm = EdgeSsrfGuard.normalizeIp(trimmed) ?: continue
            if (':' in trimmed && norm.family != 6) continue
            if (testAllowLoopbackDnsServer && (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")) {
                out.add(if (norm.family == 6) "::1" else norm.ip)
                continue
            }
            if (EdgeSsrfGuard.isFakeIp(norm.ip)) continue
            if (norm.ip in localIps) continue
            if (EdgeSsrfGuard.classifyIp(norm.ip, localIps) == EdgeSsrfGuard.IpClass.FORBIDDEN) continue
            if (EdgeSsrfGuard.isDirectedBroadcast(norm.ip, wifi.ipv4, wifi.prefixLength)) continue
            val canonical = if (norm.family == 6) {
                EdgeSsrfGuard.formatCanonicalIpv6(norm.ip.split(':').map { it.toInt(16) }.toIntArray())
            } else {
                norm.ip
            }
            out.add(canonical)
        }
        return out.toList()
    }

    internal fun isAllowedHotspotTunnelIp(
        norm: EdgeSsrfGuard.NormalizedIp,
        hotspot: EdgeHotspotInfo,
        localIps: Set<String>,
    ): Boolean {
        if (norm.ip in testAllowedLoopbackTargets &&
            (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")
        ) {
            return true
        }
        if (norm.ip in localIps) return false
        if (EdgeSsrfGuard.classifyIp(norm.ip, localIps) != EdgeSsrfGuard.IpClass.PRIVATE_LAN) return false
        if (!EdgeSsrfGuard.isPrivateRfc1918OrUla(norm.ip)) return false
        if (EdgeSsrfGuard.isFakeIp(norm.ip)) return false
        if (EdgeSsrfGuard.isDirectedBroadcast(norm.ip, hotspot.ipv4, hotspot.prefixLength)) return false
        return EdgeSsrfGuard.isInEffectiveScanSubnet(norm.ip, hotspot.ipv4, hotspot.prefixLength, hotspot.ipv6)
    }

    private fun validateExplicitHotspotDnsServer(
        rawDns: String,
        hotspot: EdgeHotspotInfo,
        localIps: Set<String>,
    ): String? {
        val trimmed = rawDns.trim()
        if (trimmed.isEmpty() || EdgeSsrfGuard.hasAmbiguousIpSpelling(trimmed)) return null
        val norm = EdgeSsrfGuard.normalizeIp(trimmed) ?: return null
        if (':' in trimmed && norm.family != 6) return null
        if (testAllowLoopbackDnsServer && (norm.ip == "127.0.0.1" || norm.ip == "0000:0000:0000:0000:0000:0000:0000:0001")) {
            return if (norm.family == 6) "::1" else norm.ip
        }
        if (!isAllowedHotspotTunnelIp(norm, hotspot, localIps)) return null
        return if (norm.family == 6) {
            EdgeSsrfGuard.formatCanonicalIpv6(norm.ip.split(':').map { it.toInt(16) }.toIntArray())
        } else {
            norm.ip
        }
    }

    private fun collectOwnIps(
        binding: EdgeNetworkBinding,
        wifi: EdgeWifiInfo?,
        hotspot: EdgeHotspotInfo? = binding.hotspotInfo(),
    ): Set<String> {
        val out = LinkedHashSet<String>(binding.localInterfaceIps())
        wifi?.ipv4?.let { EdgeSsrfGuard.normalizeIp(it)?.ip?.let(out::add) }
        if (wifi != null) {
            for (v6 in wifi.ipv6) {
                EdgeSsrfGuard.normalizeIp(v6)?.ip?.let(out::add)
            }
        }
        hotspot?.ipv4?.let { EdgeSsrfGuard.normalizeIp(it)?.ip?.let(out::add) }
        if (hotspot != null) {
            for (v6 in hotspot.ipv6) {
                EdgeSsrfGuard.normalizeIp(v6)?.ip?.let(out::add)
            }
        }
        return out
    }

    // -------------------------------------------------------------------------
    // Monotonic clock & inline assertFreshLocked
    // -------------------------------------------------------------------------

    private fun sampleBootMonoLocked(): Long? {
        if (clockUntrusted) return null
        val sample = try {
            bootMonoMs()
        } catch (_: Throwable) {
            clockUntrusted = true
            return null
        }
        if (sample < 0L) {
            clockUntrusted = true
            return null
        }
        if (lastBootMonoSample != Long.MIN_VALUE && sample < lastBootMonoSample) {
            clockUntrusted = true
            return null
        }
        lastBootMonoSample = sample
        return sample
    }

    private fun sampleBootMonoNoMutateLocked(): Long? =
        if (clockUntrusted || lastBootMonoSample == Long.MIN_VALUE) null else lastBootMonoSample

    private fun assertFreshLocked(nowMono: Long?, serviceJustDropped: Boolean = false): List<TeardownPlan> {
        val plans = ArrayList<TeardownPlan>()
        val inForegroundAndUnlocked = gate.isForeground && gate.isDeviceUnlocked && gate.isAppUnlocked
        val iter = tunnels.values.iterator()
        while (iter.hasNext()) {
            val s = iter.next()
            val wifi = s.binding.wifiInfo()
            val hotspot = s.binding.hotspotInfo()
            val needsLan = s.egressMode.allowsLan
            val lanMissing = needsLan && when (s.lanKind) {
                TunnelLanKind.WIFI -> s.binding.isWifiLost() || wifi == null || !wifi.available
                TunnelLanKind.HOTSPOT -> s.binding.isHotspotLost() || hotspot == null || !hotspot.available || s.binding.hotspotSocketFactory == null
                TunnelLanKind.NONE -> true
            }
            val reason: String? = when {
                nowMono == null -> "clock_untrusted"
                !gate.enabled -> EdgeErrorCode.EDGE_DISABLED.wire
                !gate.isAppUnlocked -> "device_locked"
                s.egressMode.allowsPublic && (!allowPublicEgress || s.approvedPublicEgressEpoch != publicEgressEpoch) ->
                    "egress_disabled"
                s.binding.isVpnLockdown() -> EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire
                s.binding.isLost() ->
                    if (needsLan) EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire else "network_changed"
                lanMissing ->
                    EdgeErrorCode.EDGE_WIFI_UNAVAILABLE.wire
                needsLan && s.binding.localNetworkPermission() != "granted" ->
                    EdgeErrorCode.EDGE_PERMISSION_DENIED.wire
                s.state == EdgeTunnelState.PENDING_APPROVAL -> when {
                    !inForegroundAndUnlocked -> EdgeErrorCode.APPROVAL_UNAVAILABLE.wire
                    nowMono >= s.approvalDeadlineMonoMs -> EdgeErrorCode.EDGE_EXPIRED.wire
                    else -> null
                }
                s.state == EdgeTunnelState.ACCEPTED || s.state == EdgeTunnelState.OPENING -> when {
                    // In-flight approvals (not yet ACTIVE) MUST abort immediately on background/lock — never resurrect on late callbacks (§0.1, §1.2).
                    !inForegroundAndUnlocked ->
                        if (!gate.isForeground) "app_backgrounded" else "device_locked"
                    nowMono >= s.hardDeadlineMonoMs -> "ttl_expired"
                    nowMono >= s.attachDeadlineMonoMs -> "attach_timeout"
                    else -> null
                }
                else -> when {
                    s.state == EdgeTunnelState.ACTIVE && nowMono >= s.hardDeadlineMonoMs ->
                        "ttl_expired"
                    s.state == EdgeTunnelState.ACTIVE && (nowMono - s.lastActivityMonoMs) >= s.idleTimeoutSec * 1_000L ->
                        "idle_timeout"
                    s.state == EdgeTunnelState.ACTIVE && (nowMono - s.lastPongMonoMs) >= PONG_DEADLINE_MS ->
                        "pong_timeout"
                    !inForegroundAndUnlocked -> when {
                        !s.keepAliveInBackground ->
                            if (!gate.isForeground) "app_backgrounded" else "device_locked"
                        !backgroundServiceActive ->
                            if (serviceJustDropped) "background_service_stopped"
                            else if (!gate.isForeground) "app_backgrounded"
                            else "device_locked"
                        else -> null
                    }
                    else -> null
                }
            }
            if (reason != null) {
                iter.remove()
                plans.add(
                    detachSessionLocked(
                        session = s,
                        reason = reason,
                        notifyServer = reason != EdgeErrorCode.EDGE_EXPIRED.wire,
                        sendDenyDecision = s.state == EdgeTunnelState.PENDING_APPROVAL &&
                            (reason == EdgeErrorCode.APPROVAL_UNAVAILABLE.wire || reason == "egress_disabled"),
                    ),
                )
            }
        }
        if (tunnels.isEmpty()) stopWatchdogLocked()
        return plans
    }

    private fun detachSessionLocked(
        session: TunnelSession,
        reason: String,
        notifyServer: Boolean,
        sendDenyDecision: Boolean = false,
        wsCloseCode: Int = EdgeTunnelCodec.WS_CLOSE_NORMAL,
    ): TeardownPlan {
        val prevState = session.state
        session.state = EdgeTunnelState.CLOSED
        recordClosedTunnelIdLocked(session.tunnelId)
        lastCloseReason = reason
        closeEventSeq += 1L
        val detachedStreams = ArrayList<TunnelStream>(session.streams.values)
        session.streams.clear()
        for (st in detachedStreams) {
            st.closed = true
        }
        val ws = session.ws
        session.ws = null
        val acceptJob = session.acceptJob
        session.acceptJob = null
        val unregisterNet = session.unregisterNetworkCancelable
        session.unregisterNetworkCancelable = null
        return TeardownPlan(
            tunnelId = session.tunnelId,
            api = session.api,
            pairingEpoch = session.pairingEpoch,
            networkEpoch = session.networkEpoch,
            reason = reason,
            prevState = prevState,
            notifyServer = notifyServer,
            sendDenyDecision = sendDenyDecision,
            ws = ws,
            wsCloseCode = wsCloseCode,
            acceptJob = acceptJob,
            unregisterNetwork = unregisterNet,
            streams = detachedStreams,
        )
    }

    private fun executeTeardowns(plans: List<TeardownPlan>) {
        if (plans.isEmpty()) return
        for (plan in plans) {
            try {
                plan.unregisterNetwork?.invoke()
            } catch (_: Throwable) {
            }
            plan.acceptJob?.cancel()
            val ws = plan.ws
            for (st in plan.streams) {
                if (ws != null) {
                    runCatching { ws.sendBinary(EdgeTunnelCodec.encodeRst(st.streamId, EdgeTunnelRstReason.TUNNEL_CLOSING)) }
                }
                closeStreamResources(st)
            }
            if (ws != null) {
                runCatching { ws.close(plan.wsCloseCode, plan.reason.take(64)) }
                runCatching { ws.cancel() }
            }
            if (plan.notifyServer) {
                if (plan.sendDenyDecision) {
                    sendDenyBestEffort(
                        api = plan.api,
                        tunnelId = plan.tunnelId,
                        errorCode = plan.reason,
                        pairingEpoch = plan.pairingEpoch,
                        networkEpoch = plan.networkEpoch,
                    )
                } else if (plan.prevState != EdgeTunnelState.PENDING_APPROVAL) {
                    sendCloseBestEffort(
                        api = plan.api,
                        tunnelId = plan.tunnelId,
                        reason = plan.reason,
                        pairingEpoch = plan.pairingEpoch,
                    )
                }
            }
        }
    }

    private fun failOpenAndRemove(session: TunnelSession, stream: TunnelStream, code: EdgeTunnelOpenErrorCode) {
        val ws = synchronized(stateLock) {
            if (stream.closed) return
            stream.closed = true
            session.streams.remove(stream.streamId)
            if (tunnels[session.tunnelId] === session && session.state == EdgeTunnelState.ACTIVE) session.ws else null
        }
        closeStreamResources(stream)
        ws?.sendBinary(EdgeTunnelCodec.encodeOpenErr(stream.streamId, code))
        publishNow()
    }

    private fun destroyStreamAndSendRst(session: TunnelSession, streamId: Long, reason: EdgeTunnelRstReason) {
        destroyStream(session, streamId, sendRst = reason)
    }

    private fun destroyStream(session: TunnelSession, streamId: Long, sendRst: EdgeTunnelRstReason?) {
        val (stream, ws) = synchronized(stateLock) {
            val st = session.streams.remove(streamId)
            st?.closed = true
            val activeWs = if (tunnels[session.tunnelId] === session && session.state == EdgeTunnelState.ACTIVE) session.ws else null
            st to activeWs
        }
        if (sendRst != null && ws != null) {
            runCatching { ws.sendBinary(EdgeTunnelCodec.encodeRst(streamId, sendRst)) }
        }
        if (stream != null) {
            closeStreamResources(stream)
            publishNow()
        }
    }

    private fun closeStreamResources(stream: TunnelStream) {
        stream.writeChannel.close()
        stream.sendWindowSignal.close()
        runCatching { stream.socket?.close() }
        stream.socket = null
        stream.dialJob?.cancel()
        stream.readerJob?.cancel()
        stream.writerJob?.cancel()
        runCatching { stream.unregisterNetwork?.invoke() }
        stream.unregisterNetwork = null
    }

    private fun isStreamStillAlive(session: TunnelSession, stream: TunnelStream): Boolean {
        val (alive, plans) = synchronized(stateLock) {
            val nowMono = sampleBootMonoLocked()
            val td = assertFreshLocked(nowMono)
            val ok = nowMono != null &&
                !stream.closed &&
                tunnels[session.tunnelId] === session &&
                session.state == EdgeTunnelState.ACTIVE
            ok to td
        }
        if (plans.isNotEmpty()) {
            executeTeardowns(plans)
            publishNow()
        }
        return alive
    }

    private fun ensureWatchdogLocked() {
        if (watchdogJob?.isActive == true) return
        watchdogJob = scope.launch(ioDispatcher) {
            while (true) {
                delay(watchdogIntervalMs)
                sweep()
                val empty = synchronized(stateLock) { tunnels.isEmpty() }
                if (empty) break
            }
        }
    }

    private fun stopWatchdogLocked() {
        watchdogJob?.cancel()
        watchdogJob = null
    }

    private fun recordClosedTunnelIdLocked(tunnelId: String) {
        closedTunnelIds.add(tunnelId)
        while (closedTunnelIds.size > MAX_CLOSED_TUNNEL_TOMBSTONES) {
            val iter = closedTunnelIds.iterator()
            if (iter.hasNext()) {
                iter.next()
                iter.remove()
            } else {
                break
            }
        }
    }

    private fun publishNow() {
        val snap = synchronized(stateLock) {
            buildSnapshotLocked(sampleBootMonoNoMutateLocked())
        }
        onStateChanged(snap)
    }

    private fun buildSnapshotLocked(nowMono: Long?): EdgeTunnelSnapshot {
        var pending: EdgeTunnelUiItem? = null
        val active = ArrayList<EdgeTunnelUiItem>()
        for (s in tunnels.values) {
            val effectiveExpiresAt = if (s.state == EdgeTunnelState.PENDING_APPROVAL) {
                s.expiresAtWall
            } else if (nowMono != null && s.hardDeadlineMonoMs > 0L) {
                // Report actual remaining TTL countdown (NOT the short approval-window `expiresAtWall`; #8023 K3).
                val remainingTtlMs = (s.hardDeadlineMonoMs - nowMono).coerceAtLeast(0L)
                val projected = wallNowMs() + remainingTtlMs
                if (s.activeExpiresAtWall > 0L) minOf(s.activeExpiresAtWall, projected) else projected
            } else {
                s.activeExpiresAtWall.takeIf { it > 0L } ?: s.expiresAtWall
            }
            val item = EdgeTunnelUiItem(
                tunnelId = s.tunnelId,
                state = s.state,
                requesterName = s.requesterName,
                requesterLabel = s.requesterLabel,
                allowedSubnet = s.allowedSubnet,
                egressMode = s.egressMode,
                canOptIntoPublicEgress = allowPublicEgress &&
                    s.state == EdgeTunnelState.PENDING_APPROVAL &&
                    s.egressMode == EdgeTunnelEgressMode.LAN_ONLY &&
                    s.allowedSubnet != null &&
                    s.networkTransport != "hotspot" &&
                    s.networkTransport != "vpn",
                publicEgressEpoch = publicEgressEpoch,
                networkTransport = s.networkTransport,
                networkEpoch = s.networkEpoch,
                ttlSec = s.ttlSec,
                idleTimeoutSec = s.idleTimeoutSec,
                dnsServer = s.dnsServer,
                activeStreams = s.streams.size,
                bytesIn = s.bytesIn,
                bytesOut = s.bytesOut,
                approvalRemainingMs = if (s.state == EdgeTunnelState.PENDING_APPROVAL && nowMono != null) {
                    (s.approvalDeadlineMonoMs - nowMono).coerceAtLeast(0L)
                } else {
                    0L
                },
                expiresAt = effectiveExpiresAt,
                keepAliveInBackground = s.keepAliveInBackground,
                isHotspotLan = s.lanKind == TunnelLanKind.HOTSPOT,
            )
            if (s.state == EdgeTunnelState.PENDING_APPROVAL) {
                if (pending == null) pending = item
            } else if (!s.state.isTerminal) {
                active.add(item)
            }
        }
        return EdgeTunnelSnapshot(
            pendingApproval = pending,
            activeTunnels = active,
            lastCloseReason = lastCloseReason,
            closeEventSeq = closeEventSeq,
        )
    }

    private fun sendDenyBestEffort(
        api: AgentSwitchAPI,
        tunnelId: String,
        errorCode: String,
        pairingEpoch: String,
        networkEpoch: String?,
    ) {
        scope.launch(ioDispatcher) {
            runCatching {
                api.edgeTunnelAccept(
                    tunnelId = tunnelId,
                    request = EdgeTunnelAcceptRequest(
                        decision = "deny",
                        errorCode = errorCode,
                        pairingEpoch = pairingEpoch,
                        networkEpoch = networkEpoch,
                    ),
                )
            }
        }
    }

    private fun sendCloseBestEffort(
        api: AgentSwitchAPI,
        tunnelId: String,
        reason: String,
        pairingEpoch: String,
    ) {
        scope.launch(ioDispatcher) {
            runCatching {
                api.edgeTunnelClose(
                    tunnelId = tunnelId,
                    request = EdgeTunnelCloseRequest(
                        reason = reason,
                        pairingEpoch = pairingEpoch,
                    ),
                )
            }
        }
    }

    private suspend fun <T> withCancellableClose(
        onClose: () -> Unit,
        block: suspend () -> T,
    ): T = coroutineScope {
        val done = AtomicBoolean(false)
        val watcher = launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                awaitCancellation()
            } finally {
                if (!done.get()) onClose()
            }
        }
        try {
            block()
        } finally {
            done.set(true)
            watcher.cancel()
        }
    }

    private fun mapDialConnectError(t: Throwable): EdgeTunnelOpenErrorCode {
        if (t is SocketTimeoutException) return EdgeTunnelOpenErrorCode.TIMEOUT
        if (t is NoRouteToHostException) return EdgeTunnelOpenErrorCode.UNREACHABLE
        if (t is SecurityException) return EdgeTunnelOpenErrorCode.PERM_DENIED
        val msg = t.message?.lowercase().orEmpty()
        return when {
            t is ConnectException && ("refused" in msg || "econnrefused" in msg) -> EdgeTunnelOpenErrorCode.REFUSED
            "timed out" in msg || "timeout" in msg -> EdgeTunnelOpenErrorCode.TIMEOUT
            "unreachable" in msg || "enetunreach" in msg || "ehostunreach" in msg -> EdgeTunnelOpenErrorCode.UNREACHABLE
            "eacces" in msg || "permission denied" in msg -> EdgeTunnelOpenErrorCode.PERM_DENIED
            t is ConnectException -> EdgeTunnelOpenErrorCode.REFUSED
            else -> EdgeTunnelOpenErrorCode.INTERNAL
        }
    }

    private fun readExactBytes(stream: java.io.InputStream, count: Int): ByteArray {
        val out = ByteArray(count)
        var pos = 0
        while (pos < count) {
            val n = stream.read(out, pos, count - pos)
            if (n < 0) throw EOFException("unexpected EOF")
            pos += n
        }
        return out
    }

    private sealed interface StreamWriteItem {
        data class Data(val bytes: ByteArray) : StreamWriteItem
        data object Fin : StreamWriteItem
    }

    private class TunnelStream(
        val streamId: Long,
        val session: TunnelSession,
    ) {
        @Volatile
        var socket: Socket? = null
        @Volatile
        var closed: Boolean = false
        var openConfirmed: Boolean = false
        var sendWindow: Int = EdgeTunnelCodec.INITIAL_STREAM_WINDOW
        var peerRemainingCredit: Int = EdgeTunnelCodec.INITIAL_STREAM_WINDOW
        var unackedWrittenBytes: Int = 0
        var localFinSent: Boolean = false
        var remoteFinReceived: Boolean = false
        var remoteFinApplied: Boolean = false
        var dialJob: Job? = null
        var readerJob: Job? = null
        var writerJob: Job? = null
        var unregisterNetwork: (() -> Unit)? = null
        val writeChannel = Channel<StreamWriteItem>(Channel.UNLIMITED)
        val sendWindowSignal = Channel<Unit>(Channel.CONFLATED)
    }

    private class TunnelSession(
        val tunnelId: String,
        val api: AgentSwitchAPI,
        val nodeFingerprint: String,
        val pairingEpoch: String,
        val networkEpoch: String,
        val networkTransport: String,
        val lanKind: TunnelLanKind,
        val requesterName: String,
        val requesterLabel: String,
        val ttlSec: Int,
        var idleTimeoutSec: Int,
        val expiresAtWall: Long,
        val dnsServer: String?,
        val allowedSubnet: String?,
        var egressMode: EdgeTunnelEgressMode,
        var approvedPublicEgressEpoch: Long,
        val binding: EdgeNetworkBinding,
        var state: EdgeTunnelState,
        val createdMonoMs: Long,
        val approvalDeadlineMonoMs: Long,
    ) {
        var keepAliveInBackground: Boolean = false
        var acceptedMonoMs: Long = 0L
        var activeExpiresAtWall: Long = 0L
        var attachDeadlineMonoMs: Long = 0L
        var hardDeadlineMonoMs: Long = 0L
        var lastActivityMonoMs: Long = createdMonoMs
        var lastPongMonoMs: Long = createdMonoMs
        var lastPingSentMonoMs: Long = createdMonoMs
        var lastOpenedStreamId: Long = 0L
        var bytesIn: Long = 0L
        var bytesOut: Long = 0L
        var ws: EdgeTunnelWebSocket? = null
        var acceptJob: Job? = null
        var unregisterNetworkCancelable: (() -> Unit)? = null
        val streams = LinkedHashMap<Long, TunnelStream>()
    }

    private data class AcceptDispatch(val job: Job)

    private data class TeardownPlan(
        val tunnelId: String,
        val api: AgentSwitchAPI,
        val pairingEpoch: String,
        val networkEpoch: String,
        val reason: String,
        val prevState: EdgeTunnelState,
        val notifyServer: Boolean,
        val sendDenyDecision: Boolean,
        val ws: EdgeTunnelWebSocket?,
        val wsCloseCode: Int,
        val acceptJob: Job?,
        val unregisterNetwork: (() -> Unit)?,
        val streams: List<TunnelStream>,
    )

    private data class Quad<A, B, C, D>(val a: A, val b: B, val c: C, val d: D)

    companion object {
        const val MAX_NON_TERMINAL_TUNNELS: Int = 2
        const val MAX_CLOSED_TUNNEL_TOMBSTONES: Int = 512
        const val APPROVAL_TIMEOUT_MS: Long = 30_000L
        const val ATTACH_TIMEOUT_MS: Long = 10_000L
        const val PING_INTERVAL_MS: Long = 10_000L
        const val PONG_DEADLINE_MS: Long = 25_000L
        const val MIN_TTL_SEC: Int = 60
        const val MAX_TTL_SEC: Int = 900
        const val MIN_IDLE_TIMEOUT_SEC: Int = 30
        const val MAX_IDLE_TIMEOUT_SEC: Int = 600
        const val DEFAULT_WATCHDOG_INTERVAL_MS: Long = 1_000L
        const val DEFAULT_DIAL_CONNECT_TIMEOUT_MS: Int = 10_000
        const val DEFAULT_DNS_QUERY_TIMEOUT_MS: Int = 3_000

        /**
         * Reconcile the phone's user-approved [approved] egress mode with the Daemon's `/accept` reply [rawServerMode]
         * (`#8081 ③`, `#8083 4)`):
         * - Older `v1.8.8` Daemons omit `egressMode` (`null`) and only enforce `lan_only`:
         *   - `LAN_ONLY` -> `LAN_ONLY`
         *   - `LAN_AND_PUBLIC` -> safely downgrades to `LAN_ONLY` (phone enforces LAN-only & UI never claims public!)
         *   - `PUBLIC_ONLY` -> rejected (`null`)
         * - New Daemons echo `egressMode`: NEVER allows server escalation above user approval and rejects unknown values.
         */
        internal fun reconcileServerEgressMode(
            approved: EdgeTunnelEgressMode,
            rawServerMode: String?,
        ): EdgeTunnelEgressMode? {
            if (rawServerMode == null) {
                return when (approved) {
                    EdgeTunnelEgressMode.LAN_ONLY,
                    EdgeTunnelEgressMode.LAN_AND_PUBLIC,
                    -> EdgeTunnelEgressMode.LAN_ONLY
                    EdgeTunnelEgressMode.PUBLIC_ONLY -> null
                }
            }
            val serverMode = EdgeTunnelEgressMode.fromWire(rawServerMode) ?: return null
            return when (approved) {
                EdgeTunnelEgressMode.LAN_ONLY ->
                    if (serverMode == EdgeTunnelEgressMode.LAN_ONLY) EdgeTunnelEgressMode.LAN_ONLY else null
                EdgeTunnelEgressMode.PUBLIC_ONLY ->
                    if (serverMode == EdgeTunnelEgressMode.PUBLIC_ONLY) EdgeTunnelEgressMode.PUBLIC_ONLY else null
                EdgeTunnelEgressMode.LAN_AND_PUBLIC -> when (serverMode) {
                    EdgeTunnelEgressMode.LAN_AND_PUBLIC -> EdgeTunnelEgressMode.LAN_AND_PUBLIC
                    EdgeTunnelEgressMode.LAN_ONLY -> EdgeTunnelEgressMode.LAN_ONLY
                    EdgeTunnelEgressMode.PUBLIC_ONLY -> null
                }
            }
        }

        /**
         * Compute the phone's effective allowed private Wi-Fi subnet (`Edge-v1b-Contract-7846.md` §1.5):
         * - RFC-1918 IPv4 clamped to `/24` when prefix < 24 (e.g. `192.168.31.42/24` -> `192.168.31.0/24`)
         * - Otherwise first IPv6 ULA `/64` prefix (e.g. `fd00::/64`)
         * - Returns `null` if physical Wi-Fi has no private RFC-1918 or ULA address.
         */
        fun computeAllowedSubnet(wifi: EdgeWifiInfo?): String? {
            if (wifi == null || !wifi.available || wifi.vpnLockdown) return null
            val v4 = wifi.ipv4
            val pfx = wifi.prefixLength
            if (v4 != null && pfx != null && pfx in 1..30 &&
                EdgeSsrfGuard.isPrivateRfc1918OrUla(v4) &&
                !EdgeSsrfGuard.isFakeIp(v4)
            ) {
                val effPrefix = maxOf(pfx, 24)
                EdgeSsrfGuard.ipv4SubnetCidr(v4, effPrefix)?.let { return it }
            }
            for (v6 in wifi.ipv6) {
                if (EdgeSsrfGuard.isPrivateRfc1918OrUla(v6)) {
                    EdgeSsrfGuard.ipv6Prefix64Cidr(v6)?.let { return it }
                }
            }
            return null
        }

        /**
         * Compute the phone's effective allowed private hotspot subnet (`#8485`, `#8515`):
         * - RFC-1918 IPv4 clamped to `/24` when prefix < 24 (e.g. `192.168.43.1/24` -> `192.168.43.0/24`)
         * - Otherwise first IPv6 ULA `/64` prefix
         * - Returns `null` if hotspot lacks a private RFC-1918 or IPv6 ULA address.
         */
        fun computeAllowedHotspotSubnet(hotspot: EdgeHotspotInfo?): String? {
            if (hotspot == null || !hotspot.available) return null
            val v4 = hotspot.ipv4
            val pfx = hotspot.prefixLength
            if (v4 != null && pfx != null && pfx in 1..30 &&
                EdgeSsrfGuard.isPrivateRfc1918OrUla(v4) &&
                !EdgeSsrfGuard.isFakeIp(v4)
            ) {
                val effPrefix = maxOf(pfx, 24)
                EdgeSsrfGuard.ipv4SubnetCidr(v4, effPrefix)?.let { return it }
            }
            for (v6 in hotspot.ipv6) {
                if (EdgeSsrfGuard.isPrivateRfc1918OrUla(v6)) {
                    EdgeSsrfGuard.ipv6Prefix64Cidr(v6)?.let { return it }
                }
            }
            return null
        }
    }
}
