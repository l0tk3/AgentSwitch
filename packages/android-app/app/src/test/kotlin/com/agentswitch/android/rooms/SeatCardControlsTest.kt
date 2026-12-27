package com.agentswitch.android.rooms

import com.agentswitch.kit.api.RoomSeat
import com.agentswitch.kit.api.SeatAsks
import com.agentswitch.kit.api.SeatCard
import com.agentswitch.kit.api.TerminalModelOption
import com.agentswitch.kit.support.KitJson
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SeatCardControlsTest {

    private val agyOptions = listOf(
        TerminalModelOption(id = "gemini-4-neon-high", name = "Gemini 4 Neon", efforts = listOf("low", "medium", "high", "xhigh")),
    )
    private val claudeOptions = listOf(
        TerminalModelOption(id = "opus", name = "Opus 5.5", efforts = listOf("low", "medium", "high", "xhigh", "max")),
    )

    @Test
    fun seatCardDecodesNewFieldsAndStaysCompatibleWithOlderServers() {
        val modern = KitJson.decodeFromString(
            SeatCard.serializer(),
            """{"agent":"agy","name":"ui-agy","cwd":"/repo","model":"gemini-4-neon-high","effort":"xhigh","profile":"Work","profileId":"p1","sets":true}""",
        )
        assertEquals("gemini-4-neon-high", modern.model)
        assertEquals("xhigh", modern.effort)
        assertEquals("p1", modern.profileId)
        assertEquals(true, modern.sets)

        val legacy = KitJson.decodeFromString(
            SeatCard.serializer(),
            """{"agent":"claude-code","name":"daemon","cwd":"/repo","model":"claude-opus-5-5"}""",
        )
        assertNull(legacy.effort)
        assertNull(legacy.profileId)
        assertNull(legacy.sets)
    }

    @Test
    fun seatCardModelDisplayPrefersOptionNameOverIdFallback() {
        val agyCard = SeatCard(agent = "agy", model = "gemini-4-neon-high", effort = "xhigh", sets = true)
        assertEquals("Gemini 4 Neon", SeatCardModelControls.modelDisplay(agyCard, agyOptions))
        assertEquals("XHigh", SeatCardModelControls.effortDisplay(agyCard))

        val unlistedCard = SeatCard(agent = "claude-code", model = "claude-opus-5-5")
        assertEquals("Opus 5.5", SeatCardModelControls.modelDisplay(unlistedCard, emptyList()))

        val defaultCard = SeatCard(agent = "agy", model = null, effort = null)
        assertEquals("Default", SeatCardModelControls.modelDisplay(defaultCard, agyOptions))
        assertEquals("Default", SeatCardModelControls.effortDisplay(defaultCard))
    }

    @Test
    fun liveEditingRespectsSeatStateAgentAndSetsFlag() {
        val agyCard = SeatCard(agent = "agy", model = "gemini-4-neon-high", effort = "high", sets = true)
        val claudeCard = SeatCard(agent = "claude-code", model = "claude-opus-5-5", effort = "high", sets = true)
        val levels = listOf("low", "medium", "high", "xhigh")

        // Idle + here + terminal + sets=true -> both editable
        val agyIdle = RoomSeat(handle = "ui", terminal = "t1", stateName = "idle", card = agyCard)
        assertTrue(SeatCardModelControls.canEditModel(agyIdle, agyCard, agyOptions))
        assertTrue(SeatCardModelControls.canEditEffort(agyIdle, agyCard, levels))

        // Busy: non-Claude disables both; Claude disables Model but keeps Effort enabled
        val agyBusy = agyIdle.copy(stateName = "busy")
        assertFalse(SeatCardModelControls.canEditModel(agyBusy, agyCard, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(agyBusy, agyCard, levels))

        val claudeBusy = RoomSeat(handle = "daemon", terminal = "t2", stateName = "busy", card = claudeCard)
        assertFalse(SeatCardModelControls.canEditModel(claudeBusy, claudeCard, claudeOptions))
        assertTrue(SeatCardModelControls.canEditEffort(claudeBusy, claudeCard, levels))

        // Waiting / asks / left / no terminal / sets != true -> both disabled
        val claudeWaiting = claudeBusy.copy(stateName = "waiting")
        assertFalse(SeatCardModelControls.canEditModel(claudeWaiting, claudeCard, claudeOptions))
        assertFalse(SeatCardModelControls.canEditEffort(claudeWaiting, claudeCard, levels))

        val withAsks = agyIdle.copy(asks = SeatAsks(title = "Trust?"))
        assertFalse(SeatCardModelControls.canEditModel(withAsks, agyCard, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(withAsks, agyCard, levels))

        val leftSeat = agyIdle.copy(left = 1_000L)
        assertFalse(SeatCardModelControls.canEditModel(leftSeat, agyCard, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(leftSeat, agyCard, levels))

        val noTerminal = agyIdle.copy(terminal = null)
        assertFalse(SeatCardModelControls.canEditModel(noTerminal, agyCard, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(noTerminal, agyCard, levels))

        val noSets = agyCard.copy(sets = false)
        assertFalse(SeatCardModelControls.canEditModel(agyIdle.copy(card = noSets), noSets, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(agyIdle.copy(card = noSets), noSets, levels))

        // Federated remote seat (#6064, #6229): supports live Model/Effort via Host A proxy when online & not elsewhere,
        // while keeping Admin and End strictly disabled.
        val remoteCard = agyCard.copy(node = "Mac Studio")
        val remoteSeat = RoomSeat(handle = "gpu", terminal = "term-9a", from = "Mac Studio", nodeId = "node-studio", stateName = "idle", card = remoteCard)
        assertTrue(remoteSeat.isRemote)
        assertTrue(SeatCardModelControls.canLiveSet(remoteSeat, remoteCard))
        assertTrue(SeatCardModelControls.canEditModel(remoteSeat, remoteCard, agyOptions))
        assertTrue(SeatCardModelControls.canEditEffort(remoteSeat, remoteCard, levels))
        assertFalse(SeatCardModelControls.canToggleAdmin(remoteSeat))
        assertFalse(SeatCardModelControls.canEndSeat(remoteSeat))
        assertTrue(SeatCardModelControls.canToggleAdmin(agyIdle))
        assertTrue(SeatCardModelControls.canEndSeat(agyIdle))

        // Remote offline disables live editing; idle + elsewhere stays editable while busy/waiting + elsewhere stay disabled (#6248).
        val remoteOffline = remoteSeat.copy(stateName = "offline")
        assertFalse(SeatCardModelControls.canLiveSet(remoteOffline, remoteCard))
        val localIdleElsewhere = agyIdle.copy(elsewhere = true, asks = SeatAsks(title = "Other room"))
        assertTrue(SeatCardModelControls.canEditModel(localIdleElsewhere, agyCard, agyOptions))
        assertTrue(SeatCardModelControls.canEditEffort(localIdleElsewhere, agyCard, levels))
        val remoteIdleElsewhere = remoteSeat.copy(elsewhere = true)
        assertTrue(SeatCardModelControls.canEditModel(remoteIdleElsewhere, remoteCard, agyOptions))
        assertTrue(SeatCardModelControls.canEditEffort(remoteIdleElsewhere, remoteCard, levels))
        val remoteBusyElsewhere = remoteSeat.copy(stateName = "busy", elsewhere = true)
        assertFalse(SeatCardModelControls.canEditModel(remoteBusyElsewhere, remoteCard, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(remoteBusyElsewhere, remoteCard, levels))
        val remoteWaitingElsewhere = remoteSeat.copy(stateName = "waiting", elsewhere = true)
        assertFalse(SeatCardModelControls.canEditModel(remoteWaitingElsewhere, remoteCard, agyOptions))
        assertFalse(SeatCardModelControls.canEditEffort(remoteWaitingElsewhere, remoteCard, levels))
        val claudeBusyElsewhere = claudeBusy.copy(elsewhere = true)
        assertFalse(SeatCardModelControls.canEditEffort(claudeBusyElsewhere, claudeCard, levels))

        // Remote Claude busy (not elsewhere): Model disabled, Effort enabled.
        val remoteClaudeCard = claudeCard.copy(node = "Mac Studio")
        val remoteClaudeBusy = RoomSeat(handle = "gpu-c", terminal = "term-9c", from = "Mac Studio", nodeId = "node-studio", stateName = "busy", card = remoteClaudeCard)
        assertFalse(SeatCardModelControls.canEditModel(remoteClaudeBusy, remoteClaudeCard, claudeOptions))
        assertTrue(SeatCardModelControls.canEditEffort(remoteClaudeBusy, remoteClaudeCard, levels))
    }
}
