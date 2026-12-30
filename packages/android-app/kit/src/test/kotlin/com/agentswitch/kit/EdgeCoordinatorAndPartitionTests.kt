package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.SSEParser
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeHeartbeatChallenge
import com.agentswitch.kit.edge.EdgeGapNotice
import com.agentswitch.kit.edge.EdgeLocalGrant
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgePartitionKey
import com.agentswitch.kit.edge.EdgePendingJob
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.EdgeStreamEvent
import com.agentswitch.kit.edge.EdgeStreamParser
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import java.net.InetAddress
import java.nio.file.Files
import javax.net.SocketFactory
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

@OptIn(ExperimentalCoroutinesApi::class)
class EdgeCoordinatorAndPartitionTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun fakeBinding(epoch: String = "net:wifi:abc123"): EdgeNetworkBinding = object : EdgeNetworkBinding {
        override val networkEpoch: String = epoch
        override val socketFactory: SocketFactory = SocketFactory.getDefault()
        override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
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
    fun partitionStoreStrictlyIsolatesByNodeFingerprintDeviceIdAndPairingEpoch() {
        val dir = Files.createTempDirectory("edge-part-test").toFile()
        try {
            val store = FileEdgePartitionStore(dir)
            val keyA1 = EdgePartitionKey("fp-mac-a", "dev-1", "pe-1")
            val keyB1 = EdgePartitionKey("fp-mac-b", "dev-2", "pe-1")
            val keyA2 = EdgePartitionKey("fp-mac-a", "dev-1", "pe-2") // Re-paired same Mac!

            store.update(keyA1) { it.copy(cursor = 42L, completedJobIds = setOf("job-old")) }
            assertEquals(42L, store.load(keyA1).cursor)
            assertEquals(setOf("job-old"), store.load(keyA1).completedJobIds)

            // Switching Mac or re-pairing yields a completely clean isolated partition.
            assertEquals(0L, store.load(keyB1).cursor)
            assertTrue(store.load(keyB1).completedJobIds.isEmpty())
            assertEquals(0L, store.load(keyA2).cursor)
            assertTrue(store.load(keyA2).completedJobIds.isEmpty())

            // Switching back to original pairing preserves A1 state.
            assertEquals(42L, store.load(keyA1).cursor)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun lockGateBlocksApprovalAndUnlockedApproveExecutesPathAndClearsOutboxOnDeliveryAck() = runTest {
        val canonicalParams = "{}"
        val paramsDigest = EdgeCanonicalJson.sha256Hex(canonicalParams)
        val caps = EdgeCapabilities.phase1Manifests()
        val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
        val now = 100_000L

        var ackResults = false
        val seenPaths = ArrayList<String>()
        val transport = FakeTransport({ req, _ ->
            seenPaths.add("${req.method} ${req.path}")
            val body = when {
                req.path == "/edge/providers/register" -> """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}"""
                req.path == "/edge/jobs/pending" -> """
                    {
                      "snapshot": true,
                      "cursor": 7,
                      "pairingEpoch": "pe-1",
                      "jobs": [
                        {
                          "jobId": "job-path-1",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "execLeaseIssued": false,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:se1",
                          "requesterHandle": "codex",
                          "targetOrigin": null,
                          "executionState": "pending_approval",
                          "deliveryState": "pending",
                          "createdAt": 99000,
                          "deadlineAt": 200000,
                          "effectiveRisk": "observe",
                          "canonicalActionPath": "/",
                          "impactSummary": "Inspect network path",
                          "credentialRef": "none",
                          "credentialVersion": "none",
                          "paramsDigest": "$paramsDigest"
                        }
                      ]
                    }
                """.trimIndent()
                req.path == "/edge/jobs/job-path-1/notice-ack" -> """{"ok":true,"jobId":"job-path-1","deliveryState":"delivered"}"""
                req.path == "/edge/heartbeat" -> """{"ok":true}"""
                req.path == "/edge/jobs/job-path-1/approval" -> {
                    // Verify mandatory complete frozen snapshot was submitted!
                    val snap = req.jsonBody!!["snapshot"]!!.let { it as JsonObject }
                    assertEquals("local:terminal:t1:se1", snap["requesterScope"]?.jsonPrimitive?.content)
                    assertEquals("device:dev-1", snap["providerId"]?.jsonPrimitive?.content)
                    assertEquals("pe-1", snap["pairingEpoch"]?.jsonPrimitive?.content)
                    assertEquals("mobile.net.path", snap["capabilityId"]?.jsonPrimitive?.content)
                    assertEquals(manifestHash, snap["manifestHash"]?.jsonPrimitive?.content)
                    assertEquals(paramsDigest, snap["paramsDigest"]?.jsonPrimitive?.content)
                    assertEquals("none", snap["credentialRef"]?.jsonPrimitive?.content)
                    assertEquals("none", snap["credentialVersion"]?.jsonPrimitive?.content)
                    """
                        {
                          "ok": true,
                          "jobId": "job-path-1",
                          "executionState": "accepted",
                          "dispatchEpoch": 1,
                          "lease": {
                            "jobId": "job-path-1",
                            "approvalDigest": "ad-1",
                            "pairingEpoch": "pe-1",
                            "dispatchEpoch": 1,
                            "leaseExpiresAt": 190000,
                            "params": {"forged": true},
                            "canonicalParamsJson": "{}"
                          }
                        }
                    """.trimIndent()
                }
                req.path == "/edge/jobs/job-path-1/progress" -> """{"ok":true,"jobId":"job-path-1","executionState":"running"}"""
                req.path == "/edge/jobs/job-path-1/result" -> {
                    if (!ackResults) {
                        return@FakeTransport """{"error":"edge_internal_error"}""".toByteArray() to httpResponse(req.url, status = 503)
                    }
                    """{"ok":true,"deliveryAcked":true,"alreadyTerminal":false,"jobId":"job-path-1","executionState":"succeeded"}"""
                }
                else -> "{}"
            }
            body.toByteArray() to httpResponse(req.url)
        })

        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")
        val store = MemoryEdgePartitionStore()
        val coordinator = EdgeCoordinator(
            store = store,
            networkProvider = { fakeBinding() },
            availabilityProvider = {
                EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            },
            nowMs = { now },
            ioDispatcher = kotlinx.coroutines.Dispatchers.Unconfined,
        )

        // Start locked -> canAcceptNewJob is false; notice-ack delivers without executing.
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = false))
        val (key, cursor) = coordinator.syncAndReconcile(api, "fp-mac-1", "dev-1", this)
        assertEquals(7L, cursor)
        assertTrue("POST /edge/jobs/job-path-1/notice-ack" in seenPaths)
        assertFalse(seenPaths.any { it.contains("/approval") || it.contains("/result") })

        // Approval while app is locked MUST fail closed.
        val lockErr = assertFailsWith<EdgeException> {
            coordinator.approveJob("job-path-1", this)
        }
        assertEquals(EdgeErrorCode.EDGE_DENIED, lockErr.code)

        // Authenticated heartbeat challenge updates backhaulReady & posts POST /edge/heartbeat.
        coordinator.handleStreamEvent(
            api,
            key,
            EdgeStreamEvent.Heartbeat(EdgeHeartbeatChallenge(deviceId = "dev-1", pairingEpoch = "pe-1", connectionEpoch = "conn-9", ts = now)),
            this,
        )
        assertEquals("ready", coordinator.currentSnapshot().backhaulReady)
        assertTrue("POST /edge/heartbeat" in seenPaths)

        // Unlock app -> approve executes mobile.net.path; initial 503 keeps result in outbox!
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
        coordinator.approveJob("job-path-1", this)
        advanceUntilIdle()
        assertEquals(1, store.load(key).pendingResults.size, "Unacked result MUST remain in partition outbox")

        // Server recovers -> flushPendingResults delivers idempotently and clears outbox once deliveryAcked == true!
        ackResults = true
        coordinator.flushPendingResults(api, key)
        assertTrue(store.load(key).pendingResults.isEmpty(), "Outbox MUST clear after deliveryAcked == true")
        assertTrue("job-path-1" in store.load(key).completedJobIds)
    }

