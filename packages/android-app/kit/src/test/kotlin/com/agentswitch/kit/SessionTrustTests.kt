package com.agentswitch.kit

import com.agentswitch.kit.support.KitJson
import com.agentswitch.kit.api.NewSessionTrust
import com.agentswitch.kit.api.NewSessionTrust.Box
import com.agentswitch.kit.api.NewTerminalRequest
import com.agentswitch.kit.api.TrustCheck
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** `Trust This Folder`: the Mac's rules (its `TrustedFoldersTests`). */
class SessionTrustTests {
    private fun box(check: TrustCheck?, answered: Boolean = true, agent: String = "codex", folder: String = "~/p") = NewSessionTrust.box(agent, folder, answered, check)

    @Test
    fun theBoxIsWhatTheServiceSays() {
        assertEquals(Box.Open, box(TrustCheck(trusted = true, allowed = true, listed = false)))
        assertEquals(Box.Listed, box(TrustCheck(trusted = true, allowed = true, listed = true)))
        assertEquals(Box.Refused, box(TrustCheck(trusted = false, allowed = false, listed = false)))
        // A service from before `listed`, one that refuses a phone, or none that answers.
        assertEquals(Box.Unsure, box(TrustCheck(trusted = true, allowed = true)))
        assertEquals(Box.Unsure, box(null))
        assertEquals(Box.Checking, box(null, answered = false))
        assertEquals(Box.Hidden, box(null, agent = "opencode"))
        assertEquals(Box.Hidden, box(null, folder = ""))
        for (a in listOf("claude-code", "codex", "grok", "agy", "pi")) assertTrue(NewSessionTrust.asks(a), a)
    }

    @Test
    fun uncheckedIsAskedOnlyWhereItHolds() {
        assertEquals(false, NewSessionTrust.request(Box.Open, ticked = false))
        for (b in Box.entries) {
            assertNull(NewSessionTrust.request(b, ticked = true), "$b")
            if (b != Box.Open) assertNull(NewSessionTrust.request(b, ticked = false), "$b")
        }
        // Taken off, then a folder it is not known of: nothing starts, and the tick may be put back.
        for (b in listOf(Box.Checking, Box.Unsure)) {
            assertTrue(NewSessionTrust.blocks(b, ticked = false))
            assertTrue(NewSessionTrust.mayToggle(b, ticked = false))
            assertFalse(NewSessionTrust.blocks(b, ticked = true))
            assertFalse(NewSessionTrust.mayToggle(b, ticked = true))
        }
        for (b in listOf(Box.Listed, Box.Refused)) assertFalse(NewSessionTrust.blocks(b, false) || NewSessionTrust.mayToggle(b, false))
        assertTrue(NewSessionTrust.shownTicked(Box.Listed, false))
        assertFalse(NewSessionTrust.shownTicked(Box.Refused, true))
    }

    @Test
    fun theRequestSaysItOnlyWhenTakenOff() {
        fun json(trust: Boolean?) = KitJson.encodeToString(NewTerminalRequest.serializer(), NewTerminalRequest(harness = "codex", cwd = "~/p", trust = trust))
        assertTrue("\"trust\":false" in json(false))
        assertFalse("trust" in json(null))
    }
}
