package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.edge.EdgeActiveLeaseRecord
import com.agentswitch.kit.edge.EdgeApprovalSnapshot
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeFieldCredentialProvider
import com.agentswitch.kit.edge.EdgeFieldTransport
import com.agentswitch.kit.edge.EdgeGapNotice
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
import com.agentswitch.kit.edge.EdgeSavedApproval
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeStreamEvent
import com.agentswitch.kit.edge.EdgeStreamParser
import com.agentswitch.kit.edge.EdgeUiSnapshot
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import com.agentswitch.kit.support.KitJson
import java.io.File
import java.net.InetAddress
import java.nio.file.Files
import javax.net.SocketFactory
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.int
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
                    """{"ok":true,"jobId":"j","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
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
        val pin = "tls_sha256:" + "a".repeat(64)
        val httpsJob = f.job.copy(
            dispatchEpoch = 1,
            executionState = "queued",
            targetOrigin = "https://site.example",
            targetIdentity = pin,
            canonicalActionPath = "mobile.net.diag",
        )
        f.store.update(f.key) {
            it.copy(
                localGrants = mapOf(
                    "g-net" to EdgeLocalGrant(
                        grantId = "g-net",
                        requesterScope = httpsJob.requesterScope,
                        providerId = httpsJob.providerId,
                        pairingEpoch = f.key.pairingEpoch,
                        capabilityId = httpsJob.capabilityId,
                        manifestHash = f.hash,
                        effectiveRisk = httpsJob.effectiveRisk,
                        canonicalActionPath = httpsJob.canonicalActionPath,
                        paramsDigest = f.digest,
                        targetOrigin = httpsJob.targetOrigin,
                        targetIdentity = pin,
                        networkEpoch = "netA",
                        expiresAt = 200_000L,
                    ),
                ),
            )
        }
        f.during = { if (it.endsWith("/claim")) f.epoch = "netB" }
        runCatching {
            f.co.handleStreamEvent(
                f.api,
                f.key,
                EdgeStreamEvent.JobQueued(5, httpsJob),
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

        // 4. 45s heartbeat staleness & queued job arriving while locked resumes on unlock (#6701/#6704/#6771).
        val f2 = Fixture()
        f2.start(this)
        assertEquals("ready", f2.co.currentSnapshot().backhaulReady)
        f2.clock += 45_001L
        assertEquals("unknown", f2.co.currentSnapshot().backhaulReady)
        val pin2 = "tls_sha256:" + "a".repeat(64)
        val queued2 = f2.job.copy(
            dispatchEpoch = 1,
            executionState = "queued",
            targetOrigin = "https://site.example",
            targetIdentity = pin2,
            canonicalActionPath = "mobile.net.diag",
        )
        f2.store.update(f2.key) {
            it.copy(
                localGrants = mapOf(
                    "g-unlock" to EdgeLocalGrant(
                        grantId = "g-unlock",
                        requesterScope = queued2.requesterScope,
                        providerId = queued2.providerId,
                        pairingEpoch = f2.key.pairingEpoch,
                        capabilityId = queued2.capabilityId,
                        manifestHash = f2.hash,
                        effectiveRisk = queued2.effectiveRisk,
                        canonicalActionPath = queued2.canonicalActionPath,
                        paramsDigest = f2.digest,
                        targetOrigin = queued2.targetOrigin,
                        targetIdentity = pin2,
                        networkEpoch = "netA",
                        expiresAt = 200_000L,
                    ),
                ),
            )
        }
        f2.co.updateGate(f2.gate.copy(isAppUnlocked = false))
        f2.co.handleStreamEvent(f2.api, f2.key, EdgeStreamEvent.JobQueued(5, queued2), this)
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

            // #6740/#6779: 304 Not Modified without Location header is NOT treated as redirect_blocked; 302 with Location IS blocked.
            server.enqueue(MockResponse.Builder().code(304).addHeader("ETag", "\"v1\"").build())
            val res304 = EdgeFieldTransport.executeNetHttp(
                origin, "GET", "/etag", emptyMap(), null, binding, policy, expectedPin,
                "none", "none", null, null, 4096, 65536, 5000, System.currentTimeMillis() + 10_000L, customTls = customTls,
            )
            assertEquals(304, res304.status)
            assertFalse(res304.redirectBlocked)
            assertEquals("", res304.body)

            server.enqueue(MockResponse.Builder().code(302).addHeader("Location", "https://127.0.0.1:${server.port}/next").build())
            val redirErr = assertFailsWith<EdgeException> {
                EdgeFieldTransport.executeNetHttp(
                    origin, "GET", "/redir", emptyMap(), null, binding, policy, expectedPin,
                    "none", "none", null, null, 4096, 65536, 5000, System.currentTimeMillis() + 10_000L, customTls = customTls,
                )
            }
            assertEquals(com.agentswitch.kit.edge.EdgeErrorCode.EDGE_REDIRECT_BLOCKED, redirErr.code)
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
                req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j-rebind","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-rebind","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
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
        // U2/#6804: Public DNS domain rebinding to RFC1918 private LAN is blocked even if remote job sets allowApprovedPrivate = true!
        val pubJob = f.job.copy(jobId = "j-rebind", targetOrigin = "http://public.example", allowApprovedPrivate = true)
        rebindCo.handleStreamEvent(rebindApi, rKey, EdgeStreamEvent.JobPendingApproval(4, pubJob), this)
        rebindCo.approveJob("j-rebind", this)
        advanceUntilIdle()
        val resultReq = rebindTransport.requests.last { it.path.endsWith("/result") }.jsonBody!!
        assertEquals("edge_ssrf_blocked", resultReq["errorCode"]?.jsonPrimitive?.content)
    }

    @Test
    fun round2AuditFixesRevocationEnvelopeStaleSyncGrantClaimNetworkEpochAndCorruptIsolation() = runTest {
        val pin = "tls_sha256:" + "a".repeat(64)
        // 1. #6733: Revoked before first heartbeat stops queued work (even with valid local grant + lease.networkEpoch) & blocks approval.
        val f1 = Fixture()
        f1.co.updateGate(f1.gate)
        val httpsJob1 = f1.job.copy(
            executionState = "queued",
            dispatchEpoch = 1,
            targetOrigin = "https://site.example",
            targetIdentity = pin,
            canonicalActionPath = "mobile.net.diag",
        )
        f1.store.update(f1.key) {
            it.copy(
                localGrants = mapOf(
                    "g1" to EdgeLocalGrant(
                        grantId = "g1",
                        requesterScope = httpsJob1.requesterScope,
                        providerId = httpsJob1.providerId,
                        pairingEpoch = f1.key.pairingEpoch,
                        capabilityId = httpsJob1.capabilityId,
                        manifestHash = f1.hash,
                        effectiveRisk = httpsJob1.effectiveRisk,
                        canonicalActionPath = httpsJob1.canonicalActionPath,
                        paramsDigest = f1.digest,
                        targetOrigin = httpsJob1.targetOrigin,
                        targetIdentity = pin,
                        networkEpoch = "netA",
                        expiresAt = 200_000L,
                    ),
                ),
            )
        }
        val claimWithNet = FakeTransport({ req, _ ->
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f1.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[${KitJson.encodeToString(EdgePendingJob.serializer(), httpsJob1)}]}"""
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"j","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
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

        // 3. #6736/#6737/#6742/#6771/#6773: Strict local grant matching BEFORE `/claim`, no http:// grant, no scope escalation, no grant without server grantId/grantExpiresAt.
        val f3 = Fixture()
        f3.start(this)
        // Forged queued job with NO local grant -> refused BEFORE calling `/claim` (0 /claim, 0 DNS).
        f3.co.handleStreamEvent(f3.api, f3.key, EdgeStreamEvent.JobQueued(5, f3.job.copy(jobId = "j-forged", executionState = "queued", dispatchEpoch = 1)), this)
        advanceUntilIdle()
        assertEquals(0, f3.apiTransport.paths.count { it.endsWith("/claim") })
        assertTrue(f3.dns.isEmpty())

        // Grant on HTTPS GET /status persists EdgeLocalGrant ONLY with server grantId/grantExpiresAt; exact match runs, while DELETE /db or mutated risk/pin/path does NOT even call /claim!
        var claimedEpoch: String? = null
        val statusCanon = """{"method":"GET","path":"/status"}"""
        val statusDigest = EdgeCanonicalJson.sha256Hex(statusCanon)
        val deleteDigest = EdgeCanonicalJson.sha256Hex("""{"method":"DELETE","path":"/db"}""")
        val grantTransport = FakeTransport({ req, _ ->
            if (req.path.endsWith("/claim")) {
                claimedEpoch = req.jsonBody?.get("networkEpoch")?.jsonPrimitive?.contentOrNull
            }
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j1","executionState":"accepted","dispatchEpoch":1,"grantId":"gr-1","grantExpiresAt":200000,"lease":{"jobId":"j1","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":${JsonPrimitive(statusCanon)}}}"""
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"j2","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j2","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":${JsonPrimitive(statusCanon)}}}"""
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
        val httpsStatusJob = f3.job.copy(
            jobId = "j1",
            capabilityId = EdgeCapabilities.MOBILE_NET_HTTP,
            method = "GET",
            canonicalActionPath = "GET /status",
            targetOrigin = "https://site.example",
            targetIdentity = pin,
            paramsDigest = statusDigest,
            effectiveRisk = "scoped_read",
        )
        grantCo.handleStreamEvent(grantApi, gKey, EdgeStreamEvent.JobPendingApproval(4, httpsStatusJob), this)
        grantCo.approveJob("j1", this, grantTtlSec = 60, confirmedTargetIdentity = pin)
        advanceUntilIdle()
        assertEquals(1, grantStore.load(gKey).localGrants.size)
        // Escalated DELETE /db on same origin MUST NOT even call /claim!
        val escalatedJob = httpsStatusJob.copy(
            jobId = "j-del",
            executionState = "queued",
            dispatchEpoch = 1,
            method = "DELETE",
            canonicalActionPath = "DELETE /db",
            paramsDigest = deleteDigest,
            effectiveRisk = "mutating",
        )
        grantCo.handleStreamEvent(grantApi, gKey, EdgeStreamEvent.JobQueued(5, escalatedJob), this)
        advanceUntilIdle()
        assertEquals(0, grantTransport.paths.count { it.endsWith("/claim") })
        // Exact same scope executes via /claim!
        grantCo.handleStreamEvent(grantApi, gKey, EdgeStreamEvent.JobQueued(6, httpsStatusJob.copy(jobId = "j2", executionState = "queued", dispatchEpoch = 1)), this)
        advanceUntilIdle()
        assertEquals("netA", claimedEpoch)
        assertEquals(listOf("netA", "netA"), grantDns)

        // 4. #6742/#6771: 404/409 outbox skipped by flushPendingResults & cleaned by (jobId, dispatchEpoch) reconciliation; approve failure rolls back savedApprovals.
        var failResult404 = true
        var failApprove = true
        var pendingJobsJson = "[]"
        val outboxTransport = FakeTransport({ req, _ ->
            var code = 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":4,"pairingEpoch":"p","jobs":$pendingJobsJson}"""
                req.path.endsWith("/approval") -> {
                    if (failApprove) { code = 409; """{"error":"edge_conflict"}""" }
                    else """{"ok":true,"jobId":"j-ok","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-ok","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}"""
                }
                req.path.endsWith("/result") -> {
                    if (failResult404) { code = 409; """{"error":"edge_conflict"}""" }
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
        // Kept in outbox with reconcileNeeded=true on 409; flushPendingResults skips reconcileNeeded instead of looping!
        assertTrue(outboxStore.load(oKey).pendingResults["j-ok"]?.reconcileNeeded == true)
        val resultCountBefore = outboxTransport.paths.count { it.endsWith("/result") }
        outboxCo.flushPendingResults(outboxApi, oKey)
        assertEquals(resultCountBefore, outboxTransport.paths.count { it.endsWith("/result") })
        // Even if server still lists j-ok with a NEWER dispatchEpoch=2, old dispatchEpoch=1 outbox item IS pruned!
        pendingJobsJson = "[${KitJson.encodeToString(EdgePendingJob.serializer(), f3.job.copy(jobId = "j-ok", dispatchEpoch = 2))}]"
        outboxStore.update(oKey) { it.copy(cursor = 4L) }
        outboxCo.syncAndReconcile(outboxApi, "fp", "d", this)
        assertTrue(outboxStore.load(oKey).pendingResults.isEmpty())

        // 5. #6801: Outer /approval & /claim envelope checks + savedApproval expiry/net/scope checks + earliest effectiveDeadline during /progress!
        var clock5 = 100_000L
        val dns5 = mutableListOf<String>()
        var failOuterClaim = true
        val store5 = MemoryEdgePartitionStore()
        val transport5 = FakeTransport({ req, _ ->
            if (req.path.endsWith("/progress")) clock5 = 105_001L
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> """{"ok":false,"jobId":"j-bad-outer","executionState":"accepted","dispatchEpoch":1,"grantId":"g-bad","grantExpiresAt":160000,"lease":{"jobId":"j-bad-outer","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":160000,"canonicalParamsJson":${JsonPrimitive(statusCanon)}}}"""
                req.path.endsWith("/claim") -> {
                    val okFlag = !failOuterClaim
                    """{"ok":$okFlag,"jobId":"q-ok","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"q-ok","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":160000,"canonicalParamsJson":${JsonPrimitive(statusCanon)}}}"""
                }
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"q-ok","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val api5 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), transport5, "fake")
        val co5 = EdgeCoordinator(
            store = store5,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> {
                        dns5.add("netA")
                        return emptyList()
                    }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { clock5 },
            ioDispatcher = Dispatchers.Unconfined,
        )
        co5.updateGate(f3.gate)
        val (k5, _) = co5.syncAndReconcile(api5, "fp", "d", this)
        val badOuterJob = httpsStatusJob.copy(jobId = "j-bad-outer")
        co5.handleStreamEvent(api5, k5, EdgeStreamEvent.JobPendingApproval(4, badOuterJob), this)
        assertFailsWith<EdgeException> { co5.approveJob("j-bad-outer", this, grantTtlSec = 60, confirmedTargetIdentity = pin) }
        assertTrue(store5.load(k5).localGrants.isEmpty())
        assertTrue(dns5.isEmpty())

        // Expired savedApproval MUST NOT call /claim.
        val qJob = httpsStatusJob.copy(jobId = "q-ok", executionState = "queued", dispatchEpoch = 1)
        val expiredSaved = EdgeSavedApproval(
            "q-ok",
            statusDigest,
            EdgeApprovalSnapshot(
                requesterScope = qJob.requesterScope,
                providerId = qJob.providerId,
                pairingEpoch = qJob.pairingEpoch,
                capabilityId = qJob.capabilityId,
                manifestHash = qJob.manifestHash,
                targetOrigin = qJob.targetOrigin,
                targetIdentity = pin,
                networkEpoch = "netA",
                paramsDigest = statusDigest,
                credentialRef = "none",
                credentialVersion = "none",
                expiresAt = 99_999L,
            ),
            90_000L,
        )
        store5.update(k5) { it.copy(savedApprovals = mapOf("q-ok" to expiredSaved)) }
        co5.handleStreamEvent(api5, k5, EdgeStreamEvent.JobQueued(5, qJob), this)
        advanceUntilIdle()
        assertEquals(0, transport5.paths.count { it.endsWith("/claim") })

        // Valid savedApproval with short expiresAt=105000: outer ok=false refused, then ok=true expires during /progress before DNS!
        val shortSaved = expiredSaved.copy(snapshot = expiredSaved.snapshot.copy(expiresAt = 105_000L))
        store5.update(k5) { it.copy(savedApprovals = mapOf("q-ok" to shortSaved)) }
        co5.handleStreamEvent(api5, k5, EdgeStreamEvent.JobQueued(6, qJob), this)
        advanceUntilIdle()
        assertTrue(dns5.isEmpty())
        // 6. #6804 + #6802/#6803 + #6818/#6820:
        //    Lost 503-after-commit on `/approval`, followed by a duplicate tap (which must NOT send a 2nd `/approval` or wipe `pendingLeaseRequests`),
        //    reconciles cleanly as `interrupted` even when Daemon reboot omits `paramsDigest`, while unknown server orphans are NOT touched!
        var approvalStatus = 503
        var pendingLostJson = """[{"jobId":"j-lost","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":0,"execLeaseIssued":false,"capabilityId":"mobile.net.path","manifestHash":"${f3.hash}","requesterScope":"local:terminal:t:se1","executionState":"pending_approval","deliveryState":"pending","paramsDigest":"${f3.digest}","deadlineAt":200000}]"""
        val lostTransport = FakeTransport({ req, _ ->
            val code = if (req.path.endsWith("/approval")) approvalStatus else 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":4,"pairingEpoch":"p","jobs":$pendingLostJson}"""
                req.path.endsWith("/approval") -> """{"error":"edge_internal_error"}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"j-lost","executionState":"interrupted","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url, code)
        })
        val lostStore = MemoryEdgePartitionStore()
        val lostApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), lostTransport, "fake")
        val lostCo = EdgeCoordinator(
            store = lostStore,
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
        lostCo.updateGate(f3.gate)
        val (lKey, _) = lostCo.syncAndReconcile(lostApi, "fp", "d", this)
        assertFailsWith<APIError> { lostCo.approveJob("j-lost", this) }
        assertTrue("j-lost" in lostStore.load(lKey).pendingLeaseRequests)
        // Duplicate approve tap after 503 MUST fail locally without sending a 2nd /approval or wiping pendingLeaseRequests (#6818)!
        approvalStatus = 409
        assertFailsWith<EdgeException> { lostCo.approveJob("j-lost", this) }
        assertEquals(1, lostTransport.paths.count { it.endsWith("/approval") })
        assertTrue("j-lost" in lostStore.load(lKey).pendingLeaseRequests)
        // Simulate Daemon restart: `/pending` returns `j-lost` reconciling with dispatchEpoch=1, execLeaseIssued=true, and NO paramsDigest, PLUS an unrelated orphan `j-other`!
        pendingLostJson = """[
            {"jobId":"j-lost","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":1,"execLeaseIssued":true,"capabilityId":"mobile.net.path","manifestHash":"${f3.hash}","requesterScope":"local:terminal:t:se1","executionState":"reconciling"},
            {"jobId":"j-other","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":1,"execLeaseIssued":true,"capabilityId":"mobile.net.path","manifestHash":"${f3.hash}","requesterScope":"local:terminal:t:se1","executionState":"reconciling"}
        ]"""
        lostCo.invalidateSession()
        val restoredCo = EdgeCoordinator(
            store = lostStore,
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
        restoredCo.updateGate(f3.gate)
        restoredCo.syncAndReconcile(lostApi, "fp", "d", this)
        val lostResults = lostTransport.requests.filter { it.path.endsWith("/result") }
        assertEquals(1, lostResults.size)
        assertEquals("/edge/jobs/j-lost/result", lostResults.single().path)
        assertEquals("interrupted", lostResults.single().jsonBody!!["state"]?.jsonPrimitive?.content)
        assertTrue(lostStore.load(lKey).pendingLeaseRequests.isEmpty())

        // 7. #6827/#6846: Continuously live stream (no reconnect) reconciles finished uncertain intent on a healthy heartbeat WITHOUT advancing cursor!
        var liveClock = 100_000L
        var liveCursor = 6L
        var livePending = """[{"jobId":"j-live","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":0,"execLeaseIssued":false,"capabilityId":"mobile.net.path","manifestHash":"${f3.hash}","requesterScope":"local:terminal:t:se1","executionState":"pending_approval","deliveryState":"pending","paramsDigest":"${f3.digest}","deadlineAt":200000}]"""
        val liveTransport = FakeTransport({ req, _ ->
            val code = if (req.path.endsWith("/approval")) 503 else 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":$liveCursor,"pairingEpoch":"p","jobs":$livePending}"""
                req.path.endsWith("/approval") -> """{"error":"edge_internal_error"}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"j-live","executionState":"interrupted","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url, code)
        })
        val liveStore = MemoryEdgePartitionStore()
        val liveApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), liveTransport, "fake")
        val liveCo = EdgeCoordinator(
            store = liveStore,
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
            nowMs = { liveClock },
            ioDispatcher = Dispatchers.Unconfined,
        )
        liveCo.updateGate(f3.gate)
        val (liveKey, _) = liveCo.syncAndReconcile(liveApi, "fp", "d", this)
        assertFailsWith<APIError> { liveCo.approveJob("j-live", this) }
        // Even if `/pending` returns a higher cursor=9 with another brand-new job, live intent reconcile MUST NOT advance cursor so SSE seq=7 still delivers & ACKs the new job (#6846)!
        liveCursor = 9L
        livePending = """[
            {"jobId":"j-live","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":1,"execLeaseIssued":true,"capabilityId":"mobile.net.path","manifestHash":"${f3.hash}","requesterScope":"local:terminal:t:se1","executionState":"accepted"},
            {"jobId":"j-new","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":0,"execLeaseIssued":false,"capabilityId":"mobile.net.path","manifestHash":"${f3.hash}","requesterScope":"local:terminal:t:se1","executionState":"pending_approval","deliveryState":"pending","paramsDigest":"${f3.digest}","deadlineAt":200000}
        ]"""
        liveClock += 3_000L
        liveCo.handleStreamEvent(liveApi, liveKey, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", liveClock)), this)
        val liveResults = liveTransport.requests.filter { it.path.endsWith("/result") }
        assertEquals(1, liveResults.size)
        assertEquals("interrupted", liveResults.single().jsonBody!!["state"]?.jsonPrimitive?.content)
        assertTrue(liveStore.load(liveKey).pendingLeaseRequests.isEmpty())
        assertEquals(6L, liveStore.load(liveKey).cursor)
        // Subsequent SSE event seq=7 for `j-new` is NOT dropped as duplicate and IS ACKed!
        val newJob = f3.job.copy(jobId = "j-new", capabilityId = EdgeCapabilities.MOBILE_NET_PATH, targetOrigin = null)
        liveCo.handleStreamEvent(liveApi, liveKey, EdgeStreamEvent.JobPendingApproval(7L, newJob, "d", "p"), this)
        assertEquals(7L, liveStore.load(liveKey).cursor)
        assertTrue("j-new" in liveStore.load(liveKey).pendingJobs)
        assertTrue(liveTransport.paths.any { it.endsWith("/j-new/notice-ack") })

        // 8. #6889/#6890: Re-approving same scope atomically replaces revoked G1 (allowApprovedPrivate=true) with G2 (false),
        //    and conflicting legacy localGrants fail closed (no /claim), while explicit job.grantId picks exact grant!
        val g1Private = EdgeLocalGrant(
            grantId = "G1",
            requesterScope = httpsStatusJob.requesterScope,
            providerId = httpsStatusJob.providerId,
            pairingEpoch = "p",
            capabilityId = httpsStatusJob.capabilityId,
            manifestHash = f3.hash,
            effectiveRisk = httpsStatusJob.effectiveRisk,
            method = httpsStatusJob.method,
            canonicalActionPath = httpsStatusJob.canonicalActionPath,
            paramsDigest = statusDigest,
            targetOrigin = httpsStatusJob.targetOrigin,
            targetIdentity = pin,
            networkEpoch = "netA",
            allowApprovedPrivate = true,
            expiresAt = 250_000L,
        )
        val g2NoPrivate = g1Private.copy(grantId = "G2", allowApprovedPrivate = false)
        val scopeStore = MemoryEdgePartitionStore()
        val scopeTransport = FakeTransport({ req, _ ->
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"${f3.hash}"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j-reapprove","executionState":"accepted","dispatchEpoch":1,"grantId":"G2","grantExpiresAt":200000,"lease":{"jobId":"j-reapprove","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":${JsonPrimitive(statusCanon)}}}"""
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"${req.path.split("/")[3]}","executionState":"accepted","dispatchEpoch":1,"grantId":"G2","lease":{"jobId":"${req.path.split("/")[3]}","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":190000,"canonicalParamsJson":${JsonPrimitive(statusCanon)}}}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"${req.path.split("/")[3]}","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val scopeApi = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), scopeTransport, "fake")
        val scopeCo = EdgeCoordinator(
            store = scopeStore,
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
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        scopeCo.updateGate(f3.gate)
        val (sKey, _) = scopeCo.syncAndReconcile(scopeApi, "fp", "d", this)
        // Seed stale revoked G1 (allowApprovedPrivate=true), then re-approve same scope with G2 (allowApprovedPrivate=false).
        scopeStore.update(sKey) { it.copy(localGrants = mapOf("G1" to g1Private)) }
        scopeCo.handleStreamEvent(scopeApi, sKey, EdgeStreamEvent.JobPendingApproval(4L, httpsStatusJob.copy(jobId = "j-reapprove"), "d", "p"), this)
        scopeCo.approveJob("j-reapprove", this, grantTtlSec = 60, confirmedTargetIdentity = pin)
        advanceUntilIdle()
        // G1 MUST be atomically replaced by G2!
        assertEquals(setOf("G2"), scopeStore.load(sKey).localGrants.keys)
        assertFalse(scopeStore.load(sKey).localGrants["G2"]!!.allowApprovedPrivate)
        // Queued job 3 runs under G2 (allowApprovedPrivate=false) -> RFC1918 rebind is SSRF-blocked!
        scopeCo.handleStreamEvent(scopeApi, sKey, EdgeStreamEvent.JobQueued(5L, httpsStatusJob.copy(jobId = "j-q3", executionState = "queued", dispatchEpoch = 1), deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        val q3Result = scopeTransport.requests.last { it.path.endsWith("/j-q3/result") }.jsonBody!!
        assertEquals("edge_ssrf_blocked", q3Result["errorCode"]?.jsonPrimitive?.content)

        // Historical conflict: both G1 (true) and G2 (false) present -> without job.grantId, fails closed (0 /claim)!
        scopeStore.update(sKey) { it.copy(localGrants = mapOf("G1" to g1Private, "G2" to g2NoPrivate)) }
        val claimsBeforeConflict = scopeTransport.paths.count { it.endsWith("/claim") }
        scopeCo.handleStreamEvent(scopeApi, sKey, EdgeStreamEvent.JobQueued(6L, httpsStatusJob.copy(jobId = "j-conflict", executionState = "queued", dispatchEpoch = 1), deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        assertEquals(claimsBeforeConflict, scopeTransport.paths.count { it.endsWith("/claim") })
        // With explicit job.grantId="G2", resolves ONLY G2 (allowApprovedPrivate=false) -> SSRF-blocked, never G1!
        scopeCo.handleStreamEvent(scopeApi, sKey, EdgeStreamEvent.JobQueued(7L, httpsStatusJob.copy(jobId = "j-exact", executionState = "queued", dispatchEpoch = 1, grantId = "G2"), deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        val exactResult = scopeTransport.requests.last { it.path.endsWith("/j-exact/result") }.jsonBody!!
        assertEquals("edge_ssrf_blocked", exactResult["errorCode"]?.jsonPrimitive?.content)
    }

    @Test
    fun queuedForegroundRecoveryAndSimultaneousOnceAndLateApprovalOrdering() = runTest {
        val caps = EdgeCapabilities.phase1Manifests()
        val hash = EdgeCanonicalJson.computeManifestHash(caps)
        val pin = "tls_sha256:" + "a".repeat(64)
        val canon = """{"method":"GET","path":"/status"}"""
        val digest = EdgeCanonicalJson.sha256Hex(canon)
        val gate = EdgeGateState(enabled = true, isDeviceUnlocked = true, isAppUnlocked = true, isForeground = true)
        val baseJob = EdgePendingJob(
            jobId = "j1",
            providerId = "device:d",
            pairingEpoch = "p",
            capabilityId = EdgeCapabilities.MOBILE_NET_HTTP,
            manifestHash = hash,
            requesterScope = "local:terminal:t:se1",
            method = "GET",
            canonicalActionPath = "GET /status",
            targetOrigin = "https://demo.invalid",
            targetIdentity = pin,
            paramsDigest = digest,
            deadlineAt = 300_000L,
        )

        // 1. #6911: Unverified queued job surfaces for foreground single-use confirmation -> Approve runs /claim (no /approval, no TTL grant); Deny suppresses re-pop!
        var pendingList = "[]"
        val dns1 = mutableListOf<String>()
        val t1 = FakeTransport({ req, _ ->
            val jobId = req.path.split("/").dropLast(1).last()
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":10,"pairingEpoch":"p","jobs":$pendingList}"""
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"$jobId","executionState":"accepted","dispatchEpoch":2,"grantId":"missing-g","lease":{"jobId":"$jobId","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":2,"networkEpoch":"netA","leaseExpiresAt":250000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"$jobId","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val store1 = MemoryEdgePartitionStore()
        val api1 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), t1, "fake")
        val co1 = EdgeCoordinator(
            store = store1,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> { dns1.add(hostname); return emptyList() }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        co1.updateGate(gate)
        val (k1, _) = co1.syncAndReconcile(api1, "fp", "d", this)
        val qConfirm = baseJob.copy(jobId = "q-confirm", executionState = "queued", dispatchEpoch = 2, grantId = "missing-g")
        val qDeny = baseJob.copy(jobId = "q-deny", executionState = "queued", dispatchEpoch = 2, grantId = "missing-g")
        pendingList = "[" +
            KitJson.encodeToString(EdgePendingJob.serializer(), qConfirm) + "," +
            KitJson.encodeToString(EdgePendingJob.serializer(), qDeny) + "]"
        co1.syncAndReconcile(api1, "fp", "d", this)
        advanceUntilIdle()
        // Neither auto-claimed; BOTH surfaced for explicit foreground single-use confirmation.
        assertEquals(0, t1.paths.count { it.endsWith("/claim") })
        assertEquals(setOf("q-confirm", "q-deny"), co1.currentSnapshot().pendingJobs.map { it.jobId }.toSet())
        // Foreground confirm invokes /claim on original dispatchEpoch=2 (never /approval) and creates NO TTL grant even if caller passes grantTtlSec!
        co1.approveJob("q-confirm", this, grantTtlSec = 120, confirmedTargetIdentity = pin)
        advanceUntilIdle()
        assertEquals(0, t1.paths.count { it.endsWith("/approval") })
        assertEquals(1, t1.paths.count { it.endsWith("/q-confirm/claim") })
        assertEquals(2, t1.requests.single { it.path.endsWith("/q-confirm/claim") }.jsonBody!!["dispatchEpoch"]?.jsonPrimitive?.int)
        assertTrue(store1.load(k1).localGrants.isEmpty())
        assertEquals(listOf("demo.invalid"), dns1)
        // Foreground deny suppresses re-pop across repeated syncs and never calls /approval.
        co1.denyJob("q-deny")
        assertEquals(0, t1.paths.count { it.endsWith("/approval") })
        co1.syncAndReconcile(api1, "fp", "d", this)
        advanceUntilIdle()
        assertFalse(co1.currentSnapshot().pendingJobs.any { it.jobId == "q-deny" })

        // 2. #6912 ① (`once`): Two simultaneous pending cards -> approve #1 with 120s grant G1 -> approve #2 once -> G1 stays valid and #3 auto-claims!
        val dns2 = mutableListOf<String>()
        val t2 = FakeTransport({ req, _ ->
            val jobId = req.path.split("/").dropLast(1).last()
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> {
                    val grantPart = if (jobId == "j1") ""","grantId":"G1","grantExpiresAt":220000""" else ""
                    """{"ok":true,"jobId":"$jobId","executionState":"accepted","dispatchEpoch":1$grantPart,"lease":{"jobId":"$jobId","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                }
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"$jobId","executionState":"accepted","dispatchEpoch":1,"grantId":"G1","lease":{"jobId":"$jobId","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"$jobId","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val store2 = MemoryEdgePartitionStore()
        val api2 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), t2, "fake")
        val co2 = EdgeCoordinator(
            store = store2,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> { dns2.add(hostname); return emptyList() }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        co2.updateGate(gate)
        val (k2, _) = co2.syncAndReconcile(api2, "fp", "d", this)
        co2.handleStreamEvent(api2, k2, EdgeStreamEvent.JobPendingApproval(4L, baseJob.copy(jobId = "j1", createdAt = 99_900L), "d", "p"), this)
        co2.handleStreamEvent(api2, k2, EdgeStreamEvent.JobPendingApproval(5L, baseJob.copy(jobId = "j2", createdAt = 99_910L), "d", "p"), this)
        co2.approveJob("j1", this, grantTtlSec = 120, confirmedTargetIdentity = pin)
        advanceUntilIdle()
        co2.approveJob("j2", this, grantTtlSec = null, confirmedTargetIdentity = pin)
        advanceUntilIdle()
        assertEquals(setOf("G1"), store2.load(k2).localGrants.keys)
        co2.handleStreamEvent(api2, k2, EdgeStreamEvent.JobQueued(6L, baseJob.copy(jobId = "j3", executionState = "queued", dispatchEpoch = 1, grantId = "G1"), deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        assertEquals(1, t2.paths.count { it.endsWith("/j3/claim") })
        assertEquals(3, dns2.size)

        // 3. #6912 ② (`late`): Concurrent late reply for revoked G1 MUST NOT overwrite newer G2!
        val holdFirstReply = CompletableDeferred<Unit>()
        val firstReachedServer = CompletableDeferred<Unit>()
        val dns3 = mutableListOf<String>()
        val t3 = FakeTransport({ req, _ ->
            val jobId = req.path.split("/").dropLast(1).last()
            if (req.path.endsWith("/j1/approval")) {
                firstReachedServer.complete(Unit)
                holdFirstReply.await()
            }
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":3,"pairingEpoch":"p","jobs":[]}"""
                req.path.endsWith("/approval") -> {
                    val gid = if (jobId == "j1") "G1" else "G2"
                    """{"ok":true,"jobId":"$jobId","executionState":"accepted","dispatchEpoch":1,"grantId":"$gid","grantExpiresAt":220000,"lease":{"jobId":"$jobId","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                }
                req.path.endsWith("/claim") -> """{"ok":true,"jobId":"$jobId","executionState":"accepted","dispatchEpoch":1,"grantId":"G2","lease":{"jobId":"$jobId","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"$jobId","executionState":"failed","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val store3 = MemoryEdgePartitionStore()
        val api3 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), t3, "fake")
        val co3 = EdgeCoordinator(
            store = store3,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> { dns3.add(hostname); return emptyList() }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        co3.updateGate(gate)
        val (k3, _) = co3.syncAndReconcile(api3, "fp", "d", this)
        co3.handleStreamEvent(api3, k3, EdgeStreamEvent.JobPendingApproval(4L, baseJob.copy(jobId = "j1"), "d", "p"), this)
        val firstAsync = async { co3.approveJob("j1", this@runTest, grantTtlSec = 120, confirmedTargetIdentity = pin) }
        firstReachedServer.await()
        // While j1's reply is held, Daemon revokes G1 and issues j2; user approves j2 -> G2!
        co3.handleStreamEvent(api3, k3, EdgeStreamEvent.JobPendingApproval(5L, baseJob.copy(jobId = "j2"), "d", "p"), this)
        co3.approveJob("j2", this, grantTtlSec = 120, confirmedTargetIdentity = pin)
        assertEquals(setOf("G2"), store3.load(k3).localGrants.keys)
        // Now release j1's late reply carrying revoked G1 -> MUST NOT overwrite G2 or re-insert G1!
        holdFirstReply.complete(Unit)
        firstAsync.await()
        advanceUntilIdle()
        assertEquals(setOf("G2"), store3.load(k3).localGrants.keys)
        co3.handleStreamEvent(api3, k3, EdgeStreamEvent.JobQueued(6L, baseJob.copy(jobId = "j3", executionState = "queued", dispatchEpoch = 1, grantId = "G2"), deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        assertEquals(1, t3.paths.count { it.endsWith("/j3/claim") })
        assertEquals(3, dns3.size)

        // 4. #6919 + #6920:
        //    (a) 409 `edge_expired` on `/claim` checks `/pending`, suppresses repeat `/claim` across re-syncs, prunes expired grant, and does not re-pop;
        //    (b) Known `job.grantId` with wrong or missing `reply.grantId` refuses execution while preserving `pendingLeaseRequests` for reconciliation!
        val qRevoked = baseJob.copy(jobId = "q-revoked", executionState = "queued", dispatchEpoch = 1, grantId = "G-rev")
        val qWrong = baseJob.copy(jobId = "q-wrong", executionState = "queued", dispatchEpoch = 1, grantId = "G-ok")
        val qMissing = baseJob.copy(jobId = "q-missing", executionState = "queued", dispatchEpoch = 1, grantId = "G-ok")
        var pending4 = "[${KitJson.encodeToString(EdgePendingJob.serializer(), qRevoked)}]"
        val dns4 = mutableListOf<String>()
        val t4 = FakeTransport({ req, _ ->
            val jobId = req.path.split("/").dropLast(1).last()
            var code = 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":10,"pairingEpoch":"p","jobs":$pending4}"""
                req.path.endsWith("/q-revoked/claim") -> { code = 409; """{"error":"edge_expired"}""" }
                req.path.endsWith("/q-wrong/claim") -> """{"ok":true,"jobId":"q-wrong","executionState":"accepted","dispatchEpoch":1,"grantId":"G-other","lease":{"jobId":"q-wrong","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                req.path.endsWith("/q-missing/claim") -> """{"ok":true,"jobId":"q-missing","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"q-missing","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                req.path.endsWith("/q-padded/claim") -> """{"ok":true,"jobId":"q-padded","executionState":"accepted","dispatchEpoch":1,"grantId":" G-ok ","lease":{"jobId":"q-padded","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"$jobId","executionState":"interrupted","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url, code)
        })
        val store4 = MemoryEdgePartitionStore()
        val api4 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), t4, "fake")
        val co4 = EdgeCoordinator(
            store = store4,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> { dns4.add(hostname); return emptyList() }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        co4.updateGate(gate)
        val k4 = EdgePartitionKey("fp", "d", "p")
        val seedGrant = EdgeLocalGrant(
            grantId = "G-rev",
            requesterScope = baseJob.requesterScope,
            providerId = "device:d",
            pairingEpoch = "p",
            capabilityId = baseJob.capabilityId,
            manifestHash = hash,
            effectiveRisk = baseJob.effectiveRisk,
            method = "GET",
            canonicalActionPath = "GET /status",
            paramsDigest = digest,
            targetOrigin = baseJob.targetOrigin,
            targetIdentity = pin,
            networkEpoch = "netA",
            expiresAt = 250_000L,
        )
        store4.update(k4) {
            it.copy(localGrants = mapOf("G-rev" to seedGrant, "G-ok" to seedGrant.copy(grantId = "G-ok")))
        }
        // First sync attempts 1 /claim -> 409 edge_expired -> persists blockedClaimKeys & prunes G-rev; 2 more syncs issue 0 extra /claim!
        repeat(3) {
            co4.syncAndReconcile(api4, "fp", "d", this)
            advanceUntilIdle()
        }
        assertEquals(1, t4.paths.count { it.endsWith("/q-revoked/claim") })
        assertFalse("G-rev" in store4.load(k4).localGrants)
        assertTrue(store4.load(k4).pendingLeaseRequests.isEmpty())
        assertTrue(co4.currentSnapshot().pendingJobs.isEmpty())

        // Known grantId with wrong, missing, or whitespace-padded /claim reply.grantId refuses execution AND keeps pendingLeaseRequests for reconciliation (#6920/#6943).
        val qPadded = baseJob.copy(jobId = "q-padded", executionState = "queued", dispatchEpoch = 1, grantId = "G-ok")
        pending4 = "[]"
        co4.handleStreamEvent(api4, k4, EdgeStreamEvent.JobQueued(11L, qWrong, deviceId = "d", pairingEpoch = "p"), this)
        co4.handleStreamEvent(api4, k4, EdgeStreamEvent.JobQueued(12L, qMissing, deviceId = "d", pairingEpoch = "p"), this)
        co4.handleStreamEvent(api4, k4, EdgeStreamEvent.JobQueued(13L, qPadded, deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        assertEquals(1, t4.paths.count { it.endsWith("/q-wrong/claim") })
        assertEquals(1, t4.paths.count { it.endsWith("/q-missing/claim") })
        assertEquals(1, t4.paths.count { it.endsWith("/q-padded/claim") })
        assertTrue(dns4.isEmpty())
        assertEquals(setOf("q-wrong", "q-missing", "q-padded"), store4.load(k4).pendingLeaseRequests.keys)

        // 5. #6952: `409 edge_expired` followed by a transient `/pending` 503 MUST keep `pendingLeaseRequests` (and suppress repeat `/claim`),
        //    so the next valid `/pending` reporting `reconciling` + `execLeaseIssued=true` atomically sends `interrupted`!
        val qDup = baseJob.copy(jobId = "q-dup", executionState = "queued", dispatchEpoch = 1, grantId = "G-dup")
        var pendingFailOnce = true
        var pendingDupJson = "[]"
        var blockedOnDiskBeforePending = false
        var markedIntentOnDiskBeforePending = false
        val dns5 = mutableListOf<String>()
        val store5 = MemoryEdgePartitionStore()
        val k5Pre = EdgePartitionKey("fp", "d", "p")
        val t5 = FakeTransport({ req, _ ->
            val jobId = req.path.split("/").dropLast(1).last()
            var code = 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> {
                    if (pendingFailOnce && pendingDupJson != "[]") {
                        // #6965: Verify `blockedClaimKeys` + marked `pendingLeaseRequests` are ALREADY persisted BEFORE `/pending` is sent!
                        val snapBeforePending = store5.load(k5Pre)
                        blockedOnDiskBeforePending = "q-dup|1|G-dup" in snapBeforePending.blockedClaimKeys
                        markedIntentOnDiskBeforePending = snapBeforePending.pendingLeaseRequests["q-dup"]?.pendingExpiredGrantId == "G-dup"
                        pendingFailOnce = false
                        code = 503
                        """{"error":"temporarily_unavailable"}"""
                    } else {
                        """{"snapshot":true,"cursor":10,"pairingEpoch":"p","jobs":$pendingDupJson}"""
                    }
                }
                req.path.endsWith("/q-dup/claim") -> { code = 409; """{"error":"edge_expired"}""" }
                req.path.endsWith("/result") -> """{"ok":true,"jobId":"$jobId","executionState":"interrupted","deliveryAcked":true}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url, code)
        })
        val api5 = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), t5, "fake")
        val co5 = EdgeCoordinator(
            store = store5,
            networkProvider = {
                object : EdgeNetworkBinding {
                    override val networkEpoch = "netA"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> { dns5.add(hostname); return emptyList() }
                    override fun isLost() = false
                    override fun observeNetPath() = JsonObject(emptyMap())
                }
            },
            availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
        )
        co5.updateGate(gate)
        val (k5, _) = co5.syncAndReconcile(api5, "fp", "d", this)
        store5.update(k5) { it.copy(localGrants = mapOf("G-dup" to seedGrant.copy(grantId = "G-dup"))) }
        // Duplicate `/claim` gets 409 edge_expired, then immediate `/pending` fails 503 -> blockKey + intent MUST already be on disk BEFORE `/pending`!
        pendingDupJson = """[{"jobId":"q-dup","providerId":"device:d","pairingEpoch":"p","dispatchEpoch":1,"execLeaseIssued":true,"capabilityId":"mobile.net.http","manifestHash":"$hash","requesterScope":"local:terminal:t:se1","executionState":"reconciling"}]"""
        co5.handleStreamEvent(api5, k5, EdgeStreamEvent.JobQueued(11L, qDup, deviceId = "d", pairingEpoch = "p"), this)
        advanceUntilIdle()
        assertTrue(blockedOnDiskBeforePending)
        assertTrue(markedIntentOnDiskBeforePending)
        assertEquals(1, t5.paths.count { it.endsWith("/q-dup/claim") })
        assertTrue("q-dup" in store5.load(k5).pendingLeaseRequests)
        assertTrue("G-dup" in store5.load(k5).localGrants)
        // Next authoritative `/pending` confirms `reconciling` + `execLeaseIssued=true` -> atomically reports `interrupted`, 0 extra `/claim`, 0 DNS!
        store5.update(k5) { it.copy(cursor = 9L) }
        co5.syncAndReconcile(api5, "fp", "d", this)
        advanceUntilIdle()
        assertEquals(1, t5.paths.count { it.endsWith("/q-dup/claim") })
        assertEquals(1, t5.paths.count { it.endsWith("/q-dup/result") })
        assertEquals("interrupted", t5.requests.single { it.path.endsWith("/q-dup/result") }.jsonBody!!["state"]?.jsonPrimitive?.content)
        assertTrue(store5.load(k5).pendingLeaseRequests.isEmpty())
        assertTrue(dns5.isEmpty())

        // 6. #6974: `/progress` 403 (`edge_disabled`) or 409 (`edge_stale_epoch`) at STARTED/EXECUTING MUST abort before field I/O,
        //    while 503 stays non-fatal; `/heartbeat` 403 invalidates same active partition, and a late 403 from an OLD partition NEVER disturbs the new partition!
        suspend fun runProgressCase(progressStatus: Int, failFromStep: Int): Pair<Int, EdgeUiSnapshot> {
            val dnsCount = java.util.concurrent.atomic.AtomicInteger(0)
            var stepCount = 0
            val tr = FakeTransport({ req, _ ->
                var code = 200
                val body = when {
                    req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                    req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":6,"pairingEpoch":"p","jobs":[]}"""
                    req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j-prog","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-prog","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                    req.path.endsWith("/progress") -> {
                        stepCount++
                        if (stepCount >= failFromStep) code = progressStatus
                        when (code) {
                            403 -> """{"error":"edge_disabled"}"""
                            409 -> """{"error":"edge_stale_epoch"}"""
                            503 -> """{"error":"unavailable"}"""
                            else -> """{"ok":true,"jobId":"j-prog","executionState":"running"}"""
                        }
                    }
                    req.path.endsWith("/result") -> """{"ok":true,"jobId":"j-prog","executionState":"failed","deliveryAcked":true}"""
                    else -> """{"ok":true}"""
                }
                body.toByteArray() to httpResponse(req.url, code)
            })
            val apiP = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), tr, "fake")
            val coP = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = {
                    object : EdgeNetworkBinding {
                        override val networkEpoch = "netA"
                        override val socketFactory: SocketFactory = SocketFactory.getDefault()
                        override fun resolveAll(hostname: String): List<InetAddress> { dnsCount.incrementAndGet(); return emptyList() }
                        override fun isLost() = false
                        override fun observeNetPath() = JsonObject(emptyMap())
                    }
                },
                availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
            )
            coP.updateGate(gate)
            val (kp, _) = coP.syncAndReconcile(apiP, "fp", "d", this)
            coP.handleStreamEvent(apiP, kp, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", 100_000L)), this)
            coP.handleStreamEvent(apiP, kp, EdgeStreamEvent.JobPendingApproval(7L, baseJob.copy(jobId = "j-prog"), "d", "p"), this)
            coP.approveJob("j-prog", this, confirmedTargetIdentity = pin)
            advanceUntilIdle()
            return dnsCount.get() to coP.currentSnapshot()
        }
        val (dns403Start, snap403Start) = runProgressCase(403, 1)
        assertEquals(0, dns403Start)
        assertFalse(snap403Start.canAcceptNewJob)
        val (dns403Exec, snap403Exec) = runProgressCase(403, 2)
        assertEquals(0, dns403Exec)
        assertFalse(snap403Exec.canAcceptNewJob)
        val (dns409Exec, snap409Exec) = runProgressCase(409, 2)
        assertEquals(0, dns409Exec)
        assertTrue(snap409Exec.canAcceptNewJob)
        val (dns503Start, _) = runProgressCase(503, 1)
        assertEquals(1, dns503Start)

        // Heartbeat 403 on active partition closes stream & invalidates session; stale-partition 403 on old API does NOT disturb new partition!
        var hbStatus = 200
        val trA = FakeTransport({ req, _ ->
            val code = if (req.path.endsWith("/heartbeat")) hbStatus else 200
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"pA","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":1,"pairingEpoch":"pA","jobs":[]}"""
                req.path.endsWith("/heartbeat") && code == 403 -> """{"error":"edge_disabled"}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url, code)
        })
        val trB = FakeTransport({ req, _ ->
            val body = when {
                req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"pB","manifestHash":"$hash"}}"""
                req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":1,"pairingEpoch":"pB","jobs":[]}"""
                else -> """{"ok":true}"""
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val apiA = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), trA, "fake")
        val apiB = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.6", 4713, EndpointKind.Lan)), trB, "fake")
        val coHb = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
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
        coHb.updateGate(gate)
        val (kA, _) = coHb.syncAndReconcile(apiA, "fpA", "d", this)
        hbStatus = 403
        assertFalse(coHb.handleStreamEvent(apiA, kA, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "pA", "cA", 100_000L)), this))
        assertFalse(coHb.currentSnapshot().canAcceptNewJob)
        // Switch to partition B -> late heartbeat event for old A is ignored without affecting B!
        val (kB, _) = coHb.syncAndReconcile(apiB, "fpB", "d", this)
        assertTrue(coHb.handleStreamEvent(apiB, kB, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "pB", "cB", 100_000L)), this))
        assertFalse(coHb.handleStreamEvent(apiA, kA, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "pA", "cA", 100_000L)), this))
        assertEquals("pB", coHb.currentSnapshot().pairingEpoch)
        assertTrue(coHb.currentSnapshot().canAcceptNewJob)

        // 7. #6975: Register 403 / Pending 403 / Register P2 + Pending 503 during EXECUTING MUST stop stale P1 job before field I/O!
        suspend fun runSessionGateCase(route: String, statusCode: Int): Int {
            val dnsCount = java.util.concurrent.atomic.AtomicInteger(0)
            var stepCount = 0
            var during = false
            lateinit var triggerHook: suspend () -> Unit
            val trG = FakeTransport({ req, _ ->
                var code = 200
                val body = when {
                    during && route == "repaired" && req.path.endsWith("/register") ->
                        """{"provider":{"providerId":"device:d","pairingEpoch":"p2","manifestHash":"$hash"}}"""
                    during && (req.path.endsWith("/$route") || (route == "repaired" && req.path.endsWith("/pending"))) -> {
                        code = statusCode
                        if (statusCode == 403) """{"error":"edge_disabled"}""" else """{"error":"unavailable"}"""
                    }
                    req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                    req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":6,"pairingEpoch":"p","jobs":[]}"""
                    req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j-sg","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-sg","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                    req.path.endsWith("/progress") -> {
                        stepCount++
                        if (stepCount == 2) {
                            during = true
                            try { triggerHook() } finally { during = false }
                        }
                        """{"ok":true,"jobId":"j-sg","executionState":"running"}"""
                    }
                    req.path.endsWith("/result") -> """{"ok":true,"jobId":"j-sg","executionState":"failed","deliveryAcked":true}"""
                    else -> """{"ok":true}"""
                }
                body.toByteArray() to httpResponse(req.url, code)
            })
            val apiG = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), trG, "fake")
            val coG = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = {
                    object : EdgeNetworkBinding {
                        override val networkEpoch = "netA"
                        override val socketFactory: SocketFactory = SocketFactory.getDefault()
                        override fun resolveAll(hostname: String): List<InetAddress> { dnsCount.incrementAndGet(); return emptyList() }
                        override fun isLost() = false
                        override fun observeNetPath() = JsonObject(emptyMap())
                    }
                },
                availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
            )
            coG.updateGate(gate)
            val (kg, _) = coG.syncAndReconcile(apiG, "fp", "d", this)
            coG.handleStreamEvent(apiG, kg, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", 100_000L)), this)
            coG.handleStreamEvent(apiG, kg, EdgeStreamEvent.JobPendingApproval(7L, baseJob.copy(jobId = "j-sg"), "d", "p"), this)
            triggerHook = {
                if (route == "heartbeat") {
                    coG.handleStreamEvent(apiG, kg, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", 100_000L)), this)
                } else {
                    runCatching { coG.syncAndReconcile(apiG, "fp", "d", this) }
                }
            }
            coG.approveJob("j-sg", this, confirmedTargetIdentity = pin)
            advanceUntilIdle()
            return dnsCount.get()
        }
        assertEquals(0, runSessionGateCase("register", 403))
        assertEquals(0, runSessionGateCase("pending", 403))
        assertEquals(0, runSessionGateCase("repaired", 503))
        assertEquals(1, runSessionGateCase("pending", 503))

        // 8. #6984: Sibling job receiving 403 `edge_disabled` on `/notice-ack`, `/approval`, or post-409 `/pending` MUST stop job A before field I/O!
        suspend fun runSiblingGateCase(route: String, statusCode: Int): Int {
            val dnsCount = java.util.concurrent.atomic.AtomicInteger(0)
            var stepCount = 0
            var during = false
            lateinit var triggerSibling: suspend () -> Unit
            val trS = FakeTransport({ req, _ ->
                var code = 200
                val body = when {
                    during && route == "post-claim" && req.path.endsWith("/claim") -> {
                        code = 409; """{"error":"edge_expired"}"""
                    }
                    during && (req.path.endsWith("/$route") || (route == "post-claim" && req.path.endsWith("/pending"))) -> {
                        code = statusCode
                        if (statusCode == 403) """{"error":"edge_disabled"}""" else """{"error":"unavailable"}"""
                    }
                    req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                    req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":6,"pairingEpoch":"p","jobs":[]}"""
                    req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j-sib-a","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-sib-a","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                    req.path.endsWith("/progress") -> {
                        stepCount++
                        if (stepCount == 2) {
                            during = true
                            try { triggerSibling() } finally { during = false }
                        }
                        """{"ok":true,"jobId":"j-sib-a","executionState":"running"}"""
                    }
                    req.path.endsWith("/result") -> """{"ok":true,"jobId":"j-sib-a","executionState":"failed","deliveryAcked":true}"""
                    else -> """{"ok":true}"""
                }
                body.toByteArray() to httpResponse(req.url, code)
            })
            val apiS = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), trS, "fake")
            val coS = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = {
                    object : EdgeNetworkBinding {
                        override val networkEpoch = "netA"
                        override val socketFactory: SocketFactory = SocketFactory.getDefault()
                        override fun resolveAll(hostname: String): List<InetAddress> { dnsCount.incrementAndGet(); return emptyList() }
                        override fun isLost() = false
                        override fun observeNetPath() = JsonObject(emptyMap())
                    }
                },
                availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
            )
            coS.updateGate(gate)
            val (ks, _) = coS.syncAndReconcile(apiS, "fp", "d", this)
            coS.handleStreamEvent(apiS, ks, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", 100_000L)), this)
            coS.handleStreamEvent(apiS, ks, EdgeStreamEvent.JobPendingApproval(7L, baseJob.copy(jobId = "j-sib-a"), "d", "p"), this)
            triggerSibling = {
                if (route == "post-claim") {
                    coS.handleStreamEvent(apiS, ks, EdgeStreamEvent.JobQueued(8L, baseJob.copy(jobId = "j-sib-b", executionState = "queued", dispatchEpoch = 1, grantId = "g"), deviceId = "d", pairingEpoch = "p"), this)
                    runCatching { coS.approveJob("j-sib-b", this, confirmedTargetIdentity = pin) }
                } else {
                    coS.handleStreamEvent(apiS, ks, EdgeStreamEvent.JobPendingApproval(8L, baseJob.copy(jobId = "j-sib-b"), "d", "p"), this)
                    if (route == "approval") runCatching { coS.approveJob("j-sib-b", this, confirmedTargetIdentity = pin) }
                }
            }
            coS.approveJob("j-sib-a", this, confirmedTargetIdentity = pin)
            advanceUntilIdle()
            return dnsCount.get()
        }
        assertEquals(0, runSiblingGateCase("notice-ack", 403))
        assertEquals(0, runSiblingGateCase("approval", 403))
        assertEquals(0, runSiblingGateCase("post-claim", 403))
        assertEquals(1, runSiblingGateCase("notice-ack", 503))
        assertEquals(1, runSiblingGateCase("approval", 503))
        assertEquals(1, runSiblingGateCase("post-claim", 503))

        // 9. #6995: `/pending` returning rotated pairingEpoch P2 during sync or Gap MUST freeze P1 before field I/O,
        //    and stale/duplicate sequenced `Revoked` (`seq <= cursor`) MUST be dropped without cancelling active job!
        suspend fun runEpochAndRevokeSeqCase(mode: String): Int {
            val dnsCount = java.util.concurrent.atomic.AtomicInteger(0)
            var stepCount = 0
            var during = false
            lateinit var triggerEvent: suspend () -> Unit
            val jobE = baseJob.copy(jobId = "j-ep")
            val trE = FakeTransport({ req, _ ->
                val body = when {
                    during && req.path.endsWith("/pending") -> {
                        val ep = if (mode == "changed" || mode == "gapChanged") "p2" else "p"
                        """{"snapshot":true,"cursor":7,"pairingEpoch":"$ep","jobs":[]}"""
                    }
                    req.path.endsWith("/register") -> """{"provider":{"providerId":"device:d","pairingEpoch":"p","manifestHash":"$hash"}}"""
                    req.path.endsWith("/pending") -> """{"snapshot":true,"cursor":7,"pairingEpoch":"p","jobs":[${KitJson.encodeToString(EdgePendingJob.serializer(), jobE)}]}"""
                    req.path.endsWith("/approval") -> """{"ok":true,"jobId":"j-ep","executionState":"accepted","dispatchEpoch":1,"lease":{"jobId":"j-ep","approvalDigest":"ad","pairingEpoch":"p","dispatchEpoch":1,"networkEpoch":"netA","leaseExpiresAt":220000,"canonicalParamsJson":${JsonPrimitive(canon)}}}"""
                    req.path.endsWith("/progress") -> {
                        stepCount++
                        if (stepCount == 2) {
                            during = true
                            try { triggerEvent() } finally { during = false }
                        }
                        """{"ok":true,"jobId":"j-ep","executionState":"running"}"""
                    }
                    req.path.endsWith("/result") -> """{"ok":true,"jobId":"j-ep","executionState":"failed","deliveryAcked":true}"""
                    else -> """{"ok":true}"""
                }
                body.toByteArray() to httpResponse(req.url)
            })
            val apiE = AgentSwitchAPI(FixedEndpoint(APIEndpoint("192.168.1.5", 4713, EndpointKind.Lan)), trE, "fake")
            val coE = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = {
                    object : EdgeNetworkBinding {
                        override val networkEpoch = "netA"
                        override val socketFactory: SocketFactory = SocketFactory.getDefault()
                        override fun resolveAll(hostname: String): List<InetAddress> { dnsCount.incrementAndGet(); return emptyList() }
                        override fun isLost() = false
                        override fun observeNetPath() = JsonObject(emptyMap())
                    }
                },
                availabilityProvider = { EdgeRuntimeAvailability("available") to EdgeRuntimeAvailability("available") },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
            )
            coE.updateGate(gate)
            val (ke, _) = coE.syncAndReconcile(apiE, "fp", "d", this)
            coE.handleStreamEvent(apiE, ke, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("d", "p", "conn", 100_000L)), this)
            triggerEvent = {
                when (mode) {
                    "changed", "unchanged" -> runCatching { coE.syncAndReconcile(apiE, "fp", "d", this) }
                    "gapChanged", "gapUnchanged" -> coE.handleStreamEvent(apiE, ke, EdgeStreamEvent.Gap(EdgeGapNotice(7L, "p")), this)
                    "oldSeq" -> coE.handleStreamEvent(apiE, ke, EdgeStreamEvent.Revoked(5L, "d", "p"), this)
                    "dupSeq" -> coE.handleStreamEvent(apiE, ke, EdgeStreamEvent.Revoked(7L, "d", "p"), this)
                    "freshSeq" -> coE.handleStreamEvent(apiE, ke, EdgeStreamEvent.Revoked(8L, "d", "p"), this)
                }
            }
            coE.approveJob("j-ep", this, confirmedTargetIdentity = pin)
            advanceUntilIdle()
            return dnsCount.get()
        }
        assertEquals(0, runEpochAndRevokeSeqCase("changed"))
        assertEquals(1, runEpochAndRevokeSeqCase("unchanged"))
        assertEquals(0, runEpochAndRevokeSeqCase("gapChanged"))
        assertEquals(1, runEpochAndRevokeSeqCase("gapUnchanged"))
        assertEquals(1, runEpochAndRevokeSeqCase("oldSeq"))
        assertEquals(1, runEpochAndRevokeSeqCase("dupSeq"))
        assertEquals(0, runEpochAndRevokeSeqCase("freshSeq"))
    }
}
