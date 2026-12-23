package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** 设置 › Profiles on the phone (user #888), as the iPhone's ProfileManageTests.swift: what the Mac says of each profile. */
class ProfileManageTests {
    @Test
    fun aProfilesFolderItsKeysAddressAndWhatCanBeMadeAreRead() {
        val json = """{"current":"default","creatable":true,"kinds":["subscription","api"],"defaultKey":true,"profiles":[{"id":"default","name":"Default","kind":"subscription","account":"me@example.com"},{"id":"c0dex00001","name":"relay","kind":"api","isolated":true,"color":"sand","api":{"baseUrl":"https://relay.example/v1","model":"gpt-daybreak-blue-latest"}}]}"""
        val codex = KitJson.decodeFromString(ProfileChoices.serializer(), json)
        assertTrue(codex.creatable)
        assertTrue(codex.defaultKey)
        assertEquals(listOf("subscription", "api"), codex.kinds)
        val relay = codex.profiles[1]
        assertTrue(relay.paysByKey)
        assertTrue(relay.isolated)
        assertEquals("https://relay.example/v1", relay.baseUrl)
        assertEquals("gpt-daybreak-blue-latest", relay.model)
        assertFalse(codex.profiles[0].isolated)
        // Default proxy eligibility: Claude Code, Codex, Antigravity allow independent proxy on Default; others only non-Default.
        val def = codex.profiles[0]
        assertTrue(def.canHaveProxy("claude-code"))
        assertTrue(def.canHaveProxy("codex"))
        assertTrue(def.canHaveProxy("agy"))
        assertFalse(def.canHaveProxy("grok"))
        assertFalse(def.canHaveProxy("opencode"))
        assertFalse(def.canHaveProxy("pi"))
        assertTrue(relay.canHaveProxy("grok"))
        // A Mac from before says none of these.
        val old = KitJson.decodeFromString(ProfileChoices.serializer(), """{"current":"default","profiles":[{"id":"default","name":"Default"}]}""")
        assertFalse(old.creatable)
        assertFalse(old.defaultKey)
        assertEquals(emptyList(), old.kinds)
    }

    @Test
    fun defaultKeyClearAndModelProbeRoutesWork() = runTest {
        val seen = mutableListOf<Pair<String, String>>()
        val transport = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                val uri = java.net.URI(request.url)
                seen += (request.method + " " + uri.path) to (request.body?.let(::String) ?: "")
                val reply = when {
                    uri.path == "/profiles/agy/default/api" -> """{"agents":{"agy":{"current":"default","creatable":true,"kinds":["api"],"defaultKey":true,"profiles":[{"id":"default","name":"Default","kind":"subscription"}]}}}"""
                    uri.path == "/profiles/models" -> """{"models":["gemini-2.5-pro","gemini-2.5-flash"]}"""
                    else -> """{}"""
                }
                return reply.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            }
            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("unused")
        }
        val api = AgentSwitchAPI(FixedEndpoint(APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan)), transport, "t")
        val cleared = api.clearDefaultProfileApi("agy")
        assertFalse(cleared["agy"]!!.profiles.single().paysByKey)
        assertTrue(cleared["agy"]!!.defaultKey)
        val probe = api.probeProfileModels("agy", key = "asv:1:abc", baseUrl = "https://generativelanguage.googleapis.com")
        assertEquals(listOf("gemini-2.5-pro", "gemini-2.5-flash"), probe.models)
        assertNull(probe.note)
        assertFalse(probe.isProblem)
        assertEquals("PUT /profiles/agy/default/api", seen[0].first)
        assertTrue("\"off\":true" in seen[0].second)
        assertEquals("POST /profiles/models", seen[1].first)
        assertTrue("\"agent\":\"agy\"" in seen[1].second)

        // Probe error variants produce clear notes.
        assertTrue(KitJson.decodeFromString(ModelProbe.serializer(), """{"refused":401}""").let { it.isProblem && "401" in (it.note ?: "") })
        assertTrue(KitJson.decodeFromString(ModelProbe.serializer(), """{"page":true}""").let { it.isProblem && "网页" in (it.note ?: "") })
        assertTrue(KitJson.decodeFromString(ModelProbe.serializer(), """{"unreachable":"timeout"}""").let { it.isProblem && "timeout" in (it.note ?: "") })
        assertTrue(KitJson.decodeFromString(ModelProbe.serializer(), """{"unlisted":true}""").let { !it.isProblem && it.note != null })
        assertTrue(KitJson.decodeFromString(ModelProbe.serializer(), """{"status":502}""").let { it.isProblem && "502" in (it.note ?: "") })
    }

    @Test
    fun addOnsAndHealthAreRead() {
        val json = """{"agent":"grok","kinds":["mcp","skills"],"profiles":[{"id":"default","items":[{"kind":"mcp","name":"notion","shared":false,"enabled":false,"transport":"stdio","command":"npx -y pkg"},{"kind":"skills","name":"pdf","shared":true,"about":"PDFs"}]}]}"""
        val data = KitJson.decodeFromString(ProfileAddons.serializer(), json)
        val items = data.items("default")
        assertEquals(listOf("mcp/notion", "skills/pdf"), items.map { it.id })
        assertFalse(items[0].isOn)
        assertFalse(items[0].isFile)
        assertTrue(items[1].isFile)
        assertEquals("Workflows", ProfileAddons.title("workflows"))
        val health = KitJson.decodeFromString(ProfileHealth.serializer(), """{"status":"warning","checkedAt":1,"message":"5% left","windows":[]}""")
        assertEquals("Warning", health.word)
    }
}
