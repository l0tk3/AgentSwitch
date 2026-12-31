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
            assertEquals("LAN 跳板活跃", copy1.title)
            assertEquals("停止", copy1.actionLabel)
            val serialized1 = "${notice1}|${copy1.title}|${copy1.text}|${copy1.actionLabel}"
            assertFalse(serialized1.contains(canaryMac), "lock-screen notification must NEVER contain requesterName")
            assertFalse(serialized1.contains(canarySubnet), "lock-screen notification must NEVER contain allowedSubnet")
            assertFalse(serialized1.contains(canaryToken), "lock-screen notification must NEVER contain attachToken")
            assertFalse(serialized1.contains("终端"), "lock-screen notification must NEVER mention unrelated terminal activity (#8024 ③)")
            assertTrue(follower.shouldKeepServiceRunning)
            assertFalse(follower.shouldPollTerminals, "must NOT poll terminals when shown == null")

            // Open a 2nd FOREGROUND-ONLY tunnel alongside the 1st keep-alive tunnel (#8023 K3 ② / #8024 ① / #8035):
            // 1) While 2nd is still OPENING: truly active = 1 ("LAN 跳板活跃"), stop scope = 2 ("全部停止")!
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
            assertEquals("LAN 跳板活跃", copyActiveAndOpening.title)
            assertEquals("全部停止", copyActiveAndOpening.actionLabel)

            // 2) Once 2nd becomes ACTIVE: truly active = 2 ("LAN 跳板活跃 (2)"), stop scope = 2 ("全部停止")!
            listenersById["tun-fg-mixed"]!!.onOpen(socketsById["tun-fg-mixed"]!!)
            val notice2 = follower.edgeTunnel.value!!
            assertEquals(2, notice2.activeCount, "mixed 1 keep-alive + 1 fg-only ACTIVE must report activeCount=2")
            assertEquals(2, notice2.stopCount)
            val copy2 = com.agentswitch.android.platform.Follower.tunnelNotificationCopy(notice2)
            assertEquals("LAN 跳板活跃 (2)", copy2.title)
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
}
