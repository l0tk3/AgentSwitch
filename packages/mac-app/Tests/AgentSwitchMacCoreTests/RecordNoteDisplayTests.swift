import XCTest
@testable import AgentSwitchMacCore

/// Unit tests for `#5617` Simple View `.note` classification, recovery/historical detection, and epoch timestamp guard.
final class RecordNoteDisplayTests: XCTestCase {

    // MARK: - 1. Error Categories & Extraction

    func testClassifiesAgy502GrpcBadGatewayAsNetworkRetryable() {
        let raw = "Error: rpc error: code = Unknown desc = HTTP 502 Bad Gateway: upstream connect error or disconnect/reset before headers"
        guard case .error(let err) = RecordNoteDisplay.classify(raw) else {
            return XCTFail("Expected .error classification")
        }
        XCTAssertEqual(err.category, .network)
        XCTAssertEqual(err.tone, .failed)
        XCTAssertEqual(err.title, "Bad Gateway")
        XCTAssertEqual(err.statusCode, "502")
        XCTAssertNil(err.resetHint)
        XCTAssertTrue(err.retryable)
        XCTAssertEqual(err.summary, "Upstream model server dropped the connection. Usually temporary.")
        XCTAssertEqual(err.raw, raw)
    }

    func testClassifies429RateLimitWithResetHintAsWaitingAmber() {
        let raw = "API Error: 429 RESOURCE_EXHAUSTED: Quota exhausted for Gemini 4 Neon. Resets in 4m 18s."
        guard case .error(let err) = RecordNoteDisplay.classify(raw) else {
            return XCTFail("Expected .error classification")
        }
        XCTAssertEqual(err.category, .rateLimit)
        XCTAssertEqual(err.tone, .waiting)
        XCTAssertEqual(err.title, "Rate Limit")
        XCTAssertEqual(err.statusCode, "429")
        XCTAssertEqual(err.resetHint, "Resets in 4m 18s")
        XCTAssertTrue(err.retryable)
        XCTAssertEqual(err.summary, "Quota temporarily exhausted. Resets in 4m 18s or switch model.")
        XCTAssertEqual(err.raw, raw)
    }

    func testClassifies529AndOverloadedAsModelOverloadedWaiting() {
        let raw529 = "API Error: 529 overloaded_error: Overloaded"
        guard case .error(let err) = RecordNoteDisplay.classify(raw529) else {
            return XCTFail("Expected .error")
        }
        XCTAssertEqual(err.category, .rateLimit)
        XCTAssertEqual(err.tone, .waiting)
        XCTAssertEqual(err.title, "Model Overloaded")
        XCTAssertEqual(err.statusCode, "529")
        XCTAssertTrue(err.retryable)
        XCTAssertEqual(err.summary, "Model service is temporarily overloaded. Retry in a moment or switch model.")

        // Try again hint variant without status code
        let rawHint = "Error: rate_limit_exceeded — try again in 30s"
        guard case .error(let err2) = RecordNoteDisplay.classify(rawHint) else {
            return XCTFail("Expected .error")
        }
        XCTAssertEqual(err2.category, .rateLimit)
        XCTAssertEqual(err2.tone, .waiting)
        XCTAssertEqual(err2.title, "Rate Limit")
        XCTAssertNil(err2.statusCode)
        XCTAssertEqual(err2.resetHint, "Resets in 30s")
        XCTAssertEqual(err2.summary, "Quota temporarily exhausted. Resets in 30s or switch model.")
    }

    func testClassifies401And403AndAuthKeywordsAsNonRetryableAuth() {
        for raw in [
            "API Error: 401 {\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}",
            "Error: 403 PERMISSION_DENIED: expired token",
            "error: Unauthorized access to workspace",
        ] {
            guard case .error(let err) = RecordNoteDisplay.classify(raw) else {
                return XCTFail("Expected auth error for \(raw)")
            }
            XCTAssertEqual(err.category, .auth, raw)
            XCTAssertEqual(err.tone, .failed, raw)
            XCTAssertEqual(err.title, "Authentication Failed", raw)
            XCTAssertFalse(err.retryable, raw)
            XCTAssertEqual(err.summary, "API key or session credentials were rejected. Check your Profile or sign in again in Raw Terminal.")
        }
    }

