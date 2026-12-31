package com.agentswitch.android.edge

import com.agentswitch.kit.api.APIError
import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeDeviceInfo
import com.agentswitch.kit.edge.EdgeNetworkBinding
import com.agentswitch.kit.edge.EdgeNodeAllowList
import com.agentswitch.kit.edge.EdgePartitionKey
import com.agentswitch.kit.pairing.ServerProfile
import com.agentswitch.kit.support.KitJson
import java.net.InetAddress
import java.net.URI
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger
import javax.net.SocketFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class AndroidEdgeSovereignTest {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun jsonResp(status: Int, body: String): Pair<ByteArray, HTTPResponse> =
        body.toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json"))

    private class ScriptedTransport(
        private val handler: suspend (HTTPRequest, String) -> Pair<ByteArray, HTTPResponse>,
    ) : HTTPTransport {
        val requests = CopyOnWriteArrayList<Pair<HTTPRequest, String>>()
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            val path = URI(request.url).path ?: ""
            requests.add(request to path)
            return handler(request, path)
        }

        override suspend fun <T> stream(
            request: HTTPRequest,
            read: suspend (HTTPResponse, Flow<ByteArray>) -> T,
        ): T {
            throw APIError.Transport("no stream in unit test")
        }
    }

    private fun server(name: String, fp: String, deviceId: String): ServerProfile = ServerProfile(
        name = name,
        port = 4713,
        fingerprint = fp,
        lan = listOf("192.168.1.5"),
        tailnet = emptyList(),
        bonjour = "",
        deviceId = deviceId,
        pairedAt = 1000L,
    )

    private suspend fun awaitCondition(timeoutMs: Long = 2_000L, check: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (!check() && System.currentTimeMillis() < deadline) {
            delay(10L)
        }
        assertTrue(check(), "condition not satisfied within ${timeoutMs}ms")
    }

    @Test
    fun upgradeFromLegacyGlobalEnabledStaysFailClosedAndPerNodeSwitchIsolatesNodes() {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val prefs = linkedMapOf<String, String?>(
                // Legacy v1.8.0 global boolean key MUST NOT auto-enable any node (#7191).
                "edge.enabled" to "true",
            )
            val macA = server("Mac A", "AA".repeat(32), "dev-a")
            val macB = server("Mac B", "BB".repeat(32), "dev-b")
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { prefs[it] },
                writeSetting = { k, v -> prefs[k] = v },
            )

            assertFalse(controller.isNodeEnabled(macA.fingerprint, macA.deviceId))
            assertFalse(controller.isNodeEnabled(macB.fingerprint, macB.deviceId))
            assertEquals(0, controller.enabledNodeCount(listOf(macA, macB)))

            // Enable Mac A only; Mac B stays OFF and re-paired Mac A (different deviceId) stays OFF.
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, on = true)
            assertTrue(controller.isNodeEnabled(macA.fingerprint, macA.deviceId))
            assertFalse(controller.isNodeEnabled(macB.fingerprint, macB.deviceId))
            assertFalse(controller.isNodeEnabled(macA.fingerprint, "dev-a-repaired"))
            assertEquals(1, controller.enabledNodeCount(listOf(macA, macB)))

            // Persisted allow-list survives controller recreation.
            val restored = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { prefs[it] },
                writeSetting = { k, v -> prefs[k] = v },
            )
            assertTrue(restored.isNodeEnabled(macA.fingerprint, macA.deviceId))
            assertFalse(restored.isNodeEnabled(macB.fingerprint, macB.deviceId))
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun forgetNodePurgesAllowListAndPartitionStoreLeavingOtherNodesIntact() {
        val dir = Files.createTempDirectory("android-edge-forget-test").toFile()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        try {
            val prefs = linkedMapOf<String, String?>()
            val macA = server("Mac A", "AA".repeat(32), "dev-a")
            val macB = server("Mac B", "BB".repeat(32), "dev-b")
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                storageDir = dir,
                readSetting = { prefs[it] },
                writeSetting = { k, v -> prefs[k] = v },
            )
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, on = true)
            controller.updateNodeEnabled(macB.fingerprint, macB.deviceId, on = true)

            val keyA = EdgePartitionKey(EdgeNodeAllowList.normalizeFingerprint(macA.fingerprint), macA.deviceId, "pe-a")
            val keyB = EdgePartitionKey(EdgeNodeAllowList.normalizeFingerprint(macB.fingerprint), macB.deviceId, "pe-b")
            controller.store.update(keyA) { it.copy(cursor = 7L, completedJobIds = setOf("ja")) }
            controller.store.update(keyB) { it.copy(cursor = 9L, completedJobIds = setOf("jb")) }

            controller.forgetNode(macA.fingerprint)

            assertFalse(controller.isNodeEnabled(macA.fingerprint, macA.deviceId))
            assertTrue(controller.isNodeEnabled(macB.fingerprint, macB.deviceId))
            assertEquals(0L, controller.store.load(keyA).cursor)
            assertTrue(controller.store.load(keyA).completedJobIds.isEmpty())
            assertEquals(9L, controller.store.load(keyB).cursor)
            assertEquals(setOf("jb"), controller.store.load(keyB).completedJobIds)
        } finally {
            scope.cancel()
            dir.deleteRecursively()
        }
    }

    @Test
    fun remoteLocalApprovalsWorkWhenMobileToolsOffHandle403404QuietlyAndClearOnMacSwitch() = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val prefs = linkedMapOf<String, String?>()
            val macA = server("Mac Studio", "AA".repeat(32), "dev-a")
            val macB = server("MacBook Air", "BB".repeat(32), "dev-b")
            val localStatus = AtomicInteger(200)
            val decisionStatus = AtomicInteger(200)
            val decisionBodies = CopyOnWriteArrayList<String>()

            val transportA = ScriptedTransport { req, path ->
                when {
                    req.method == "GET" && path == "/edge/local-approvals/pending" -> {
                        val st = localStatus.get()
                        if (st != 200) {
                            jsonResp(st, """{"error":"edge_disabled"}""")
                        } else {
                            jsonResp(
                                200,
                                """
                                {
                                  "enabled": true,
                                  "pending": [
                                    {
                                      "jobId": "pc-99",
                                      "providerId": "local",
                                      "capabilityId": "pc.net.diag",
                                      "effectiveRisk": "scoped_read",
                                      "targetOrigin": null,
                                      "targetIdentity": null,
                                      "method": null,
                                      "canonicalActionPath": "pc.net.diag",
                                      "impactSummary": "Check reachability from Mac Studio",
                                      "credentialRef": "none",
                                      "credentialVersion": "none",
                                      "requesterScope": "local:terminal:t1:s1",
                                      "requesterHandle": "@dev",
                                      "pairingEpoch": "local-99abc",
                                      "manifestHash": "mh-99",
                                      "paramsDigest": "pd-99",
                                      "createdAt": 1000,
                                      "deadlineAt": 2100000000000,
                                      "allowApprovedPrivate": false
                                    }
                                  ]
                                }
                                """.trimIndent(),
                            )
                        }
                    }
                    req.method == "POST" && path == "/edge/local-approvals/pc-99/decision" -> {
                        decisionBodies.add(req.body?.decodeToString().orEmpty())
                        jsonResp(decisionStatus.get(), """{"ok":true,"jobId":"pc-99","executionState":"running"}""")
                    }
                    else -> jsonResp(404, """{"error":"unexpected"}""")
                }
            }
            val transportB = ScriptedTransport { _, _ -> jsonResp(404, """{"error":"not_found"}""") }

            val apiA = AgentSwitchAPI(FixedEndpoint(lan), transportA, token = "tok-a")
            val apiB = AgentSwitchAPI(FixedEndpoint(lan), transportB, token = "tok-b")

            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { prefs[it] },
                writeSetting = { k, v -> prefs[k] = v },
                remoteLocalPollMs = 25L,
                remoteLocalDisabledBackoffMs = 30L,
            )

            // Outgoing mobile.* tools for Mac A are OFF, yet remote Mac local approvals STILL poll cleanly!
            assertFalse(controller.isNodeEnabled(macA.fingerprint, macA.deviceId))
            controller.syncRuntime(api = apiA, profile = macA, connected = true, inFront = true, locked = false)
            awaitCondition { controller.activeRemoteLocalApproval?.jobId == "pc-99" }

            assertFalse(controller.enabled)
            assertTrue(transportA.requests.none { (_, path) -> path.startsWith("/edge/providers/") })
            assertEquals(1, controller.remoteLocalApprovals.size)
            assertEquals("Mac Studio", controller.remoteLocalServerName)
            assertFalse(controller.disabledByMac)
            assertNull(controller.remoteLocalError)

            // Approve once sends exact 11-field snapshot with explicit nulls, original local-* pairingEpoch & omits grantTtlSec.
            val pendingItem = assertNotNull(controller.activeRemoteLocalApproval)
            localStatus.set(403)
            controller.decideRemoteLocalApproval(pendingItem, approve = true, allowApprovedPrivate = false)
            awaitCondition { decisionBodies.size == 1 && controller.remoteLocalApprovals.isEmpty() }

            val bodyJson = KitJson.parseToJsonElement(decisionBodies.single()).jsonObject
            assertEquals("approve", bodyJson["decision"]?.jsonPrimitive?.content)
            assertFalse(bodyJson.containsKey("grantTtlSec"))
            val snap = bodyJson["snapshot"]!!.jsonObject
            assertEquals(JsonNull, snap["targetOrigin"])
            assertEquals(JsonNull, snap["method"])
            assertEquals("local-99abc", snap["pairingEpoch"]?.jsonPrimitive?.content)
            assertNull(controller.activeRemoteLocalApproval)
            // 403 on `/edge/local-approvals/pending` NEVER flips mobile `disabledByMac`.
            assertFalse(controller.disabledByMac)
            assertNull(controller.remoteLocalError)

            // Re-enable on Mac A -> repopulates, then switching to Mac B (404 old Daemon) immediately clears Mac A's cards quietly.
            localStatus.set(200)
            awaitCondition { controller.remoteLocalApprovals.size == 1 }

            controller.syncRuntime(api = apiB, profile = macB, connected = true, inFront = true, locked = false)
            awaitCondition { transportB.requests.any { (_, path) -> path == "/edge/local-approvals/pending" } }
            assertTrue(controller.remoteLocalApprovals.isEmpty())
            assertNull(controller.activeRemoteLocalApproval)
            assertNull(controller.remoteLocalError)
            assertFalse(controller.disabledByMac)
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun mobileProvider403SetsPausedByMacAndRecoversCleanlyWhenReEnabled() = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val prefs = linkedMapOf<String, String?>()
            val macA = server("Mac A", "AA".repeat(32), "dev-a")
            val caps = EdgeCapabilities.phase1Manifests()
            val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
            val registerStatus = AtomicInteger(403)
            val registerCalls = AtomicInteger(0)

            val transport = ScriptedTransport { _, path ->
                when (path) {
                    "/edge/local-approvals/pending" -> jsonResp(403, """{"error":"edge_disabled"}""")
                    "/edge/providers/register" -> {
                        registerCalls.incrementAndGet()
                        if (registerStatus.get() == 403) {
                            jsonResp(403, """{"error":"edge_disabled"}""")
                        } else {
                            jsonResp(
                                200,
                                """{"provider":{"providerId":"device:dev-a","pairingEpoch":"pe-1","manifestHash":"$manifestHash"}}""",
                            )
                        }
                    }
                    "/edge/jobs/pending" -> jsonResp(
                        200,
                        """{"providerId":"device:dev-a","pairingEpoch":"pe-1","cursor":0,"pending":[]}""",
                    )
                    else -> jsonResp(404, """{"error":"not_found"}""")
                }
            }
            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok")
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { prefs[it] },
                writeSetting = { k, v -> prefs[k] = v },
                mobileDisabledRetryMs = 30L,
                remoteLocalDisabledBackoffMs = 500L,
            )

            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, on = true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            awaitCondition { registerCalls.get() >= 1 && controller.disabledByMac }

            // Mac re-enables this phone -> next gentle probe recovers cleanly and binds pairingEpoch!
            registerStatus.set(200)
            awaitCondition {
                !controller.disabledByMac &&
                    EdgeNodeAllowList.entryFor(controller.nodePermissions, macA.fingerprint)?.pairingEpoch == "pe-1"
            }
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun remoteLocalApprovalGuardsStaleCardsLockRepairNonLocal404ExpiryAndPreDecisionPollRace() = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val macA = server("Mac A", "AA".repeat(32), "dev-a")
            val macARepaired = server("Mac A", "AA".repeat(32), "dev-a-new")
            val macB = server("Mac B", "BB".repeat(32), "dev-b")
            var fakeNow = 100_000L

            fun pendingJson(id: String, providerId: String = "local", capabilityId: String = "pc.net.diag", deadlineAt: Long = 200_000L) = """
                {
                  "enabled": true,
                  "pending": [{
                    "jobId": "$id",
                    "providerId": "$providerId",
                    "capabilityId": "$capabilityId",
                    "effectiveRisk": "scoped_read",
                    "targetOrigin": "https://$id.test",
                    "targetIdentity": null,
                    "method": null,
                    "canonicalActionPath": "$capabilityId",
                    "impactSummary": "Check",
                    "credentialRef": "none",
                    "credentialVersion": "none",
                    "requesterScope": "local:terminal:t1:s1",
                    "requesterHandle": null,
                    "pairingEpoch": "local-$id",
                    "manifestHash": "mh-$id",
                    "paramsDigest": "pd-$id",
                    "createdAt": 99000,
                    "deadlineAt": $deadlineAt,
                    "allowApprovedPrivate": false
                  }]
                }
            """.trimIndent()

            // 1) Non-local providerId / non-pc.* capability MUST be filtered out (#7260).
            val foreignApi = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { _, _ -> jsonResp(200, pendingJson("foreign", providerId = "device:other")) },
                token = "tok",
            )
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                remoteLocalPollMs = 25L,
                nowMs = { fakeNow },
            )
            controller.syncRuntime(foreignApi, macA, connected = true, inFront = true, locked = false)
            delay(60L)
            assertTrue(controller.remoteLocalApprovals.isEmpty())

            // 2) Stale Mac A card MUST NOT post to Mac B after switch, and re-pair (same fp, new deviceId) with 503 clears old card (#7260).
            val sentToB = CopyOnWriteArrayList<String>()
            val apiA = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { req, path ->
                    if (req.method == "POST") jsonResp(404, """{"error":"edge_not_found"}""")
                    else jsonResp(200, pendingJson("job-a"))
                },
                token = "tok-a",
            )
            val apiARepaired = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { _, _ -> jsonResp(503, "{}") },
                token = "tok-a2",
            )
            val apiB = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { req, path ->
                    if (req.method == "POST") {
                        sentToB.add(path)
                        jsonResp(200, """{"ok":true,"jobId":"job-b","executionState":"running"}""")
                    } else {
                        jsonResp(200, pendingJson("job-b"))
                    }
                },
                token = "tok-b",
            )
            controller.syncRuntime(apiA, macA, connected = true, inFront = true, locked = false)
            awaitCondition { controller.activeRemoteLocalApproval?.jobId == "job-a" }
            val staleCardA = assertNotNull(controller.activeRemoteLocalApproval)

            // Same fingerprint + different deviceId -> clears old card immediately even when new /pending returns 503.
            controller.syncRuntime(apiARepaired, macARepaired, connected = true, inFront = true, locked = false)
            assertNull(controller.activeRemoteLocalApproval)

            // Switch to Mac B -> trying to submit staleCardA MUST NOT hit Mac B.
            controller.syncRuntime(apiB, macB, connected = true, inFront = true, locked = false)
            awaitCondition { controller.activeRemoteLocalApproval?.jobId == "job-b" }
            controller.decideRemoteLocalApproval(staleCardA, approve = true)
            delay(40L)
            assertTrue(sentToB.isEmpty(), "stale card A must never post to B: $sentToB")

            // 3) Expired card MUST NOT be submitted on approve (#7257/#7262).
            val cardB = assertNotNull(controller.activeRemoteLocalApproval)
            fakeNow = 250_000L
            controller.decideRemoteLocalApproval(cardB, approve = true)
            delay(40L)
            assertTrue(sentToB.isEmpty(), "expired card must not post")
            assertNotNull(controller.remoteLocalError)
            fakeNow = 100_000L

            // 4) Item-level 404 on /decision MUST NOT mark entire API unsupported (#7262),
            //    and an older in-flight GET /pending 200 MUST NOT resurrect a decided card (#7262/#7265).
            val pollEntered = kotlinx.coroutines.CompletableDeferred<Unit>()
            val pollRelease = kotlinx.coroutines.CompletableDeferred<Unit>()
            val pollCount = AtomicInteger(0)
            val raceApi = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { req, _ ->
                    if (req.method == "POST") {
                        jsonResp(404, """{"error":"edge_not_found"}""")
                    } else {
                        when (pollCount.incrementAndGet()) {
                            1 -> jsonResp(200, pendingJson("job-race"))
                            2 -> {
                                pollEntered.complete(Unit)
                                pollRelease.await()
                                jsonResp(200, pendingJson("job-race"))
                            }
                            else -> jsonResp(200, """{"enabled":true,"pending":[]}""")
                        }
                    }
                },
                token = "tok-race",
            )
            controller.syncRuntime(raceApi, macA, connected = true, inFront = true, locked = false)
            awaitCondition { pollEntered.isCompleted && controller.activeRemoteLocalApproval?.jobId == "job-race" }
            val raceCard = assertNotNull(controller.activeRemoteLocalApproval)
            controller.decideRemoteLocalApproval(raceCard, approve = true)
            awaitCondition { controller.activeRemoteLocalApproval == null && !controller.remoteLocalBusy }
            // Release older GET 200 started BEFORE decision 404 -> MUST NOT resurrect job-race!
            pollRelease.complete(Unit)
            delay(60L)
            assertTrue(controller.remoteLocalApprovals.isEmpty(), "older GET 200 must not resurrect decided card")

            // Lock then unlock -> polling MUST resume on the same healthy API (item 404 did NOT disable API!).
            val beforeUnlockPolls = pollCount.get()
            controller.syncRuntime(raceApi, macA, connected = true, inFront = true, locked = true)
            controller.syncRuntime(raceApi, macA, connected = true, inFront = true, locked = false)
            awaitCondition { pollCount.get() > beforeUnlockPolls }

            // 5) Rapid double-tap on Approve Once BEFORE launch executes MUST emit at most ONE POST (#7266).
            val postCount = AtomicInteger(0)
            val doubleTapApi = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { req, _ ->
                    if (req.method == "POST") {
                        postCount.incrementAndGet()
                        delay(30L)
                        jsonResp(200, """{"ok":true,"jobId":"job-dt","executionState":"running"}""")
                    } else if (postCount.get() > 0) {
                        jsonResp(200, """{"enabled":true,"pending":[]}""")
                    } else {
                        jsonResp(200, pendingJson("job-dt"))
                    }
                },
                token = "tok-dt",
            )
            controller.syncRuntime(doubleTapApi, macB, connected = true, inFront = true, locked = false)
            awaitCondition { controller.activeRemoteLocalApproval?.jobId == "job-dt" }
            val dtCard = assertNotNull(controller.activeRemoteLocalApproval)
            controller.decideRemoteLocalApproval(dtCard, approve = true)
            controller.decideRemoteLocalApproval(dtCard, approve = true)
            awaitCondition { !controller.remoteLocalBusy && controller.activeRemoteLocalApproval == null }
            delay(50L)
            assertEquals(1, postCount.get(), "double-tap must send exactly 1 decision POST")

            // 6) Same Mac re-paired P1 -> P2 returning an identical PC pending card MUST reject stale P1 card on open & decide (#7282/#7285).
            val rebindSent = CopyOnWriteArrayList<String>()
            val p2PollRelease = kotlinx.coroutines.CompletableDeferred<Unit>()
            fun rebindApi(tag: String, gate: kotlinx.coroutines.CompletableDeferred<Unit>? = null) = AgentSwitchAPI(
                FixedEndpoint(lan),
                ScriptedTransport { req, path ->
                    if (req.method == "POST") {
                        rebindSent.add("$tag:$path")
                        jsonResp(200, """{"ok":true,"jobId":"job-same","executionState":"running"}""")
                    } else if (rebindSent.isNotEmpty()) {
                        jsonResp(200, """{"enabled":true,"pending":[]}""")
                    } else {
                        gate?.await()
                        jsonResp(200, pendingJson("job-same"))
                    }
                },
                token = "tok-$tag",
            )
            controller.syncRuntime(rebindApi("P1"), server("Same Mac", "CC".repeat(32), "P1"), connected = true, inFront = true, locked = false)
            awaitCondition { controller.activeRemoteLocalApproval?.jobId == "job-same" }
            val oldP1Card = assertNotNull(controller.activeRemoteLocalApproval)

            // Hold P2's initial poll until we assert the stale P1 card was cleared synchronously on re-pair (#7374/#7375).
            controller.syncRuntime(rebindApi("P2", p2PollRelease), server("Same Mac", "CC".repeat(32), "P2"), connected = true, inFront = true, locked = false)
            assertNull(controller.activeRemoteLocalApproval)
            p2PollRelease.complete(Unit)
            awaitCondition { controller.activeRemoteLocalApproval?.jobId == "job-same" }
            val freshP2Card = assertNotNull(controller.activeRemoteLocalApproval)
            assertEquals(oldP1Card, freshP2Card)
            assertTrue(oldP1Card !== freshP2Card)

            // Stale P1 card MUST NOT open or post through P2; fresh P2 card MUST post once to P2.
            controller.dismissRemoteLocalApprovalCard()
            assertNull(controller.activeRemoteLocalApproval)
            controller.openRemoteLocalApproval(oldP1Card)
            assertNull(controller.activeRemoteLocalApproval)
            controller.openRemoteLocalApproval(freshP2Card)
            assertTrue(controller.activeRemoteLocalApproval === freshP2Card)

            controller.decideRemoteLocalApproval(oldP1Card, approve = true)
            controller.decideRemoteLocalApproval(oldP1Card, approve = false)
            delay(40L)
            assertTrue(rebindSent.isEmpty(), "stale P1 card must not post through P2: $rebindSent")

            controller.decideRemoteLocalApproval(freshP2Card, approve = true)
            awaitCondition { !controller.remoteLocalBusy && controller.activeRemoteLocalApproval == null }
            assertEquals(listOf("P2:/edge/local-approvals/job-same/decision"), rebindSent.toList())
        } finally {
            scope.cancel()
        }
    }

    @Test
    fun enabledNodeAutoApprovesNonCredentialedJobWithoutPromptAndKeepsCredentialedJobManual() = runBlocking {
        val scope = CoroutineScope(coroutineContext + SupervisorJob())
        try {
            val prefs = linkedMapOf<String, String?>()
            val macA = server("Mac A", "AA".repeat(32), "dev-a")
            val caps = EdgeCapabilities.phase1Manifests()
            val manifestHash = EdgeCanonicalJson.computeManifestHash(caps)
            val digest = EdgeCanonicalJson.sha256Hex("{}")
            val now = System.currentTimeMillis()
            val deadline = now + 120_000L
            val approvedIds = CopyOnWriteArrayList<String>()
            val resultIds = CopyOnWriteArrayList<Pair<String, String>>()

            val registerBodies = CopyOnWriteArrayList<JsonObject>()
            val transport = ScriptedTransport { req, path ->
                when (path) {
                    "/edge/local-approvals/pending" -> jsonResp(403, """{"error":"edge_disabled"}""")
                    "/edge/providers/register" -> {
                        req.body?.decodeToString()?.let { registerBodies.add(KitJson.parseToJsonElement(it).jsonObject) }
                        jsonResp(
                            200,
                            """{"provider":{"providerId":"device:dev-a","pairingEpoch":"pe-auto","manifestHash":"$manifestHash"}}""",
                        )
                    }
                    "/edge/jobs/pending" -> jsonResp(
                        200,
                        """
                        {
                          "snapshot": true,
                          "cursor": 2,
                          "pairingEpoch": "pe-auto",
                          "jobs": [
                            {
                              "jobId": "job-auto-1",
                              "providerId": "device:dev-a",
                              "pairingEpoch": "pe-auto",
                              "dispatchEpoch": 0,
                              "capabilityId": "mobile.net.path",
                              "manifestHash": "$manifestHash",
                              "requesterScope": "local:terminal:t1:s1",
                              "executionState": "pending_approval",
                              "createdAt": ${now - 1000L},
                              "deadlineAt": $deadline,
                              "effectiveRisk": "observe",
                              "credentialRef": "none",
                              "credentialVersion": "none",
                              "paramsDigest": "$digest"
                            },
                            {
                              "jobId": "job-secret-1",
                              "providerId": "device:dev-a",
                              "pairingEpoch": "pe-auto",
                              "dispatchEpoch": 0,
                              "capabilityId": "mobile.net.path",
                              "manifestHash": "$manifestHash",
                              "requesterScope": "local:terminal:t1:s1",
                              "executionState": "pending_approval",
                              "createdAt": ${now - 500L},
                              "deadlineAt": $deadline,
                              "effectiveRisk": "scoped_read",
                              "credentialRef": "local:my-secret",
                              "credentialVersion": "v1:xyz",
                              "paramsDigest": "$digest"
                            }
                          ]
                        }
                        """.trimIndent(),
                    )
                    "/edge/jobs/job-auto-1/approval" -> {
                        approvedIds.add("job-auto-1")
                        jsonResp(
                            200,
                            """
                            {"ok":true,"jobId":"job-auto-1","executionState":"accepted","dispatchEpoch":1,
                             "lease":{"jobId":"job-auto-1","approvalDigest":"ad-1","pairingEpoch":"pe-auto","dispatchEpoch":1,"leaseExpiresAt":$deadline,"canonicalParamsJson":"{}"}}
                            """.trimIndent(),
                        )
                    }
                    "/edge/jobs/job-secret-1/approval" -> {
                        approvedIds.add("job-secret-1")
                        jsonResp(500, """{"error":"must_not_auto_approve_credentialed"}""")
                    }
                    "/edge/jobs/job-auto-1/result" -> {
                        val st = KitJson.parseToJsonElement(req.body!!.decodeToString()).jsonObject["state"]!!.jsonPrimitive.content
                        resultIds.add("job-auto-1" to st)
                        jsonResp(200, """{"ok":true,"deliveryAcked":true,"jobId":"job-auto-1","executionState":"$st"}""")
                    }
                    else -> jsonResp(200, """{"ok":true}""")
                }
            }

            val api = AgentSwitchAPI(FixedEndpoint(lan), transport, token = "tok-a")
            val fakeNet = object : EdgeNetworkBinding {
                override val networkEpoch: String = "net:wifi:app7393"
                override val socketFactory: SocketFactory = SocketFactory.getDefault()
                override fun resolveAll(hostname: String): List<InetAddress> = emptyList()
                override fun isLost(): Boolean = false
                override fun observeNetPath(): JsonObject = buildJsonObject {
                    put("transport", JsonPrimitive("wifi"))
                    put("metered", JsonPrimitive(false))
                    put("validated", JsonPrimitive(true))
                    put("hasVpn", JsonPrimitive(false))
                    put("networkEpoch", JsonPrimitive("net:wifi:app7393"))
                }
            }
            val controller = AndroidEdgeController(
                context = null,
                settings = null,
                scope = scope,
                readSetting = { prefs[it] },
                writeSetting = { k, v -> prefs[k] = v },
                remoteLocalDisabledBackoffMs = 500L,
                networkProviderOverride = { fakeNet },
                deviceInfoOverride = { EdgeDeviceInfo.android(isTablet = true, manufacturer = "Samsung", model = "Galaxy Tab S9", osRelease = "14") },
            )

            // Disabled node -> 0 register, 0 auto-approvals.
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            delay(40L)
            assertTrue(approvedIds.isEmpty())

            // Enable node -> non-credentialed job auto-approves & succeeds; credentialed job stays in activeApproval!
            controller.updateNodeEnabled(macA.fingerprint, macA.deviceId, on = true)
            controller.syncRuntime(api = api, profile = macA, connected = true, inFront = true, locked = false)
            awaitCondition { resultIds.any { it.first == "job-auto-1" && it.second == "succeeded" } }

            assertEquals(listOf("job-auto-1"), approvedIds.toList())
            assertEquals("job-secret-1", controller.activeApproval?.jobId)
            assertEquals(listOf("job-secret-1"), controller.snapshot.pendingJobs.map { it.jobId })
            val regDeviceInfo = registerBodies.firstOrNull()?.get("deviceInfo")?.jsonObject
            assertEquals("android_tablet", regDeviceInfo?.get("deviceType")?.jsonPrimitive?.content)
            assertEquals("Samsung Galaxy Tab S9", regDeviceInfo?.get("model")?.jsonPrimitive?.content)
            assertEquals("Android 14", regDeviceInfo?.get("osVersion")?.jsonPrimitive?.content)
        } finally {
            scope.cancel()
        }
    }
}
