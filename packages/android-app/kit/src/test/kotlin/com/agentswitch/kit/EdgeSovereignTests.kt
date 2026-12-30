package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCoordinator
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeGateState
import com.agentswitch.kit.edge.EdgeLocalApprovalDecisionRequest
import com.agentswitch.kit.edge.EdgeLocalPendingApproval
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeNodeAllowList
import com.agentswitch.kit.edge.EdgePartitionKey
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.edge.FileEdgePartitionStore
import com.agentswitch.kit.edge.MemoryEdgePartitionStore
import com.agentswitch.kit.edge.edgeLocalApprovalDecide
import com.agentswitch.kit.edge.edgeLocalApprovalsPending
import com.agentswitch.kit.edge.encodeEdgeLocalApprovalDecisionBody
import com.agentswitch.kit.support.KitJson
import java.io.File
import java.net.InetAddress
import java.nio.file.Files
import javax.net.SocketFactory
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

@OptIn(ExperimentalCoroutinesApi::class)
class EdgeSovereignTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun fakeBinding(epoch: String = "net:wifi:7191"): EdgeNetworkBinding = object : EdgeNetworkBinding {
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
    fun perNodeAllowListIsolatesNodesNormalizesFingerprintAndFailsClosedOnCorruptOrMissingJson() {
        assertTrue(EdgeNodeAllowList.decode(null).isEmpty())
        assertTrue(EdgeNodeAllowList.decode("").isEmpty())
        assertTrue(EdgeNodeAllowList.decode("{not-json").isEmpty())
        assertTrue(EdgeNodeAllowList.decode("true").isEmpty())

        var map = EdgeNodeAllowList.setNodeEnabled(emptyMap(), "AA:BB:CC", "dev-1", enabled = true, nowMs = 1000L)
        assertTrue(EdgeNodeAllowList.isNodeEnabled(map, "aa:bb:cc", "dev-1"))
        assertTrue(EdgeNodeAllowList.isNodeEnabled(map, " AA:BB:CC ", "dev-1"))
        // Enabling Node A NEVER enables Node B or mismatched deviceId (re-paired).
        assertFalse(EdgeNodeAllowList.isNodeEnabled(map, "dd:ee:ff", "dev-2"))
        assertFalse(EdgeNodeAllowList.isNodeEnabled(map, "aa:bb:cc", "dev-repaired"))

        // Round-trip encode/decode preserves lowercase normalized key & fields.
        val encoded = EdgeNodeAllowList.encode(map)
        val decoded = EdgeNodeAllowList.decode(encoded)
        assertEquals(map, decoded)
        assertTrue(decoded.containsKey("aa:bb:cc"))

        // Removing node removes only that node.
        map = EdgeNodeAllowList.setNodeEnabled(map, "dd:ee:ff", "dev-2", enabled = true, nowMs = 2000L)
        val afterRemove = EdgeNodeAllowList.removeNode(map, "AA:BB:CC")
        assertFalse(EdgeNodeAllowList.isNodeEnabled(afterRemove, "aa:bb:cc", "dev-1"))
        assertTrue(EdgeNodeAllowList.isNodeEnabled(afterRemove, "dd:ee:ff", "dev-2"))
    }

