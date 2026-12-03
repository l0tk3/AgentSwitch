package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.support.KitJson
import kotlinx.serialization.builtins.MapSerializer
import kotlinx.serialization.builtins.serializer
import kotlinx.serialization.json.jsonObject
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** 设置 › Profiles on the phone (user #888), as the iPhone's ProfileManageTests.swift: what the Mac says of each profile. */
class ProfileManageTests {
    @Test
    fun aProfilesFolderItsKeysAddressAndWhatCanBeMadeAreRead() {
        val json = """{"current":"default","creatable":true,"kinds":["subscription","api"],"profiles":[{"id":"default","name":"Default","kind":"subscription","account":"me@example.com"},{"id":"c0dex00001","name":"relay","kind":"api","isolated":true,"color":"sand","api":{"baseUrl":"https://relay.example/v1","model":"gpt-daybreak-blue-latest"}}]}"""
        val codex = KitJson.decodeFromString(ProfileChoices.serializer(), json)
        assertTrue(codex.creatable)
        assertEquals(listOf("subscription", "api"), codex.kinds)
        val relay = codex.profiles[1]
        assertTrue(relay.paysByKey)
        assertTrue(relay.isolated)
        assertEquals("https://relay.example/v1", relay.baseUrl)
        assertEquals("gpt-daybreak-blue-latest", relay.model)
        assertFalse(codex.profiles[0].isolated)
        // A Mac from before says none of these.
        val old = KitJson.decodeFromString(ProfileChoices.serializer(), """{"current":"default","profiles":[{"id":"default","name":"Default"}]}""")
        assertFalse(old.creatable)
        assertEquals(emptyList(), old.kinds)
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
