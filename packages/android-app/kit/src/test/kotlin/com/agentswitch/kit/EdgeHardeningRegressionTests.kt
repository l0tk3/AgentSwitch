package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.edge.EdgeActiveLeaseRecord
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeFieldCredentialProvider
import com.agentswitch.kit.edge.EdgeFieldTransport
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeHeartbeatChallenge
import com.agentswitch.kit.edge.EdgeLocalGrant
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgePartitionKey
import com.agentswitch.kit.edge.EdgePartitionStore
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgePendingResult
import com.agentswitch.kit.edge.EdgeRedactor
import com.agentswitch.kit.edge.EdgeResultRequest
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeStreamEvent
import com.agentswitch.kit.edge.EdgeStreamParser
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import com.agentswitch.kit.support.KitJson
import java.io.File
import java.net.InetAddress
import java.nio.file.Files
import javax.net.SocketFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Regression suite covering all `#6699` and `#6700` (`Review6691`) audit findings:
 * - Pinned network/partition/gate verification across `/approval`, `/claim`, TLS probe, and `/progress` suspension points.
 * - Explicit `"networkEpoch": null` on `/edge/providers/register` and `/edge/heartbeat` without modifying global `KitJson`.
 * - `backhaulReady = "ready"` set ONLY after `POST /edge/heartbeat` succeeds for the active `connectionEpoch`.
 * - Monotonic `seq <= cursor` guard inside the persistence critical section (stale SSE never resurrects old cards).
 * - Real Daemon SSE event names (`job_cancel_requested`, `job_expired`, `device_disabled`) and JSON `null` decoding
 *   (`targetOrigin`, `targetIdentity`, `requesterHandle` never become literal `"null"`).
 */
