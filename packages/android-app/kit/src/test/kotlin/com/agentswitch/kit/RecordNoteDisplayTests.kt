package com.agentswitch.kit

import com.agentswitch.kit.api.RecordItem
import com.agentswitch.kit.feed.RecordNoteDisplay
import com.agentswitch.kit.feed.RecordNoteKind
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue

class RecordNoteDisplayTests {
    @Test
    fun classifiesLifecycleNotesWithoutMisclassifyingAsErrors() {
        val compacted = assertIs<RecordNoteKind.Lifecycle>(RecordNoteDisplay.classify("Compacted · 899k → 15k"))
        assertEquals(RecordNoteKind.Lifecycle.Kind.Compacted, compacted.kind)
        assertEquals("Compacted · 899k → 15k", compacted.text)

        val interrupted = assertIs<RecordNoteKind.Lifecycle>(RecordNoteDisplay.classify("Interrupted"))
        assertEquals(RecordNoteKind.Lifecycle.Kind.Interrupted, interrupted.kind)

        val daybreak = assertIs<RecordNoteKind.Lifecycle>(RecordNoteDisplay.classify("Daybreak off. Applies to new turns."))
        assertEquals(RecordNoteKind.Lifecycle.Kind.Notice, daybreak.kind)
        assertEquals("Daybreak off. Applies to new turns.", daybreak.text)

        // Plain mention of "error" without leading `Error:` stays a regular notice.
        assertIs<RecordNoteKind.Lifecycle>(RecordNoteDisplay.classify("No error found in screen notice"))
    }

    @Test
    fun classifiesAllFiveErrorCategoriesAndPriorities() {
        // 1. Auth (401 / 403 / invalid_api_key)
        val auth401 = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("API Error: 401 {\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}"),
        )
        assertEquals(RecordNoteKind.TurnError.Category.Auth, auth401.category)
        assertEquals(RecordNoteKind.TurnError.Tone.Failed, auth401.tone)
        assertEquals("Authentication Failed", auth401.title)
        assertEquals("401", auth401.code)
        assertFalse(auth401.retryable)

