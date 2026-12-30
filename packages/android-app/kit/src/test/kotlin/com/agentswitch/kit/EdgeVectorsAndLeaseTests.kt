package com.agentswitch.kit

import com.agentswitch.kit.edge.EdgeCanonicalJson
import com.agentswitch.kit.edge.EdgeCapabilities
import com.agentswitch.kit.edge.EdgeErrorCode
import com.agentswitch.kit.edge.EdgeException
import com.agentswitch.kit.edge.EdgeExecLease
import com.agentswitch.kit.edge.EdgeLeaseVerifier
import com.agentswitch.kit.edge.EdgeRuntimeAvailability
import com.agentswitch.kit.edge.EdgeRuntimeStatus
import com.agentswitch.kit.support.KitJson
import java.util.Base64
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotEquals

/**
 * Verifies byte-for-byte cross-platform canonical JSON & SHA-256 `paramsDigest` against ALL 7 frozen vectors
 * from `edge-params-vectors-6641.json`, single-source `ExecLease.canonicalParamsJson` verification (#6641/#6649/#6661),
 * static-only `manifestHash`, and Android `targetSdk 36/37` local-network permission policy.
 */
class EdgeVectorsAndLeaseTests {
    // Frozen 7 shared vectors from review-6592/edge-params-vectors-6641.json (exact copy).
    private val vectorsJson = """
        {
          "cases": [
            {
              "id": "http-base",
              "params": { "path": "/status", "method": "GET" },
              "canonical": "{\"method\":\"GET\",\"path\":\"/status\"}",
              "utf8Base64": "eyJtZXRob2QiOiJHRVQiLCJwYXRoIjoiL3N0YXR1cyJ9",
              "paramsDigest": "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44"
            },
            {
              "id": "http-changed-query",
              "params": { "path": "/status?view=more", "method": "GET" },
              "canonical": "{\"method\":\"GET\",\"path\":\"/status?view=more\"}",
              "utf8Base64": "eyJtZXRob2QiOiJHRVQiLCJwYXRoIjoiL3N0YXR1cz92aWV3PW1vcmUifQ==",
              "paramsDigest": "c68d0ae5a377fa9d58b6968a286f33923ac0a4b5964fb44c1329ebf7ebe296bc"
            },
            {
              "id": "encoding",
              "params": {
                "text": "中文 🌍",
                "list": [null, false, true, { "b": 2, "a": 1 }],
                "escaped": "quote\" slash/ backslash\\ newline\n tab\t"
              },
              "canonical": "{\"escaped\":\"quote\\\" slash/ backslash\\\\ newline\\n tab\\t\",\"list\":[null,false,true,{\"a\":1,\"b\":2}],\"text\":\"中文 🌍\"}",
              "utf8Base64": "eyJlc2NhcGVkIjoicXVvdGVcIiBzbGFzaC8gYmFja3NsYXNoXFwgbmV3bGluZVxuIHRhYlx0IiwibGlzdCI6W251bGwsZmFsc2UsdHJ1ZSx7ImEiOjEsImIiOjJ9XSwidGV4dCI6IuS4reaWhyDwn4yNIn0=",
              "paramsDigest": "7b04ef607f73407889d2667c186888d6da7e4290262ea79f60809b926687fd02"
            },
            {
              "id": "utf16-key-order",
              "params": { "\uE000": 1, "😀": 2, "中文": 3, "abc": 4 },
              "canonical": "{\"abc\":4,\"中文\":3,\"😀\":2,\"\uE000\":1}",
              "utf8Base64": "eyJhYmMiOjQsIuS4reaWhyI6Mywi8J+YgCI6Miwi7oCAIjoxfQ==",
              "paramsDigest": "44ca46237e8accb9e08c83e74c6e280acd5744a063c3c25e79f809449a4188c4"
            },
            {
              "id": "numbers",
              "params": { "z": 1e-7, "y": 0.000001, "x": 0.5, "w": 0, "v": 9007199254740991 },
              "canonical": "{\"v\":9007199254740991,\"w\":0,\"x\":0.5,\"y\":0.000001,\"z\":1e-7}",
              "utf8Base64": "eyJ2Ijo5MDA3MTk5MjU0NzQwOTkxLCJ3IjowLCJ4IjowLjUsInkiOjAuMDAwMDAxLCJ6IjoxZS03fQ==",
              "paramsDigest": "7d9855038f3ab8f5b7cc83420339332c27fc8788e1bac7ee6e342607a4b08ff3"
            },
            {
              "id": "composed",
              "params": { "text": "\u00E9" },
              "canonical": "{\"text\":\"\u00E9\"}",
              "utf8Base64": "eyJ0ZXh0Ijoiw6kifQ==",
              "paramsDigest": "42d3cbf59fdccced04e5dff14433fb52d34d58e385e9770ffd896ff517d63b92"
            },
            {
              "id": "decomposed",
              "params": { "text": "e\u0301" },
              "canonical": "{\"text\":\"e\u0301\"}",
              "utf8Base64": "eyJ0ZXh0IjoiZcyBIn0=",
              "paramsDigest": "9b53287cd41955684903378d2b1b4a3ddea9d80d67dcd026319a7c5a9a8a8b42"
            }
          ]
        }
    """.trimIndent()

