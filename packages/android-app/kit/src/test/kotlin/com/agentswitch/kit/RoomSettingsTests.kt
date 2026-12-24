package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/**
 * The rooms' settings on the Mac (`GET`/`PUT /rooms/settings`; lead #2291, #4153): read as the service gives them,
 * an older Mac's lack of one is no switch, and a change sends only itself.
 */
class RoomSettingsTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun read(json: String) = KitJson.decodeFromString(RoomSettings.serializer(), json)

    @Test
    fun theSettingsAreReadAndWhatAMacLacksIsNotThere() {
        assertEquals(
            RoomSettings(RoomSettings.SafeguardRewind.Fallback, holdForDraft = false, quietMentions = true),
            read("""{"safeguardRewind":"fallback","holdForDraft":false,"quietMentions":true}"""),
        )
        // A Mac before Wait for Unsent Text & Reduce Interruptions: holdForDraft is null, quietMentions defaults to false.
        val old = read("""{"safeguardRewind":"stop"}""")
        assertNull(old.holdForDraft)
        assertEquals(false, old.quietMentions)
        // A word this app does not know is the Mac's default; non-boolean values fall back safely.
        assertEquals(
            RoomSettings(RoomSettings.SafeguardRewind.Stop, null, quietMentions = false),
            read("""{"safeguardRewind":"later","holdForDraft":"yes","quietMentions":"yes"}"""),
        )
    }

    @Test
    fun aChangeSendsOnlyItselfAndAnOlderMacHasNone() = runTest {
        val transport = FakeTransport({ req, _ ->
            val body = req.jsonBody
            when {
                req.method == "GET" -> """{"safeguardRewind":"stop","holdForDraft":true,"quietMentions":false}"""
                body?.containsKey("holdForDraft") == true -> """{"safeguardRewind":"stop","holdForDraft":false,"quietMentions":false}"""
                body?.containsKey("quietMentions") == true -> """{"safeguardRewind":"stop","holdForDraft":true,"quietMentions":true}"""
                else -> """{"safeguardRewind":"fallback","holdForDraft":true,"quietMentions":false}"""
            }.toByteArray() to httpResponse(req.url)
        })
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")
        val initial = api.roomSettings()
        assertEquals(true, initial?.holdForDraft)
        assertEquals(false, initial?.quietMentions)
        assertEquals(false, api.setRoomSetting(RoomSettings.Change.HoldForDraft(false)).holdForDraft)
        assertEquals(RoomSettings.SafeguardRewind.Fallback, api.setRoomSetting(RoomSettings.Change.Rewind(RoomSettings.SafeguardRewind.Fallback)).safeguardRewind)
        assertEquals(true, api.setRoomSetting(RoomSettings.Change.QuietMentions(true)).quietMentions)
        assertEquals(
            listOf("GET /rooms/settings", "PUT /rooms/settings", "PUT /rooms/settings", "PUT /rooms/settings"),
            transport.requests.map { "${it.method} ${it.path}" },
        )
        // Only the one changed, so that what another device set just now stays (lead #4153, #5424).
        assertEquals(JsonObject(mapOf("holdForDraft" to JsonPrimitive(false))), transport.requests[1].jsonBody)
        assertEquals(JsonObject(mapOf("safeguardRewind" to JsonPrimitive("fallback"))), transport.requests[2].jsonBody)
        assertEquals(JsonObject(mapOf("quietMentions" to JsonPrimitive(true))), transport.requests[3].jsonBody)
        // A Mac before the rooms' settings: none.
        val old = FakeTransport({ req, _ -> """{"error":"not found"}""".toByteArray() to httpResponse(req.url, status = 404) })
        assertNull(AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = old, token = "tok").roomSettings())
    }

    @Test
    fun theWordsUnderTheSwitch() {
        assertEquals("Wait for Unsent Text", RoomSettings.holdWord)
        assertEquals("Messages wait while an agent's input box has text you haven't sent.", RoomSettings.holdSays(true))
        assertEquals("Messages are typed in right away, and text you haven't sent goes out with them. An unsent / command still holds them.", RoomSettings.holdSays(false))
        assertEquals("Reduce Interruptions", RoomSettings.quietWord)
        assertEquals("Agents only @you for key decisions, blockers, or direct replies. Individual channels can override this.", RoomSettings.quietSays(true))
        assertEquals("Agents @you whenever they want your input. Turn on to limit @you to key decisions, blockers, or direct replies.", RoomSettings.quietSays(false))
        assertEquals(listOf("After Stop", "On Fallback"), RoomSettings.SafeguardRewind.entries.map { it.word })
        // In English, as Settings is (user #4061, lead #4169).
        assertEquals(
            "When a safeguard stops a member's Claude Code, it goes back to before the room message it was answering, and that message isn't sent to it again. (Default)",
            RoomSettings.SafeguardRewind.Stop.says,
        )
        assertEquals(
            "As soon as a safeguard makes a member's Claude Code switch models, it stops, goes back to before that message, and continues on the earlier model. If it can't switch, it goes back after the stop.",
            RoomSettings.SafeguardRewind.Fallback.says,
        )
    }
}