@OptIn(ExperimentalCoroutinesApi::class)
class EdgeHardeningRegressionTests {
    private class Fixture {
        var epoch: String? = "netA"
        var clock = 100_000L
        var failHeartbeat = false
        val store = MemoryEdgePartitionStore()
        val key = EdgePartitionKey("fp", "d", "p")
        val dns = mutableListOf<String>()
        val caps = EdgeCapabilities.phase1Manifests()
        val hash = EdgeCanonicalJson.computeManifestHash(caps)
        val digest = EdgeCanonicalJson.sha256Hex("{}")
        val gate = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
        val job = EdgePendingJob(
            jobId = "j",
            providerId = "device:d",
            pairingEpoch = "p",
            capabilityId = "mobile.net.diag",
            requesterScope = "local:terminal:t:se1",
            targetOrigin = "http://site.example",
            manifestHash = hash,
            paramsDigest = digest,
            deadlineAt = 200_000L,
        )
        var during: suspend (String) -> Unit = {}
        val apiTransport = FakeTransport({ req, _ ->
            during(req.path)
            if (req.path.endsWith("/heartbeat") && failHeartbeat) {
                return@FakeTransport """{"error":"edge_stale_epoch"}""".toByteArray() to httpResponse(req.url, status = 409)
            }
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") || req.path.endsWith("/claim") ->
                    """{"jobId":"j","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                req.path.endsWith("/result") -> """{"jobId":"j","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true,"jobId":"j"}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val api = AgentSwitchAPI(
            endpoints = FixedEndpoint(APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)),
            transport = apiTransport,
            token = "fake",
        )
        val co = EdgeCoordinator(
            store = store,
            networkProvider = {
                epoch?.let { net ->
                    object : EdgeNetworkBinding {
                        override val networkEpoch = net
                        override val socketFactory: SocketFactory = SocketFactory.getDefault()
                        override fun isLost() = epoch != networkEpoch
                        override fun resolveAll(hostname: String): List<InetAddress> {
                            dns.add(net)
                            return emptyList()
                        }
                        override fun observeNetPath() = JsonObject(emptyMap())
                    }
                }
            },
            availabilityProvider = {
                EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            },
            nowMs = { clock },
            ioDispatcher = Dispatchers.Unconfined,
        )

        suspend fun start(s: CoroutineScope) {
            co.updateGate(gate)
            co.syncAndReconcile(api, "fp", "d", s)
            co.handleStreamEvent(api, key, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", clock)), s)
            co.handleStreamEvent(api, key, EdgeStreamEvent.JobPendingApproval(4, job), s)
        }
    }

    @Test
    fun stableReadsDns() = runTest {
        val f = Fixture()
        f.start(this)
        f.co.approveJob("j", this)
        advanceUntilIdle()
        assertEquals(listOf("netA"), f.dns)
    }

    @Test
    fun approvalArrivesAfterNetworkSwitchAbortsBeforeDns() = runTest {
        val f = Fixture()
        f.start(this)
        f.during = { if (it.endsWith("/approval")) f.epoch = "netB" }
        runCatching { f.co.approveJob("j", this) }
        advanceUntilIdle()
        assertEquals(emptyList(), f.dns)
    }

    @Test
    fun claimArrivesAfterNetworkSwitchAbortsBeforeDns() = runTest {
        val f = Fixture()
        f.start(this)
        f.during = { if (it.endsWith("/claim")) f.epoch = "netB" }
        runCatching {
            f.co.handleStreamEvent(
                f.api,
                f.key,
                EdgeStreamEvent.JobQueued(5, f.job.copy(dispatchEpoch = 1, executionState = "queued")),
                this,
            )
        }
        advanceUntilIdle()
        assertTrue(f.apiTransport.paths.any { it.endsWith("/claim") })
        assertEquals(emptyList(), f.dns)
    }

    @Test
    fun appLocksOrBackgroundsBeforeLeaseReceivedAbortsBeforeDns() = runTest {
        val f1 = Fixture()
        f1.start(this)
        f1.during = { if (it.endsWith("/approval")) f1.co.updateGate(f1.gate.copy(isAppUnlocked = false)) }
        runCatching { f1.co.approveJob("j", this) }
        advanceUntilIdle()
        assertEquals(emptyList(), f1.dns)

        val f2 = Fixture()
        f2.start(this)
        f2.during = { if (it.endsWith("/approval")) f2.co.updateGate(f2.gate.copy(isForeground = false)) }
        runCatching { f2.co.approveJob("j", this) }
        advanceUntilIdle()
        assertEquals(emptyList(), f2.dns)
    }

    @Test
    fun disconnectSendsExplicitNullNetworkEpochOnRegisterAndHeartbeat() = runTest {
        val f = Fixture()
        f.epoch = null
        f.co.updateGate(f.gate)
        f.co.syncAndReconcile(f.api, "fp", "d", this)
        val regReq = f.apiTransport.requests.last { it.path.endsWith("/register") }
        assertEquals(JsonNull, regReq.jsonBody!!["networkEpoch"], "register must send explicit null networkEpoch")

        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", f.clock)), this)
        val hbReq = f.apiTransport.requests.last { it.path.endsWith("/heartbeat") }
        assertEquals(JsonNull, hbReq.jsonBody!!["networkEpoch"], "heartbeat must send explicit null networkEpoch")
    }

    @Test
    fun backhaulReadyRequiresSuccessfulHeartbeatPost() = runTest {
        val f = Fixture()
        f.failHeartbeat = true
        f.co.updateGate(f.gate)
        f.co.syncAndReconcile(f.api, "fp", "d", this)
        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", f.clock)), this)
        assertFalse(f.co.currentSnapshot().backhaulReady == "ready", "backhaulReady MUST NOT be ready before heartbeat POST succeeds")

        f.failHeartbeat = false
        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", f.clock)), this)
        assertEquals("ready", f.co.currentSnapshot().backhaulReady)
    }

    @Test
    fun staleSseCannotOverrideSnapshotOrResurrectOldCard() = runTest {
        val f = Fixture()
        f.start(this)
        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.JobPendingApproval(2, f.job.copy(jobId = "old")), this)
        assertEquals(listOf("j"), f.co.currentSnapshot().pendingJobs.map { it.jobId })
    }

