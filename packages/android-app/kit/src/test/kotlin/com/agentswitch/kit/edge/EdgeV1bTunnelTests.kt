package com.agentswitch.kit.edge

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.EndpointProviding
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.PinnedSessionTransport
import com.agentswitch.kit.support.KitJson
import java.io.ByteArrayOutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketAddress
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import javax.net.SocketFactory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonPrimitive
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import okio.ByteString
import okio.ByteString.Companion.toByteString

/**
 * Exhaustive Rev 5 audit test suite for Android Edge Tools v1b (`Edge-v1b-Contract-7846.md` §4.4):
 * - 9-byte Big-Endian binary mux codec & malformed frame rejection
 * - SSE non-disclosure & WS header-only `attachToken`
 * - Default-OFF explicit foreground approval, deny, timeout, Stop, max-2 cap, zero persistence
 * - Live TCP streams (IPv4/IPv6/domain via physical Wi-Fi RFC 1035 DNS), FIN half-close, RST, 64KB window
 *   backpressure (>256KB both directions), WINDOW overflow/zero, DATA over credit, 16-stream cap & non-reusable StreamId
 * - Independent phone-side Hard ACL & DNS rebinding defense (zero getaddrinfo fallback)
 * - Sleep-inclusive monotonic clock (`bootMonoMs`), simultaneous wall-clock rewind + wake ahead of timers in BOTH
 *   `pending_approval` and `active` states, untrusted clock fail-closed (`throws`/`< 0`/backwards), idle reset ONLY on
 *   `OPEN`/`DATA`, 25s dead-man `PONG` timeout, lock/background/network A->B->A revocation, concurrent `close()`, and
 *   0 leaked sockets/timers.
 */
class EdgeV1bTunnelTests {

    // =========================================================================
    // 1. Binary Multiplexer Codec & Path Validation
    // =========================================================================

