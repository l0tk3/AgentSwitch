package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeFieldTransport
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeHeartbeatChallenge
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgePartitionKey
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeStreamEvent
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import java.io.File
import java.net.InetAddress
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import javax.net.SocketFactory
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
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
            val approvalAttempts = AtomicInteger(0)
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
                        """{"error":"edge_expired"}""".toByteArray() to httpResponse(req.url, 409)
                    }
                    "/edge/jobs/job-ssrf/approval" -> {
                        approvalAttempts.incrementAndGet()
                        """{"error":"ssrf_should_never_approve"}""".toByteArray() to httpResponse(req.url, 500)
                    }
                    "/edge/heartbeat" -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                    else -> """{"ok":true}""".toByteArray() to httpResponse(req.url, 200)
                }
            })
            val retryApi = AgentSwitchAPI(FixedEndpoint(lan), retryTransport, token = "tok")
            val retryCo = EdgeCoordinator(
                store = MemoryEdgePartitionStore(),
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
            assertEquals(1, approvalAttempts.get(), "409 job attempted once; SSRF-blocked job must never call /approval")

            // Trigger Heartbeat + onNetworkChanged repeatedly -> MUST NOT re-attempt!
            retryCo.handleStreamEvent(retryApi, rKey, EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge("dev-1", "pe-1", "c1", 101_000L)), this)
            retryCo.onNetworkChanged()
            advanceUntilIdle()
            assertEquals(1, approvalAttempts.get(), "no retry storm on 409 or SSRF probe failure")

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
}