    @Test
    fun allSevenSharedCrossPlatformParamsDigestVectorsMatchByteForByte() {
        val cases = KitJson.parseToJsonElement(vectorsJson).jsonObject.getValue("cases").jsonArray
        assertEquals(7, cases.size)
        for (item in cases) {
            val obj = item.jsonObject
            val id = obj.getValue("id").jsonPrimitive.content
            val params = obj.getValue("params")
            val expectedCanonical = obj.getValue("canonical").jsonPrimitive.content
            val expectedBase64 = obj.getValue("utf8Base64").jsonPrimitive.content
            val expectedDigest = obj.getValue("paramsDigest").jsonPrimitive.content

            val actualCanonical = EdgeCanonicalJson.stringify(params)
            assertEquals(expectedCanonical, actualCanonical, "canonical mismatch for vector $id")
            val actualBase64 = Base64.getEncoder().encodeToString(actualCanonical.toByteArray(Charsets.UTF_8))
            assertEquals(expectedBase64, actualBase64, "UTF-8 bytes mismatch for vector $id")
            val actualDigest = EdgeCanonicalJson.sha256Hex(actualCanonical)
            assertEquals(expectedDigest, actualDigest, "paramsDigest mismatch for vector $id")
        }
    }

    @Test
    fun execLeaseSingleSourceParsesOnlyCanonicalParamsJsonAndRejectsTampering() {
        val canonical = """{"method":"GET","path":"/status"}"""
        val digest = "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44"
        // Deliberately tamper `lease.params` to prove verifier parses ONLY `canonicalParamsJson`.
        val lease = EdgeExecLease(
            jobId = "job-1",
            approvalDigest = "ad-1",
            pairingEpoch = "pe-1",
            dispatchEpoch = 2,
            leaseExpiresAt = 20_000L,
            params = JsonObject(mapOf("method" to JsonPrimitive("DELETE"), "path" to JsonPrimitive("/evil"))),
            canonicalParamsJson = canonical,
        )
        val parsed = EdgeLeaseVerifier.verifyAndParseParams(
            lease = lease,
            expectedJobId = "job-1",
            expectedPairingEpoch = "pe-1",
            expectedDispatchEpoch = 2,
            expectedParamsDigest = digest,
            nowMs = 10_000L,
            isCanceled = false,
        )
        assertEquals("GET", parsed.getValue("method").jsonPrimitive.content)
        assertEquals("/status", parsed.getValue("path").jsonPrimitive.content)

        // Missing canonicalParamsJson rejected.
        val missingErr = assertFailsWith<EdgeException> {
            EdgeLeaseVerifier.verifyAndParseParams(lease.copy(canonicalParamsJson = null), "job-1", "pe-1", 2, digest, 10_000L)
        }
        assertEquals(EdgeErrorCode.EDGE_CONFLICT, missingErr.code)

        // Digest mismatch rejected.
        val tamperedErr = assertFailsWith<EdgeException> {
            EdgeLeaseVerifier.verifyAndParseParams(
                lease.copy(canonicalParamsJson = """{"method":"GET","path":"/status?view=more"}"""),
                "job-1", "pe-1", 2, digest, 10_000L,
            )
        }
        assertEquals(EdgeErrorCode.EDGE_CONFLICT, tamperedErr.code)

        // Expired lease rejected.
        val expiredErr = assertFailsWith<EdgeException> {
            EdgeLeaseVerifier.verifyAndParseParams(lease, "job-1", "pe-1", 2, digest, 20_000L)
        }
        assertEquals(EdgeErrorCode.EDGE_EXPIRED, expiredErr.code)

        // Stale pairingEpoch / dispatchEpoch rejected.
        val stalePe = assertFailsWith<EdgeException> {
            EdgeLeaseVerifier.verifyAndParseParams(lease, "job-1", "pe-2", 2, digest, 10_000L)
        }
        assertEquals(EdgeErrorCode.EDGE_STALE_EPOCH, stalePe.code)
        val staleDe = assertFailsWith<EdgeException> {
            EdgeLeaseVerifier.verifyAndParseParams(lease, "job-1", "pe-1", 3, digest, 10_000L)
        }
        assertEquals(EdgeErrorCode.EDGE_STALE_EPOCH, staleDe.code)

        // Pre-canceled job rejected.
        val canceledErr = assertFailsWith<EdgeException> {
            EdgeLeaseVerifier.verifyAndParseParams(lease, "job-1", "pe-1", 2, digest, 10_000L, isCanceled = true)
        }
        assertEquals(EdgeErrorCode.EDGE_DENIED, canceledErr.code)
    }