    func testClassifies413AndContextLimitAsNonRetryable() {
        for raw in [
            "API Error: 413 Request Too Large",
            "Error: 400 context_length_exceeded: prompt is too long (210000 tokens > 200000 maximum context)",
        ] {
            guard case .error(let err) = RecordNoteDisplay.classify(raw) else {
                return XCTFail("Expected contextLimit error for \(raw)")
            }
            XCTAssertEqual(err.category, .contextLimit, raw)
            XCTAssertEqual(err.tone, .failed, raw)
            XCTAssertEqual(err.title, "Context Limit", raw)
            XCTAssertFalse(err.retryable, raw)
            XCTAssertEqual(err.summary, "Prompt exceeded the model's context window. Send /compact or start a new session.")
        }
    }

    func testClassifiesNetworkSubtitlesAndEOFBoundary() {
        guard case .error(let gwTimeout) = RecordNoteDisplay.classify("Error: 504 Gateway Timeout") else {
            return XCTFail("Expected network error")
        }
        XCTAssertEqual(gwTimeout.category, .network)
        XCTAssertEqual(gwTimeout.title, "Gateway Timeout")
        XCTAssertEqual(gwTimeout.statusCode, "504")

        guard case .error(let svcUnavail) = RecordNoteDisplay.classify("Error: 503 Service Unavailable") else {
            return XCTFail("Expected network error")
        }
        XCTAssertEqual(svcUnavail.category, .network)
        XCTAssertEqual(svcUnavail.title, "Service Unavailable")
        XCTAssertEqual(svcUnavail.statusCode, "503")

        guard case .error(let eofErr) = RecordNoteDisplay.classify("Error: unexpected EOF while reading stream") else {
            return XCTFail("Expected network error for standalone EOF")
        }
        XCTAssertEqual(eofErr.category, .network)
        XCTAssertEqual(eofErr.title, "Connection Error")

        // Word containing "eof" inside letters (e.g. "hereof") must NOT match network EOF
        guard case .error(let nonEof) = RecordNoteDisplay.classify("Error: violation hereof in schema") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertEqual(nonEof.category, .generic)
    }

    func testGenericTurnErrorStripsRpcNoiseHandlesChineseFallbackAndTruncatesAt140() {
        // Chinese fallback
        guard case .error(let zh) = RecordNoteDisplay.classify("Error: 这一轮出错结束") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertEqual(zh.category, .generic)
        XCTAssertEqual(zh.tone, .failed)
        XCTAssertEqual(zh.title, "Turn Failed")
        XCTAssertTrue(zh.retryable)
        XCTAssertEqual(zh.summary, "The turn ended with an unexpected error.")

        // RPC noise stripping + multiline keeps clean first line
        guard case .error(let rpc) = RecordNoteDisplay.classify("API Error: rpc error: code = Internal desc = model returned empty response\nstack line 2") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertEqual(rpc.category, .generic)
        XCTAssertEqual(rpc.summary, "model returned empty response")

        // Long summary truncated to <= 140 chars with ellipsis
        let longBody = String(repeating: "x", count: 200)
        guard case .error(let longErr) = RecordNoteDisplay.classify("Error: \(longBody)") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertLessThanOrEqual(longErr.summary.count, 140)
        XCTAssertTrue(longErr.summary.hasSuffix("…"))
    }

    func testStatusCodeExtractionRejectsEmbeddedNumbersLike500msAnd4000() {
        guard case .error(let msErr) = RecordNoteDisplay.classify("Error: operation took 500ms and processed 4000 items") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertNil(msErr.statusCode, "500ms and 4000 must not be mistaken for HTTP status codes")

        guard case .error(let codeErr) = RecordNoteDisplay.classify("Error: server replied (500) after 500ms") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertEqual(codeErr.statusCode, "500")
    }

