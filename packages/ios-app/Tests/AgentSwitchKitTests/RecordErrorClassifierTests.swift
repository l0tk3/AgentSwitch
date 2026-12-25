import Foundation
import XCTest
@testable import AgentSwitchKit

final class RecordErrorClassifierTests: XCTestCase {
    func testClassifiesNonErrorLifecycleNotesWithoutMisclassification() {
        XCTAssertEqual(
            RecordErrorClassifier.classify("Compacted · 899k → 15k"),
            .lifecycle(kind: .compacted, text: "Compacted · 899k → 15k")
        )
        XCTAssertEqual(
            RecordErrorClassifier.classify("Interrupted"),
            .lifecycle(kind: .interrupted, text: "Interrupted")
        )
        XCTAssertEqual(
            RecordErrorClassifier.classify("Daybreak off. Applies to new turns."),
            .lifecycle(kind: .notice, text: "Daybreak off. Applies to new turns.")
        )
        // Mentions "Error" mid-sentence (not prefix `Error:` / `API Error:`): must stay lifecycle notice.
        XCTAssertEqual(
            RecordErrorClassifier.classify("Fixed API Error handling in router"),
            .lifecycle(kind: .notice, text: "Fixed API Error handling in router")
        )
    }

    func testClassifiesNetworkAndAgy502GrpcErrors() {
        let raw = "Error: rpc error: code = Unknown desc = HTTP 502 Bad Gateway: upstream connect error before headers"
        guard case .error(let info) = RecordErrorClassifier.classify(raw) else {
            return XCTFail("Expected error classification")
        }
        XCTAssertEqual(info.category, .network)
        XCTAssertEqual(info.tone, .failed)
        XCTAssertEqual(info.title, "Bad Gateway")
        XCTAssertEqual(info.code, "502")
        XCTAssertEqual(info.raw, raw)
        XCTAssertTrue(info.retryable)

        guard case .error(let timeout) = RecordErrorClassifier.classify("API Error: 504 Gateway Timeout while calling upstream") else {
            return XCTFail("Expected timeout error")
        }
        XCTAssertEqual(timeout.category, .network)
        XCTAssertEqual(timeout.title, "Gateway Timeout")
        XCTAssertEqual(timeout.code, "504")
        XCTAssertTrue(timeout.retryable)

        guard case .error(let unavail) = RecordErrorClassifier.classify("Error: 503 Service Unavailable") else {
            return XCTFail("Expected 503 error")
        }
        XCTAssertEqual(unavail.category, .network)
        XCTAssertEqual(unavail.title, "Service Unavailable")
        XCTAssertEqual(unavail.code, "503")

        guard case .error(let eof) = RecordErrorClassifier.classify("Error: unexpected EOF reading response") else {
            return XCTFail("Expected connection error")
        }
        XCTAssertEqual(eof.category, .network)
        XCTAssertEqual(eof.title, "Connection Error")
        XCTAssertNil(eof.code)
    }

    func testClassifiesRateLimitAndOverloadedWithResetHint() {
        let rateRaw = "API Error: 429 rate_limit_exceeded, resets in 4m 18s"
        guard case .error(let rate) = RecordErrorClassifier.classify(rateRaw) else {
            return XCTFail("Expected rate limit error")
        }
        XCTAssertEqual(rate.category, .rateLimit)
        XCTAssertEqual(rate.tone, .waiting)
        XCTAssertEqual(rate.title, "Rate Limit")
        XCTAssertEqual(rate.code, "429")
        XCTAssertEqual(rate.resetHint, "Resets in 4m 18s")
        XCTAssertEqual(rate.summary, "Quota temporarily exhausted. Resets in 4m 18s or switch model.")
        XCTAssertTrue(rate.retryable)

        guard case .error(let overloaded) = RecordErrorClassifier.classify("Error: 529 Overloaded — please try again later") else {
            return XCTFail("Expected overloaded error")
        }
        XCTAssertEqual(overloaded.category, .rateLimit)
        XCTAssertEqual(overloaded.tone, .waiting)
        XCTAssertEqual(overloaded.title, "Model Overloaded")
        XCTAssertEqual(overloaded.code, "529")
        XCTAssertNil(overloaded.resetHint)
        XCTAssertEqual(overloaded.summary, "Model service is temporarily overloaded. Retry in a moment or switch model.")
        XCTAssertTrue(overloaded.retryable)
    }