    @Test
    fun gapEventTriggersFullReconcileAndAdvancesCursorOnlyAfterPersistence() = runTest {
        val store = MemoryEdgePartitionStore()
        var pendingCalls = 0
        val transport = FakeTransport({ req, _ ->
            val body = when (req.path) {
                "/edge/providers/register" -> """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"mh"}}"""
                "/edge/jobs/pending" -> {
                    pendingCalls++
                    if (pendingCalls == 1) {
                        """{"snapshot":true,"cursor":10,"pairingEpoch":"pe-1","jobs":[]}"""
                    } else {
                        """
                            {
                              "snapshot": true,
                              "cursor": 25,
                              "pairingEpoch": "pe-1",
                              "jobs": [
                                {
                                  "jobId": "job-gap-1",
                                  "providerId": "device:dev-1",
                                  "pairingEpoch": "pe-1",
                                  "capabilityId": "mobile.net.path",
                                  "manifestHash": "mh",
                                  "requesterScope": "local:terminal:t1:se1",
                                  "executionState": "pending_approval",
                                  "paramsDigest": "d1",
                                  "deadlineAt": 999999
                                }
                              ]
                            }
                        """.trimIndent()
                    }
                }
                "/edge/jobs/job-gap-1/notice-ack" -> """{"ok":true,"jobId":"job-gap-1","deliveryState":"delivered"}"""
                else -> "{}"
            }
            body.toByteArray() to httpResponse(req.url)
        })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")
        val coordinator = EdgeCoordinator(
            store = store,
            networkProvider = { fakeBinding() },
            availabilityProvider = {
                EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            },
        )
        val (key, _) = coordinator.syncAndReconcile(api, "fp-mac-1", "dev-1", this)
        assertEquals(10L, store.load(key).cursor)
        coordinator.handleStreamEvent(api, key, EdgeStreamEvent.Gap(EdgeGapNotice(cursor = 25L, pairingEpoch = "pe-1")), this)
        assertEquals(2, pendingCalls)
        assertEquals(25L, store.load(key).cursor)
        assertTrue("job-gap-1" in store.load(key).pendingJobs)

        // Incoming job_pending_approval persists job AND advances cursor to 26.
        val job26 = EdgePendingJob(
            jobId = "job-26",
            providerId = "device:dev-1",
            pairingEpoch = "pe-1",
            capabilityId = "mobile.net.path",
            manifestHash = "mh",
            requesterScope = "local:terminal:t1:se1",
            paramsDigest = "d2",
            deadlineAt = 999999L,
        )
        coordinator.handleStreamEvent(api, key, EdgeStreamEvent.JobPendingApproval(seq = 26L, job = job26), this)
        assertEquals(26L, store.load(key).cursor)
        assertTrue("job-26" in store.load(key).pendingJobs)
    }

