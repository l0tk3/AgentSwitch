package com.agentswitch.android.terminals

import com.agentswitch.kit.api.APIEndpoint
import com.agentswitch.kit.api.AgentSwitchAPI
import com.agentswitch.kit.api.EndpointKind
import com.agentswitch.kit.api.FixedEndpoint
import com.agentswitch.kit.api.HTTPRequest
import com.agentswitch.kit.api.HTTPResponse
import com.agentswitch.kit.api.HTTPTransport
import com.agentswitch.kit.api.subagentRecord
import com.agentswitch.kit.storage.ReadCoalescer
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** Verifies ETag / `304 Not Modified` polling, session-switch reset (#6312), and `earlier()` race protection (#8141/#8147). */
class SessionRecordModelTest {
    @Test
    fun refreshSendsIfNoneMatchHandles304AndResetsOnFollow(): Unit = runBlocking {
        val headers = mutableListOf<Map<String, String>>()
        var version = 1
        val transport = object : HTTPTransport {
            override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> {
                headers += request.headers
                val etag = "\"v$version\""
                if (request.headers["If-None-Match"] == etag) {
                    return ByteArray(0) to HTTPResponse(304, mapOf("ETag" to etag))
                }
                val body = """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":$version,"active":true},"items":[{"id":"$version","type":"answer","ts":$version,"text":"reply $version"}],"more":false,"cursor":0,"rev":"r$version"}"""
                return body.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to etag))
            }

            override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("unused")
        }
        val api = AgentSwitchAPI(
            endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)),
            transport = transport,
            token = "fake",
        )
        val model = SessionRecordModel()
        model.follow("codex", "s1")

        // First read: 200 OK with ETag "v1"
        assertTrue(model.refresh(api))
        assertTrue(model.loaded)
        assertEquals(listOf("reply 1"), model.items.map { it.text })
        assertNull(headers[0]["If-None-Match"])

        // Second poll: sends If-None-Match "v1", gets 304 -> returns false and keeps items
        assertFalse(model.refresh(api))
        assertEquals("\"v1\"", headers[1]["If-None-Match"])
        assertEquals(listOf("reply 1"), model.items.map { it.text })

        // New record version: gets 200 OK with ETag "v2" -> returns true and updates items
        version = 2
        assertTrue(model.refresh(api))
        assertEquals("\"v1\"", headers[2]["If-None-Match"])
        assertEquals(listOf("reply 2"), model.items.map { it.text })

        // Switching sessions clears ETag so the new session starts fresh
        model.follow("codex", "s2")
        assertTrue(model.refresh(api))
        assertNull(headers[3]["If-None-Match"])
    }

    @Test
    fun lateEarlierDiscardedAfterTailRewindReplaceAndReverseOrderStillWorks(): Unit = runBlocking {
        // 1) Race order (#8141): 200 items -> tail [140..199] -> earlier(before=140) in flight ->
        //    rewind tail [0..19] arrives FIRST -> late earlier [60..139] arrives SECOND -> discarded, more=false!
        val earlierStarted = CompletableDeferred<Unit>()
        val earlierRelease = CompletableDeferred<Unit>()
        var tailJson = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r1")
        var tailEtag = "\"r1\""
        val earlierJson = recordJson(sessionId = "s1", range = 60..139, cursor = 60, more = true, rev = "r1")

        val raceApi = makeApi { request ->
            if ("before=140" in request.url) {
                earlierStarted.complete(Unit)
                earlierRelease.await()
                earlierJson.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                tailJson.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to tailEtag))
            }
        }

        val raceModel = SessionRecordModel()
        raceModel.follow("codex", "s1")
        assertTrue(raceModel.refresh(raceApi))
        assertEquals(60, raceModel.items.size)
        assertEquals("140", raceModel.items.first().id)
        assertEquals("199", raceModel.items.last().id)
        assertTrue(raceModel.more)

        val earlierJob = launch(start = CoroutineStart.UNDISPATCHED) { raceModel.earlier(raceApi) }
        earlierStarted.await()
        assertTrue(raceModel.loadingEarlier)

        // Rewind to 20 items [0..19] arrives before earlier() completes.
        tailJson = recordJson(sessionId = "s1", range = 0..19, cursor = 0, more = false, rev = "r2")
        tailEtag = "\"r2\""
        assertTrue(raceModel.refresh(raceApi))
        assertEquals(20, raceModel.items.size)
        assertEquals("0", raceModel.items.first().id)
        assertEquals("19", raceModel.items.last().id)
        assertFalse(raceModel.more)
        assertFalse(raceModel.loadingEarlier)

        // Release stale earlier(before=140) -> MUST be discarded, no resurrected items, more stays false!
        earlierRelease.complete(Unit)
        earlierJob.join()
        assertEquals(20, raceModel.items.size)
        assertEquals("0", raceModel.items.first().id)
        assertEquals("19", raceModel.items.last().id)
        assertFalse(raceModel.more)
        assertFalse(raceModel.loadingEarlier)
        assertNull(raceModel.error)

        // 2) Reverse order normal control: earlier(before=140) returns FIRST, then rewind tail [0..19] arrives SECOND.
        var ctrlTailJson = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r1")
        var ctrlTailEtag = "\"r1\""
        val ctrlApi = makeApi { request ->
            if ("before=140" in request.url) {
                earlierJson.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                ctrlTailJson.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to ctrlTailEtag))
            }
        }
        val ctrlModel = SessionRecordModel()
        ctrlModel.follow("codex", "s1")
        assertTrue(ctrlModel.refresh(ctrlApi))
        ctrlModel.earlier(ctrlApi)
        assertEquals(140, ctrlModel.items.size)
        assertEquals("60", ctrlModel.items.first().id)
        assertEquals("199", ctrlModel.items.last().id)
        assertTrue(ctrlModel.more)
        assertFalse(ctrlModel.loadingEarlier)

        ctrlTailJson = recordJson(sessionId = "s1", range = 0..19, cursor = 0, more = false, rev = "r2")
        ctrlTailEtag = "\"r2\""
        assertTrue(ctrlModel.refresh(ctrlApi))
        assertEquals(20, ctrlModel.items.size)
        assertEquals("0", ctrlModel.items.first().id)
        assertEquals("19", ctrlModel.items.last().id)
        assertFalse(ctrlModel.more)
        assertFalse(ctrlModel.loadingEarlier)
    }

    @Test
    fun staleEarlierErrorSessionSwitchSameCursorReplaceAndNormalTailMerge(): Unit = runBlocking {
        // 1) Normal non-replacement tail merge (140..199 -> 141..200) while earlier(before=140) is in flight MUST still succeed!
        val mergeStarted = CompletableDeferred<Unit>()
        val mergeRelease = CompletableDeferred<Unit>()
        var mergeTail = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r1")
        var mergeEtag = "\"r1\""
        val mergeApi = makeApi { request ->
            if ("before=140" in request.url) {
                mergeStarted.complete(Unit)
                mergeRelease.await()
                recordJson(sessionId = "s1", range = 60..139, cursor = 60, more = true, rev = "r1").toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                mergeTail.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to mergeEtag))
            }
        }
        val mergeModel = SessionRecordModel()
        mergeModel.follow("codex", "s1")
        assertTrue(mergeModel.refresh(mergeApi))
        val mergeJob = launch(start = CoroutineStart.UNDISPATCHED) { mergeModel.earlier(mergeApi) }
        mergeStarted.await()

        mergeTail = recordJson(sessionId = "s1", range = 141..200, cursor = 141, more = true, rev = "r2")
        mergeEtag = "\"r2\""
        assertTrue(mergeModel.refresh(mergeApi))
        assertEquals(61, mergeModel.items.size)
        assertEquals("140", mergeModel.items.first().id)
        assertEquals("200", mergeModel.items.last().id)

        mergeRelease.complete(Unit)
        mergeJob.join()
        assertEquals(141, mergeModel.items.size)
        assertEquals("60", mergeModel.items.first().id)
        assertEquals("200", mergeModel.items.last().id)
        assertTrue(mergeModel.more)
        assertFalse(mergeModel.loadingEarlier)

        // 2) Stale earlier() throwing AFTER tail rewind MUST NOT pollute error or clobber loadingEarlier!
        val errStarted = CompletableDeferred<Unit>()
        val errRelease = CompletableDeferred<Unit>()
        var errTail = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r1")
        val errApi = makeApi { request ->
            if ("before=140" in request.url) {
                errStarted.complete(Unit)
                errRelease.await()
                error("stale network error")
            } else {
                errTail.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            }
        }
        val errModel = SessionRecordModel()
        errModel.follow("codex", "s1")
        assertTrue(errModel.refresh(errApi))
        val errJob = launch(start = CoroutineStart.UNDISPATCHED) { errModel.earlier(errApi) }
        errStarted.await()
        errTail = recordJson(sessionId = "s1", range = 0..19, cursor = 0, more = false, rev = "r2")
        assertTrue(errModel.refresh(errApi))
        errRelease.complete(Unit)
        errJob.join()
        assertNull(errModel.error)
        assertFalse(errModel.loadingEarlier)
        assertEquals(20, errModel.items.size)

        // 3) Same-cursor full replacement on coarse items (offset == null): pageEpoch still discards late earlier()!
        val coarseStarted = CompletableDeferred<Unit>()
        val coarseRelease = CompletableDeferred<Unit>()
        var coarseTail = """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[{"id":"m1","type":"answer","ts":1,"text":"old"}],"more":true,"cursor":10,"rev":"c1"}"""
        val coarseApi = makeApi { request ->
            if ("before=10" in request.url) {
                coarseStarted.complete(Unit)
                coarseRelease.await()
                """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[{"id":"m0","type":"answer","ts":0,"text":"stale earlier"}],"more":true,"cursor":5,"rev":"c1"}""".toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                coarseTail.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            }
        }
        val coarseModel = SessionRecordModel()
        coarseModel.follow("codex", "s1")
        assertTrue(coarseModel.refresh(coarseApi))
        val coarseJob = launch(start = CoroutineStart.UNDISPATCHED) { coarseModel.earlier(coarseApi) }
        coarseStarted.await()
        coarseTail = """{"session":{"harness":"codex","id":"s1","cwd":"/w","title":"t","lastText":"","updatedAt":2,"active":true},"items":[{"id":"m2","type":"answer","ts":2,"text":"replaced"}],"more":false,"cursor":10,"rev":"c2"}"""
        assertTrue(coarseModel.refresh(coarseApi))
        coarseRelease.complete(Unit)
        coarseJob.join()
        assertEquals(listOf("m2"), coarseModel.items.map { it.id })
        assertFalse(coarseModel.more)
        assertFalse(coarseModel.loadingEarlier)

        // 4) Session switch while old earlier() is in flight does NOT clobber the new session's in-flight loadingEarlier!
        val s1EarlierStarted = CompletableDeferred<Unit>()
        val s1EarlierRelease = CompletableDeferred<Unit>()
        val s2EarlierStarted = CompletableDeferred<Unit>()
        val s2EarlierRelease = CompletableDeferred<Unit>()
        val switchApi = makeApi { request ->
            when {
                "/s1/record" in request.url && "before=" in request.url -> {
                    s1EarlierStarted.complete(Unit)
                    s1EarlierRelease.await()
                    recordJson("s1", 60..139, cursor = 60, more = true, rev = "s1").toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
                }
                "/s1/record" in request.url -> {
                    recordJson("s1", 140..199, cursor = 140, more = true, rev = "s1").toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
                }
                "/s2/record" in request.url && "before=" in request.url -> {
                    s2EarlierStarted.complete(Unit)
                    s2EarlierRelease.await()
                    recordJson("s2", 10..49, cursor = 10, more = false, rev = "s2").toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
                }
                else -> {
                    recordJson("s2", 50..99, cursor = 50, more = true, rev = "s2").toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json"))
                }
            }
        }
        val switchModel = SessionRecordModel()
        switchModel.follow("codex", "s1")
        assertTrue(switchModel.refresh(switchApi))
        val s1Job = launch(start = CoroutineStart.UNDISPATCHED) { switchModel.earlier(switchApi) }
        s1EarlierStarted.await()

        switchModel.follow("codex", "s2")
        assertFalse(switchModel.loadingEarlier)
        assertTrue(switchModel.refresh(switchApi))
        val s2Job = launch(start = CoroutineStart.UNDISPATCHED) { switchModel.earlier(switchApi) }
        s2EarlierStarted.await()
        assertTrue(switchModel.loadingEarlier)

        // Old s1 earlier finishes while s2 earlier is still in flight -> must NOT clear s2's loadingEarlier or pollute items!
        s1EarlierRelease.complete(Unit)
        s1Job.join()
        assertTrue(switchModel.loadingEarlier)
        assertEquals(50, switchModel.items.size)
        assertEquals("50", switchModel.items.first().id)

        s2EarlierRelease.complete(Unit)
        s2Job.join()
        assertFalse(switchModel.loadingEarlier)
        assertEquals(90, switchModel.items.size)
        assertEquals("10", switchModel.items.first().id)
        assertEquals("99", switchModel.items.last().id)
        assertFalse(switchModel.more)
    }

    @Test
    fun sameSessionCursorReturnsToOriginalValueProtectsNewEarlierOnOldSuccessAndError(): Unit = runBlocking {
        // #8156 exact sequence (tested for BOTH old-request-succeeds AND old-request-errors!):
        // old earlier(C=140) suspended -> tail full-replaces to 20 items [0..19] -> session continues writing so cursor
        // returns to C=140 -> new earlier(C=140) suspended -> old earlier(C=140) finishes (success or error) ->
        // MUST NOT modify items/more/cursor/error or clear new earlier's loadingEarlier -> new earlier returns and merges ONCE!
        for (oldFails in listOf(false, true)) {
            val oldStarted = CompletableDeferred<Unit>()
            val oldRelease = CompletableDeferred<Unit>()
            val newStarted = CompletableDeferred<Unit>()
            val newRelease = CompletableDeferred<Unit>()
            var earlierCallCount = 0
            var tailJson = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r1")
            var tailEtag = "\"r1\""

            val api = makeApi(withCoalescer = true) { request ->
                if ("before=140" in request.url) {
                    val call = ++earlierCallCount
                    if (call == 1) {
                        oldStarted.complete(Unit)
                        oldRelease.await()
                        if (oldFails) {
                            error("stale earlier network failure")
                        }
                        recordJson(sessionId = "s1", range = 60..139, cursor = 60, more = true, rev = "old", prefix = "stale-").toByteArray() to
                            HTTPResponse(200, mapOf("Content-Type" to "application/json"))
                    } else {
                        newStarted.complete(Unit)
                        newRelease.await()
                        recordJson(sessionId = "s1", range = 60..139, cursor = 60, more = false, rev = "new", prefix = "fresh-").toByteArray() to
                            HTTPResponse(200, mapOf("Content-Type" to "application/json"))
                    }
                } else {
                    tailJson.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to tailEtag))
                }
            }

            val model = SessionRecordModel()
            model.follow("codex", "s1")
            assertTrue(model.refresh(api))
            assertEquals(60, model.items.size)

            // 1) Old earlier(C=140) starts and suspends
            val oldJob = launch(start = CoroutineStart.UNDISPATCHED) { model.earlier(api) }
            oldStarted.await()
            assertTrue(model.loadingEarlier)

            // 2) Tail full-replaces to 20 items [0..19]
            tailJson = recordJson(sessionId = "s1", range = 0..19, cursor = 0, more = false, rev = "r2")
            tailEtag = "\"r2\""
            assertTrue(model.refresh(api))
            assertEquals(20, model.items.size)
            assertFalse(model.more)
            assertFalse(model.loadingEarlier)

            // 3) Session continues writing so tail returns to cursor C=140 ([140..199], more=true)
            tailJson = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r3", prefix = "v3-")
            tailEtag = "\"r3\""
            assertTrue(model.refresh(api))
            assertEquals(60, model.items.size)
            assertTrue(model.more)
            assertFalse(model.loadingEarlier)

            // 4) New earlier(C=140) starts and suspends
            val newJob = launch(start = CoroutineStart.UNDISPATCHED) { model.earlier(api) }
            newStarted.await()
            assertTrue(model.loadingEarlier)

            // 5) Old earlier(C=140) returns (success or error) -> MUST NOT touch items/more/error or clear loadingEarlier!
            oldRelease.complete(Unit)
            oldJob.join()
            assertTrue(model.loadingEarlier, "old earlier(C) must NOT clear new earlier(C)'s loadingEarlier (oldFails=$oldFails)")
            assertNull(model.error, "old earlier(C) must NOT write error (oldFails=$oldFails)")
            assertEquals(60, model.items.size)
            assertEquals("v3-140", model.items.first().text)
            assertTrue(model.more)

            // 6) New earlier(C=140) returns -> merges ONCE cleanly with fresh items and clears loadingEarlier!
            newRelease.complete(Unit)
            newJob.join()
            assertEquals(2, earlierCallCount, "ReadCoalescer MUST NOT coalesce before!=null earlier() calls (#8172/#8179)")
            assertFalse(model.loadingEarlier)
            assertNull(model.error)
            assertEquals(140, model.items.size)
            assertEquals("fresh-60", model.items.first().text)
            assertEquals("v3-199", model.items.last().text)
            assertFalse(model.more)
        }

        // Verify subagentRecord(..., before != null) also bypasses ReadCoalescer (#8179 ①)!
        val subOldStarted = CompletableDeferred<Unit>()
        val subOldRelease = CompletableDeferred<Unit>()
        val subNewStarted = CompletableDeferred<Unit>()
        val subNewRelease = CompletableDeferred<Unit>()
        var subEarlierCalls = 0
        val subApi = makeApi(withCoalescer = true) { _ ->
            val call = ++subEarlierCalls
            if (call == 1) {
                subOldStarted.complete(Unit)
                subOldRelease.await()
                recordJson("s1", 60..139, cursor = 60, more = true, rev = "old", prefix = "stale-").toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                subNewStarted.complete(Unit)
                subNewRelease.await()
                recordJson("s1", 60..139, cursor = 60, more = false, rev = "new", prefix = "fresh-").toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            }
        }
        val subJob1 = launch(start = CoroutineStart.UNDISPATCHED) { subApi.subagentRecord("codex", "s1", "sub-1", limit = 80, before = 140) }
        subOldStarted.await()
        var subResult2: com.agentswitch.kit.api.SubagentRecord? = null
        val subJob2 = launch(start = CoroutineStart.UNDISPATCHED) { subResult2 = subApi.subagentRecord("codex", "s1", "sub-1", limit = 80, before = 140) }
        subNewStarted.await()
        subOldRelease.complete(Unit)
        subNewRelease.complete(Unit)
        subJob1.join()
        subJob2.join()
        assertEquals(2, subEarlierCalls, "subagentRecord(before!=null) must not share in-flight ReadCoalescer result")
        assertEquals("fresh-60", subResult2?.record?.items?.first()?.text)

        // SubagentSheet mergeSubagentRecordWithReplaced parity (#8154 ②, #8179 ②):
        // replaced=false on in-place tail update (same head id/at/cursor/more) & growth, replaced=true on rewind or head rewrite!
        val summary = com.agentswitch.kit.api.SessionSummary(harness = "codex", sessionId = "s1", cwd = "/w", title = "t", lastText = "", updatedAt = 1, active = true)
        fun subRec(range: IntRange, cursor: Long, more: Boolean, tsShift: Long = 0L, textPrefix: String = "sub-") = com.agentswitch.kit.api.SubagentRecord(
            subagent = null,
            record = com.agentswitch.kit.api.SessionRecord(
                session = summary,
                items = range.map { com.agentswitch.kit.api.RecordItem(id = "$it", kind = com.agentswitch.kit.api.RecordItem.Kind.Answer, at = it.toLong() + tsShift, text = "$textPrefix$it") },
                more = more,
                cursor = cursor,
                rev = "r",
            ),
        )
        val initial = subRec(140..199, cursor = 140, more = true)
        val (mergedInPlace, replacedInPlace) = mergeSubagentRecordWithReplaced(initial, subRec(140..199, cursor = 140, more = true, textPrefix = "updated-"))
        assertFalse(replacedInPlace, "in-place tail update with same head id/at/cursor/more must not trigger full replacement")
        assertEquals("updated-199", mergedInPlace.record.items.last().text)

        val (_, replacedHeadAtChanged) = mergeSubagentRecordWithReplaced(initial, subRec(140..199, cursor = 140, more = true, tsShift = 500L))
        assertTrue(replacedHeadAtChanged, "same offset with changed head timestamp must still trigger full replacement")

        val (mergedGrowth, replacedGrowth) = mergeSubagentRecordWithReplaced(initial, subRec(141..200, cursor = 141, more = true))
        assertFalse(replacedGrowth)
        assertEquals(61, mergedGrowth.record.items.size)
        assertEquals(140L, mergedGrowth.record.cursor)

        val (mergedRewind, replacedRewind) = mergeSubagentRecordWithReplaced(mergedGrowth, subRec(0..19, cursor = 0, more = false))
        assertTrue(replacedRewind)
        assertEquals(20, mergedRewind.record.items.size)
        assertEquals(0L, mergedRewind.record.cursor)
        assertFalse(mergedRewind.record.more)
    }

    @Test
    fun firstEarlierSurvivesInPlaceTailUpdateWhileHeadRewriteStillDiscardsStale(): Unit = runBlocking {
        // 1) Active session updates last item in place ([140..199] -> [140..199'], same head id/at/cursor/more) while first earlier(140) is in flight (#8168/#8179):
        val started = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        var tailJson = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r1")
        var tailEtag = "\"r1\""
        val api = makeApi(withCoalescer = true) { request ->
            if ("before=140" in request.url) {
                started.complete(Unit)
                release.await()
                recordJson(sessionId = "s1", range = 60..139, cursor = 60, more = true, rev = "r1").toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                tailJson.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to tailEtag))
            }
        }
        val model = SessionRecordModel()
        model.follow("codex", "s1")
        assertTrue(model.refresh(api))
        val job = launch(start = CoroutineStart.UNDISPATCHED) { model.earlier(api) }
        started.await()
        assertTrue(model.loadingEarlier)

        // Tail refreshes in place (item 199 text updated, same start anchor id="140", at=141, cursor=140, more=true)
        tailJson = recordJson(sessionId = "s1", range = 140..199, cursor = 140, more = true, rev = "r2", prefix = "updated-")
        tailEtag = "\"r2\""
        assertTrue(model.refresh(api))
        assertTrue(model.loadingEarlier, "in-place tail update must NOT clear loadingEarlier")
        assertEquals("updated-199", model.items.last().text)

        release.complete(Unit)
        job.join()
        assertFalse(model.loadingEarlier)
        assertEquals(140, model.items.size)
        assertEquals("60", model.items.first().id)
        assertEquals("updated-199", model.items.last().text)
        assertTrue(model.more)

        // 2) Contrast: head item timestamp changed at same offset 140 -> treated as rewrite (full replacement), stale earlier(140) discarded!
        val rwStarted = CompletableDeferred<Unit>()
        val rwRelease = CompletableDeferred<Unit>()
        var rwTail = recordJson(sessionId = "s2", range = 140..199, cursor = 140, more = true, rev = "r1", tsShift = 0L)
        var rwEtag = "\"r1\""
        val rwApi = makeApi(withCoalescer = true) { request ->
            if ("before=140" in request.url) {
                rwStarted.complete(Unit)
                rwRelease.await()
                recordJson(sessionId = "s2", range = 60..139, cursor = 60, more = true, rev = "r1").toByteArray() to
                    HTTPResponse(200, mapOf("Content-Type" to "application/json"))
            } else {
                rwTail.toByteArray() to HTTPResponse(200, mapOf("Content-Type" to "application/json", "ETag" to rwEtag))
            }
        }
        val rwModel = SessionRecordModel()
        rwModel.follow("codex", "s2")
        assertTrue(rwModel.refresh(rwApi))
        val rwJob = launch(start = CoroutineStart.UNDISPATCHED) { rwModel.earlier(rwApi) }
        rwStarted.await()

        rwTail = recordJson(sessionId = "s2", range = 140..199, cursor = 140, more = true, rev = "r2", tsShift = 9999L, prefix = "rewritten-")
        rwEtag = "\"r2\""
        assertTrue(rwModel.refresh(rwApi))
        assertFalse(rwModel.loadingEarlier)

        rwRelease.complete(Unit)
        rwJob.join()
        assertEquals(60, rwModel.items.size)
        assertEquals("rewritten-140", rwModel.items.first().text)
        assertFalse(rwModel.loadingEarlier)
    }

    private fun makeApi(
        withCoalescer: Boolean = false,
        handler: suspend (HTTPRequest) -> Pair<ByteArray, HTTPResponse>,
    ): AgentSwitchAPI =
        AgentSwitchAPI(
            endpoints = FixedEndpoint(APIEndpoint(host = "192.0.2.1", port = 4713, kind = EndpointKind.Lan)),
            transport = object : HTTPTransport {
                override suspend fun send(request: HTTPRequest): Pair<ByteArray, HTTPResponse> = handler(request)
                override suspend fun <T> stream(request: HTTPRequest, read: suspend (HTTPResponse, Flow<ByteArray>) -> T): T = error("unused")
            },
            token = "fake",
        ).also {
            if (withCoalescer) it.coalescer = ReadCoalescer()
        }

    private fun recordJson(
        sessionId: String,
        range: IntRange,
        cursor: Long,
        more: Boolean,
        rev: String,
        prefix: String = "item-",
        tsShift: Long = 0L,
    ): String {
        val items = range.joinToString(",") { idx ->
            """{"id":"$idx","type":"answer","ts":${idx + 1L + tsShift},"text":"$prefix$idx"}"""
        }
        return """{"session":{"harness":"codex","id":"$sessionId","cwd":"/w","title":"t","lastText":"","updatedAt":1,"active":true},"items":[$items],"more":$more,"cursor":$cursor,"rev":"$rev"}"""
    }
}
