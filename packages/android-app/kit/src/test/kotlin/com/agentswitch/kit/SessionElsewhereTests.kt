package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.ResumeOutcome
import com.agentswitch.kit.api.ResumeTerminalRequest
import com.agentswitch.kit.api.SessionElsewherePlace
import com.agentswitch.kit.api.SessionElsewhereStatus
import com.agentswitch.kit.api.SessionLockState
import com.agentswitch.kit.api.resumeTerminal
import com.agentswitch.kit.api.sessionElsewhere
import com.agentswitch.kit.api.sessionRecordVersioned
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** External-occupied read-only live view & lock-release takeover contract tests (#6312). */
class SessionElsewhereTests {
    private fun api(transport: FakeTransport) =
        AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = transport, token = "fake")

    @Test
    fun resume409DecodesForkableAndFallsBackForOlderDaemons() = runTest {
        val replies = listOf(
            409 to """{"error":"会话正在ChatGPT中运行","elsewhere":{"pid":63697,"app":"ChatGPT"},"forkable":true}""",
            409 to """{"error":"in use","elsewhere":{"pid":9,"app":null},"forkable":false}""",
            409 to """{"error":"in use","elsewhere":{"pid":10,"app":"iTerm2"}}""",
        )
        val transport = FakeTransport({ req, n -> replies[n].second.toByteArray() to httpResponse(req.url, status = replies[n].first) })
        val client = api(transport)

        val codex = client.resumeTerminal(ResumeTerminalRequest(harness = "codex", cwd = "/w", agentSessionId = "s1"))
        assertEquals(ResumeOutcome.Elsewhere(app = "ChatGPT", pid = 63697, forkable = true), codex)
        assertTrue((codex as ResumeOutcome.Elsewhere).canFork("codex"))

        val agy = client.resumeTerminal(ResumeTerminalRequest(harness = "agy", cwd = "/w", agentSessionId = "s2"))
        assertEquals(ResumeOutcome.Elsewhere(app = null, pid = 9, forkable = false), agy)
        assertFalse((agy as ResumeOutcome.Elsewhere).canFork("agy"))

        val legacy = client.resumeTerminal(ResumeTerminalRequest(harness = "opencode", cwd = "/w", agentSessionId = "s3"))
        assertEquals(ResumeOutcome.Elsewhere(app = "iTerm2", pid = 10, forkable = null), legacy)
        assertFalse((legacy as ResumeOutcome.Elsewhere).canFork("opencode"))
        assertTrue(legacy.canFork("claude-code"))
    }

    @Test
    fun sessionElsewhereDecodesStatusAndHandlesOlderDaemon404Silently() = runTest {
        val replies = listOf(
            200 to """{"elsewhere":{"pid":63697,"app":"ChatGPT"},"openTerminalId":null,"forkable":true,"checked":true}""",
            200 to """{"elsewhere":null,"openTerminalId":"t-abc","forkable":true,"checked":true}""",
            404 to """{"error":"Not Found"}""",
        )
        val transport = FakeTransport({ req, n -> replies[n].second.toByteArray() to httpResponse(req.url, status = replies[n].first) })
        val client = api(transport)

        val locked = client.sessionElsewhere("codex", "s1")
        assertEquals(
            SessionElsewhereStatus(elsewhere = SessionElsewherePlace(app = "ChatGPT", pid = 63697), openTerminalId = null, forkable = true, checked = true),
            locked,
        )
        val opened = client.sessionElsewhere("codex", "s1")
        assertEquals("t-abc", opened?.openTerminalId)
        val older = client.sessionElsewhere("codex", "s1")
        assertNull(older)
        assertEquals(listOf("/sessions/codex/s1/elsewhere", "/sessions/codex/s1/elsewhere", "/sessions/codex/s1/elsewhere"), transport.paths)
    }

    @Test
    fun sessionRecordVersionedSendsEtagAndReturnsNullOn304() = runTest {
        val seenHeaders = mutableListOf<Map<String, String>>()
        val transport = FakeTransport({ req, _ ->
            seenHeaders += req.headers
            if (req.headers["If-None-Match"] == "\"rec-1\"") {
                ByteArray(0) to HTTPResponse(304, mapOf("ETag" to "\"rec-1\""))
            } else {
                """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[{"id":"1","type":"user","ts":1,"text":"hi"}],"more":false,"cursor":0,"rev":"r1"}""".toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to "\"rec-1\""))
            }
        })
        val client = api(transport)

        val first = client.sessionRecordVersioned("codex", "s1")
        assertEquals(1, first?.first?.items?.size)
        assertEquals("\"rec-1\"", first?.second)

        val second = client.sessionRecordVersioned("codex", "s1", etag = first?.second)
        assertNull(second)
        assertEquals("\"rec-1\"", seenHeaders.last()["If-None-Match"])
    }

    @Test
    fun lockStateMachineTransitionsCleanlyAcrossAllStates() {
        // State A from 409
        val locked = SessionLockState.fromElsewhere409("codex", "ChatGPT", true)
        assertEquals("Running in ChatGPT · Read-only", locked.statusText)
        assertTrue(locked.forkable)
        assertFalse(locked.unsupported)

        // Fallback app name when null/blank
        assertEquals("Running in another app · Read-only", SessionLockState.fromElsewhere409("codex", null, null).statusText)
        assertFalse(SessionLockState.fromElsewhere409("agy", "Antigravity", null).forkable)

        // Lock released -> State B (Available)
        val available = SessionLockState.reduce(locked, "codex", SessionElsewhereStatus(elsewhere = null, openTerminalId = null, forkable = true, checked = true))
        assertEquals(SessionLockState.Available(forkable = true), available)
        assertEquals("Available to take over", (available as SessionLockState.Available).statusText)

        // External app re-acquires lock -> back to State A
        val relocked = SessionLockState.reduce(available, "codex", SessionElsewhereStatus(elsewhere = SessionElsewherePlace(app = "iTerm2", pid = 99), openTerminalId = null, forkable = true, checked = true))
        assertEquals(SessionLockState.Locked(app = "iTerm2", forkable = true, unsupported = false), relocked)

        // Already opened in AgentSwitch -> State C (Opened)
        val opened = SessionLockState.reduce(locked, "codex", SessionElsewhereStatus(elsewhere = null, openTerminalId = "t-abc", forkable = true, checked = true))
        assertEquals(SessionLockState.Opened(terminalId = "t-abc", forkable = true), opened)

        // Older daemon 404 -> stays Locked with unsupported = true (enables manual Try Take Over)
        val legacy = SessionLockState.reduce(locked, "codex", null)
        assertEquals(SessionLockState.Locked(app = "ChatGPT", forkable = true, unsupported = true), legacy)

        // Normal unlocked history session (current == null, elsewhere == null) -> stays null (no banner)
        assertNull(SessionLockState.reduce(null, "codex", SessionElsewhereStatus(elsewhere = null, openTerminalId = null, forkable = true, checked = true)))
        assertNull(SessionLockState.reduce(null, "codex", null))
    }
}