    @Test
    fun codecRoundTripAllFrameTypesAndExactNineByteHeader() {
        val openBytes = EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("192.168.31.10", 22, "ipv4"))
        assertEquals(0x01, openBytes[0].toInt() and 0xFF)
        assertEquals(0x01, openBytes[1].toInt() and 0xFF)
        assertEquals(1, ((openBytes[2].toInt() and 0xFF) shl 24) or ((openBytes[3].toInt() and 0xFF) shl 16) or ((openBytes[4].toInt() and 0xFF) shl 8) or (openBytes[5].toInt() and 0xFF))
        val openDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(openBytes))
        val openFrame = assertIs<EdgeTunnelCodec.Frame.Open>(openDec.frame)
        assertEquals(1L, openFrame.streamId)
        assertEquals("192.168.31.10", openFrame.payload.host)
        assertEquals(22, openFrame.payload.port)
        assertEquals("ipv4", openFrame.payload.hostType)

        val okDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodeOpenOk(2L, "192.168.31.10", 22)))
        assertEquals(EdgeTunnelOpenOkPayload("192.168.31.10", 22), assertIs<EdgeTunnelCodec.Frame.OpenOk>(okDec.frame).payload)

        val errDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodeOpenErr(3L, EdgeTunnelOpenErrorCode.ACL_DENIED)))
        assertEquals("acl_denied", assertIs<EdgeTunnelCodec.Frame.OpenErr>(errDec.frame).payload.code)

        val payload32k = ByteArray(EdgeTunnelCodec.MAX_DATA_PAYLOAD) { (it and 0xFF).toByte() }
        val dataDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodeData(0xFFFF_FFFFL, payload32k)))
        val dataFrame = assertIs<EdgeTunnelCodec.Frame.Data>(dataDec.frame)
        assertEquals(0xFFFF_FFFFL, dataFrame.streamId)
        assertContentEquals(payload32k, dataFrame.data)

        val winDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodeWindow(4L, 16_384L)))
        assertEquals(16_384L, assertIs<EdgeTunnelCodec.Frame.Window>(winDec.frame).delta)

        val finDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodeFin(5L)))
        assertEquals(5L, assertIs<EdgeTunnelCodec.Frame.Fin>(finDec.frame).streamId)

        val pingDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodePing(0x0102030405060708L)))
        assertEquals(0x0102030405060708L, assertIs<EdgeTunnelCodec.Frame.Ping>(pingDec.frame).nonce)

        val pongDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodePong(0x1122334455667788L)))
        assertEquals(0x1122334455667788L, assertIs<EdgeTunnelCodec.Frame.Pong>(pongDec.frame).nonce)

        for (r in EdgeTunnelRstReason.entries) {
            val rstDec = assertIs<EdgeTunnelCodec.DecodeResult.Ok>(EdgeTunnelCodec.decode(EdgeTunnelCodec.encodeRst(6L, r)))
            assertEquals(r, assertIs<EdgeTunnelCodec.Frame.Rst>(rstDec.frame).reason)
        }
    }

    @Test
    fun codecRejectsUnknownVersionOversizedAndMalformedFrames() {
        // Too short
        assertIs<EdgeTunnelCodec.DecodeResult.TunnelProtocolError>(EdgeTunnelCodec.decode(ByteArray(8)))

        // Unknown version -> 1002
        val badVer = EdgeTunnelCodec.encodeFin(1L).also { it[0] = 0x02 }
        val verErr = assertIs<EdgeTunnelCodec.DecodeResult.TunnelProtocolError>(EdgeTunnelCodec.decode(badVer))
        assertEquals(EdgeTunnelCodec.WS_CLOSE_PROTOCOL_ERROR, verErr.closeCode)

        // DATA > 32768 -> StreamProtocolError
        val oversizedData = EdgeTunnelCodec.encodeRaw(EdgeTunnelCodec.TYPE_DATA, 7L, ByteArray(32_769))
        val dataErr = assertIs<EdgeTunnelCodec.DecodeResult.StreamProtocolError>(EdgeTunnelCodec.decode(oversizedData))
        assertEquals(7L, dataErr.streamId)

        // PING with streamId != 0 -> TunnelProtocolError
        val badPing = EdgeTunnelCodec.encodeRaw(EdgeTunnelCodec.TYPE_PING, 1L, ByteArray(8))
        assertIs<EdgeTunnelCodec.DecodeResult.TunnelProtocolError>(EdgeTunnelCodec.decode(badPing))

        // WINDOW with 3 bytes -> StreamProtocolError
        val badWin = EdgeTunnelCodec.encodeRaw(EdgeTunnelCodec.TYPE_WINDOW, 2L, ByteArray(3))
        assertIs<EdgeTunnelCodec.DecodeResult.StreamProtocolError>(EdgeTunnelCodec.decode(badWin))

        // FIN with payload -> StreamProtocolError
        val badFin = EdgeTunnelCodec.encodeRaw(EdgeTunnelCodec.TYPE_FIN, 3L, byteArrayOf(1))
        assertIs<EdgeTunnelCodec.DecodeResult.StreamProtocolError>(EdgeTunnelCodec.decode(badFin))

        // RST with invalid reason -> StreamProtocolError
        val badRst = EdgeTunnelCodec.encodeRaw(EdgeTunnelCodec.TYPE_RST, 4L, byteArrayOf(0x7F))
        assertIs<EdgeTunnelCodec.DecodeResult.StreamProtocolError>(EdgeTunnelCodec.decode(badRst))

        // Safe relative WS path check strictly requires `/edge/tunnel/ws`
        assertEquals(listOf("edge", "tunnel", "ws"), OkHttpEdgeTunnelWebSocketConnector.parseSafeRelativeWsSegments("/edge/tunnel/ws"))
        assertFailsWith<EdgeException> { OkHttpEdgeTunnelWebSocketConnector.parseSafeRelativeWsSegments("/edge/tunnel/ws?token=leak") }
        assertFailsWith<EdgeException> { OkHttpEdgeTunnelWebSocketConnector.parseSafeRelativeWsSegments("/other/ws") }
        assertFailsWith<EdgeException> { OkHttpEdgeTunnelWebSocketConnector.parseSafeRelativeWsSegments("https://evil/ws") }
        assertFailsWith<EdgeException> { OkHttpEdgeTunnelWebSocketConnector.parseSafeRelativeWsSegments("/edge/../secret") }
    }

    // =========================================================================
    // 2. SSE Parsing & Non-Disclosure
    // =========================================================================

    @Test
    fun sseParserExtractsNonSecretTunnelMetadataAndIgnoresAttachToken() {
        val raw = """
            {
              "seq": 42,
              "deviceId": "dev-1",
              "pairingEpoch": "pe-1",
              "payload": {
                "tunnelId": "etun_abc",
                "pairingEpoch": "pe-1",
                "networkEpoch": "net:wifi:aaa",
                "requesterName": "Mac Studio",
                "requesterLabel": "Terminal #3 · ssh",
                "ttlSec": 300,
                "idleTimeoutSec": 120,
                "expiresAt": 1799000000000,
                "dnsServer": "192.168.31.1",
                "attachToken": "MUST-NEVER-BE-STORED"
              }
            }
        """.trimIndent()
        val ev = assertIs<EdgeStreamEvent.TunnelOpenRequested>(EdgeStreamParser.parse("tunnel_open_requested", raw, "42"))
        assertEquals(42L, ev.seq)
        assertEquals("etun_abc", ev.request.tunnelId)
        assertEquals("Mac Studio", ev.request.requesterName)
        assertEquals("Terminal #3 · ssh", ev.request.requesterLabel)
        assertEquals("192.168.31.1", ev.request.dnsServer)
        assertFalse(ev.request.toString().contains("MUST-NEVER-BE-STORED"))

        val reply = EdgeTunnelAcceptReply(ok = true, tunnelId = "etun_abc", attachToken = "SUPER_SECRET_TOKEN")
        assertFalse(reply.toString().contains("SUPER_SECRET_TOKEN"))
    }

    @Test
    fun strictConsentRejectsMissingRequesterOutOfRangeDurationsAndExpiredRequests() = runBlocking {
        // 1) SSE parser MUST NOT invent placeholder requesterName/requesterLabel or default 300/180/0 (#7942 ①).
        val invalidSsePayloads = listOf(
            // Missing requesterName
            """{"seq":1,"pairingEpoch":"pe-1","payload":{"tunnelId":"t1","networkEpoch":"n1","requesterLabel":"Term","ttlSec":300,"idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Blank requesterLabel
            """{"seq":2,"pairingEpoch":"pe-1","payload":{"tunnelId":"t2","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"  ","ttlSec":300,"idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Out-of-range ttlSec < 60
            """{"seq":3,"pairingEpoch":"pe-1","payload":{"tunnelId":"t3","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","ttlSec":1,"idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Out-of-range idleTimeoutSec < 30
            """{"seq":4,"pairingEpoch":"pe-1","payload":{"tunnelId":"t4","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","ttlSec":300,"idleTimeoutSec":1,"expiresAt":1899000000000}}""",
            // Out-of-range ttlSec > 900
            """{"seq":5,"pairingEpoch":"pe-1","payload":{"tunnelId":"t5","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","ttlSec":901,"idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Missing or zero expiresAt
            """{"seq":6,"pairingEpoch":"pe-1","payload":{"tunnelId":"t6","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","ttlSec":300,"idleTimeoutSec":180,"expiresAt":0}}""",
            // Missing ttlSec
            """{"seq":7,"pairingEpoch":"pe-1","payload":{"tunnelId":"t7","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Non-string JSON boolean for requesterName (#7961)
            """{"seq":8,"pairingEpoch":"pe-1","payload":{"tunnelId":"t8","networkEpoch":"n1","requesterName":false,"requesterLabel":"Term","ttlSec":300,"idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Non-string JSON number for requesterLabel (#7961)
            """{"seq":9,"pairingEpoch":"pe-1","payload":{"tunnelId":"t9","networkEpoch":"n1","requesterName":"Mac","requesterLabel":123,"ttlSec":300,"idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Stringified number for ttlSec (#7961)
            """{"seq":10,"pairingEpoch":"pe-1","payload":{"tunnelId":"t10","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","ttlSec":"300","idleTimeoutSec":180,"expiresAt":1899000000000}}""",
            // Non-string JSON number for optional dnsServer (#7961)
            """{"seq":11,"pairingEpoch":"pe-1","payload":{"tunnelId":"t11","networkEpoch":"n1","requesterName":"Mac","requesterLabel":"Term","ttlSec":300,"idleTimeoutSec":180,"expiresAt":1899000000000,"dnsServer":123}}""",
        )
        for (raw in invalidSsePayloads) {
            assertIs<EdgeStreamEvent.Ignored>(EdgeStreamParser.parse("tunnel_open_requested", raw, null), "must reject malformed consent payload: $raw")
        }

        // Legitimate numeric-looking JSON strings MUST still be preserved (#7961).
        val numericStringRaw = """{"seq":12,"pairingEpoch":"pe-1","payload":{"tunnelId":"t12","networkEpoch":"n1","requesterName":"4090","requesterLabel":"123","ttlSec":300,"idleTimeoutSec":180,"expiresAt":1899000000000}}"""
        val numericStringEv = assertIs<EdgeStreamEvent.TunnelOpenRequested>(EdgeStreamParser.parse("tunnel_open_requested", numericStringRaw, "12"))
        assertEquals("4090", numericStringEv.request.requesterName)
        assertEquals("123", numericStringEv.request.requesterLabel)

        // 2) EdgeTunnelManager independently rejects invalid requester, out-of-range durations, and already-expired expiresAt.
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(10_000L)
            val wall = AtomicLong(1_800_000_000_000L)
            val binding = FakeWifiBinding(networkEpoch = "net:wifi:c", socketFactory = TrackingSocketFactory())
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                bootMonoMs = clock::now,
                wallNowMs = wall::get,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

            // Blank requesterName -> edge_bad_request, never enters PENDING_APPROVAL
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("t-no-name", "pe-1", "net:wifi:c", " ", "Term", 300, 180, wall.get() + 60_000L),
            )
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "t-no-name" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_bad_request" } }

            // Out-of-range ttlSec=1 / idleTimeoutSec=1 -> edge_bad_request (never silently raised to 60s/30s!)
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("t-short-ttl", "pe-1", "net:wifi:c", "Mac", "Term", 1, 1, wall.get() + 60_000L),
            )
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "t-short-ttl" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_bad_request" } }

            // Already-expired expiresAt -> edge_expired, never surfaced!
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("t-expired", "pe-1", "net:wifi:c", "Mac", "Term", 300, 180, wall.get() - 1_000L),
            )
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "t-expired" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_expired" } }

            // Tight expiresAt (5s remaining < 30s default) bounds local approval deadline to 5s!
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("t-tight", "pe-1", "net:wifi:c", "Mac", "Term", 300, 180, wall.get() + 5_000L),
            )
            assertEquals(5_000L, manager.snapshot().pendingApproval?.approvalRemainingMs)
            clock.advance(5_000L)
            assertFalse(manager.approveTunnel("t-tight"))
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals(EdgeErrorCode.EDGE_EXPIRED.wire, manager.snapshot().lastCloseReason)
            assertEquals(0, fakeWsConnector.connectCount.get())
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun auditRegressionsA1StoppedReplayA2PostWriteExpiryA3InboundPingA4StrictWsPath(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(10_000L)
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            // A1: Stopped or denied tunnelId MUST NOT be re-queued on duplicate/replayed SSE open_requested
            val bindingA1 = FakeWifiBinding(networkEpoch = "net:wifi:a1", socketFactory = TrackingSocketFactory())
            val m1 = EdgeTunnelManager(scope, { bindingA1 }, bootMonoMs = clock::now, wsConnector = fakeWsConnector, watchdogIntervalMs = 60_000L)
            m1.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            val reqA1 = sampleRequest("tun-stop-replay", "net:wifi:a1")
            m1.onTunnelOpenRequested(api, "fp1", "pe-1", reqA1)
            assertEquals("tun-stop-replay", m1.snapshot().pendingApproval?.tunnelId)
            m1.closeTunnel("tun-stop-replay", reason = "user_stopped", notifyServer = false)
            assertNull(m1.snapshot().pendingApproval)
            m1.onTunnelOpenRequested(api, "fp1", "pe-1", reqA1)
            assertNull(m1.snapshot().pendingApproval, "A1: stopped tunnelId must never re-queue")
            assertEquals(0, m1.activeNonTerminalCount)

            // A2: runStreamWriter must re-check assertFresh() AFTER blocking out.write() and send 0 WINDOW after sleep expiry
            val writeEntered = java.util.concurrent.CountDownLatch(1)
            val writeRelease = java.util.concurrent.CountDownLatch(1)
            val blockingFactory = object : SocketFactory() {
                override fun createSocket(): Socket = object : Socket() {
                    override fun connect(endpoint: SocketAddress?, timeout: Int) {}
                    override fun getInetAddress(): InetAddress = InetAddress.getByName("192.168.31.10")
                    override fun getPort(): Int = 22
                    override fun getInputStream(): java.io.InputStream = object : java.io.InputStream() {
                        override fun read(): Int {
                            try { Thread.sleep(5_000) } catch (_: InterruptedException) {}
                            return -1
                        }
                        override fun read(b: ByteArray, off: Int, len: Int): Int {
                            try { Thread.sleep(5_000) } catch (_: InterruptedException) {}
                            return -1
                        }
                    }
                    override fun getOutputStream(): java.io.OutputStream = object : java.io.OutputStream() {
                        override fun write(b: Int) {}
                        override fun write(b: ByteArray, off: Int, len: Int) {
                            writeEntered.countDown()
                            writeRelease.await(3, TimeUnit.SECONDS)
                        }
                    }
                }
                override fun createSocket(host: String?, port: Int) = createSocket()
                override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int) = createSocket()
                override fun createSocket(host: InetAddress?, port: Int) = createSocket()
                override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int) = createSocket()
            }
            val bindingA2 = FakeWifiBinding(networkEpoch = "net:wifi:a2", socketFactory = blockingFactory)
            val clockA2 = FakeBootClock(10_000L)
            val m2 = EdgeTunnelManager(scope, { bindingA2 }, bootMonoMs = clockA2::now, wsConnector = fakeWsConnector, watchdogIntervalMs = 60_000L)
            m2.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            m2.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-a2", "net:wifi:a2", ttlSec = 60, idleSec = 30))
            assertTrue(m2.approveTunnel("tun-a2"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-a2" }
            val wsA2 = fakeWsConnector.openLast()
            wsA2.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("192.168.31.10", 22, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(wsA2.awaitFrame(streamId = 1L))
            wsA2.deliverFromServer(EdgeTunnelCodec.encodeData(1L, ByteArray(20_000) { 0x41 }))
            assertTrue(writeEntered.await(2, TimeUnit.SECONDS))
            clockA2.advance(70_000L) // > 60s TTL during blocked write()
            writeRelease.countDown()
            waitUntil { m2.activeNonTerminalCount == 0 }
            val closingFrame = assertIs<EdgeTunnelCodec.Frame.Rst>(wsA2.awaitFrame(streamId = 1L))
            assertEquals(EdgeTunnelRstReason.TUNNEL_CLOSING, closingFrame.reason)
            assertNull(wsA2.pollFrame(streamId = 1L, timeoutMs = 150L), "A2: must not send WINDOW after sleep expiry")

            // A3: Inbound PING must NOT refresh lastPongMonoMs when peer never sends PONG
            val clockA3 = FakeBootClock(10_000L)
            val m3 = EdgeTunnelManager(scope, { bindingA1 }, bootMonoMs = clockA3::now, wsConnector = fakeWsConnector, watchdogIntervalMs = 60_000L)
            m3.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            m3.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-a3", "net:wifi:a1", ttlSec = 300, idleSec = 180))
            assertTrue(m3.approveTunnel("tun-a3"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-a3" }
            val wsA3 = fakeWsConnector.openLast()
            clockA3.advance(10_000L)
            wsA3.deliverFromServer(EdgeTunnelCodec.encodePing(1L))
            assertEquals(1L, assertIs<EdgeTunnelCodec.Frame.Pong>(wsA3.awaitFrame(streamId = 0L)).nonce)
            clockA3.advance(10_000L)
            wsA3.deliverFromServer(EdgeTunnelCodec.encodePing(2L))
            assertEquals(2L, assertIs<EdgeTunnelCodec.Frame.Pong>(wsA3.awaitFrame(streamId = 0L)).nonce)
            clockA3.advance(6_000L) // 26s total with ZERO inbound PONG (> 25s deadline)
            m3.sweep()
            assertEquals(0, m3.activeNonTerminalCount, "A3: 26s without PONG must trip pong_timeout")
            assertEquals("pong_timeout", m3.snapshot().lastCloseReason)

            // A4: wsPath strictly pinned to /edge/tunnel/ws
            assertFailsWith<EdgeException> {
                OkHttpEdgeTunnelWebSocketConnector.parseSafeRelativeWsSegments("/edge/admin/arbitrary")
            }
        } finally {
            scope.cancel()
        }
    }

    // =========================================================================
    // 3. Approval Gate (Default OFF, Deny, Lock, Stop, Max-2 Cap, Zero Disk)
    // =========================================================================

    @Test
    fun defaultOffApprovalGateDenyStopCapAndZeroPersistence() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(10_000L)
            val tracker = TrackingSocketFactory()
            val binding = FakeWifiBinding(networkEpoch = "net:wifi:1", socketFactory = tracker)
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )

            // 1) Locked/backgrounded -> never prompts, sends deny(approval_unavailable)
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = false, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-bg", "net:wifi:1"))
            assertNull(manager.snapshot().pendingApproval)
            assertEquals(0, manager.activeNonTerminalCount)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-bg" && it.second["decision"]?.jsonPrimitive?.content == "deny" } }
            assertEquals("approval_unavailable", fakeHttp.acceptCalls.first { it.first == "tun-bg" }.second["errorCode"]?.jsonPrimitive?.content)

            // 2) Foreground + unlocked -> enters PENDING_APPROVAL (NEVER auto-activates!)
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-1", "net:wifi:1"))
            assertEquals("tun-1", manager.snapshot().pendingApproval?.tunnelId)
            assertEquals("192.168.31.0/24", manager.snapshot().pendingApproval?.allowedSubnet)
            assertEquals(0, fakeWsConnector.connectCount.get())

            // Deny clears pending and sends decision="deny"
            manager.denyTunnel("tun-1")
            assertNull(manager.snapshot().pendingApproval)
            assertEquals(0, manager.activeNonTerminalCount)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-1" && it.second["decision"]?.jsonPrimitive?.content == "deny" } }
            assertEquals(0, fakeWsConnector.connectCount.get())

            // 3) Max 2 non-terminal tunnels globally -> 3rd denied with edge_conflict
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-a", "net:wifi:1"))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-b", "net:wifi:1"))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-c", "net:wifi:1"))
            assertEquals(2, manager.activeNonTerminalCount)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-c" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_conflict" } }

            // Approve tun-a -> attaches WS with header-only attachToken -> Stop closes and never auto-reopens
            assertTrue(manager.approveTunnel("tun-a"))
            waitUntil { fakeWsConnector.lastSocket != null }
            assertEquals("tok-tun-a", fakeWsConnector.lastHeaders["X-Edge-Tunnel-Token"])
            assertEquals("tun-a", fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"])
            assertFalse(fakeWsConnector.lastWsPath.contains("tok-tun-a"))
            fakeWsConnector.openLast()
            assertEquals(EdgeTunnelState.ACTIVE, manager.snapshot().primaryActive?.state)

            manager.closeTunnel("tun-a", reason = "user_stopped", notifyServer = true)
            assertTrue(fakeWsConnector.lastSocket!!.closed.get())
            assertTrue(manager.snapshot().activeTunnels.isEmpty())
            waitUntil { fakeHttp.closeCalls.any { it.first == "tun-a" } }

            // Close remaining pending tun-b -> watchdog stops cleanly
            manager.denyTunnel("tun-b")
            assertEquals(0, manager.activeNonTerminalCount)
            assertFalse(manager.hasWatchdogRunning)
            assertEquals(0, tracker.openCount.get())
        } finally {
            scope.cancel()
        }
    }

    // =========================================================================
    // 4. End-to-End Relay: IPv4/IPv6/Domain, FIN Half-Close, RST, 64KB Window >256KB, 16-Stream Cap
    // =========================================================================

    @Test
    fun endToEndDataFinHalfCloseRstBackpressureAndStreamCaps() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        // Server 1: Half-close responder — reads until client EOF, THEN writes 64KB response & closes!
        val halfCloseServer = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val halfCloseThread = Thread {
            while (!halfCloseServer.isClosed) {
                val sock = runCatching { halfCloseServer.accept() }.getOrNull() ?: break
                Thread {
                    sock.use { s ->
                        val req = ByteArrayOutputStream()
                        val buf = ByteArray(4096)
                        while (true) {
                            val n = s.getInputStream().read(buf)
                            if (n < 0) break
                            req.write(buf, 0, n)
                        }
                        val prefix = "ECHO:${req.size()}:".toByteArray(Charsets.UTF_8)
                        s.getOutputStream().write(prefix)
                        s.getOutputStream().write(req.toByteArray())
                        s.getOutputStream().flush()
                    }
                }.start()
            }
        }.apply { isDaemon = true; start() }

        // Server 2: 300 KiB bulk downstream server (tests 64KB sendWindow pause/resume!)
        val bulkDownServer = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val bulkPayload = ByteArray(300_000) { ((it * 31) and 0xFF).toByte() }
        val bulkDownThread = Thread {
            while (!bulkDownServer.isClosed) {
                val sock = runCatching { bulkDownServer.accept() }.getOrNull() ?: break
                Thread {
                    sock.use { s ->
                        s.getOutputStream().write(bulkPayload)
                        s.getOutputStream().flush()
                    }
                }.start()
            }
        }.apply { isDaemon = true; start() }

        // Server 3: Idle hold server (for 16 concurrent streams + RST + 300 KiB upstream test)
        val holdServer = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val holdServerBytes = AtomicLong(0L)
        val holdSockets = CopyOnWriteArrayList<Socket>()
        val holdThread = Thread {
            while (!holdServer.isClosed) {
                val sock = runCatching { holdServer.accept() }.getOrNull() ?: break
                holdSockets.add(sock)
                Thread {
                    sock.use { s ->
                        val buf = ByteArray(8192)
                        while (true) {
                            val n = runCatching { s.getInputStream().read(buf) }.getOrDefault(-1)
                            if (n < 0) break
                            holdServerBytes.addAndGet(n.toLong())
                        }
                    }
                }.start()
            }
        }.apply { isDaemon = true; start() }

        // Server 4: Local RFC 1035 UDP DNS server answering `lan-box.internal -> 127.0.0.1`
        val dnsSock = DatagramSocket(0, InetAddress.getByName("127.0.0.1"))
        val dnsThread = Thread {
            val buf = ByteArray(1024)
            while (!dnsSock.isClosed) {
                val pkt = DatagramPacket(buf, buf.size)
                runCatching { dnsSock.receive(pkt) }.getOrNull() ?: break
                val req = pkt.data.copyOf(pkt.length)
                val qtype = extractDnsQtype(req)
                val reply = if (qtype == EdgeDnsCodec.RecordType.A.qtype) {
                    buildDnsResponse(req, listOf("127.0.0.1"))
                } else {
                    buildDnsResponse(req, emptyList())
                }
                dnsSock.send(DatagramPacket(reply, reply.size, pkt.address, pkt.port))
            }
        }.apply { isDaemon = true; start() }

        try {
            val clock = FakeBootClock(1_000L)
            val tracker = TrackingSocketFactory()
            val binding = FakeWifiBinding(
                networkEpoch = "net:wifi:relay",
                socketFactory = tracker,
                dnsServers = listOf("127.0.0.1"),
            )
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
                testAllowedLoopbackTargets = setOf("127.0.0.1", "0000:0000:0000:0000:0000:0000:0000:0001"),
                testDnsPort = dnsSock.localPort,
                testAllowLoopbackDnsServer = true,
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-relay", "net:wifi:relay"))
            assertTrue(manager.approveTunnel("tun-relay"))
            waitUntil { fakeWsConnector.lastSocket != null }
            val ws = fakeWsConnector.openLast()

            // A) Domain + FIN half-close preserves full response
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("lan-box.internal", halfCloseServer.localPort, "domain")))
            val openOk1 = assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(streamId = 1L))
            assertEquals("127.0.0.1", openOk1.payload.connectedIp)
            assertEquals(halfCloseServer.localPort, openOk1.payload.connectedPort)

            val reqData = "HELLO-HALF-CLOSE".toByteArray(Charsets.UTF_8)
            ws.deliverFromServer(EdgeTunnelCodec.encodeData(1L, reqData))
            ws.deliverFromServer(EdgeTunnelCodec.encodeFin(1L))

            val respOut = ByteArrayOutputStream()
            while (true) {
                val f = ws.awaitFrame(streamId = 1L)
                when (f) {
                    is EdgeTunnelCodec.Frame.Data -> respOut.write(f.data)
                    is EdgeTunnelCodec.Frame.Fin -> break
                    else -> error("unexpected frame on stream 1: $f")
                }
            }
            assertEquals("ECHO:${reqData.size}:HELLO-HALF-CLOSE", respOut.toString(Charsets.UTF_8))
            waitUntil { tracker.openCount.get() == 0 }

            // B) 300 KiB Phone -> Daemon under 64 KiB initial window (backpressure + WINDOW resume)
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(2L, EdgeTunnelOpenPayload("127.0.0.1", bulkDownServer.localPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(streamId = 2L))
            val gotBulk = ByteArrayOutputStream()
            var receivedSinceGrant = 0
            while (gotBulk.size() < 65_536) {
                val f = assertIs<EdgeTunnelCodec.Frame.Data>(ws.awaitFrame(streamId = 2L))
                gotBulk.write(f.data)
                receivedSinceGrant += f.data.size
            }
            // Verify strict window enforcement: must NOT exceed 65536 bytes before WINDOW grant!
            assertEquals(65_536, gotBulk.size())
            assertNull(ws.pollFrame(streamId = 2L, timeoutMs = 120L))

            // Grant WINDOW in 32 KiB steps until all 300 KiB + FIN arrive
            while (true) {
                if (receivedSinceGrant > 0) {
                    ws.deliverFromServer(EdgeTunnelCodec.encodeWindow(2L, receivedSinceGrant.toLong()))
                    receivedSinceGrant = 0
                }
                val f = ws.awaitFrame(streamId = 2L)
                when (f) {
                    is EdgeTunnelCodec.Frame.Data -> {
                        gotBulk.write(f.data)
                        receivedSinceGrant += f.data.size
                    }
                    is EdgeTunnelCodec.Frame.Fin -> break
                    else -> error("unexpected frame on stream 2: $f")
                }
            }
            assertContentEquals(bulkPayload, gotBulk.toByteArray())
            // Send FIN from Daemon side to complete both halves
            ws.deliverFromServer(EdgeTunnelCodec.encodeFin(2L))
            waitUntil { tracker.openCount.get() == 0 }

            // C) 300 KiB Daemon -> Phone with batched WINDOW replenishment (>= 16384 bytes)
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(3L, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(streamId = 3L))
            var peerCredit = EdgeTunnelCodec.INITIAL_STREAM_WINDOW
            var sentTotal = 0
            val chunk = ByteArray(16_384) { 0x5A }
            while (sentTotal < 262_144) {
                while (peerCredit < chunk.size) {
                    val w = assertIs<EdgeTunnelCodec.Frame.Window>(ws.awaitFrame(streamId = 3L))
                    assertTrue(w.delta >= EdgeTunnelCodec.WINDOW_REPLENISH_THRESHOLD.toLong())
                    peerCredit += w.delta.toInt()
                }
                ws.deliverFromServer(EdgeTunnelCodec.encodeData(3L, chunk))
                peerCredit -= chunk.size
                sentTotal += chunk.size
            }
            waitUntil { holdServerBytes.get() >= 262_144L }

            // D) WINDOW delta == 0 and WINDOW overflow > 262_144 -> RST(protocol_error)
            ws.deliverFromServer(EdgeTunnelCodec.encodeRaw(EdgeTunnelCodec.TYPE_WINDOW, 3L, ByteArray(4)))
            var rst3: EdgeTunnelCodec.Frame.Rst? = null
            for (i in 0 until 32) {
                val f = ws.awaitFrame(streamId = 3L)
                if (f is EdgeTunnelCodec.Frame.Rst) {
                    rst3 = f
                    break
                }
            }
            assertEquals(EdgeTunnelRstReason.PROTOCOL_ERROR, rst3?.reason)
            waitUntil { tracker.openCount.get() == 0 }

            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(4L, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(streamId = 4L))
            // 65536 + 200000 > 262144 -> RST(protocol_error)
            ws.deliverFromServer(EdgeTunnelCodec.encodeWindow(4L, 200_000L))
            assertEquals(EdgeTunnelRstReason.PROTOCOL_ERROR, assertIs<EdgeTunnelCodec.Frame.Rst>(ws.awaitFrame(streamId = 4L)).reason)
            waitUntil { tracker.openCount.get() == 0 }

            // E) DATA exceeding peerRemainingCredit -> RST(protocol_error)
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(5L, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(streamId = 5L))
            val big32k = ByteArray(32_768) { 0x11 }
            // Hold stream writer while sending 32KB + 32KB + 1B = 65537B so loopback flush cannot replenish credit mid-burst (#8387).
            val creditGate = CountDownLatch(1)
            tracker.writeGate = creditGate
            try {
                ws.deliverFromServer(EdgeTunnelCodec.encodeData(5L, big32k))
                ws.deliverFromServer(EdgeTunnelCodec.encodeData(5L, big32k))
                ws.deliverFromServer(EdgeTunnelCodec.encodeData(5L, byteArrayOf(1)))
                assertEquals(
                    EdgeTunnelRstReason.PROTOCOL_ERROR,
                    assertIs<EdgeTunnelCodec.Frame.Rst>(ws.awaitFrame(streamId = 5L)).reason,
                    "expected RST(protocol_error) when DATA exceeds peer credit",
                )
            } finally {
                tracker.writeGate = null
                creditGate.countDown()
            }
            waitUntil { tracker.openCount.get() == 0 }

            // F) Non-reusable StreamId -> RST(protocol_error)
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(5L, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
            assertEquals(EdgeTunnelRstReason.PROTOCOL_ERROR, assertIs<EdgeTunnelCodec.Frame.Rst>(ws.awaitFrame(streamId = 5L)).reason)

            // G) 16 concurrent streams succeed; 17th -> OPEN_ERR(limit_exceeded); RST closes all cleanly
            for (sid in 10L..25L) {
                ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
                assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(streamId = sid))
            }
            assertEquals(16, manager.snapshot().primaryActive?.activeStreams)
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(26L, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
            assertEquals(
                EdgeTunnelOpenErrorCode.LIMIT_EXCEEDED.wire,
                assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws.awaitFrame(streamId = 26L)).payload.code,
            )
            for (sid in 10L..25L) {
                ws.deliverFromServer(EdgeTunnelCodec.encodeRst(sid, EdgeTunnelRstReason.RESET))
            }
            waitUntil { tracker.openCount.get() == 0 }
            assertEquals(0, manager.snapshot().primaryActive?.activeStreams)

            // H) Reaching StreamId 0xFFFFFFFF tears down tunnel cleanly
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(EdgeTunnelCodec.MAX_STREAM_ID, EdgeTunnelOpenPayload("127.0.0.1", holdServer.localPort, "ipv4")))
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("stream_id_exhausted", manager.snapshot().lastCloseReason)
            assertEquals(0, tracker.openCount.get())
        } finally {
            scope.cancel()
            runCatching { halfCloseServer.close() }
            runCatching { bulkDownServer.close() }
            runCatching { holdServer.close() }
            runCatching { dnsSock.close() }
            holdSockets.forEach { runCatching { it.close() } }
            halfCloseThread.interrupt()
            bulkDownThread.interrupt()
            holdThread.interrupt()
            dnsThread.interrupt()
        }
    }

    // =========================================================================
    // 5. Phone-Side Independent Hard ACL, DNS Rebinding, Wi-Fi/Lockdown/Perm Errors
    // =========================================================================

    @Test
    fun hardAclBlocksAllForbiddenTargetsDnsRebindingAndNeverCallsGetaddrinfo() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        // Rebinding DNS server returning [192.168.31.10, 127.0.0.1]
        val rebindDns = DatagramSocket(0, InetAddress.getByName("127.0.0.1"))
        val dnsThread = Thread {
            val buf = ByteArray(1024)
            while (!rebindDns.isClosed) {
                val pkt = DatagramPacket(buf, buf.size)
                runCatching { rebindDns.receive(pkt) }.getOrNull() ?: break
                val req = pkt.data.copyOf(pkt.length)
                val qtype = extractDnsQtype(req)
                val reply = if (qtype == EdgeDnsCodec.RecordType.A.qtype) {
                    buildDnsResponse(req, listOf("192.168.31.10", "127.0.0.1"))
                } else {
                    buildDnsResponse(req, emptyList())
                }
                rebindDns.send(DatagramPacket(reply, reply.size, pkt.address, pkt.port))
            }
        }.apply { isDaemon = true; start() }

        try {
            val clock = FakeBootClock(5_000L)
            val tracker = TrackingSocketFactory()
            val resolveAllCalled = AtomicBoolean(false)
            // Wi-Fi is /16 (`192.168.31.42/16`) -> must clamp to `/24` (`192.168.31.0/24`), blocking `192.168.32.10`!
            val binding = FakeWifiBinding(
                networkEpoch = "net:wifi:acl",
                socketFactory = tracker,
                wifiIpv4 = "192.168.31.42",
                wifiPrefix = 16,
                wifiIpv6s = listOf("fd00:1234::42"),
                dnsServers = listOf("127.0.0.1"),
                onResolveAll = { resolveAllCalled.set(true) },
            )
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                forbiddenPortsProvider = { EdgeSsrfGuard.DEFAULT_CONTROL_PORTS + setOf(4720) },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
                testDnsPort = rebindDns.localPort,
                testAllowLoopbackDnsServer = true,
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-acl", "net:wifi:acl"))
            assertEquals("192.168.31.0/24", manager.snapshot().pendingApproval?.allowedSubnet)
            assertTrue(manager.approveTunnel("tun-acl"))
            waitUntil { fakeWsConnector.lastSocket != null }
            val ws = fakeWsConnector.openLast()

            val blockedCases = listOf(
                EdgeTunnelOpenPayload("127.0.0.1", 22, "ipv4"), // loopback
                EdgeTunnelOpenPayload("::1", 22, "ipv6"), // loopback v6
                EdgeTunnelOpenPayload("192.168.31.42", 22, "ipv4"), // own IP
                EdgeTunnelOpenPayload("fd00:1234::42", 22, "ipv6"), // own ULA IP
                EdgeTunnelOpenPayload("192.168.31.0", 22, "ipv4"), // network addr
                EdgeTunnelOpenPayload("192.168.31.255", 22, "ipv4"), // broadcast addr
                EdgeTunnelOpenPayload("255.255.255.255", 22, "ipv4"), // global broadcast
                EdgeTunnelOpenPayload("192.168.32.10", 22, "ipv4"), // outside /24 clamp on /16 Wi-Fi
                EdgeTunnelOpenPayload("169.254.169.254", 80, "ipv4"), // AWS/link-local metadata
                EdgeTunnelOpenPayload("100.100.100.200", 80, "ipv4"), // Alibaba metadata
                EdgeTunnelOpenPayload("fe80::1", 80, "ipv6"), // link-local v6
                EdgeTunnelOpenPayload("fd00:ec2::254", 80, "ipv6"), // AWS IPv6 metadata
                EdgeTunnelOpenPayload("198.18.0.1", 80, "ipv4"), // Fake-IP
                EdgeTunnelOpenPayload("8.8.8.8", 443, "ipv4"), // public IP
                EdgeTunnelOpenPayload("100.64.0.1", 80, "ipv4"), // CGNAT (not RFC-1918)
                EdgeTunnelOpenPayload("224.0.0.1", 80, "ipv4"), // multicast
                EdgeTunnelOpenPayload("::ffff:192.168.31.10", 22, "ipv6"), // IPv4-mapped IPv6
                EdgeTunnelOpenPayload("[::ffff:127.0.0.1]", 22, "ipv6"), // bracketed IPv4-mapped IPv6
                EdgeTunnelOpenPayload("0177.0.0.1", 22, "ipv4"), // octal loopback
                EdgeTunnelOpenPayload("192.168.31.10", 4713, "ipv4"), // control port
                EdgeTunnelOpenPayload("192.168.31.10", 4714, "ipv4"), // control port
                EdgeTunnelOpenPayload("192.168.31.10", 4720, "ipv4"), // paired Mac port
                EdgeTunnelOpenPayload("rebind.local", 22, "domain"), // DNS returns [192.168.31.10, 127.0.0.1]
            )

            var sid = 1L
            for (payload in blockedCases) {
                ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, payload))
                val err = assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws.awaitFrame(streamId = sid))
                assertEquals(EdgeTunnelOpenErrorCode.ACL_DENIED.wire, err.payload.code, "expected acl_denied for $payload")
                sid++
            }
            assertEquals(0, tracker.createdCount.get(), "blocked targets must NEVER create a TCP socket")
            assertFalse(resolveAllCalled.get(), "must NEVER call binding.resolveAll / getaddrinfo")

            // Verify ULA /64 exact ACL: same /64 non-own non-anycast allowed; other /64 & anycast ::0 blocked
            val wifi = binding.wifiInfo()
            val localIps = setOf("192.168.31.42", "fd00:1234:0000:0000:0000:0000:0000:0042")
            assertTrue(manager.isAllowedTunnelIp(EdgeSsrfGuard.normalizeIp("fd00:1234::10")!!, wifi, localIps))
            assertFalse(manager.isAllowedTunnelIp(EdgeSsrfGuard.normalizeIp("fd00:5678::10")!!, wifi, localIps))
            assertFalse(manager.isAllowedTunnelIp(EdgeSsrfGuard.normalizeIp("fd00:1234::")!!, wifi, localIps))
            assertFalse(manager.isAllowedTunnelIp(EdgeSsrfGuard.normalizeIp("fd00:1234::42")!!, wifi, localIps))

            // Verify invalid explicit dnsServer in tunnel_open_requested is rejected with edge_ssrf_blocked
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-bad-dns", "net:wifi:acl", dnsServer = "8.8.8.8"))
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-bad-dns" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_ssrf_blocked" } }

            manager.closeAll("done", notifyServer = false)
        } finally {
            scope.cancel()
            runCatching { rebindDns.close() }
            dnsThread.interrupt()
        }
    }

    @Test
    fun dnsFailedWithoutValidWifiDnsAndLockdownVsPermDeniedDistinction() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(5_000L)
            val resolveAllCalled = AtomicBoolean(false)
            // Case 1: Only Fake-IP DNS in wifi.dnsServers -> dns_failed without calling resolveAll()
            val bindingNoDns = FakeWifiBinding(
                networkEpoch = "net:wifi:nodns",
                socketFactory = TrackingSocketFactory(),
                dnsServers = listOf("198.18.0.2"),
                onResolveAll = { resolveAllCalled.set(true) },
            )
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)
            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { bindingNoDns },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-nodns", "net:wifi:nodns"))
            assertTrue(manager.approveTunnel("tun-nodns"))
            waitUntil { fakeWsConnector.lastSocket != null }
            val ws = fakeWsConnector.openLast()
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("nas.local", 22, "domain")))
            assertEquals(EdgeTunnelOpenErrorCode.DNS_FAILED.wire, assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws.awaitFrame(streamId = 1L)).payload.code)
            assertFalse(resolveAllCalled.get())
            manager.closeAll("done", notifyServer = false)

            // Case 2: bindSocket SecurityException -> vpn_lockdown; connect() SecurityException -> perm_denied
            val lockdownFactory = object : SocketFactory() {
                override fun createSocket(): Socket = throw SecurityException("EPERM bindSocket")
                override fun createSocket(host: String?, port: Int) = error("unused")
                override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int) = error("unused")
                override fun createSocket(host: InetAddress?, port: Int) = error("unused")
                override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int) = error("unused")
            }
            val connectPermFactory = object : SocketFactory() {
                override fun createSocket(): Socket = object : Socket() {
                    override fun connect(endpoint: SocketAddress?, timeout: Int) {
                        throw SecurityException("ACCESS_LOCAL_NETWORK denied")
                    }
                }
                override fun createSocket(host: String?, port: Int) = error("unused")
                override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int) = error("unused")
                override fun createSocket(host: InetAddress?, port: Int) = error("unused")
                override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int) = error("unused")
            }

            var currentFactory: SocketFactory = lockdownFactory
            val bindingErr = FakeWifiBinding(
                networkEpoch = "net:wifi:err",
                socketFactoryProvider = { currentFactory },
            )
            val m2 = EdgeTunnelManager(
                scope = scope,
                networkProvider = { bindingErr },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            m2.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            m2.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-err", "net:wifi:err"))
            assertTrue(m2.approveTunnel("tun-err"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-err" }
            val ws2 = fakeWsConnector.openLast()

            ws2.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("192.168.31.10", 22, "ipv4")))
            assertEquals(EdgeTunnelOpenErrorCode.VPN_LOCKDOWN.wire, assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws2.awaitFrame(streamId = 1L)).payload.code)

            currentFactory = connectPermFactory
            ws2.deliverFromServer(EdgeTunnelCodec.encodeOpen(2L, EdgeTunnelOpenPayload("192.168.31.10", 22, "ipv4")))
            assertEquals(EdgeTunnelOpenErrorCode.PERM_DENIED.wire, assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws2.awaitFrame(streamId = 2L)).payload.code)
            m2.closeAll("done", notifyServer = false)
        } finally {
            scope.cancel()
        }
    }

    // =========================================================================
    // 6. Sleep-Inclusive Monotonic Clock, Simultaneous Wall-Clock Cancel, Inline assertFresh(), Clock Failure, PONG Blackhole
    // =========================================================================

    @Test
    fun sleepPastDeadlineAheadOfTimersRevokesInBothPendingAndActiveWithZeroRenewalOrBytes() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val server = ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"))
        val serverBytesReceived = AtomicLong(0L)
        val serverThread = Thread {
            while (!server.isClosed) {
                val s = runCatching { server.accept() }.getOrNull() ?: break
                Thread {
                    s.use { sock ->
                        val buf = ByteArray(1024)
                        while (true) {
                            val n = runCatching { sock.getInputStream().read(buf) }.getOrDefault(-1)
                            if (n < 0) break
                            serverBytesReceived.addAndGet(n.toLong())
                        }
                    }
                }.start()
            }
        }.apply { isDaemon = true; start() }

        try {
            // Very long watchdog interval proves inline `assertFresh()` fires AHEAD of timers!
            val clock = FakeBootClock(100_000L)
            val tracker = TrackingSocketFactory()
            val binding = FakeWifiBinding(networkEpoch = "net:wifi:sleep", socketFactory = tracker)
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 600_000L,
                testAllowedLoopbackTargets = setOf("127.0.0.1"),
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

            // A) PENDING_APPROVAL: sleep 31s (> 30s approval timeout), wall clock untouched/rewound, NO timer runs -> approveTunnel() MUST fail closed!
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-pending-sleep", "net:wifi:sleep"))
            clock.advance(31_000L)
            assertFalse(manager.approveTunnel("tun-pending-sleep"))
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals(EdgeErrorCode.EDGE_EXPIRED.wire, manager.snapshot().lastCloseReason)
            assertEquals(0, fakeWsConnector.connectCount.get())
            assertFalse(manager.hasWatchdogRunning)

            // B) ACTIVE (TTL): open stream, sleep 301s (> 300s TTL), NO timer runs -> incoming WS DATA frame hits inline assertFresh() -> 0 bytes forwarded, 0 renewal, 0 leaked sockets!
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-active-ttl", "net:wifi:sleep", ttlSec = 300, idleSec = 180))
            assertTrue(manager.approveTunnel("tun-active-ttl"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-active-ttl" }
            val ws1 = fakeWsConnector.openLast()
            ws1.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("127.0.0.1", server.localPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws1.awaitFrame(streamId = 1L))
            assertEquals(1, tracker.openCount.get())

            clock.advance(301_000L)
            ws1.deliverFromServer(EdgeTunnelCodec.encodeData(1L, "SHOULD-NEVER-FORWARD".toByteArray()))
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("ttl_expired", manager.snapshot().lastCloseReason)
            assertTrue(ws1.closed.get())
            waitUntil { tracker.openCount.get() == 0 }
            assertEquals(0L, serverBytesReceived.get(), "0 bytes may be forwarded after sleep expiry")

            // C) ACTIVE (IDLE): PING/PONG only does NOT reset idleTimeout (30s) -> revokes on idle_timeout!
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-active-idle", "net:wifi:sleep", ttlSec = 300, idleSec = 30))
            assertTrue(manager.approveTunnel("tun-active-idle"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-active-idle" }
            val ws2 = fakeWsConnector.openLast()
            // Advance 10s + PONG, 10s + PONG, 10s + PONG -> 30s elapsed with NO OPEN/DATA
            clock.advance(10_000L)
            ws2.deliverFromServer(EdgeTunnelCodec.encodePong(1L))
            assertEquals(1, manager.activeNonTerminalCount)
            clock.advance(10_000L)
            ws2.deliverFromServer(EdgeTunnelCodec.encodePong(2L))
            assertEquals(1, manager.activeNonTerminalCount)
            clock.advance(10_000L)
            // Next wake/callback sees 30s without OPEN/DATA -> immediate idle_timeout!
            ws2.deliverFromServer(EdgeTunnelCodec.encodePong(3L))
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("idle_timeout", manager.snapshot().lastCloseReason)
            assertTrue(ws2.closed.get())

            // D) Dead-man PONG timeout (25s blackhole)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-pong-blackhole", "net:wifi:sleep", ttlSec = 300, idleSec = 180))
            assertTrue(manager.approveTunnel("tun-pong-blackhole"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-pong-blackhole" }
            val ws3 = fakeWsConnector.openLast()
            clock.advance(10_000L)
            manager.sweep()
            assertIs<EdgeTunnelCodec.Frame.Ping>(ws3.awaitFrame(streamId = 0L))
            // Peer blackholes PONG; advance another 15s (total 25s since lastPong)
            clock.advance(15_000L)
            manager.onWake()
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("pong_timeout", manager.snapshot().lastCloseReason)
            assertTrue(ws3.closed.get())
            assertFalse(manager.hasWatchdogRunning)
        } finally {
            scope.cancel()
            runCatching { server.close() }
            serverThread.interrupt()
        }
    }

    @Test
    fun untrustedClockFailClosedInBothPendingAndActiveStates() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val binding = FakeWifiBinding(networkEpoch = "net:wifi:clk", socketFactory = TrackingSocketFactory())
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            // 1) Backwards clock in PENDING_APPROVAL -> clock_untrusted, 0 activation
            var t1 = 50_000L
            val m1 = EdgeTunnelManager(scope, { binding }, bootMonoMs = { t1 }, wsConnector = fakeWsConnector, watchdogIntervalMs = 50_000L)
            m1.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            m1.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-clk-1", "net:wifi:clk"))
            assertEquals(1, m1.activeNonTerminalCount)
            t1 = 49_000L // went backwards!
            assertFalse(m1.approveTunnel("tun-clk-1"))
            assertEquals(0, m1.activeNonTerminalCount)
            assertEquals("clock_untrusted", m1.snapshot().lastCloseReason)
            assertFalse(m1.hasWatchdogRunning)

            // 2) Throwing clock in ACTIVE -> clock_untrusted, WS closed, 0 bytes
            var t2 = 50_000L
            var shouldThrow = false
            val m2 = EdgeTunnelManager(
                scope,
                { binding },
                bootMonoMs = { if (shouldThrow) throw IllegalStateException("clock fault") else t2 },
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            m2.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            m2.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-clk-2", "net:wifi:clk"))
            assertTrue(m2.approveTunnel("tun-clk-2"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-clk-2" }
            val ws2 = fakeWsConnector.openLast()
            shouldThrow = true
            ws2.deliverFromServer(EdgeTunnelCodec.encodePing(99L))
            assertEquals(0, m2.activeNonTerminalCount)
            assertEquals("clock_untrusted", m2.snapshot().lastCloseReason)
            assertTrue(ws2.closed.get())
            assertFalse(m2.hasWatchdogRunning)

            // 3) Negative clock sample -> clock_untrusted immediately
            val m3 = EdgeTunnelManager(scope, { binding }, bootMonoMs = { -1L }, wsConnector = fakeWsConnector, watchdogIntervalMs = 50_000L)
            m3.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            m3.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-clk-3", "net:wifi:clk"))
            assertEquals(0, m3.activeNonTerminalCount)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun lifecycleRevocationLockBackgroundNetworkABAConcurrentCloseZeroLeaks() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(1_000L)
            val tracker = TrackingSocketFactory()
            var currentBinding = FakeWifiBinding(networkEpoch = "net:wifi:A", socketFactory = tracker)
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { currentBinding },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            val openGate = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
            manager.onGateChanged(openGate)

            // 1) Network A -> B -> A during PENDING_APPROVAL revokes immediately
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-net-aba", "net:wifi:A"))
            assertEquals(1, manager.activeNonTerminalCount)
            currentBinding = FakeWifiBinding(networkEpoch = "net:wifi:B", socketFactory = tracker)
            manager.onNetworkChanged()
            assertEquals(0, manager.activeNonTerminalCount)
            currentBinding = FakeWifiBinding(networkEpoch = "net:wifi:A", socketFactory = tracker)
            manager.onNetworkChanged()
            assertFalse(manager.approveTunnel("tun-net-aba"))

            // 2) Device lock during ACTIVE immediately closes WS
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-lock", "net:wifi:A"))
            assertTrue(manager.approveTunnel("tun-lock"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-lock" }
            val wsLock = fakeWsConnector.openLast()
            manager.onGateChanged(openGate.copy(isDeviceUnlocked = false))
            assertEquals(0, manager.activeNonTerminalCount)
            assertTrue(wsLock.closed.get())

            // 3) Background (ON_STOP) during ACTIVE immediately closes WS
            manager.onGateChanged(openGate)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-bg2", "net:wifi:A"))
            assertTrue(manager.approveTunnel("tun-bg2"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-bg2" }
            val wsBg = fakeWsConnector.openLast()
            manager.onGateChanged(openGate.copy(isForeground = false))
            assertEquals(0, manager.activeNonTerminalCount)
            assertTrue(wsBg.closed.get())

            // 4) Repeated concurrent closeTunnel + closeAll -> idempotent, 0 leaks
            manager.onGateChanged(openGate)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-conc", "net:wifi:A"))
            assertTrue(manager.approveTunnel("tun-conc"))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-conc" }
            val wsConc = fakeWsConnector.openLast()
            (1..10).map { i ->
                async(Dispatchers.IO) {
                    if (i % 2 == 0) manager.closeTunnel("tun-conc", "user_stopped")
                    else manager.closeAll("shutdown")
                }
            }.awaitAll()
            assertEquals(0, manager.activeNonTerminalCount)
            assertTrue(wsConc.closed.get())
            assertFalse(manager.hasWatchdogRunning)
            assertEquals(0, tracker.openCount.get())
        } finally {
            scope.cancel()
        }
    }

    // =========================================================================
    // 7. Real OkHttp Pinned-TLS WebSocket Integration with MockWebServer
    // =========================================================================

    @Test
    fun realOkHttpPinnedWebSocketUpgradeSendsTokenInHeaderOnlyAndRelaysFrames() = runBlocking {
        val heldCert = HeldCertificate.Builder()
            .addSubjectAlternativeName("127.0.0.1")
            .commonName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder()
            .heldCertificate(heldCert)
            .build()
        val fingerprint = MessageDigest.getInstance("SHA-256")
            .digest(heldCert.certificate.encoded)
            .joinToString("") { "%02x".format(it) }

        val wsServer = MockWebServer()
        wsServer.useHttps(serverCerts.sslSocketFactory())
        val receivedUpgradeHeaders = java.util.concurrent.ConcurrentHashMap<String, String>()
        val receivedUpgradePath = java.util.concurrent.atomic.AtomicReference<String>("")
        val receivedPongNonce = java.util.concurrent.atomic.AtomicLong(0L)
        val serverWsRef = java.util.concurrent.atomic.AtomicReference<WebSocket?>(null)
        val expectedNonce = 0x7AFE_BABE_1234_5678L

        wsServer.enqueue(
            MockResponse.Builder()
                .code(200)
                .body("""{"ok":true,"tunnelId":"tun-real-ws","attachToken":"secret-one-time-tok","wsPath":"/edge/tunnel/ws","expiresAt":0,"idleTimeoutSec":180}""")
                .build(),
        )
        wsServer.enqueue(
            MockResponse.Builder()
                .webSocketUpgrade(
                    object : WebSocketListener() {
                        override fun onOpen(webSocket: WebSocket, response: Response) {
                            serverWsRef.set(webSocket)
                            webSocket.send(EdgeTunnelCodec.encodePing(expectedNonce).toByteString())
                        }

                        override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
                            val dec = EdgeTunnelCodec.decode(bytes.toByteArray())
                            if (dec is EdgeTunnelCodec.DecodeResult.Ok && dec.frame is EdgeTunnelCodec.Frame.Pong) {
                                receivedPongNonce.set(dec.frame.nonce)
                            }
                        }
                    },
                )
                .build(),
        )
        wsServer.enqueue(MockResponse.Builder().code(200).body("""{"ok":true,"tunnelId":"tun-real-ws","state":"closed"}""").build())
        wsServer.start(InetAddress.getByName("127.0.0.1"), 0)

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val transport = PinnedSessionTransport(fingerprint)
            val endpoint = APIEndpoint("127.0.0.1", wsServer.port, EndpointKind.Lan)
            val api = AgentSwitchAPI(
                endpoints = object : EndpointProviding {
                    override suspend fun endpoint(): APIEndpoint = endpoint
                    override suspend fun reportFailure(endpoint: APIEndpoint) {}
                },
                transport = transport,
                token = "device-bearer-tok",
            )
            val clock = FakeBootClock(10_000L)
            val binding = FakeWifiBinding(networkEpoch = "net:wifi:real", socketFactory = TrackingSocketFactory())
            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                bootMonoMs = clock::now,
                wsConnector = OkHttpEdgeTunnelWebSocketConnector(),
                watchdogIntervalMs = 50_000L,
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-real-ws", "net:wifi:real"))
            assertTrue(manager.approveTunnel("tun-real-ws"))

            // First request: POST /edge/tunnels/tun-real-ws/accept
            val reqAccept = wsServer.takeRequest(5, TimeUnit.SECONDS)
            assertNotNull(reqAccept)
            assertEquals("/edge/tunnels/tun-real-ws/accept", reqAccept.target)

            // Second request: GET /edge/tunnel/ws with X-Edge-Tunnel-Token header ONLY (never query!)
            val reqWs = wsServer.takeRequest(5, TimeUnit.SECONDS)
            assertNotNull(reqWs)
            receivedUpgradePath.set(reqWs.target)
            for (name in reqWs.headers.names()) {
                receivedUpgradeHeaders[name.lowercase()] = reqWs.headers[name].orEmpty()
            }
            assertEquals("/edge/tunnel/ws", receivedUpgradePath.get())
            assertFalse(receivedUpgradePath.get().contains("secret-one-time-tok"))
            assertEquals("Bearer device-bearer-tok", receivedUpgradeHeaders["authorization"])
            assertEquals("tun-real-ws", receivedUpgradeHeaders["x-edge-tunnel-id"])
            assertEquals("secret-one-time-tok", receivedUpgradeHeaders["x-edge-tunnel-token"])
            assertEquals("pe-1", receivedUpgradeHeaders["x-edge-pairing-epoch"])
            assertEquals("net:wifi:real", receivedUpgradeHeaders["x-edge-network-epoch"])

            waitUntil { receivedPongNonce.get() == expectedNonce }
            assertEquals(EdgeTunnelState.ACTIVE, manager.snapshot().primaryActive?.state)

            manager.closeTunnel("tun-real-ws", "user_stopped")
            assertEquals(0, manager.activeNonTerminalCount)
            assertFalse(manager.hasWatchdogRunning)
        } finally {
            scope.cancel()
            runCatching { serverWsRef.get()?.cancel() }
            runCatching { wsServer.close() }
        }
    }

    // =========================================================================
    // 8. Compliant Per-Tunnel Background Keep-Alive (`Edge-Tunnel-Keepalive-Spec-8010.md` §1.4)
    // =========================================================================

    @Test
    fun keepAliveOptedInSurvivesBackgroundAndLockWhilePendingAndForegroundOnlyRevokeImmediately() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(10_000L)
            val tracker = TrackingSocketFactory()
            val binding = FakeWifiBinding(networkEpoch = "net:wifi:ka1", socketFactory = tracker)
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { binding },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            val openGate = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
            manager.onGateChanged(openGate)
            manager.updateBackgroundService(true)

            // 1) Approve tun-ka WITH keepAliveInBackground = true
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-ka", "net:wifi:ka1"))
            assertTrue(manager.approveTunnel("tun-ka", keepAliveInBackground = true))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-ka" }
            val wsKa = fakeWsConnector.openLast()

            // 2) Approve sibling tun-fg WITHOUT keepAliveInBackground (default false)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-fg", "net:wifi:ka1"))
            assertTrue(manager.approveTunnel("tun-fg", keepAliveInBackground = false))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-fg" }
            val wsFg = fakeWsConnector.openLast()
            assertEquals(2, manager.snapshot().activeTunnels.size)

            // Background app -> foreground-only sibling MUST revoke immediately (`app_backgrounded`), opted-in survives!
            manager.onGateChanged(openGate.copy(isForeground = false))
            assertTrue(wsFg.closed.get(), "foreground-only sibling must close immediately on background")
            assertFalse(wsKa.closed.get(), "opted-in tunnel with active service must survive background")
            assertEquals(listOf("tun-ka"), manager.snapshot().activeTunnels.map { it.tunnelId })
            assertTrue(manager.snapshot().activeTunnels.single().keepAliveInBackground)

            // Also lock device while backgrounded -> opted-in still survives while service is active
            manager.onGateChanged(openGate.copy(isForeground = false, isDeviceUnlocked = false))
            assertFalse(wsKa.closed.get(), "opted-in tunnel with active service must survive screen lock")
            assertEquals(1, manager.activeNonTerminalCount)

            // New pending request while locked/backgrounded MUST still be rejected immediately (zero background approval!)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-new-bg", "net:wifi:ka1"))
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-new-bg" && it.second["errorCode"]?.jsonPrimitive?.content == "approval_unavailable" } }

            // Return to foreground, queue a pending request, then background -> pending MUST immediately clear while opted-in survives!
            manager.onGateChanged(openGate)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-pending", "net:wifi:ka1"))
            assertEquals("tun-pending", manager.snapshot().pendingApproval?.tunnelId)
            manager.onGateChanged(openGate.copy(isForeground = false))
            assertNull(manager.snapshot().pendingApproval, "pending request must always clear on background")
            assertEquals(listOf("tun-ka"), manager.snapshot().activeTunnels.map { it.tunnelId })

            // Flip backgroundServiceActive true -> false while backgrounded -> IMMEDIATE revoke (`background_service_stopped`) + 0 further frames!
            manager.updateBackgroundService(false)
            assertTrue(wsKa.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("background_service_stopped", manager.snapshot().lastCloseReason)
            wsKa.deliverFromServer(EdgeTunnelCodec.encodePing(77L))
            assertNull(wsKa.pollFrame(streamId = 0L, timeoutMs = 100L), "must deliver zero frames after background_service_stopped")
            assertFalse(manager.hasWatchdogRunning)
            assertEquals(0, tracker.openCount.get())
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun keepAliveWithoutServiceRevokesFailClosedAndStillObeysAllHardRevocations() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            val clock = FakeBootClock(10_000L)
            val localPerm = java.util.concurrent.atomic.AtomicReference("granted")
            var currentBinding = FakeWifiBinding(
                networkEpoch = "net:wifi:ka2",
                socketFactory = TrackingSocketFactory(),
                localPermissionProvider = { localPerm.get() },
            )
            val fakeHttp = FakeTunnelHttpTransport()
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)
            val openGate = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { currentBinding },
                bootMonoMs = clock::now,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            manager.onGateChanged(openGate)

            // 1) Opted-in WITHOUT backgroundServiceActive -> fail-closed immediate revoke on background!
            manager.updateBackgroundService(false)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-nosvc", "net:wifi:ka2"))
            assertTrue(manager.approveTunnel("tun-nosvc", keepAliveInBackground = true))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-nosvc" }
            val wsNoSvc = fakeWsConnector.openLast()
            manager.onGateChanged(openGate.copy(isForeground = false))
            assertTrue(wsNoSvc.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("app_backgrounded", manager.snapshot().lastCloseReason)

            // Helper to start an opted-in tunnel with active service and put app in background
            suspend fun startBackgroundOptedIn(id: String, ttlSec: Int = 300, idleSec: Int = 180): FakeWsSocket {
                manager.onGateChanged(openGate)
                manager.updateBackgroundService(true)
                val netEpoch = checkNotNull(currentBinding.networkEpoch)
                manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest(id, netEpoch, ttlSec = ttlSec, idleSec = idleSec))
                assertTrue(manager.approveTunnel(id, keepAliveInBackground = true))
                waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == id }
                val ws = fakeWsConnector.openLast()
                manager.onGateChanged(openGate.copy(isForeground = false, isDeviceUnlocked = false))
                assertEquals(1, manager.activeNonTerminalCount)
                return ws
            }

            // 2) edgeEnabled = false -> revokes immediately
            val wsEdgeOff = startBackgroundOptedIn("tun-edge-off")
            manager.onGateChanged(openGate.copy(enabled = false, isForeground = false, isDeviceUnlocked = false))
            assertTrue(wsEdgeOff.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals(EdgeErrorCode.EDGE_DISABLED.wire, manager.snapshot().lastCloseReason)

            // 3) networkEpoch change -> revokes immediately
            val wsNet = startBackgroundOptedIn("tun-net")
            currentBinding = FakeWifiBinding(
                networkEpoch = "net:wifi:ka2-b",
                socketFactory = TrackingSocketFactory(),
                localPermissionProvider = { localPerm.get() },
            )
            manager.onNetworkChanged()
            assertTrue(wsNet.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("network_changed", manager.snapshot().lastCloseReason)

            // 4) localNetwork = denied -> revokes immediately
            val wsPerm = startBackgroundOptedIn("tun-perm")
            localPerm.set("denied")
            manager.onWake()
            assertTrue(wsPerm.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals(EdgeErrorCode.EDGE_PERMISSION_DENIED.wire, manager.snapshot().lastCloseReason)
            localPerm.set("granted")

            // 5) user_stopped -> revokes immediately
            val wsStop = startBackgroundOptedIn("tun-stop")
            manager.closeAll("user_stopped", notifyServer = true)
            assertTrue(wsStop.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("user_stopped", manager.snapshot().lastCloseReason)

            // 6) Monotonic elapsedRealtime() TTL expiry -> revokes immediately
            val wsTtl = startBackgroundOptedIn("tun-ttl", ttlSec = 60, idleSec = 30)
            clock.advance(61_000L)
            wsTtl.deliverFromServer(EdgeTunnelCodec.encodePing(1L))
            assertTrue(wsTtl.closed.get())
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("ttl_expired", manager.snapshot().lastCloseReason)

            // 7) Untrusted clock (moves backwards) -> clock_untrusted immediately
            var rawClock = 500_000L
            val mClk = EdgeTunnelManager(scope, { currentBinding }, bootMonoMs = { rawClock }, wsConnector = fakeWsConnector, watchdogIntervalMs = 50_000L)
            mClk.onGateChanged(openGate)
            mClk.updateBackgroundService(true)
            val netEpochNow = checkNotNull(currentBinding.networkEpoch)
            mClk.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-clk-bg", netEpochNow))
            assertTrue(mClk.approveTunnel("tun-clk-bg", keepAliveInBackground = true))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-clk-bg" }
            val wsClk = fakeWsConnector.openLast()
            mClk.onGateChanged(openGate.copy(isForeground = false))
            assertEquals(1, mClk.activeNonTerminalCount)
            rawClock = 499_000L
            mClk.onWake()
            assertTrue(wsClk.closed.get())
            assertEquals(0, mClk.activeNonTerminalCount)
            assertEquals("clock_untrusted", mClk.snapshot().lastCloseReason)
            assertFalse(mClk.hasWatchdogRunning)

            // 7b) Active tunnel `expiresAt` MUST reflect remaining TTL (300s), NOT the 30s approval-window `request.expiresAt` (#8023 K3 / #8024 ②)
            val wallTtl = AtomicLong(2_000_000_000_000L)
            val monoTtl = FakeBootClock(20_000L)
            val mTtl = EdgeTunnelManager(
                scope = scope,
                networkProvider = { currentBinding },
                bootMonoMs = monoTtl::now,
                wallNowMs = wallTtl::get,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 50_000L,
            )
            mTtl.onGateChanged(openGate)
            val approvalWindowExp = wallTtl.get() + 30_000L // Daemon sends 30s approval deadline in tunnel_open_requested
            mTtl.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-ttl-exp", "pe-1", netEpochNow, "Mac", "Term", ttlSec = 300, idleTimeoutSec = 180, expiresAt = approvalWindowExp),
            )
            assertEquals(approvalWindowExp, mTtl.snapshot().pendingApproval?.expiresAt)
            // Approve at +5s -> active tunnel expiresAt MUST be ~+300s from approval (not +25s left of approval window!)
            monoTtl.advance(5_000L)
            wallTtl.addAndGet(5_000L)
            assertTrue(mTtl.approveTunnel("tun-ttl-exp", keepAliveInBackground = true))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-ttl-exp" }
            fakeWsConnector.openLast()
            monoTtl.advance(10_000L)
            wallTtl.addAndGet(10_000L)
            val activeRemainingWallMs = (mTtl.snapshot().primaryActive!!.expiresAt - wallTtl.get())
            assertEquals(290_000L, activeRemainingWallMs, "active expiresAt must track remaining TTL (290s), not 30s approval deadline")
            mTtl.closeAll("done", notifyServer = false)

            // 8) App Lock (`isAppUnlocked = false`) IMMEDIATELY revokes opted-in background tunnel (`device_locked`; Rev 2 §1.2 / #8016 ①)
            val wsAppLock = startBackgroundOptedIn("tun-app-lock")
            manager.onGateChanged(openGate.copy(isForeground = false, isDeviceUnlocked = true, isAppUnlocked = false))
            assertTrue(wsAppLock.closed.get(), "App Lock must immediately revoke even opted-in background tunnels")
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals("device_locked", manager.snapshot().lastCloseReason)

            // 9) In-flight approval race (Rev 2 §0.1, §1.4 #3):
            // 9a) User taps Allow (keepAlive=true), WS handshake still in OPENING when app backgrounds -> aborts immediately; late onOpen MUST NOT activate!
            manager.onGateChanged(openGate)
            manager.updateBackgroundService(true)
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-inflight-ws", netEpochNow))
            assertTrue(manager.approveTunnel("tun-inflight-ws", keepAliveInBackground = true))
            waitUntil { fakeWsConnector.lastHeaders["X-Edge-Tunnel-Id"] == "tun-inflight-ws" }
            assertEquals(EdgeTunnelState.OPENING, manager.snapshot().primaryActive?.state)
            manager.onGateChanged(openGate.copy(isForeground = false))
            assertEquals(0, manager.activeNonTerminalCount, "in-flight OPENING approval must abort on background")
            // Late onOpen arrives after background abort -> MUST close WS and NEVER resurrect tunnel!
            val lateWs = fakeWsConnector.openLast()
            assertTrue(lateWs.closed.get(), "late onOpen after abort must immediately close WS")
            assertEquals(0, manager.activeNonTerminalCount)

            // 9b) User taps Allow, Stop fires while HTTP /accept is still suspended -> late /accept reply MUST NOT connect WS or resurrect!
            val acceptRelease = kotlinx.coroutines.CompletableDeferred<Unit>()
            val delayedHttp = object : HTTPTransport {
                override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                    if (request.url.endsWith("/accept")) {
                        acceptRelease.await()
                        return """{"ok":true,"tunnelId":"tun-inflight-http","attachToken":"tok-late","wsPath":"/edge/tunnel/ws","expiresAt":0,"idleTimeoutSec":180}""".toByteArray() to HTTPResponse(200)
                    }
                    return """{"ok":true}""".toByteArray() to HTTPResponse(200)
                }
                override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T =
                    read(HTTPResponse(200), emptyFlow())
            }
            val delayedApi = makeApi(delayedHttp)
            val beforeConnects = fakeWsConnector.connectCount.get()
            manager.onGateChanged(openGate)
            manager.onTunnelOpenRequested(delayedApi, "fp1", "pe-1", sampleRequest("tun-inflight-http", netEpochNow))
            assertTrue(manager.approveTunnel("tun-inflight-http", keepAliveInBackground = true))
            assertEquals(EdgeTunnelState.ACCEPTED, manager.snapshot().primaryActive?.state)
            // Repeated Stop while /accept is in flight is idempotent
            manager.closeAll("user_stopped", notifyServer = true)
            manager.closeAll("user_stopped", notifyServer = true)
            acceptRelease.complete(Unit)
            kotlinx.coroutines.delay(80L)
            assertEquals(beforeConnects, fakeWsConnector.connectCount.get(), "late /accept reply after Stop must NOT open WS")
            assertEquals(0, manager.activeNonTerminalCount)
            assertFalse(manager.hasWatchdogRunning)
        } finally {
            scope.cancel()
        }
    }

    // =========================================================================
    // 10. Opt-In Cellular / Public Egress (`#8076`, `#8081 ①–③`, `#8083 1)–5)`)
    // =========================================================================

    @Test
    fun publicEgressDefaultOffAndCellularPublicOnlyAclsAndDial(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val echoServer = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        val echoPort = echoServer.localPort
        val echoThread = Thread {
            while (!echoServer.isClosed) {
                val client = try { echoServer.accept() } catch (_: Throwable) { break }
                Thread {
                    client.use { s ->
                        val buf = ByteArray(1024)
                        val n = s.getInputStream().read(buf)
                        if (n > 0) {
                            s.getOutputStream().write(buf, 0, n)
                            s.getOutputStream().flush()
                        }
                    }
                }.start()
            }
        }.apply { isDaemon = true; start() }

        try {
            val clock = FakeBootClock(10_000L)
            val wall = AtomicLong(System.currentTimeMillis())
            val fakeHttp = FakeTunnelHttpTransport(echoEgressMode = true)
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val defaultFactory = TrackingSocketFactory()
            val lockdown = AtomicBoolean(false)
            val dnsResults = java.util.concurrent.atomic.AtomicReference<List<InetAddress>>(emptyList())
            val cellularBinding = FakeCellularBinding(
                networkEpoch = "net:cellular:cell-1",
                socketFactory = defaultFactory,
                localIps = setOf("100.70.1.9", "198.51.100.77", "203.0.113.5", "8.8.4.4"),
                vpnLockdownProvider = { lockdown.get() },
                resolveProvider = { dnsResults.get() },
                transport = "cellular",
            )

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { cellularBinding },
                forbiddenPortsProvider = { setOf(4713, 4714) },
                bootMonoMs = clock::now,
                wallNowMs = wall::get,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 60_000L,
                testAllowedPublicLoopbackTargets = setOf("127.0.0.1"),
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

            // 1) Default OFF: cellular request is immediately denied `edge_wifi_unavailable` (exact v1.8.8 behavior).
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-cell-off", "pe-1", "net:cellular:cell-1", "Mac", "Term", 300, 180, wall.get() + 60_000L),
            )
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-cell-off" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_wifi_unavailable" } }

            // 2) Enable Settings master switch -> cellular with explicit dnsServer MUST fail `edge_bad_request` (#8083 3).
            manager.updateAllowPublicEgress(true)
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-cell-dns", "pe-1", "net:cellular:cell-1", "Mac", "Term", 300, 180, wall.get() + 60_000L, dnsServer = "192.168.1.1"),
            )
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-cell-dns" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_bad_request" } }

            // 3) Cellular VPN lockdown (with wifiInfo == null) MUST immediately fail `edge_vpn_lockdown` (#8083 1).
            lockdown.set(true)
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-cell-lockdown", "pe-1", "net:cellular:cell-1", "Mac", "Term", 300, 180, wall.get() + 60_000L),
            )
            assertNull(manager.snapshot().pendingApproval)
            waitUntil { fakeHttp.acceptCalls.any { it.first == "tun-cell-lockdown" && it.second["errorCode"]?.jsonPrimitive?.content == "edge_vpn_lockdown" } }
            lockdown.set(false)

            // 4) Cellular request succeeds even with localNetworkPermission="denied" -> enters PUBLIC_ONLY pending with allowedSubnet=null!
            manager.onTunnelOpenRequested(
                api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-cell-ok", "pe-1", "net:cellular:cell-1", "Mac Studio", "ssh-pub", 300, 180, wall.get() + 60_000L),
            )
            val pending = manager.snapshot().pendingApproval
            assertNotNull(pending)
            assertEquals(EdgeTunnelEgressMode.PUBLIC_ONLY, pending.egressMode)
            assertNull(pending.allowedSubnet)
            assertEquals("cellular", pending.networkTransport)
            assertFalse(pending.canOptIntoPublicEgress)

            assertTrue(manager.approveTunnel("tun-cell-ok", expectedPublicEgressEpoch = pending.publicEgressEpoch))
            waitUntil { fakeWsConnector.connectCount.get() == 1 }
            val acceptBody = fakeHttp.acceptCalls.last { it.first == "tun-cell-ok" }.second
            assertEquals("public_only", acceptBody["egressMode"]?.jsonPrimitive?.content)
            assertNull(acceptBody["allowedSubnet"], "public_only must NOT send a fake allowedSubnet")
            val ws = fakeWsConnector.openLast()
            assertEquals(EdgeTunnelEgressMode.PUBLIC_ONLY, manager.snapshot().primaryActive?.egressMode)

            // 5) Live TCP dial over default socketFactory + round-trip data + peer IP/port check!
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("127.0.0.1", echoPort, "ipv4")))
            val okFrame = assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(1L))
            assertEquals("127.0.0.1", okFrame.payload.connectedIp)
            assertEquals(echoPort, okFrame.payload.connectedPort)
            assertTrue(defaultFactory.createdCount.get() >= 1)
            ws.deliverFromServer(EdgeTunnelCodec.encodeData(1L, "hello-public".toByteArray()))
            val dataFrame = assertIs<EdgeTunnelCodec.Frame.Data>(ws.awaitFrame(1L))
            assertEquals("hello-public", String(dataFrame.data))
            ws.deliverFromServer(EdgeTunnelCodec.encodeRst(1L, EdgeTunnelRstReason.EOF))

            // 6) Hard ACLs on PUBLIC_ONLY: block RFC1918, ULA, metadata, CGNAT, Fake-IP, multicast, broadcast, own localIps, forbiddenPorts, .localhost, .local, ::ffff:
            val blockedOpens = listOf(
                EdgeTunnelOpenPayload("192.168.1.1", 80, "ipv4"),
                EdgeTunnelOpenPayload("10.0.0.1", 22, "ipv4"),
                EdgeTunnelOpenPayload("172.16.0.1", 443, "ipv4"),
                EdgeTunnelOpenPayload("fd00::10", 80, "ipv6"),
                EdgeTunnelOpenPayload("169.254.169.254", 80, "ipv4"),
                EdgeTunnelOpenPayload("100.100.100.200", 80, "ipv4"),
                EdgeTunnelOpenPayload("fd00:ec2::254", 80, "ipv6"),
                EdgeTunnelOpenPayload("fe80::1", 80, "ipv6"),
                EdgeTunnelOpenPayload("100.64.0.1", 80, "ipv4"),
                EdgeTunnelOpenPayload("198.18.0.1", 443, "ipv4"),
                EdgeTunnelOpenPayload("224.0.0.1", 80, "ipv4"),
                EdgeTunnelOpenPayload("255.255.255.255", 80, "ipv4"),
                EdgeTunnelOpenPayload("::ffff:1.1.1.1", 443, "ipv6"),
                EdgeTunnelOpenPayload("8.8.4.4", 443, "ipv4"), // in cellular localInterfaceIps (#8083 2)
                EdgeTunnelOpenPayload("1.1.1.1", 4713, "ipv4"), // paired control port
                EdgeTunnelOpenPayload("localhost", 80, "domain"),
                EdgeTunnelOpenPayload("api.localhost", 80, "domain"),
                EdgeTunnelOpenPayload("printer.local", 9100, "domain"),
            )
            var sid = 2L
            for (payload in blockedOpens) {
                ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, payload))
                val err = assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws.awaitFrame(sid), "expected acl_denied for $payload")
                assertEquals(EdgeTunnelOpenErrorCode.ACL_DENIED.wire, err.payload.code, "payload=$payload")
                sid++
            }

            // 7) Mixed DNS answers (public + Fake-IP or public + RFC1918) MUST reject entire OPEN with acl_denied (#8083 3).
            dnsResults.set(listOf(InetAddress.getByName("1.1.1.1"), InetAddress.getByName("198.18.0.2")))
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, EdgeTunnelOpenPayload("mixed-fake.example.com", 443, "domain")))
            assertEquals(EdgeTunnelOpenErrorCode.ACL_DENIED.wire, assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws.awaitFrame(sid)).payload.code)
            sid++

            dnsResults.set(listOf(InetAddress.getByName("1.1.1.1"), InetAddress.getByName("192.168.1.5")))
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, EdgeTunnelOpenPayload("mixed-lan.example.com", 443, "domain")))
            assertEquals(EdgeTunnelOpenErrorCode.ACL_DENIED.wire, assertIs<EdgeTunnelCodec.Frame.OpenErr>(ws.awaitFrame(sid)).payload.code)
            sid++

            // Pure public DNS answer pointing at test loopback server succeeds!
            dnsResults.set(listOf(InetAddress.getByName("127.0.0.1")))
            ws.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, EdgeTunnelOpenPayload("ok.example.com", echoPort, "domain")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(ws.awaitFrame(sid))
            ws.deliverFromServer(EdgeTunnelCodec.encodeRst(sid, EdgeTunnelRstReason.EOF))

            // 8) Same cellular networkEpoch refresh does NOT spuriously drop PUBLIC_ONLY; VPN lockdown mid-session revokes immediately (#8083 1).
            manager.onNetworkChanged()
            assertEquals(1, manager.activeNonTerminalCount)
            lockdown.set(true)
            manager.onWake()
            assertEquals(0, manager.activeNonTerminalCount)
            assertEquals(EdgeErrorCode.EDGE_VPN_LOCKDOWN.wire, manager.snapshot().lastCloseReason)
            assertTrue(ws.closed.get())
            waitUntil { defaultFactory.openCount.get() == 0 }
        } finally {
            runCatching { echoServer.close() }
            echoThread.interrupt()
            scope.cancel()
        }
    }

    @Test
    fun wifiLanAndPublicDualRoutingSettingsRevocationEpochGuardAndBackwardCompat(): Unit = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val echoServer = ServerSocket(0, 16, InetAddress.getByName("127.0.0.1"))
        val echoPort = echoServer.localPort
        val echoThread = Thread {
            while (!echoServer.isClosed) {
                val client = try { echoServer.accept() } catch (_: Throwable) { break }
                Thread {
                    client.use { s ->
                        val buf = ByteArray(1024)
                        val n = s.getInputStream().read(buf)
                        if (n > 0) {
                            s.getOutputStream().write(buf, 0, n)
                            s.getOutputStream().flush()
                        }
                    }
                }.start()
            }
        }.apply { isDaemon = true; start() }

        try {
            val clock = FakeBootClock(10_000L)
            val wall = AtomicLong(System.currentTimeMillis())
            val fakeHttp = FakeTunnelHttpTransport(echoEgressMode = true)
            val fakeWsConnector = FakeWsConnector()
            val api = makeApi(fakeHttp)

            val wifiFactory = TrackingSocketFactory()
            val publicFactory = TrackingSocketFactory()
            val dualBinding = FakeDualRouteWifiBinding(
                networkEpoch = "net:wifi:dual-1",
                defaultSocketFactory = publicFactory,
                wifiOnlySocketFactory = wifiFactory,
            )

            val manager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { dualBinding },
                forbiddenPortsProvider = { setOf(4713, 4714) },
                bootMonoMs = clock::now,
                wallNowMs = wall::get,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 60_000L,
                testAllowedLoopbackTargets = emptySet(),
                testAllowedPublicLoopbackTargets = setOf("127.0.0.1"),
            )
            manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            manager.updateAllowPublicEgress(true)

            // 1) Epoch bounce guard (#8081 ①, #8083 5): Wi-Fi pending tunnel + OFF -> ON invalidates stale opt-in click!
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-wifi-epoch", "net:wifi:dual-1"))
            val p0 = manager.snapshot().pendingApproval!!
            assertEquals(EdgeTunnelEgressMode.LAN_ONLY, p0.egressMode)
            assertTrue(p0.canOptIntoPublicEgress)
            val staleEpoch = p0.publicEgressEpoch

            manager.updateAllowPublicEgress(false)
            val pOff = manager.snapshot().pendingApproval!!
            assertFalse(pOff.canOptIntoPublicEgress)
            assertTrue(pOff.publicEgressEpoch > staleEpoch)

            manager.updateAllowPublicEgress(true)
            val pOnAgain = manager.snapshot().pendingApproval!!
            assertTrue(pOnAgain.canOptIntoPublicEgress)
            assertTrue(pOnAgain.publicEgressEpoch > pOff.publicEgressEpoch)

            // Stale delayed click with old epoch MUST return false and NOT activate!
            assertFalse(manager.approveTunnel("tun-wifi-epoch", allowPublicEgress = true, expectedPublicEgressEpoch = staleEpoch))
            assertEquals(EdgeTunnelState.PENDING_APPROVAL, manager.snapshot().pendingApproval?.state)

            // Fresh approval with current epoch activates LAN_AND_PUBLIC!
            assertTrue(manager.approveTunnel("tun-wifi-epoch", allowPublicEgress = true, expectedPublicEgressEpoch = pOnAgain.publicEgressEpoch))
            waitUntil { fakeWsConnector.connectCount.get() == 1 }
            val wsDual = fakeWsConnector.openLast()
            assertEquals(EdgeTunnelEgressMode.LAN_AND_PUBLIC, manager.snapshot().activeTunnels.first { it.tunnelId == "tun-wifi-epoch" }.egressMode)

            // Verify LAN_AND_PUBLIC routes public IP over default socketFactory (NOT wifiFactory!) and blocks out-of-subnet private IP (10.0.0.5) & CGNAT & Fake-IP!
            assertEquals(true, manager.classifyAllowedTargetRoute(EdgeSsrfGuard.normalizeIp("192.168.31.10")!!, EdgeTunnelEgressMode.LAN_AND_PUBLIC, dualBinding.wifiInfo(), setOf("192.168.31.42")))
            assertEquals(false, manager.classifyAllowedTargetRoute(EdgeSsrfGuard.normalizeIp("1.1.1.1")!!, EdgeTunnelEgressMode.LAN_AND_PUBLIC, dualBinding.wifiInfo(), setOf("192.168.31.42")))
            assertNull(manager.classifyAllowedTargetRoute(EdgeSsrfGuard.normalizeIp("10.0.0.5")!!, EdgeTunnelEgressMode.LAN_AND_PUBLIC, dualBinding.wifiInfo(), setOf("192.168.31.42")))
            assertNull(manager.classifyAllowedTargetRoute(EdgeSsrfGuard.normalizeIp("100.64.0.1")!!, EdgeTunnelEgressMode.LAN_AND_PUBLIC, dualBinding.wifiInfo(), setOf("192.168.31.42")))
            assertNull(manager.classifyAllowedTargetRoute(EdgeSsrfGuard.normalizeIp("198.18.0.1")!!, EdgeTunnelEgressMode.LAN_AND_PUBLIC, dualBinding.wifiInfo(), setOf("192.168.31.42")))

            val beforeWifiCreates = wifiFactory.createdCount.get()
            wsDual.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("127.0.0.1", echoPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(wsDual.awaitFrame(1L))
            assertEquals(beforeWifiCreates, wifiFactory.createdCount.get(), "public target must dial via default route, NOT wifiSocketFactory")
            assertTrue(publicFactory.createdCount.get() >= 1)
            wsDual.deliverFromServer(EdgeTunnelCodec.encodeRst(1L, EdgeTunnelRstReason.EOF))

            // 2) Coexist 1 LAN_ONLY active tunnel + 1 LAN_AND_PUBLIC active tunnel -> master switch OFF revokes ONLY LAN_AND_PUBLIC, sparing LAN_ONLY!
            manager.onTunnelOpenRequested(api, "fp1", "pe-1", sampleRequest("tun-lan-only", "net:wifi:dual-1"))
            assertTrue(manager.approveTunnel("tun-lan-only", allowPublicEgress = false))
            waitUntil { fakeWsConnector.connectCount.get() == 2 }
            val wsLanOnly = fakeWsConnector.openLast()
            assertEquals(2, manager.snapshot().activeTunnels.size)

            manager.updateAllowPublicEgress(false)
            assertTrue(wsDual.closed.get(), "LAN_AND_PUBLIC must close immediately when master switch turns OFF")
            assertFalse(wsLanOnly.closed.get(), "LAN_ONLY tunnel must stay untouched when master switch turns OFF")
            assertEquals(listOf("tun-lan-only"), manager.snapshot().activeTunnels.map { it.tunnelId })
            assertEquals("egress_disabled", manager.snapshot().lastCloseReason)
            waitUntil { fakeHttp.closeCalls.any { it.first == "tun-wifi-epoch" && it.second["reason"]?.jsonPrimitive?.content == "egress_disabled" } }
            manager.closeTunnel("tun-lan-only")

            // 3) In-flight ACCEPTED revocation across OFF -> ON bounce (#8081 ①, #8083 5): late /accept MUST NOT activate!
            val acceptEntered = java.util.concurrent.CountDownLatch(1)
            val acceptRelease = java.util.concurrent.CountDownLatch(1)
            val pausedHttp = FakeTunnelHttpTransport(echoEgressMode = true, onAcceptPause = {
                acceptEntered.countDown()
                acceptRelease.await(3, TimeUnit.SECONDS)
            })
            val pausedApi = makeApi(pausedHttp)
            manager.updateAllowPublicEgress(true)
            manager.onTunnelOpenRequested(pausedApi, "fp1", "pe-1", sampleRequest("tun-inflight-bounce", "net:wifi:dual-1"))
            val pBounce = manager.snapshot().pendingApproval!!
            assertTrue(manager.approveTunnel("tun-inflight-bounce", allowPublicEgress = true, expectedPublicEgressEpoch = pBounce.publicEgressEpoch))
            assertTrue(acceptEntered.await(3, TimeUnit.SECONDS))
            // Bounce OFF -> ON while /accept is in flight!
            manager.updateAllowPublicEgress(false)
            manager.updateAllowPublicEgress(true)
            val wsCountBeforeRelease = fakeWsConnector.connectCount.get()
            acceptRelease.countDown()
            waitUntil { pausedHttp.closeCalls.any { it.first == "tun-inflight-bounce" } }
            assertEquals(wsCountBeforeRelease, fakeWsConnector.connectCount.get(), "late /accept callback after OFF->ON bounce must NEVER attach WS")
            assertEquals(0, manager.activeNonTerminalCount)

            // 4) Two-way backward compatibility (#8081 ③, #8083 4):
            // 4a) New phone -> Old v1.8.8 Daemon (omits egressMode): LAN_AND_PUBLIC downgrades to LAN_ONLY & blocks public!
            val oldDaemonHttp = FakeTunnelHttpTransport(echoEgressMode = false)
            val oldDaemonApi = makeApi(oldDaemonHttp)
            manager.onTunnelOpenRequested(oldDaemonApi, "fp1", "pe-1", sampleRequest("tun-old-daemon-wifi", "net:wifi:dual-1"))
            val pOld = manager.snapshot().pendingApproval!!
            assertTrue(manager.approveTunnel("tun-old-daemon-wifi", allowPublicEgress = true, expectedPublicEgressEpoch = pOld.publicEgressEpoch))
            waitUntil { fakeWsConnector.connectCount.get() == wsCountBeforeRelease + 1 }
            val wsOld = fakeWsConnector.openLast()
            assertEquals(EdgeTunnelEgressMode.LAN_ONLY, manager.snapshot().primaryActive?.egressMode, "missing egressMode from old Daemon must downgrade LAN_AND_PUBLIC -> LAN_ONLY")
            wsOld.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("1.1.1.1", 443, "ipv4")))
            assertEquals(EdgeTunnelOpenErrorCode.ACL_DENIED.wire, assertIs<EdgeTunnelCodec.Frame.OpenErr>(wsOld.awaitFrame(1L)).payload.code)
            manager.closeTunnel("tun-old-daemon-wifi")

            // 4b) #8084: PUBLIC_ONLY approved + old v1.8.8 Daemon reply (omits egressMode) -> MUST abort with `egress_unsupported`, NEVER open WS or fall back to LAN!
            val cellularOnlyBinding = FakeCellularBinding(
                networkEpoch = "net:cellular:old-daemon",
                socketFactory = publicFactory,
                transport = "cellular",
            )
            val oldCellManager = EdgeTunnelManager(
                scope = scope,
                networkProvider = { cellularOnlyBinding },
                bootMonoMs = clock::now,
                wallNowMs = wall::get,
                wsConnector = fakeWsConnector,
                watchdogIntervalMs = 60_000L,
            )
            oldCellManager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            oldCellManager.updateAllowPublicEgress(true)
            val wsBeforeOldCell = fakeWsConnector.connectCount.get()
            oldCellManager.onTunnelOpenRequested(
                oldDaemonApi, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-old-daemon-cell", "pe-1", "net:cellular:old-daemon", "Mac", "Term", 300, 180, wall.get() + 60_000L),
            )
            val pOldCell = oldCellManager.snapshot().pendingApproval!!
            assertEquals(EdgeTunnelEgressMode.PUBLIC_ONLY, pOldCell.egressMode)
            assertTrue(oldCellManager.approveTunnel("tun-old-daemon-cell", expectedPublicEgressEpoch = pOldCell.publicEgressEpoch))
            waitUntil { oldCellManager.activeNonTerminalCount == 0 && oldDaemonHttp.closeCalls.any { it.first == "tun-old-daemon-cell" } }
            assertEquals("egress_unsupported", oldCellManager.snapshot().lastCloseReason)
            assertEquals(wsBeforeOldCell, fakeWsConnector.connectCount.get(), "#8084: PUBLIC_ONLY + old Daemon must NEVER attach WS")
            assertTrue(oldCellManager.snapshot().activeTunnels.isEmpty())

            // 4b-real) #8084 / #8093: Realistic v1.8.8 Daemon returning HTTP 400 (`edge_bad_request` for missing allowedSubnet) on PUBLIC_ONLY ->
            // MUST record `public_egress_rejected` (distinct from generic `accept_failed`), increment `closeEventSeq`, and open 0 WS!
            val http400Daemon = FakeTunnelHttpTransport(
                acceptStatusOverride = { body ->
                    if (body["decision"]?.jsonPrimitive?.content == "approve" && body["allowedSubnet"] == null) 400 else 200
                },
            )
            val http400Api = makeApi(http400Daemon)
            val wsBefore400 = fakeWsConnector.connectCount.get()
            val seqBefore400 = oldCellManager.snapshot().closeEventSeq
            oldCellManager.onTunnelOpenRequested(
                http400Api, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-v188-400", "pe-1", "net:cellular:old-daemon", "Mac", "Term", 300, 180, wall.get() + 60_000L),
            )
            val p400 = oldCellManager.snapshot().pendingApproval!!
            assertTrue(oldCellManager.approveTunnel("tun-v188-400", expectedPublicEgressEpoch = p400.publicEgressEpoch))
            waitUntil { oldCellManager.activeNonTerminalCount == 0 && oldCellManager.snapshot().closeEventSeq > seqBefore400 }
            assertEquals("public_egress_rejected", oldCellManager.snapshot().lastCloseReason)
            assertEquals(wsBefore400, fakeWsConnector.connectCount.get(), "HTTP 400 on PUBLIC_ONLY must open 0 WS")
            assertTrue(oldCellManager.snapshot().activeTunnels.isEmpty())

            // Contrast: HTTP 400 on plain LAN_ONLY approval records generic `accept_failed` (NOT `public_egress_rejected`)!
            val lan400Daemon = FakeTunnelHttpTransport(
                acceptStatusOverride = { body -> if (body["decision"]?.jsonPrimitive?.content == "approve") 400 else 200 },
            )
            val lan400Api = makeApi(lan400Daemon)
            val seqBeforeLan400 = manager.snapshot().closeEventSeq
            manager.onTunnelOpenRequested(lan400Api, "fp1", "pe-1", sampleRequest("tun-lan-400", "net:wifi:dual-1"))
            assertTrue(manager.approveTunnel("tun-lan-400", allowPublicEgress = false))
            waitUntil { manager.activeNonTerminalCount == 0 && manager.snapshot().closeEventSeq > seqBeforeLan400 }
            assertEquals("accept_failed", manager.snapshot().lastCloseReason)

            // 4c) #8087: Denied PUBLIC_ONLY request never appears in activeTunnels or claims public egress approved.
            oldCellManager.onTunnelOpenRequested(
                oldDaemonApi, "fp1", "pe-1",
                EdgeTunnelOpenRequest("tun-cell-denied", "pe-1", "net:cellular:old-daemon", "Mac", "Term", 300, 180, wall.get() + 60_000L),
            )
            assertEquals(EdgeTunnelEgressMode.PUBLIC_ONLY, oldCellManager.snapshot().pendingApproval?.egressMode)
            oldCellManager.denyTunnel("tun-cell-denied")
            assertNull(oldCellManager.snapshot().pendingApproval)
            assertTrue(oldCellManager.snapshot().activeTunnels.isEmpty())
            assertEquals(EdgeErrorCode.EDGE_DENIED.wire, oldCellManager.snapshot().lastCloseReason)
            waitUntil { oldDaemonHttp.acceptCalls.any { it.first == "tun-cell-denied" && it.second["decision"]?.jsonPrimitive?.content == "deny" } }

            // 4d) Reconcile matrix: old Daemon omitting egressMode rejects PUBLIC_ONLY; server cannot escalate LAN_ONLY -> LAN_AND_PUBLIC!
            assertEquals(EdgeTunnelEgressMode.LAN_ONLY, EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.LAN_ONLY, null))
            assertEquals(EdgeTunnelEgressMode.LAN_ONLY, EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.LAN_AND_PUBLIC, null))
            assertNull(EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.PUBLIC_ONLY, null))
            assertNull(EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.LAN_ONLY, "lan_and_public"))
            assertNull(EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.LAN_ONLY, "public_only"))
            assertNull(EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.PUBLIC_ONLY, "lan_only"))
            assertNull(EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.LAN_AND_PUBLIC, "bogus"))
            assertEquals(EdgeTunnelEgressMode.LAN_AND_PUBLIC, EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.LAN_AND_PUBLIC, "lan_and_public"))
            assertEquals(EdgeTunnelEgressMode.PUBLIC_ONLY, EdgeTunnelManager.reconcileServerEgressMode(EdgeTunnelEgressMode.PUBLIC_ONLY, "public_only"))

            waitUntil { publicFactory.openCount.get() == 0 && wifiFactory.openCount.get() == 0 }
        } finally {
            runCatching { echoServer.close() }
            echoThread.interrupt()
            scope.cancel()
        }
    }

    @Test
    fun hotspotTunnelLanOnlyAndLanAndPublicAclRoutingAndInstantRevocation() = runBlocking {
        val echoServer = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val echoRunning = AtomicBoolean(true)
        val echoThread = Thread {
            while (echoRunning.get()) {
                val sock = runCatching { echoServer.accept() }.getOrNull() ?: break
                Thread {
                    runCatching {
                        sock.use { s ->
                            val buf = ByteArray(1024)
                            val n = s.getInputStream().read(buf)
                            if (n > 0) {
                                s.getOutputStream().write(buf, 0, n)
                                s.getOutputStream().flush()
                            }
                        }
                    }
                }.apply { isDaemon = true; start() }
            }
        }.apply { isDaemon = true; start() }

        class VirtualRedirectFactory(private val targetIp: String, private val redirectPort: Int) : SocketFactory() {
            val dialed = CopyOnWriteArrayList<String>()
            override fun createSocket(): Socket = object : Socket(java.net.Proxy.NO_PROXY) {
                private var virtualAddr: InetAddress? = null
                private var virtualPort: Int = -1
                override fun connect(endpoint: java.net.SocketAddress?, timeout: Int) {
                    val isa = endpoint as java.net.InetSocketAddress
                    val ip = EdgeSsrfGuard.normalizeIp(isa.address)?.ip ?: isa.address.hostAddress.orEmpty()
                    dialed.add("$ip:${isa.port}")
                    if (ip == targetIp) {
                        virtualAddr = isa.address
                        virtualPort = isa.port
                        super.connect(java.net.InetSocketAddress(InetAddress.getByName("127.0.0.1"), redirectPort), timeout)
                    } else {
                        throw java.net.ConnectException("refused: $ip")
                    }
                }
                override fun getInetAddress(): InetAddress? = virtualAddr ?: super.getInetAddress()
                override fun getPort(): Int = if (virtualPort > 0) virtualPort else super.getPort()
            }
            override fun createSocket(host: String?, port: Int) = error("unused")
            override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int) = error("unused")
            override fun createSocket(host: InetAddress?, port: Int) = error("unused")
            override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int) = error("unused")
        }

        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val clock = FakeBootClock(50_000L)
        val hotspotFactory = VirtualRedirectFactory("192.168.43.20", echoServer.localPort)
        val defaultFactory = VirtualRedirectFactory("1.1.1.1", echoServer.localPort)
        val hotspotDropped = AtomicBoolean(false)
        val curEpoch = java.util.concurrent.atomic.AtomicReference("net:cellular:hs-t1")

        val binding = object : EdgeNetworkBinding {
            override val networkEpoch: String? get() = curEpoch.get()
            override val socketFactory: SocketFactory get() = defaultFactory
            override val wifiSocketFactory: SocketFactory? = null
            override val hotspotSocketFactory: SocketFactory? get() = if (hotspotDropped.get()) null else hotspotFactory
            override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
            override fun isLost(): Boolean = false
            override fun isWifiLost(): Boolean = true
            override fun isHotspotLost(): Boolean = hotspotDropped.get()
            override fun networkTransport(): String = "cellular"
            override fun localNetworkPermission(): String = "granted"
            override fun localInterfaceIps(): Set<String> = emptySet() // Hotspot gateway IP must still be auto-blocked!
            override fun observeNetPath(): JsonObject = buildJsonObject {}
            override fun wifiInfo(): EdgeWifiInfo? = null
            override fun hotspotInfo(): EdgeHotspotInfo? = if (hotspotDropped.get()) {
                null
            } else {
                EdgeHotspotInfo(
                    available = true,
                    interfaceName = "ap0",
                    ipv4 = "192.168.43.1",
                    prefixLength = 24,
                    cidr = "192.168.43.0/24",
                )
            }
        }

        val wsConnector = FakeWsConnector()
        val http = FakeTunnelHttpTransport(echoEgressMode = true)
        val api = makeApi(http)
        val manager = EdgeTunnelManager(
            scope = scope,
            networkProvider = { binding },
            bootMonoMs = clock::now,
            wsConnector = wsConnector,
            watchdogIntervalMs = 50L,
        )
        manager.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
        manager.updateAllowPublicEgress(true)

        try {
            // 1) Hotspot dnsServer pointing to own gateway IP or broadcast MUST be denied immediately with edge_ssrf_blocked
            manager.onTunnelOpenRequested(api, "fp", "pe-1", sampleRequest("hs-bad-gw", "net:cellular:hs-t1", dnsServer = "192.168.43.1"))
            manager.onTunnelOpenRequested(api, "fp", "pe-1", sampleRequest("hs-bad-bc", "net:cellular:hs-t1", dnsServer = "192.168.43.255"))
            waitUntil { http.acceptCalls.size >= 2 }
            assertEquals("edge_ssrf_blocked", http.acceptCalls[0].second["errorCode"]!!.jsonPrimitive.content)
            assertEquals("edge_ssrf_blocked", http.acceptCalls[1].second["errorCode"]!!.jsonPrimitive.content)

            // 2) Hotspot LAN_ONLY tunnel: enters PENDING_APPROVAL with hotspot CIDR & isHotspotLan = true
            manager.onTunnelOpenRequested(api, "fp", "pe-1", sampleRequest("hs-lan", "net:cellular:hs-t1"))
            val pendingLan = assertNotNull(manager.snapshot().pendingApproval)
            assertEquals("192.168.43.0/24", pendingLan.allowedSubnet)
            assertEquals(EdgeTunnelEgressMode.LAN_ONLY, pendingLan.egressMode)
            assertTrue(pendingLan.isHotspotLan)
            assertTrue(pendingLan.canOptIntoPublicEgress)

            assertTrue(manager.approveTunnel("hs-lan", allowPublicEgress = false))
            waitUntil { wsConnector.connectCount.get() == 1 }
            val wsLan = wsConnector.openLast()
            waitUntil { manager.snapshot().activeTunnels.any { it.tunnelId == "hs-lan" && it.state == EdgeTunnelState.ACTIVE } }

            // 2a) Allowed hotspot downstream device dials strictly through hotspotSocketFactory!
            wsLan.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("192.168.43.20", echoServer.localPort, "ipv4")))
            val f1 = wsLan.awaitFrame(1L)
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(f1, "expected OpenOk for hotspot stream, got $f1 (dialed=${hotspotFactory.dialed})")
            assertEquals(listOf("192.168.43.20:${echoServer.localPort}"), hotspotFactory.dialed.toList())
            assertTrue(defaultFactory.dialed.isEmpty(), "LAN_ONLY hotspot stream must never dial default/cellular factory")

            // 2b) Own hotspot gateway, broadcast, network, out-of-subnet private, CGNAT, Fake-IP, and public all get ACL_DENIED
            val deniedHosts = listOf(
                "192.168.43.1",
                "192.168.43.255",
                "192.168.43.0",
                "192.168.1.10",
                "100.64.0.1",
                "198.18.0.1",
                "169.254.169.254",
                "1.1.1.1",
            )
            deniedHosts.forEachIndexed { idx, host ->
                val sid = 2L + idx
                wsLan.deliverFromServer(EdgeTunnelCodec.encodeOpen(sid, EdgeTunnelOpenPayload(host, 80, "ipv4")))
                val errFrame = assertIs<EdgeTunnelCodec.Frame.OpenErr>(wsLan.awaitFrame(sid))
                assertEquals(EdgeTunnelOpenErrorCode.ACL_DENIED.wire, errFrame.payload.code, "expected acl_denied for $host")
            }

            // 3) Second concurrent hotspot tunnel approved as LAN_AND_PUBLIC: routes hotspot to hotspotFactory and 1.1.1.1 to defaultFactory!
            manager.onTunnelOpenRequested(api, "fp", "pe-1", sampleRequest("hs-dual", "net:cellular:hs-t1"))
            val pendingDual = assertNotNull(manager.snapshot().pendingApproval)
            assertTrue(manager.approveTunnel("hs-dual", allowPublicEgress = true, expectedPublicEgressEpoch = pendingDual.publicEgressEpoch))
            waitUntil { wsConnector.connectCount.get() == 2 }
            val wsDual = wsConnector.openLast()
            waitUntil { manager.snapshot().activeTunnels.count { it.state == EdgeTunnelState.ACTIVE } == 2 }

            wsDual.deliverFromServer(EdgeTunnelCodec.encodeOpen(1L, EdgeTunnelOpenPayload("1.1.1.1", echoServer.localPort, "ipv4")))
            assertIs<EdgeTunnelCodec.Frame.OpenOk>(wsDual.awaitFrame(1L))
            assertEquals(listOf("1.1.1.1:${echoServer.localPort}"), defaultFactory.dialed.toList())

            // Turning public egress master switch OFF immediately revokes hs-dual (LAN_AND_PUBLIC) while keeping hs-lan (LAN_ONLY) alive!
            manager.updateAllowPublicEgress(false)
            assertEquals(listOf("hs-lan"), manager.snapshot().activeTunnels.map { it.tunnelId })

            // Turning hotspot OFF immediately revokes hs-lan!
            hotspotDropped.set(true)
            curEpoch.set("net:cellular:no-hs")
            manager.onNetworkChanged()
            assertTrue(manager.snapshot().activeTunnels.isEmpty(), "disabling hotspot must immediately revoke hotspot LAN tunnel")

            // 4) VPN-transport hotspot binding MUST NEVER allow upgrading to LAN_AND_PUBLIC (#8535 ②)
            hotspotDropped.set(false)
            curEpoch.set("net:vpn:hs-only")
            val vpnHotspotBinding = object : EdgeNetworkBinding by binding {
                override fun networkTransport(): String = "vpn"
            }
            val vpnMgr = EdgeTunnelManager(
                scope = scope,
                networkProvider = { vpnHotspotBinding },
                bootMonoMs = clock::now,
                wsConnector = wsConnector,
                watchdogIntervalMs = 50L,
            )
            vpnMgr.onGateChanged(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            vpnMgr.updateAllowPublicEgress(true)
            vpnMgr.onTunnelOpenRequested(api, "fp", "pe-1", sampleRequest("hs-vpn", "net:vpn:hs-only"))
            val pendingVpn = assertNotNull(vpnMgr.snapshot().pendingApproval)
            assertFalse(pendingVpn.canOptIntoPublicEgress, "vpn-transport hotspot must not offer public egress opt-in")
            assertFalse(
                vpnMgr.approveTunnel("hs-vpn", allowPublicEgress = true, expectedPublicEgressEpoch = pendingVpn.publicEgressEpoch),
                "vpn-transport hotspot must refuse upgrading to LAN_AND_PUBLIC",
            )
            vpnMgr.closeAll("test_done", notifyServer = false)
        } finally {
            manager.closeAll("test_done", notifyServer = false)
            echoRunning.set(false)
            echoServer.close()
            echoThread.interrupt()
            scope.cancel()
        }
    }

    // =========================================================================
    // Test Helpers & Fakes
    // =========================================================================

    private fun sampleRequest(
        tunnelId: String,
        networkEpoch: String,
        ttlSec: Int = 300,
        idleSec: Int = 180,
        dnsServer: String? = null,
    ) = EdgeTunnelOpenRequest(
        tunnelId = tunnelId,
        pairingEpoch = "pe-1",
        networkEpoch = networkEpoch,
        requesterName = "Mac mini",
        requesterLabel = "Terminal #1",
        ttlSec = ttlSec,
        idleTimeoutSec = idleSec,
        expiresAt = System.currentTimeMillis() + ttlSec * 1_000L,
        dnsServer = dnsServer,
    )

    private class FakeBootClock(initialMs: Long) {
        private val current = AtomicLong(initialMs)
        fun now(): Long = current.get()
        fun advance(deltaMs: Long) {
            current.addAndGet(deltaMs)
        }
    }

    private class TrackingSocketFactory : SocketFactory() {
        val openCount = AtomicInteger(0)
        val createdCount = AtomicInteger(0)
        @Volatile var writeGate: CountDownLatch? = null

        private fun wrap(): Socket {
            createdCount.incrementAndGet()
            openCount.incrementAndGet()
            val closedFlag = AtomicBoolean(false)
            return object : Socket() {
                override fun getOutputStream(): java.io.OutputStream {
                    val base = super.getOutputStream()
                    return object : java.io.FilterOutputStream(base) {
                        override fun write(b: ByteArray, off: Int, len: Int) {
                            writeGate?.await(5, TimeUnit.SECONDS)
                            out.write(b, off, len)
                        }

                        override fun write(b: Int) {
                            writeGate?.await(5, TimeUnit.SECONDS)
                            out.write(b)
                        }
                    }
                }

                override fun close() {
                    if (closedFlag.compareAndSet(false, true)) {
                        openCount.decrementAndGet()
                    }
                    super.close()
                }
            }
        }

        override fun createSocket(): Socket = wrap()
        override fun createSocket(host: String?, port: Int) = error("unused")
        override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int) = error("unused")
        override fun createSocket(host: InetAddress?, port: Int) = error("unused")
        override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int) = error("unused")
    }

    private class FakeWifiBinding(
        override val networkEpoch: String?,
        private val socketFactoryProvider: () -> SocketFactory,
        private val wifiIpv4: String = "192.168.31.42",
        private val wifiPrefix: Int = 24,
        private val wifiIpv6s: List<String> = emptyList(),
        private val dnsServers: List<String> = listOf("192.168.31.1"),
        private val vpnLockdown: Boolean = false,
        private val localPermissionProvider: () -> String = { "granted" },
        private val onResolveAll: () -> Unit = {},
    ) : EdgeNetworkBinding {
        constructor(
            networkEpoch: String?,
            socketFactory: SocketFactory,
            wifiIpv4: String = "192.168.31.42",
            wifiPrefix: Int = 24,
            wifiIpv6s: List<String> = emptyList(),
            dnsServers: List<String> = listOf("192.168.31.1"),
            vpnLockdown: Boolean = false,
            localPermissionProvider: () -> String = { "granted" },
            onResolveAll: () -> Unit = {},
        ) : this(networkEpoch, { socketFactory }, wifiIpv4, wifiPrefix, wifiIpv6s, dnsServers, vpnLockdown, localPermissionProvider, onResolveAll)

        private val lost = AtomicBoolean(false)
        override val socketFactory: SocketFactory get() = socketFactoryProvider()
        override val wifiSocketFactory: SocketFactory get() = socketFactoryProvider()
        override fun localNetworkPermission(): String = localPermissionProvider()

        override fun resolveAll(hostname: String): List<InetAddress> {
            onResolveAll()
            throw AssertionError("tunnel must NEVER call resolveAll/getaddrinfo")
        }

        override fun isLost(): Boolean = lost.get()
        override fun isWifiLost(): Boolean = lost.get()
        override fun localInterfaceIps(): Set<String> = setOf(wifiIpv4)
        override fun observeNetPath(): JsonObject = buildJsonObject {}
        override fun wifiInfo(): EdgeWifiInfo = EdgeWifiInfo(
            available = !lost.get(),
            interfaceName = "wlan0",
            ipv4 = wifiIpv4,
            prefixLength = wifiPrefix,
            cidr = EdgeSsrfGuard.ipv4SubnetCidr(wifiIpv4, wifiPrefix),
            ipv6 = wifiIpv6s,
            gateway = "192.168.31.1",
            dnsServers = dnsServers,
            vpnActive = false,
            vpnLockdown = vpnLockdown,
        )

        override fun bindWifiDatagramSocket(socket: DatagramSocket) {
            // No-op on loopback JVM tests.
        }
    }

    private class FakeCellularBinding(
        override val networkEpoch: String?,
        override val socketFactory: SocketFactory,
        private val localIps: Set<String> = emptySet(),
        private val vpnLockdownProvider: () -> Boolean = { false },
        private val resolveProvider: (String) -> List<InetAddress> = { emptyList() },
        private val transport: String = "cellular",
    ) : EdgeNetworkBinding {
        private val lost = AtomicBoolean(false)
        override val wifiSocketFactory: SocketFactory? = null
        override fun resolveAll(hostname: String): List<InetAddress> = resolveProvider(hostname)
        override fun isLost(): Boolean = lost.get()
        override fun isWifiLost(): Boolean = true
        override fun isVpnLockdown(): Boolean = vpnLockdownProvider()
        override fun networkTransport(): String = transport
        override fun localNetworkPermission(): String = "denied"
        override fun localInterfaceIps(): Set<String> = localIps
        override fun observeNetPath(): JsonObject = buildJsonObject {}
        override fun wifiInfo(): EdgeWifiInfo? = null
    }

    private class FakeDualRouteWifiBinding(
        override val networkEpoch: String?,
        private val defaultSocketFactory: SocketFactory,
        private val wifiOnlySocketFactory: SocketFactory,
        private val wifiIpv4: String = "192.168.31.42",
        private val wifiPrefix: Int = 24,
    ) : EdgeNetworkBinding {
        override val socketFactory: SocketFactory get() = defaultSocketFactory
        override val wifiSocketFactory: SocketFactory get() = wifiOnlySocketFactory
        override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
        override fun isLost(): Boolean = false
        override fun isWifiLost(): Boolean = false
        override fun networkTransport(): String = "wifi"
        override fun localNetworkPermission(): String = "granted"
        override fun localInterfaceIps(): Set<String> = setOf(wifiIpv4)
        override fun observeNetPath(): JsonObject = buildJsonObject {}
        override fun wifiInfo(): EdgeWifiInfo = EdgeWifiInfo(
            available = true,
            interfaceName = "wlan0",
            ipv4 = wifiIpv4,
            prefixLength = wifiPrefix,
            cidr = EdgeSsrfGuard.ipv4SubnetCidr(wifiIpv4, wifiPrefix),
            ipv6 = emptyList(),
            gateway = "192.168.31.1",
            dnsServers = emptyList(),
            vpnActive = false,
            vpnLockdown = false,
        )
    }

    private class FakeTunnelHttpTransport(
        private val echoEgressMode: Boolean = false,
        private val onAcceptPause: (() -> Unit)? = null,
        private val acceptStatusOverride: ((JsonObject) -> Int)? = null,
    ) : HTTPTransport {
        val acceptCalls = CopyOnWriteArrayList<Pair<String, JsonObject>>()
        val closeCalls = CopyOnWriteArrayList<Pair<String, JsonObject>>()

        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val bodyObj = request.body?.let {
                runCatching { KitJson.parseToJsonElement(String(it, Charsets.UTF_8)) as? JsonObject }.getOrNull()
            } ?: buildJsonObject {}
            val path = request.url.substringAfter("://").substringAfter("/")
            val parts = path.split("/")
            if (parts.size == 4 && parts[0] == "edge" && parts[1] == "tunnels" && parts[3] == "accept") {
                val id = parts[2]
                acceptCalls.add(id to bodyObj)
                if (bodyObj["decision"]?.jsonPrimitive?.content == "approve") {
                    onAcceptPause?.invoke()
                }
                val status = acceptStatusOverride?.invoke(bodyObj) ?: 200
                if (status != 200) {
                    return """{"error":"allowedSubnet required","code":"edge_bad_request"}""".toByteArray() to HTTPResponse(status)
                }
                val modeField = if (echoEgressMode) {
                    val reqMode = bodyObj["egressMode"]?.jsonPrimitive?.content
                    if (reqMode != null) ""","egressMode":"$reqMode"""" else ""
                } else {
                    ""
                }
                val reply = """{"ok":true,"tunnelId":"$id","attachToken":"tok-$id","wsPath":"/edge/tunnel/ws","expiresAt":0,"idleTimeoutSec":180$modeField}"""
                return reply.toByteArray() to HTTPResponse(200)
            }
            if (parts.size == 4 && parts[0] == "edge" && parts[1] == "tunnels" && parts[3] == "close") {
                val id = parts[2]
                closeCalls.add(id to bodyObj)
                return """{"ok":true,"tunnelId":"$id","state":"closed"}""".toByteArray() to HTTPResponse(200)
            }
            return """{"ok":true}""".toByteArray() to HTTPResponse(200)
        }

        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T =
            read(HTTPResponse(200), emptyFlow())
    }

    private class FakeWsSocket(private val listener: EdgeTunnelWebSocketListener) : EdgeTunnelWebSocket {
        val sentFrames = LinkedBlockingQueue<EdgeTunnelCodec.Frame>()
        val closed = AtomicBoolean(false)
        val closeCode = AtomicInteger(0)

        override fun sendBinary(bytes: ByteArray): Boolean {
            if (closed.get()) return false
            val dec = EdgeTunnelCodec.decode(bytes)
            if (dec is EdgeTunnelCodec.DecodeResult.Ok) {
                sentFrames.offer(dec.frame)
            }
            return true
        }

        override fun close(code: Int, reason: String): Boolean {
            closeCode.compareAndSet(0, code)
            closed.set(true)
            return true
        }

        override fun cancel() {
            closed.set(true)
        }

        fun deliverFromServer(bytes: ByteArray) {
            listener.onBinaryMessage(this, bytes)
        }

        fun awaitFrame(streamId: Long, timeoutMs: Long = 5_000L): EdgeTunnelCodec.Frame {
            return pollFrame(streamId, timeoutMs)
                ?: throw AssertionError("timed out waiting for frame on streamId=$streamId")
        }

        fun pollFrame(streamId: Long, timeoutMs: Long): EdgeTunnelCodec.Frame? {
            val deadline = System.nanoTime() + timeoutMs * 1_000_000L
            val deferred = ArrayList<EdgeTunnelCodec.Frame>()
            try {
                while (true) {
                    val remMs = ((deadline - System.nanoTime()) / 1_000_000L).coerceAtLeast(0L)
                    val f = sentFrames.poll(remMs, TimeUnit.MILLISECONDS) ?: return null
                    if (f.streamId == streamId) return f
                    deferred.add(f)
                    if (remMs == 0L) return null
                }
            } finally {
                for (d in deferred) sentFrames.offer(d)
            }
        }
    }

    private class FakeWsConnector : EdgeTunnelWebSocketConnector {
        private data class PendingWs(
            val wsPath: String,
            val headers: Map<String, String>,
            val socket: FakeWsSocket,
            val listener: EdgeTunnelWebSocketListener,
        )

        private val lock = Any()
        // Publish wsPath/headers/socket/listener atomically BEFORE incrementing connectCount so callers waiting on
        // connectCount, lastHeaders, or lastSocket never observe a half-published or previous socket (#8375, #8387).
        private val lastPending = AtomicReference<PendingWs?>(null)
        val connectCount = AtomicInteger(0)
        val lastWsPath: String get() = lastPending.get()?.wsPath.orEmpty()
        val lastHeaders: Map<String, String> get() = lastPending.get()?.headers.orEmpty()
        val lastSocket: FakeWsSocket? get() = lastPending.get()?.socket

        override suspend fun connect(
            api: AgentSwitchAPI,
            wsPath: String,
            headers: Map<String, String>,
            connectTimeoutMs: Long,
            listener: EdgeTunnelWebSocketListener,
        ): EdgeTunnelWebSocket {
            val sock = FakeWsSocket(listener)
            val rec = PendingWs(wsPath, headers, sock, listener)
            synchronized(lock) {
                lastPending.set(rec)
                connectCount.incrementAndGet()
            }
            return sock
        }

        fun openLast(): FakeWsSocket {
            val rec = lastPending.get() ?: error("openLast() called before any connect()")
            rec.listener.onOpen(rec.socket)
            return rec.socket
        }
    }

    private fun makeApi(transport: HTTPTransport): AgentSwitchAPI = AgentSwitchAPI(
        endpoints = object : EndpointProviding {
            override suspend fun endpoint(): APIEndpoint = APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)
            override suspend fun reportFailure(endpoint: APIEndpoint) {}
        },
        transport = transport,
        token = "dev-token",
    )

    private suspend fun waitUntil(timeoutMs: Long = 5_000L, predicate: () -> Boolean) {
        val deadline = System.nanoTime() + timeoutMs * 1_000_000L
        while (System.nanoTime() < deadline) {
            if (predicate()) return
            kotlinx.coroutines.delay(15L)
        }
        assertTrue(predicate(), "condition not satisfied within ${timeoutMs}ms")
    }

    private fun extractDnsQtype(req: ByteArray): Int {
        var off = 12
        while (off < req.size && req[off].toInt() != 0) {
            off += 1 + (req[off].toInt() and 0xFF)
        }
        off += 1
        return ((req[off].toInt() and 0xFF) shl 8) or (req[off + 1].toInt() and 0xFF)
    }

    private fun buildDnsResponse(req: ByteArray, ipv4Answers: List<String>): ByteArray {
        val out = ByteArrayOutputStream()
        // ID
        out.write(req[0].toInt()); out.write(req[1].toInt())
        // Flags: QR=1, RD=1, RA=1, NOERROR
        out.write(0x81); out.write(0x80)
        // QDCOUNT = 1, ANCOUNT = ipv4Answers.size, NSCOUNT = 0, ARCOUNT = 0
        out.write(0); out.write(1)
        out.write(0); out.write(ipv4Answers.size)
        out.write(0); out.write(0)
        out.write(0); out.write(0)
        // Copy question section verbatim
        out.write(req, 12, req.size - 12)
        for (ip in ipv4Answers) {
            // Pointer to question name at offset 12 (0xC00C)
            out.write(0xC0); out.write(0x0C)
            // TYPE A (1), CLASS IN (1)
            out.write(0); out.write(1)
            out.write(0); out.write(1)
            // TTL = 60s
            out.write(0); out.write(0); out.write(0); out.write(60)
            // RDLENGTH = 4
            out.write(0); out.write(4)
            val octets = ip.split('.').map { it.toInt() }
            for (o in octets) out.write(o and 0xFF)
        }
        return out.toByteArray()
    }
}