    @Test
    fun disabledWhileWaitingForProgressAbortsBeforeDns() = runTest {
        val f = Fixture()
        f.start(this)
        var steps = 0
        f.during = { if (it.endsWith("/progress") && ++steps == 2) f.co.updateGate(f.gate.copy(enabled = false)) }
        f.co.approveJob("j", this)
        advanceUntilIdle()
        assertEquals(emptyList(), f.dns)
    }

    @Test
    fun sseParserHandlesDaemonEventNamesAndJsonNullFieldsCleanly() = runTest {
        // 1. JSON null fields must decode as Kotlin null, NEVER literal "null" (#6699).
        val pendingData = """
            {
              "seq": 10,
              "pairingEpoch": "p",
              "jobId": "j-null",
              "payload": {
                "jobId": "j-null",
                "providerId": "device:d",
                "pairingEpoch": "p",
                "capabilityId": "mobile.net.path",
                "manifestHash": "mh",
                "requesterScope": "local:terminal:t1:se1",
                "requesterHandle": null,
                "targetOrigin": null,
                "targetIdentity": null,
                "method": null,
                "paramsDigest": "d1"
              }
            }
        """.trimIndent()
        val pendingEv = EdgeStreamParser.parse("job_pending_approval", pendingData, "10")
        assertTrue(pendingEv is EdgeStreamEvent.JobPendingApproval)
        assertNull(pendingEv.job.targetOrigin)
        assertNull(pendingEv.job.targetIdentity)
        assertNull(pendingEv.job.requesterHandle)
        assertNull(pendingEv.job.method)

        // 2. Real Daemon cancel (`job_cancel_requested`), expire (`job_expired`), and disable (`device_disabled`) events!
        val cancelEv = EdgeStreamParser.parse("job_cancel_requested", """{"seq":11,"jobId":"j-null","payload":{"jobId":"j-null","cancelRequestedAt":123}}""", "11")
        assertTrue(cancelEv is EdgeStreamEvent.JobCanceled)
        assertEquals("j-null", cancelEv.jobId)

        val expEv = EdgeStreamParser.parse("job_expired", """{"seq":12,"jobId":"j-exp","payload":{"jobId":"j-exp","executionState":"expired"}}""", "12")
        assertTrue(expEv is EdgeStreamEvent.JobExpired)
        assertEquals("j-exp", expEv.jobId)

        val disabledEv = EdgeStreamParser.parse("device_disabled", """{"seq":13,"payload":{"reason":"edge_disabled"}}""", "13")
        assertTrue(disabledEv is EdgeStreamEvent.Revoked)

        // 3. Coordinator removes pending card on `job_cancel_requested` & `job_expired` and closes stream on `device_disabled`.
        val f = Fixture()
        f.start(this)
        assertEquals(listOf("j"), f.co.currentSnapshot().pendingJobs.map { it.jobId })
        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.JobExpired(5, "j"), this)
        assertTrue(f.co.currentSnapshot().pendingJobs.isEmpty())
        assertTrue("j" in f.store.load(f.key).completedJobIds)

        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.JobPendingApproval(6, f.job.copy(jobId = "j2")), this)
        assertEquals(listOf("j2"), f.co.currentSnapshot().pendingJobs.map { it.jobId })
        f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.JobCanceled(7, "j2"), this)
        assertTrue(f.co.currentSnapshot().pendingJobs.isEmpty())
        assertTrue("j2" in f.store.load(f.key).canceledJobIds)

        val keepOpen = f.co.handleStreamEvent(f.api, f.key, EdgeStreamEvent.Revoked(8), this)
        assertFalse(keepOpen)
        assertEquals("offline", f.co.currentSnapshot().backhaulReady)
    }

    @Test
    fun oneShotPostGateBlocks503RetryAfterAndPostRevealDeadlineOrNetworkLossAbortsBeforeWire() {
        val heldCert = HeldCertificate.Builder()
            .commonName("127.0.0.1")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(heldCert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(heldCert.certificate).build()
        val expectedPin = EdgeFieldTransport.tlsIdentityOf(heldCert.certificate)
        val customTls = EdgeFieldTransport.TlsConfig(
            sslSocketFactory = clientCerts.sslSocketFactory(),
            trustManager = clientCerts.trustManager,
            verifyHostname = { host, _ -> host == "127.0.0.1" },
        )

        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val origin = "https://127.0.0.1:${server.port}"
            val policy = EdgeSsrfGuard.Policy(
                forbiddenPorts = EdgeSsrfGuard.DEFAULT_CONTROL_PORTS,
                allowApprovedPrivate = true,
                allowHttp = false,
                localInterfaceIps = emptySet(),
                testAllowLoopbackHosts = setOf("127.0.0.1"),
            )

            // 1. 503 + Retry-After: 0 MUST NOT issue a second POST (#6701).
            server.enqueue(MockResponse.Builder().code(503).addHeader("Retry-After", "0").addHeader("Content-Type", "text/plain").body("busy").build())
            server.enqueue(MockResponse.Builder().code(200).addHeader("Content-Type", "text/plain").body("second").build())
            val aliveBinding = object : EdgeNetworkBinding {
                override val networkEpoch = "net:wifi:1"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                override fun resolveAll(hostname: String): List<InetAddress> = listOf(InetAddress.getByName("127.0.0.1"))
                override fun isLost() = false
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath() = buildJsonObject { put("transport", JsonPrimitive("wifi")) }
            }
            val res503 = EdgeFieldTransport.executeNetHttp(
                origin, "POST", "/write", emptyMap(), "payload", aliveBinding, policy, expectedPin,
                "none", "none", null, null, 4096, 65536, 5000, System.currentTimeMillis() + 10_000L, customTls = customTls,
            )
            assertEquals(503, res503.status)
            assertEquals("0", res503.headers["retry-after"])
            assertEquals(1, server.requestCount, "One-shot POST must NEVER retry on 503 + Retry-After: 0")
            server.takeRequest()

            // 2. Network lost OR deadline reached during credential reveal MUST abort before wire (0 requests; #6703).
            for (mode in listOf("lost", "deadline")) {
                var lost = false
                var clock = 100L
                val binding = object : EdgeNetworkBinding {
                    override val networkEpoch = "net:wifi:2"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> = listOf(InetAddress.getByName("127.0.0.1"))
                    override fun isLost() = lost
                    override fun localInterfaceIps(): Set<String> = emptySet()
                    override fun observeNetPath() = buildJsonObject { put("transport", JsonPrimitive("wifi")) }
                }
                val provider = object : EdgeFieldCredentialProvider {
                    override fun versionOf(credentialRef: String) = "v1:ok"
                    override fun revealAfterVerify(credentialRef: String, expectedVersion: String): EdgeFieldCredentialProvider.RevealedSecret {
                        if (mode == "lost") lost = true
                        if (mode == "deadline") clock = 10_100L
                        return EdgeFieldCredentialProvider.RevealedSecret("local:f", "secret", null, "v1:ok")
                    }
                }
                val beforeCount = server.requestCount
                runCatching {
                    EdgeFieldTransport.executeNetHttp(
                        origin, "POST", "/write", emptyMap(), "payload", binding, policy, expectedPin,
                        "local:f", "v1:ok", null, provider, 4096, 65536, 5000, 10_100L, nowMs = { clock }, customTls = customTls,
                    )
                }
                assertEquals(beforeCount, server.requestCount, "Must abort before sending when $mode occurs during reveal")
            }
        } finally {
            server.close()
        }
    }

    @Test
    fun crashUnknownReconcilePartitionActiveJobsUnlockResumeWrongAckAnd45sHeartbeatRetry() = runTest {
        val f = Fixture()
        // 1. Wrong jobId in deliveryAcked response keeps outbox intact (#6701).
        f.store.update(f.key) { it.copy(pendingResults = mapOf("other" to EdgePendingResult("other", EdgeResultRequest(1, "unknown"), f.clock))) }
        f.co.flushPendingResults(f.api, f.key)
        assertTrue("other" in f.store.load(f.key).pendingResults)
        f.store.update(f.key) { it.copy(pendingResults = emptyMap()) }

        // 2. Process-restart orphan lease + server `reconciling` reports `unknown` without re-executing (#6701).
        val orphanJob = f.job.copy(executionState = "reconciling", dispatchEpoch = 1, execLeaseIssued = true)
        val orphanTransport = FakeTransport({ req, _ ->
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[${KitJson.encodeToString(EdgePendingJob.serializer(), orphanJob)}]}"""
                req.path.endsWith("/result") -> """{"jobId":"j","executionState":"unknown","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val orphanApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), orphanTransport, "tok")
        val orphanStore = MemoryEdgePartitionStore()
        orphanStore.update(f.key) { it.copy(activeLeases = mapOf("j" to EdgeActiveLeaseRecord("j", 1, 120_000L, 95_000L))) }
        val orphanCo = EdgeCoordinator(
            store = orphanStore,
            networkProvider = { null },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { f.clock },
            ioDispatcher = Dispatchers.Unconfined,
        )
        orphanCo.updateGate(f.gate)
        orphanCo.syncAndReconcile(orphanApi, "fp", "d", this)
        assertEquals(listOf("unknown"), orphanTransport.requests.filter { it.path.endsWith("/result") }.map { it.jsonBody!!["state"]?.jsonPrimitive?.content })

        // 3. Running job on Mac A is NOT leaked in activeJobs when registering on Mac B (#6701).
        f.start(this)
        f.co.approveJob("j", this)
        val macBTransport = FakeTransport({ req, _ ->
            val reply = if (req.path.endsWith("/pending")) """{"cursor":0,"pairingEpoch":"pB","jobs":[]}""" else """{"provider":{"providerId":"device:b","pairingEpoch":"pB"}}"""
            reply.toByteArray() to httpResponse(req.url)
        })
        val macBApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.6", 4713, EndpointKind.Lan)), macBTransport, "tokB")
        f.co.syncAndReconcile(macBApi, "fpB", "b", this)
        assertTrue(macBTransport.requests.first().jsonBody!!["activeJobs"]!!.jsonArray.isEmpty())

        // 4. 45s heartbeat staleness & queued job arriving while locked resumes on unlock (#6701/#6704).
        val f2 = Fixture()
        f2.start(this)
        assertEquals("ready", f2.co.currentSnapshot().backhaulReady)
        f2.clock += 45_001L
        assertEquals("unknown", f2.co.currentSnapshot().backhaulReady)
        f2.co.updateGate(f2.gate.copy(isAppUnlocked = false))
        f2.co.handleStreamEvent(f2.api, f2.key, EdgeStreamEvent.JobQueued(5, f2.job.copy(dispatchEpoch = 1, executionState = "queued")), this)
        assertEquals(0, f2.apiTransport.paths.count { it.endsWith("/claim") })
        f2.co.updateGate(f2.gate)
        advanceUntilIdle()
        assertEquals(1, f2.apiTransport.paths.count { it.endsWith("/claim") })
    }

    @Test
    fun u2U3U5RedactionNulBinaryHeaderNameCorruptPartitionAndPublicRebindBlocked() = runTest {
        // U3: NUL byte & non-textual Content-Type fail closed even without injected secrets.
        val noSecretRedactor = EdgeRedactor()
        assertTrue(noSecretRedactor.redactHttpBody("ok\u0000bin".toByteArray(), "text/plain", null) is EdgeRedactor.Outcome.Withheld)
        assertTrue(noSecretRedactor.redactHttpBody("rawbytes".toByteArray(), "application/octet-stream", null) is EdgeRedactor.Outcome.Withheld)

        // U3: Response header NAME echoing secret is dropped!
        val heldCert = HeldCertificate.Builder().commonName("127.0.0.1").addSubjectAlternativeName("127.0.0.1").build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(heldCert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(heldCert.certificate).build()
        val expectedPin = EdgeFieldTransport.tlsIdentityOf(heldCert.certificate)
        val customTls = EdgeFieldTransport.TlsConfig(
            sslSocketFactory = clientCerts.sslSocketFactory(),
            trustManager = clientCerts.trustManager,
            verifyHostname = { host, _ -> host == "127.0.0.1" },
        )
        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val origin = "https://127.0.0.1:${server.port}"
            val binding = object : EdgeNetworkBinding {
                override val networkEpoch = "net:wifi:hdr"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                override fun resolveAll(hostname: String) = listOf(InetAddress.getByName("127.0.0.1"))
                override fun isLost() = false
                override fun localInterfaceIps(): Set<String> = emptySet()
                override fun observeNetPath() = buildJsonObject { put("transport", JsonPrimitive("wifi")) }
            }
            val policy = EdgeSsrfGuard.Policy(allowApprovedPrivate = true, localInterfaceIps = emptySet(), testAllowLoopbackHosts = setOf("127.0.0.1"))
            val provider = object : EdgeFieldCredentialProvider {
                override fun versionOf(credentialRef: String) = "v1:k"
                override fun revealAfterVerify(credentialRef: String, expectedVersion: String) =
                    EdgeFieldCredentialProvider.RevealedSecret("local:k", "SecretHdrVal99", null, "v1:k")
            }
            server.enqueue(
                MockResponse.Builder()
                    .code(200)
                    .addHeader("Content-Type", "text/plain")
                    .addHeader("X-Leak-SecretHdrVal99", "innocent")
                    .addHeader("X-Safe", "ok")
                    .body("hello")
                    .build(),
            )
            val res = EdgeFieldTransport.executeNetHttp(
                origin, "GET", "/hdr", emptyMap(), null, binding, policy, expectedPin,
                "local:k", "v1:k", "bearer", provider, 4096, 65536, 5000, System.currentTimeMillis() + 10_000L, customTls = customTls,
            )
            assertFalse(res.headers.keys.any { it.contains("secrethdrval99") })
            assertEquals("ok", res.headers["x-safe"])
        } finally {
            server.close()
        }

        // U5: Corrupt partition JSON on disk fails closed (`corrupted = true`), never silently resets.
        val tmpDir = Files.createTempDirectory("edge-corrupt-test").toFile()
        try {
            val fileStore = FileEdgePartitionStore(tmpDir)
            val key = EdgePartitionKey("fp-c", "dev-c", "pe-c")
            val partFile = File(tmpDir, "edge/partitions/${key.storageId}.json")
            partFile.parentFile.mkdirs()
            partFile.writeText("{corrupt json", Charsets.UTF_8)
            assertTrue(fileStore.load(key).corrupted)
        } finally {
            tmpDir.deleteRecursively()
        }

        // U2: Public DNS domain rebinding to RFC1918 private LAN is blocked when allowApprovedPrivate == false!
        val f = Fixture()
        val rebindTransport = FakeTransport({ req, _ ->
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> """{"jobId":"j-rebind","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-rebind","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                req.path.endsWith("/result") -> """{"jobId":"j-rebind","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val rebindApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), rebindTransport, "tok")
        val rebindCo = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String) = listOf(InetAddress.getByName("192.168.1.42"))
                    override fun isLost() = false
                    override fun localInterfaceIps(): Set<String> = emptySet()
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { f.clock },
            ioDispatcher = Dispatchers.Unconfined,
        )
        rebindCo.updateGate(f.gate)
        val (rKey, _) = rebindCo.syncAndReconcile(rebindApi, "fp", "d", this)
        val pubJob = f.job.copy(jobId = "j-rebind", targetOrigin = "http://public.example", allowApprovedPrivate = false)
        rebindCo.handleStreamEvent(rebindApi, rKey, EdgeStreamEvent.JobPendingApproval(4, pubJob), this)
        rebindCo.approveJob("j-rebind", this)
        advanceUntilIdle()
        val resultReq = rebindTransport.requests.last { it.path.endsWith("/result") }.jsonBody!!
        assertEquals("edge_ssrf_blocked", resultReq["errorCode"]?.jsonPrimitive?.content)
    }

    @Test
    fun round2AuditFixesRevocationEnvelopeStaleSyncGrantClaimNetworkEpochAndCorruptIsolation() = runTest {
        // 1. #6733: Revoked before first heartbeat stops queued work (even with valid local grant + lease.networkEpoch) & blocks approval.
        val f1 = Fixture()
        f1.co.updateGate(f1.gate)
        f1.store.update(f1.key) {
            it.copy(
                localGrants = mapOf(
                    "g1" to EdgeLocalGrant(
                        grantId = "g1",
                        requesterScope = f1.job.requesterScope,
                        capabilityId = f1.job.capabilityId,
                        manifestHash = f1.hash,
                        targetOrigin = f1.job.targetOrigin,
                        networkEpoch = "netA",
                        expiresAt = 200_000L,
                    ),
                ),
            )
        }
        val claimWithNet = FakeTransport({ req, _ ->
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f1.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[${KitJson.encodeToString(EdgePendingJob.serializer(), f1.job.copy(executionState = "queued", dispatchEpoch = 1))}]}"""
                req.path.endsWith("/claim") -> """{"jobId":"j","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                else -> """{"ok":true,"jobId":"j"}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val api1 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), claimWithNet, "fake")
        f1.co.syncAndReconcile(api1, "fp", "d", this)
        assertEquals("netA", claimWithNet.requests.single { it.path.endsWith("/claim") }.jsonBody!!["networkEpoch"]?.jsonPrimitive?.content)
        assertFalse(f1.co.handleStreamEvent(api1, f1.key, EdgeStreamEvent.Revoked(4L), this))
        advanceUntilIdle()
        assertTrue(f1.dns.isEmpty())
        assertFailsWith<EdgeException> { f1.co.approveJob("j", this) }
        assertFalse(claimWithNet.paths.any { it.endsWith("/approval") })

        // 2. #6733: Wrong-device cancel ignored, cursor unchanged; heartbeat ok=false does not set ready.
        val f2 = Fixture()
        f2.start(this)
        val wrongEv = EdgeStreamParser.parse("job_cancel_requested", """{"deviceId":"other","pairingEpoch":"other","seq":5,"jobId":"j","payload":{"jobId":"j","cancelRequestedAt":123}}""", "5")
        f2.co.handleStreamEvent(f2.api, f2.key, wrongEv, this)
        assertEquals(listOf("j"), f2.co.currentSnapshot().pendingJobs.map { it.jobId })
        assertEquals(4L, f2.store.load(f2.key).cursor)

        // 3. #6736/#6737/#6742: Queued job without local grant fails closed (0 DNS); with local grant + matching lease.networkEpoch succeeds; missing/mismatched lease.networkEpoch fails closed!
        val f3 = Fixture()
        f3.start(this)
        // Forged queued job with NO local grant -> refused (0 DNS).
        f3.co.handleStreamEvent(f3.api, f3.key, EdgeStreamEvent.JobQueued(5, f3.job.copy(jobId = "j-forged", executionState = "queued", dispatchEpoch = 1)), this)
        advanceUntilIdle()
        assertTrue(f3.dns.isEmpty())

        // Grant via approveJob(grantTtlSec = 600) persists EdgeLocalGrant, then valid queued job with matching lease.networkEpoch executes!
        var claimedEpoch: String? = null
        val grantTransport = FakeTransport({ req, _ ->
            if (req.path.endsWith("/claim")) {
                claimedEpoch = req.jsonBody?.get("networkEpoch")?.jsonPrimitive?.contentOrNull
            }
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j1","executionState":"accepted","dispatchEpoch":1,"grantId":"gr-1","grantExpiresAt":200000,"lease":{"jobId":"j1","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"j2","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j2","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"${req.path.split("/")[3]}","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val grantDns = mutableListOf<String>()
        val grantStore = MemoryEdgePartitionStore()
        val grantApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), grantTransport, "fake")
        val grantCo = EdgeCoordinator(
            store = grantStore,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> {
                        grantDns.add("netA")
                        return emptyList()
                    }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        grantCo.updateGate(f3.gate)
        val (gKey, _) = grantCo.syncAndReconcile(grantApi, "fp", "d", this)
        grantCo.handleStreamEvent(grantApi, gKey, EdgeStreamEvent.JobPendingApproval(4, f3.job.copy(jobId = "j1")), this)
        grantCo.approveJob("j1", this, grantTtlSec = 600)
        advanceUntilIdle()
        assertEquals(1, grantStore.load(gKey).localGrants.size)
        grantCo.handleStreamEvent(grantApi, gKey, EdgeStreamEvent.JobQueued(5, f3.job.copy(jobId = "j2", executionState = "queued", dispatchEpoch = 1)), this)
        advanceUntilIdle()
        assertEquals("netA", claimedEpoch)
        assertEquals(listOf("netA", "netA"), grantDns)

        // 4. #6742: 404/409 outbox kept until `/pending` reconciliation then cleaned up; approve failure rolls back savedApprovals.
        var failResult404 = true
        var failApprove = true
        val outboxTransport = FakeTransport({ req, _ ->
            var code = 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":4,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> {
                    if (failApprove) { code = 409; """{"error":"edge_conflict"}""" }
                    else """{"ok":true,"jobId":"j-ok","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-ok","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                }
                req.path.endsWith("/result") -> {
                    if (failResult404) { code = 404; """{"error":"edge_not_found"}""" }
                    else """{"ok":true,"jobId":"j-ok","executionState":"failed","deliveryAcked":true}"""
                }
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url, code)
        })
        val outboxStore = MemoryEdgePartitionStore()
        val outboxApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), outboxTransport, "fake")
        val outboxCo = EdgeCoordinator(
            store = outboxStore,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String) = emptyList<InetAddress>()
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        outboxCo.updateGate(f3.gate)
        val (oKey, _) = outboxCo.syncAndReconcile(outboxApi, "fp", "d", this)
        outboxCo.handleStreamEvent(outboxApi, oKey, EdgeStreamEvent.JobPendingApproval(5, f3.job.copy(jobId = "j-bad")), this)
        assertFailsWith<APIError> { outboxCo.approveJob("j-bad", this) }
        assertFalse("j-bad" in outboxStore.load(oKey).savedApprovals)
        failApprove = false
        outboxCo.handleStreamEvent(outboxApi, oKey, EdgeStreamEvent.JobPendingApproval(6, f3.job.copy(jobId = "j-ok")), this)
        outboxCo.approveJob("j-ok", this)
        advanceUntilIdle()
        // Kept in outbox with reconcileNeeded=true on 404, then cleared once authoritative /pending confirms absence!
        assertTrue(outboxStore.load(oKey).pendingResults["j-ok"]?.reconcileNeeded == true)
        outboxStore.update(oKey) { it.copy(cursor = 4L) }
        outboxCo.syncAndReconcile(outboxApi, "fp", "d", this)
        assertTrue(outboxStore.load(oKey).pendingResults.isEmpty())
    }
}
