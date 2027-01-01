package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeDnsCodec
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeFieldTransport
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeHotspotInfo
import com.agentswitch.kit.edge.EdgeNetPrimitives
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeWifiInfo
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import java.io.ByteArrayOutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.Socket
import java.util.Base64
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import javax.net.SocketFactory
import javax.net.ssl.SSLServerSocket
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class EdgeV1aPrimitivesTests {

    private class TrackingSocketFactory(
        private val failBindWith: (() -> Throwable)? = null,
    ) : SocketFactory() {
        val openSockets = AtomicInteger(0)
        val totalCreated = AtomicInteger(0)

        private fun wrap(): Socket {
            failBindWith?.invoke()?.let { throw it }
            totalCreated.incrementAndGet()
            openSockets.incrementAndGet()
            return object : Socket(Proxy.NO_PROXY) {
                private val closedFlag = AtomicBoolean(false)
                override fun close() {
                    if (closedFlag.compareAndSet(false, true)) {
                        openSockets.decrementAndGet()
                    }
                    super.close()
                }
            }
        }

        override fun createSocket(): Socket = wrap()
        override fun createSocket(host: String?, port: Int): Socket = wrap().apply { connect(InetSocketAddress(host, port)) }
        override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket = wrap().apply {
            bind(InetSocketAddress(localHost, localPort))
            connect(InetSocketAddress(host, port))
        }
        override fun createSocket(host: InetAddress?, port: Int): Socket = wrap().apply { connect(InetSocketAddress(host, port)) }
        override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket = wrap().apply {
            bind(InetSocketAddress(localAddress, localPort))
            connect(InetSocketAddress(address, port))
        }
    }

    private fun testBinding(
        wifi: EdgeWifiInfo? = EdgeWifiInfo(
            available = true,
            interfaceName = "wlan0",
            ipv4 = "192.168.31.42",
            prefixLength = 24,
            cidr = "192.168.31.0/24",
            ipv6 = listOf("fd00:1234::42"),
            gateway = "192.168.31.1",
            dnsServers = listOf("192.168.31.1"),
            vpnActive = true,
            vpnLockdown = false,
        ),
        factory: SocketFactory = TrackingSocketFactory(),
        wifiFactory: SocketFactory? = factory,
        onBindWifiUdp: (DatagramSocket) -> Unit = {},
    ): EdgeNetworkBinding = object : EdgeNetworkBinding {
        private val lost = AtomicBoolean(false)
        private val cancels = ArrayList<() -> Unit>()
        override val networkEpoch: String = "net:wifi:v1a-test"
        override val socketFactory: SocketFactory = factory
        override val wifiSocketFactory: SocketFactory? = wifiFactory
        override fun resolveAll(hostname: String): List<InetAddress> = InetAddress.getAllByName(hostname).toList()
        override fun isLost(): Boolean = lost.get()
        override fun isWifiLost(): Boolean = lost.get() || wifi == null
        override fun wifiInfo(): EdgeWifiInfo? = wifi
        override fun localInterfaceIps(): Set<String> = setOf("192.168.31.42", "fd00:1234:0000:0000:0000:0000:0000:0042")
        override fun registerCancelable(cancel: () -> Unit): () -> Unit {
            synchronized(cancels) { cancels.add(cancel) }
            return { synchronized(cancels) { cancels.remove(cancel) } }
        }
        override fun bindWifiDatagramSocket(socket: DatagramSocket) = onBindWifiUdp(socket)
        override fun observeNetPath(): JsonObject = buildJsonObject {
            put("transport", JsonPrimitive("wifi"))
            put("localNetworkPermission", JsonPrimitive("granted"))
            put("wifi", wifi?.toJson() ?: kotlinx.serialization.json.JsonNull)
        }
    }

    @Test
    fun errorCodesAndCapabilityManifestsMatchV1aContract() {
        assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, EdgeErrorCode.fromWire("edge_wifi_unavailable"))
        assertEquals(EdgeErrorCode.EDGE_VPN_LOCKDOWN, EdgeErrorCode.fromWire("edge_vpn_lockdown"))
        assertEquals(EdgeErrorCode.EDGE_PERMISSION_DENIED, EdgeErrorCode.fromWire("edge_permission_denied"))

        val caps = EdgeCapabilities.phase1Manifests(hasLocalDeviceSecrets = true)
        val byId = caps.associateBy { it.id }
        assertEquals(
            setOf(
                EdgeCapabilities.MOBILE_NET_PATH,
                EdgeCapabilities.MOBILE_NET_DIAG,
                EdgeCapabilities.MOBILE_NET_HTTP,
                EdgeCapabilities.MOBILE_NET_TCP_BATCH,
                EdgeCapabilities.MOBILE_NET_TCP,
                EdgeCapabilities.MOBILE_NET_DNS,
                EdgeCapabilities.MOBILE_NET_UDP,
            ),
            byId.keys,
        )

        // All 4 new primitives MUST strictly declare authModes = ["none"] even when device secrets are enrolled (§1.3).
        for (id in listOf(
            EdgeCapabilities.MOBILE_NET_TCP_BATCH,
            EdgeCapabilities.MOBILE_NET_TCP,
            EdgeCapabilities.MOBILE_NET_DNS,
            EdgeCapabilities.MOBILE_NET_UDP,
        )) {
            val m = byId[id]!!
            assertEquals(listOf("none"), m.authModes, "authModes for $id")
            assertEquals("scoped_read", m.riskFloor)
            assertTrue(m.cancelable)
            assertFalse(m.supportsStream)
        }
        assertEquals("none", byId[EdgeCapabilities.MOBILE_NET_TCP_BATCH]!!.targetSpec.kind)
        assertEquals("host_port", byId[EdgeCapabilities.MOBILE_NET_TCP]!!.targetSpec.kind)
        assertEquals(listOf("tls_sha256"), byId[EdgeCapabilities.MOBILE_NET_TCP]!!.targetSpec.identityPinning)
        assertEquals("none", byId[EdgeCapabilities.MOBILE_NET_DNS]!!.targetSpec.kind)
        assertEquals("host_port", byId[EdgeCapabilities.MOBILE_NET_UDP]!!.targetSpec.kind)

        // Verify mobile.net.path resultSchema includes wifi & localNetworkPermission.
        val pathProps = byId[EdgeCapabilities.MOBILE_NET_PATH]!!.resultSchema["properties"]!!.jsonObject
        assertTrue("wifi" in pathProps)
        assertTrue("localNetworkPermission" in pathProps)

        // Verify Android 17+ local network availability reason matches §1.4 (no stale `local_network_or_target_approval_required`).
        val needs = EdgeCapabilities.evaluateLocalNetworkAvailability(
            sdkInt = 37,
            targetSdk = 37,
            permissionGranted = false,
            permanentlyDenied = false,
            hasActiveNetwork = true,
        )
        assertEquals("android_local_network_permission_required", needs.reason)
    }

    @Test
    fun parseHostPortTargetAndSubnetAclsEnforceStrictBoundaries() {
        val v4 = EdgeSsrfGuard.parseHostPortTarget("192.168.31.10:22")
        assertEquals("192.168.31.10:22", v4.canonical)
        assertTrue(v4.isIpLiteral)
        assertEquals(22, v4.port)

        val v6 = EdgeSsrfGuard.parseHostPortTarget("[FD00:0000::0010]:22")
        assertEquals("[fd00::10]:22", v6.canonical)
        assertTrue(v6.isIpLiteral)
        assertEquals(22, v6.port)

        val host = EdgeSsrfGuard.parseHostPortTarget("Printer.Local:9100")
        assertEquals("printer.local:9100", host.canonical)
        assertFalse(host.isIpLiteral)
        assertEquals(9100, host.port)

        // Reject malformed/ambiguous spellings
        val badTargets = listOf(
            "0177.0.0.1:22",
            "127.1:22",
            "0x7f000001:22",
            "2130706433:22",
            "fd00::10:22",
            "[fe80::1%en0]:22",
            "http://192.168.31.10:22",
            "192.168.31.10:22/path",
            "user@192.168.31.10:22",
            "192.168.31.10:+22",
            "192.168.31.10:022",
            "192.168.31.10:0",
            "192.168.31.10:65536",
            "192.168.31.10",
            " 192.168.31.10:22",
            "printer.local:9100\n",
        )
        for (bad in badTargets) {
            assertFailsWith<EdgeException>("expected rejection for $bad") {
                EdgeSsrfGuard.parseHostPortTarget(bad)
            }
        }

        // Subnet scan ACL: /24 allows peers, blocks own IP, network .0, broadcast .255, other subnets, Fake-IP, public.
        assertTrue(EdgeSsrfGuard.isInEffectiveScanSubnet("192.168.31.1", "192.168.31.42", 24, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("192.168.31.42", "192.168.31.42", 24, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("192.168.31.0", "192.168.31.42", 24, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("192.168.31.255", "192.168.31.42", 24, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("192.168.32.1", "192.168.31.42", 24, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("198.18.0.1", "192.168.31.42", 24, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("8.8.8.8", "192.168.31.42", 24, emptyList()))

        // Large /16 Wi-Fi subnet MUST clamp to containing /24 around phone's IPv4 (§2.2).
        assertTrue(EdgeSsrfGuard.isInEffectiveScanSubnet("10.0.5.10", "10.0.5.42", 16, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("10.0.6.10", "10.0.5.42", 16, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("10.0.5.0", "10.0.5.42", 16, emptyList()))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("10.0.5.255", "10.0.5.42", 16, emptyList()))

        // IPv6 ULA /64 scan scope.
        assertTrue(EdgeSsrfGuard.isInEffectiveScanSubnet("fd00:1234::50", null, null, listOf("fd00:1234::42")))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("fd00:1234::42", null, null, listOf("fd00:1234::42")))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("fd00:9999::50", null, null, listOf("fd00:1234::42")))
        assertFalse(EdgeSsrfGuard.isInEffectiveScanSubnet("fd00:ec2::254", null, null, listOf("fd00:ec2::1")))

        // Directed broadcast detection.
        assertTrue(EdgeSsrfGuard.isDirectedBroadcast("255.255.255.255", "192.168.31.42", 24))
        assertTrue(EdgeSsrfGuard.isDirectedBroadcast("192.168.31.255", "192.168.31.42", 24))
        assertFalse(EdgeSsrfGuard.isDirectedBroadcast("192.168.31.254", "192.168.31.42", 24))
    }

    @Test
    fun tcpBatchProbesOpenRefusedBlockedBannerTlsAndZeroLeakedSockets() = runBlocking {
        // 1. Plain TCP banner server + 1 closed port + 1 blocked target (public IP & control port 4713).
        val bannerServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val closedServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val closedPort = closedServer.localPort
        closedServer.close()

        val bannerThread = Thread {
            runCatching {
                bannerServer.accept().use { s ->
                    s.getOutputStream().write("SSH-2.0-AgentSwitchTest\r\n".toByteArray(Charsets.UTF_8))
                    s.getOutputStream().flush()
                }
            }
        }.apply { isDaemon = true; start() }

        val tracker = TrackingSocketFactory()
        val binding = testBinding(factory = tracker)
        val params = buildJsonObject {
            put(
                "targets",
                buildJsonArray {
                    add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(bannerServer.localPort)) })
                    add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(closedPort)) })
                    add(buildJsonObject { put("ip", JsonPrimitive("8.8.8.8")); put("port", JsonPrimitive(443)) })
                    add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(4713)) })
                },
            )
            put("timeoutMs", JsonPrimitive(800))
            put("concurrency", JsonPrimitive(4))
            put("grabBannerBytes", JsonPrimitive(128))
        }
        try {
            val res = EdgeNetPrimitives.executeTcpBatch(
                params = params,
                binding = binding,
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 10_000L,
            )
            assertEquals(4, res["completedCount"]!!.jsonPrimitive.int)
            assertEquals(false, res["truncated"]!!.jsonPrimitive.boolean)
            val rows = res["results"]!!.jsonArray
            assertEquals("open", rows[0].jsonObject["status"]!!.jsonPrimitive.content)
            val banner = String(Base64.getDecoder().decode(rows[0].jsonObject["bannerBase64"]!!.jsonPrimitive.content), Charsets.UTF_8)
            assertEquals("SSH-2.0-AgentSwitchTest\r\n", banner)
            assertEquals("refused", rows[1].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals("blocked", rows[2].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals("blocked", rows[3].jsonObject["status"]!!.jsonPrimitive.content)
            // Blocked targets MUST NOT touch network (only 2 sockets created for the 2 allowed targets) and 0 sockets left open!
            assertEquals(2, tracker.totalCreated.get())
            assertEquals(0, tracker.openSockets.get())
        } finally {
            bannerServer.close()
            bannerThread.join(1000)
        }

        // 2. Missing Wi-Fi -> EDGE_WIFI_UNAVAILABLE; VPN lockdown -> EDGE_VPN_LOCKDOWN.
        val noWifiErr = assertFailsWith<EdgeException> {
            EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("192.168.31.1")); put("port", JsonPrimitive(80)) }) })
                },
                binding = testBinding(wifi = null, wifiFactory = null),
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
        }
        assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, noWifiErr.code)

        val lockdownErr = assertFailsWith<EdgeException> {
            EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("192.168.31.1")); put("port", JsonPrimitive(80)) }) })
                },
                binding = testBinding(wifiFactory = TrackingSocketFactory { SecurityException("EPERM bindSocket") }),
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
        }
        assertEquals(EdgeErrorCode.EDGE_VPN_LOCKDOWN, lockdownErr.code)
    }

    @Test
    fun tcpBatchCancellationAndTlsProbeCloseAllSocketsCleanly() = runBlocking {
        // Real TLS server via OkHttp HeldCertificate for probeTls verification.
        val held = HeldCertificate.Builder()
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(held).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(held.certificate).build()
        val expectedTlsId = EdgeFieldTransport.tlsIdentityOf(held.certificate)

        val tlsServer = serverCerts.sslContext().serverSocketFactory.createServerSocket(0, 8, InetAddress.getByName("127.0.0.1")) as SSLServerSocket
        val tlsThread = Thread {
            runCatching {
                tlsServer.accept().use { s ->
                    (s as javax.net.ssl.SSLSocket).startHandshake()
                }
            }
        }.apply { isDaemon = true; start() }

        val tracker = TrackingSocketFactory()
        try {
            val res = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(tlsServer.localPort)) }) })
                    put("probeTls", JsonPrimitive(true))
                },
                binding = testBinding(factory = tracker),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 10_000L,
                customTls = EdgeFieldTransport.TlsConfig(clientCerts.sslSocketFactory(), clientCerts.trustManager) { _, _ -> true },
            )
            val row = res["results"]!!.jsonArray[0].jsonObject
            assertEquals("open", row["status"]!!.jsonPrimitive.content)
            assertEquals(expectedTlsId, row["tlsIdentity"]!!.jsonPrimitive.content)
            assertEquals(0, tracker.openSockets.get())
        } finally {
            tlsServer.close()
            tlsThread.join(1000)
        }

        // Cancellation test: silent accept server holds banner read until coroutine is cancelled -> 0 leaked sockets.
        val silentServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val accepted = CountDownLatch(1)
        val serverHold = Thread {
            runCatching {
                silentServer.accept().use { s ->
                    accepted.countDown()
                    s.getInputStream().read()
                }
            }
        }.apply { isDaemon = true; start() }

        val cancelTracker = TrackingSocketFactory()
        try {
            val job = async(Dispatchers.IO) {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(silentServer.localPort)) }) })
                        put("grabBannerBytes", JsonPrimitive(64))
                    },
                    binding = testBinding(factory = cancelTracker),
                    policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                    deadlineMs = System.currentTimeMillis() + 10_000L,
                )
            }
            assertTrue(accepted.await(2, TimeUnit.SECONDS))
            job.cancel()
            assertFailsWith<CancellationException> { job.await() }
            assertEquals(0, cancelTracker.openSockets.get(), "cancelled tcp_batch must leak 0 sockets")
        } finally {
            silentServer.close()
            serverHold.join(1000)
        }

        // Budget expiry test: 3 targets with concurrency=1 and 90ms budget -> truncated partial result with 0 leaked sockets.
        val slowServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val slowHold = Thread {
            repeat(3) {
                runCatching {
                    slowServer.accept().use { s ->
                        s.getInputStream().read()
                    }
                }
            }
        }.apply { isDaemon = true; start() }
        val budgetTracker = TrackingSocketFactory()
        try {
            val res = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put(
                        "targets",
                        buildJsonArray {
                            add(buildJsonObject { put("ip", JsonPrimitive("8.8.8.8")); put("port", JsonPrimitive(443)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(slowServer.localPort)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(slowServer.localPort)) })
                        },
                    )
                    put("timeoutMs", JsonPrimitive(1500))
                    put("concurrency", JsonPrimitive(1))
                    put("grabBannerBytes", JsonPrimitive(64))
                },
                binding = testBinding(factory = budgetTracker),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 90L,
            )
            assertTrue(res["truncated"]!!.jsonPrimitive.boolean)
            assertEquals("budget_exceeded", res["truncationReason"]!!.jsonPrimitive.content)
            assertEquals(3, res["totalCount"]!!.jsonPrimitive.int)
            assertTrue(res["completedCount"]!!.jsonPrimitive.int < 3)
            assertEquals(0, budgetTracker.openSockets.get(), "budget-expired tcp_batch must leak 0 sockets")
        } finally {
            slowServer.close()
            slowHold.join(1000)
        }
    }

    @Test
    fun netTcpMultiStepExchangeRefusedAndTlsPinMismatchBeforeWrite() = runBlocking {
        // 1. Multi-step delimited exchange over plain TCP.
        val tcpServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val serverThread = Thread {
            runCatching {
                tcpServer.accept().use { s ->
                    val inp = s.getInputStream()
                    val out = s.getOutputStream()
                    out.write("READY\r\n".toByteArray(Charsets.UTF_8))
                    out.flush()
                    val buf = ByteArray(64)
                    val n = inp.read(buf)
                    if (n > 0) {
                        val req = String(buf, 0, n, Charsets.UTF_8)
                        out.write("ECHO:$req".toByteArray(Charsets.UTF_8))
                        out.flush()
                    }
                }
            }
        }.apply { isDaemon = true; start() }

        val tracker = TrackingSocketFactory()
        try {
            val res = EdgeNetPrimitives.executeNetTcp(
                targetHostPort = "127.0.0.1:${tcpServer.localPort}",
                params = buildJsonObject {
                    put(
                        "exchanges",
                        buildJsonArray {
                            add(
                                buildJsonObject {
                                    put("readMaxBytes", JsonPrimitive(64))
                                    put("delimiterBase64", JsonPrimitive(Base64.getEncoder().encodeToString("\r\n".toByteArray())))
                                },
                            )
                            add(
                                buildJsonObject {
                                    put("sendBase64", JsonPrimitive(Base64.getEncoder().encodeToString("PING\n".toByteArray())))
                                    put("readMaxBytes", JsonPrimitive(64))
                                    put("idleMs", JsonPrimitive(100))
                                },
                            )
                        },
                    )
                },
                binding = testBinding(factory = tracker),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 10_000L,
            )
            assertTrue(res["connected"]!!.jsonPrimitive.boolean)
            assertEquals("open", res["status"]!!.jsonPrimitive.content)
            val ex = res["exchanges"]!!.jsonArray
            assertEquals(2, ex.size)
            assertEquals("delimiter", ex[0].jsonObject["stopReason"]!!.jsonPrimitive.content)
            assertEquals("READY\r\n", String(Base64.getDecoder().decode(ex[0].jsonObject["receivedBase64"]!!.jsonPrimitive.content)))
            assertEquals(5, ex[1].jsonObject["bytesSent"]!!.jsonPrimitive.int)
            assertEquals("ECHO:PING\n", String(Base64.getDecoder().decode(ex[1].jsonObject["receivedBase64"]!!.jsonPrimitive.content)))
            assertEquals(0, tracker.openSockets.get())
        } finally {
            tcpServer.close()
            serverThread.join(1000)
        }

        // 2. Connect failure returns structured { connected: false, status: "refused" }.
        val closed = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val closedPort = closed.localPort
        closed.close()
        val refusedRes = EdgeNetPrimitives.executeNetTcp(
            targetHostPort = "127.0.0.1:$closedPort",
            params = JsonObject(emptyMap()),
            binding = testBinding(),
            policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
            deadlineMs = System.currentTimeMillis() + 5_000L,
        )
        assertFalse(refusedRes["connected"]!!.jsonPrimitive.boolean)
        assertEquals("refused", refusedRes["status"]!!.jsonPrimitive.content)

        // 3. TLS expectedTlsIdentity mismatch aborts BEFORE writing any byte to the peer!
        val held = HeldCertificate.Builder().addSubjectAlternativeName("127.0.0.1").build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(held).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(held.certificate).build()
        val tlsServer = serverCerts.sslContext().serverSocketFactory.createServerSocket(0, 8, InetAddress.getByName("127.0.0.1")) as SSLServerSocket
        val bytesReceivedByServer = AtomicInteger(0)
        val tlsThread = Thread {
            runCatching {
                tlsServer.accept().use { s ->
                    val ss = s as javax.net.ssl.SSLSocket
                    ss.startHandshake()
                    val n = ss.getInputStream().read(ByteArray(32))
                    if (n > 0) bytesReceivedByServer.addAndGet(n)
                }
            }
        }.apply { isDaemon = true; start() }

        try {
            val err = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeNetTcp(
                    targetHostPort = "127.0.0.1:${tlsServer.localPort}",
                    params = buildJsonObject {
                        put("tls", JsonPrimitive(true))
                        put("expectedTlsIdentity", JsonPrimitive("tls_sha256:${"0".repeat(64)}"))
                        put(
                            "exchanges",
                            buildJsonArray {
                                add(buildJsonObject { put("sendBase64", JsonPrimitive(Base64.getEncoder().encodeToString("SECRET_PAYLOAD".toByteArray()))) })
                            },
                        )
                    },
                    binding = testBinding(),
                    policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    customTls = EdgeFieldTransport.TlsConfig(clientCerts.sslSocketFactory(), clientCerts.trustManager) { _, _ -> true },
                )
            }
            assertEquals(EdgeErrorCode.EDGE_CONFLICT, err.code)
            tlsThread.join(1000)
            assertEquals(0, bytesReceivedByServer.get(), "must NEVER write bytes when TLS identity pin mismatches")
        } finally {
            tlsServer.close()
        }
    }

    @Test
    fun dnsCodecGuardsCompressionLoopsAndExecutesUdpWithTcpFallback() = runBlocking {
        // 1. Self-referential compression pointer loop MUST fail cleanly without hanging.
        val loopPacket = byteArrayOf(
            0x12, 0x34, // ID
            0x81.toByte(), 0x80.toByte(), // QR=1, NOERROR
            0x00, 0x01, // QDCOUNT=1
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xC0.toByte(), 0x0C, // Pointer to offset 12 (self-loop!)
            0x00, 0x01, 0x00, 0x01,
        )
        assertFailsWith<EdgeException> {
            EdgeDnsCodec.decodeResponse(loopPacket, 0x1234)
        }

        // 2. Real local UDP + TCP DNS server: UDP responds with TC=1 -> automatic TCP fallback returns A record!
        val udpSock = DatagramSocket(0, InetAddress.getByName("127.0.0.1"))
        val dnsPort = udpSock.localPort
        val tcpSock = ServerSocket(dnsPort, 8, InetAddress.getByName("127.0.0.1"))

        fun buildAResponse(txId: Int, truncated: Boolean): ByteArray {
            val out = ByteArrayOutputStream()
            out.write((txId ushr 8) and 0xff); out.write(txId and 0xff)
            val flags = if (truncated) 0x8380 else 0x8180
            out.write((flags ushr 8) and 0xff); out.write(flags and 0xff)
            // QDCOUNT=1, ANCOUNT=1 (or 0 if truncated)
            out.write(0); out.write(1)
            out.write(0); out.write(if (truncated) 0 else 1)
            out.write(0); out.write(0); out.write(0); out.write(0)
            // Question: printer.local IN A
            val qname = byteArrayOf(7, 'p'.code.toByte(), 'r'.code.toByte(), 'i'.code.toByte(), 'n'.code.toByte(), 't'.code.toByte(), 'e'.code.toByte(), 'r'.code.toByte(), 5, 'l'.code.toByte(), 'o'.code.toByte(), 'c'.code.toByte(), 'a'.code.toByte(), 'l'.code.toByte(), 0)
            out.write(qname)
            out.write(0); out.write(1); out.write(0); out.write(1)
            if (!truncated) {
                // Answer using compression pointer 0xC0 0x0C -> 192.168.31.77, TTL=60
                out.write(0xC0); out.write(0x0C)
                out.write(0); out.write(1) // A
                out.write(0); out.write(1) // IN
                out.write(0); out.write(0); out.write(0); out.write(60) // TTL=60
                out.write(0); out.write(4) // RDLENGTH=4
                out.write(192); out.write(168); out.write(31); out.write(77)
            }
            return out.toByteArray()
        }

        val udpThread = Thread {
            runCatching {
                val buf = ByteArray(512)
                val pkt = DatagramPacket(buf, buf.size)
                udpSock.receive(pkt)
                val txId = ((buf[0].toInt() and 0xff) shl 8) or (buf[1].toInt() and 0xff)
                val resp = buildAResponse(txId, truncated = true)
                udpSock.send(DatagramPacket(resp, resp.size, pkt.address, pkt.port))
            }
        }.apply { isDaemon = true; start() }

        val tcpThread = Thread {
            runCatching {
                tcpSock.accept().use { s ->
                    val inp = s.getInputStream()
                    val lenHi = inp.read(); val lenLo = inp.read()
                    val qLen = (lenHi shl 8) or lenLo
                    val q = ByteArray(qLen)
                    var got = 0
                    while (got < qLen) got += inp.read(q, got, qLen - got)
                    val txId = ((q[0].toInt() and 0xff) shl 8) or (q[1].toInt() and 0xff)
                    val resp = buildAResponse(txId, truncated = false)
                    val out = s.getOutputStream()
                    out.write((resp.size ushr 8) and 0xff); out.write(resp.size and 0xff)
                    out.write(resp)
                    out.flush()
                }
            }
        }.apply { isDaemon = true; start() }

        try {
            val res = EdgeNetPrimitives.executeNetDns(
                params = buildJsonObject {
                    put("name", JsonPrimitive("printer.local"))
                    put("recordTypes", buildJsonArray { add(JsonPrimitive("A")) })
                    put("server", JsonPrimitive("127.0.0.1"))
                    put("transport", JsonPrimitive("udp"))
                },
                binding = testBinding(),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 5_000L,
                dnsPort = dnsPort,
            )
            assertEquals("tcp", res["transport"]!!.jsonPrimitive.content, "TC=1 UDP response must fall back to TCP")
            val ans = res["queries"]!!.jsonArray[0].jsonObject["answers"]!!.jsonArray[0].jsonObject
            assertEquals("printer.local", ans["name"]!!.jsonPrimitive.content)
            assertEquals("A", ans["type"]!!.jsonPrimitive.content)
            assertEquals("192.168.31.77", ans["value"]!!.jsonPrimitive.content)
        } finally {
            udpSock.close()
            tcpSock.close()
            udpThread.join(1000)
            tcpThread.join(1000)
        }

        // 3. Fake-IP-only DNS server when server omitted -> EDGE_BAD_REQUEST.
        val fakeOnlyWifi = EdgeWifiInfo(
            available = true,
            interfaceName = "wlan0",
            ipv4 = "192.168.31.42",
            prefixLength = 24,
            cidr = "192.168.31.0/24",
            ipv6 = emptyList(),
            gateway = "192.168.31.1",
            dnsServers = listOf("198.18.0.2"),
            vpnActive = true,
            vpnLockdown = false,
        )
        val noDnsErr = assertFailsWith<EdgeException> {
            EdgeNetPrimitives.executeNetDns(
                params = buildJsonObject { put("name", JsonPrimitive("example.com")) },
                binding = testBinding(wifi = fakeOnlyWifi),
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
        }
        assertEquals(EdgeErrorCode.EDGE_BAD_REQUEST, noDnsErr.code)
    }

    @Test
    fun netUdpUnicastEchoAndMulticastBroadcastBlocks() = runBlocking {
        // 1. Real local UDP echo server.
        val echoSock = DatagramSocket(0, InetAddress.getByName("127.0.0.1"))
        val echoThread = Thread {
            runCatching {
                val buf = ByteArray(256)
                val pkt = DatagramPacket(buf, buf.size)
                echoSock.receive(pkt)
                val reply = ("ACK:" + String(buf, 0, pkt.length, Charsets.UTF_8)).toByteArray(Charsets.UTF_8)
                echoSock.send(DatagramPacket(reply, reply.size, pkt.address, pkt.port))
            }
        }.apply { isDaemon = true; start() }

        try {
            val res = EdgeNetPrimitives.executeNetUdp(
                targetHostPort = "127.0.0.1:${echoSock.localPort}",
                params = buildJsonObject {
                    put("payloadBase64", JsonPrimitive(Base64.getEncoder().encodeToString("HELLO".toByteArray())))
                    put("readTimeoutMs", JsonPrimitive(1000))
                },
                binding = testBinding(),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
            assertEquals("received", res["status"]!!.jsonPrimitive.content)
            assertEquals("127.0.0.1", res["peerIp"]!!.jsonPrimitive.content)
            assertEquals(echoSock.localPort, res["peerPort"]!!.jsonPrimitive.int)
            val decoded = String(Base64.getDecoder().decode(res["receivedBase64"]!!.jsonPrimitive.content), Charsets.UTF_8)
            assertEquals("ACK:HELLO", decoded)
        } finally {
            echoSock.close()
            echoThread.join(1000)
        }

        // 2. Hard-block multicast, global broadcast, active Wi-Fi directed broadcast, control port, and >1400B payload.
        val payloadB64 = Base64.getEncoder().encodeToString("x".toByteArray())
        for (blockedTarget in listOf(
            "224.0.0.251:5353",
            "[ff02::fb]:5353",
            "255.255.255.255:9",
            "192.168.31.255:9",
            "192.168.31.10:4713",
            "198.18.0.5:53",
        )) {
            val err = assertFailsWith<EdgeException>("expected SSRF block for $blockedTarget") {
                EdgeNetPrimitives.executeNetUdp(
                    targetHostPort = blockedTarget,
                    params = buildJsonObject { put("payloadBase64", JsonPrimitive(payloadB64)) },
                    binding = testBinding(),
                    policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, err.code)
        }

        val bigPayloadErr = assertFailsWith<EdgeException> {
            EdgeNetPrimitives.executeNetUdp(
                targetHostPort = "192.168.31.10:5353",
                params = buildJsonObject { put("payloadBase64", JsonPrimitive(Base64.getEncoder().encodeToString(ByteArray(1401)))) },
                binding = testBinding(),
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
        }
        assertEquals(EdgeErrorCode.EDGE_BAD_REQUEST, bigPayloadErr.code)
    }

    @Test
    fun coordinatorEndToEndEnforcesNoCredentialsNoGrantsAndExecutesTcp() = runBlocking {
        val tcpServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val serverThread = Thread {
            runCatching {
                tcpServer.accept().use { s ->
                    s.getOutputStream().write("OK-V1A\n".toByteArray(Charsets.UTF_8))
                    s.getOutputStream().flush()
                }
            }
        }.apply { isDaemon = true; start() }

        val targetHostPort = "127.0.0.1:${tcpServer.localPort}"
        val caps = EdgeCapabilities.phase1Manifests()
        val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
        val tcpParams = """{"exchanges":[{"readMaxBytes":32,"idleMs":80}]}"""
        val tcpDigest = EdgeCanonicalJson.sha256Hex(tcpParams)
        val now = System.currentTimeMillis()
        val deadline = now + 60_000L

        val approvalCount = AtomicInteger(0)
        val resultLatch = CountDownLatch(1)
        val uploadedResult = java.util.concurrent.atomic.AtomicReference<JsonObject?>(null)

        val transport = FakeTransport({ req, _ ->
            when (req.path) {
                "/edge/providers/register" ->
                    """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/pending" -> """
                    {
                      "snapshot": true,
                      "cursor": 1,
                      "pairingEpoch": "pe-1",
                      "jobs": [
                        {
                          "jobId": "j-tcp-cred",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "execLeaseIssued": false,
                          "capabilityId": "mobile.net.tcp",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:s1",
                          "targetOrigin": "$targetHostPort",
                          "executionState": "pending_approval",
                          "deliveryState": "pending",
                          "createdAt": $now,
                          "deadlineAt": $deadline,
                          "effectiveRisk": "scoped_read",
                          "canonicalActionPath": "mobile.net.tcp",
                          "credentialRef": "secret-router",
                          "credentialVersion": "v1",
                          "paramsDigest": "$tcpDigest"
                        },
                        {
                          "jobId": "j-tcp-ok",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "execLeaseIssued": false,
                          "capabilityId": "mobile.net.tcp",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:s1",
                          "targetOrigin": "$targetHostPort",
                          "executionState": "pending_approval",
                          "deliveryState": "pending",
                          "createdAt": ${now + 1},
                          "deadlineAt": $deadline,
                          "effectiveRisk": "scoped_read",
                          "canonicalActionPath": "mobile.net.tcp",
                          "credentialRef": "none",
                          "credentialVersion": "none",
                          "paramsDigest": "$tcpDigest"
                        }
                      ]
                    }
                """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/j-tcp-ok/approval" -> {
                    approvalCount.incrementAndGet()
                    val escapedParams = tcpParams.replace("\"", "\\\"")
                    """
                        {
                          "ok": true,
                          "jobId": "j-tcp-ok",
                          "executionState": "accepted",
                          "dispatchEpoch": 1,
                          "grantId": "g-should-not-save",
                          "grantExpiresAt": ${now + 3_600_000L},
                          "lease": {
                            "jobId": "j-tcp-ok",
                            "approvalDigest": "ad-1",
                            "pairingEpoch": "pe-1",
                            "dispatchEpoch": 1,
                            "leaseExpiresAt": $deadline,
                            "networkEpoch": "net:wifi:v1a-test",
                            "canonicalParamsJson": "$escapedParams"
                          }
                        }
                    """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                }
                "/edge/jobs/j-tcp-ok/progress" ->
                    """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/j-tcp-ok/result" -> {
                    val bodyStr = String(req.body ?: ByteArray(0), Charsets.UTF_8)
                    uploadedResult.set(kotlinx.serialization.json.Json.parseToJsonElement(bodyStr).jsonObject)
                    resultLatch.countDown()
                    """{"ok":true,"deliveryAcked":true,"jobId":"j-tcp-ok","executionState":"succeeded"}""".toByteArray() to httpResponse(req.url, 200)
                }
                else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
            }
        })
        val api = AgentSwitchAPI(
            endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)),
            transport = transport,
            token = "tok",
        )
        val store = MemoryEdgePartitionStore()
        var localAvail = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
        val coord = EdgeCoordinator(
            store = store,
            networkProvider = { testBinding() },
            availabilityProvider = { EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to localAvail },
            testAllowLoopbackHosts = setOf("127.0.0.1"),
            autoApproveNonCredentialed = false,
        )
        coord.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

        val bgScope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + Dispatchers.Default)
        try {
            val (partKey, _) = coord.syncAndReconcile(api, "node-fp", "dev-1", bgScope)

            // 1. Credentialed mobile.net.tcp MUST be hard-rejected with EDGE_DENIED BEFORE hitting /approval (§1.3).
            val credErr = assertFailsWith<EdgeException> {
                coord.approveJob("j-tcp-cred", scope = bgScope)
            }
            assertEquals(EdgeErrorCode.EDGE_DENIED, credErr.code)
            assertEquals(0, approvalCount.get())

            // 2. Non-credentialed mobile.net.tcp executes end-to-end AND NEVER persists a TTL grant (§1.3).
            coord.approveJob("j-tcp-ok", scope = bgScope, grantTtlSec = 3600)
            assertEquals(1, approvalCount.get())
            assertTrue(resultLatch.await(5, TimeUnit.SECONDS), "expected mobile.net.tcp result upload")
            val reqJson = uploadedResult.get()!!
            assertEquals("succeeded", reqJson["state"]!!.jsonPrimitive.content)
            val tcpOut = reqJson["result"]!!.jsonObject
            assertTrue(tcpOut["connected"]!!.jsonPrimitive.boolean)
            val rxB64 = tcpOut["exchanges"]!!.jsonArray[0].jsonObject["receivedBase64"]!!.jsonPrimitive.content
            assertEquals("OK-V1A\n", String(Base64.getDecoder().decode(rxB64), Charsets.UTF_8))
            assertTrue(store.load(partKey).localGrants.isEmpty(), "host_port mobile.net.tcp must NEVER persist local grants")

            // 3. permission_denied availability reason maps explicitly to EDGE_PERMISSION_DENIED (§1.1).
            localAvail = EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire, reason = "permission_denied")
            val permErr = assertFailsWith<EdgeException> {
                coord.probeTargetIdentity("https://127.0.0.1:${tcpServer.localPort}")
            }
            assertEquals(EdgeErrorCode.EDGE_PERMISSION_DENIED, permErr.code)
        } finally {
            bgScope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
            tcpServer.close()
            serverThread.join(1000)
        }
    }

    @Test
    fun backgroundToForegroundCancelsAutoApprovedTcpWithZeroLeakedSocketsAndIdempotentClose() = runBlocking {
        // Silent hold server accepts first connection (held until background cancel), then serves second connection after foreground resume (#7852).
        val server = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val firstAccepted = CountDownLatch(1)
        val serverThread = Thread {
            runCatching {
                server.accept().use { s1 ->
                    firstAccepted.countDown()
                    s1.getInputStream().read() // blocks until client closes on backgrounding
                }
            }
            runCatching {
                server.accept().use { s2 ->
                    s2.getOutputStream().write("RESUMED-OK\n".toByteArray(Charsets.UTF_8))
                    s2.getOutputStream().flush()
                }
            }
        }.apply { isDaemon = true; start() }

        val targetHostPort = "127.0.0.1:${server.localPort}"
        val caps = EdgeCapabilities.phase1Manifests()
        val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
        val longReadParams = """{"exchanges":[{"readMaxBytes":64,"readTimeoutMs":5000,"idleMs":200}]}"""
        val longReadDigest = EdgeCanonicalJson.sha256Hex(longReadParams)
        val fastReadParams = """{"exchanges":[{"readMaxBytes":64,"readTimeoutMs":2000,"idleMs":80}]}"""
        val fastReadDigest = EdgeCanonicalJson.sha256Hex(fastReadParams)
        val now = System.currentTimeMillis()
        val deadline = now + 60_000L

        val j1Done = CountDownLatch(1)
        val j2Done = CountDownLatch(1)
        val j1State = java.util.concurrent.atomic.AtomicReference<String?>(null)
        val j2State = java.util.concurrent.atomic.AtomicReference<String?>(null)

        val transport = FakeTransport({ req, _ ->
            when (req.path) {
                "/edge/providers/register" ->
                    """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/pending" -> """
                    {
                      "snapshot": true,
                      "cursor": 1,
                      "pairingEpoch": "pe-1",
                      "jobs": [
                        {
                          "jobId": "j-bg-1",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "execLeaseIssued": false,
                          "capabilityId": "mobile.net.tcp",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:s1",
                          "targetOrigin": "$targetHostPort",
                          "executionState": "pending_approval",
                          "deliveryState": "pending",
                          "createdAt": $now,
                          "deadlineAt": $deadline,
                          "effectiveRisk": "scoped_read",
                          "canonicalActionPath": "mobile.net.tcp",
                          "credentialRef": "none",
                          "credentialVersion": "none",
                          "paramsDigest": "$longReadDigest"
                        }
                      ]
                    }
                """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/j-bg-1/approval" -> {
                    val escaped = longReadParams.replace("\"", "\\\"")
                    """{"ok":true,"jobId":"j-bg-1","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-bg-1","approvalDigest":"ad-bg1","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":$deadline,"networkEpoch":"net:wifi:v1a-test","canonicalParamsJson":"$escaped"}}""".toByteArray() to httpResponse(req.url, 200)
                }
                "/edge/jobs/j-fg-2/approval" -> {
                    val escaped = fastReadParams.replace("\"", "\\\"")
                    """{"ok":true,"jobId":"j-fg-2","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-fg-2","approvalDigest":"ad-fg2","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":$deadline,"networkEpoch":"net:wifi:v1a-test","canonicalParamsJson":"$escaped"}}""".toByteArray() to httpResponse(req.url, 200)
                }
                "/edge/jobs/j-bg-1/result" -> {
                    val bodyStr = String(req.body ?: ByteArray(0), Charsets.UTF_8)
                    j1State.set(kotlinx.serialization.json.Json.parseToJsonElement(bodyStr).jsonObject["state"]?.jsonPrimitive?.content)
                    j1Done.countDown()
                    """{"ok":true,"deliveryAcked":true,"jobId":"j-bg-1","executionState":"failed"}""".toByteArray() to httpResponse(req.url, 200)
                }
                "/edge/jobs/j-fg-2/result" -> {
                    val bodyStr = String(req.body ?: ByteArray(0), Charsets.UTF_8)
                    j2State.set(kotlinx.serialization.json.Json.parseToJsonElement(bodyStr).jsonObject["state"]?.jsonPrimitive?.content)
                    j2Done.countDown()
                    """{"ok":true,"deliveryAcked":true,"jobId":"j-fg-2","executionState":"succeeded"}""".toByteArray() to httpResponse(req.url, 200)
                }
                else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
            }
        })
        val api = AgentSwitchAPI(
            endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)),
            transport = transport,
            token = "tok",
        )
        val tracker = TrackingSocketFactory()
        val store = MemoryEdgePartitionStore()
        val coord = EdgeCoordinator(
            store = store,
            networkProvider = { testBinding(factory = tracker) },
            availabilityProvider = {
                EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            },
            testAllowLoopbackHosts = setOf("127.0.0.1"),
            autoApproveNonCredentialed = true,
        )
        val bgScope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + Dispatchers.Default)
        try {
            coord.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            val (partKey, _) = coord.syncAndReconcile(api, "node-fp", "dev-1", bgScope)
            assertTrue(firstAccepted.await(5, TimeUnit.SECONDS), "expected auto-approved j-bg-1 to connect")
            assertEquals(1, tracker.openSockets.get())

            // Background phone -> must immediately cancel j-bg-1 and close its socket with 0 leaks.
            coord.updateGate(EdgeGateState(enabled = true, isForeground = false, isDeviceUnlocked = true, isAppUnlocked = true))
            assertTrue(j1Done.await(5, TimeUnit.SECONDS), "expected j-bg-1 failure upload on backgrounding")
            assertEquals("failed", j1State.get())
            assertEquals(0, tracker.openSockets.get(), "backgrounding must leak 0 sockets")

            // Return to foreground -> old j-bg-1 MUST NOT reopen sockets; a fresh job j-fg-2 runs cleanly and closes with 0 leaks.
            val socketsAfterBg = tracker.totalCreated.get()
            coord.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            assertEquals(socketsAfterBg, tracker.totalCreated.get(), "old cancelled job must not reopen sockets on resume")

            val freshJob = EdgePendingJob(
                jobId = "j-fg-2",
                providerId = "device:dev-1",
                pairingEpoch = "pe-1",
                dispatchEpoch = 0,
                capabilityId = EdgeCapabilities.MOBILE_NET_TCP,
                manifestHash = manifestHash,
                requesterScope = "local:terminal:t1:s1",
                targetOrigin = targetHostPort,
                executionState = "pending_approval",
                createdAt = now + 10,
                deadlineAt = deadline,
                effectiveRisk = "scoped_read",
                canonicalActionPath = "mobile.net.tcp",
                credentialRef = "none",
                credentialVersion = "none",
                paramsDigest = fastReadDigest,
            )
            store.update(partKey) { it.copy(pendingJobs = it.pendingJobs + (freshJob.jobId to freshJob)) }
            coord.approveJob("j-fg-2", scope = bgScope)
            assertTrue(j2Done.await(5, TimeUnit.SECONDS), "expected fresh j-fg-2 to succeed after foreground resume")
            assertEquals("succeeded", j2State.get())
            assertEquals(0, tracker.openSockets.get(), "0 leaked sockets after foreground resume run")
        } finally {
            bgScope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
            server.close()
            serverThread.join(1000)
        }
    }

    @Test
    fun updateGateCancelsDetachedAutoJobsEvenWhenReconcilingWriteThrowsAndOnRepeatedLock() = runBlocking {
        for (appLock in listOf(false, true)) {
            val stopped = kotlinx.coroutines.CompletableDeferred<Unit>()
            val entered = kotlinx.coroutines.CompletableDeferred<Unit>()
            val release = kotlinx.coroutines.CompletableDeferred<Unit>()
            val memory = MemoryEdgePartitionStore()
            var failNextWrite = false
            var faults = 0
            val faultyStore = object : com.agentswitch.kit.edge.EdgePartitionStore by memory {
                override fun update(
                    key: com.agentswitch.kit.edge.EdgePartitionKey,
                    transform: (com.agentswitch.kit.edge.EdgePartitionState) -> com.agentswitch.kit.edge.EdgePartitionState,
                ): com.agentswitch.kit.edge.EdgePartitionState {
                    if (failNextWrite) {
                        failNextWrite = false
                        faults++
                        throw java.io.IOException("synthetic lock write failure")
                    }
                    return memory.update(key, transform)
                }
            }
            val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
            val digest = EdgeCanonicalJson.sha256Hex("{}")
            val now = System.currentTimeMillis()
            val deadline = now + 60_000L
            val transport = FakeTransport({ req, _ ->
                val data = when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                    "/edge/jobs/pending" -> """
                        {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                          "jobId":"auto-lock","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                          "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                          "executionState":"pending_approval","createdAt":$now,"deadlineAt":$deadline,"effectiveRisk":"observe",
                          "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                    """.trimIndent()
                    "/edge/jobs/auto-lock/approval" -> """
                        {"ok":true,"jobId":"auto-lock","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"auto-lock","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                         "leaseExpiresAt":$deadline,"canonicalParamsJson":"{}"}}
                    """.trimIndent()
                    "/edge/jobs/auto-lock/progress" -> {
                        entered.complete(Unit)
                        try { release.await() } finally { stopped.complete(Unit) }
                        """{"ok":true,"jobId":"auto-lock","executionState":"running","lastCompletedStep":"started"}"""
                    }
                    else -> """{"ok":true}"""
                }
                data.toByteArray() to httpResponse(req.url, 200)
            })
            val api = AgentSwitchAPI(
                endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)),
                transport = transport,
                token = "tok",
            )
            val coord = EdgeCoordinator(
                store = faultyStore,
                networkProvider = { testBinding() },
                availabilityProvider = {
                    EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
                },
                autoApproveNonCredentialed = true,
            )
            val bgScope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + Dispatchers.Default)
            try {
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                coord.updateGate(open)
                coord.syncAndReconcile(api, "fp-mac", "dev-1", bgScope)
                kotlinx.coroutines.withTimeout(5_000L) { entered.await() }

                // First lock triggers IOException during reconciling persistence -> detached job MUST STILL cancel!
                failNextWrite = true
                val locked = if (appLock) open.copy(isAppUnlocked = false) else open.copy(isDeviceUnlocked = false)
                assertFailsWith<java.io.IOException> { coord.updateGate(locked) }
                assertEquals(1, faults)
                kotlinx.coroutines.withTimeout(2_000L) { stopped.await() }
                assertTrue(stopped.isCompleted, "detached auto job must cancel even when store.update throws")

                // Repeated lock call is idempotent and persists cleanly on retry.
                coord.updateGate(locked)
            } finally {
                release.complete(Unit)
                bgScope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
            }
        }
    }

    @Test
    fun auditN1ToN4RegressionsBannerPlusTlsPermDeniedEofStopIpv4MappedAndManualBatchLockCancel() = runBlocking {
        // N1: tcp_batch with BOTH grabBannerBytes > 0 AND probeTls = true still grabs plaintext banner (e.g. SSH).
        val sshServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val sshThread = Thread {
            repeat(2) {
                runCatching {
                    sshServer.accept().use { s ->
                        s.getOutputStream().write("SSH-2.0-BothBannerAndTls\r\n".toByteArray(Charsets.UTF_8))
                        s.getOutputStream().flush()
                        Thread.sleep(100)
                    }
                }
            }
        }.apply { isDaemon = true; start() }
        val n1Tracker = TrackingSocketFactory()
        try {
            val n1Res = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(sshServer.localPort)) }) })
                    put("grabBannerBytes", JsonPrimitive(128))
                    put("probeTls", JsonPrimitive(true))
                },
                binding = testBinding(factory = n1Tracker),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
            val row = n1Res["results"]!!.jsonArray[0].jsonObject
            assertEquals("open", row["status"]!!.jsonPrimitive.content)
            val banner = String(Base64.getDecoder().decode(row["bannerBase64"]!!.jsonPrimitive.content), Charsets.UTF_8)
            assertEquals("SSH-2.0-BothBannerAndTls\r\n", banner)
            assertEquals(0, n1Tracker.openSockets.get())
        } finally {
            sshServer.close()
            sshThread.join(1000)
        }

        // N2: connect-time SecurityException maps to perm_denied (NOT EDGE_VPN_LOCKDOWN) in both tcp and tcp_batch.
        val connectDeniedFactory = object : SocketFactory() {
            override fun createSocket(): Socket = object : Socket(Proxy.NO_PROXY) {
                override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                    throw SecurityException("Permission denied (missing ACCESS_LOCAL_NETWORK)")
                }
            }
            override fun createSocket(host: String?, port: Int): Socket = throw UnsupportedOperationException()
            override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket = throw UnsupportedOperationException()
            override fun createSocket(host: InetAddress?, port: Int): Socket = throw UnsupportedOperationException()
            override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket = throw UnsupportedOperationException()
        }
        val n2Tcp = EdgeNetPrimitives.executeNetTcp(
            targetHostPort = "127.0.0.1:22",
            params = JsonObject(emptyMap()),
            binding = testBinding(factory = connectDeniedFactory),
            policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
            deadlineMs = System.currentTimeMillis() + 5_000L,
        )
        assertFalse(n2Tcp["connected"]!!.jsonPrimitive.boolean)
        assertEquals("perm_denied", n2Tcp["status"]!!.jsonPrimitive.content)

        val n2Batch = EdgeNetPrimitives.executeTcpBatch(
            params = buildJsonObject {
                put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(22)) }) })
            },
            binding = testBinding(factory = connectDeniedFactory),
            policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
            deadlineMs = System.currentTimeMillis() + 5_000L,
        )
        assertEquals("perm_denied", n2Batch["results"]!!.jsonArray[0].jsonObject["status"]!!.jsonPrimitive.content)

        // N3: multi-step TCP exchange stops cleanly after step 1 receives EOF without crashing on step 2 write.
        val eofServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val eofThread = Thread {
            runCatching {
                eofServer.accept().use { s ->
                    s.getOutputStream().write("220 BYE\r\n".toByteArray(Charsets.UTF_8))
                    s.getOutputStream().flush()
                    s.shutdownOutput()
                    Thread.sleep(50)
                }
            }
        }.apply { isDaemon = true; start() }
        try {
            val n3Res = EdgeNetPrimitives.executeNetTcp(
                targetHostPort = "127.0.0.1:${eofServer.localPort}",
                params = buildJsonObject {
                    put(
                        "exchanges",
                        buildJsonArray {
                            add(buildJsonObject { put("readMaxBytes", JsonPrimitive(256)); put("readTimeoutMs", JsonPrimitive(1000)) })
                            add(buildJsonObject { put("sendBase64", JsonPrimitive(Base64.getEncoder().encodeToString("QUIT\r\n".toByteArray()))); put("readMaxBytes", JsonPrimitive(256)) })
                        },
                    )
                },
                binding = testBinding(),
                policy = EdgeSsrfGuard.Policy(testAllowLoopbackHosts = setOf("127.0.0.1")),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
            assertTrue(n3Res["connected"]!!.jsonPrimitive.boolean)
            val steps = n3Res["exchanges"]!!.jsonArray
            assertEquals(1, steps.size)
            assertTrue(steps[0].jsonObject["eof"]!!.jsonPrimitive.boolean)
        } finally {
            eofServer.close()
            eofThread.join(1000)
        }

        // N4: parseHostPortTarget rejects IPv4-mapped IPv6; UDP rejects Wi-Fi network address (.0) across ALL resolved IPs.
        for (mapped in listOf("[::ffff:192.168.1.1]:22", "[::ffff:7f00:1]:22")) {
            val e = assertFailsWith<EdgeException> { EdgeSsrfGuard.parseHostPortTarget(mapped) }
            assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, e.code)
        }
        assertTrue(EdgeSsrfGuard.isDirectedBroadcast("192.168.31.0", "192.168.31.42", 24))
        val multiIpBinding = object : EdgeNetworkBinding by testBinding() {
            override fun resolveAll(hostname: String): List<InetAddress> =
                listOf(InetAddress.getByName("192.168.31.10"), InetAddress.getByName("192.168.31.0"))
        }
        val udpNetErr = assertFailsWith<EdgeException> {
            EdgeNetPrimitives.executeNetUdp(
                targetHostPort = "dual.local:5353",
                params = buildJsonObject { put("payloadBase64", JsonPrimitive(Base64.getEncoder().encodeToString("hi".toByteArray()))) },
                binding = multiIpBinding,
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
        }
        assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, udpNetErr.code)

        // N4c: manually-approved mobile.net.tcp_batch MUST cancel immediately on lock/background with 0 leaked sockets (§2.2).
        val holdServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val accepted = CountDownLatch(1)
        val holdThread = Thread {
            runCatching {
                holdServer.accept().use { s ->
                    accepted.countDown()
                    s.getInputStream().read()
                }
            }
        }.apply { isDaemon = true; start() }
        val manualBatchTracker = TrackingSocketFactory()
        val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
        val batchParams = """{"targets":[{"ip":"127.0.0.1","port":${holdServer.localPort}}],"grabBannerBytes":64,"timeoutMs":2000}"""
        val batchDigest = EdgeCanonicalJson.sha256Hex(batchParams)
        val now = System.currentTimeMillis()
        val deadline = now + 60_000L
        val cancelResultLatch = CountDownLatch(1)
        val transport = FakeTransport({ req, _ ->
            val data = when (req.path) {
                "/edge/providers/register" ->
                    """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                "/edge/jobs/pending" -> """
                    {"snapshot":true,"cursor":1,"pairingEpoch":"pe-1","jobs":[{
                      "jobId":"manual-batch","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                      "capabilityId":"mobile.net.tcp_batch","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                      "executionState":"pending_approval","createdAt":$now,"deadlineAt":$deadline,"effectiveRisk":"scoped_read",
                      "credentialRef":"none","credentialVersion":"none","paramsDigest":"$batchDigest"}]}
                """.trimIndent()
                "/edge/jobs/manual-batch/approval" -> {
                    val escaped = batchParams.replace("\"", "\\\"")
                    """{"ok":true,"jobId":"manual-batch","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"manual-batch","approvalDigest":"ad-mb","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":$deadline,"networkEpoch":"net:wifi:v1a-test","canonicalParamsJson":"$escaped"}}"""
                }
                "/edge/jobs/manual-batch/result" -> {
                    cancelResultLatch.countDown()
                    """{"ok":true,"deliveryAcked":true,"jobId":"manual-batch","executionState":"failed"}"""
                }
                else -> """{"ok":true}"""
            }
            data.toByteArray() to httpResponse(req.url, 200)
        })
        val api = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), transport, token = "tok")
        val coord = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = { testBinding(factory = manualBatchTracker) },
            availabilityProvider = { EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) },
            testAllowLoopbackHosts = setOf("127.0.0.1"),
            autoApproveNonCredentialed = false,
        )
        val bgScope = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + Dispatchers.Default)
        try {
            coord.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            coord.syncAndReconcile(api, "fp-mac", "dev-1", bgScope)
            coord.approveJob("manual-batch", scope = bgScope)
            assertTrue(accepted.await(3, TimeUnit.SECONDS))
            coord.updateGate(EdgeGateState(enabled = true, isForeground = false, isDeviceUnlocked = false, isAppUnlocked = false))
            assertTrue(cancelResultLatch.await(3, TimeUnit.SECONDS), "manual tcp_batch must cancel and report failed on lock/background")
            assertEquals(0, manualBatchTracker.openSockets.get(), "manual tcp_batch must leak 0 sockets on lock/background")
        } finally {
            bgScope.coroutineContext[kotlinx.coroutines.Job]?.cancel()
            holdServer.close()
            holdThread.join(1000)
        }
    }

    /**
     * Redirects TCP connects for a chosen virtual IP (e.g. hotspot `192.168.43.20` or public `1.1.1.1`) to a local
     * loopback [ServerSocket] while preserving the reported peer `inetAddress` so `verifyPeer` succeeds deterministically.
     */
    private class RedirectingSocketFactory(
        private val targetIpToLocalPort: Map<String, Int>,
    ) : SocketFactory() {
        val createdCount = AtomicInteger(0)
        val dialedTargets = java.util.concurrent.CopyOnWriteArrayList<String>()

        override fun createSocket(): Socket {
            createdCount.incrementAndGet()
            return object : Socket(java.net.Proxy.NO_PROXY) {
                private var virtualPeer: InetAddress? = null
                private var virtualPort: Int = -1

                override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                    val isa = endpoint as java.net.InetSocketAddress
                    val ip = EdgeSsrfGuard.normalizeIp(isa.address)?.ip ?: isa.address.hostAddress.orEmpty()
                    dialedTargets.add("$ip:${isa.port}")
                    val localPort = targetIpToLocalPort[ip]
                    if (localPort != null) {
                        virtualPeer = isa.address
                        virtualPort = isa.port
                        super.connect(java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), localPort), timeout)
                    } else {
                        throw java.net.ConnectException("Connection refused: $ip:${isa.port}")
                    }
                }

                override fun getInetAddress(): InetAddress? = virtualPeer ?: super.getInetAddress()
                override fun getPort(): Int = if (virtualPort > 0) virtualPort else super.getPort()
            }
        }

        override fun createSocket(host: String?, port: Int): Socket = createSocket().apply {
            connect(java.net.InetSocketAddress(InetAddress.getByName(host), port), 2000)
        }
        override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
            createSocket(host, port)
        override fun createSocket(host: InetAddress?, port: Int): Socket = createSocket().apply {
            connect(java.net.InetSocketAddress(host, port), 2000)
        }
        override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
            createSocket(address, port)
    }

    @Test
    fun tcpBatchHotspotRoutingAndPublicEgressGatingCap32AndMixedIsolation() = runBlocking {
        val hotspotServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val publicServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val wifiServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val stopServers = AtomicBoolean(false)
        fun serveEcho(ss: ServerSocket, banner: String): Thread = Thread {
            while (!stopServers.get()) {
                val sock = runCatching { ss.accept() }.getOrNull() ?: break
                runCatching {
                    sock.use { s ->
                        s.getOutputStream().write(banner.toByteArray(Charsets.UTF_8))
                        s.getOutputStream().flush()
                    }
                }
            }
        }.apply { isDaemon = true; start() }

        val t1 = serveEcho(hotspotServer, "HOTSPOT-OK\r\n")
        val t2 = serveEcho(publicServer, "PUBLIC-OK\r\n")
        val t3 = serveEcho(wifiServer, "WIFI-OK\r\n")

        try {
            // 1) Hotspot-only (no Wi-Fi): routes hotspot downstream client through hotspotSocketFactory;
            // blocks own hotspot gateway IP, broadcast, network, out-of-subnet private, SSRF, and public (when OFF).
            val hotspotFactory = RedirectingSocketFactory(mapOf("192.168.43.20" to hotspotServer.localPort))
            val defaultFactory = RedirectingSocketFactory(mapOf("1.1.1.1" to publicServer.localPort))
            val hotspotInfo = EdgeHotspotInfo(
                available = true,
                interfaceName = "ap0",
                ipv4 = "192.168.43.1",
                prefixLength = 24,
                cidr = "192.168.43.0/24",
            )
            val hotspotOnlyBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:cellular:hs-1"
                override val socketFactory: SocketFactory = defaultFactory
                override val wifiSocketFactory: SocketFactory? = null
                override val hotspotSocketFactory: SocketFactory = hotspotFactory
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = true
                override fun isHotspotLost(): Boolean = false
                override fun wifiInfo(): EdgeWifiInfo? = null
                override fun hotspotInfo(): EdgeHotspotInfo = hotspotInfo
                override fun localInterfaceIps(): Set<String> = emptySet() // Even without explicit localIps, hotspot.ipv4 is auto-blocked!
                override fun observeNetPath(): JsonObject = buildJsonObject {}
            }

            val hsRes = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put(
                        "targets",
                        buildJsonArray {
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.20")); put("port", JsonPrimitive(8080)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.1")); put("port", JsonPrimitive(80)) })   // own gateway
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.255")); put("port", JsonPrimitive(80)) }) // broadcast
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.0")); put("port", JsonPrimitive(80)) })   // network
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.1.10")); put("port", JsonPrimitive(80)) })   // out of subnet
                            add(buildJsonObject { put("ip", JsonPrimitive("100.64.0.1")); put("port", JsonPrimitive(80)) })     // CGNAT
                            add(buildJsonObject { put("ip", JsonPrimitive("198.18.0.1")); put("port", JsonPrimitive(80)) })     // Fake-IP
                            add(buildJsonObject { put("ip", JsonPrimitive("169.254.169.254")); put("port", JsonPrimitive(80)) }) // IMDS
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.20")); put("port", JsonPrimitive(4713)) }) // control port
                            add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) })       // public while OFF
                        },
                    )
                    put("grabBannerBytes", JsonPrimitive(64))
                },
                binding = hotspotOnlyBinding,
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 10_000L,
                allowPublicTargets = false,
            )
            assertEquals("192.168.43.0/24", hsRes["wifiCidr"]!!.jsonPrimitive.content)
            val hsRows = hsRes["results"]!!.jsonArray
            assertEquals("open", hsRows[0].jsonObject["status"]!!.jsonPrimitive.content)
            for (i in 1 until hsRows.size) {
                assertEquals("blocked", hsRows[i].jsonObject["status"]!!.jsonPrimitive.content, "row $i must be blocked")
            }
            assertEquals(1, hotspotFactory.createdCount.get(), "only the single valid hotspot target may dial hotspotSocketFactory")
            assertEquals(0, defaultFactory.createdCount.get(), "default/cellular factory must not be touched")

            // 2) Cellular-only (no Wi-Fi, no Hotspot):
            val cellDefaultFactory = RedirectingSocketFactory(mapOf("1.1.1.1" to publicServer.localPort))
            val cellularOnlyBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:cellular:only-1"
                override val socketFactory: SocketFactory = cellDefaultFactory
                override val wifiSocketFactory: SocketFactory? = null
                override val hotspotSocketFactory: SocketFactory? = null
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = true
                override fun isHotspotLost(): Boolean = true
                override fun wifiInfo(): EdgeWifiInfo? = null
                override fun hotspotInfo(): EdgeHotspotInfo? = null
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath(): JsonObject = buildJsonObject {}
            }

            // 2a) Switch OFF -> EDGE_WIFI_UNAVAILABLE
            val offErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) }) })
                    },
                    binding = cellularOnlyBinding,
                    policy = EdgeSsrfGuard.Policy(),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    allowPublicTargets = false,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, offErr.code)

            // 2b) Switch ON + private-only without LAN -> EDGE_WIFI_UNAVAILABLE
            val privOnlyErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("192.168.1.10")); put("port", JsonPrimitive(80)) }) })
                    },
                    binding = cellularOnlyBinding,
                    policy = EdgeSsrfGuard.Policy(),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    allowPublicTargets = true,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_WIFI_UNAVAILABLE, privOnlyErr.code)

            // 2c) Switch ON + 33 public targets (>32 cap) -> EDGE_BAD_REQUEST
            val tooManyPubErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put(
                            "targets",
                            buildJsonArray {
                                repeat(33) { idx ->
                                    add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(8000 + idx)) })
                                }
                            },
                        )
                    },
                    binding = cellularOnlyBinding,
                    policy = EdgeSsrfGuard.Policy(),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    allowPublicTargets = true,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_BAD_REQUEST, tooManyPubErr.code)
            assertEquals(0, cellDefaultFactory.createdCount.get())

            // 2d) Switch ON + mixed private + SSRF + public on cellular -> private/SSRF blocked (0 sockets), public dials via default factory!
            val mixedRes = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put(
                        "targets",
                        buildJsonArray {
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.1.10")); put("port", JsonPrimitive(80)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("10.0.0.5")); put("port", JsonPrimitive(22)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("100.64.0.1")); put("port", JsonPrimitive(80)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("198.18.0.1")); put("port", JsonPrimitive(80)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("169.254.169.254")); put("port", JsonPrimitive(80)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("127.0.0.1")); put("port", JsonPrimitive(80)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(4713)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) })
                        },
                    )
                },
                binding = cellularOnlyBinding,
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 10_000L,
                allowPublicTargets = true,
            )
            assertEquals("public", mixedRes["wifiCidr"]!!.jsonPrimitive.content)
            val mixedRows = mixedRes["results"]!!.jsonArray
            for (i in 0..6) {
                assertEquals("blocked", mixedRows[i].jsonObject["status"]!!.jsonPrimitive.content, "mixed row $i must be blocked")
            }
            assertEquals("open", mixedRows[7].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals(1, cellDefaultFactory.createdCount.get())

            // 3) Dual Wi-Fi + Hotspot + Public ON routes each target to its exact matching SocketFactory!
            val dualWifiFactory = RedirectingSocketFactory(mapOf("192.168.31.20" to wifiServer.localPort))
            val dualHotspotFactory = RedirectingSocketFactory(mapOf("192.168.43.20" to hotspotServer.localPort))
            val dualDefaultFactory = RedirectingSocketFactory(mapOf("1.1.1.1" to publicServer.localPort))
            val dualBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:wifi:dual-1"
                override val socketFactory: SocketFactory = dualDefaultFactory
                override val wifiSocketFactory: SocketFactory = dualWifiFactory
                override val hotspotSocketFactory: SocketFactory = dualHotspotFactory
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = false
                override fun isHotspotLost(): Boolean = false
                override fun wifiInfo(): EdgeWifiInfo = EdgeWifiInfo(
                    available = true,
                    interfaceName = "wlan0",
                    ipv4 = "192.168.31.42",
                    prefixLength = 24,
                    cidr = "192.168.31.0/24",
                    ipv6 = emptyList(),
                    gateway = "192.168.31.1",
                    dnsServers = listOf("192.168.31.1"),
                    vpnActive = false,
                    vpnLockdown = false,
                )
                override fun hotspotInfo(): EdgeHotspotInfo = hotspotInfo
                override fun localInterfaceIps(): Set<String> = setOf("192.168.31.42", "192.168.43.1")
                override fun observeNetPath(): JsonObject = buildJsonObject {}
            }
            val dualRes = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put(
                        "targets",
                        buildJsonArray {
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.31.20")); put("port", JsonPrimitive(22)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.20")); put("port", JsonPrimitive(8080)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) })
                        },
                    )
                },
                binding = dualBinding,
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 10_000L,
                allowPublicTargets = true,
            )
            val dualRows = dualRes["results"]!!.jsonArray
            assertEquals("open", dualRows[0].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals("open", dualRows[1].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals("open", dualRows[2].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals(listOf("192.168.31.20:22"), dualWifiFactory.dialedTargets.toList())
            assertEquals(listOf("192.168.43.20:8080"), dualHotspotFactory.dialedTargets.toList())
            assertEquals(listOf("1.1.1.1:443"), dualDefaultFactory.dialedTargets.toList())
        } finally {
            stopServers.set(true)
            hotspotServer.close()
            publicServer.close()
            wifiServer.close()
            t1.join(1000)
            t2.join(1000)
            t3.join(1000)
        }
    }

    @Test
    fun dnsSystemFallbackWithoutWifiFiltersForbiddenAndHotspotPrimitivesRouteCorrectly() = runBlocking {
        // Minimal TCP DNS responder returning A = 93.184.216.34
        val dnsTcpServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val dnsThread = Thread {
            runCatching {
                dnsTcpServer.accept().use { sock ->
                    val inp = sock.getInputStream()
                    val lenHi = inp.read()
                    val lenLo = inp.read()
                    val qLen = (lenHi shl 8) or lenLo
                    val q = ByteArray(qLen)
                    var pos = 0
                    while (pos < qLen) {
                        val n = inp.read(q, pos, qLen - pos)
                        if (n < 0) break
                        pos += n
                    }
                    val resp = ByteArray(qLen + 16)
                    System.arraycopy(q, 0, resp, 0, qLen)
                    resp[2] = 0x81.toByte()
                    resp[3] = 0x80.toByte()
                    resp[6] = 0x00
                    resp[7] = 0x01
                    val off = qLen
                    resp[off] = 0xC0.toByte(); resp[off + 1] = 0x0C
                    resp[off + 2] = 0x00; resp[off + 3] = 0x01
                    resp[off + 4] = 0x00; resp[off + 5] = 0x01
                    resp[off + 6] = 0x00; resp[off + 7] = 0x00; resp[off + 8] = 0x00; resp[off + 9] = 0x3C
                    resp[off + 10] = 0x00; resp[off + 11] = 0x04
                    resp[off + 12] = 93; resp[off + 13] = 184.toByte(); resp[off + 14] = 216.toByte(); resp[off + 15] = 34
                    val framed = ByteArray(2 + resp.size)
                    framed[0] = ((resp.size ushr 8) and 0xFF).toByte()
                    framed[1] = (resp.size and 0xFF).toByte()
                    System.arraycopy(resp, 0, framed, 2, resp.size)
                    sock.getOutputStream().write(framed)
                    sock.getOutputStream().flush()
                }
            }
        }.apply { isDaemon = true; start() }

        val hotspotTcpServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val hsThread = Thread {
            runCatching {
                hotspotTcpServer.accept().use { sock ->
                    sock.getOutputStream().write("HELLO-HS".toByteArray())
                    sock.getOutputStream().flush()
                }
            }
        }.apply { isDaemon = true; start() }

        try {
            val defaultFactory = RedirectingSocketFactory(mapOf("8.8.8.8" to dnsTcpServer.localPort))
            val hotspotFactory = RedirectingSocketFactory(mapOf("192.168.43.20" to hotspotTcpServer.localPort))
            val hotspotUdpCount = AtomicInteger(0)
            val cellularHotspotBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:cellular:dns-hs"
                override val socketFactory: SocketFactory = defaultFactory
                override val wifiSocketFactory: SocketFactory? = null
                override val hotspotSocketFactory: SocketFactory = hotspotFactory
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = true
                override fun isHotspotLost(): Boolean = false
                override fun wifiInfo(): EdgeWifiInfo? = null
                override fun hotspotInfo(): EdgeHotspotInfo = EdgeHotspotInfo(
                    available = true,
                    interfaceName = "ap0",
                    ipv4 = "192.168.43.1",
                    prefixLength = 24,
                    cidr = "192.168.43.0/24",
                )
                override fun createHotspotDatagramSocket(family: Int): DatagramSocket {
                    hotspotUdpCount.incrementAndGet()
                    return DatagramSocket()
                }
                override fun systemDnsServers(): List<String> = listOf(
                    "127.0.0.1",
                    "::1",
                    "169.254.169.254",
                    "100.100.100.200",
                    "100.64.0.1",
                    "198.18.0.2",
                    "fe80::1",
                    "192.168.43.1",   // own hotspot gateway
                    "192.168.43.255", // hotspot broadcast
                    "10.0.0.53",      // unroutable private without Wi-Fi
                    "8.8.8.8",        // first valid public system DNS
                )
                override fun localInterfaceIps(): Set<String> = setOf("192.168.43.1")
                override fun observeNetPath(): JsonObject = buildJsonObject {}
            }

            // 1) DNS omitted server on cellular+hotspot filters forbidden/CGNAT/Fake-IP/self/unroutable DNS and selects 8.8.8.8!
            val dnsRes = EdgeNetPrimitives.executeNetDns(
                params = buildJsonObject {
                    put("name", JsonPrimitive("example.com"))
                    put("recordTypes", buildJsonArray { add(JsonPrimitive("A")) })
                    put("transport", JsonPrimitive("tcp"))
                },
                binding = cellularHotspotBinding,
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                deadlineMs = System.currentTimeMillis() + 5_000L,
                dnsPort = dnsTcpServer.localPort,
            )
            assertEquals("8.8.8.8", dnsRes["server"]!!.jsonPrimitive.content)
            assertEquals("93.184.216.34", dnsRes["queries"]!!.jsonArray[0].jsonObject["answers"]!!.jsonArray[0].jsonObject["value"]!!.jsonPrimitive.content)

            // 2) System DNS containing ONLY forbidden/CGNAT/Fake-IP -> EDGE_BAD_REQUEST
            val forbiddenOnlyBinding = object : EdgeNetworkBinding by cellularHotspotBinding {
                override fun systemDnsServers(): List<String> = listOf("127.0.0.1", "169.254.169.254", "100.64.0.1", "198.18.0.2")
            }
            val noDnsErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeNetDns(
                    params = buildJsonObject { put("name", JsonPrimitive("example.com")) },
                    binding = forbiddenOnlyBinding,
                    policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_BAD_REQUEST, noDnsErr.code)

            // 3) mobile.net.tcp on hotspot downstream IP routes via hotspotSocketFactory; own gateway & broadcast blocked!
            val tcpRes = EdgeNetPrimitives.executeNetTcp(
                targetHostPort = "192.168.43.20:8080",
                params = buildJsonObject {
                    put("exchanges", buildJsonArray { add(buildJsonObject { put("readMaxBytes", JsonPrimitive(64)) }) })
                },
                binding = cellularHotspotBinding,
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
            assertTrue(tcpRes["connected"]!!.jsonPrimitive.boolean)
            assertEquals(listOf("192.168.43.20:8080"), hotspotFactory.dialedTargets.toList())

            val gwTcpErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeNetTcp(
                    targetHostPort = "192.168.43.1:80",
                    params = buildJsonObject {},
                    binding = cellularHotspotBinding,
                    policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, gwTcpErr.code)

            val bcastUdpErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeNetUdp(
                    targetHostPort = "192.168.43.255:5353",
                    params = buildJsonObject { put("payloadBase64", JsonPrimitive(Base64.getEncoder().encodeToString("hi".toByteArray()))) },
                    binding = cellularHotspotBinding,
                    policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_SSRF_BLOCKED, bcastUdpErr.code)
            assertEquals(0, hotspotUdpCount.get())
        } finally {
            dnsTcpServer.close()
            hotspotTcpServer.close()
            dnsThread.join(1000)
            hsThread.join(1000)
        }
    }

    @Test
    fun audit8535And8536RegressionsHotspotLiteralDiagHttpLockdownAndPublicBatchEpochRevocation() = runBlocking {
        // 1) Pure hotspot (resolveAll = []) literal IP for executeNetDiag & executeNetHttp MUST skip DNS and dial hotspotSocketFactory (#8535 ①, #8536 ③)
        val httpServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val httpRunning = AtomicBoolean(true)
        val httpThread = Thread {
            while (httpRunning.get()) {
                val s = runCatching { httpServer.accept() }.getOrNull() ?: break
                Thread {
                    runCatching {
                        s.use { sock ->
                            val buf = ByteArray(1024)
                            sock.soTimeout = 500
                            runCatching { sock.getInputStream().read(buf) }
                            val resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
                            sock.getOutputStream().write(resp.toByteArray(Charsets.UTF_8))
                            sock.getOutputStream().flush()
                        }
                    }
                }.apply { isDaemon = true; start() }
            }
        }.apply { isDaemon = true; start() }

        try {
            val hsFactory = RedirectingSocketFactory(mapOf("192.168.43.20" to httpServer.localPort))
            val defaultFactory = RedirectingSocketFactory(mapOf("1.1.1.1" to httpServer.localPort, "8.8.8.8" to httpServer.localPort))
            val dnsCalled = AtomicInteger(0)
            val pureHotspotBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:hotspot:pure-1"
                override val socketFactory: SocketFactory = defaultFactory
                override val wifiSocketFactory: SocketFactory? = null
                override val hotspotSocketFactory: SocketFactory = hsFactory
                override fun resolveAll(hostname: String): List<InetAddress> {
                    dnsCalled.incrementAndGet()
                    return emptyList()
                }
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = true
                override fun isHotspotLost(): Boolean = false
                override fun networkTransport(): String = "hotspot"
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath(): JsonObject = buildJsonObject {}
                override fun hotspotInfo(): EdgeHotspotInfo = EdgeHotspotInfo(
                    available = true,
                    interfaceName = "ap0",
                    ipv4 = "192.168.43.1",
                    prefixLength = 24,
                    cidr = "192.168.43.0/24",
                )
            }

            val diagRes = EdgeFieldTransport.executeNetDiag(
                targetOrigin = "http://192.168.43.20:${httpServer.localPort}",
                binding = pureHotspotBinding,
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true, allowHttp = true),
                timeoutMs = 2_000,
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
            assertEquals("192.168.43.20", diagRes.connectedIp)
            assertEquals(0, dnsCalled.get(), "literal IP diag on pure hotspot must not depend on upstream DNS")
            assertEquals(1, hsFactory.createdCount.get())

            val httpRes = EdgeFieldTransport.executeNetHttp(
                targetOrigin = "http://192.168.43.20:${httpServer.localPort}",
                method = "GET",
                relativePath = "/health",
                headers = emptyMap(),
                body = null,
                binding = pureHotspotBinding,
                policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true, allowHttp = true),
                expectedTlsIdentity = null,
                credentialRef = "none",
                expectedCredentialVersion = "none",
                authScheme = null,
                credentialProvider = null,
                maxRequestBytes = 4096,
                maxResponseBytes = 4096,
                timeoutMs = 2_000,
                deadlineMs = System.currentTimeMillis() + 5_000L,
            )
            assertEquals(200, httpRes.status)
            assertEquals("OK", httpRes.body)
            assertEquals(0, dnsCalled.get(), "literal IP http on pure hotspot must not depend on upstream DNS")
            assertEquals(0, defaultFactory.createdCount.get())

            // 2) VPN lockdown + active hotspot + allowPublicTargets=true MUST still block public 1.1.1.1:443 (#8535 ④, #8536 ②)
            val lockedPublicFactory = RedirectingSocketFactory(mapOf("1.1.1.1" to httpServer.localPort))
            val lockedHotspotFactory = RedirectingSocketFactory(mapOf("192.168.43.20" to httpServer.localPort))
            val lockedHotspotBinding = object : EdgeNetworkBinding by pureHotspotBinding {
                override val socketFactory: SocketFactory = lockedPublicFactory
                override val hotspotSocketFactory: SocketFactory = lockedHotspotFactory
                override fun isVpnLockdown(): Boolean = true
            }
            val lockErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) }) })
                    },
                    binding = lockedHotspotBinding,
                    policy = EdgeSsrfGuard.Policy(),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    allowPublicTargets = true,
                )
            }
            assertEquals(EdgeErrorCode.EDGE_VPN_LOCKDOWN, lockErr.code)
            assertEquals(0, lockedPublicFactory.createdCount.get(), "public target must NEVER dial under VPN lockdown even with active hotspot")

            // Pure hotspot-only target still works even if VPN lockdown is observed on upstream network
            val hsUnderLockRes = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.20")); put("port", JsonPrimitive(httpServer.localPort)) }) })
                },
                binding = lockedHotspotBinding,
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 5_000L,
                allowPublicTargets = true,
            )
            assertEquals("open", hsUnderLockRes["results"]!!.jsonArray[0].jsonObject["status"]!!.jsonPrimitive.content)

            // 3) Public tcp_batch revocation + OFF->ON epoch bounce stops queued public dials and spares private LAN (#8536 ①)
            val publicAllowed = AtomicBoolean(true)
            val publicEpoch = java.util.concurrent.atomic.AtomicLong(1L)
            val publicConnects = AtomicInteger(0)
            val revocationCancelables = java.util.concurrent.CopyOnWriteArrayList<() -> Unit>()
            val bounceFactory = object : SocketFactory() {
                override fun createSocket(): Socket = object : Socket(Proxy.NO_PROXY) {
                    private var peer: InetSocketAddress? = null
                    override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                        val isa = endpoint as InetSocketAddress
                        peer = isa
                        publicConnects.incrementAndGet()
                        // Simulate user flipping OFF -> ON during the 1st dial: epoch advances 1 -> 2 -> 3!
                        publicAllowed.set(false)
                        publicEpoch.incrementAndGet()
                        revocationCancelables.forEach { runCatching { it() } }
                        publicAllowed.set(true)
                        publicEpoch.incrementAndGet()
                        super.connect(InetSocketAddress(InetAddress.getByName("127.0.0.1"), httpServer.localPort), timeout)
                    }
                    override fun getInetAddress(): InetAddress? = peer?.address
                    override fun getPort(): Int = peer?.port ?: -1
                }
                override fun createSocket(h: String?, p: Int): Socket = error("unused")
                override fun createSocket(h: String?, p: Int, lh: InetAddress?, lp: Int): Socket = error("unused")
                override fun createSocket(h: InetAddress?, p: Int): Socket = error("unused")
                override fun createSocket(a: InetAddress?, p: Int, la: InetAddress?, lp: Int): Socket = error("unused")
            }
            val revCellBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:cellular:rev-1"
                override val socketFactory: SocketFactory = bounceFactory
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = true
                override fun isHotspotLost(): Boolean = true
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath(): JsonObject = buildJsonObject {}
            }
            val batchEpoch = publicEpoch.get()
            val revErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put(
                            "targets",
                            buildJsonArray {
                                add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) })
                                add(buildJsonObject { put("ip", JsonPrimitive("8.8.8.8")); put("port", JsonPrimitive(443)) })
                            },
                        )
                        put("concurrency", JsonPrimitive(1))
                    },
                    binding = revCellBinding,
                    policy = EdgeSsrfGuard.Policy(),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    allowPublicTargets = true,
                    publicEgressAuthorized = { publicAllowed.get() && publicEpoch.get() == batchEpoch },
                    registerPublicEgressCancelable = { c ->
                        revocationCancelables.add(c)
                        val unreg: () -> Unit = { revocationCancelables.remove(c) }
                        unreg
                    },
                )
            }
            assertEquals(EdgeErrorCode.EDGE_DENIED, revErr.code)
            assertEquals(1, publicConnects.get(), "OFF->ON epoch bounce must NEVER allow queued 2nd public target to dial")

            // 3b) Mixed hotspot + public batch: toggling OFF revokes public targets without harming hotspot LAN targets!
            val mixedPublicAllowed = AtomicBoolean(true)
            val mixedPublicEpoch = java.util.concurrent.atomic.AtomicLong(10L)
            val mixedPublicConnects = AtomicInteger(0)
            val mixedHotspotFactory = RedirectingSocketFactory(mapOf("192.168.43.20" to httpServer.localPort))
            val mixedPublicFactory = object : SocketFactory() {
                override fun createSocket(): Socket = object : Socket(Proxy.NO_PROXY) {
                    private var peer: InetSocketAddress? = null
                    override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                        peer = endpoint as InetSocketAddress
                        mixedPublicConnects.incrementAndGet()
                        mixedPublicAllowed.set(false)
                        mixedPublicEpoch.incrementAndGet()
                        super.connect(InetSocketAddress(InetAddress.getByName("127.0.0.1"), httpServer.localPort), timeout)
                    }
                    override fun getInetAddress(): InetAddress? = peer?.address
                    override fun getPort(): Int = peer?.port ?: -1
                }
                override fun createSocket(h: String?, p: Int): Socket = error("unused")
                override fun createSocket(h: String?, p: Int, lh: InetAddress?, lp: Int): Socket = error("unused")
                override fun createSocket(h: InetAddress?, p: Int): Socket = error("unused")
                override fun createSocket(a: InetAddress?, p: Int, la: InetAddress?, lp: Int): Socket = error("unused")
            }
            val mixedBinding = object : EdgeNetworkBinding by pureHotspotBinding {
                override val socketFactory: SocketFactory = mixedPublicFactory
                override val hotspotSocketFactory: SocketFactory = mixedHotspotFactory
            }
            val mixedEpoch = mixedPublicEpoch.get()
            val mixedRes = EdgeNetPrimitives.executeTcpBatch(
                params = buildJsonObject {
                    put(
                        "targets",
                        buildJsonArray {
                            add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("8.8.8.8")); put("port", JsonPrimitive(443)) })
                            add(buildJsonObject { put("ip", JsonPrimitive("192.168.43.20")); put("port", JsonPrimitive(httpServer.localPort)) })
                        },
                    )
                    put("concurrency", JsonPrimitive(1))
                },
                binding = mixedBinding,
                policy = EdgeSsrfGuard.Policy(),
                deadlineMs = System.currentTimeMillis() + 5_000L,
                allowPublicTargets = true,
                publicEgressAuthorized = { mixedPublicAllowed.get() && mixedPublicEpoch.get() == mixedEpoch },
            )
            assertEquals(1, mixedPublicConnects.get(), "queued 2nd public target must not dial after OFF")
            val mRows = mixedRes["results"]!!.jsonArray
            assertEquals("blocked", mRows[0].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals("blocked", mRows[1].jsonObject["status"]!!.jsonPrimitive.content)
            assertEquals("open", mRows[2].jsonObject["status"]!!.jsonPrimitive.content, "private hotspot target must succeed unharmed")

            // 3c) Banner -> TLS reconnect revocation window (#8543): OFF fired during fresh reconnect socket creation MUST block 2nd connect!
            val tlsRevAllowed = AtomicBoolean(true)
            val tlsRevCreated = AtomicInteger(0)
            val tlsRevDialed = AtomicInteger(0)
            var tlsRevCancel: (() -> Unit)? = null
            val tlsRevFactory = object : SocketFactory() {
                override fun createSocket(): Socket {
                    val s = object : Socket(Proxy.NO_PROXY) {
                        var peer: InetSocketAddress? = null
                        var shut = false
                        override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                            if (shut) throw java.io.IOException("closed")
                            peer = endpoint as InetSocketAddress
                            tlsRevDialed.incrementAndGet()
                        }
                        override fun getInetAddress(): InetAddress? = peer?.address
                        override fun getPort(): Int = peer?.port ?: -1
                        override fun isConnected() = peer != null
                        override fun isClosed() = shut
                        override fun setSoTimeout(timeout: Int) {}
                        override fun getInputStream() = java.io.ByteArrayInputStream(byteArrayOf(72))
                        override fun close() { shut = true }
                    }
                    if (tlsRevCreated.incrementAndGet() == 2) {
                        tlsRevAllowed.set(false)
                        tlsRevCancel?.invoke()
                    }
                    return s
                }
                override fun createSocket(h: String?, p: Int): Socket = error("unused")
                override fun createSocket(h: String?, p: Int, lh: InetAddress?, lp: Int): Socket = error("unused")
                override fun createSocket(h: InetAddress?, p: Int): Socket = error("unused")
                override fun createSocket(a: InetAddress?, p: Int, la: InetAddress?, lp: Int): Socket = error("unused")
            }
            val tlsRevBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:cellular:tls-rev"
                override val socketFactory: SocketFactory = tlsRevFactory
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun isWifiLost(): Boolean = true
                override fun isHotspotLost(): Boolean = true
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath(): JsonObject = buildJsonObject {}
            }
            val tlsRevErr = assertFailsWith<EdgeException> {
                EdgeNetPrimitives.executeTcpBatch(
                    params = buildJsonObject {
                        put("targets", buildJsonArray { add(buildJsonObject { put("ip", JsonPrimitive("1.1.1.1")); put("port", JsonPrimitive(443)) }) })
                        put("grabBannerBytes", JsonPrimitive(1))
                        put("probeTls", JsonPrimitive(true))
                    },
                    binding = tlsRevBinding,
                    policy = EdgeSsrfGuard.Policy(localInterfaceIps = emptySet()),
                    deadlineMs = System.currentTimeMillis() + 5_000L,
                    allowPublicTargets = true,
                    publicEgressAuthorized = { tlsRevAllowed.get() },
                    registerPublicEgressCancelable = { c ->
                        tlsRevCancel = c
                        val unreg: () -> Unit = { tlsRevCancel = null }
                        unreg
                    },
                )
            }
            assertEquals(EdgeErrorCode.EDGE_DENIED, tlsRevErr.code)
            assertEquals(1, tlsRevDialed.get(), "TLS reconnect after banner must not dial once public permission is revoked")
        } finally {
            httpRunning.set(false)
            httpServer.close()
            httpThread.join(1000)
        }
    }
}