    @Test
    fun pairingEpochFirstBindPersistsAndRotationResetsEnabledToFalse() {
        val initial = EdgeNodeAllowList.setNodeEnabled(emptyMap(), "FP-MAC-A", "dev-1", enabled = true, nowMs = 1000L)
        assertNull(EdgeNodeAllowList.entryFor(initial, "fp-mac-a")?.pairingEpoch)

        // First server epoch binds pairingEpoch and reports persistedChange = true.
        val first = EdgeNodeAllowList.verifyOrBindPairingEpoch(initial, "fp-mac-a", "dev-1", "pe-1", nowMs = 2000L)
        val allowed1 = assertIs<EdgeNodeAllowList.PairingEpochOutcome.Allowed>(first)
        assertTrue(allowed1.persistedChange)
        assertEquals("pe-1", EdgeNodeAllowList.entryFor(allowed1.entries, "fp-mac-a")?.pairingEpoch)
        assertTrue(EdgeNodeAllowList.isNodeEnabled(allowed1.entries, "fp-mac-a", "dev-1"))

        // Observing the same pairingEpoch again stays allowed with persistedChange = false.
        val same = EdgeNodeAllowList.verifyOrBindPairingEpoch(allowed1.entries, "fp-mac-a", "dev-1", "pe-1", nowMs = 3000L)
        val allowed2 = assertIs<EdgeNodeAllowList.PairingEpochOutcome.Allowed>(same)
        assertFalse(allowed2.persistedChange)

        // Observing a rotated pairingEpoch resets enabled = false and clears pairingEpoch!
        val rotated = EdgeNodeAllowList.verifyOrBindPairingEpoch(allowed2.entries, "fp-mac-a", "dev-1", "pe-2", nowMs = 4000L)
        val reset = assertIs<EdgeNodeAllowList.PairingEpochOutcome.RotatedReset>(rotated)
        assertFalse(EdgeNodeAllowList.isNodeEnabled(reset.entries, "fp-mac-a", "dev-1"))
        assertNull(EdgeNodeAllowList.entryFor(reset.entries, "fp-mac-a")?.pairingEpoch)

        // Subsequent observation while disabled returns NotEnabled.
        val after = EdgeNodeAllowList.verifyOrBindPairingEpoch(reset.entries, "fp-mac-a", "dev-1", "pe-2", nowMs = 5000L)
        assertIs<EdgeNodeAllowList.PairingEpochOutcome.NotEnabled>(after)
    }

