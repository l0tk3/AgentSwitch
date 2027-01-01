package com.agentswitch.android.terminals

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.ProfileChoice
import com.agentswitch.kit.api.ProfileChoices
import com.agentswitch.kit.api.SessionSummary
import com.agentswitch.kit.api.TerminalInfo
import com.agentswitch.kit.api.TerminalProfile
import com.agentswitch.kit.api.TerminalStatus
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject

/** A session goes on only on the Mac it was asked on, through every question on the way (review #4185, #4199). */
class SessionResumesTest {
    /** A Mac that answers `replies` in turn, each once `gate` is open. */
    private class Mac(vararg val replies: Pair<Int, String>, val gate: CompletableDeferred<Unit> = CompletableDeferred(Unit)) : HTTPTransport {
        val bodies = mutableListOf<JsonObject>()
        val api = AgentSwitchAPI(endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)), transport = this, token = "fake")
        override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
            bodies.add(Json.parseToJsonElement(String(assertNotNull(request.body))).jsonObject)
            val (status, body) = replies[bodies.size - 1]
            gate.await()
            return body.toByteArray() to HTTPResponse(status, mapOf("Content-Type" to "application/json"))
        }
        override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("not used")
    }

    private class Phone(var mac: Mac, scope: CoroutineScope) {
        var turn = 1
        val opened = mutableListOf<Pair<String, String?>>()
        val failures = mutableListOf<String>()
        val resumes = SessionResumes({ mac.api }, { turn }, scope, { t, old -> opened.add(t.id to old) }, { failures.add(it) })
        fun switch(to: Mac) { mac = to; turn += 1; resumes.keepTo(turn) }
        val quiet get() = resumes.run { ask == null && bypass == null && elsewhere == null && movedFolder == null && opening == null }
    }

    private val started = 201 to """{"terminal":{"id":"new","status":"idle"}}"""
    private val inUse = 409 to """{"elsewhere":{"app":"example","pid":42}}"""
    private val gone = 422 to """{"folderGone":"/work/a","alike":[],"near":"/work"}"""
    private val broken = 500 to """{"error":"failed at A"}"""
    private val work = ProfileChoice("work", "Work")
    private fun session(mode: String? = null) = SessionSummary("claude-code", "s1", "/work/a", "example", updatedAt = 1, mode = mode)
    private val terminal = TerminalInfo(id = "t1", harness = "codex", cwd = "/w", mode = "bypass", name = "Test", status = TerminalStatus.Idle, createdAt = 1, lastOutputAt = 1, agentSessionId = "s1")

    private fun run(body: suspend CoroutineScope.() -> Unit) = runBlocking { withTimeout(5_000) { body() } }
    private suspend fun Phone.settled() { while (resumes.opening != null) yield(); repeat(5) { yield() } }

    @Test
    fun aLateAnswerFromTheMacBeforeDoesNothingOnThisOne() = run {
        for (continues in listOf(false, true)) for (reply in listOf(started, inUse, gone, broken)) {
            val gate = CompletableDeferred<Unit>()
            val a = Mac(reply, gate = gate)
            val b = Mac(started)
            val phone = Phone(a, this)
            if (continues) phone.resumes.continueAs(terminal, 1, work) else phone.resumes.resume(session(), 1, work)
            phone.resumes.goOn(assertNotNull(phone.resumes.ask).resuming)
            while (a.bodies.isEmpty()) yield()
            phone.switch(b)
            // Held up by nothing of A's: one asked here goes.
            phone.resumes.resume(session(), 2)
            gate.complete(Unit)
            phone.settled()
            assertEquals(1, b.bodies.size)
            assertNull(b.bodies[0]["allowContextTransfer"])
            assertEquals(listOf<Pair<String, String?>>("new" to null), phone.opened)
            assertTrue(phone.failures.isEmpty())
            phone.resumes.ask = null
            assertTrue(phone.quiet)
        }
    }

    @Test
    fun noStepOfAnOldQuestionReachesAnotherMac() = run {
        val a = Mac(inUse, gone)
        val b = Mac()
        val phone = Phone(a, this)
        val r = phone.resumes
        r.resume(session("bypass"), 1, work)
        val ask = assertNotNull(r.ask)
        r.goOn(ask.resuming)
        val bypass = assertNotNull(r.bypass)
        r.inMode(bypass, "auto")
        phone.settled()
        val elsewhere = assertNotNull(r.elsewhere)
        r.fork(elsewhere.resuming)
        phone.settled()
        val moved = assertNotNull(r.movedFolder)
        phone.switch(b)
        assertTrue(phone.quiet)
        // A button pressed as its box was going, a menu or a page left from before.
        r.goOn(ask.resuming); r.inMode(bypass, "auto"); r.fork(elsewhere.resuming); r.inFolder(moved, "/work/b")
        r.resume(session(), 1); r.continueAs(terminal, 1, work)
        phone.settled()
        assertTrue(b.bodies.isEmpty())
        assertTrue(phone.quiet)
        // Back on the first Mac is another turn too.
        phone.switch(a)
        r.fork(elsewhere.resuming)
        assertEquals(2, a.bodies.size)
    }

    @Test
    fun theProfileAndTheYesGoThroughEveryQuestion() = run {
        val a = Mac(inUse, gone, gone, started, started)
        val phone = Phone(a, this)
        val r = phone.resumes
        r.resume(session("bypass"), 1, work)
        assertTrue(a.bodies.isEmpty())
        r.goOn(assertNotNull(r.ask).resuming)
        r.inMode(assertNotNull(r.bypass), "bypass")
        phone.settled()
        r.fork(assertNotNull(r.elsewhere).resuming)
        phone.settled()
        r.inFolder(assertNotNull(r.movedFolder), "/work/b")
        phone.settled()
        val again = assertNotNull(r.movedFolder)
        assertEquals("/work/b", again.missing)
        assertEquals("/work/a", again.cwd)
        r.inFolder(again, "/work/c")
        phone.settled()
        assertEquals(listOf("/work/a", "/work/a", "/work/b", "/work/c"), a.bodies.map { (it["cwd"] as JsonPrimitive).content })
        for (body in a.bodies) {
            assertEquals(JsonPrimitive("work"), body["profile"])
            assertEquals(JsonPrimitive(true), body["allowContextTransfer"])
            assertEquals(JsonPrimitive("bypass"), body["mode"])
        }
        assertEquals(listOf(null, true, true, true), a.bodies.map { b -> b["fork"]?.let { it == JsonPrimitive(true) } })
        assertEquals(listOf<Pair<String, String?>>("new" to null), phone.opened)
        // Asked afresh, nothing named before is kept.
        r.resume(session(), 1)
        phone.settled()
        assertEquals(listOf(null, null, null), listOf("profile", "allowContextTransfer", "fork").map { a.bodies.last()[it] })
    }

    @Test
    fun aRunningTerminalGoesOnUnderAnotherProfile() = run {
        for (reply in listOf(started, inUse, gone, broken)) {
            val a = Mac(reply)
            val phone = Phone(a, this)
            phone.resumes.continueAs(terminal, 1, work)
            assertTrue(a.bodies.isEmpty() && phone.resumes.ask?.ends == true)
            phone.resumes.goOn(assertNotNull(phone.resumes.ask).resuming)
            phone.settled()
            val body = a.bodies.single()
            assertEquals(listOf("t1", "work", "auto", "true"), listOf("switchFrom", "profile", "mode", "allowContextTransfer").map { (body[it] as JsonPrimitive).content })
            assertEquals(if (reply == started) listOf<Pair<String, String?>>("new" to "t1") else emptyList(), phone.opened)
            assertEquals(if (reply == started) 0 else 1, phone.failures.size)
            assertNull(phone.resumes.elsewhere)
            assertNull(phone.resumes.movedFolder)
        }
    }

    @Test
    fun elsewhereCarriesAppFallbackAndForkable() = run {
        val chatgpt = 409 to """{"elsewhere":{"app":"ChatGPT","pid":63697},"forkable":true}"""
        val anon = 409 to """{"elsewhere":{"app":null,"pid":12},"forkable":false}"""
        val a = Mac(chatgpt, anon)
        val phone = Phone(a, this)
        phone.resumes.resume(session(), 1)
        phone.settled()
        val first = assertNotNull(phone.resumes.elsewhere)
        assertEquals("ChatGPT", first.displayApp)
        assertEquals(true, first.canFork)

        phone.resumes.elsewhere = null
        phone.resumes.resume(SessionSummary("agy", "s2", "/w", "agy", updatedAt = 1), 1)
        phone.settled()
        val second = assertNotNull(phone.resumes.elsewhere)
        assertEquals("another app", second.displayApp)
        assertEquals(false, second.canFork)
    }

    @Test
    fun grokContinueAsEligibleAndSendsSwitchFromRequest(): Unit = run {
        val defaultChoice = ProfileChoice("default", "Default")
        val altChoice = ProfileChoice("grokalt1", "Work Grok")
        val twoProfiles = ProfileChoices(current = "default", profiles = listOf(defaultChoice, altChoice))
        val oneProfile = ProfileChoices(current = "default", profiles = listOf(defaultChoice))

        // 1) Eligibility gate: claude-code, codex, agy, grok are continuable; opencode & pi remain excluded.
        assertEquals(setOf("claude-code", "codex", "agy", "grok"), continuable)
        val grokDefault = TerminalInfo(
            id = "tg1", harness = "grok", cwd = "/w", mode = "bypass", name = "Grok",
            status = TerminalStatus.Idle, createdAt = 1, lastOutputAt = 1, agentSessionId = "gs1",
        )
        assertEquals(listOf(altChoice), continueAsChoices(grokDefault, mapOf("grok" to twoProfiles)))
        assertEquals(
            listOf(defaultChoice),
            continueAsChoices(grokDefault.copy(profile = TerminalProfile(name = "Work Grok", id = "grokalt1")), mapOf("grok" to twoProfiles)),
        )
        assertTrue(continueAsChoices(grokDefault.copy(agentSessionId = null), mapOf("grok" to twoProfiles)).isEmpty())
        assertTrue(continueAsChoices(grokDefault, mapOf("grok" to oneProfile)).isEmpty())
        assertTrue(continueAsChoices(grokDefault.copy(harness = "opencode"), mapOf("opencode" to twoProfiles)).isEmpty())
        assertTrue(continueAsChoices(grokDefault.copy(harness = "pi"), mapOf("pi" to twoProfiles)).isEmpty())

        // 2) End-to-end Continue As flow for a running grok terminal sends harness="grok" + switchFrom + allowContextTransfer.
        val a = Mac(started)
        val phone = Phone(a, this)
        phone.resumes.continueAs(grokDefault, 1, altChoice)
        val ask = assertNotNull(phone.resumes.ask)
        assertTrue(ask.ends)
        phone.resumes.goOn(ask.resuming)
        phone.settled()
        val body = a.bodies.single()
        assertEquals(
            listOf("grok", "tg1", "gs1", "grokalt1", "auto", "true"),
            listOf("harness", "switchFrom", "agentSessionId", "profile", "mode", "allowContextTransfer").map { (body[it] as JsonPrimitive).content },
        )
        assertEquals(listOf<Pair<String, String?>>("new" to "tg1"), phone.opened)
        assertTrue(phone.failures.isEmpty())

        // 3) Diff/Changes readability gate (#8221): claude-code, codex, grok allowed; agy, opencode, pi excluded.
        assertEquals(setOf("claude-code", "codex", "grok"), terminalsChangesReadable)
        assertTrue("grok" in terminalsChangesReadable)
        assertTrue("agy" !in terminalsChangesReadable)
        assertTrue("opencode" !in terminalsChangesReadable)
        assertTrue("pi" !in terminalsChangesReadable)
    }
}