        val auth403 = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: 403 PERMISSION_DENIED: expired token"),
        )
        assertEquals(RecordNoteKind.TurnError.Category.Auth, auth403.category)
        assertEquals("403", auth403.code)
        assertFalse(auth403.retryable)

        // 2. Context Limit (413 / prompt is too long / context_length_exceeded)
        val ctx = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: 400 prompt is too long: 215000 tokens > 200000 maximum"),
        )
        assertEquals(RecordNoteKind.TurnError.Category.ContextLimit, ctx.category)
        assertEquals(RecordNoteKind.TurnError.Tone.Failed, ctx.tone)
        assertEquals("Context Limit", ctx.title)
        assertEquals("400", ctx.code)
        assertFalse(ctx.retryable)

        val ctx413 = assertIs<RecordNoteKind.TurnError>(RecordNoteDisplay.classify("Error: 413 Request Entity Too Large"))
        assertEquals(RecordNoteKind.TurnError.Category.ContextLimit, ctx413.category)
        assertEquals("413", ctx413.code)

        // 3. Rate Limit / Overloaded (429 / 529, amber Waiting tone, reset hint)
        val rl = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: 429 RESOURCE_EXHAUSTED: You have exceeded your quota. Resets in 4m 18s."),
        )
        assertEquals(RecordNoteKind.TurnError.Category.RateLimit, rl.category)
        assertEquals(RecordNoteKind.TurnError.Tone.Waiting, rl.tone)
        assertEquals("Rate Limit", rl.title)
        assertEquals("429", rl.code)
        assertEquals("Resets in 4m 18s", rl.resetHint)
        assertTrue(rl.summary.contains("Resets in 4m 18s"))
        assertTrue(rl.retryable)

        val tryAgain = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: rate_limit_exceeded, try again in 30s"),
        )
        assertEquals(RecordNoteKind.TurnError.Category.RateLimit, tryAgain.category)
        assertEquals("Resets in 30s", tryAgain.resetHint)

        val overloaded = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("API Error: 529 Overloaded"),
        )
        assertEquals(RecordNoteKind.TurnError.Category.RateLimit, overloaded.category)
        assertEquals(RecordNoteKind.TurnError.Tone.Waiting, overloaded.tone)
        assertEquals("Model Overloaded", overloaded.title)
        assertEquals("529", overloaded.code)
        assertTrue(overloaded.retryable)

        // 4. Gateway / Network (502 / 503 / 504 / transport errors)
        val agy502 = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify(
                "Error: rpc error: code = Unknown desc = HTTP 502 Bad Gateway: upstream connect error or disconnect/reset before headers. reset reason: connection termination",
            ),
        )
        assertEquals(RecordNoteKind.TurnError.Category.Network, agy502.category)
        assertEquals(RecordNoteKind.TurnError.Tone.Failed, agy502.tone)
        assertEquals("Bad Gateway", agy502.title)
        assertEquals("502", agy502.code)
        assertTrue(agy502.retryable)
        assertTrue(agy502.raw.startsWith("Error: rpc error:"))

        val gw504 = assertIs<RecordNoteKind.TurnError>(RecordNoteDisplay.classify("Error: 504 Gateway Timeout"))
        assertEquals("Gateway Timeout", gw504.title)
        assertEquals("504", gw504.code)

        val svc503 = assertIs<RecordNoteKind.TurnError>(RecordNoteDisplay.classify("Error: 503 Service Unavailable"))
        assertEquals("Service Unavailable", svc503.title)

        val eof = assertIs<RecordNoteKind.TurnError>(RecordNoteDisplay.classify("Error: unexpected EOF while reading stream"))
        assertEquals(RecordNoteKind.TurnError.Category.Network, eof.category)
        assertEquals("Connection Error", eof.title)

        // 5. Generic Turn Error + Chinese fallback + long truncation
        val cnFallback = assertIs<RecordNoteKind.TurnError>(RecordNoteDisplay.classify("Error: 这一轮出错结束"))
        assertEquals(RecordNoteKind.TurnError.Category.Generic, cnFallback.category)
        assertEquals("Turn Failed", cnFallback.title)
        assertEquals("The turn ended with an unexpected error.", cnFallback.summary)
        assertNull(cnFallback.code)
        assertTrue(cnFallback.retryable)

        val rpcGeneric = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: rpc error: code = Internal desc = model tool schema mismatch"),
        )
        assertEquals(RecordNoteKind.TurnError.Category.Generic, rpcGeneric.category)
        assertEquals("model tool schema mismatch", rpcGeneric.summary)

        val longErr = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: " + "x".repeat(200)),
        )
        assertTrue(longErr.summary.length <= 140)
        assertTrue(longErr.summary.endsWith("…"))
    }

    @Test
    fun statusCodeBoundaryAvoidsFalsePositivesLike500msOr4000() {
        val timing = assertIs<RecordNoteKind.TurnError>(
            RecordNoteDisplay.classify("Error: step took 500ms and returned 4000 bytes on v401x"),
        )
        assertNull(timing.code, "500ms, 4000, and v401x must not match HTTP status codes")
        assertEquals(RecordNoteKind.TurnError.Category.Generic, timing.category)
    }

    @Test
    fun validTimestampGuardRejectsZeroAndOldEpochs() {
        assertFalse(RecordNoteDisplay.hasValidTimestamp(0L))
        assertFalse(RecordNoteDisplay.hasValidTimestamp(1_000_000_000_000L))
        assertTrue(RecordNoteDisplay.hasValidTimestamp(1_791_341_000_000L))
    }

    @Test
    fun latestUnrecoveredErrorIdDetectsActiveVsRecoveredAndConsecutiveErrors() {
        fun user(id: String) = RecordItem(id = id, kind = RecordItem.Kind.User, text = "hi")
        fun work(id: String) = RecordItem(id = id, kind = RecordItem.Kind.Work)
        fun answer(id: String) = RecordItem(id = id, kind = RecordItem.Kind.Answer, text = "ok")
        fun err(id: String) = RecordItem(id = id, kind = RecordItem.Kind.Note, text = "Error: 502 Bad Gateway")
        fun note(id: String, t: String) = RecordItem(id = id, kind = RecordItem.Kind.Note, text = t)

        // Empty or only non-error notes -> null.
        assertNull(RecordNoteDisplay.latestUnrecoveredErrorId(emptyList()))
        assertNull(RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), note("2", "Compacted · 100k → 12k"))))

        // Trailing active error -> returns its ID.
        assertEquals("e1", RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), work("2"), err("e1"))))

        // Recovered after .user, .answer, or .work -> null.
        assertNull(RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), err("e1"), user("2"))))
        assertNull(RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), err("e1"), answer("2"))))
        assertNull(RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), err("e1"), work("2"))))

        // Multiple consecutive trailing errors -> returns ONLY the last one.
        assertEquals(
            "e2",
            RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), err("e0"), answer("2"), user("3"), err("e1"), err("e2"))),
        )

        // Non-error note after trailing error does NOT mark the error recovered, and is not itself returned.
        assertEquals(
            "e1",
            RecordNoteDisplay.latestUnrecoveredErrorId(listOf(user("1"), err("e1"), note("n1", "Interrupted"))),
        )
    }
}
