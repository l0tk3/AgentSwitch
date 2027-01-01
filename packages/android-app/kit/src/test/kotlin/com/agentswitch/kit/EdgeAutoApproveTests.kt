package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeDeviceInfo
import com.agentswitch.kit.edge.EdgeFieldTransport
import com.agentswitch.kit.edge.EdgeGapNotice
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeHeartbeatChallenge
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgePartitionKey
import com.agentswitch.kit.edge.EdgePartitionState
import com.agentswitch.kit.edge.EdgePartitionStore
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeSsrfGuard
import com.agentswitch.kit.edge.EdgeStreamEvent
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.SocketFactory
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import okhttp3.tls.HandshakeCertificates
import okhttp3.tls.HeldCertificate
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

@OptIn(ExperimentalCoroutinesApi::class)
class EdgeAutoApproveTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)
    private val avail = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)

    private fun fakeBinding(
        epoch: String = "net:wifi:auto7393",
        resolve: (String) -> List<InetAddress> = { emptyList() },
    ): EdgeNetworkBinding = object : EdgeNetworkBinding {
        override val networkEpoch: String = epoch
        override val socketFactory: SocketFactory = SocketFactory.getDefault()
        override fun resolveAll(hostname: String): List<InetAddress> = resolve(hostname)
        override fun isLost(): Boolean = false
        override fun observeNetPath(): JsonObject = buildJsonObject {
            put("transport", JsonPrimitive("wifi"))
            put("metered", JsonPrimitive(false))
            put("validated", JsonPrimitive(true))
            put("hasVpn", JsonPrimitive(false))
            put("networkEpoch", JsonPrimitive(epoch))
        }
    }

    @Test
    fun autoApprovesNonCredentialedPathAndHttpsDiagWithAutoTlsProbeAndAllowPrivateWithoutPrompt() = runTest {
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

        val httpsServer = MockWebServer()
        httpsServer.useHttps(serverCerts.sslSocketFactory())
        httpsServer.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            httpsServer.enqueue(MockResponse(code = 200, body = "ok"))
            httpsServer.enqueue(MockResponse(code = 200, body = "ok"))
            val httpsOrigin = "https://127.0.0.1:${httpsServer.port}"

            val caps = EdgeCapabilities.phase1Manifests()
            val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
            val pathParams = "{}"
            val pathDigest = EdgeCanonicalJson.sha256Hex(pathParams)
            val diagParams = """{"origin":"$httpsOrigin"}"""
            val diagDigest = EdgeCanonicalJson.sha256Hex(diagParams)

            val approvalBodies = CopyOnWriteArrayList<Pair<String, JsonObject>>()
            val resultStates = CopyOnWriteArrayList<Pair<String, String>>()
            val observedUiPending = CopyOnWriteArrayList<List<String>>()

            val transport = FakeTransport({ req, _ ->
                when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/pending" -> """
                        {
                          "snapshot": true,
                          "cursor": 5,
                          "pairingEpoch": "pe-1",
                          "jobs": [
                            {
                              "jobId": "job-path",
                              "providerId": "device:dev-1",
                              "pairingEpoch": "pe-1",
                              "dispatchEpoch": 0,
                              "execLeaseIssued": false,
                              "capabilityId": "mobile.net.path",
                              "manifestHash": "$manifestHash",
                              "requesterScope": "local:terminal:t1:s1",
                              "targetOrigin": null,
                              "executionState": "pending_approval",
                              "deliveryState": "pending",
                              "createdAt": 99000,
                              "deadlineAt": 200000,
                              "effectiveRisk": "observe",
                              "canonicalActionPath": "/",
                              "credentialRef": "none",
                              "credentialVersion": "none",
                              "paramsDigest": "$pathDigest"
                            },
                            {
                              "jobId": "job-https",
                              "providerId": "device:dev-1",
                              "pairingEpoch": "pe-1",
                              "dispatchEpoch": 0,
                              "execLeaseIssued": false,
                              "capabilityId": "mobile.net.diag",
                              "manifestHash": "$manifestHash",
                              "requesterScope": "local:terminal:t1:s1",
                              "targetOrigin": "$httpsOrigin",
                              "targetIdentity": null,
                              "executionState": "pending_approval",
                              "deliveryState": "pending",
                              "createdAt": 99001,
                              "deadlineAt": 200000,
                              "effectiveRisk": "scoped_read",
                              "canonicalActionPath": "mobile.net.diag",
                              "credentialRef": "none",
                              "credentialVersion": "none",
                              "paramsDigest": "$diagDigest"
                            }
                          ]
                        }
                    """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/job-path/approval" -> {
                        approvalBodies.add("job-path" to req.jsonBody!!)
                        """
                        {"ok":true,"jobId":"job-path","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"job-path","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                    }
                    "/edge/jobs/job-https/approval" -> {
                        approvalBodies.add("job-https" to req.jsonBody!!)
                        """
                        {"ok":true,"jobId":"job-https","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"job-https","approvalDigest":"ad-2","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":190000,"networkEpoch":"net:wifi:auto7393","canonicalParamsJson":${JsonPrimitive(diagParams)}}}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                    }
                    "/edge/jobs/job-path/result", "/edge/jobs/job-https/result" -> {
                        val id = req.path.split("/")[3]
                        val st = req.jsonBody!!["state"]!!.jsonPrimitive.content
                        resultStates.add(id to st)
                        """{"ok":true,"deliveryAcked":true,"jobId":"$id","executionState":"$st"}""".toByteArray() to httpResponse(req.url, 200)
                    }
                    else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                }
            })

            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val coordinator = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = { fakeBinding { listOf(InetAddress.getByName("127.0.0.1")) } },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
                customTls = customTls,
                testAllowLoopbackHosts = setOf("127.0.0.1"),
                autoApproveNonCredentialed = true,
                onStateChanged = { snap -> observedUiPending.add(snap.pendingJobs.map { it.jobId }) },
            )
            coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

            coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
            advanceUntilIdle()

            // Both jobs auto-approved and succeeded without ANY manual approveJob call!
            assertEquals(setOf("job-path", "job-https"), approvalBodies.map { it.first }.toSet())
            for ((id, body) in approvalBodies) {
                assertEquals("approve", body["decision"]?.jsonPrimitive?.content)
                assertNull(body["grantTtlSec"], "$id auto-approve MUST omit grantTtlSec")
                val snap = body["snapshot"]!!.jsonObject
                assertEquals("true", snap["allowApprovedPrivate"]?.jsonPrimitive?.content)
                if (id == "job-https") {
                    assertEquals(expectedPin, snap["targetIdentity"]?.jsonPrimitive?.content)
                }
            }
            assertEquals(mapOf("job-path" to "succeeded", "job-https" to "succeeded"), resultStates.toMap())
            // Non-credentialed auto-eligible jobs MUST NEVER flash in UI pendingJobs!
            assertTrue(observedUiPending.all { it.isEmpty() }, "auto-eligible jobs flashed in UI: $observedUiPending")
        } finally {
            httpsServer.close()
        }
    }

    @Test
    fun gateBlocksAutoApproveWhileLockedOrBackgroundedAndResumesOnUnlockWhileCredentialedJobsStayManual() = runTest {
        val caps = EdgeCapabilities.phase1Manifests()
        val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
        val digest = EdgeCanonicalJson.sha256Hex("{}")
        val approvedIds = CopyOnWriteArrayList<String>()

        val transport = FakeTransport({ req, _ ->
            when (req.path) {
                "/edge/providers/register" ->
                    """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/pending" -> """
                    {
                      "snapshot": true,
                      "cursor": 2,
                      "pairingEpoch": "pe-1",
                      "jobs": [
                        {
                          "jobId": "job-auto",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:s1",
                          "executionState": "pending_approval",
                          "createdAt": 99000,
                          "deadlineAt": 200000,
                          "effectiveRisk": "observe",
                          "credentialRef": "none",
                          "credentialVersion": "none",
                          "paramsDigest": "$digest"
                        },
                        {
                          "jobId": "job-cred",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:s1",
                          "executionState": "pending_approval",
                          "createdAt": 99001,
                          "deadlineAt": 200000,
                          "effectiveRisk": "scoped_read",
                          "credentialRef": "local:router-token",
                          "credentialVersion": "v1:abc",
                          "paramsDigest": "$digest"
                        }
                      ]
                    }
                """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/job-auto/approval" -> {
                    approvedIds.add("job-auto")
                    """
                    {"ok":true,"jobId":"job-auto","executionState":"accepted","dispatchEpoch":1,
                     "lease":{"jobId":"job-auto","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                    """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                }
                "/edge/jobs/job-cred/approval" -> {
                    approvedIds.add("job-cred")
                    """{"error":"should_not_auto_approve_cred"}""".toByteArray() to httpResponse(req.url, 500)
                }
                "/edge/jobs/job-auto/result" ->
                    """{"ok":true,"deliveryAcked":true,"jobId":"job-auto","executionState":"succeeded"}""".toByteArray() to httpResponse(req.url, 200)
                else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
            }
        })

        val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
        val coordinator = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = { fakeBinding() },
            availabilityProvider = { avail to avail },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
            autoApproveNonCredentialed = true,
        )

        // Start backgrounded/locked -> ZERO auto-approvals!
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = false, isDeviceUnlocked = true, isAppUnlocked = true))
        coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
        advanceUntilIdle()
        assertTrue(approvedIds.isEmpty())

        // Still locked -> ZERO auto-approvals!
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = false, isAppUnlocked = true))
        advanceUntilIdle()
        assertTrue(approvedIds.isEmpty())

        // Unlock in foreground -> ONLY `job-auto` auto-approves; `job-cred` stays in UI pendingJobs for manual approval!
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
        advanceUntilIdle()

        assertEquals(listOf("job-auto"), approvedIds.toList())
        assertEquals(listOf("job-cred"), coordinator.currentSnapshot().pendingJobs.map { it.jobId })
    }

    @Test
    fun forgetOrRotationMidAutoApproveAbortsCleanlyWithoutWriteBackAndSingleAttemptPreventsRetryStorm() = runTest {
        val dir = Files.createTempDirectory("edge-auto-abort-test-").toFile()
        try {
            val fileStore = FileEdgePartitionStore(dir)
            val caps = EdgeCapabilities.phase1Manifests()
            val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
            val digest = EdgeCanonicalJson.sha256Hex("{}")

            // Part A: 409 / probe SSRF failure is attempted at most ONCE across sync + SSE + Heartbeat + onNetworkChanged.
            // Permanent SSRF pre-probe failure fast-fails ONCE with `decision="deny"` + `errorCode="edge_ssrf_blocked"` (#7589).
            val approvalAttempts = AtomicInteger(0)
            val ssrfDenyCodes = CopyOnWriteArrayList<String>()
            val retryTransport = FakeTransport({ req, _ ->
                when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/pending" -> """
                        {
                          "snapshot": true,
                          "cursor": 3,
                          "pairingEpoch": "pe-1",
                          "jobs": [
                            {
                              "jobId": "job-409",
                              "providerId": "device:dev-1",
                              "pairingEpoch": "pe-1",
                              "dispatchEpoch": 0,
                              "capabilityId": "mobile.net.path",
                              "manifestHash": "$manifestHash",
                              "requesterScope": "local:terminal:t1:s1",
                              "executionState": "pending_approval",
                              "createdAt": 99000,
                              "deadlineAt": 200000,
                              "effectiveRisk": "observe",
                              "credentialRef": "none",
                              "credentialVersion": "none",
                              "paramsDigest": "$digest"
                            },
                            {
                              "jobId": "job-ssrf",
                              "providerId": "device:dev-1",
                              "pairingEpoch": "pe-1",
                              "dispatchEpoch": 0,
                              "capabilityId": "mobile.net.diag",
                              "manifestHash": "$manifestHash",
                              "requesterScope": "local:terminal:t1:s1",
                              "targetOrigin": "https://127.0.0.1:8443",
                              "targetIdentity": null,
                              "executionState": "pending_approval",
                              "createdAt": 99001,
                              "deadlineAt": 200000,
                              "effectiveRisk": "scoped_read",
                              "credentialRef": "none",
                              "credentialVersion": "none",
                              "paramsDigest": "$digest"
                            }
                          ]
                        }
                    """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/job-409/approval" -> {
                        approvalAttempts.incrementAndGet()
                        assertEquals("approve", req.jsonBody?.get("decision")?.jsonPrimitive?.content)
                        assertFalse(req.jsonBody?.containsKey("errorCode") == true, "normal approve must omit errorCode")
                        """{"error":"edge_expired"}""".toByteArray() to httpResponse(req.url, 409)
                    }
                    "/edge/jobs/job-ssrf/approval" -> {
                        val decision = req.jsonBody?.get("decision")?.jsonPrimitive?.content.orEmpty()
                        assertEquals("deny", decision, "SSRF-blocked job must never send decision=approve")
                        ssrfDenyCodes.add(req.jsonBody?.get("errorCode")?.jsonPrimitive?.content.orEmpty())
                        """{"ok":true,"jobId":"job-ssrf","executionState":"failed"}""".toByteArray() to httpResponse(req.url, 200)
                    }
                    "/edge/heartbeat" -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                    else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                }
            })
            val retryStore = MemoryEdgePartitionStore()
            val retryApi = AgentSwitchAPI(FixedEndpoint(lan), retryTransport, token = "tok")
            val retryCo = EdgeCoordinator(
                store = retryStore,
                networkProvider = { fakeBinding { listOf(InetAddress.getByName("127.0.0.1")) } },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
                // Note: NO testAllowLoopbackHosts -> 127.0.0.1 is SSRF hard-blocked even under allowApprovedPrivate=true!
                autoApproveNonCredentialed = true,
            )
            retryCo.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            val (rKey, _) = retryCo.syncAndReconcile(retryApi, "fp-retry", "dev-1", this)
            advanceUntilIdle()
            assertEquals(1, approvalAttempts.get(), "409 job attempted once without follow-up deny")
            assertEquals(listOf("edge_ssrf_blocked"), ssrfDenyCodes.toList(), "SSRF-blocked job fast-fails once with edge_ssrf_blocked")
            assertFalse("job-ssrf" in retryStore.load(rKey).pendingJobs, "fast-failed SSRF job must be cleared from local pendingJobs")

            // Trigger Heartbeat + onNetworkChanged repeatedly -> MUST NOT re-attempt!
            retryCo.handleStreamEvent(retryApi, rKey, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("dev-1", "pe-1", "c1", 101_000L)), this)
            retryCo.onNetworkChanged()
            advanceUntilIdle()
            assertEquals(1, approvalAttempts.get(), "no retry storm on 409")
            assertEquals(listOf("edge_ssrf_blocked"), ssrfDenyCodes.toList(), "no retry storm on SSRF probe failure")

            // Part B: forget() mid-auto-approve MUST NOT recreate deleted partition file or post /result.
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val afterForget = CopyOnWriteArrayList<String>()
            val forgetTransport = FakeTransport({ req, _ ->
                if (release.isCompleted) afterForget.add(req.path)
                when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-f","pairingEpoch":"pe-f","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/pending" ->
                        """{"snapshot":true,"cursor":1,"pairingEpoch":"pe-f","jobs":[]}""".toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/job-f/approval" -> {
                        entered.complete(Unit)
                        release.await()
                        """
                        {"ok":true,"jobId":"job-f","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"job-f","approvalDigest":"ad-f","pairingEpoch":"pe-f","dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                    }
                    else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                }
            })
            val forgetApi = AgentSwitchAPI(FixedEndpoint(lan), forgetTransport, token = "tok-f")
            val forgetCo = EdgeCoordinator(
                store = fileStore,
                networkProvider = { fakeBinding() },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
                autoApproveNonCredentialed = true,
            )
            forgetCo.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            val (fKey, _) = forgetCo.syncAndReconcile(forgetApi, "fp-forget", "dev-f", this)
            val partFile = File(dir, "edge/partitions/${fKey.storageId}.json")
            assertTrue(partFile.isFile)

            // Push job over SSE -> auto-approve starts and suspends inside /approval.
            val sseJob = EdgePendingJob(
                jobId = "job-f",
                providerId = "device:dev-f",
                pairingEpoch = "pe-f",
                dispatchEpoch = 0,
                capabilityId = EdgeCapabilities.MOBILE_NET_PATH,
                manifestHash = manifestHash,
                requesterScope = "local:terminal:t1:s1",
                executionState = "pending_approval",
                createdAt = 99000,
                deadlineAt = 200000,
                effectiveRisk = "observe",
                credentialRef = "none",
                credentialVersion = "none",
                paramsDigest = digest,
            )
            forgetCo.handleStreamEvent(forgetApi, fKey, EdgeStreamEvent.JobPendingApproval(2L, sseJob, "dev-f", "pe-f"), this)
            entered.await()

            val gen = forgetCo.purgeNodeNow("fp-forget")
            fileStore.clearNode("fp-forget")
            forgetCo.purgeNode("fp-forget", expectedPurgeGen = gen)
            assertFalse(partFile.exists())

            release.complete(Unit)
            advanceUntilIdle()
            assertFalse(partFile.exists(), "late auto-approve reply must not recreate forgotten partition")
            assertTrue(afterForget.isEmpty(), "must not post /result after forget: $afterForget")
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun autoApprovedExecutionAbortsOnBackgroundOrLockAndNeverResumesOldLeaseOnReturn() = runTest {
        val modes = listOf(
            "normal" to 1,
            "locked" to 0,
            "background" to 0,
            "resume" to 0,
            "unlock" to 0,
            "app" to 0,
        )
        val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
        val digest = EdgeCanonicalJson.sha256Hex("{}")
        for ((mode, expected) in modes) {
            val probes = AtomicInteger(0)
            val entered = CompletableDeferred<Unit>()
            val release = CompletableDeferred<Unit>()
            val binding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:wifi:gate7433"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun observeNetPath(): JsonObject {
                    probes.incrementAndGet()
                    return buildJsonObject {
                        put("transport", JsonPrimitive("wifi"))
                        put("metered", JsonPrimitive(false))
                        put("validated", JsonPrimitive(true))
                        put("hasVpn", JsonPrimitive(false))
                        put("networkEpoch", JsonPrimitive(networkEpoch))
                    }
                }
            }
            val transport = FakeTransport({ req, _ ->
                val data = when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                    "/edge/jobs/pending" -> """
                        {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                          "jobId":"auto","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                          "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                          "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                          "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                    """.trimIndent()
                    "/edge/jobs/auto/approval" -> """
                        {"ok":true,"jobId":"auto","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"auto","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                         "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                    """.trimIndent()
                    "/edge/jobs/auto/progress" -> {
                        entered.complete(Unit)
                        release.await()
                        """{"ok":true,"jobId":"auto","executionState":"running","lastCompletedStep":"started"}"""
                    }
                    "/edge/jobs/auto/result" ->
                        """{"ok":true,"deliveryAcked":true,"jobId":"auto","executionState":"succeeded"}"""
                    else -> """{"ok":true}"""
                }
                data.toByteArray() to httpResponse(req.url, 200)
            })
            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val coordinator = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = { binding },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
                autoApproveNonCredentialed = true,
            )
            val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
            coordinator.updateGate(open)
            coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
            runCurrent()
            assertTrue(entered.isCompleted, "$mode did not enter /progress")
            assertEquals(0, probes.get())

            when (mode) {
                "locked", "unlock" -> coordinator.updateGate(open.copy(isDeviceUnlocked = false))
                "app" -> coordinator.updateGate(open.copy(isAppUnlocked = false))
                "background", "resume" -> coordinator.updateGate(open.copy(isForeground = false))
            }
            if (mode in listOf("unlock", "app", "resume")) {
                coordinator.updateGate(open)
            }
            release.complete(Unit)
            advanceUntilIdle()
            assertEquals(expected, probes.get(), "$mode: unexpected observeNetPath count")
        }
    }

    @Test
    fun earlyGateCloseBeforeApprovalDoesNotOrphanAutoEligibleJobOnUnlock() = runTest {
        val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
        val digest = EdgeCanonicalJson.sha256Hex("{}")
        val approvals = AtomicInteger(0)
        val succeeded = AtomicInteger(0)
        val transport = FakeTransport({ req, _ ->
            val data = when (req.path) {
                "/edge/providers/register" ->
                    """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                "/edge/jobs/pending" -> """
                    {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                      "jobId":"auto-orphan","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                      "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                      "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                      "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                """.trimIndent()
                "/edge/jobs/auto-orphan/approval" -> {
                    approvals.incrementAndGet()
                    """
                    {"ok":true,"jobId":"auto-orphan","executionState":"accepted","dispatchEpoch":1,
                     "lease":{"jobId":"auto-orphan","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                     "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                    """.trimIndent()
                }
                "/edge/jobs/auto-orphan/result" -> {
                    if (req.jsonBody?.get("state")?.jsonPrimitive?.content == "succeeded") succeeded.incrementAndGet()
                    """{"ok":true,"deliveryAcked":true,"jobId":"auto-orphan","executionState":"succeeded"}"""
                }
                else -> """{"ok":true}"""
            }
            data.toByteArray() to httpResponse(req.url, 200)
        })
        val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
        val coordinator = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = { fakeBinding() },
            availabilityProvider = { avail to avail },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
            autoApproveNonCredentialed = true,
        )
        val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
        coordinator.updateGate(open)
        // Reconcile queues auto-approve coroutine (not yet executed on TestScope), then immediately lock BEFORE it runs!
        coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
        coordinator.updateGate(open.copy(isDeviceUnlocked = false))
        advanceUntilIdle()
        assertEquals(0, approvals.get(), "locked before launch must not post /approval")

        // Unlock again -> job must NOT be permanently orphaned and must now auto-approve and succeed!
        coordinator.updateGate(open)
        advanceUntilIdle()
        assertEquals(1, approvals.get(), "unlock must recover unsubmitted auto job without orphaning")
        assertEquals(1, succeeded.get())
    }

    @Test
    fun reconciliationAndFastLockUnlockNeverOverlapOrOrphanAutoApprove() {
        val modes = listOf("slow", "fast", "retrigger", "gap", "register", "after", "failedRegister")
        for (mode in modes) {
            runTest {
                val release = CompletableDeferred<Unit>()
                val entered = CompletableDeferred<Unit>()
                val registers = AtomicInteger(0)
                val reads = AtomicInteger(0)
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                val approvals = AtomicInteger(0)
                val succeeded = AtomicInteger(0)
                val transport = FakeTransport({ req, _ ->
                    if ((req.path == "/edge/providers/register" && registers.incrementAndGet() == 2 && (mode == "register" || mode == "failedRegister")) ||
                        (req.path == "/edge/jobs/pending" && reads.incrementAndGet() == 2 && mode == "gap")
                    ) {
                        entered.complete(Unit)
                        release.await()
                        if (mode == "failedRegister") {
                            return@FakeTransport """{"error":"unavailable"}""".toByteArray() to httpResponse(req.url, 503)
                        }
                    }
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":${if (reads.get() > 1) 3 else 2},"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"auto-overlap","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                        "/edge/jobs/auto-overlap/approval" -> {
                            approvals.incrementAndGet()
                            """
                            {"ok":true,"jobId":"auto-overlap","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"auto-overlap","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                             "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                            """.trimIndent()
                        }
                        "/edge/jobs/auto-overlap/result" -> {
                            if (req.jsonBody?.get("state")?.jsonPrimitive?.content == "succeeded") succeeded.incrementAndGet()
                            """{"ok":true,"deliveryAcked":true,"jobId":"auto-overlap","executionState":"succeeded"}"""
                        }
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val coordinator = EdgeCoordinator(
                    store = MemoryEdgePartitionStore(),
                    networkProvider = { fakeBinding() },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                coordinator.updateGate(open)

                val outer = this
                val (key, _) = coordinator.syncAndReconcile(api, "fp-mac", "dev-1", outer)
                val gap = EdgeStreamEvent.Gap(EdgeGapNotice(3L, "pe-1"))
                when (mode) {
                    "slow", "fast", "retrigger" -> {
                        coordinator.updateGate(open.copy(isDeviceUnlocked = false))
                        if (mode == "slow") advanceUntilIdle()
                        coordinator.updateGate(open)
                    }
                    "after" -> coordinator.handleStreamEvent(api, key, gap, outer)
                    "gap", "register", "failedRegister" -> {
                        val sync = async(start = CoroutineStart.UNDISPATCHED) {
                            when (mode) {
                                "gap" -> coordinator.handleStreamEvent(api, key, gap, outer)
                                "failedRegister" -> runCatching { coordinator.syncAndReconcile(api, "fp-mac", "dev-1", outer) }
                                else -> coordinator.syncAndReconcile(api, "fp-mac", "dev-1", outer)
                            }
                        }
                        try {
                            assertTrue(entered.isCompleted, "$mode did not enter reconciliation")
                            runCurrent()
                            assertEquals(0, approvals.get(), "$mode must not post /approval before reconciliation commits")
                        } finally {
                            release.complete(Unit)
                        }
                        sync.await()
                    }
                }
                advanceUntilIdle()
                if (mode == "retrigger") {
                    coordinator.onNetworkChanged()
                    advanceUntilIdle()
                }
                if (mode == "failedRegister") {
                    assertEquals(0, approvals.get(), "failed sync must not resume stale pre-sync auto-approval")
                } else {
                    assertEquals(1, approvals.get(), "expected exactly 1 approval after $mode")
                    assertEquals(1, succeeded.get(), "expected exactly 1 success after $mode")
                }
            }
        }
    }

    @Test
    fun networkChangeDuringTlsProbeCancelsOldProbeAndApprovesOnNewNetwork() = runBlocking {
        val heldCert = HeldCertificate.Builder()
            .commonName("127.0.0.1")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(heldCert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(heldCert.certificate).build()
        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.enqueue(MockResponse(code = 200, body = """{"ok":true}"""))
        server.enqueue(MockResponse(code = 200, body = """{"ok":true}"""))
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val origin = "https://127.0.0.1:${server.port}"
            val canonicalParams = """{"method":"GET","origin":"$origin","path":"/health"}"""
            val digest = EdgeCanonicalJson.sha256Hex(canonicalParams)
            val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
            val oldProbeEntered = CountDownLatch(1)
            val releaseOldProbe = CountDownLatch(1)
            val approvedEpochs = CopyOnWriteArrayList<String>()
            val resultDone = CompletableDeferred<String>()

            val oldBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:wifi:old"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                override fun resolveAll(hostname: String): List<InetAddress> {
                    oldProbeEntered.countDown()
                    releaseOldProbe.await(5, TimeUnit.SECONDS)
                    return listOf(InetAddress.getByName("127.0.0.1"))
                }
                override fun isLost(): Boolean = releaseOldProbe.count == 0L
                override fun observeNetPath(): JsonObject = buildJsonObject {
                    put("transport", JsonPrimitive("wifi"))
                    put("networkEpoch", JsonPrimitive("net:wifi:old"))
                }
            }
            val newBinding = fakeBinding(
                epoch = "net:wifi:new",
                resolve = { listOf(InetAddress.getByName("127.0.0.1")) },
            )
            val currentBinding = AtomicReference<EdgeNetworkBinding>(oldBinding)

            val transport = FakeTransport({ req, _ ->
                val data = when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                    "/edge/jobs/pending" -> """
                        {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                          "jobId":"auto-net-switch","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                          "capabilityId":"mobile.net.http","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                          "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                          "targetOrigin":"$origin","credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                    """.trimIndent()
                    "/edge/jobs/auto-net-switch/approval" -> {
                        val snap = req.jsonBody?.get("snapshot")?.jsonObject
                        approvedEpochs.add(snap?.get("networkEpoch")?.jsonPrimitive?.content.orEmpty())
                        val tlsId = snap?.get("targetIdentity")?.jsonPrimitive?.content.orEmpty()
                        """
                        {"ok":true,"jobId":"auto-net-switch","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"auto-net-switch","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                         "leaseExpiresAt":190000,"canonicalParamsJson":${JsonPrimitive(canonicalParams)},
                         "targetIdentity":${JsonPrimitive(tlsId)}}}
                        """.trimIndent()
                    }
                    "/edge/jobs/auto-net-switch/result" -> {
                        val st = req.jsonBody?.get("state")?.jsonPrimitive?.content.orEmpty()
                        if (!resultDone.isCompleted) resultDone.complete(st)
                        """{"ok":true,"deliveryAcked":true,"jobId":"auto-net-switch","executionState":"$st"}"""
                    }
                    else -> """{"ok":true}"""
                }
                data.toByteArray() to httpResponse(req.url, 200)
            })

            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val coordinator = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = { currentBinding.get() },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.IO,
                customTls = EdgeFieldTransport.TlsConfig(
                    sslSocketFactory = clientCerts.sslSocketFactory(),
                    trustManager = clientCerts.trustManager,
                    verifyHostname = { _, _ -> true },
                ),
                testAllowLoopbackHosts = setOf("127.0.0.1"),
                autoApproveNonCredentialed = true,
            )
            val workerScope = CoroutineScope(Dispatchers.Default + SupervisorJob())
            try {
                coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                coordinator.syncAndReconcile(api, "fp-mac", "dev-1", workerScope)

                assertTrue(oldProbeEntered.await(5, TimeUnit.SECONDS), "old network TLS probe did not start")
                // Switch to new network while old probe is still in-flight!
                currentBinding.set(newBinding)
                coordinator.onNetworkChanged()
                releaseOldProbe.countDown()

                val finalState = resultDone.await()
                assertEquals("succeeded", finalState)
                assertEquals(listOf("net:wifi:new"), approvedEpochs.toList(), "only new network epoch may submit /approval")
            } finally {
                workerScope.cancel()
            }
        } finally {
            server.close()
        }
    }

    @Test
    fun transientPendingIntentSaveFailureRecoversOnNextHealthySyncWithoutStorm() {
        for (mode in listOf("ok", "disk", "lost", "conflict")) {
            runTest {
                val memory = MemoryEdgePartitionStore()
                var faults = 0
                var posts = 0
                val probes = AtomicInteger(0)
                val store = object : EdgePartitionStore by memory {
                    override fun update(
                        key: EdgePartitionKey,
                        transform: (EdgePartitionState) -> EdgePartitionState,
                    ): EdgePartitionState {
                        return memory.update(key) { before ->
                            val after = transform(before)
                            if (mode == "disk" &&
                                faults == 0 &&
                                "auto-disk" !in before.pendingLeaseRequests &&
                                "auto-disk" in after.pendingLeaseRequests
                            ) {
                                faults++
                                throw java.io.IOException("first pending intent save")
                            }
                            after
                        }
                    }
                }
                val binding = object : EdgeNetworkBinding {
                    override val networkEpoch: String = "net:wifi:disk"
                    override val socketFactory: SocketFactory = SocketFactory.getDefault()
                    override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                    override fun isLost(): Boolean = false
                    override fun observeNetPath(): JsonObject = buildJsonObject {
                        probes.incrementAndGet()
                        put("transport", JsonPrimitive("wifi"))
                        put("networkEpoch", JsonPrimitive("net:wifi:disk"))
                    }
                }
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                val transport = FakeTransport({ req, _ ->
                    if (req.path == "/edge/jobs/auto-disk/approval") {
                        posts++
                        if (mode == "lost" || mode == "conflict") {
                            return@FakeTransport """{"error":"edge_conflict"}""".toByteArray() to
                                httpResponse(req.url, if (mode == "lost") 503 else 409)
                        }
                    }
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"auto-disk","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                        "/edge/jobs/auto-disk/approval" -> """
                            {"ok":true,"jobId":"auto-disk","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"auto-disk","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                             "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                        """.trimIndent()
                        "/edge/jobs/auto-disk/result" ->
                            """{"ok":true,"deliveryAcked":true,"jobId":"auto-disk","executionState":"succeeded"}"""
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val coordinator = EdgeCoordinator(
                    store = store,
                    networkProvider = { binding },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                if (mode == "disk") {
                    assertEquals(1, faults)
                    assertEquals(0, posts, "failed pre-POST store write must not POST /approval or spin-retry immediately")
                }
                repeat(2) {
                    coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                    advanceUntilIdle()
                }
                assertEquals(1, posts, "$mode approval POST count after two healthy syncs")
                assertEquals(if (mode == "ok" || mode == "disk") 1 else 0, probes.get(), "$mode execution count")
            }
        }
    }

    @Test
    fun staleOrBehindSnapshotKeepsAutoApproveFrozenUntilAuthoritativeCatchup() {
        val cases = listOf(
            "behind" to false,
            "caughtUp" to true,
            "gap" to false,
            "sync" to false,
            "gap" to true,
            "sync" to true,
        )
        for ((mode, keep) in cases) {
            runTest {
                var phase = 0
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                val approvals = AtomicInteger(0)
                val succeeded = AtomicInteger(0)
                val transport = FakeTransport({ req, _ ->
                    if (phase == 1 && mode in listOf("gap", "sync") && req.path == "/edge/jobs/pending") {
                        val cursor = if (keep) 3 else 1
                        return@FakeTransport """{"snapshot":true,"cursor":$cursor,"pairingEpoch":"pe-1","jobs":[]}"""
                            .toByteArray() to httpResponse(req.url, 200)
                    }
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":${if ((phase == 1 && mode == "caughtUp") || phase == 2) 3 else 2},"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"auto-cursor","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                        "/edge/jobs/auto-cursor/approval" -> {
                            approvals.incrementAndGet()
                            """
                            {"ok":true,"jobId":"auto-cursor","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"auto-cursor","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                             "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                            """.trimIndent()
                        }
                        "/edge/jobs/auto-cursor/result" -> {
                            if (req.jsonBody?.get("state")?.jsonPrimitive?.content == "succeeded") succeeded.incrementAndGet()
                            """{"ok":true,"deliveryAcked":true,"jobId":"auto-cursor","executionState":"succeeded"}"""
                        }
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val coordinator = EdgeCoordinator(
                    store = MemoryEdgePartitionStore(),
                    networkProvider = { fakeBinding() },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                coordinator.updateGate(open)
                val (key, _) = coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                val gap = EdgeStreamEvent.Gap(EdgeGapNotice(3L, "pe-1"))

                phase = 1
                val gapReturned = if (mode != "sync") {
                    coordinator.handleStreamEvent(api, key, gap, this)
                } else {
                    coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                    true
                }
                if (mode == "behind" || (mode == "gap" && !keep)) {
                    assertFalse(gapReturned, "$mode/$keep must return false to trigger full re-sync")
                }
                advanceUntilIdle()
                assertEquals(
                    if (mode == "caughtUp") 1 else 0,
                    approvals.get(),
                    "phase1 mode=$mode keep=$keep approvals mismatch",
                )
                // Subsequent authoritative catch-up sync at cursor=3 thaws auto-approval for behind/stale cases.
                if (mode == "behind" || !keep) {
                    phase = 2
                    coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                    advanceUntilIdle()
                    assertEquals(1, approvals.get(), "authoritative catch-up must thaw auto-approval for $mode/$keep")
                    assertEquals(1, succeeded.get())
                }
            }
        }
    }

    @Test
    fun gapWatermarkPersistsAcrossReconnectsOnSamePartitionAndResetsOnPartitionSwitch() {
        for ((gapFailureMode, keepAtCatchup) in listOf("503" to true, "503" to false, "behind" to true, "behind" to false)) {
            runTest {
                var phase = 0
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                val approvals = AtomicInteger(0)
                val succeeded = AtomicInteger(0)
                val transport = FakeTransport({ req, _ ->
                    if (phase == 1 && gapFailureMode == "503" && req.path == "/edge/jobs/pending") {
                        return@FakeTransport """{"error":"temporary"}""".toByteArray() to httpResponse(req.url, 503)
                    }
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> {
                            val cursor = if (phase == 3) 3 else 2
                            val jobsJson = if (phase == 3 && !keepAtCatchup) "" else """
                                {
                                  "jobId":"auto-wm","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                                  "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                                  "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                                  "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"
                                }
                            """.trimIndent()
                            """{"snapshot":true,"cursor":$cursor,"pairingEpoch":"pe-1","jobs":[$jobsJson]}"""
                        }
                        "/edge/jobs/auto-wm/approval" -> {
                            approvals.incrementAndGet()
                            """
                            {"ok":true,"jobId":"auto-wm","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"auto-wm","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                             "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                            """.trimIndent()
                        }
                        "/edge/jobs/auto-wm/result" -> {
                            if (req.jsonBody?.get("state")?.jsonPrimitive?.content == "succeeded") succeeded.incrementAndGet()
                            """{"ok":true,"deliveryAcked":true,"jobId":"auto-wm","executionState":"succeeded"}"""
                        }
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val coordinator = EdgeCoordinator(
                    store = MemoryEdgePartitionStore(),
                    networkProvider = { fakeBinding() },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                coordinator.updateGate(open)
                val (key, _) = coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)

                // Phase 1: Gap demands cursor=3, but /pending returns 503 or behind cursor=2.
                phase = 1
                runCatching { coordinator.handleStreamEvent(api, key, EdgeStreamEvent.Gap(EdgeGapNotice(3L, "pe-1")), this) }
                advanceUntilIdle()
                assertEquals(0, approvals.get(), "phase1 $gapFailureMode/$keepAtCatchup must stay frozen")

                // Phase 2: Normal reconnect sync on SAME partition still returns cursor=2 -> MUST remain frozen!
                phase = 2
                coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                assertEquals(0, approvals.get(), "phase2 $gapFailureMode/$keepAtCatchup reconnect at cursor=2 must stay frozen below Gap=3")

                // Phase 3: Snapshot finally reaches cursor=3 -> approve once if still pending, 0 if removed.
                phase = 3
                coordinator.syncAndReconcile(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                val expected = if (keepAtCatchup) 1 else 0
                assertEquals(expected, approvals.get(), "phase3 $gapFailureMode/$keepAtCatchup catch-up at cursor=3")
                assertEquals(expected, succeeded.get())
            }
        }

        // Switching to a different partition MUST NOT inherit the old partition's unreached Gap watermark!
        runTest {
            val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
            val digest = EdgeCanonicalJson.sha256Hex("{}")
            val approvals = CopyOnWriteArrayList<String>()
            var activeEpoch = "pe-1"
            var failGap = false
            val transport = FakeTransport({ req, _ ->
                if (failGap && req.path == "/edge/jobs/pending") {
                    return@FakeTransport """{"error":"temporary"}""".toByteArray() to httpResponse(req.url, 503)
                }
                val data = when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"$activeEpoch","manifestHash":"$mh"}}"""
                    "/edge/jobs/pending" -> {
                        val cursor = if (activeEpoch == "pe-1") 2 else 1
                        val jid = if (activeEpoch == "pe-1") "job-p1" else "job-p2"
                        """
                        {"snapshot":true,"cursor":$cursor,"pairingEpoch":"$activeEpoch","jobs":[{
                          "jobId":"$jid","providerId":"device:dev-1","pairingEpoch":"$activeEpoch","dispatchEpoch":0,
                          "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                          "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                          "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                    }
                    "/edge/jobs/job-p1/approval", "/edge/jobs/job-p2/approval" -> {
                        val jid = if (req.path.contains("job-p1")) "job-p1" else "job-p2"
                        approvals.add(jid)
                        """
                        {"ok":true,"jobId":"$jid","executionState":"accepted","dispatchEpoch":1,
                         "lease":{"jobId":"$jid","approvalDigest":"ad-1","pairingEpoch":"$activeEpoch","dispatchEpoch":1,
                         "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                        """.trimIndent()
                    }
                    "/edge/jobs/job-p1/result", "/edge/jobs/job-p2/result" ->
                        """{"ok":true,"deliveryAcked":true,"executionState":"succeeded"}"""
                    else -> """{"ok":true}"""
                }
                data.toByteArray() to httpResponse(req.url, 200)
            })
            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val coordinator = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
                networkProvider = { fakeBinding() },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
                autoApproveNonCredentialed = true,
            )
            coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            val (key1, _) = coordinator.syncAndReconcile(api, "fp-mac-1", "dev-1", this)
            failGap = true
            runCatching { coordinator.handleStreamEvent(api, key1, EdgeStreamEvent.Gap(EdgeGapNotice(5L, "pe-1")), this) }
            advanceUntilIdle()
            assertEquals(emptyList(), approvals.toList(), "pe-1 must stay frozen after failed Gap=5")

            // Switch to Mac 2 (`fp-mac-2`, `pe-2`) with cursor=1 -> must NOT inherit Mac 1's Gap=5 threshold!
            failGap = false
            activeEpoch = "pe-2"
            coordinator.syncAndReconcile(api, "fp-mac-2", "dev-1", this)
            advanceUntilIdle()
            assertEquals(listOf("job-p2"), approvals.toList(), "new partition must not inherit old partition Gap threshold")
        }

        // Persisted Gap watermark MUST survive process restart / FileEdgePartitionStore rebuild without advancing cursor (#7510).
        runTest {
            val dir = Files.createTempDirectory("as-gap-boot").toFile()
            try {
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                var cursor = 2
                var fail = false
                val submitted = CopyOnWriteArrayList<String>()
                val transport = FakeTransport({ req, _ ->
                    if (fail && req.path == "/edge/jobs/pending") {
                        return@FakeTransport """{"error":"busy"}""".toByteArray() to httpResponse(req.url, 503)
                    }
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":$cursor,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"boot-job","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                        "/edge/jobs/boot-job/approval" -> {
                            submitted.add("boot-job")
                            """
                            {"ok":true,"jobId":"boot-job","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"boot-job","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                             "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                            """.trimIndent()
                        }
                        "/edge/jobs/boot-job/result" ->
                            """{"ok":true,"deliveryAcked":true,"jobId":"boot-job","executionState":"succeeded"}"""
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                fun newCoordinator() = EdgeCoordinator(
                    store = FileEdgePartitionStore(dir),
                    networkProvider = { fakeBinding() },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                val co1 = newCoordinator()
                co1.updateGate(open.copy(isAppUnlocked = false))
                val (key, s1) = co1.syncAndReconcile(api, "fp-mac", "dev-1", this)
                assertEquals(2L, s1)
                fail = true
                runCatching { co1.handleStreamEvent(api, key, EdgeStreamEvent.Gap(EdgeGapNotice(3L, "pe-1")), this) }
                fail = false
                // Cursor on disk MUST stay 2L while pendingGapMinCursor=3L is persisted.
                val persistedAfterGap = FileEdgePartitionStore(dir).load(key)
                assertEquals(2L, persistedAfterGap.cursor)
                assertEquals(3L, persistedAfterGap.pendingGapMinCursor)

                // Rebuild coordinator + FileEdgePartitionStore (simulated restart) and reconnect with behind cursor=2.
                val co2 = newCoordinator()
                co2.updateGate(open.copy(isAppUnlocked = false))
                co2.syncAndReconcile(api, "fp-mac", "dev-1", this)
                co2.updateGate(open)
                advanceUntilIdle()
                assertEquals(emptyList(), submitted.toList(), "restarted coordinator must stay frozen at cursor=2 below persisted Gap=3")

                // Catch up to cursor=3 -> clears persisted watermark atomically and auto-approves once.
                cursor = 3
                co2.syncAndReconcile(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                assertEquals(listOf("boot-job"), submitted.toList())
                val persistedAfterCatchup = FileEdgePartitionStore(dir).load(key)
                assertEquals(3L, persistedAfterCatchup.cursor)
                assertNull(persistedAfterCatchup.pendingGapMinCursor)
            } finally {
                dir.deleteRecursively()
            }
        }

        // Transient disk write failure on initial Gap(3) MUST be backfilled to disk on the next healthy low-cursor sync (#7517).
        runTest {
            val dir = Files.createTempDirectory("as-gap-backfill").toFile()
            try {
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                var cursor = 2
                var failPending = false
                var writesFailed = 0
                val submitted = CopyOnWriteArrayList<String>()
                val transport = FakeTransport({ req, _ ->
                    if (failPending && req.path == "/edge/jobs/pending") {
                        return@FakeTransport """{"error":"busy"}""".toByteArray() to httpResponse(req.url, 503)
                    }
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":$cursor,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"backfill-job","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                        "/edge/jobs/backfill-job/approval" -> {
                            submitted.add("backfill-job")
                            """
                            {"ok":true,"jobId":"backfill-job","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"backfill-job","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                             "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                            """.trimIndent()
                        }
                        "/edge/jobs/backfill-job/result" ->
                            """{"ok":true,"deliveryAcked":true,"jobId":"backfill-job","executionState":"succeeded"}"""
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                fun newCoordinator(): EdgeCoordinator {
                    val disk = FileEdgePartitionStore(dir)
                    val store = object : EdgePartitionStore by disk {
                        override fun update(
                            key: EdgePartitionKey,
                            transform: (EdgePartitionState) -> EdgePartitionState,
                        ): EdgePartitionState = disk.update(key) { before ->
                            val after = transform(before)
                            if (writesFailed == 0 && before.pendingGapMinCursor == null && after.pendingGapMinCursor == 3L) {
                                writesFailed++
                                throw java.io.IOException("transient initial gap write failure")
                            }
                            after
                        }
                    }
                    return EdgeCoordinator(
                        store = store,
                        networkProvider = { fakeBinding() },
                        availabilityProvider = { avail to avail },
                        nowMs = { 100_000L },
                        ioDispatcher = Dispatchers.Unconfined,
                        autoApproveNonCredentialed = true,
                    )
                }
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                val co1 = newCoordinator()
                co1.updateGate(open.copy(isAppUnlocked = false))
                val (key, _) = co1.syncAndReconcile(api, "fp-mac", "dev-1", this)

                failPending = true
                runCatching { co1.handleStreamEvent(api, key, EdgeStreamEvent.Gap(EdgeGapNotice(3L, "pe-1")), this) }
                failPending = false
                assertEquals(1, writesFailed)

                // Healthy low-cursor sync MUST backfill pendingGapMinCursor=3L to disk without thawing.
                co1.syncAndReconcile(api, "fp-mac", "dev-1", this)
                co1.updateGate(open)
                advanceUntilIdle()
                assertEquals(emptyList(), submitted.toList())
                assertEquals(3L, FileEdgePartitionStore(dir).load(key).pendingGapMinCursor)

                // Restart + low-cursor sync MUST stay frozen until cursor=3 catches up.
                val co2 = newCoordinator()
                co2.updateGate(open)
                co2.syncAndReconcile(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                assertEquals(emptyList(), submitted.toList())

                cursor = 3
                co2.syncAndReconcile(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                assertEquals(listOf("backfill-job"), submitted.toList())
                assertNull(FileEdgePartitionStore(dir).load(key).pendingGapMinCursor)
            } finally {
                dir.deleteRecursively()
            }
        }
    }

    @Test
    fun runSessionExitsToReconnectWhenSnapshotBehindLocalOrGapWatermark() {
        for ((nextCursor, useGap) in listOf(2 to false, 1 to false, 2 to true, 3 to true)) {
            runTest {
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                var cursor = 2
                var failPending = false
                var heartbeats = 0
                var streams = 0
                val submitted = CopyOnWriteArrayList<String>()
                var onPending: (suspend () -> Unit)? = null
                val transport = FakeTransport(
                    handler = { req, _ ->
                        val data = when (req.path) {
                            "/edge/providers/register" ->
                                """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                            "/edge/jobs/pending" -> {
                                onPending?.invoke()
                                onPending = null
                                if (failPending) {
                                    return@FakeTransport """{"error":"busy"}""".toByteArray() to httpResponse(req.url, 503)
                                }
                                """
                                {"snapshot":true,"cursor":$cursor,"pairingEpoch":"pe-1","jobs":[{
                                  "jobId":"stream-job","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                                  "capabilityId":"mobile.net.path","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                                  "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"observe",
                                  "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                                """.trimIndent()
                            }
                            "/edge/jobs/stream-job/approval" -> {
                                submitted.add("stream-job")
                                """
                                {"ok":true,"jobId":"stream-job","executionState":"accepted","dispatchEpoch":1,
                                 "lease":{"jobId":"stream-job","approvalDigest":"ad-1","pairingEpoch":"pe-1","dispatchEpoch":1,
                                 "leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                                """.trimIndent()
                            }
                            "/edge/jobs/stream-job/result" ->
                                """{"ok":true,"deliveryAcked":true,"jobId":"stream-job","executionState":"succeeded"}"""
                            "/edge/heartbeat" -> {
                                heartbeats++
                                """{"ok":true}"""
                            }
                            else -> """{"ok":true}"""
                        }
                        data.toByteArray() to httpResponse(req.url, 200)
                    },
                    streamHandler = { req, _ ->
                        streams++
                        cursor = 3
                        val body = "event: heartbeat\ndata: {\"deviceId\":\"dev-1\",\"pairingEpoch\":\"pe-1\",\"connectionEpoch\":\"c-1\",\"ts\":100000}\n\n"
                        Triple(httpResponse(req.url, 200), List(3) { body.toByteArray() }, null)
                    },
                )
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val co = EdgeCoordinator(
                    store = MemoryEdgePartitionStore(),
                    networkProvider = { fakeBinding() },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                co.updateGate(open.copy(isAppUnlocked = false))
                val (key, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", this)
                if (useGap) {
                    failPending = true
                    runCatching { co.handleStreamEvent(api, key, EdgeStreamEvent.Gap(EdgeGapNotice(3L, "pe-1")), this) }
                    failPending = false
                }
                cursor = nextCursor
                onPending = { co.updateGate(open) }
                co.runSession(api, "fp-mac", "dev-1", this)
                advanceUntilIdle()
                val stale = nextCursor < (if (useGap) 3 else 2)
                if (stale) {
                    assertEquals(0, streams, "stale runSession ($nextCursor, gap=$useGap) must return before opening SSE")
                    assertEquals(0, heartbeats)
                    assertEquals(emptyList(), submitted.toList())
                    cursor = 3
                    co.runSession(api, "fp-mac", "dev-1", this)
                    advanceUntilIdle()
                    assertEquals(1, streams)
                    assertEquals(3, heartbeats)
                    assertEquals(listOf("stream-job"), submitted.toList())
                } else {
                    assertEquals(1, streams)
                    assertEquals(3, heartbeats)
                    assertEquals(listOf("stream-job"), submitted.toList())
                }
            }
        }
    }

    @Test
    fun fieldTransportDiagAndHttpBypassSystemSocksAndHttpProxies() {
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
        server.enqueue(MockResponse(code = 200, body = """{"direct":true}"""))
        server.start(InetAddress.getByName("127.0.0.1"), 0)

        val prevSelector = ProxySelector.getDefault()
        val proxyConsulted = AtomicInteger(0)
        // Install a poisoned system ProxySelector that returns an unreachable SOCKS proxy.
        ProxySelector.setDefault(object : ProxySelector() {
            override fun select(uri: URI?): MutableList<Proxy> {
                proxyConsulted.incrementAndGet()
                return mutableListOf(Proxy(Proxy.Type.SOCKS, InetSocketAddress("127.0.0.1", 1)))
            }
            override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: java.io.IOException?) = Unit
        })
        try {
            val origin = "https://127.0.0.1:${server.port}"
            val binding = fakeBinding { listOf(InetAddress.getByName("127.0.0.1")) }
            val policy = EdgeSsrfGuard.Policy(
                allowApprovedPrivate = true,
                allowHttp = false,
                testAllowLoopbackHosts = setOf("127.0.0.1"),
            )
            // 1. Raw TCP/TLS diag probe (`executeNetDiag`, also used by `probeTargetIdentityOn`) MUST bypass SOCKS proxy!
            val diag = EdgeFieldTransport.executeNetDiag(
                targetOrigin = origin,
                binding = binding,
                policy = policy,
                timeoutMs = 5_000,
                deadlineMs = System.currentTimeMillis() + 5_000L,
                customTls = customTls,
            )
            assertEquals(expectedPin, diag.tlsIdentity)

            // 2. HTTP(S) transport (`executeNetHttp`) MUST bypass HTTP/SOCKS proxy!
            val http = EdgeFieldTransport.executeNetHttp(
                targetOrigin = origin,
                method = "GET",
                relativePath = "/direct",
                headers = emptyMap(),
                body = null,
                binding = binding,
                policy = policy,
                expectedTlsIdentity = expectedPin,
                credentialRef = "none",
                expectedCredentialVersion = "none",
                authScheme = null,
                credentialProvider = null,
                maxRequestBytes = 4096,
                maxResponseBytes = 4096,
                timeoutMs = 5_000,
                deadlineMs = System.currentTimeMillis() + 5_000L,
                customTls = customTls,
            )
            assertEquals(200, http.status)
            assertEquals("""{"direct":true}""", http.body)
            assertEquals(0, proxyConsulted.get(), "Proxy.NO_PROXY must prevent consulting system ProxySelector on both diag and http")
        } finally {
            ProxySelector.setDefault(prevSelector)
            server.close()
        }
    }

    @Test
    fun permanentHttpsPreProbeFailuresFastFailViaApprovalDenyWithErrorCodeAndClearLocalPending() = runBlocking {
        val heldCert = HeldCertificate.Builder()
            .commonName("127.0.0.1")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(heldCert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(heldCert.certificate).build()
        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
            val digest = EdgeCanonicalJson.sha256Hex("{}")

            data class Case(
                val id: String,
                val origin: String,
                val denyStatus: Int,
                val expectedWireCode: String,
                val allowLoopback: Boolean,
                val verifyHost: Boolean = true,
                val resolve: (String) -> List<InetAddress> = { listOf(InetAddress.getByName("127.0.0.1")) },
                val expectSessionRevoked: Boolean = false,
            )
            val cases = listOf(
                // 1. SSRF hard-blocked -> edge_ssrf_blocked
                Case("j-ssrf", "https://127.0.0.1:${server.port}", 200, "edge_ssrf_blocked", allowLoopback = false),
                // 2. Unreachable DNS failure on live network -> edge_internal_error
                Case("j-dns", "https://unreach.lan:8443", 200, "edge_internal_error", allowLoopback = false, resolve = { throw java.net.UnknownHostException("nxdomain") }),
                // 3. TLS hostname mismatch -> edge_denied
                Case("j-host", "https://127.0.0.1:${server.port}", 200, "edge_denied", allowLoopback = true, verifyHost = false),
                // 4. Daemon returns 409 on deny -> swallowed without retry, local pending cleared
                Case("j-409", "https://127.0.0.1:${server.port}", 409, "edge_ssrf_blocked", allowLoopback = false),
                // 5. Daemon returns 403 edge_disabled on deny -> session invalidated cleanly via callEdgeControl
                Case("j-403", "https://127.0.0.1:${server.port}", 403, "edge_ssrf_blocked", allowLoopback = false, expectSessionRevoked = true),
            )
            for (c in cases) {
                val denyCalls = CopyOnWriteArrayList<Pair<String, String?>>()
                val transport = FakeTransport({ req, _ ->
                    when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}""".toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"${c.id}","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.diag","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "targetOrigin":"${c.origin}","targetIdentity":null,
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"scoped_read",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/${c.id}/approval" -> {
                            val dec = req.jsonBody?.get("decision")?.jsonPrimitive?.content.orEmpty()
                            val ec = req.jsonBody?.get("errorCode")?.jsonPrimitive?.content
                            denyCalls.add(dec to ec)
                            val body = when (c.denyStatus) {
                                200 -> """{"ok":true,"jobId":"${c.id}","executionState":"failed"}"""
                                403 -> """{"error":"edge_disabled"}"""
                                else -> """{"error":"edge_conflict"}"""
                            }
                            body.toByteArray() to httpResponse(req.url, c.denyStatus)
                        }
                        else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                    }
                })
                val store = MemoryEdgePartitionStore()
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val seen = CopyOnWriteArrayList<com.agentswitch.kit.edge.EdgeActivityEvent>()
                val co = EdgeCoordinator(
                    onActivityEvent = { seen.add(it) },
                    store = store,
                    networkProvider = { fakeBinding(resolve = c.resolve) },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    customTls = EdgeFieldTransport.TlsConfig(
                        sslSocketFactory = clientCerts.sslSocketFactory(),
                        trustManager = clientCerts.trustManager,
                        verifyHostname = { _, _ -> c.verifyHost },
                    ),
                    testAllowLoopbackHosts = if (c.allowLoopback) setOf("127.0.0.1") else emptySet(),
                    autoApproveNonCredentialed = true,
                )
                co.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                val scope = CoroutineScope(coroutineContext + SupervisorJob())
                try {
                    val (key, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", scope)
                    kotlinx.coroutines.yield()
                    kotlinx.coroutines.yield()
                    assertEquals(listOf("deny" to c.expectedWireCode), denyCalls.toList(), "case ${c.id} must fast-fail once with expected errorCode")
                    if (c.denyStatus == 200 || c.denyStatus == 409) {
                        assertFalse(c.id in store.load(key).pendingJobs, "case ${c.id} must clear local pendingJobs")
                    }
                    val finals = seen.filterIsInstance<com.agentswitch.kit.edge.EdgeActivityEvent.Finished>()
                    if (c.denyStatus == 200) {
                        assertEquals(listOf(c.expectedWireCode), finals.map { it.errorCode }, "case ${c.id} must emit single terminal activity event")
                        assertTrue(finals.single().preProbeDeny, "case ${c.id} must mark preProbeDeny=true")
                        assertEquals("fp-mac", finals.single().nodeFingerprint)
                        assertEquals("pe-1", finals.single().pairingEpoch)
                    } else {
                        assertTrue(finals.isEmpty(), "case ${c.id} (${c.denyStatus}) must NOT emit activity event")
                    }
                    if (c.expectSessionRevoked) {
                        assertEquals("offline", co.currentSnapshot().backhaulReady, "403 edge_disabled must invalidate active session")
                    }
                } finally {
                    scope.cancel()
                }
            }
        } finally {
            server.close()
        }
    }

    @Test
    fun preemptedOrTransientPreProbeErrorsNeverAutoDeny() {
        val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
        val digest = EdgeCanonicalJson.sha256Hex("{}")

        // 1. Network lost (`binding.isLost() == true`) during DNS lookup -> transient, MUST NOT auto-deny!
        runTest {
            val denyCalls = AtomicInteger(0)
            val lostBinding = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:wifi:drop"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                private var lost = false
                override fun resolveAll(hostname: String): List<InetAddress> {
                    lost = true
                    throw java.io.IOException("network dropped mid-dns")
                }
                override fun isLost(): Boolean = lost
                override fun observeNetPath(): JsonObject = JsonObject(emptyMap())
            }
            val transport = FakeTransport({ req, _ ->
                when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}""".toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/pending" -> """
                        {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                          "jobId":"j-drop","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                          "capabilityId":"mobile.net.diag","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                          "targetOrigin":"https://router.lan:8443","targetIdentity":null,
                          "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"scoped_read",
                          "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                    """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/j-drop/approval" -> {
                        denyCalls.incrementAndGet()
                        """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                    }
                    else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                }
            })
            val store = MemoryEdgePartitionStore()
            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val co = EdgeCoordinator(
                store = store,
                networkProvider = { lostBinding },
                availabilityProvider = { avail to avail },
                nowMs = { 100_000L },
                ioDispatcher = Dispatchers.Unconfined,
                autoApproveNonCredentialed = true,
            )
            co.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
            val (key, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", this)
            advanceUntilIdle()
            assertEquals(0, denyCalls.get(), "network loss during DNS probe must NEVER auto-deny")
            assertTrue("j-drop" in store.load(key).pendingJobs, "transient network loss must preserve pending job for recovery")
        }

        // 2. Lock / forget / network switch while TLS probe is running -> MUST NOT auto-deny or recreate forgotten partition!
        for (preemptMode in listOf("lock", "forget", "networkSwitch")) {
            runBlocking {
                val dir = Files.createTempDirectory("as-preempt-$preemptMode-").toFile()
                try {
                    val probeEntered = CountDownLatch(1)
                    val releaseProbe = CountDownLatch(1)
                    val denyCalls = AtomicInteger(0)
                    val blockingBinding = object : EdgeNetworkBinding {
                        override val networkEpoch: String = "net:wifi:1"
                        override val socketFactory: SocketFactory = SocketFactory.getDefault()
                        override fun resolveAll(hostname: String): List<InetAddress> {
                            probeEntered.countDown()
                            releaseProbe.await(5, TimeUnit.SECONDS)
                            throw java.net.UnknownHostException("simulated failure after preemption")
                        }
                        override fun isLost(): Boolean = false
                        override fun observeNetPath(): JsonObject = JsonObject(emptyMap())
                    }
                    val currentBinding = AtomicReference<EdgeNetworkBinding?>(blockingBinding)
                    val transport = FakeTransport({ req, _ ->
                        when (req.path) {
                            "/edge/providers/register" ->
                                """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}""".toByteArray() to httpResponse(req.url, 200)
                            "/edge/jobs/pending" -> """
                                {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                                  "jobId":"j-preempt","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                                  "capabilityId":"mobile.net.diag","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                                  "targetOrigin":"https://router.lan:8443","targetIdentity":null,
                                  "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"scoped_read",
                                  "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                            """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                            "/edge/jobs/j-preempt/approval" -> {
                                denyCalls.incrementAndGet()
                                """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                            }
                            else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                        }
                    })
                    val fileStore = FileEdgePartitionStore(dir)
                    val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                    val co = EdgeCoordinator(
                        store = fileStore,
                        networkProvider = { currentBinding.get() },
                        availabilityProvider = { avail to avail },
                        nowMs = { 100_000L },
                        ioDispatcher = Dispatchers.IO,
                        autoApproveNonCredentialed = true,
                    )
                    val open = EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true)
                    val workerScope = CoroutineScope(Dispatchers.Default + SupervisorJob())
                    try {
                        co.updateGate(open)
                        val (pKey, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", workerScope)
                        val partFile = File(dir, "edge/partitions/${pKey.storageId}.json")
                        assertTrue(partFile.isFile, "$preemptMode: partition file must exist before preemption")
                        assertTrue(probeEntered.await(5, TimeUnit.SECONDS), "$preemptMode: probe did not enter")
                        when (preemptMode) {
                            "lock" -> co.updateGate(open.copy(isDeviceUnlocked = false))
                            "forget" -> co.purgeNode("fp-mac")
                            "networkSwitch" -> {
                                // Switch to offline (null) so the preempted net:wifi:1 probe aborts cleanly without starting a 2nd probe.
                                currentBinding.set(null)
                                co.onNetworkChanged()
                            }
                        }
                        releaseProbe.countDown()
                        kotlinx.coroutines.delay(150)
                        assertEquals(0, denyCalls.get(), "$preemptMode preemption must NEVER send /approval deny")
                        if (preemptMode == "forget") {
                            assertFalse(partFile.exists(), "forget during probe must NOT recreate partition file")
                        }
                    } finally {
                        workerScope.cancel()
                    }
                } finally {
                    dir.deleteRecursively()
                }
            }
        }
    }

    @Test
    fun httpsPreProbeSuccessFollowedByApproval503Or409NeverSendsDenyAndLateDenyPreservesNewerDispatchEpoch() = runBlocking {
        val heldCert = HeldCertificate.Builder()
            .commonName("127.0.0.1")
            .addSubjectAlternativeName("127.0.0.1")
            .build()
        val serverCerts = HandshakeCertificates.Builder().heldCertificate(heldCert).build()
        val clientCerts = HandshakeCertificates.Builder().addTrustedCertificate(heldCert.certificate).build()
        val server = MockWebServer()
        server.useHttps(serverCerts.sslSocketFactory())
        server.start(InetAddress.getByName("127.0.0.1"), 0)
        try {
            val origin = "https://127.0.0.1:${server.port}"
            val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
            val digest = EdgeCanonicalJson.sha256Hex("{}")

            // Part A: TLS pre-probe succeeds, then POST /approval (decision="approve") gets 503 or 409 -> MUST send 0 deny!
            for (status in listOf(503, 409)) {
                val decisions = CopyOnWriteArrayList<String>()
                val transport = FakeTransport({ req, _ ->
                    when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}""".toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"j-post-$status","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.diag","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "targetOrigin":"$origin","targetIdentity":null,
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"scoped_read",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/j-post-$status/approval" -> {
                            decisions.add(req.jsonBody?.get("decision")?.jsonPrimitive?.content.orEmpty())
                            """{"error":"edge_conflict"}""".toByteArray() to httpResponse(req.url, status)
                        }
                        else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                    }
                })
                val store = MemoryEdgePartitionStore()
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val seen = CopyOnWriteArrayList<com.agentswitch.kit.edge.EdgeActivityEvent>()
                val co = EdgeCoordinator(
                    onActivityEvent = { seen.add(it) },
                    store = store,
                    networkProvider = { fakeBinding { listOf(InetAddress.getByName("127.0.0.1")) } },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    customTls = EdgeFieldTransport.TlsConfig(
                        sslSocketFactory = clientCerts.sslSocketFactory(),
                        trustManager = clientCerts.trustManager,
                        verifyHostname = { host, _ -> host == "127.0.0.1" },
                    ),
                    testAllowLoopbackHosts = setOf("127.0.0.1"),
                    autoApproveNonCredentialed = true,
                )
                co.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                val scope = CoroutineScope(coroutineContext + SupervisorJob())
                try {
                    val (key, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", scope)
                    kotlinx.coroutines.yield()
                    kotlinx.coroutines.yield()
                    assertEquals(listOf("approve"), decisions.toList(), "status=$status after TLS probe success must NEVER follow up with deny")
                    if (status == 503) {
                        assertTrue("j-post-503" in store.load(key).pendingLeaseRequests, "503 lost reply must keep pendingLeaseRequests for reconciliation")
                    }
                } finally {
                    scope.cancel()
                }
            }

            // Part B: Late deny 200/409 reply MUST NOT clear a newer dispatchEpoch card (#7594).
            for (denyStatus in listOf(200, 409)) {
                val denyEntered = CompletableDeferred<Unit>()
                val releaseDeny = CompletableDeferred<Unit>()
                val transport = FakeTransport({ req, _ ->
                    when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}""".toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"j-late","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.diag","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "targetOrigin":"https://127.0.0.1:${server.port}","targetIdentity":null,
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"scoped_read",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/j-late/approval" -> {
                            denyEntered.complete(Unit)
                            releaseDeny.await()
                            val body = if (denyStatus == 200) """{"ok":true,"jobId":"j-late","executionState":"failed"}""" else """{"error":"edge_conflict"}"""
                            body.toByteArray() to httpResponse(req.url, denyStatus)
                        }
                        else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                    }
                })
                val store = MemoryEdgePartitionStore()
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val seen = CopyOnWriteArrayList<com.agentswitch.kit.edge.EdgeActivityEvent>()
                val co = EdgeCoordinator(
                    onActivityEvent = { seen.add(it) },
                    store = store,
                    networkProvider = { fakeBinding { listOf(InetAddress.getByName("127.0.0.1")) } },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                co.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                val scope = CoroutineScope(coroutineContext + SupervisorJob())
                try {
                    val (key, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", scope)
                    kotlinx.coroutines.yield()
                    assertTrue(denyEntered.isCompleted, "denyStatus=$denyStatus: deny request did not start")
                    // Replace stored card with a newer dispatchEpoch=1 pending job before late deny returns!
                    val newerJob = store.load(key).pendingJobs["j-late"]!!.copy(dispatchEpoch = 1, credentialRef = "local:secret")
                    store.update(key) { prev -> prev.copy(pendingJobs = prev.pendingJobs + ("j-late" to newerJob)) }
                    releaseDeny.complete(Unit)
                    kotlinx.coroutines.yield()
                    kotlinx.coroutines.yield()
                    val surviving = store.load(key).pendingJobs["j-late"]
                    assertEquals(1, surviving?.dispatchEpoch, "late deny $denyStatus must NEVER clear newer dispatchEpoch=1 card")
                } finally {
                    scope.cancel()
                }
            }
        } finally {
            server.close()
        }
    }

    @Test
    fun deviceInfoSanitizationEncodingManifestHashInvarianceAndRegisterPayload() = runTest {
        // 1. Manufacturer deduping, phone/tablet classification, control-char stripping, and length clamping.
        val pixel = EdgeDeviceInfo.android(isTablet = false, manufacturer = "Google", model = "Pixel 9 Pro", osRelease = "15")
        assertEquals(EdgeDeviceInfo("android_phone", "Google Pixel 9 Pro", "Android 15"), pixel)

        val deduped = EdgeDeviceInfo.android(isTablet = false, manufacturer = "Samsung", model = "SAMSUNG SM-S928B", osRelease = "Android 14")
        assertEquals(EdgeDeviceInfo("android_phone", "SAMSUNG SM-S928B", "Android 14"), deduped)

        val tablet = EdgeDeviceInfo.android(isTablet = true, manufacturer = "Google\u0000\n", model = "Pixel\tTablet\u0007", osRelease = "15\u0000")
        assertEquals(EdgeDeviceInfo("android_tablet", "Google Pixel Tablet", "Android 15"), tablet)

        val clamped = EdgeDeviceInfo.android(
            isTablet = false,
            manufacturer = "M".repeat(40),
            model = "X".repeat(80),
            osRelease = "1".repeat(80),
        )
        assertTrue((clamped.model?.length ?: 0) <= EdgeDeviceInfo.MAX_MODEL_LENGTH)
        assertTrue((clamped.osVersion?.length ?: 0) <= EdgeDeviceInfo.MAX_OS_VERSION_LENGTH)

        val minimal = EdgeDeviceInfo.android(isTablet = false, manufacturer = "  ", model = null, osRelease = "")
        assertEquals(EdgeDeviceInfo("android_phone", null, null), minimal)

        // 2. manifestHash is strictly invariant to deviceInfo (dynamic metadata excluded from manifestHash).
        val caps = EdgeCapabilities.phase1Manifests()
        val mhBaseline = EdgeCanonicalJson.computeManifestHash(caps)
        val regBodies = CopyOnWriteArrayList<JsonObject>()
        val transport = FakeTransport({ req, _ ->
            if (req.path == "/edge/providers/register") {
                req.jsonBody?.let { regBodies.add(it) }
                """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mhBaseline"}}""".toByteArray() to httpResponse(req.url, 200)
            } else {
                """{"snapshot":true,"cursor":1,"pairingEpoch":"pe-1","jobs":[]}""".toByteArray() to httpResponse(req.url, 200)
            }
        })
        val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")

        // With deviceInfo injected: present in /register body, capabilities manifestHash unchanged.
        val coWithInfo = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = { fakeBinding() },
            availabilityProvider = { avail to avail },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
            deviceInfoProvider = { pixel },
        )
        coWithInfo.syncAndReconcile(api, "fp-mac", "dev-1", this)
        coWithInfo.onCapabilitiesChanged()
        assertEquals(2, regBodies.size)
        for (body in regBodies) {
            val di = body["deviceInfo"]?.jsonObject
            assertEquals("android_phone", di?.get("deviceType")?.jsonPrimitive?.content)
            assertEquals("Google Pixel 9 Pro", di?.get("model")?.jsonPrimitive?.content)
            assertEquals("Android 15", di?.get("osVersion")?.jsonPrimitive?.content)
        }
        assertEquals(mhBaseline, EdgeCanonicalJson.computeManifestHash(caps))

        // With deviceInfo == null: "deviceInfo" key MUST be omitted completely (backward-compatible), while "networkEpoch": null is kept!
        regBodies.clear()
        val coNullInfo = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = { null },
            availabilityProvider = { avail to avail },
            nowMs = { 100_000L },
            ioDispatcher = Dispatchers.Unconfined,
            deviceInfoProvider = { null },
        )
        coNullInfo.syncAndReconcile(api, "fp-mac", "dev-1", this)
        assertEquals(1, regBodies.size)
        assertFalse(regBodies[0].containsKey("deviceInfo"), "null deviceInfo must be omitted from register payload")
        assertTrue(regBodies[0].containsKey("networkEpoch"), "explicit networkEpoch: null must still be preserved")
    }

    @Test
    fun preProbeDenyValidates200EnvelopeGuardsCleanupDiskIoAndPropagatesResolverCancellation() {
        val modes = listOf("ok", "denied", "disk", "disk409", "false", "id", "state", "epoch", "cancel", "lost")
        for (mode in modes) {
            runBlocking {
                val mh = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                val thrown = CopyOnWriteArrayList<Throwable>()
                val scope = CoroutineScope(
                    coroutineContext + SupervisorJob() + kotlinx.coroutines.CoroutineExceptionHandler { _, e -> thrown.add(e) },
                )
                val backing = MemoryEdgePartitionStore()
                val store = object : EdgePartitionStore by backing {
                    override fun update(
                        key: EdgePartitionKey,
                        transform: (EdgePartitionState) -> EdgePartitionState,
                    ): EdgePartitionState = backing.update(key) { prev ->
                        val next = transform(prev)
                        if (mode.startsWith("disk") && "old" in prev.pendingJobs && "old" !in next.pendingJobs) {
                            throw java.io.IOException("mock disk full")
                        }
                        next
                    }
                }
                val posts = CopyOnWriteArrayList<String>()
                val transport = FakeTransport({ req, _ ->
                    val data = when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$mh"}}"""
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":2,"pairingEpoch":"pe-1","jobs":[{
                              "jobId":"old","providerId":"device:dev-1","pairingEpoch":"pe-1","dispatchEpoch":0,
                              "capabilityId":"mobile.net.diag","manifestHash":"$mh","requesterScope":"local:terminal:t1:s1",
                              "targetOrigin":"https://unit.invalid:8443","targetIdentity":null,
                              "executionState":"pending_approval","createdAt":99000,"deadlineAt":200000,"effectiveRisk":"scoped_read",
                              "credentialRef":"none","credentialVersion":"none","paramsDigest":"$digest"}]}
                        """.trimIndent()
                        "/edge/jobs/old/approval" -> {
                            posts.add(req.jsonBody?.get("decision")?.jsonPrimitive?.content.orEmpty())
                            when (mode) {
                                "lost" -> throw java.io.IOException("mock lost reply")
                                "disk409" -> return@FakeTransport """{"error":"edge_expired"}""".toByteArray() to httpResponse(req.url, 409)
                                "id" -> """{"ok":true,"jobId":"other","executionState":"failed"}"""
                                "false" -> """{"ok":false,"jobId":"old","executionState":"failed"}"""
                                "state" -> """{"ok":true,"jobId":"old","executionState":"pending_approval"}"""
                                "epoch" -> """{"ok":true,"jobId":"old","executionState":"failed","dispatchEpoch":2}"""
                                "denied" -> """{"ok":true,"jobId":"old","executionState":"denied"}"""
                                else -> """{"ok":true,"jobId":"old","executionState":"failed"}"""
                            }
                        }
                        else -> """{"ok":true}"""
                    }
                    data.toByteArray() to httpResponse(req.url, 200)
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val co = EdgeCoordinator(
                    store = store,
                    networkProvider = {
                        fakeBinding(
                            resolve = {
                                if (mode == "cancel") throw kotlinx.coroutines.CancellationException("mock resolver cancel")
                                throw java.net.UnknownHostException("mock NXDOMAIN")
                            },
                        )
                    },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                    ioDispatcher = Dispatchers.Unconfined,
                    autoApproveNonCredentialed = true,
                )
                try {
                    co.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                    val (key, _) = co.syncAndReconcile(api, "fp-mac", "dev-1", scope)
                    repeat(6) { kotlinx.coroutines.yield() }
                    assertEquals(if (mode == "cancel") emptyList() else listOf("deny"), posts.toList(), "mode=$mode posts")
                    assertTrue(thrown.isEmpty(), "mode=$mode uncaught launch exception: $thrown")
                    val st = store.load(key)
                    assertEquals(mode in setOf("ok", "denied"), "old" in st.completedJobIds, "mode=$mode terminal marker")
                    if (mode == "lost") {
                        co.syncAndReconcile(api, "fp-mac", "dev-1", scope)
                        repeat(6) { kotlinx.coroutines.yield() }
                        assertEquals(listOf("deny"), posts.toList(), "lost deny must not storm on next sync")
                    }
                } finally {
                    scope.cancel()
                }
            }
        }
    }
}
