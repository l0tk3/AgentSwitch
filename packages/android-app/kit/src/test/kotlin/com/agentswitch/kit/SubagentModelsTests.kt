package com.agentswitch.kit

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.RecordStep
import com.agentswitch.kit.api.SubagentDisplay
import com.agentswitch.kit.api.SubagentRecord
import com.agentswitch.kit.api.SubagentSheetScope
import com.agentswitch.kit.api.SubagentSummary
import com.agentswitch.kit.api.TerminalActivity
import com.agentswitch.kit.api.TerminalSubagent
import com.agentswitch.kit.api.sessionSubagents
import com.agentswitch.kit.api.subagentChanges
import com.agentswitch.kit.api.subagentRecord
import com.agentswitch.kit.api.subagentStep
import com.agentswitch.kit.support.KitJson
import kotlinx.coroutines.test.runTest
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class SubagentModelsTests {
    @Test
    fun decodesRecordStepSubagentIdAndStaysCompatibleWhenAbsent() {
        val withId = KitJson.decodeFromString(
            RecordStep.serializer(),
            """{"kind":"agent","text":"Audit auth middleware","note":"Auth Auditor","subagentId":"sub-2"}""",
        )
        assertEquals(RecordStep.Kind.Agent, withId.kind)
        assertEquals("sub-2", withId.subagentId)

        val withoutId = KitJson.decodeFromString(
            RecordStep.serializer(),
            """{"kind":"agent","text":"Legacy agent step"}""",
        )
        assertNull(withoutId.subagentId)
    }

    @Test
    fun decodesSubagentSummaryListAndNestedRecord() = runTest {
        val listBody = """
            {
              "subagents": [
                {
                  "id": "sub-1",
                  "parentId": null,
                  "name": "Codebase Researcher",
                  "type": "Explore",
                  "status": "done",
                  "startedAt": 1700000000000,
                  "updatedAt": 1700000018000,
                  "steps": 4,
                  "summary": "Located next-param drop in login.js:42",
                  "model": "claude-opus-5-5",
                  "activity": null
                },
                {
                  "id": "sub-2",
                  "parentId": "sub-1",
                  "name": "API Auditor",
                  "type": "code-reviewer",
                  "status": "running",
                  "startedAt": 1700000010000,
                  "updatedAt": 1700000034000,
                  "steps": 6,
                  "summary": "Checking open-redirect validation",
                  "model": "claude-opus-5-5",
                  "activity": { "tool": "Grep", "target": "SubagentStop", "note": "Grep SubagentStop in packages/daemon/src/" }
                }
              ]
            }
        """.trimIndent()
        val recordBody = """
            {
              "subagent": {
                "id": "sub-2",
                "parentId": "sub-1",
                "name": "API Auditor",
                "type": "code-reviewer",
                "status": "running",
                "startedAt": 1700000010000,
                "updatedAt": 1700000034000,
                "steps": 6,
                "model": "claude-opus-5-5"
              },
              "session": {
                "harness": "claude-code",
                "id": "sub-2",
                "cwd": "/repo",
                "title": "API Auditor",
                "updatedAt": 1700000034000
              },
              "items": [
                { "id": "10", "type": "user", "ts": 1700000010000, "text": "Audit auth.ts" },
                { "id": "20", "type": "work", "ts": 1700000012000, "secs": 24, "steps": [
                  { "kind": "read", "text": "packages/daemon/src/auth.ts" }
                ] }
              ],
              "more": false,
              "cursor": 0,
              "rev": "r1"
            }
        """.trimIndent()
        val transport = FakeTransport(handler = { req, _ ->
            when {
                req.path.endsWith("/sessions/claude-code/s1/subagents") ->
                    listBody.toByteArray() to httpResponse(req.url)
                req.path.endsWith("/sessions/claude-code/s1/subagents/sub-2/record") ->
                    recordBody.toByteArray() to httpResponse(req.url)
                req.path.endsWith("/sessions/claude-code/s1/subagents/sub-2/steps/20/0") ->
                    """{"text":"cat packages/daemon/src/auth.ts","out":"ok"}""".toByteArray() to httpResponse(req.url)
                req.path.endsWith("/sessions/claude-code/s1/subagents/sub-2/changes") ->
                    """{"files":[{"path":"auth.ts","added":4,"removed":1,"hunks":[]}]}""".toByteArray() to httpResponse(req.url)
                else -> """{"error":"not found"}""".toByteArray() to httpResponse(req.url, status = 404)
            }
        })
        val api = AgentSwitchAPI(RotatingEndpoints(listOf(APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan))), transport, "tok")

        val list = api.sessionSubagents("claude-code", "s1")
        assertEquals(2, list.size)
        assertEquals("sub-1", list[0].id)
        assertNull(list[0].parentId)
        assertEquals(SubagentSummary.Status.Done, list[0].status)
        assertEquals(18, list[0].durationSeconds(1700000099000))
        assertEquals("4 steps · 18s", SubagentDisplay.compactStats(list[0], 1700000099000))

        assertEquals("sub-1", list[1].parentId)
        assertTrue(list[1].isRunning)
        assertEquals("Grep SubagentStop in packages/daemon/src/", list[1].detailLine)

        val rec = api.subagentRecord("claude-code", "s1", "sub-2")
        assertNotNull(rec)
        assertEquals("sub-2", rec.subagent?.id)
        assertEquals(2, rec.record.items.size)
        assertEquals("Audit auth.ts", rec.record.items[0].text)

        val step = api.subagentStep("claude-code", "s1", "sub-2", "20", 0)
        assertEquals("cat packages/daemon/src/auth.ts", step?.text)

        val changes = api.subagentChanges("claude-code", "s1", "sub-2", "20")
        assertEquals(1, changes.size)
        assertEquals("auth.ts", changes[0].path)

        assertTrue(transport.requests.any { it.url.contains("/subagents/sub-2/record?limit=60") })
    }

    @Test
    fun olderDaemon404FallsBackGracefully() = runTest {
        val transport = FakeTransport(handler = { req, _ ->
            """{"error":"not found"}""".toByteArray() to httpResponse(req.url, status = 404)
        })
        val api = AgentSwitchAPI(RotatingEndpoints(listOf(APIEndpoint("127.0.0.1", 4713, EndpointKind.Lan))), transport, "tok")
        assertTrue(api.sessionSubagents("claude-code", "s1").isEmpty())
        assertNull(api.subagentRecord("claude-code", "s1", "sub-1"))
        assertNull(api.subagentStep("claude-code", "s1", "sub-1", "10", 0))
        assertTrue(api.subagentChanges("claude-code", "s1", "sub-1").isEmpty())
    }

    @Test
    fun decodesSubagentRecordWithoutTopLevelSessionObject() {
        val parsed = KitJson.decodeFromString(
            SubagentRecord.serializer(),
            """
            {
              "subagent": {"id": "sub-9", "name": "Helper", "type": "Explore", "status": "done"},
              "items": [{"id": "1", "type": "answer", "ts": 1000, "text": "Done"}]
            }
            """.trimIndent(),
        )
        assertEquals("sub-9", parsed.subagent?.id)
        assertEquals(1, parsed.record.items.size)
        assertEquals("Helper", parsed.record.session.title)
    }

    @Test
    fun mergeLiveElevatesAndAppendsWithoutDuplicates() {
        val listed = listOf(
            SubagentSummary(id = "s1", name = "Researcher", type = "Explore", status = SubagentSummary.Status.Done, steps = 4),
            SubagentSummary(id = "s2", name = "Auditor", type = "code-reviewer", status = SubagentSummary.Status.Done, steps = 6),
        )
        val live = listOf(
            TerminalSubagent(id = "s2", type = "code-reviewer", name = "Auditor", doing = "Checking auth.ts"),
            TerminalSubagent(id = "s3", type = "general-purpose", name = "Test Runner", doing = "Running pytest"),
        )
        val merged = SubagentDisplay.mergeLive(listed, live)
        assertEquals(listOf("s1", "s2", "s3"), merged.map { it.id })
        assertEquals(SubagentSummary.Status.Done, merged[0].status)
        assertTrue(merged[1].isRunning)
        assertEquals(6, merged[1].steps)
        assertEquals("Checking auth.ts", merged[1].summary)
        assertTrue(merged[2].isRunning)
        assertEquals("Test Runner", merged[2].displayName)
        assertEquals(2, SubagentDisplay.runningOf(merged).size)
    }

    @Test
    fun matchesStepsBySubagentIdOrFallbackName() {
        val subs = listOf(
            SubagentSummary(id = "a", name = "Codebase Researcher", type = "Explore"),
            SubagentSummary(id = "b", name = "API Auditor", type = "code-reviewer"),
        )
        val byId = RecordStep(kind = RecordStep.Kind.Agent, text = "anything", subagentId = "b")
        assertEquals("b", SubagentDisplay.matchStep(byId, subs)?.id)

        val byExactName = RecordStep(kind = RecordStep.Kind.Agent, text = "find logs", note = "Codebase Researcher")
        assertEquals("a", SubagentDisplay.matchStep(byExactName, subs)?.id)

        val byContains = RecordStep(kind = RecordStep.Kind.Agent, text = "API Auditor · inspect hooks")
        assertEquals("b", SubagentDisplay.matchStep(byContains, subs)?.id)

        val nonAgent = RecordStep(kind = RecordStep.Kind.Read, text = "API Auditor", subagentId = "b")
        assertNull(SubagentDisplay.matchStep(nonAgent, subs))
    }

    @Test
    fun siblingsAndNestedBreadcrumbAreCycleSafe() {
        val all = listOf(
            SubagentSummary(id = "root1", parentId = null, name = "Lead"),
            SubagentSummary(id = "root2", parentId = null, name = "Reviewer"),
            SubagentSummary(id = "child1", parentId = "root1", name = "Sub A"),
            SubagentSummary(id = "child2", parentId = "root1", name = "Sub B"),
            SubagentSummary(id = "grand", parentId = "child1", name = "Deep"),
        )
        assertEquals(listOf("root1", "root2"), SubagentDisplay.siblingsOf("root1", all).map { it.id })
        assertEquals(listOf("child1", "child2"), SubagentDisplay.siblingsOf("child2", all).map { it.id })
        assertEquals(listOf("root1", "child1", "grand"), SubagentDisplay.breadcrumbFor("grand", all).map { it.id })
        assertEquals(listOf("child1", "child2"), SubagentDisplay.childrenOf("root1", all).map { it.id })

        val cyclic = listOf(
            SubagentSummary(id = "x", parentId = "y", name = "X"),
            SubagentSummary(id = "y", parentId = "x", name = "Y"),
        )
        assertEquals(2, SubagentDisplay.breadcrumbFor("x", cyclic).size)
    }

    @Test
    fun topLevelSiblingsStayUnifiedWhenDaemonSetsRootSessionIdAndLiveMergesNullParent() {
        // Daemon sets parentId = rootSessionId for top-level sub-agents, while live SSE sub-agents have parentId = null.
        val polled = listOf(
            SubagentSummary(id = "sub-1", parentId = "root-session-42", name = "Researcher"),
            SubagentSummary(id = "sub-2", parentId = "root-session-42", name = "Auditor"),
            SubagentSummary(id = "sub-2a", parentId = "sub-2", name = "Nested Check"),
        )
        val live = listOf(
            TerminalSubagent(id = "sub-3", type = "general-purpose", name = "Runner", doing = "Running tests"),
        )
        val merged = SubagentDisplay.mergeLive(polled, live)
        assertEquals(listOf("sub-1", "sub-2", "sub-3"), SubagentDisplay.topLevel(merged).map { it.id })
        assertEquals(listOf("sub-1", "sub-2", "sub-3"), SubagentDisplay.siblingsOf("sub-1", merged).map { it.id })
        assertEquals(listOf("sub-1", "sub-2", "sub-3"), SubagentDisplay.siblingsOf("sub-3", merged).map { it.id })
        assertEquals(listOf("sub-2a"), SubagentDisplay.siblingsOf("sub-2a", merged).map { it.id })
        assertEquals(listOf("sub-1"), SubagentDisplay.breadcrumbFor("sub-1", merged).map { it.id })
        assertEquals(listOf("sub-2", "sub-2a"), SubagentDisplay.breadcrumbFor("sub-2a", merged).map { it.id })
    }

    @Test
    fun decodesBatchIdAndScopesRunningTurnAndNestedTabs() {
        val decoded = KitJson.decodeFromString(
            SubagentSummary.serializer(),
            """{"id":"s1","parentId":"root","name":"Researcher","type":"Explore","status":"done","batchId":"b-42"}""",
        )
        assertEquals("b-42", decoded.batchId)
        val legacy = KitJson.decodeFromString(
            SubagentSummary.serializer(),
            """{"id":"s0","name":"Old","type":"Explore","status":"done"}""",
        )
        assertNull(legacy.batchId)

        val oldTurn = SubagentSummary(id = "old-1", parentId = "root", name = "Old Turn", status = SubagentSummary.Status.Done, batchId = "b-old")
        val oldNoBatch = SubagentSummary(id = "old-2", parentId = "root", name = "Old Solo", status = SubagentSummary.Status.Done, batchId = null)
        val curDone = SubagentSummary(id = "cur-1", parentId = "root", name = "Researcher", status = SubagentSummary.Status.Done, batchId = "b-cur")
        val curRunA = SubagentSummary(id = "cur-2", parentId = "root", name = "Auditor", status = SubagentSummary.Status.Running, batchId = "b-cur")
        val curRunB = SubagentSummary(id = "cur-3", parentId = "root", name = "Reviewer", status = SubagentSummary.Status.Running, batchId = "b-cur")
        val nestedA = SubagentSummary(id = "nest-1", parentId = "cur-2", name = "Nested A", status = SubagentSummary.Status.Done)
        val nestedB = SubagentSummary(id = "nest-2", parentId = "cur-2", name = "Nested B", status = SubagentSummary.Status.Running)
        val all = listOf(oldTurn, oldNoBatch, curDone, curRunA, curRunB, nestedA, nestedB)

        // Running scope: pins cur-2 + cur-3 (excludes old historical & already-done cur-1 & nested children).
        val runScope = SubagentSheetScope.Running(listOf("cur-2", "cur-3"))
        assertEquals(listOf("cur-2", "cur-3"), SubagentDisplay.scopedTabs("cur-2", all, runScope).map { it.id })

        // While reading, cur-2 finishes and a new top-level cur-4 starts running: cur-2 stays pinned, cur-4 merges in.
        val curNewRun = SubagentSummary(id = "cur-4", parentId = "root", name = "New Runner", status = SubagentSummary.Status.Running)
        val updatedAll = all.map { if (it.id == "cur-2") it.copy(status = SubagentSummary.Status.Done) else it } + curNewRun
        assertEquals(listOf("cur-2", "cur-3", "cur-4"), SubagentDisplay.scopedTabs("cur-2", updatedAll, runScope).map { it.id })

        // Turn scope: same RecordItem peers or same non-blank batchId only (never old-1 / old-2).
        val turnByBatch = SubagentDisplay.turnScope("cur-2", listOf("cur-2"), all)
        assertEquals(listOf("cur-1", "cur-2", "cur-3"), SubagentDisplay.scopedTabs("cur-2", all, turnByBatch).map { it.id })

        // Solo sub-agent without batchId shows ONLY itself, never pulling in earlier turns.
        val soloScope = SubagentDisplay.turnScope("old-2", listOf("old-2"), all)
        assertEquals(listOf("old-2"), SubagentDisplay.scopedTabs("old-2", all, soloScope).map { it.id })

        // Same RecordItem peers stay grouped even when daemon is older and batchId is null.
        val legacyPeers = listOf(
            SubagentSummary(id = "l1", name = "A", status = SubagentSummary.Status.Done),
            SubagentSummary(id = "l2", name = "B", status = SubagentSummary.Status.Done),
            SubagentSummary(id = "l3", name = "Earlier", status = SubagentSummary.Status.Done),
        )
        val legacyTurn = SubagentDisplay.turnScope("l1", listOf("l1", "l2"), legacyPeers)
        assertEquals(listOf("l1", "l2"), SubagentDisplay.scopedTabs("l1", legacyPeers, legacyTurn).map { it.id })

        // Drilling into a nested child shows that parent's direct children + breadcrumb, regardless of top-level scope.
        assertEquals(listOf("nest-1", "nest-2"), SubagentDisplay.scopedTabs("nest-1", all, runScope).map { it.id })
        assertEquals(listOf("nest-1", "nest-2"), SubagentDisplay.scopedTabs("nest-1", all, turnByBatch).map { it.id })
        assertEquals(listOf("cur-2", "nest-1"), SubagentDisplay.breadcrumbFor("nest-1", all).map { it.id })
    }

    @Test
    fun formatsDurationsAndMetaLine() {
        assertEquals("18s", SubagentDisplay.formatDuration(18))
        assertEquals("2m", SubagentDisplay.formatDuration(120))
        assertEquals("2m 5s", SubagentDisplay.formatDuration(125))
        val s = SubagentSummary(
            id = "s1",
            name = "Auditor",
            type = "code-reviewer",
            status = SubagentSummary.Status.Running,
            startedAt = 10_000,
            steps = 6,
            model = "claude-opus-5-5",
            activity = TerminalActivity(tool = "Read", target = "auth.ts"),
        )
        assertEquals("Claude Code · Opus 5.5 · 6 steps · 24s", SubagentDisplay.metaLine(s, "claude-code", now = 34_000))
    }
}
