package com.agentswitch.kit

import com.agentswitch.kit.api.*
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Restarting on the agent's new version (docs/terminal-v0.md「agent 更新后重启到新版本」, lead #4085): the marks a
 * terminal carries, the calls as the service takes them, its answers as it gives them, and the words around them.
 */
class TerminalRestartTests {
    private val lan = APIEndpoint(host = "192.168.1.5", port = 4713, kind = EndpointKind.Lan)

    private fun api(transport: FakeTransport) = AgentSwitchAPI(endpoints = FixedEndpoint(lan), transport = transport, token = "tok")

    private fun terminal(extra: String) = KitJson.decodeFromString(TerminalInfo.serializer(),
        """{"id":"t1","harness":"claude-code","cwd":"/w","name":"A","status":"idle","createdAt":1,"lastOutputAt":1$extra}""")

    @Test
    fun theMarksAreReadAndAnOlderMacHasNone() {
        val old = terminal("")
        assertFalse(old.outdated)
        assertFalse(old.restartPending)
        val marked = terminal(""","outdated":true,"restartPending":true""")
        assertTrue(marked.outdated)
        assertTrue(marked.restartPending)
    }

    @Test
    fun theCallsAreWhatTheServiceTakes() = runTest {
        val transport = FakeTransport({ req, _ ->
            val body = req.jsonBody
            when {
                req.path == "/terminals/restart" && body?.get("confirmed") == null ->
                    """{"restarts":[{"id":"t1","name":"A","outdated":true}],"waits":[{"id":"t2","name":"B","code":"working","reason":"Working"}],"skipped":[{"id":"t3","name":"C","code":"acp","reason":"Driven over ACP"}],"confirm":"Each one is ended and goes on with the same conversation on the version installed now; busy ones are restarted once they rest"}"""
                        .toByteArray() to httpResponse(req.url)
                req.path == "/terminals/restart" ->
                    """{"results":[{"id":"t1","name":"A","ok":true,"terminal":"t9"},{"id":"t2","name":"B","ok":false,"pending":true,"code":"working","error":"Restarted once it rests"}]}"""
                        .toByteArray() to httpResponse(req.url)
                else -> """{"ok":true}""".toByteArray() to httpResponse(req.url)
            }
        })
        val api = api(transport)
        val all = api.restartPlan()
        val plan = api.restartPlan(listOf("t1", "t2", "t3"))
        val results = api.restartTerminals(plan.ids)
        api.cancelRestart("t2")
        assertEquals(listOf("POST /terminals/restart", "POST /terminals/restart", "POST /terminals/restart", "POST /terminals/t2/restart/cancel"),
            transport.requests.map { "${it.method} ${it.path}" })
        fun body(n: Int) = assertNotNull(transport.requests[n].jsonBody)
        // Every outdated one: no ids, nothing confirmed (the service lists them all).
        assertTrue(body(0).isEmpty())
        assertEquals(JsonArray(listOf("t1", "t2", "t3").map(::JsonPrimitive)), body(1)["ids"])
        assertNull(body(1)["confirmed"])
        // Confirmed: those restarted now and those that wait, not those left.
        assertEquals(JsonArray(listOf("t1", "t2").map(::JsonPrimitive)), body(2)["ids"])
        assertEquals("true", body(2)["confirmed"]!!.jsonPrimitive.content)
        assertEquals(listOf("t1", "t2"), all.ids)
        assertEquals("Driven over ACP", plan.skipped.single().reason)
        assertEquals("t9", results[0].terminal)
        assertTrue(results[1].pending)
        assertNull(RestartWords.failed(results))
    }