    @Test
    fun mixedAfterRestartCancelAfterLeaseDispatchEpochRulesAndSseHeartbeatIdInheritance() = runTest {
        val canonicalParams = "{}"
        val paramsDigest = EdgeCanonicalJson.sha256Hex(canonicalParams)
        val caps = EdgeCapabilities.phase1Manifests()
        val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
        val now = 1_800_000_000_500L

        // 1. Mixed-after-restart pending page: reconciling item omits paramsDigest/method; cancel-after-lease has
        //    executionState="accepted" + cancelRequestedAt != null; queued item has dispatchEpoch=1; new pending has dispatchEpoch=0.
        val seenPaths = ArrayList<String>()
        val transport = FakeTransport({ req, _ ->
            seenPaths.add("${req.method} ${req.path}")
            val body = when (req.path) {
                "/edge/providers/register" -> """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}"""
                "/edge/jobs/pending" -> """
                    {
                      "snapshot": true,
                      "cursor": 10,
                      "pairingEpoch": "pe-1",
                      "jobs": [
                        {
                          "jobId": "job-reconcile-old",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 1,
                          "execLeaseIssued": true,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:se1",
                          "executionState": "reconciling",
                          "deliveryState": "delivered",
                          "createdAt": 1799999990000,
                          "deadlineAt": 1800000100000
                        },
                        {
                          "jobId": "job-cancel-after-lease",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 1,
                          "execLeaseIssued": true,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:se1",
                          "executionState": "accepted",
                          "deliveryState": "delivered",
                          "cancelRequestedAt": 1800000000100,
                          "paramsDigest": "$paramsDigest",
                          "createdAt": 1799999995000,
                          "deadlineAt": 1800000100000
                        },
                        {
                          "jobId": "job-queued-1",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 1,
                          "execLeaseIssued": false,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:se1",
                          "effectiveRisk": "observe",
                          "canonicalActionPath": "mobile.net.path",
                          "executionState": "queued",
                          "deliveryState": "pending",
                          "paramsDigest": "$paramsDigest",
                          "createdAt": 1800000000000,
                          "deadlineAt": 1800000100000
                        },
                        {
                          "jobId": "job-fresh-pending",
                          "providerId": "device:dev-1",
                          "pairingEpoch": "pe-1",
                          "dispatchEpoch": 0,
                          "execLeaseIssued": false,
                          "capabilityId": "mobile.net.path",
                          "manifestHash": "$manifestHash",
                          "requesterScope": "local:terminal:t1:se1",
                          "executionState": "pending_approval",
                          "deliveryState": "pending",
                          "paramsDigest": "$paramsDigest",
                          "createdAt": 1800000000200,
                          "deadlineAt": 1800000100000
                        }
                      ]
                    }
                """.trimIndent()
                "/edge/jobs/job-fresh-pending/notice-ack" -> """{"ok":true,"jobId":"job-fresh-pending","deliveryState":"delivered"}"""
                "/edge/jobs/job-queued-1/claim" -> {
                    assertEquals(1, req.jsonBody!!["dispatchEpoch"]?.jsonPrimitive?.content?.toInt())
                    """
                        {
                          "ok": true,
                          "jobId": "job-queued-1",
                          "executionState": "accepted",
                          "lease": {
                            "jobId": "job-queued-1",
                            "approvalDigest": "ad-q1",
                            "pairingEpoch": "pe-1",
                            "dispatchEpoch": 1,
                            "leaseExpiresAt": 1800000090000,
                            "canonicalParamsJson": "{}"
                          }
                        }
                    """.trimIndent()
                }
                "/edge/jobs/job-queued-1/progress" -> """{"ok":true}"""
                // Daemon secondary redaction withholds result and returns executionState="unknown" + deliveryAcked=true (#6676).
                "/edge/jobs/job-queued-1/result" -> """{"ok":true,"deliveryAcked":true,"alreadyTerminal":false,"jobId":"job-queued-1","executionState":"unknown"}"""
                // Approval returning wrong dispatchEpoch (0 instead of +1) MUST be rejected (#6673)!
                "/edge/jobs/job-fresh-pending/approval" -> """
                    {
                      "ok": true,
                      "jobId": "job-fresh-pending",
                      "executionState": "accepted",
                      "dispatchEpoch": 0,
                      "lease": {
                        "jobId": "job-fresh-pending",
                        "approvalDigest": "ad-bad",
                        "pairingEpoch": "pe-1",
                        "dispatchEpoch": 0,
                        "leaseExpiresAt": 1800000090000,
                        "canonicalParamsJson": "{}"
                      }
                    }
                """.trimIndent()
                else -> "{}"
            }
            body.toByteArray() to httpResponse(req.url)
        })

        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")
        val store = MemoryEdgePartitionStore()
        val expectedKey = EdgePartitionKey("fp-1", "dev-1", "pe-1")
        // Seed a locally persisted scoped grant so `job-queued-1` passes local grant verification (#6742/#6771).
        store.update(expectedKey) { prev ->
            prev.copy(
                localGrants = mapOf(
                    "grant-path-1" to EdgeLocalGrant(
                        grantId = "grant-path-1",
                        requesterScope = "local:terminal:t1:se1",
                        providerId = "device:dev-1",
                        pairingEpoch = "pe-1",
                        capabilityId = "mobile.net.path",
                        manifestHash = manifestHash,
                        effectiveRisk = "observe",
                        canonicalActionPath = "mobile.net.path",
                        paramsDigest = paramsDigest,
                        expiresAt = now + 600_000L,
                    ),
                ),
            )
        }
        val coordinator = EdgeCoordinator(
            store = store,
            networkProvider = { fakeBinding() },
            availabilityProvider = {
                EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire) to EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            },
            nowMs = { now },
            ioDispatcher = kotlinx.coroutines.Dispatchers.Unconfined,
        )
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
        val (key, _) = coordinator.syncAndReconcile(api, "fp-1", "dev-1", this)
        advanceUntilIdle()

