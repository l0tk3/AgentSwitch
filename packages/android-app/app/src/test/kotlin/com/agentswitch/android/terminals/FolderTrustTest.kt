package com.agentswitch.android.terminals

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.NewSessionTrust.Box
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking

/** What the Mac says of a folder is said of that folder and that agent only. */
class FolderTrustTest {
    private class Mac(var status: Int = 200, var body: String = """{"trusted":true,"allowed":true,"listed":false}""") : HTTPTransport {
        val asked = mutableListOf<String>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 1, kind = EndpointKind.Lan)), transport = this, token = "made-up")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            asked += request.url.substringAfter(":1")
            return body.toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    @Test
    fun anAnswerIsForItsAgentAndFolder() = runBlocking {
        val mac = Mac()
        val trust = FolderTrust()
        assertTrue(trust.ticked)
        assertEquals(Box.Checking, trust.box("codex", "~/C++"))
        trust.ask(mac.api, "codex", " ~/C++ ")
        assertEquals(Box.Open, trust.box("codex", "~/C++"))
        assertEquals(Box.Checking, trust.box("codex", "~/C"))
        assertEquals(Box.Checking, trust.box("pi", "~/C++"))
        // A plus is asked as one, not as a space (review #4220).
        val asked = mac.asked.single()
        assertTrue(asked.startsWith("/settings/trusted-folders/check?") && "C%2B%2B" in asked && "harness=codex" in asked, asked)
    }

    @Test
    fun aServiceThatRefusesThePhoneIsUnsure() = runBlocking {
        val mac = Mac(404, """{"error":"not found"}""")
        val trust = FolderTrust()
        trust.ask(mac.api, "claude-code", "~/p")
        assertEquals(Box.Unsure, trust.box("claude-code", "~/p"))
        // Asked again (the Mac updated): what it says now.
        mac.status = 200
        mac.body = """{"trusted":true,"allowed":true,"listed":true}"""
        trust.ask(mac.api, "claude-code", "~/p")
        assertEquals(Box.Listed, trust.box("claude-code", "~/p"))
    }

    @Test
    fun nothingIsAskedOfAnAgentThatDoesNotAskNorOfNoFolder() = runBlocking {
        val mac = Mac()
        val trust = FolderTrust()
        trust.ask(mac.api, "opencode", "~/p")
        trust.ask(mac.api, "codex", "  ")
        assertTrue(mac.asked.isEmpty())
        assertEquals(Box.Hidden, trust.box("codex", " "))
    }

    /** A tap that comes before the sheet is drawn again (review #4563). */
    @Test
    fun aTapStartsOnlyWhatIsInTheFields() = runBlocking {
        val mac = Mac()
        val trust = FolderTrust()
        trust.ask(mac.api, "codex", "/A")
        trust.ticked = false
        assertEquals(FolderTrust.Go(false), trust.go("codex", "/A", "codex", "/A "))
        for ((agent, folder) in listOf("codex" to "", "codex" to "  ", "opencode" to "/A", "codex" to "/B", "pi" to "/A"))
            assertEquals(null, trust.go("codex", "/A", agent, folder), "$agent $folder")
        // Drawn with it, and not known yet.
        assertEquals(null, trust.go("codex", "/B", "codex", "/B"))
        assertEquals(FolderTrust.Go(null), trust.go("opencode", "/A", "opencode", "/A"))
        trust.ticked = true
        assertEquals(FolderTrust.Go(null), trust.go("codex", "/A", "codex", "/A"))
        assertEquals(null, trust.go("codex", "", "codex", ""))
    }

    @Test
    fun anotherMacChosenWhileTypingRestsIsNotAsked() = runBlocking {
        val a = Mac()
        val trust = FolderTrust()
        var now = true
        val waits = launch(start = CoroutineStart.UNDISPATCHED) { trust.askSoon(a.api, "codex", "/A") { now } }
        now = false
        waits.join()
        assertTrue(a.asked.isEmpty())
        trust.askSoon(a.api, "codex", "/A") { true }
        assertEquals(1, a.asked.size)
    }
}