    @Test
    fun theQuestionSaysWhichGoNowWhichOnceIdleAndWhichAreLeft() {
        val plan = RestartPlan(
            restarts = listOf(RestartPlan.Item("t1", "A")),
            waits = listOf(RestartPlan.Item("t2", "B", "working", "Working")),
            skipped = listOf(RestartPlan.Item("t3", "C", "acp", "Driven over ACP")),
            confirm = "Each one is ended and goes on with the same conversation on the version installed now; busy ones are restarted once they rest",
        )
        assertEquals(
            "Now: A.\nOnce idle: B (Working).\nLeft as they are: C (Driven over ACP).\n" +
                "Each one is ended and goes on with the same conversation on the version installed now; busy ones are restarted once they rest.",
            RestartWords.question(plan),
        )
        // Nothing to restart: no question, and why.
        val none = RestartPlan(skipped = plan.skipped)
        assertNull(RestartWords.question(none))
        assertEquals("Nothing to restart: C (Driven over ACP).", RestartWords.nothing(none))
        assertEquals("No terminal runs an older version now.", RestartWords.nothing(RestartPlan()))
        // Many: every one by name and reason, none left out (the box scrolls, review #4112).
        val many = RestartPlan(
            restarts = (1..7).map { RestartPlan.Item("t$it", "T$it") },
            waits = (8..14).map { RestartPlan.Item("t$it", "T$it", "waiting", "Waiting for you") }, confirm = "",
        )
        val said = assertNotNull(RestartWords.question(many)).lines()
        assertEquals("Now: T1, T2, T3, T4, T5, T6, T7.", said[0])
        assertEquals((8..14).joinToString(", ", "Once idle: ", ".") { "T$it (Waiting for you)" }, said[1])
        assertEquals("Each goes on with the same conversation on the version installed now.", said[2])
    }

    @Test
    fun restartAllAsksOnlyForThoseCountedAndConfirmsNoMore() {
        val idle = terminal(""","outdated":true""")
        val queued = terminal(""","outdated":true,"restartPending":true""").copy(id = "t2", name = "B")
        val current = terminal("").copy(id = "t3", name = "C")
        val ended = terminal(""","outdated":true""").copy(id = "t4", status = TerminalStatus.Exited)
        // One already waiting for its rest is not counted, nor asked again (review #4112).
        assertEquals(listOf("t1"), listOf(idle, queued, current, ended).toRestart().map { it.id })
        // The Mac's plan may hold more than was asked (one queued since, one that came since): only those asked stay.
        val plan = RestartPlan(
            restarts = listOf(RestartPlan.Item("t1", "A"), RestartPlan.Item("t5", "E")),
            waits = listOf(RestartPlan.Item("t2", "B", "working", "Working")),
            skipped = listOf(RestartPlan.Item("t6", "F", "acp", "Driven over ACP")),
        ).within(listOf("t1"))
        assertEquals(listOf("t1"), plan.ids)
        assertEquals(emptyList(), plan.skipped)
        assertEquals("Now: A.", RestartWords.question(plan)!!.lines()[0])
    }

    @Test
    fun theWordsOfTheListAndOfWhatFailed() {
        assertEquals("Restart on New Version", RestartWords.allWord(1))
        assertEquals("Restart All on New Version", RestartWords.allWord(3))
        assertEquals("1 terminal runs an older version", RestartWords.summary(1))
        assertEquals("2 terminals run an older version", RestartWords.summary(2))
        val results = listOf(
            RestartResult("t1", "A", ok = true, terminal = "t9"),
            RestartResult("t2", "B", ok = false, code = "failed", error = "HTTP 500"),
            RestartResult("t3", "", ok = false, code = "gone", error = ""),
        )
        assertEquals("B: HTTP 500\nt3: Not restarted", RestartWords.failed(results))
        // Every failure whole, however many and however long (the box scrolls).
        val long = "The new terminal did not start: claude exited with code 1 before it was ready"
        val many = (1..14).map { RestartResult("t$it", "T$it", ok = false, code = "failed", error = long) }
        assertEquals((1..14).joinToString("\n") { "T$it: $long" }, RestartWords.failed(many))
    }
}
