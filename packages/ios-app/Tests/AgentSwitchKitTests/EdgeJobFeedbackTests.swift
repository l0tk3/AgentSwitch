import Foundation
import os
import XCTest
@testable import AgentSwitchKit

final class EdgeJobFeedbackTests: XCTestCase {
    // MARK: - 1. Minimum 1.2s running display floor + 2.0s green done linger

    func testFastJobHonorsMinRunningFloorThenDoneLingerAndAutoFades() {
        var tracker = EdgeJobFeedbackTracker()

        // t = 1000: fast mobile.net.path starts
        let p0 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "j1", capabilityId: "mobile.net.path", phase: .started, timestampMs: 1_000),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(p0?.kind, .running)
        XCTAssertEqual(p0?.nodeName, "Mac mini")
        XCTAssertEqual(p0?.capabilityLabel, "path")
        XCTAssertEqual(p0?.activeCount, 1)
        XCTAssertEqual(p0?.batchCount, 1)
        XCTAssertNil(tracker.nextDeadlineMs)

        // t = 1014: finishes in 14ms (< 1200ms floor) -> stays `.running` until 2200ms
        let p1 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "j1", capabilityId: "mobile.net.path", phase: .succeeded, durationMs: 14, timestampMs: 1_014),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(p1?.kind, .running)
        XCTAssertEqual(p1?.batchCount, 1)
        XCTAssertEqual(tracker.nextDeadlineMs, 2_200)

        // t = 2199: still holding `.running`
        XCTAssertEqual(tracker.tick(nowMs: 2_199)?.kind, .running)

        // t = 2200: promotes to green `.done` with exact 14ms duration and 2000ms linger until 4200ms
        let p2 = tracker.tick(nowMs: 2_200)
        XCTAssertEqual(p2?.kind, .done)
        XCTAssertEqual(p2?.durationMs, 14)
        XCTAssertEqual(p2?.batchCount, 1)
        XCTAssertEqual(tracker.nextDeadlineMs, 4_200)

        // t = 4199: still visible
        XCTAssertEqual(tracker.tick(nowMs: 4_199)?.kind, .done)

        // t = 4200: auto-fades cleanly
        XCTAssertNil(tracker.tick(nowMs: 4_200))
        XCTAssertNil(tracker.pill)
        XCTAssertNil(tracker.nextDeadlineMs)
    }

    func testLongJobTransitionsImmediatelyToDoneWithoutExtraRunningWait() {
        var tracker = EdgeJobFeedbackTracker()

        _ = tracker.ingest(
            EdgeJobActivityEvent(jobId: "j-long", capabilityId: "mobile.net.tcp_batch", phase: .started, timestampMs: 1_000),
            nodeName: "Mac Studio"
        )
        // t = 2850 (1850ms >= 1200ms floor): transitions immediately to `.done`
        let done = tracker.ingest(
            EdgeJobActivityEvent(jobId: "j-long", capabilityId: "mobile.net.tcp_batch", phase: .succeeded, durationMs: 1_850, timestampMs: 2_850),
            nodeName: "Mac Studio"
        )
        XCTAssertEqual(done?.kind, .done)
        XCTAssertEqual(done?.capabilityLabel, "tcp_batch")
        XCTAssertEqual(done?.durationMs, 1_850)
        XCTAssertEqual(tracker.nextDeadlineMs, 4_850)
        XCTAssertNil(tracker.tick(nowMs: 4_850))
    }

    // MARK: - 2. Concurrent & rapid sequential burst merging (×n)

    func testConcurrentAndSequentialBurstMergesCountWithoutFlashing() {
        var tracker = EdgeJobFeedbackTracker()

        // Job 1 starts
        let s1 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b1", capabilityId: "mobile.net.tcp_batch", phase: .started, timestampMs: 1_000),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(s1?.batchCount, 1)
        XCTAssertEqual(s1?.activeCount, 1)

        // Duplicate `.started` for same jobId is idempotent
        let dup = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b1", capabilityId: "mobile.net.tcp_batch", phase: .started, timestampMs: 1_050),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(dup?.batchCount, 1)
        XCTAssertEqual(dup?.activeCount, 1)

        // Job 2 starts concurrently -> ×2
        let s2 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b2", capabilityId: "mobile.net.dns", phase: .started, timestampMs: 1_200),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(s2?.kind, .running)
        XCTAssertEqual(s2?.batchCount, 2)
        XCTAssertEqual(s2?.activeCount, 2)

        // Job 1 finishes while Job 2 still active -> remains `.running`, no premature green flash
        let m1 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b1", capabilityId: "mobile.net.tcp_batch", phase: .succeeded, durationMs: 380, timestampMs: 1_380),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(m1?.kind, .running)
        XCTAssertEqual(m1?.activeCount, 1)
        XCTAssertEqual(m1?.batchCount, 2)
        XCTAssertNil(tracker.nextDeadlineMs)

        // Job 2 finishes at 2300ms (> 1200ms floor) -> `.done` with ×2
        let m2 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b2", capabilityId: "mobile.net.dns", phase: .succeeded, durationMs: 1_100, timestampMs: 2_300),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(m2?.kind, .done)
        XCTAssertEqual(m2?.batchCount, 2)
        XCTAssertEqual(tracker.nextDeadlineMs, 4_300)

        // Job 3 arrives during `.done` linger at t = 3000 -> seamlessly merges as ×3 `.running` with fresh 1.2s floor
        let s3 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b3", capabilityId: "mobile.net.path", phase: .started, timestampMs: 3_000),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(s3?.kind, .running)
        XCTAssertEqual(s3?.batchCount, 3)
        XCTAssertEqual(s3?.activeCount, 1)
        XCTAssertNil(tracker.nextDeadlineMs)

        // Job 3 finishes in 15ms -> holds `.running` until 3000 + 1200 = 4200, then `.done` ×3 until 6200
        let m3 = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b3", capabilityId: "mobile.net.path", phase: .succeeded, durationMs: 15, timestampMs: 3_015),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(m3?.kind, .running)
        XCTAssertEqual(tracker.nextDeadlineMs, 4_200)
        let d3 = tracker.tick(nowMs: 4_200)
        XCTAssertEqual(d3?.kind, .done)
        XCTAssertEqual(d3?.batchCount, 3)
        XCTAssertEqual(tracker.nextDeadlineMs, 6_200)
        XCTAssertNil(tracker.tick(nowMs: 6_200))

        // After full fade-out, a later job starts a fresh burst with batchCount = 1
        let fresh = tracker.ingest(
            EdgeJobActivityEvent(jobId: "b4", capabilityId: "mobile.net.dns", phase: .started, timestampMs: 9_000),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(fresh?.batchCount, 1)
    }

    // MARK: - 3. Red blocked / failed 3.5s linger & severity precedence

    func testBlockedAndFailedSurfaceImmediatelyFor3500msAndWinOverDone() {
        var tracker = EdgeJobFeedbackTracker()

        // Direct pre-probe SSRF block (no prior `.started`)
        let preBlock = tracker.ingest(
            EdgeJobActivityEvent(
                jobId: "blk-1",
                capabilityId: "mobile.net.http",
                phase: .blocked,
                durationMs: nil,
                reasonCode: .edgeSSRFBlocked,
                timestampMs: 5_000
            ),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(preBlock?.kind, .blocked)
        XCTAssertEqual(preBlock?.capabilityLabel, "http")
        XCTAssertEqual(preBlock?.reasonTag, "SSRF")
        XCTAssertEqual(tracker.nextDeadlineMs, 8_500)
        XCTAssertEqual(tracker.tick(nowMs: 8_499)?.kind, .blocked)
        XCTAssertNil(tracker.tick(nowMs: 8_500))

        // Mixed burst: j1 succeeds, j2 gets blocked by SSRF -> blocked wins severity precedence
        _ = tracker.ingest(
            EdgeJobActivityEvent(jobId: "mix-1", capabilityId: "mobile.net.dns", phase: .started, timestampMs: 10_000),
            nodeName: "Mac mini"
        )
        _ = tracker.ingest(
            EdgeJobActivityEvent(jobId: "mix-2", capabilityId: "mobile.net.http", phase: .started, timestampMs: 10_050),
            nodeName: "Mac mini"
        )
        _ = tracker.ingest(
            EdgeJobActivityEvent(jobId: "mix-1", capabilityId: "mobile.net.dns", phase: .succeeded, durationMs: 40, timestampMs: 10_040),
            nodeName: "Mac mini"
        )
        let mixedFinal = tracker.ingest(
            EdgeJobActivityEvent(
                jobId: "mix-2",
                capabilityId: "mobile.net.http",
                phase: .blocked,
                durationMs: 60,
                reasonCode: .edgeSSRFBlocked,
                timestampMs: 10_110
            ),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(mixedFinal?.kind, .blocked)
        XCTAssertEqual(mixedFinal?.capabilityLabel, "http")
        XCTAssertEqual(mixedFinal?.batchCount, 2)
        XCTAssertEqual(mixedFinal?.reasonTag, "SSRF")
        XCTAssertEqual(tracker.nextDeadlineMs, 13_610)
    }

    // MARK: - 4. Canceled, Dismiss, Reset & Redaction boundaries

    func testSoleCanceledJobDismissesSilentlyWithoutFalseDoneOrError() {
        var tracker = EdgeJobFeedbackTracker()
        _ = tracker.ingest(
            EdgeJobActivityEvent(jobId: "c1", capabilityId: "mobile.net.tcp_batch", phase: .started, timestampMs: 1_000),
            nodeName: "Mac mini"
        )
        let afterCancel = tracker.ingest(
            EdgeJobActivityEvent(jobId: "c1", capabilityId: "mobile.net.tcp_batch", phase: .canceled, durationMs: 120, timestampMs: 1_120),
            nodeName: "Mac mini"
        )
        XCTAssertNil(afterCancel)
        XCTAssertNil(tracker.pill)
        XCTAssertNil(tracker.nextDeadlineMs)
    }

    func testResetAndDismissClearStateCompletelyAndPreventCrossNodeBleed() {
        var tracker = EdgeJobFeedbackTracker()
        _ = tracker.ingest(
            EdgeJobActivityEvent(jobId: "n1", capabilityId: "mobile.net.tcp_batch", phase: .started, timestampMs: 1_000),
            nodeName: "Mac A"
        )
        XCTAssertNotNil(tracker.pill)

        tracker.reset()
        XCTAssertNil(tracker.pill)
        XCTAssertNil(tracker.nextDeadlineMs)

        // New Mac B starts fresh with batchCount = 1 and Mac B's name
        let macB = tracker.ingest(
            EdgeJobActivityEvent(jobId: "n2", capabilityId: "mobile.net.dns", phase: .started, timestampMs: 2_000),
            nodeName: "Mac B"
        )
        XCTAssertEqual(macB?.nodeName, "Mac B")
        XCTAssertEqual(macB?.batchCount, 1)

        tracker.dismiss()
        XCTAssertNil(tracker.pill)
        XCTAssertNil(tracker.nextDeadlineMs)

        // Late `.succeeded` for a job already dismissed while running must not resurrect a green pill,
        // while a brand-new job or a `.blocked` security alert still surfaces normally.
        XCTAssertNil(tracker.ingest(
            EdgeJobActivityEvent(jobId: "n2", capabilityId: "mobile.net.dns", phase: .succeeded, durationMs: 30, timestampMs: 2_030),
            nodeName: "Mac B"
        ))
        let nextJob = tracker.ingest(
            EdgeJobActivityEvent(jobId: "n3", capabilityId: "mobile.net.path", phase: .started, timestampMs: 2_100),
            nodeName: "Mac B"
        )
        XCTAssertEqual(nextJob?.kind, .running)
        XCTAssertEqual(nextJob?.batchCount, 1)
    }

    func testRedactionSanitizesNodeNamesCapabilitiesAndDurations() {
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName(nil), "Mac")
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName("   \n\t "), "Mac")
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName("Mac\nMini\r\t"), "MacMini")
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName(String(repeating: "A", count: 40)).count, 20)

        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel("mobile.net.tcp_batch"), "tcp_batch")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel("mobile.net.path?secret=123&token=abc"), "pathsecret123tokenabc")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel("///"), "edge")

        XCTAssertEqual(EdgeJobFeedbackPillState.formatDuration(ms: -5), "0ms")
        XCTAssertEqual(EdgeJobFeedbackPillState.formatDuration(ms: 14), "14ms")
        XCTAssertEqual(EdgeJobFeedbackPillState.formatDuration(ms: 380), "380ms")
        XCTAssertEqual(EdgeJobFeedbackPillState.formatDuration(ms: 1_260), "1.3s")
    }

    // MARK: - 5. End-to-End EdgeRuntime onJobActivity Integration

    func testEdgeRuntimeEmitsRedactedStartedAndSucceededEventsForAutoApprovedJob() async throws {
        let fp = String(repeating: "b2", count: 32)
        let canon = "{}"
        let job = EdgePendingJob(
            jobId: "fb-path-1",
            providerId: "device:dev-1",
            pairingEpoch: "pe-fb",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.pathId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: nil,
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .observe,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.path",
            impactSummary: "Observe network path",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex(canon)
        )
        let api = FeedbackMockAPI(epoch: "pe-fb", pendingJobs: [job], canonicalParams: canon)
        let exec = FeedbackMockExecutor()
        let clock = OSAllocatedUnfairLock<Int64>(initialState: 2_000)
        let emitted = OSAllocatedUnfairLock<[EdgeJobActivityEvent]>(initialState: [])

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-fb",
            nowMs: {
                clock.withLock { t in
                    t += 25
                    return t
                }
            },
            onJobActivity: { event in
                emitted.withLock { $0.append(event) }
            }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()

        let events = emitted.withLock { $0 }
        XCTAssertEqual(events.map(\.phase), [.started, .succeeded])
        XCTAssertEqual(events.first?.jobId, "fb-path-1")
        XCTAssertEqual(events.first?.capabilityId, EdgeMobileCapabilities.pathId)
        XCTAssertEqual(events.last?.jobId, "fb-path-1")
        XCTAssertNotNil(events.last?.durationMs)
        XCTAssertNil(events.last?.reasonCode)
    }

    func testEdgeRuntimeEmitsBlockedEventWhenExecutorRejectsSSRF() async throws {
        let fp = String(repeating: "c3", count: 32)
        let canon = #"{"origin":"https://127.0.0.1:8443"}"#
        let job = EdgePendingJob(
            jobId: "fb-ssrf-1",
            providerId: "device:dev-1",
            pairingEpoch: "pe-ssrf",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.httpId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: "https://127.0.0.1:8443",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: "GET",
            targetIdentity: "tls_sha256:" + String(repeating: "a", count: 64),
            canonicalActionPath: "GET /secret?token=xyz",
            impactSummary: "Blocked SSRF probe",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex(canon)
        )
        let api = FeedbackMockAPI(epoch: "pe-ssrf", pendingJobs: [job], canonicalParams: canon)
        let exec = FeedbackMockExecutor(errorToThrow: EdgeFailure(.edgeSSRFBlocked, localDetail: "loopback https://127.0.0.1:8443/secret?token=xyz"))
        let emitted = OSAllocatedUnfairLock<[EdgeJobActivityEvent]>(initialState: [])

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-ssrf",
            nowMs: { 5_000 },
            onJobActivity: { event in
                emitted.withLock { $0.append(event) }
            }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()

        let events = emitted.withLock { $0 }
        XCTAssertEqual(events.map(\.phase), [.started, .blocked])
        XCTAssertEqual(events.last?.capabilityId, EdgeMobileCapabilities.httpId)
        XCTAssertEqual(events.last?.reasonCode, .edgeSSRFBlocked)

        // Feed directly into tracker and verify strictly redacted pill output (zero URL/token/IP leakage).
        var tracker = EdgeJobFeedbackTracker()
        var latestPill: EdgeJobFeedbackPillState?
        for ev in events {
            latestPill = tracker.ingest(ev, nodeName: "Mac mini")
        }
        XCTAssertEqual(latestPill?.kind, .blocked)
        XCTAssertEqual(latestPill?.capabilityLabel, "http")
        XCTAssertEqual(latestPill?.reasonTag, "SSRF")
        XCTAssertEqual(latestPill?.nodeName, "Mac mini")
    }

    func testEdgeRuntimeEmitsBlockedEventOnPreProbeSSRFRejection() async throws {
        let fp = String(repeating: "d4", count: 32)
        let canon = #"{"origin":"https://169.254.169.254:443"}"#
        let job = EdgePendingJob(
            jobId: "fb-preprobe-ssrf",
            providerId: "device:dev-1",
            pairingEpoch: "pe-pre",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.diagId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: "https://169.254.169.254:443",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.diag",
            impactSummary: "Blocked metadata pre-probe",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex(canon)
        )
        let api = FeedbackMockAPI(epoch: "pe-pre", pendingJobs: [job], canonicalParams: canon, networkEpoch: "net-pre")
        let exec = FeedbackMockExecutor()
        let emitted = OSAllocatedUnfairLock<[EdgeJobActivityEvent]>(initialState: [])

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-pre",
            targetIdentityProber: { _, _, _ in
                throw EdgeFailure(.edgeSSRFBlocked, localDetail: "cloud metadata 169.254.169.254 blocked")
            },
            nowMs: { 6_000 },
            onJobActivity: { event in
                emitted.withLock { $0.append(event) }
            }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()

        let events = emitted.withLock { $0 }
        XCTAssertEqual(events.map(\.phase), [.blocked])
        XCTAssertEqual(events.first?.jobId, "fb-preprobe-ssrf")
        XCTAssertEqual(events.first?.capabilityId, EdgeMobileCapabilities.diagId)
        XCTAssertEqual(events.first?.reasonCode, .edgeSSRFBlocked)
    }
}

