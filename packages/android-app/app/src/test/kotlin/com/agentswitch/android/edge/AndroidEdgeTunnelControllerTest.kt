package com.agentswitch.android.edge

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.EndpointProviding
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeTunnelOpenRequest
import com.agentswitch.kit.edge.EdgeTunnelState
import com.agentswitch.kit.edge.EdgeTunnelWebSocket
import com.agentswitch.kit.edge.EdgeTunnelWebSocketConnector
import com.agentswitch.kit.edge.EdgeTunnelWebSocketListener
import com.agentswitch.kit.edge.EdgeWifiInfo
import com.agentswitch.kit.pairing.ServerProfile
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import javax.net.SocketFactory
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject

class AndroidEdgeTunnelControllerTest {

    @Test
    fun controllerWiresForegroundApprovalStopBackgroundLockSwitchForgetAndWakeExpiry() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val settings = HashMap<String, String>()
        val mono = AtomicLong(10_000L)
        val wsClosed = AtomicBoolean(false)
        var lastListener: EdgeTunnelWebSocketListener? = null
        var lastWs: EdgeTunnelWebSocket? = null

        val fakeConnector = EdgeTunnelWebSocketConnector { _, _, _, _, listener ->
            wsClosed.set(false)
            val ws = object : EdgeTunnelWebSocket {
                override fun sendBinary(bytes: ByteArray): Boolean = !wsClosed.get()
                override fun close(code: Int, reason: String): Boolean {
                    wsClosed.set(true)
                    return true
                }
                override fun cancel() {
                    wsClosed.set(true)
                }
            }
            lastListener = listener
            lastWs = ws
            ws
        }

