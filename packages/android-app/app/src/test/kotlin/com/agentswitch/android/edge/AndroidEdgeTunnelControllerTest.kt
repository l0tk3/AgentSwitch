package com.agentswitch.android.edge

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.EndpointProviding
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeTunnelEgressMode
import com.agentswitch.kit.edge.EdgeTunnelOpenRequest
import com.agentswitch.kit.edge.EdgeTunnelState
import com.agentswitch.kit.edge.EdgeTunnelUiItem
import com.agentswitch.kit.edge.EdgeTunnelWebSocket
import com.agentswitch.kit.edge.EdgeTunnelWebSocketConnector
import com.agentswitch.kit.edge.EdgeTunnelWebSocketListener
import com.agentswitch.kit.edge.EdgeWifiInfo
import com.agentswitch.kit.pairing.ServerProfile
import java.net.InetAddress
import java.net.Socket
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
import kotlinx.serialization.json.jsonPrimitive

class AndroidEdgeTunnelControllerTest {

    @Test
    fun controllerWiresForegroundApprovalStopBackgroundLockSwitchForgetAndWakeExpiry() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val settings = HashMap<String, String>()
        val mono = AtomicLong(10_000L)
        val wsClosedById = java.util.concurrent.ConcurrentHashMap<String, AtomicBoolean>()
        val listenersById = java.util.concurrent.ConcurrentHashMap<String, EdgeTunnelWebSocketListener>()
        val socketsById = java.util.concurrent.ConcurrentHashMap<String, EdgeTunnelWebSocket>()
        val localPerm = java.util.concurrent.atomic.AtomicReference("granted")

        val fakeConnector = EdgeTunnelWebSocketConnector { _, _, headers, _, listener ->
            val id = headers["X-Edge-Tunnel-Id"].orEmpty()
            val closedFlag = AtomicBoolean(false)
            wsClosedById[id] = closedFlag
            val ws = object : EdgeTunnelWebSocket {
                override fun sendBinary(bytes: ByteArray): Boolean = !closedFlag.get()
                override fun close(code: Int, reason: String): Boolean {
                    closedFlag.set(true)
                    return true
                }
                override fun cancel() {
                    closedFlag.set(true)
                }
            }
            listenersById[id] = listener
            socketsById[id] = ws
            ws
        }

        val binding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:wifi:app-1"
            override val socketFactory: SocketFactory = SocketFactory.getDefault()
            override val wifiSocketFactory: SocketFactory = SocketFactory.getDefault()
            override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
            override fun isLost(): Boolean = false
            override fun localNetworkPermission(): String = localPerm.get()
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

            val exp = System.currentTimeMillis() + 300_000L

