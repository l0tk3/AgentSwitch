package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.ReleaseUpdateInfo
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ReleaseUpdateTests {
    @Test
    fun decodesReleaseUpdateWithChangelogFieldsAndLegacyCompatibility() {
        val rich = KitJson.decodeFromString(
            ReleaseUpdateInfo.serializer(),
            """
            {
              "current": "1.5.53",
              "supported": true,
              "phase": "checked",
              "available": "1.5.54",
              "notes": "### Highlights\n- Unified sub-agent viewer\n- Concise release changelog",
              "publishedAt": "2026-12-26T08:30:00Z",
              "releaseUrl": "https://github.com/l0tk3/AgentSwitch/releases/tag/v1.5.54",
              "progress": { "stage": "downloading", "downloaded": 500, "total": 1000 }
            }
            """.trimIndent(),
        )
        assertEquals("1.5.53", rich.current)
        assertEquals("1.5.54", rich.available)
        assertTrue(rich.hasAvailable)
        assertTrue(rich.hasChangelog)
        assertEquals("2026-12-26", rich.publishedDate)
        assertEquals("https://github.com/l0tk3/AgentSwitch/releases/tag/v1.5.54", rich.releaseUrl)
        assertEquals(50, rich.progress?.percent)

        val legacy = KitJson.decodeFromString(
            ReleaseUpdateInfo.serializer(),
            """{"current":"1.5.50","supported":true,"phase":"checked","available":"1.5.51"}""",
        )
        assertTrue(legacy.hasAvailable)
        assertFalse(legacy.hasChangelog)
        assertNull(legacy.notes)
        assertNull(legacy.publishedAt)
        assertNull(legacy.releaseUrl)
        assertNull(legacy.publishedDate)
    }

    @Test
    fun routesCallExpectedEndpointsAndHandle404Gracefully() = runTest {
        val sample = """
            {
              "current": "1.5.53",
              "supported": true,
              "phase": "checked",
              "available": "1.5.54",
              "notes": "- Fix subagent timeline\n- Add release notes sheet",
              "publishedAt": "2026-12-26T09:00:00Z",
              "releaseUrl": "https://github.com/l0tk3/AgentSwitch/releases/tag/v1.5.54"
            }
        """.trimIndent()
        val transport = FakeTransport(handler = { req, _ ->
            when (req.method to req.path) {
                "GET" to "/update/release" -> sample.toByteArray() to httpResponse(req.url)
                "POST" to "/update/release/check" -> sample.toByteArray() to httpResponse(req.url)
                "POST" to "/update/release/prepare" ->
                    """{"current":"1.5.53","supported":true,"phase":"downloading","available":"1.5.54"}""".toByteArray() to httpResponse(req.url)
                "POST" to "/update/release/install" ->
                    """{"current":"1.5.53","supported":true,"phase":"installing","available":"1.5.54","staged":"1.5.54"}""".toByteArray() to httpResponse(req.url)
                else -> """{"error":"not found"}""".toByteArray() to httpResponse(req.url, status = 404)
            }
        })
        val api = AgentSwitchAPI(RotatingEndpoints(listOf(APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan))), transport, "tok")

        val snap = api.releaseUpdate()
        assertNotNull(snap)
        assertEquals("1.5.54", snap.available)
        assertTrue(snap.hasChangelog)

        val checked = api.checkReleaseUpdate()
        assertEquals("2026-12-26", checked.publishedDate)

        val prep = api.prepareReleaseUpdate("1.5.54")
        assertEquals("downloading", prep.phase)

        val inst = api.installReleaseUpdate("1.5.54")
        assertEquals("installing", inst.phase)

        val prepareReq = transport.requests.first { it.path == "/update/release/prepare" }
        assertEquals("1.5.54", prepareReq.jsonBody?.get("version")?.jsonPrimitive?.content)

        val oldTransport = FakeTransport(handler = { req, _ ->
            """{"error":"updates unavailable"}""".toByteArray() to httpResponse(req.url, status = 503)
        })
        val oldApi = AgentSwitchAPI(RotatingEndpoints(listOf(APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan))), oldTransport, "tok")
        assertNull(oldApi.releaseUpdate())
    }
}