    @Test
    fun manifestHashExcludesDynamicRuntimeAvailability() {
        val avail = EdgeCapabilities.phase1Manifests(
            pathAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
            localNetworkAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
        )
        val needsAction = EdgeCapabilities.phase1Manifests(
            pathAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.AVAILABLE.wire),
            localNetworkAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.NEEDS_USER_ACTION.wire, reason = "perm"),
        )
        val unavail = EdgeCapabilities.phase1Manifests(
            pathAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire),
            localNetworkAvailability = EdgeRuntimeAvailability(EdgeRuntimeStatus.UNAVAILABLE.wire),
        )
        val h1 = EdgeCanonicalJson.computeManifestHash(avail)
        assertEquals(h1, EdgeCanonicalJson.computeManifestHash(needsAction))
        assertEquals(h1, EdgeCanonicalJson.computeManifestHash(unavail))
        assertEquals(64, h1.length)
        // Changing static contract changes manifestHash.
        val modified = avail.mapIndexed { idx, c -> if (idx == 0) c.copy(version = "2") else c }
        assertNotEquals(h1, EdgeCanonicalJson.computeManifestHash(modified))
    }

    @Test
    fun targetSdk36And37LocalNetworkAvailabilityPolicy() {
        // targetSdk 36: never prematurely requires ACCESS_LOCAL_NETWORK.
        assertEquals(
            EdgeRuntimeStatus.AVAILABLE.wire,
            EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = 36, targetSdk = 36, permissionGranted = false, permanentlyDenied = false, hasActiveNetwork = true,
            ).status,
        )
        // targetSdk 37 on API 37: needs_user_action -> available / unavailable.
        assertEquals(
            EdgeRuntimeStatus.NEEDS_USER_ACTION.wire,
            EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = 37, targetSdk = 37, permissionGranted = false, permanentlyDenied = false, hasActiveNetwork = true,
            ).status,
        )
        assertEquals(
            EdgeRuntimeStatus.AVAILABLE.wire,
            EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = 37, targetSdk = 37, permissionGranted = true, permanentlyDenied = false, hasActiveNetwork = true,
            ).status,
        )
        assertEquals(
            EdgeRuntimeStatus.UNAVAILABLE.wire,
            EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = 37, targetSdk = 37, permissionGranted = false, permanentlyDenied = true, hasActiveNetwork = true,
            ).status,
        )
        // Offline always unavailable.
        assertEquals(
            EdgeRuntimeStatus.UNAVAILABLE.wire,
            EdgeCapabilities.evaluateLocalNetworkAvailability(
                sdkInt = 36, targetSdk = 36, permissionGranted = true, permanentlyDenied = false, hasActiveNetwork = false,
            ).status,
        )
    }
}