            suspend fun openAndActivate(id: String, label: String) {
                controller.tunnelManager.onTunnelOpenRequested(
                    api = api,
                    nodeFingerprint = macA.fingerprint,
                    pairingEpoch = "pe-a",
                    request = EdgeTunnelOpenRequest(
                        tunnelId = id,
                        pairingEpoch = "pe-a",
                        networkEpoch = "net:wifi:app-1",
                        requesterName = "Mac A",
                        requesterLabel = label,
                        ttlSec = 300,
                        idleTimeoutSec = 180,
                        expiresAt = exp,
                    ),
                )
                assertTrue(controller.approveTunnel(id))
                repeat(50) {
                    if (socketsById[id] != null) return@repeat
                    delay(20L)
                }
                assertNotNull(socketsById[id])
                listenersById[id]!!.onOpen(socketsById[id]!!)
            }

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
                    expiresAt = exp,
                ),
            )
            assertEquals("tun-app-1", controller.tunnelSnapshot.pendingApproval?.tunnelId)
            assertEquals("192.168.50.0/24", controller.tunnelSnapshot.pendingApproval?.allowedSubnet)

            // Allow -> attaches WS -> ACTIVE banner appears
            assertTrue(controller.approveTunnel("tun-app-1"))
            repeat(50) {
                if (socketsById["tun-app-1"] != null) return@repeat
                delay(20L)
            }
            listenersById["tun-app-1"]!!.onOpen(socketsById["tun-app-1"]!!)
            assertEquals(EdgeTunnelState.ACTIVE, controller.tunnelSnapshot.primaryActive?.state)

            // Stop -> closes immediately, never auto-reopens
            controller.stopTunnel("tun-app-1")
            assertTrue(wsClosedById["tun-app-1"]!!.get())
            assertNull(controller.tunnelSnapshot.primaryActive)

            // 2) Two concurrent active tunnels (#7942 ②): both visible in activeTunnels; stopping #1 leaves #2 visible; stopAllTunnels closes both!
            openAndActivate("tun-multi-1", "Term #1")
            openAndActivate("tun-multi-2", "Term #2")
            assertEquals(listOf("tun-multi-1", "tun-multi-2"), controller.tunnelSnapshot.activeTunnels.map { it.tunnelId })
            controller.stopTunnel("tun-multi-1")
            assertTrue(wsClosedById["tun-multi-1"]!!.get())
            assertFalse(wsClosedById["tun-multi-2"]!!.get())
            assertEquals(listOf("tun-multi-2"), controller.tunnelSnapshot.activeTunnels.map { it.tunnelId })
            openAndActivate("tun-multi-3", "Term #3")
            assertEquals(2, controller.tunnelSnapshot.activeTunnels.size)
            controller.stopAllTunnels()
            assertTrue(wsClosedById["tun-multi-2"]!!.get())
            assertTrue(wsClosedById["tun-multi-3"]!!.get())
            assertTrue(controller.tunnelSnapshot.activeTunnels.isEmpty())

            // 3) Local network permission denied on SAME Wi-Fi immediately revokes active tunnel (#7938 ②)
            openAndActivate("tun-perm", "Term Perm")
            assertEquals(1, controller.tunnelSnapshot.activeTunnels.size)
            localPerm.set("denied")
            controller.onLocalNetworkPermissionResult(granted = false, permanentlyDenied = true)
            assertTrue(wsClosedById["tun-perm"]!!.get())
            assertTrue(controller.tunnelSnapshot.activeTunnels.isEmpty())
            localPerm.set("granted")

            // 4) Background (`inFront = false`) tears down active tunnel synchronously
            openAndActivate("tun-app-2", "T2")
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false)
            assertTrue(wsClosedById["tun-app-2"]!!.get())
            assertNull(controller.tunnelSnapshot.primaryActive)

            // 5) Wake expiry ahead of timers clears expired pending approval
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.tunnelManager.onTunnelOpenRequested(
                api = api,
                nodeFingerprint = macA.fingerprint,
                pairingEpoch = "pe-a",
                request = EdgeTunnelOpenRequest("tun-app-3", "pe-a", "net:wifi:app-1", "Mac A", "T3", 300, 180, exp),
            )
            assertNotNull(controller.tunnelSnapshot.pendingApproval)
            mono.addAndGet(31_000L)
            controller.onWake()
            assertNull(controller.tunnelSnapshot.pendingApproval)

            // 6) Switching Mac tears down active tunnels immediately
            openAndActivate("tun-app-4", "T4")
            controller.syncRuntime(api = api, profile = macB, connected = true, inFront = true, locked = false)
            assertTrue(wsClosedById["tun-app-4"]!!.get())
            assertNull(controller.tunnelSnapshot.primaryActive)
            assertFalse(controller.tunnelManager.hasWatchdogRunning)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun keepAliveConsentFollowerHoldNoTerminalPollingNotificationStopAndServiceFailure() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val settings = HashMap<String, String>()
        val mono = AtomicLong(10_000L)
        val notifAllowed = AtomicBoolean(false)
        val startServiceSucceeds = AtomicBoolean(true)
        var startServiceCalls = 0
        val wsClosedById = java.util.concurrent.ConcurrentHashMap<String, AtomicBoolean>()
        val listenersById = java.util.concurrent.ConcurrentHashMap<String, EdgeTunnelWebSocketListener>()
        val socketsById = java.util.concurrent.ConcurrentHashMap<String, EdgeTunnelWebSocket>()

        val fakeConnector = EdgeTunnelWebSocketConnector { _, _, headers, _, listener ->
            val id = headers["X-Edge-Tunnel-Id"].orEmpty()
            val closedFlag = AtomicBoolean(false)
            wsClosedById[id] = closedFlag
            val ws = object : EdgeTunnelWebSocket {
                override fun sendBinary(bytes: ByteArray): Boolean = !closedFlag.get()
                override fun close(code: Int, reason: String): Boolean { closedFlag.set(true); return true }
                override fun cancel() { closedFlag.set(true) }
            }
            listenersById[id] = listener
            socketsById[id] = ws
            ws
        }

        val binding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:wifi:ka-app"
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
        val macA = ServerProfile("Mac A", 4713, "aa".repeat(32), listOf("192.168.50.2"), emptyList(), "", "dev-a", 0L)

        try {
            val follower = com.agentswitch.android.platform.Follower(
                context = null,
                settings = null,
                notifier = null,
                notifierAllowed = { notifAllowed.get() },
                startService = {
                    startServiceCalls++
                    startServiceSucceeds.get()
                },
            )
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
            controller.attachFollower(follower)
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))
            val exp = System.currentTimeMillis() + 300_000L

            // 1) When notifications are NOT allowed -> canKeepTunnelAliveInBackground == false; even passing true forces false & does NOT start FollowService!
            assertFalse(controller.canKeepTunnelAliveInBackground)
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-no-notif", "pe-a", "net:wifi:ka-app", "Mac A", "T1", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-no-notif", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-no-notif"] != null) return@repeat; delay(20L) }
            listenersById["tun-no-notif"]!!.onOpen(socketsById["tun-no-notif"]!!)
            assertFalse(controller.tunnelSnapshot.primaryActive!!.keepAliveInBackground)
            assertNull(follower.edgeTunnel.value)
            assertEquals(0, startServiceCalls)
            controller.stopTunnel("tun-no-notif")

            // 2) Grant notifications -> opting in holds Follower without polling terminals (`shown == null`), survives background, and notification Stop clears all!
            // Also verify synthetic canary privacy (Rev 2 §0.3, §1.4 #6): CANARY_TOKEN / CANARY_MAC_NAME / CANARY_SUBNET NEVER appear in EdgeTunnelNotice or lock-screen copy!
            val canaryMac = "CANARY_MAC_NAME_ALICE"
            val canarySubnet = "192.168.50.0/24"
            val canaryToken = "tok-tun-ka-ok"
            notifAllowed.set(true)
            assertTrue(controller.canKeepTunnelAliveInBackground)
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-ka-ok", "pe-a", "net:wifi:ka-app", canaryMac, "T2", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-ka-ok", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-ka-ok"] != null) return@repeat; delay(20L) }
            // While still OPENING (0 truly ACTIVE tunnels), lock-screen notification MUST NOT claim "LAN 跳板活跃" (#8035)!
            assertEquals(EdgeTunnelState.OPENING, controller.tunnelSnapshot.primaryActive?.state)
            assertNull(follower.edgeTunnel.value, "OPENING tunnel must not post active keep-alive notification")
            assertEquals(0, startServiceCalls, "FollowService must start once tunnel becomes ACTIVE in foreground")

            listenersById["tun-ka-ok"]!!.onOpen(socketsById["tun-ka-ok"]!!)
            assertEquals(1, startServiceCalls)
            val notice1 = follower.edgeTunnel.value
            assertNotNull(notice1)
            assertEquals(1, notice1.activeCount)
            assertEquals(1, notice1.stopCount)
            val copy1 = com.agentswitch.android.platform.Follower.tunnelNotificationCopy(notice1)
            assertEquals("跳板隧道活跃", copy1.title)
            assertEquals("停止", copy1.actionLabel)
            val serialized1 = "${notice1}|${copy1.title}|${copy1.text}|${copy1.actionLabel}"
            assertFalse(serialized1.contains(canaryMac), "lock-screen notification must NEVER contain requesterName")
            assertFalse(serialized1.contains(canarySubnet), "lock-screen notification must NEVER contain allowedSubnet")
            assertFalse(serialized1.contains(canaryToken), "lock-screen notification must NEVER contain attachToken")
            assertFalse(serialized1.contains("终端"), "lock-screen notification must NEVER mention unrelated terminal activity (#8024 ③)")
            assertTrue(follower.shouldKeepServiceRunning)
            assertFalse(follower.shouldPollTerminals, "must NOT poll terminals when shown == null")

            // Open a 2nd FOREGROUND-ONLY tunnel alongside the 1st keep-alive tunnel (#8023 K3 ② / #8024 ① / #8035):
            // 1) While 2nd is still OPENING: truly active = 1 ("跳板隧道活跃"), stop scope = 2 ("全部停止")!
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-fg-mixed", "pe-a", "net:wifi:ka-app", canaryMac, "T2b", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-fg-mixed", keepAliveInBackground = false))
            repeat(50) { if (socketsById["tun-fg-mixed"] != null) return@repeat; delay(20L) }
            val noticeActiveAndOpening = follower.edgeTunnel.value!!
            assertEquals(1, noticeActiveAndOpening.activeCount, "1 ACTIVE + 1 OPENING must report activeCount=1 (#8035)")
            assertEquals(2, noticeActiveAndOpening.stopCount, "1 ACTIVE + 1 OPENING must report stopCount=2")
            val copyActiveAndOpening = com.agentswitch.android.platform.Follower.tunnelNotificationCopy(noticeActiveAndOpening)
            assertEquals("跳板隧道活跃", copyActiveAndOpening.title)
            assertEquals("全部停止", copyActiveAndOpening.actionLabel)

            // 2) Once 2nd becomes ACTIVE: truly active = 2 ("跳板隧道活跃 (2)"), stop scope = 2 ("全部停止")!
            listenersById["tun-fg-mixed"]!!.onOpen(socketsById["tun-fg-mixed"]!!)
            val notice2 = follower.edgeTunnel.value!!
            assertEquals(2, notice2.activeCount, "mixed 1 keep-alive + 1 fg-only ACTIVE must report activeCount=2")
            assertEquals(2, notice2.stopCount)
            val copy2 = com.agentswitch.android.platform.Follower.tunnelNotificationCopy(notice2)
            assertEquals("跳板隧道活跃 (2)", copy2.title)
            assertEquals("全部停止", copy2.actionLabel)
            val serialized2 = "${notice2}|${copy2.title}|${copy2.text}|${copy2.actionLabel}"
            assertFalse(serialized2.contains(canaryMac))
            assertFalse(serialized2.contains(canarySubnet))
            assertFalse(serialized2.contains(canaryToken))
            assertFalse(serialized2.contains("终端"))

            // Simulate FollowService.startForeground() succeeding + coexistence with terminal following (`shown != null`)
            val svcTok1 = follower.onServiceForegroundStarted()
            follower.shown.value = com.agentswitch.android.platform.Follower.Shown(state = null, mac = canaryMac)
            // Backgrounding revokes foreground-only sibling immediately -> notification automatically narrows to activeCount=1 ("停止") while opted-in survives!
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false, pairedPorts = setOf(4713))
            assertTrue(wsClosedById["tun-fg-mixed"]!!.get())
            assertFalse(wsClosedById["tun-ka-ok"]!!.get(), "opted-in tunnel must stay alive in background while service is active")
            assertEquals(1, follower.edgeTunnel.value?.activeCount)
            assertEquals(1, follower.edgeTunnel.value?.stopCount)
            assertEquals("停止", com.agentswitch.android.platform.Follower.tunnelNotificationCopy(follower.edgeTunnel.value!!).actionLabel)

            // Simulate tapping "停止" on persistent notification -> stops tunnel, leaves terminal following (`shown != null`) intact!
            follower.handleStopEdgeTunnelsAction()
            // Repeated Stop is idempotent
            follower.handleStopEdgeTunnelsAction()
            assertTrue(wsClosedById["tun-ka-ok"]!!.get())
            assertTrue(controller.tunnelSnapshot.activeTunnels.isEmpty())
            assertNull(follower.edgeTunnel.value)
            assertNotNull(follower.shown.value, "stopping Edge tunnels must NOT disturb active terminal following")
            assertTrue(follower.shouldKeepServiceRunning)
            assertTrue(follower.shouldPollTerminals)
            // Clearing `shown` triggers onServiceStopping(svcTok1) BEFORE async onDestroy(svcTok1) (#8023 K2)
            follower.shown.value = null
            follower.onServiceStopping(svcTok1)
            assertFalse(follower.shouldKeepServiceRunning)
            assertFalse(follower.foregroundActive)

            // Rapid re-approval BEFORE stale async `onDestroy(svcTok1)` runs MUST start a new service and MUST NOT be wiped by old onDestroy! (#8023 K2)
            val beforeRapidStarts = startServiceCalls
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-ka-rapid", "pe-a", "net:wifi:ka-app", "Mac A", "T-rapid", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-ka-rapid", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-ka-rapid"] != null) return@repeat; delay(20L) }
            listenersById["tun-ka-rapid"]!!.onOpen(socketsById["tun-ka-rapid"]!!)
            assertEquals(beforeRapidStarts + 1, startServiceCalls, "rapid re-approval after onServiceStopping must spawn fresh FollowService")
            val svcTok2 = follower.onServiceForegroundStarted()
            // Stale onDestroy from previous service instance arrives late -> MUST be ignored!
            follower.onServiceDestroyed(svcTok1)
            assertTrue(follower.foregroundActive, "stale onDestroy(oldToken) must not clear new service foregroundActive")
            assertNotNull(follower.edgeTunnel.value, "stale onDestroy(oldToken) must not clear new edgeTunnel")
            controller.stopTunnel("tun-ka-rapid")
            follower.onServiceStopping(svcTok2)
            follower.onServiceDestroyed(svcTok2)

            // 3) RootView ON_STOP with App Lock enabled — NO Compose recomposition & NO broadcast — MUST synchronously lock & revoke opted-in tunnel (#8023 K1, #8027)
            val appLockOn = com.agentswitch.android.platform.AppLock(
                on = true,
                save = {},
                authenticate = { _, _, _, done -> done(true) },
            )
            appLockOn.ask(null) // Simulate owner unlocked app in foreground
            assertFalse(appLockOn.locked)
            var syncedLocked = appLockOn.locked
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = syncedLocked, pairedPorts = setOf(4713))
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-ka-applock", "pe-a", "net:wifi:ka-app", "Mac A", "T3a", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-ka-applock", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-ka-applock"] != null) return@repeat; delay(20L) }
            listenersById["tun-ka-applock"]!!.onOpen(socketsById["tun-ka-applock"]!!)
            val svcTok3 = follower.onServiceForegroundStarted()
            com.agentswitch.android.handleRootOnStop(
                lock = appLockOn,
                onLockedSynced = { syncedLocked = it },
                onEdgeSync = { inFront, locked ->
                    controller.syncRuntime(api = api, profile = macA, connected = true, inFront = inFront, locked = locked, pairedPorts = setOf(4713))
                },
                demo = false,
            )
            assertTrue(appLockOn.locked, "AppLock must lock synchronously in ON_STOP")
            assertTrue(syncedLocked, "model.locked must sync synchronously without waiting for SideEffect recomposition")
            assertTrue(wsClosedById["tun-ka-applock"]!!.get(), "ON_STOP with App Lock enabled must immediately revoke opted-in tunnel")
            assertEquals("device_locked", controller.tunnelSnapshot.lastCloseReason)
            assertNull(follower.edgeTunnel.value)
            follower.onServiceStopping(svcTok3)
            follower.onServiceDestroyed(svcTok3)

            // Contrast: RootView ON_STOP with App Lock disabled keeps opted-in tunnel alive while FollowService is active!
            val appLockOff = com.agentswitch.android.platform.AppLock(on = false, save = {})
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-ka-onstop-keep", "pe-a", "net:wifi:ka-app", "Mac A", "T3b", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-ka-onstop-keep", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-ka-onstop-keep"] != null) return@repeat; delay(20L) }
            listenersById["tun-ka-onstop-keep"]!!.onOpen(socketsById["tun-ka-onstop-keep"]!!)
            val svcTok3b = follower.onServiceForegroundStarted()
            com.agentswitch.android.handleRootOnStop(
                lock = appLockOff,
                onLockedSynced = { syncedLocked = it },
                onEdgeSync = { inFront, locked ->
                    controller.syncRuntime(api = api, profile = macA, connected = true, inFront = inFront, locked = locked, pairedPorts = setOf(4713))
                },
                demo = false,
            )
            assertFalse(syncedLocked)
            assertFalse(wsClosedById["tun-ka-onstop-keep"]!!.get(), "ON_STOP without App Lock keeps opted-in tunnel alive")
            controller.stopTunnel("tun-ka-onstop-keep")
            follower.onServiceStopping(svcTok3b)
            follower.onServiceDestroyed(svcTok3b)

            // 4) FollowService.onDestroy() & notification revocation while backgrounded immediately revoke opted-in tunnel fail-closed
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-ka-kill", "pe-a", "net:wifi:ka-app", "Mac A", "T3", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-ka-kill", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-ka-kill"] != null) return@repeat; delay(20L) }
            listenersById["tun-ka-kill"]!!.onOpen(socketsById["tun-ka-kill"]!!)
            val svcTok4 = follower.onServiceForegroundStarted()
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false, pairedPorts = setOf(4713))
            assertFalse(wsClosedById["tun-ka-kill"]!!.get())
            follower.onServiceDestroyed(svcTok4)
            assertTrue(wsClosedById["tun-ka-kill"]!!.get(), "service destroy must immediately revoke background tunnel fail-closed")
            assertEquals("background_service_stopped", controller.tunnelSnapshot.lastCloseReason)
            assertNull(follower.edgeTunnel.value)

            // 5) startForegroundService throwing fails closed on background
            startServiceSucceeds.set(false)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-ka-failstart", "pe-a", "net:wifi:ka-app", "Mac A", "T4", 300, 180, exp),
            )
            assertTrue(controller.approveTunnel("tun-ka-failstart", keepAliveInBackground = true))
            repeat(50) { if (socketsById["tun-ka-failstart"] != null) return@repeat; delay(20L) }
            listenersById["tun-ka-failstart"]!!.onOpen(socketsById["tun-ka-failstart"]!!)
            assertNull(follower.edgeTunnel.value)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false, pairedPorts = setOf(4713))
            assertTrue(wsClosedById["tun-ka-failstart"]!!.get())
            assertTrue(controller.tunnelSnapshot.activeTunnels.isEmpty())
            assertFalse(controller.tunnelManager.hasWatchdogRunning)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun publicEgressSettingsPersistenceKeepAlivePrivacyAndApprovalCopy(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val settings = HashMap<String, String>()
        val mono = AtomicLong(10_000L)
        val wsClosedById = java.util.concurrent.ConcurrentHashMap<String, AtomicBoolean>()
        val listenersById = java.util.concurrent.ConcurrentHashMap<String, EdgeTunnelWebSocketListener>()
        val socketsById = java.util.concurrent.ConcurrentHashMap<String, EdgeTunnelWebSocket>()

        val fakeConnector = EdgeTunnelWebSocketConnector { _, _, headers, _, listener ->
            val id = headers["X-Edge-Tunnel-Id"].orEmpty()
            val closedFlag = AtomicBoolean(false)
            wsClosedById[id] = closedFlag
            val ws = object : EdgeTunnelWebSocket {
                override fun sendBinary(bytes: ByteArray): Boolean = !closedFlag.get()
                override fun close(code: Int, reason: String): Boolean { closedFlag.set(true); return true }
                override fun cancel() { closedFlag.set(true) }
            }
            listenersById[id] = listener
            socketsById[id] = ws
            ws
        }

        val cellularBinding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:cellular:app-cell"
            override val socketFactory: SocketFactory = SocketFactory.getDefault()
            override val wifiSocketFactory: SocketFactory? = null
            override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
            override fun isLost(): Boolean = false
            override fun isWifiLost(): Boolean = true
            override fun networkTransport(): String = "cellular"
            override fun localNetworkPermission(): String = "denied"
            override fun observeNetPath(): JsonObject = buildJsonObject {}
            override fun wifiInfo(): EdgeWifiInfo? = null
        }

        val http = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                val id = request.url.substringAfter("/edge/tunnels/").substringBefore("/")
                val body = if (request.url.endsWith("/accept")) {
                    val reqStr = request.body?.let { String(it) }.orEmpty()
                    val mode = when {
                        "\"public_only\"" in reqStr -> "public_only"
                        "\"lan_and_public\"" in reqStr -> "lan_and_public"
                        else -> "lan_only"
                    }
                    """{"ok":true,"tunnelId":"$id","attachToken":"tok-$id","wsPath":"/edge/tunnel/ws","expiresAt":0,"idleTimeoutSec":180,"egressMode":"$mode"}"""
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
        val macA = ServerProfile("Mac A", 4713, "aa".repeat(32), listOf("192.168.50.2"), emptyList(), "", "dev-a", 0L)

        try {
            val follower = com.agentswitch.android.platform.Follower(
                context = null,
                settings = null,
                notifier = null,
                notifierAllowed = { true },
                startService = { true },
            )
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { settings[it] },
                writeSetting = { k, v -> if (v == null) settings.remove(k) else settings[k] = v },
                bootMonoMs = { mono.get() },
                tunnelWsConnector = fakeConnector,
                networkProviderOverride = { cellularBinding },
            )
            controller.attachFollower(follower)
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false, pairedPorts = setOf(4713))

            // 1) Default OFF persisted setting
            assertFalse(controller.allowPublicTunnelEgress)
            controller.updateAllowPublicTunnelEgress(true)
            assertTrue(controller.allowPublicTunnelEgress)
            assertEquals("true", settings[AndroidEdgeController.KEY_ALLOW_PUBLIC_TUNNEL_EGRESS])

            // New controller restores persisted master switch
            val restored = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { settings[it] },
                writeSetting = { k, v -> if (v == null) settings.remove(k) else settings[k] = v },
                bootMonoMs = { mono.get() },
                tunnelWsConnector = fakeConnector,
                networkProviderOverride = { cellularBinding },
            )
            assertTrue(restored.allowPublicTunnelEgress)

            // 2) Cellular PUBLIC_ONLY works with FollowService keep-alive & preserves lock-screen privacy minimization!
            val exp = System.currentTimeMillis() + 300_000L
            val canaryMac = "CANARY_CELL_MAC_BOB"
            controller.tunnelManager.onTunnelOpenRequested(
                api, macA.fingerprint, "pe-a",
                EdgeTunnelOpenRequest("tun-cell-ka", "pe-a", "net:cellular:app-cell", canaryMac, "T-cell", 300, 180, exp),
            )
            val pending = controller.tunnelSnapshot.pendingApproval!!
            assertEquals(EdgeTunnelEgressMode.PUBLIC_ONLY, pending.egressMode)
            assertNull(pending.allowedSubnet)
            assertTrue(controller.approveTunnel("tun-cell-ka", keepAliveInBackground = true, expectedPublicEgressEpoch = pending.publicEgressEpoch))
            repeat(50) { if (socketsById["tun-cell-ka"] != null) return@repeat; delay(20L) }
            listenersById["tun-cell-ka"]!!.onOpen(socketsById["tun-cell-ka"]!!)
            val svcTok = follower.onServiceForegroundStarted()

            // Local network permission denial does NOT kill pure cellular PUBLIC_ONLY!
            controller.onLocalNetworkPermissionResult(granted = false, permanentlyDenied = true)
            assertFalse(wsClosedById["tun-cell-ka"]!!.get())

            // Backgrounding keeps opted-in cellular PUBLIC_ONLY alive with privacy-minimized lock-screen notification
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false, pairedPorts = setOf(4713))
            assertFalse(wsClosedById["tun-cell-ka"]!!.get())
            val notice = follower.edgeTunnel.value!!
            val copy = com.agentswitch.android.platform.Follower.tunnelNotificationCopy(notice)
            assertEquals("跳板隧道活跃", copy.title)
            assertEquals("停止", copy.actionLabel)
            val serialized = "${notice}|${copy.title}|${copy.text}|${copy.actionLabel}"
            assertFalse(serialized.contains(canaryMac))
            assertFalse(serialized.contains("公网"))
            assertFalse(serialized.contains("蜂窝"))
            assertFalse(serialized.contains("终端"))

            // Turning Settings master switch OFF immediately revokes cellular PUBLIC_ONLY!
            controller.updateAllowPublicTunnelEgress(false)
            assertTrue(wsClosedById["tun-cell-ka"]!!.get())
            assertTrue(controller.tunnelSnapshot.activeTunnels.isEmpty())
            assertEquals("egress_disabled", controller.tunnelSnapshot.lastCloseReason)
            assertNull(follower.edgeTunnel.value)
            follower.onServiceStopping(svcTok)
            follower.onServiceDestroyed(svcTok)

            // 3) Honest approval copy & scope formatting (#8081 ②, ③):
            val longRequester = "VeryLongCustomMacStudioName_" + "X".repeat(80)
            val cellularUi = EdgeTunnelUiItem(
                tunnelId = "t-copy-cell",
                state = EdgeTunnelState.PENDING_APPROVAL,
                requesterName = longRequester,
                requesterLabel = "Term",
                allowedSubnet = null,
                egressMode = EdgeTunnelEgressMode.PUBLIC_ONLY,
                canOptIntoPublicEgress = false,
                publicEgressEpoch = 1L,
                networkTransport = "cellular",
                networkEpoch = "net:cellular:1",
                ttlSec = 300,
                idleTimeoutSec = 180,
                dnsServer = null,
                activeStreams = 0,
                bytesIn = 0L,
                bytesOut = 0L,
                approvalRemainingMs = 25_000L,
                expiresAt = exp,
            )
            val cellCopy = tunnelApprovalCopy(cellularUi, allowPublicChecked = false)
            assertTrue(cellCopy.includesPublic)
            assertTrue(cellCopy.badge.contains("蜂窝网络"))
            assertTrue(cellCopy.costNotice!!.contains("移动流量费用"))
            assertTrue(cellCopy.pinnedSummary.contains("仅公网出口") && cellCopy.pinnedSummary.contains("停止"))
            assertTrue(cellCopy.headline.length < longRequester.length + 60, "long requester name must be bounded so scope/cost stays readable")
            assertEquals("仅公网出口", formatTunnelScope(cellularUi))

            // Unconfirmed non-Wi-Fi transport MUST NOT falsely claim confirmed cellular (#8081 ②)!
            val unknownUi = cellularUi.copy(networkTransport = "unknown")
            val unknownCopy = tunnelApprovalCopy(unknownUi, allowPublicChecked = false)
            assertTrue(unknownCopy.includesPublic)
            assertTrue(unknownCopy.badge.contains("非 Wi-Fi"))
            assertFalse(unknownCopy.badge.contains("蜂窝网络"), "unconfirmed transport must not be labeled as confirmed cellular")
            assertTrue(unknownCopy.costNotice!!.contains("未确认"))

            // Wi-Fi unchecked (LAN_ONLY) vs checked (LAN_AND_PUBLIC)
            val wifiUi = cellularUi.copy(
                allowedSubnet = "192.168.50.0/24",
                egressMode = EdgeTunnelEgressMode.LAN_ONLY,
                canOptIntoPublicEgress = true,
                networkTransport = "wifi",
            )
            val lanOnlyCopy = tunnelApprovalCopy(wifiUi, allowPublicChecked = false)
            assertFalse(lanOnlyCopy.includesPublic)
            assertNull(lanOnlyCopy.costNotice)
            assertTrue(lanOnlyCopy.scopeDetail.contains("不含公网"))
            assertEquals("192.168.50.0/24", formatTunnelScope(wifiUi))

            val lanAndPubCopy = tunnelApprovalCopy(wifiUi, allowPublicChecked = true)
            assertTrue(lanAndPubCopy.includesPublic)
            assertNotNull(lanAndPubCopy.costNotice)
            assertTrue(lanAndPubCopy.scopeDetail.contains("192.168.50.0/24") && lanAndPubCopy.scopeDetail.contains("公网"))
            assertEquals("192.168.50.0/24 + 公网", formatTunnelScope(wifiUi.copy(egressMode = EdgeTunnelEgressMode.LAN_AND_PUBLIC)))

            // 4) Emoji surrogate-pair safety (#8093): 32 and 40 consecutive 🎆 never split surrogates or corrupt UTF-8 round-trip!
            for (count in listOf(32, 40)) {
                val emojiName = "🎆".repeat(count)
                val copyEmoji = tunnelApprovalCopy(cellularUi.copy(requesterName = emojiName), allowPublicChecked = false)
                val roundTripped = String(copyEmoji.headline.toByteArray(Charsets.UTF_8), Charsets.UTF_8)
                assertEquals(copyEmoji.headline, roundTripped, "UTF-8 round-trip must be lossless for $count emoji")
                assertFalse('\uFFFD' in roundTripped, "must not produce replacement character for $count emoji")
            }

            // 5) Rejection notices (#8084, #8093): clear unauthorized notice for 400 public rejection & missing field, without blaming all failures on version!
            val pubRej = tunnelCloseNotice("public_egress_rejected")!!
            assertTrue(pubRej.contains("未获授权") && pubRej.contains("版本") && pubRej.contains("可能"))
            val unsup = tunnelCloseNotice("egress_unsupported")!!
            assertTrue(unsup.contains("未获授权") && unsup.contains("版本"))
            val genericFail = tunnelCloseNotice("accept_failed")!!
            assertTrue(genericFail.contains("未获授权"))
            assertFalse(genericFail.contains("版本"), "generic accept_failed must not assert Mac version is old")
            assertNull(tunnelCloseNotice("user_stopped"))
            assertNull(tunnelCloseNotice(null))
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun activityPillCopyDesensitizationAndLifecycleResetOnLockBackgroundSwitchAndDisable(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val settings = HashMap<String, String>()
        val binding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:wifi:pill"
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
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> = when {
                request.url.endsWith("/edge/providers/register") ->
                    """{"provider":{"providerId":"device:dev-a","pairingEpoch":"pe-1","manifestHash":"mh-1"}}""".toByteArray() to HTTPResponse(200)
                request.url.endsWith("/edge/jobs/pending") ->
                    """{"snapshot":true,"cursor":1,"pairingEpoch":"pe-1","jobs":[]}""".toByteArray() to HTTPResponse(200)
                else -> """{"ok":true}""".toByteArray() to HTTPResponse(200)
            }
            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T {
                kotlinx.coroutines.awaitCancellation()
            }
        }
        val api = AgentSwitchAPI(
            endpoints = object : EndpointProviding {
                override suspend fun endpoint(): APIEndpoint = APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)
                override suspend fun reportFailure(endpoint: APIEndpoint) {}
            },
            transport = http,
            token = "dev-tok",
        )
        val macA = ServerProfile("Mac mini", 4713, "aa".repeat(32), listOf("192.168.50.2"), emptyList(), "", "dev-a", 0L)
        val macB = ServerProfile("Mac Studio", 4713, "bb".repeat(32), listOf("192.168.50.3"), emptyList(), "", "dev-b", 0L)

        try {
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { settings[it] },
                writeSetting = { k, v -> if (v == null) settings.remove(k) else settings[k] = v },
                networkProviderOverride = { binding },
            )
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            assertEquals("pe-1", controller.snapshot.pairingEpoch)

            // 1) Running pill + coalesced badge copy (unified ×n across Classic & Pixel, #8372)
            controller.activityPillController.onStarted("j1", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_TCP_BATCH, "Mac mini", atMs = 1_000L)
            controller.activityPillController.onStarted("j2", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_TCP_BATCH, "Mac mini", atMs = 1_100L)
            val state = assertNotNull(controller.activityPill)
            val copyEarly = edgeActivityPillCopy(state, nowMs = 1_600L)
            assertEquals("Mac mini", copyEarly.lead)
            assertEquals("tcp_batch", copyEarly.capability)
            assertEquals("×2", copyEarly.badge)
            assertEquals("600ms", copyEarly.trailing)
            val copyLater = edgeActivityPillCopy(state, nowMs = 2_200L)
            assertEquals("×2", copyLater.badge)
            assertEquals("1.2s", copyLater.trailing)

            // 1b) Dirty capability ID (query params/markers) NEVER leaks into state or UI/TalkBack copy (#8364 ②, #8366)
            controller.activityPillController.reset()
            controller.activityPillController.onStarted("dirty1", "mobile.net.path?key=MARK8360", "Mac mini", atMs = 2_500L)
            val dirtyState = assertNotNull(controller.activityPill)
            assertEquals("edge", dirtyState.capabilityShort)
            val dirtyCopy = edgeActivityPillCopy(dirtyState, nowMs = 2_600L)
            assertEquals("edge", dirtyCopy.capability)
            assertTrue("MARK8360" !in "${dirtyCopy.lead} ${dirtyCopy.capability} ${dirtyCopy.badge} ${dirtyCopy.trailing}")

            // 1c) Concurrent HTTP blocked + DNS succeeded attributes UI/TalkBack copy strictly to net.http (#8364 ①, #8366)
            controller.activityPillController.reset()
            controller.activityPillController.onStarted("c-http", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 2_700L)
            controller.activityPillController.onStarted("c-dns", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 2_720L)
            controller.activityPillController.onFinished("c-http", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, com.agentswitch.kit.edge.EdgeActivityOutcome.BLOCKED, com.agentswitch.kit.edge.EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, atMs = 2_820L)
            controller.activityPillController.onFinished("c-dns", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_DNS, com.agentswitch.kit.edge.EdgeActivityOutcome.SUCCEEDED, atMs = 4_200L)
            val blockedState = assertNotNull(controller.activityPill)
            val blockedCopy = edgeActivityPillCopy(blockedState, nowMs = 4_200L)
            assertEquals("已拦截", blockedCopy.lead)
            assertEquals("net.http", blockedCopy.capability)
            assertEquals("×2", blockedCopy.badge)
            assertEquals("SSRF", blockedCopy.trailing)

            // 1d) FAILED outcome renders as "调用失败" with duration instead of "已拦截 · 失败" in both Classic & Pixel (#8372, #8374 ③)
            controller.activityPillController.reset()
            controller.activityPillController.onStarted("f-http", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 4_500L)
            controller.activityPillController.onFinished("f-http", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, com.agentswitch.kit.edge.EdgeActivityOutcome.FAILED, com.agentswitch.kit.edge.EdgeErrorCode.EDGE_INTERNAL_ERROR.wire, atMs = 5_800L)
            val failedState = assertNotNull(controller.activityPill)
            assertTrue(failedState.isFailure)
            val failedClassic = edgeActivityPillCopy(failedState, nowMs = 5_800L, classic = true)
            val failedPixel = edgeActivityPillCopy(failedState, nowMs = 5_800L, classic = false)
            assertEquals("调用失败", failedClassic.lead)
            assertEquals("调用失败", failedPixel.lead)
            assertEquals("net.http", failedClassic.capability)
            assertEquals("1.3s", failedClassic.trailing)

            // 2) Locking app clears pill immediately
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = true)
            assertNull(controller.activityPill)

            // 3) Backgrounding clears pill immediately
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.activityPillController.onStarted("j3", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 3_000L)
            assertNotNull(controller.activityPill)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false)
            assertNull(controller.activityPill)

            // 4) Switching Mac clears pill immediately
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.activityPillController.onStarted("j4", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_PATH, "Mac mini", atMs = 4_000L)
            assertNotNull(controller.activityPill)
            controller.syncRuntime(api = api, profile = macB, connected = true, inFront = true, locked = false)
            assertNull(controller.activityPill)

            // 5) Disabling Edge node clears pill immediately & pill state is strictly in-memory (0 settings keys written!)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.activityPillController.onStarted("j5", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 5_000L)
            assertNotNull(controller.activityPill)
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, false)
            assertNull(controller.activityPill)
            assertTrue(settings.keys.none { "pill" in it.lowercase() || "activity" in it.lowercase() }, "activity pill must NEVER persist to settings")
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun activityLogPlanCCopyDesensitizationClearFocusAndLifecycleResets(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Unconfined)
        val settings = LinkedHashMap<String, String>()
        val binding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:wifi:log"
            override val socketFactory: SocketFactory = SocketFactory.getDefault()
            override val wifiSocketFactory: SocketFactory = SocketFactory.getDefault()
            override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
            override fun isLost(): Boolean = false
            override fun isWifiLost(): Boolean = false
            override fun localInterfaceIps(): Set<String> = setOf("192.168.50.12")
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
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> = when {
                request.url.endsWith("/edge/providers/register") ->
                    """{"provider":{"providerId":"device:dev-a","pairingEpoch":"pe-1","manifestHash":"mh-1"}}""".toByteArray() to HTTPResponse(200)
                request.url.endsWith("/edge/jobs/pending") ->
                    """{"snapshot":true,"cursor":1,"pairingEpoch":"pe-1","jobs":[]}""".toByteArray() to HTTPResponse(200)
                else -> """{"ok":true}""".toByteArray() to HTTPResponse(200)
            }
            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T {
                kotlinx.coroutines.awaitCancellation()
            }
        }
        val api = AgentSwitchAPI(
            endpoints = object : EndpointProviding {
                override suspend fun endpoint(): APIEndpoint = APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)
                override suspend fun reportFailure(endpoint: APIEndpoint) {}
            },
            transport = http,
            token = "dev-tok",
        )
        val macA = ServerProfile("Mac mini", 4713, "aa".repeat(32), listOf("192.168.50.2"), emptyList(), "", "dev-a", 0L)
        val macB = ServerProfile("Mac Studio", 4713, "bb".repeat(32), listOf("192.168.50.3"), emptyList(), "", "dev-b", 0L)

        try {
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { settings[it] },
                writeSetting = { k, v -> if (v == null) settings.remove(k) else settings[k] = v },
                networkProviderOverride = { binding },
            )
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            assertEquals("pe-1", controller.snapshot.pairingEpoch)

            // 1) Row copy formatting across all statuses + structured desensitized command summary (#8394, #8474)
            val utc = java.time.ZoneOffset.UTC
            controller.activityLogController.onStarted("l-ok", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, "Mac mini", atMs = 3_661_000L, commandSummary = "GET https://1.1.1.1/cdn-cgi/trace")
            controller.activityLogController.onFinished("l-ok", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, com.agentswitch.kit.edge.EdgeActivityOutcome.SUCCEEDED, null, "Mac mini", atMs = 3_661_014L)
            controller.activityLogController.onEvent(
                com.agentswitch.kit.edge.EdgeActivityEvent.Finished(
                    jobId = "l-pre-ssrf",
                    capabilityId = com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP,
                    outcome = com.agentswitch.kit.edge.EdgeActivityOutcome.BLOCKED,
                    errorCode = com.agentswitch.kit.edge.EdgeErrorCode.EDGE_SSRF_BLOCKED.wire,
                    atMs = 3_662_000L,
                    preProbeDeny = true,
                ),
                nodeName = "Mac mini",
            )
            controller.activityLogController.onStarted("l-dirty-fail", "mobile.net.path?key=MARK8394", "Mac mini", atMs = 3_663_000L, commandSummary = "GET https://u:p@1.1.1.1/a?key=MARK8394")
            controller.activityLogController.onFinished("l-dirty-fail", "mobile.net.path?key=MARK8394", com.agentswitch.kit.edge.EdgeActivityOutcome.FAILED, com.agentswitch.kit.edge.EdgeErrorCode.EDGE_INTERNAL_ERROR.wire, "Mac mini", atMs = 3_664_300L)
            assertEquals(3, controller.activityLog.size)

            val failCopy = edgeActivityLogRowCopy(controller.activityLog[0], utc)
            assertEquals("edge", failCopy.title)
            assertEquals("Mac mini · 01:01:04 · 调用失败", failCopy.subtitle)
            assertEquals("1.3s", failCopy.trailing)
            assertTrue("MARK8394" !in "${failCopy.title} ${failCopy.subtitle} ${failCopy.trailing}")

            val blockedCopy = edgeActivityLogRowCopy(controller.activityLog[1], utc)
            assertEquals("net.http", blockedCopy.title)
            assertEquals("Mac mini · 01:01:02 · 已拦截 · SSRF", blockedCopy.subtitle)
            assertEquals("", blockedCopy.trailing) // pre-probe deny has no fabricated duration

            val okCopy = edgeActivityLogRowCopy(controller.activityLog[2], utc)
            assertEquals("GET https://1.1.1.1/cdn-cgi/trace", okCopy.title)
            assertEquals("Mac mini · 01:01:01 · 已完成", okCopy.subtitle)
            assertEquals("14ms", okCopy.trailing)

            // 1b) In-place expanded pill card wiring: expand, item copy, lock/background/switch/disable resets (#8474, #8477 ③)
            controller.activityPillController.onStarted("p-exp", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_DNS, "Mac mini", atMs = 3_665_000L, commandSummary = "DNS A example.com @ 223.5.5.5")
            controller.setActivityPillExpanded(true)
            val expState = assertNotNull(controller.activityPill)
            assertTrue(expState.expanded)
            val itemCopy = edgeActivityPillItemCopy(expState.batchItems.single())
            assertEquals("DNS A example.com @ 223.5.5.5", itemCopy.command)
            assertEquals("执行中", itemCopy.trailing)
            // Backgrounding immediately clears even an expanded pill card
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false)
            assertNull(controller.activityPill)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)

            // 2) One-shot pill direct-focus handshake (`requestFocusActivityLog` / `consumeActivityLogFocusRequest`)
            assertEquals(0L, controller.activityLogFocusRequestSeq)
            assertFalse(controller.consumeActivityLogFocusRequest())
            controller.requestFocusActivityLog()
            assertEquals(1L, controller.activityLogFocusRequestSeq)
            assertTrue(controller.pendingActivityLogFocus)
            assertTrue(controller.consumeActivityLogFocusRequest())
            assertFalse(controller.pendingActivityLogFocus)
            assertFalse(controller.consumeActivityLogFocusRequest())

            // 3) User Clear empties displayed log immediately
            controller.clearActivityLog()
            assertTrue(controller.activityLog.isEmpty())

            // 4) Brief unlocked background keeps log while clearing ephemeral pill, AND lets in-flight same-node/same-epoch
            // jobs finalize in-place (CANCELED / SUCCEEDED) without allowing new Started or preProbeDeny in background (#8412)!
            val cbField = controller.coordinator.javaClass.getDeclaredField("onActivityEvent").apply { isAccessible = true }
            @Suppress("UNCHECKED_CAST")
            val emitEvent = cbField.get(controller.coordinator) as (com.agentswitch.kit.edge.EdgeActivityEvent) -> Unit
            emitEvent(com.agentswitch.kit.edge.EdgeActivityEvent.Started("l-bg-c", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_DNS, 4_000L, macA.fingerprint, "pe-1"))
            emitEvent(com.agentswitch.kit.edge.EdgeActivityEvent.Started("l-bg-ok", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_PATH, 4_010L, macA.fingerprint, "pe-1"))
            assertNotNull(controller.activityPill)
            assertEquals(2, controller.activityLog.size)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = false)
            assertNull(controller.activityPill)
            // Background finish updates tracked rows in-place; new Started / untracked preProbeDeny are rejected while backgrounded
            emitEvent(com.agentswitch.kit.edge.EdgeActivityEvent.Finished("l-bg-c", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_DNS, com.agentswitch.kit.edge.EdgeActivityOutcome.CANCELED, null, 4_045L, macA.fingerprint, "pe-1"))
            emitEvent(com.agentswitch.kit.edge.EdgeActivityEvent.Finished("l-bg-ok", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_PATH, com.agentswitch.kit.edge.EdgeActivityOutcome.SUCCEEDED, null, 4_060L, macA.fingerprint, "pe-1"))
            emitEvent(com.agentswitch.kit.edge.EdgeActivityEvent.Started("l-bg-new", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, 4_070L, macA.fingerprint, "pe-1"))
            emitEvent(com.agentswitch.kit.edge.EdgeActivityEvent.Finished("l-bg-pre", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_HTTP, com.agentswitch.kit.edge.EdgeActivityOutcome.BLOCKED, com.agentswitch.kit.edge.EdgeErrorCode.EDGE_SSRF_BLOCKED.wire, 4_080L, macA.fingerprint, "pe-1", preProbeDeny = true))
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            assertNull(controller.activityPill)
            assertEquals(2, controller.activityLog.size)
            assertEquals(com.agentswitch.kit.edge.EdgeActivityLogStatus.SUCCEEDED, controller.activityLog[0].status)
            assertEquals(50L, controller.activityLog[0].durationMs)
            assertEquals(com.agentswitch.kit.edge.EdgeActivityLogStatus.CANCELED, controller.activityLog[1].status)
            assertEquals(45L, controller.activityLog[1].durationMs)
            // App Lock immediately wipes log
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = false, locked = true)
            assertTrue(controller.activityLog.isEmpty(), "App Lock must clear in-memory activity log immediately")

            // 5) Switching Mac (even when target Mac B is ALSO enabled!) immediately clears both log & pendingActivityLogFocus (#8414)
            controller.updateNodeEnabled(macB.fingerprint, macB.deviceId, true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.activityLogController.onStarted("l-sw", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_TCP, "Mac mini", atMs = 5_000L)
            controller.requestFocusActivityLog()
            assertEquals(1, controller.activityLog.size)
            assertTrue(controller.pendingActivityLogFocus)
            controller.syncRuntime(api = api, profile = macB, connected = true, inFront = true, locked = false)
            assertTrue(controller.activityLog.isEmpty(), "Switching Mac must clear in-memory activity log immediately")
            assertFalse(controller.pendingActivityLogFocus, "Switching to enabled Mac B must also clear pendingActivityLogFocus (#8414)")
            assertFalse(controller.consumeActivityLogFocusRequest())

            // 5b) Disconnecting also clears both log & pendingActivityLogFocus (#8414)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.activityLogController.onStarted("l-disc", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_TCP, "Mac mini", atMs = 5_500L)
            controller.requestFocusActivityLog()
            controller.syncRuntime(api = api, profile = macA, connected = false, inFront = true, locked = false)
            assertTrue(controller.activityLog.isEmpty())
            assertFalse(controller.pendingActivityLogFocus)

            // 6) Disabling Edge node clears log immediately & ZERO keys ever written to settings
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            controller.activityLogController.onStarted("l-off", com.agentswitch.kit.edge.EdgeCapabilities.MOBILE_NET_UDP, "Mac mini", atMs = 6_000L)
            assertEquals(1, controller.activityLog.size)
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, false)
            assertTrue(controller.activityLog.isEmpty(), "Disabling Edge node must clear in-memory activity log immediately")
            assertTrue(settings.keys.none { "log" in it.lowercase() || "pill" in it.lowercase() || "activity" in it.lowercase() }, "activity log must NEVER persist to settings")
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun controllerPublicEgressToggleImmediatelyRevokesQueuedPublicTcpBatchAndSurvivesOffOnBounce(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val settings = HashMap<String, String>()
        val connects = java.util.concurrent.atomic.AtomicInteger(0)
        val resultState = kotlinx.coroutines.CompletableDeferred<String>()
        lateinit var controller: AndroidEdgeController

        val virtualPublicFactory = object : SocketFactory() {
            override fun createSocket(): Socket = object : Socket(java.net.Proxy.NO_PROXY) {
                private var peer: java.net.InetSocketAddress? = null
                override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                    peer = endpoint as java.net.InetSocketAddress
                    connects.incrementAndGet()
                    // Simulate user toggling OFF -> ON during the 1st public dial!
                    controller.updateAllowPublicTunnelEgress(false)
                    controller.updateAllowPublicTunnelEgress(true)
                }
                override fun getInetAddress(): InetAddress? = peer?.address
                override fun getPort(): Int = peer?.port ?: -1
                override fun isConnected(): Boolean = peer != null
                override fun setSoTimeout(timeout: Int) {}
                override fun close() {}
            }
            override fun createSocket(h: String?, p: Int): Socket = error("unused")
            override fun createSocket(h: String?, p: Int, lh: InetAddress?, lp: Int): Socket = error("unused")
            override fun createSocket(h: InetAddress?, p: Int): Socket = error("unused")
            override fun createSocket(a: InetAddress?, p: Int, la: InetAddress?, lp: Int): Socket = error("unused")
        }

        val cellularBinding = object : EdgeNetworkBinding {
            override val networkEpoch: String = "net:cellular:ctrl-rev"
            override val socketFactory: SocketFactory = virtualPublicFactory
            override val wifiSocketFactory: SocketFactory? = null
            override val hotspotSocketFactory: SocketFactory? = null
            override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
            override fun isLost(): Boolean = false
            override fun isWifiLost(): Boolean = true
            override fun isHotspotLost(): Boolean = true
            override fun networkTransport(): String = "cellular"
            override fun localInterfaceIps(): Set<String> = emptySet()
            override fun observeNetPath(): JsonObject = buildJsonObject {}
        }

        controller = AndroidEdgeController(
            context = null,
            settings = null,
            scope = scope,
            readSetting = { key -> settings[key] },
            writeSetting = { key, value -> if (value == null) settings.remove(key) else settings[key] = value },
            networkProviderOverride = { cellularBinding },
        )

        val mh = com.agentswitch.kit.edge.EdgeCanonicalJson.computeManifestHash(com.agentswitch.kit.edge.EdgeCapabilities.phase1Manifests())
        val batchParams = """{"concurrency":1,"targets":[{"ip":"1.1.1.1","port":443},{"ip":"8.8.8.8","port":443}]}"""
        val digest = com.agentswitch.kit.edge.EdgeCanonicalJson.sha256Hex(batchParams)
        val now = System.currentTimeMillis()
        val deadline = now + 60_000L
        val mac = ServerProfile("Mac Studio", 4713, "aa".repeat(32), listOf("127.0.0.1"), emptyList(), "", "dev-rev", 0L)
        val httpTransport = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                val path = request.url.substringAfter("://").substringAfter("/")
                val body = when {
                    path == "edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-rev","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                    path == "edge/jobs/pending" -> """
                        {"snapshot":true,"cursor":1,"pairingEpoch":"pe-1","jobs":[{
                          "jobId":"pub-rev-job","providerId":"device:dev-rev","pairingEpoch":"pe-1","dispatchEpoch":0,
                          "capabilityId":"mobile.net.tcp_batch","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                          "executionState":"pending_approval","createdAt":$now,"deadlineAt":$deadline,"effectiveRisk":"scoped_read",
                          "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                    """.trimIndent()
                    path == "edge/jobs/pub-rev-job/approval" -> {
                        val escaped = batchParams.replace("\"", "\\\"")
                        """{"ok":true,"jobId":"pub-rev-job","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"pub-rev-job","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":$deadline,"networkEpoch":"net:cellular:ctrl-rev","canonicalParamsJson":"$escaped"}}"""
                    }
                    path == "edge/jobs/pub-rev-job/result" -> {
                        val reqObj = request.body?.let {
                            kotlinx.serialization.json.Json.parseToJsonElement(String(it, Charsets.UTF_8)) as? JsonObject
                        }
                        val errCode = reqObj?.get("errorCode")?.jsonPrimitive?.content.orEmpty()
                        val st = reqObj?.get("state")?.jsonPrimitive?.content.orEmpty()
                        if (!resultState.isCompleted) resultState.complete("$st:$errCode")
                        """{"ok":true,"deliveryAcked":true,"jobId":"pub-rev-job","executionState":"failed"}"""
                    }
                    else -> """{"ok":true}"""
                }
                return body.toByteArray() to HTTPResponse(200)
            }
            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T {
                kotlinx.coroutines.awaitCancellation()
            }
        }
        val api = AgentSwitchAPI(
            endpoints = object : EndpointProviding {
                override suspend fun endpoint(): APIEndpoint = APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)
                override suspend fun reportFailure(endpoint: APIEndpoint) {}
            },
            transport = httpTransport,
            token = "tok",
        )

        try {
            controller.updateAllowPublicTunnelEgress(true)
            controller.updateNodeEnabled(mac.fingerprint, mac.deviceId, true)
            controller.coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            // `AndroidEdgeController` has `autoApproveNonCredentialed = true`, so `syncAndReconcile` automatically
            // approves and executes `pub-rev-job` without calling manual `approveJob()` (#8542).
            controller.coordinator.syncAndReconcile(api, mac.fingerprint, mac.deviceId, scope)
            val outcome = kotlinx.coroutines.withTimeout(5_000L) { resultState.await() }
            assertEquals("failed:edge_denied", outcome, "revoked pure-public tcp_batch must fail closed with edge_denied")
            assertEquals(1, connects.get(), "second queued public dial must NEVER run after OFF -> ON toggle")
        } finally {
            scope.cancel()
        }
    }
}