    @Test
    fun coordinatorAbortsBeforePendingWhenPairingEpochRotationResetsAllowList() = runTest {
        val caps = EdgeCapabilities.phase1Manifests()
        val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
        val seenPaths = ArrayList<String>()
        var allowList = EdgeNodeAllowList.setNodeEnabled(emptyMap(), "fp-mac-a", "dev-1", enabled = true)
        allowList = (EdgeNodeAllowList.verifyOrBindPairingEpoch(allowList, "fp-mac-a", "dev-1", "pe-1") as EdgeNodeAllowList.PairingEpochOutcome.Allowed).entries

        val transport = FakeTransport({ req, _ ->
            seenPaths.add("${req.method} ${req.path}")
            when (req.path) {
                "/edge/providers/register" ->
                    """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-2","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                "/edge/jobs/pending" ->
                    """{"providerId":"device:dev-1","pairingEpoch":"pe-2","cursor":1,"pending":[]}""".toByteArray() to httpResponse(req.url, 200)
                else -> """{"error":"not_found"}""".toByteArray() to httpResponse(req.url, 404)
            }
        })
        val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
        val avail = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
        val coordinator = EdgeCoordinator(
            store = MemoryEdgePartitionStore(),
            networkProvider = { fakeBinding() },
            availabilityProvider = { avail to avail },
            onPairingEpochObserved = { fp, did, epoch ->
                when (val outcome = EdgeNodeAllowList.verifyOrBindPairingEpoch(allowList, fp, did, epoch)) {
                    is EdgeNodeAllowList.PairingEpochOutcome.Allowed -> {
                        allowList = outcome.entries
                        true
                    }
                    is EdgeNodeAllowList.PairingEpochOutcome.RotatedReset -> {
                        allowList = outcome.entries
                        false
                    }
                    EdgeNodeAllowList.PairingEpochOutcome.NotEnabled -> false
                }
            },
        )
        coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

        val err = assertFailsWith<EdgeException> {
            coordinator.syncAndReconcile(api, "fp-mac-a", "dev-1", this)
        }
        assertEquals(EdgeErrorCode.EDGE_STALE_EPOCH, err.code)
        assertFalse(EdgeNodeAllowList.isNodeEnabled(allowList, "fp-mac-a", "dev-1"))
        assertNull(EdgeNodeAllowList.entryFor(allowList, "fp-mac-a")?.pairingEpoch)
        // Must abort BEFORE calling /edge/jobs/pending!
        assertEquals(listOf("POST /edge/providers/register"), seenPaths)
        assertNull(coordinator.currentSnapshot().pairingEpoch)
    }

    @Test
    fun fileAndMemoryPartitionStoreClearNodeRemovesAllPartitionsForNodeIncludingCorruptFiles() {
        val dir = Files.createTempDirectory("edge-clear-node-test").toFile()
        try {
            val fileStore = FileEdgePartitionStore(dir)
            val memStore = MemoryEdgePartitionStore()

            val a1 = EdgePartitionKey("0123456789abcdef" + "aaaa".repeat(12), "dev-1", "pe-1")
            val a2 = EdgePartitionKey("0123456789ABCDEF" + "aaaa".repeat(12), "dev-2", "pe-2")
            // Same 16-char prefix, different full fingerprint (#7239): MUST NOT collide on clearNode!
            val b1 = EdgePartitionKey("0123456789abcdef" + "bbbb".repeat(12), "dev-9", "pe-1")

            for (store in listOf(fileStore, memStore)) {
                store.update(a1) { it.copy(cursor = 11L, completedJobIds = setOf("j1")) }
                store.update(a2) { it.copy(cursor = 22L, completedJobIds = setOf("j2")) }
                store.update(b1) { it.copy(cursor = 33L, completedJobIds = setOf("j3")) }
            }

            // Corrupt one of Mac A's files on disk; clearNode must still remove it via _index.json!
            val partDir = File(dir, "edge/partitions")
            File(partDir, "${a2.storageId}.json").writeText("{corrupted!!!")

            fileStore.clearNode(a1.nodeFingerprint)
            memStore.clearNode(a2.nodeFingerprint)

            for (store in listOf(fileStore, memStore)) {
                assertEquals(0L, store.load(a1).cursor)
                assertTrue(store.load(a1).completedJobIds.isEmpty())
                assertEquals(0L, store.load(a2).cursor)
                assertFalse(store.load(a2).corrupted)
                // Node B (sharing 16-char prefix!) must remain completely untouched.
                assertEquals(33L, store.load(b1).cursor)
                assertEquals(setOf("j3"), store.load(b1).completedJobIds)
            }
            assertFalse(File(partDir, "${a1.storageId}.json").exists())
            assertFalse(File(partDir, "${a2.storageId}.json").exists())
            assertTrue(File(partDir, "${b1.storageId}.json").exists())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun purgeNodePreventsLateInFlightSyncOrOutboxReplyFromResurrectingDeletedFiles() = runTest {
        val dir = Files.createTempDirectory("edge-purge-race-test").toFile()
        try {
            val fileStore = FileEdgePartitionStore(dir)
            val fpA = "aa".repeat(32)
            val keyA = EdgePartitionKey(fpA, "dev-1", "pe-1")
            val caps = EdgeCapabilities.phase1Manifests()
            val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)

            lateinit var coordinator: EdgeCoordinator
            val transport = FakeTransport({ req, _ ->
                when (req.path) {
                    "/edge/providers/register" ->
                        """{"provider":{"providerId":"device:dev-1","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""".toByteArray() to httpResponse(req.url, 200)
                    "/edge/jobs/pending" -> {
                        // Simulate user calling forgetNode() WHILE /pending is in flight (#7239)!
                        val gen = coordinator.purgeNodeNow(fpA)
                        coordinator.purgeNode(fpA, expectedPurgeGen = gen)
                        """{"providerId":"device:dev-1","pairingEpoch":"pe-1","cursor":5,"pending":[]}""".toByteArray() to httpResponse(req.url, 200)
                    }
                    else -> """{"error":"not_found"}""".toByteArray() to httpResponse(req.url, 404)
                }
            })
            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val avail = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
            coordinator = EdgeCoordinator(
                store = fileStore,
                networkProvider = { fakeBinding() },
                availabilityProvider = { avail to avail },
            )
            coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))

            // Even though /pending returned 200 cursor=5 after forgetNode, it MUST NOT write the deleted file back!
            coordinator.syncAndReconcile(api, fpA, "dev-1", this)
            assertFalse(File(dir, "edge/partitions/${keyA.storageId}.json").exists())
            assertEquals(0L, fileStore.load(keyA).cursor)
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun forgetNodeDuringInFlightApproveOrDenyNeverRecreatesPartitionOrPostsResult() = runTest {
        for (approve in listOf(true, false)) {
            val dir = Files.createTempDirectory("edge-forget-decision-$approve-").toFile()
            try {
                val store = FileEdgePartitionStore(dir)
                val entered = kotlinx.coroutines.CompletableDeferred<Unit>()
                val release = kotlinx.coroutines.CompletableDeferred<Unit>()
                val afterForgetPaths = ArrayList<String>()
                val digest = EdgeCanonicalJson.sha256Hex("{}")
                val manifest = EdgeCanonicalJson.computeManifestHash(EdgeCapabilities.phase1Manifests())

                val transport = FakeTransport({ req, _ ->
                    if (release.isCompleted) afterForgetPaths.add(req.path)
                    when (req.path) {
                        "/edge/providers/register" ->
                            """{"provider":{"providerId":"device:dev-a","pairingEpoch":"pe-a","manifestHash":"$manifest"}}""".toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/pending" -> """
                            {"snapshot":true,"cursor":7,"pairingEpoch":"pe-a","jobs":[{
                              "jobId":"test-job","providerId":"device:dev-a","pairingEpoch":"pe-a",
                              "capabilityId":"mobile.net.path","manifestHash":"$manifest",
                              "paramsDigest":"$digest","requesterScope":"local:terminal:test:1",
                              "executionState":"pending_approval","dispatchEpoch":0,
                              "effectiveRisk":"observe","deliveryState":"delivered",
                              "createdAt":99000,"deadlineAt":200000
                            }]}
                        """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/test-job/notice-ack" ->
                            """{"jobId":"test-job","ok":true,"deliveryState":"delivered"}""".toByteArray() to httpResponse(req.url, 200)
                        "/edge/jobs/test-job/approval" -> {
                            entered.complete(Unit)
                            release.await()
                            if (approve) {
                                """
                                {"ok":true,"jobId":"test-job","executionState":"accepted","dispatchEpoch":1,
                                 "lease":{"jobId":"test-job","approvalDigest":"ad-a","pairingEpoch":"pe-a",
                                          "dispatchEpoch":1,"leaseExpiresAt":190000,"canonicalParamsJson":"{}"}}
                                """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                            } else {
                                """{"ok":true,"jobId":"test-job","executionState":"denied"}""".toByteArray() to httpResponse(req.url, 200)
                            }
                        }
                        else -> """{"ok":true,"jobId":"test-job","executionState":"failed","deliveryAcked":false}""".toByteArray() to httpResponse(req.url, 200)
                    }
                })
                val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
                val avail = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire)
                val coordinator = EdgeCoordinator(
                    store = store,
                    networkProvider = { null },
                    availabilityProvider = { avail to avail },
                    nowMs = { 100_000L },
                )
                coordinator.updateGate(EdgeGateState(enabled = true, isForeground = true, isDeviceUnlocked = true, isAppUnlocked = true))
                val (key, _) = coordinator.syncAndReconcile(api, "fp-a", "dev-a", this)
                val file = File(dir, "edge/partitions/${key.storageId}.json")
                val sibling = EdgePartitionKey("fp-b", "dev-b", "pe-b")
                store.update(sibling) { it.copy(cursor = 99L) }
                assertTrue(file.isFile)

                val job = launch {
                    try {
                        if (approve) coordinator.approveJob("test-job", this) else coordinator.denyJob("test-job")
                    } catch (e: EdgeException) {
                        assertTrue(e.code == EdgeErrorCode.EDGE_STALE_EPOCH || e.code == EdgeErrorCode.EDGE_DISABLED)
                    }
                }
                entered.await()
                val gen = coordinator.purgeNodeNow("fp-a")
                coordinator.invalidateSessionNow()
                store.clearNode("fp-a")
                coordinator.invalidateSession()
                coordinator.purgeNode("fp-a", expectedPurgeGen = gen)
                assertFalse(file.exists())

                release.complete(Unit)
                job.join()

                assertFalse(file.exists(), "approve=$approve must NOT recreate forgotten partition")
                assertTrue(afterForgetPaths.isEmpty(), "approve=$approve must NOT contact old API after forget: $afterForgetPaths")
                assertEquals(99L, store.load(sibling).cursor)
            } finally {
                dir.deleteRecursively()
            }
        }
    }

    @Test
    fun remoteLocalApprovalRoutesMatchRealDaemonField7191ContractWithExplicitNullsAndOmittedGrantTtl() = runTest {
        val capturedBodies = ArrayList<String>()
        val transport = FakeTransport({ req, _ ->
            when {
                req.method == "GET" && req.path == "/edge/local-approvals/pending" ->
                    """
                    {
                      "enabled": true,
                      "pending": [
                        {
                          "jobId": "ejob_d9c650e3-5b2",
                          "providerId": "local",
                          "capabilityId": "pc.net.http",
                          "effectiveRisk": "mutating",
                          "targetOrigin": "https://device.example.test",
                          "targetIdentity": null,
                          "method": "GET",
                          "canonicalActionPath": "GET /status",
                          "impactSummary": "PC Scoped HTTP(S) Request (mutating)",
                          "credentialRef": "none",
                          "credentialVersion": "none",
                          "requesterScope": "local:terminal:sample:session",
                          "requesterHandle": null,
                          "pairingEpoch": "local-5124c239c8f8df49",
                          "manifestHash": "9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0",
                          "paramsDigest": "d533f995ae8690f94f971ba22e3f3ceeb16e4aa68919d08edfdcb2a9d1ed71f0",
                          "createdAt": 1798640891564,
                          "deadlineAt": 1798640951564,
                          "allowApprovedPrivate": false,
                          "readOnlyUnverified": true
                        },
                        {
                          "jobId": "ejob_4a53708d-6b1",
                          "providerId": "local",
                          "capabilityId": "pc.net.diag",
                          "effectiveRisk": "scoped_read",
                          "targetOrigin": null,
                          "targetIdentity": null,
                          "method": null,
                          "canonicalActionPath": "pc.net.diag",
                          "impactSummary": "PC Network Diagnostic (scoped_read)",
                          "credentialRef": "none",
                          "credentialVersion": "none",
                          "requesterScope": "local:terminal:sample:session",
                          "requesterHandle": null,
                          "pairingEpoch": "local-5124c239c8f8df49",
                          "manifestHash": "9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0",
                          "paramsDigest": "ecb592976fbd6f2b85159238d47ccdf6321a064d2ca9dd349fe4bc22462e3d0a",
                          "createdAt": 1798640891563,
                          "deadlineAt": 1798640951563,
                          "allowApprovedPrivate": false
                        }
                      ]
                    }
                    """.trimIndent().toByteArray() to httpResponse(req.url, 200)
                req.method == "POST" && req.path == "/edge/local-approvals/ejob_4a53708d-6b1/decision" -> {
                    capturedBodies.add(req.body?.decodeToString().orEmpty())
                    """{"ok":true,"jobId":"ejob_4a53708d-6b1","executionState":"failed"}""".toByteArray() to httpResponse(req.url, 200)
                }
                else -> """{"error":"edge_not_found"}""".toByteArray() to httpResponse(req.url, 404)
            }
        })
        val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")

        val pending = api.edgeLocalApprovalsPending()
        assertTrue(pending.enabled)
        assertEquals(2, pending.pending.size)

        // Card 1: GET with mutating + readOnlyUnverified=true (preserve untouched!).
        val getItem = pending.pending[0]
        assertEquals("mutating", getItem.effectiveRisk)
        assertTrue(getItem.readOnlyUnverified)
        assertEquals("GET /status", getItem.canonicalActionPath)

        // Card 2: pc.net.diag with omitted readOnlyUnverified, method=null, targetOrigin=null, local-<hex> pairingEpoch!
        val diagItem: EdgeLocalPendingApproval = pending.pending[1]
        assertEquals("ejob_4a53708d-6b1", diagItem.jobId)
        assertNull(diagItem.targetOrigin)
        assertNull(diagItem.method)
        assertFalse(diagItem.readOnlyUnverified)
        assertEquals("local-5124c239c8f8df49", diagItem.pairingEpoch)

        // One-time approve: MUST omit grantTtlSec and preserve explicit JSON null for targetOrigin & method!
        val reply = api.edgeLocalApprovalDecide(
            jobId = diagItem.jobId,
            request = EdgeLocalApprovalDecisionRequest(
                decision = "approve",
                grantTtlSec = null,
                targetIdentity = diagItem.targetIdentity,
                allowApprovedPrivate = false,
                snapshot = diagItem.toFrozenSnapshot(),
            ),
        )
        assertTrue(reply.ok)
        assertEquals("ejob_4a53708d-6b1", reply.jobId)
        assertEquals("failed", reply.executionState)

        val sent = KitJson.parseToJsonElement(capturedBodies.single()).jsonObject
        assertEquals("approve", sent["decision"]?.jsonPrimitive?.content)
        assertFalse(sent.containsKey("grantTtlSec"), "grantTtlSec MUST be omitted for one-time approval")
        assertEquals("false", sent["allowApprovedPrivate"]?.jsonPrimitive?.content)

        val snap = sent["snapshot"]!!.jsonObject
        assertEquals(
            setOf(
                "capabilityId", "manifestHash", "paramsDigest", "effectiveRisk",
                "requesterScope", "targetOrigin", "method", "canonicalActionPath",
                "credentialRef", "credentialVersion", "pairingEpoch",
            ),
            snap.keys,
        )
        assertEquals("pc.net.diag", snap["capabilityId"]?.jsonPrimitive?.content)
        assertEquals("9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0", snap["manifestHash"]?.jsonPrimitive?.content)
        assertEquals("ecb592976fbd6f2b85159238d47ccdf6321a064d2ca9dd349fe4bc22462e3d0a", snap["paramsDigest"]?.jsonPrimitive?.content)
        assertEquals("scoped_read", snap["effectiveRisk"]?.jsonPrimitive?.content)
        assertEquals("local:terminal:sample:session", snap["requesterScope"]?.jsonPrimitive?.content)
        assertEquals(JsonNull, snap["targetOrigin"])
        assertEquals(JsonNull, snap["method"])
        assertEquals("pc.net.diag", snap["canonicalActionPath"]?.jsonPrimitive?.content)
        assertEquals("none", snap["credentialRef"]?.jsonPrimitive?.content)
        assertEquals("none", snap["credentialVersion"]?.jsonPrimitive?.content)
        assertEquals("local-5124c239c8f8df49", snap["pairingEpoch"]?.jsonPrimitive?.content)

        // Zero or negative grantTtlSec MUST also be omitted; positive grantTtlSec MUST be sent.
        val zeroBody = encodeEdgeLocalApprovalDecisionBody(
            EdgeLocalApprovalDecisionRequest(decision = "approve", grantTtlSec = 0, snapshot = diagItem.toFrozenSnapshot()),
        )
        assertFalse(zeroBody.containsKey("grantTtlSec"))
        val positiveBody = encodeEdgeLocalApprovalDecisionBody(
            EdgeLocalApprovalDecisionRequest(decision = "approve", grantTtlSec = 3600, snapshot = diagItem.toFrozenSnapshot()),
        )
        assertEquals("3600", positiveBody["grantTtlSec"]?.jsonPrimitive?.content)
    }
}