    func testClassifiesAuthAndContextLimitAsNonRetryable() {
        for sample in [
            ("API Error: 401 invalid_api_key", "401"),
            ("Error: 403 permission_denied on workspace", "403"),
            ("error: expired token during refresh", nil),
        ] {
            guard case .error(let info) = RecordErrorClassifier.classify(sample.0) else {
                return XCTFail("Expected auth error for \(sample.0)")
            }
            XCTAssertEqual(info.category, .auth)
            XCTAssertEqual(info.tone, .failed)
            XCTAssertEqual(info.title, "Authentication Failed")
            XCTAssertEqual(info.code, sample.1)
            XCTAssertFalse(info.retryable)
        }

        for sample in [
            ("API Error: 413 request too large", "413"),
            ("Error: context_length_exceeded (prompt is too long)", nil),
        ] {
            guard case .error(let info) = RecordErrorClassifier.classify(sample.0) else {
                return XCTFail("Expected context limit error for \(sample.0)")
            }
            XCTAssertEqual(info.category, .contextLimit)
            XCTAssertEqual(info.tone, .failed)
            XCTAssertEqual(info.title, "Context Limit")
            XCTAssertEqual(info.code, sample.1)
            XCTAssertFalse(info.retryable)
        }
    }

    func testClassifiesGenericTurnErrorStatusBoundaryAndChineseFallback() {
        // Boundary check: `500ms` and `4000` must NOT extract status code 500 or 400.
        guard case .error(let timing) = RecordErrorClassifier.classify("Error: rpc error: code = Internal desc = stalled after 500ms with 4000 bytes") else {
            return XCTFail("Expected generic error")
        }
        XCTAssertEqual(timing.category, .generic)
        XCTAssertEqual(timing.tone, .failed)
        XCTAssertEqual(timing.title, "Turn Failed")
        XCTAssertNil(timing.code, "500ms and 4000 must not be mistaken for HTTP status codes")
        XCTAssertEqual(timing.summary, "stalled after 500ms with 4000 bytes")
        XCTAssertTrue(timing.retryable)

        // Chinese generic fallback.
        guard case .error(let zh) = RecordErrorClassifier.classify("Error: 这一轮出错结束") else {
            return XCTFail("Expected generic fallback")
        }
        XCTAssertEqual(zh.category, .generic)
        XCTAssertEqual(zh.summary, "The turn ended with an unexpected error.")

        // Long first line truncates cleanly to <= 140 characters.
        let longMsg = "API Error: " + String(repeating: "x", count: 200)
        guard case .error(let long) = RecordErrorClassifier.classify(longMsg) else {
            return XCTFail("Expected generic truncated error")
        }
        XCTAssertLessThanOrEqual(long.summary.count, 140)
        XCTAssertTrue(long.summary.hasSuffix("…"))
    }

    func testLatestUnrecoveredErrorIdRespectsProgressAndRecovery() {
        let user = RecordItem(id: "u1", kind: .user, text: "run tests")
        let err1 = RecordItem(id: "e1", kind: .note, text: "Error: HTTP 502 Bad Gateway")
        let err2 = RecordItem(id: "e2", kind: .note, text: "API Error: 429 rate_limit_exceeded")
        let compacted = RecordItem(id: "c1", kind: .note, text: "Compacted · 899k → 15k")
        let interrupted = RecordItem(id: "i1", kind: .note, text: "Interrupted")
        let answer = RecordItem(id: "a1", kind: .answer, text: "Done")
        let work = RecordItem(id: "w1", kind: .work, seconds: 5, steps: [])
        let followUp = RecordItem(id: "u2", kind: .user, text: "continue")

        // Empty / non-error notes -> nil.
        XCTAssertNil(RecordErrorClassifier.latestUnrecoveredErrorId(in: []))
        XCTAssertNil(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, compacted, interrupted]))

        // Active trailing error -> its id.
        XCTAssertEqual(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1]), "e1")

        // Consecutive trailing errors -> only the last one is active.
        XCTAssertEqual(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1, err2]), "e2")

        // Trailing lifecycle note after error does not recover the error.
        XCTAssertEqual(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1, compacted]), "e1")

        // Recovered once .answer, .work, or .user appears after the error.
        XCTAssertNil(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1, answer]))
        XCTAssertNil(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1, work]))
        XCTAssertNil(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1, followUp]))

        // New error after recovery becomes the active unrecovered error while earlier one stays historical.
        XCTAssertEqual(RecordErrorClassifier.latestUnrecoveredErrorId(in: [user, err1, answer, followUp, err2]), "e2")
    }

    func testTimestampGuardRejectsZeroAndAncientEpochs() {
        XCTAssertNil(RecordErrorClassifier.validTimestamp(ms: 0))
        XCTAssertNil(RecordErrorClassifier.validTimestamp(ms: 1_000_000_000_000))
        XCTAssertNotNil(RecordErrorClassifier.validTimestamp(ms: 1_766_600_000_000))
    }
}