        val binding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:wifi:app-1"
            override val socketFactory: SocketFactory = SocketFactory.getDefault()
            override val wifiSocketFactory: SocketFactory = SocketFactory.getDefault()
            override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
            override fun isLost(): Boolean = false
            override fun observeNetPath(): JsonObject = buildJsonObject {}
            override fun wifiInfo(): EdgeWifiInfo = EdgeWifiInfo(
                available = true,
                interfaceName = "wlan0",
                ipv4 = "192.168.50.12",
                prefixLength = 24,
                cidr = EdgeSsrfGuard.ipv4SubnetCidr("192.168.50.12", 24),
                ipv6 = emptyList(),
                gateway = "192.168.50.1",
                dnsServers = listOf("192.168.50.1"),
                vpnActive = false,
                vpnLockdown = false,
            )
        }

        val http = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                val id = request.url.substringAfter("/edge/tunnels/").substringBefore("/")
                val body = if (request.url.endsWith("/accept")) {
                    """{"ok":true,"tunnelId":"$id","attachToken":"tok-$id","wsPath":"/edge/tunnel/ws","expiresAt":0,"idleTimeoutSec":180}"""
                } else {
                    """{"ok":true,"tunnelId":"$id","state":"closed"}"""
                }
                return body.toByteArray() to HTTPResponse(200)
            }

            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T =
                read(HTTPResponse(200), emptyFlow())
        }

        val api = AgentSwitchAPI(
            endpoints = object : EndpointProviding {
                override suspend fun endpoint(): APIEndpoint = APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)
                override suspend fun reportFailure(endpoint: APIEndpoint) {}
            },
            transport = http,
            token = "dev-tok",
        )
        val macA = ServerProfile(
            name = "Mac A",
            port = 4713,
            fingerprint = "aa".repeat(32),
            lan = listOf("192.168.50.2"),
            tailnet = emptyList(),
            bonjour = "",
            deviceId = "dev-a",
            pairedAt = 0L,
        )
        val macB = ServerProfile(
            name = "Mac B",
            port = 4713,
            fingerprint = "bb".repeat(32),
            lan = listOf("192.168.50.3"),
            tailnet = emptyList(),
            bonjour = "",
            deviceId = "dev-b",
            pairedAt = 0L,
        )

        try {
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { settings[it] },
                writeSetting = { k, v -> if (v == null) settings.remove(k) else settings[k] = v },
                bootMonoMs = { mono.get() },
                tunnelWsConnector = fakeConnector,
                networkProviderOverride = { binding },
            )
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))

            // 1) Request arrives -> pending approval shown (default OFF, never auto-approved)
            controller.tunnelManager.onTunnelOpenRequested(
                api = api,
                nodeFingerprint = macA.fingerprint,
                pairingEpoch = "pe-a",
                request = EdgeTunnelOpenRequest(
                    tunnelId = "tun-app-1",
                    pairingEpoch = "pe-a",
                    networkEpoch = "net:wifi:app-1",
                    requesterName = "Mac A",
                    requesterLabel = "Terminal #1",
                    ttlSec = 300,
                    idleTimeoutSec = 180,
                ),
            )
            assertEquals("tun-app-1", controller.tunnelSnapshot.pendingApproval?.tunnelId)
            assertEquals("192.168.50.0/24", controller.tunnelSnapshot.pendingApproval?.allowedSubnet)

            // Allow -> attaches WS -> ACTIVE banner appears
            assertTrue(controller.approveTunnel("tun-app-1"))
            repeat(50) {
                if (lastWs != null) return@repeat
                delay(20L)
            }
            assertNotNull(lastWs)
            lastListener!!.onOpen(lastWs!!)
            assertEquals(EdgeTunnelState.ACTIVE, controller.tunnelSnapshot.primaryActive?.state)

            // Stop -> closes immediately, never auto-reopens
            controller.stopTunnel("tun-app-1")
            assertTrue(wsClosed.get())
            assertNull(controller.tunnelSnapshot.primaryActive)

            // 2) Background (`inFront = false`) tears down active tunnel synchronously
            lastWs = null
            controller.tunnelManager.onTunnelOpenRequested(
                api = api,
                nodeFingerprint = macA.fingerprint,
                pairingEpoch = "pe-a",
                request = EdgeTunnelOpenRequest("tun-app-2", "pe-a", "net:wifi:app-1", "Mac A", "T2", 300, 180),
            )
            assertTrue(controller.approveTunnel("tun-app-2"))
            repeat(50) {
                if (lastWs != null) return@repeat
                delay(20L)
            }
            lastListener.onOpen(lastWs!!)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false)
            assertTrue(wsClosed.get())
            assertNull(controller.tunnelSnapshot.primaryActive)

            // 3) Wake expiry ahead of timers clears expired pending approval
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.tunnelManager.onTunnelOpenRequested(
                api = api,
                nodeFingerprint = macA.fingerprint,
                pairingEpoch = "pe-a",
                request = EdgeTunnelOpenRequest("tun-app-3", "pe-a", "net:wifi:app-1", "Mac A", "T3", 300, 180),
            )
            assertNotNull(controller.tunnelSnapshot.pendingApproval)
            mono.addAndGet(31_000L)
            controller.onWake()
            assertNull(controller.tunnelSnapshot.pendingApproval)

            // 4) Switching Mac or forgetting Mac tears down active tunnels immediately
            lastWs = null
            controller.tunnelManager.onTunnelOpenRequested(
                api = api,
                nodeFingerprint = macA.fingerprint,
                pairingEpoch = "pe-a",
                request = EdgeTunnelOpenRequest("tun-app-4", "pe-a", "net:wifi:app-1", "Mac A", "T4", 300, 180),
            )
            assertTrue(controller.approveTunnel("tun-app-4"))
            repeat(50) {
                if (lastWs != null) return@repeat
                delay(20L)
            }
            lastListener.onOpen(lastWs!!)
            controller.syncRuntime(api = api, profile = macB, connected = true, inFront = true, locked = false)
            assertTrue(wsClosed.get())
            assertNull(controller.tunnelSnapshot.primaryActive)
            assertFalse(controller.tunnelManager.hasWatchdogRunning)
        } finally {
            scope.cancel()
        }
    }
}