    func testLifecycleNotesAreNeverMisclassifiedAsErrors() {
        XCTAssertEqual(
            RecordNoteDisplay.classify("Compacted · 899k → 15k"),
            .lifecycle(kind: .compacted, text: "Compacted · 899k → 15k")
        )
        XCTAssertEqual(
            RecordNoteDisplay.classify("Interrupted"),
            .lifecycle(kind: .interrupted, text: "Interrupted")
        )
        XCTAssertEqual(
            RecordNoteDisplay.classify("Daybreak off — switched to standard mode"),
            .lifecycle(kind: .notice, text: "Daybreak off — switched to standard mode")
        )
        XCTAssertEqual(
            RecordNoteDisplay.classify("Switched model to Opus 4.6"),
            .lifecycle(kind: .notice, text: "Switched model to Opus 4.6")
        )
        // Non-note RecordItem returns nil from convenience classify(_ item:)
        let user = RecordItem(id: "u1", kind: .user, text: "Error: why did this fail?")
        XCTAssertNil(RecordNoteDisplay.classify(user))
    }

    // MARK: - 2. latestUnrecoveredErrorId

    func testLatestUnrecoveredErrorIdHandlesActiveRecoveredAndConsecutiveErrors() {
        let e1 = RecordItem(id: "e1", kind: .note, text: "Error: 502 Bad Gateway")
        let e2 = RecordItem(id: "e2", kind: .note, text: "API Error: 429 rate_limit")
        let compact = RecordItem(id: "c1", kind: .note, text: "Compacted · 899k → 15k")
        let u1 = RecordItem(id: "u1", kind: .user, text: "Run tests")
        let u2 = RecordItem(id: "u2", kind: .user, text: "continue")
        let w1 = RecordItem(id: "w1", kind: .work, seconds: 12)
        let a1 = RecordItem(id: "a1", kind: .answer, text: "All tests passed.")

        // 1. Empty or only non-error notes -> nil
        XCTAssertNil(RecordNoteDisplay.latestUnrecoveredErrorId(in: []))
        XCTAssertNil(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, compact]))

        // 2. Single trailing error -> active
        XCTAssertEqual(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, w1, e1]), "e1")

        // 3. Trailing error followed only by lifecycle note -> still active
        XCTAssertEqual(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, e1, compact]), "e1")

        // 4. Multiple consecutive trailing errors -> only the latest is active
        XCTAssertEqual(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, e1, e2]), "e2")

        // 5. Superseded by user follow-up, answer, or work -> nil (recovered / historical)
        XCTAssertNil(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, e1, u2]))
        XCTAssertNil(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, e1, a1]))
        XCTAssertNil(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, e1, w1]))

        // 6. Earlier error recovered, later error still unrecovered -> returns later error only
        XCTAssertEqual(RecordNoteDisplay.latestUnrecoveredErrorId(in: [u1, e1, a1, u2, e2]), "e2")
    }

    // MARK: - 3. Timestamp Guard

    func testTimestampGuardSuppressesZeroAndAncientEpochs() {
        let now = Date(timeIntervalSince1970: 1_766_664_000)
        XCTAssertNil(RecordNoteDisplay.timestampText(ms: 0, now: now, classic: true))
        XCTAssertNil(RecordNoteDisplay.timestampText(ms: 1_000_000_000_000, now: now, classic: true))
        XCTAssertNil(RecordNoteDisplay.timestampText(ms: -1, now: now, classic: false))

        let justNowMs = Int64(now.timeIntervalSince1970 * 1000) - 5_000
        XCTAssertEqual(RecordNoteDisplay.timestampText(ms: justNowMs, now: now, classic: true), "Just now")
        XCTAssertEqual(RecordNoteDisplay.timestampText(ms: justNowMs, now: now, classic: false), "now")

        let sixMinAgoMs = Int64(now.timeIntervalSince1970 * 1000) - 360_000
        XCTAssertEqual(RecordNoteDisplay.timestampText(ms: sixMinAgoMs, now: now, classic: true), "6m ago")
        XCTAssertEqual(RecordNoteDisplay.timestampText(ms: sixMinAgoMs, now: now, classic: false), "6m")
    }
}