        // Reconciling item was NOT placed in approval queue and NOT claimed; cancel-after-lease was recorded canceled.
        val st = store.load(key)
        assertFalse("job-reconcile-old" in st.pendingJobs)
        assertTrue("job-cancel-after-lease" in st.canceledJobIds)
        assertTrue("job-fresh-pending" in st.pendingJobs)
        // Queued job claimed with dispatchEpoch=1, executed, and cleared outbox upon deliveryAcked=true even with executionState="unknown"!
        assertTrue("POST /edge/jobs/job-queued-1/claim" in seenPaths)
        assertTrue("POST /edge/jobs/job-queued-1/result" in seenPaths)
        assertTrue("job-queued-1" in st.completedJobIds)
        assertTrue(st.pendingResults.isEmpty())

        // Approval returning stale dispatchEpoch (0 instead of 0+1) MUST fail closed.
        val epochErr = assertFailsWith<EdgeException> {
            coordinator.approveJob("job-fresh-pending", this)
        }
        assertEquals(EdgeErrorCode.EDGE_STALE_EPOCH, epochErr.code)

        // 2. SSEParser heartbeat without `id` inherits previous `lastEventId`, MUST NOT advance persisted cursor (#6677)!
        val sseBytes = (
            "id: 11\nevent: job_pending_approval\ndata: {\"seq\":11,\"pairingEpoch\":\"pe-1\",\"payload\":{\"jobId\":\"j11\",\"capabilityId\":\"mobile.net.path\",\"manifestHash\":\"m\",\"requesterScope\":\"s\",\"paramsDigest\":\"d\"}}\n\n" +
                "event: heartbeat\ndata: {\"deviceId\":\"dev-1\",\"pairingEpoch\":\"pe-1\",\"connectionEpoch\":\"c2\",\"ts\":1800000001000}\n\n"
            ).toByteArray(Charsets.UTF_8)
        // Feed 1 byte at a time to stress chunk boundaries.
        val parser = SSEParser()
        val parsedEvents = ArrayList<EdgeStreamEvent>()
        for (i in sseBytes.indices) {
            for (m in parser.feed(sseBytes, i, i + 1)) {
                parsedEvents.add(EdgeStreamParser.parse(m.event, m.data, m.id))
            }
        }
        assertEquals(2, parsedEvents.size)
        assertTrue(parsedEvents[0] is EdgeStreamEvent.JobPendingApproval)
        assertTrue(parsedEvents[1] is EdgeStreamEvent.Heartbeat)
        // Heartbeat carried inherited `id = "11"`, yet only persisting JobPendingApproval advances cursor.
        assertEquals("11", parser.lastId)
        store.update(key) { it.copy(cursor = 5L) }
        coordinator.handleStreamEvent(api, key, parsedEvents[1], this)
        assertEquals(5L, store.load(key).cursor, "Heartbeat inheriting lastEventId MUST NOT advance persisted cursor")
    }
}