// MARK: - Minimal Test Doubles

private final class FeedbackMockAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let epoch: String
    private let pendingJobs: [EdgePendingJob]
    private let canonicalParams: String
    private let networkEpoch: String?

    init(epoch: String, pendingJobs: [EdgePendingJob], canonicalParams: String, networkEpoch: String? = nil) {
        self.epoch = epoch
        self.pendingJobs = pendingJobs
        self.canonicalParams = canonicalParams
        self.networkEpoch = networkEpoch
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: epoch, manifestHash: "mh-1")
    }

    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply {
        EdgeHeartbeatReply(ok: true)
    }

    func edgePendingJobs() async throws -> EdgePendingResponse {
        EdgePendingResponse(snapshot: true, cursor: 10, pairingEpoch: epoch, jobs: pendingJobs)
    }

    func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply {
        EdgeNoticeAckReply(ok: true, jobId: jobId, deliveryState: .delivered)
    }

    func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply {
        if body.decision == "deny" {
            let state: EdgeExecutionState = (body.errorCode != nil && body.errorCode != EdgeErrorCode.edgeDenied.rawValue) ? .failed : .denied
            return EdgeApprovalReply(ok: true, jobId: jobId, executionState: state, dispatchEpoch: 0, lease: nil)
        }
        let lease = EdgeExecLease(
            jobId: jobId,
            approvalDigest: "ad-\(jobId)",
            pairingEpoch: epoch,
            networkEpoch: body.snapshot?.targetOrigin != nil ? (networkEpoch ?? body.snapshot?.networkEpoch) : nil,
            dispatchEpoch: 1,
            leaseExpiresAt: 90_000,
            canonicalParamsJson: canonicalParams
        )
        return EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: .accepted,
            dispatchEpoch: 1,
            lease: lease
        )
    }

    func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply {
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply {
        EdgeProgressReply(ok: true, jobId: jobId, executionState: .running, lastCompletedStep: step.rawValue)
    }

    func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply {
        EdgeResultReply(ok: true, deliveryAcked: true, alreadyTerminal: false, jobId: jobId, executionState: body.state)
    }
}

private final class FeedbackMockExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    private let errorToThrow: Error?

    init(errorToThrow: Error? = nil) {
        self.errorToThrow = errorToThrow
    }

    func execute(_ context: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        onStep(.executing)
        if let err = errorToThrow {
            throw err
        }
        return EdgeExecutionOutput(result: ["ok": .bool(true)])
    }
}
