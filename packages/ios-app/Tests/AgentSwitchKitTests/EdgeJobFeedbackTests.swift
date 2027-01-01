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

    func testWorstOutcomePreservesOriginatingCapabilityAndDurationAcrossAllCompletionOrders() {
        // Covers #8364 ①: A (http) blocked/failed first, followed by B (dns) succeeding OR canceling —
        // final pill must attribute capability & duration strictly to A, never overwritten by B.
        for aFirst in [true, false] {
            for failure in [EdgeJobActivityEvent.Phase.blocked, .failed] {
                for bTerminal in [EdgeJobActivityEvent.Phase.succeeded, .canceled] {
                    if !aFirst && bTerminal == .canceled {
                        // Also test B canceled first, then A blocked/failed
                    }
                    var t = EdgeJobFeedbackTracker()
                    func ingest(_ id: String, _ phase: EdgeJobActivityEvent.Phase, _ ms: Int64) {
                        let cap = id == "a" ? EdgeMobileCapabilities.httpId : EdgeMobileCapabilities.dnsId
                        let dur: Int64? = phase == .started ? nil : (id == "a" ? 21 : 39)
                        let code: EdgeErrorCode? = phase == .blocked ? .edgeSSRFBlocked : (phase == .failed ? .edgeInternalError : nil)
                        t.ingest(
                            EdgeJobActivityEvent(jobId: id, capabilityId: cap, phase: phase, durationMs: dur, reasonCode: code, timestampMs: ms),
                            nodeName: "Mac"
                        )
                    }
                    ingest("a", .started, 100)
                    ingest("b", .started, 102)
                    if aFirst {
                        ingest("a", failure, 121)
                        // While B is still running, running pill shows active capability `dns`
                        XCTAssertEqual(t.pill?.kind, .running)
                        XCTAssertEqual(t.pill?.capabilityLabel, "dns")
                        ingest("b", bTerminal, 141)
                    } else {
                        ingest("b", bTerminal, 141)
                        XCTAssertEqual(t.pill?.kind, .running)
                        XCTAssertEqual(t.pill?.capabilityLabel, "http")
                        ingest("a", failure, 150)
                    }
                    XCTAssertEqual(t.pill?.kind, failure == .blocked ? .blocked : .failed)
                    XCTAssertEqual(t.pill?.batchCount, 2)
                    XCTAssertEqual(t.pill?.durationMs, 21)
                    XCTAssertEqual(t.pill?.capabilityId, EdgeMobileCapabilities.httpId)
                    XCTAssertEqual(t.pill?.capabilityLabel, "http")
                }
            }
        }

        // Also test A (http) succeeds first, then B (dns) is canceled -> final `.done` attributes to A (http, 21ms).
        var tDoneCancel = EdgeJobFeedbackTracker()
        _ = tDoneCancel.ingest(EdgeJobActivityEvent(jobId: "a", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: 1_000), nodeName: "Mac")
        _ = tDoneCancel.ingest(EdgeJobActivityEvent(jobId: "b", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: 1_010), nodeName: "Mac")
        _ = tDoneCancel.ingest(EdgeJobActivityEvent(jobId: "a", capabilityId: EdgeMobileCapabilities.httpId, phase: .succeeded, durationMs: 21, timestampMs: 1_021), nodeName: "Mac")
        XCTAssertEqual(tDoneCancel.pill?.kind, .running)
        XCTAssertEqual(tDoneCancel.pill?.capabilityLabel, "dns")
        _ = tDoneCancel.ingest(EdgeJobActivityEvent(jobId: "b", capabilityId: EdgeMobileCapabilities.dnsId, phase: .canceled, durationMs: 1_500, timestampMs: 2_510), nodeName: "Mac")
        XCTAssertEqual(tDoneCancel.pill?.kind, .done)
        XCTAssertEqual(tDoneCancel.pill?.capabilityId, EdgeMobileCapabilities.httpId)
        XCTAssertEqual(tDoneCancel.pill?.capabilityLabel, "http")
        XCTAssertEqual(tDoneCancel.pill?.durationMs, 21)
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

    func testOutOfOrderLateStartedNeverResurrectsFinishedJob() {
        // Covers #8367 ①: `.succeeded` / `.blocked` / `.canceled` arriving before a late `.started`
        // must NEVER stick the tracker in `.running` with `nextDeadlineMs == nil`.
        for terminalPhase in [EdgeJobActivityEvent.Phase.succeeded, .blocked, .failed, .canceled] {
            var t = EdgeJobFeedbackTracker()
            _ = t.ingest(
                EdgeJobActivityEvent(
                    jobId: "ooo-1",
                    capabilityId: EdgeMobileCapabilities.pathId,
                    phase: terminalPhase,
                    durationMs: 18,
                    reasonCode: terminalPhase == .blocked ? .edgeSSRFBlocked : nil,
                    timestampMs: 1_000
                ),
                nodeName: "Mac mini"
            )
            let beforeLateStart = t.pill
            let deadlineBefore = t.nextDeadlineMs

            // Late `.started` while lingering (or after silent cancel) must be ignored
            let afterLateStart = t.ingest(
                EdgeJobActivityEvent(jobId: "ooo-1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 1_020),
                nodeName: "Mac mini"
            )
            XCTAssertEqual(afterLateStart, beforeLateStart)
            XCTAssertEqual(t.nextDeadlineMs, deadlineBefore)
            XCTAssertNotEqual(t.pill?.kind, .running)

            // Even after full fade-out, a very late `.started` for `ooo-1` stays ignored via recent-finished set
            if let dl = t.nextDeadlineMs {
                XCTAssertNil(t.tick(nowMs: dl))
            }
            XCTAssertNil(t.ingest(
                EdgeJobActivityEvent(jobId: "ooo-1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 10_000),
                nodeName: "Mac mini"
            ))
            XCTAssertNil(t.nextDeadlineMs)
        }
    }

    func testNewJobDuringBlockedOrFailedLingerStartsFreshBurstWithoutContamination() {
        // Covers #8367 ②: `http` SSRF block lingers red; a new `path` job starting during that 3.5s window
        // starts a fresh burst (`batchCount = 1`) and completes cleanly as `.done · path` instead of inheriting `blocked · SSRF`.
        var t = EdgeJobFeedbackTracker()
        let blocked = t.ingest(
            EdgeJobActivityEvent(
                jobId: "blk-old",
                capabilityId: EdgeMobileCapabilities.httpId,
                phase: .blocked,
                durationMs: 25,
                reasonCode: .edgeSSRFBlocked,
                timestampMs: 1_000
            ),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(blocked?.kind, .blocked)
        XCTAssertEqual(blocked?.capabilityLabel, "http")

        // New healthy job starts during red linger at t = 1500
        let freshStart = t.ingest(
            EdgeJobActivityEvent(jobId: "ok-new", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 1_500),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(freshStart?.kind, .running)
        XCTAssertEqual(freshStart?.batchCount, 1)
        XCTAssertEqual(freshStart?.capabilityLabel, "path")

        // Completes at t = 2800 (> 1.2s floor) -> cleanly green `.done · path · ×1`, zero SSRF bleed
        let freshDone = t.ingest(
            EdgeJobActivityEvent(jobId: "ok-new", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 1_300, timestampMs: 2_800),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(freshDone?.kind, .done)
        XCTAssertEqual(freshDone?.batchCount, 1)
        XCTAssertEqual(freshDone?.capabilityLabel, "path")
        XCTAssertEqual(freshDone?.durationMs, 1_300)
        XCTAssertNil(freshDone?.reasonTag)
    }

    func testRedactionSanitizesNodeNamesCapabilitiesAndDurations() {
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName(nil), "Mac")
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName("   \n\t "), "Mac")
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName("Mac\nMini\r\t"), "MacMini")
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeNodeName(String(repeating: "A", count: 40)).count, 20)

        XCTAssertEqual(EdgeJobActivityEvent.sanitizeCapabilityId(EdgeMobileCapabilities.pathId), EdgeMobileCapabilities.pathId)
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.pathId), "path")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.tcpBatchId), "tcp_batch")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.tcpId), "tcp")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.dnsId), "dns")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.udpId), "udp")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.diagId), "diag")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(EdgeMobileCapabilities.httpId), "http")

        // Strict fixed allowlist (#8364 ②): unknown IDs or query-tainted strings MUST fall back to `"edge"` without echoing values.
        let tainted = "mobile.net.path?secret=123&token=MARK8360"
        XCTAssertEqual(EdgeJobActivityEvent.sanitizeCapabilityId(tainted), "edge")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel(tainted), "edge")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel("custom.untrusted.op"), "edge")
        XCTAssertEqual(EdgeJobActivityEvent.shortCapabilityLabel("///"), "edge")

        var tracker = EdgeJobFeedbackTracker()
        let p = tracker.ingest(
            EdgeJobActivityEvent(jobId: "t1", capabilityId: tainted, phase: .started, timestampMs: 10),
            nodeName: "Mac"
        )
        XCTAssertEqual(p?.capabilityId, "edge")
        XCTAssertEqual(p?.capabilityLabel, "edge")
        XCTAssertFalse(p?.capabilityId.contains("MARK8360") ?? true)
        XCTAssertFalse(p?.capabilityLabel.contains("MARK8360") ?? true)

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

        // Feed directly into Plan C Recent Activity log and verify nil duration is preserved (never fabricated as 0ms).
        var log = EdgeJobActivityLog()
        for ev in events {
            _ = log.ingest(ev, nodeName: "Mac mini")
        }
        XCTAssertEqual(log.records.count, 1)
        XCTAssertEqual(log.records.first?.status, .blocked)
        XCTAssertEqual(log.records.first?.capabilityId, EdgeMobileCapabilities.diagId)
        XCTAssertEqual(log.records.first?.reasonTag, "SSRF")
        XCTAssertNil(log.records.first?.durationMs)
    }

    // MARK: - 6. Plan C Pure In-Memory 30-Record Recent Activity Log (#8394)

    func testActivityLogUpsertsInPlaceAndEnforces30RecordRingCap() {
        var log = EdgeJobActivityLog()
        XCTAssertEqual(log.maxRecords, 30)
        XCTAssertTrue(log.records.isEmpty)

        // Start -> finish updates same record ID in place (no duplicate row)
        _ = log.ingest(
            EdgeJobActivityEvent(jobId: "j0", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: 1_000),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(log.records.count, 1)
        let firstId = log.records[0].id
        XCTAssertEqual(log.records[0].status, .running)
        XCTAssertNil(log.records[0].durationMs)

        // Duplicate `.started` is idempotent
        _ = log.ingest(
            EdgeJobActivityEvent(jobId: "j0", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: 1_010),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(log.records.count, 1)
        XCTAssertEqual(log.records[0].id, firstId)

        _ = log.ingest(
            EdgeJobActivityEvent(jobId: "j0", capabilityId: EdgeMobileCapabilities.dnsId, phase: .succeeded, durationMs: 42, timestampMs: 1_042),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(log.records.count, 1)
        XCTAssertEqual(log.records[0].id, firstId)
        XCTAssertEqual(log.records[0].status, .succeeded)
        XCTAssertEqual(log.records[0].durationMs, 42)
        XCTAssertEqual(log.records[0].startedAtMs, 1_000)
        XCTAssertEqual(log.records[0].updatedAtMs, 1_042)

        // Ingest 35 more jobs -> strictly capped at 30 newest-first
        for i in 1...35 {
            let cap = (i % 2 == 0) ? EdgeMobileCapabilities.tcpBatchId : EdgeMobileCapabilities.pathId
            let t0 = Int64(2_000 + i * 100)
            _ = log.ingest(EdgeJobActivityEvent(jobId: "j\(i)", capabilityId: cap, phase: .started, timestampMs: t0), nodeName: "Mac mini")
            _ = log.ingest(EdgeJobActivityEvent(jobId: "j\(i)", capabilityId: cap, phase: .succeeded, durationMs: Int64(i), timestampMs: t0 + Int64(i)), nodeName: "Mac mini")
        }
        XCTAssertEqual(log.records.count, 30)
        // Newest (j35, duration 35ms) at index 0, oldest retained (j6, duration 6ms) at index 29
        XCTAssertEqual(log.records.first?.durationMs, 35)
        XCTAssertEqual(log.records.last?.durationMs, 6)
    }

    func testActivityLogIgnoresOutOfOrderLateStartedAndDuplicateTerminals() {
        // 1. Tracked job completing in any terminal phase ignores subsequent late `.started` & duplicate terminal
        for terminalPhase in [EdgeJobActivityEvent.Phase.succeeded, .blocked, .failed, .canceled] {
            var log = EdgeJobActivityLog()
            let code: EdgeErrorCode? = terminalPhase == .blocked ? .edgeSSRFBlocked : (terminalPhase == .failed ? .edgeExpired : nil)
            _ = log.ingest(
                EdgeJobActivityEvent(jobId: "ooo-tracked", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: 4_900),
                nodeName: "Mac mini"
            )
            _ = log.ingest(
                EdgeJobActivityEvent(
                    jobId: "ooo-tracked",
                    capabilityId: EdgeMobileCapabilities.httpId,
                    phase: terminalPhase,
                    durationMs: 55,
                    reasonCode: code,
                    timestampMs: 5_000
                ),
                nodeName: "Mac mini"
            )
            XCTAssertEqual(log.records.count, 1)
            let snapshot = log.records[0]

            // Late `.started` must never overwrite terminal record or insert a duplicate `.running` row
            _ = log.ingest(
                EdgeJobActivityEvent(jobId: "ooo-tracked", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: 5_010),
                nodeName: "Mac mini"
            )
            XCTAssertEqual(log.records, [snapshot])

            // Duplicate terminal with conflicting phase/duration must also be ignored
            _ = log.ingest(
                EdgeJobActivityEvent(
                    jobId: "ooo-tracked",
                    capabilityId: EdgeMobileCapabilities.dnsId,
                    phase: .succeeded,
                    durationMs: 999,
                    timestampMs: 5_500
                ),
                nodeName: "Mac mini"
            )
            XCTAssertEqual(log.records, [snapshot])
        }

        // 2. Untracked non-pre-probe terminals arriving out of order are dropped AND block a late `.started` from sticking `.running`
        for phase in [EdgeJobActivityEvent.Phase.succeeded, .failed, .canceled] {
            var log = EdgeJobActivityLog()
            _ = log.ingest(
                EdgeJobActivityEvent(
                    jobId: "ooo-untracked",
                    capabilityId: EdgeMobileCapabilities.pathId,
                    phase: phase,
                    durationMs: 12,
                    reasonCode: phase == .failed ? .edgeExpired : nil,
                    timestampMs: 5_000
                ),
                nodeName: "Mac mini"
            )
            XCTAssertTrue(log.records.isEmpty)
            _ = log.ingest(
                EdgeJobActivityEvent(jobId: "ooo-untracked", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 5_020),
                nodeName: "Mac mini"
            )
            XCTAssertTrue(log.records.isEmpty)
        }

        // 3. Direct startless pre-probe rejection inserts once and blocks late `.started` & duplicate terminal
        var preLog = EdgeJobActivityLog()
        _ = preLog.ingest(
            EdgeJobActivityEvent(
                jobId: "ooo-pre",
                capabilityId: EdgeMobileCapabilities.httpId,
                phase: .blocked,
                durationMs: nil,
                reasonCode: .edgeSSRFBlocked,
                timestampMs: 5_000,
                isPreProbeRejection: true
            ),
            nodeName: "Mac mini"
        )
        XCTAssertEqual(preLog.records.count, 1)
        let preSnap = preLog.records[0]
        _ = preLog.ingest(EdgeJobActivityEvent(jobId: "ooo-pre", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: 5_010), nodeName: "Mac mini")
        _ = preLog.ingest(EdgeJobActivityEvent(jobId: "ooo-pre", capabilityId: EdgeMobileCapabilities.dnsId, phase: .succeeded, durationMs: 20, timestampMs: 5_020), nodeName: "Mac mini")
        XCTAssertEqual(preLog.records, [preSnap])
    }

    func testActivityLogClearPreventsStaleResurrectionAndResetWipesAll() {
        var log = EdgeJobActivityLog()

        // j1 finishes, j2 is still running
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 1_000), nodeName: "Mac A")
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j1", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 12, timestampMs: 1_012), nodeName: "Mac A")
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j2", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .started, timestampMs: 1_100), nodeName: "Mac A")
        XCTAssertEqual(log.records.count, 2)

        // Manual Clear empties list immediately
        log.clear()
        XCTAssertTrue(log.records.isEmpty)

        // Duplicate terminal or late `.started` for already-finished j1, AND trailing completion for
        // already-running j2, MUST NOT resurrect cleared rows after Clear
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j1", capabilityId: EdgeMobileCapabilities.pathId, phase: .blocked, reasonCode: .edgeSSRFBlocked, timestampMs: 1_200), nodeName: "Mac A")
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 1_210), nodeName: "Mac A")
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j2", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .started, timestampMs: 1_220), nodeName: "Mac A")
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j2", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .succeeded, durationMs: 180, timestampMs: 1_280), nodeName: "Mac A")
        XCTAssertTrue(log.records.isEmpty)

        // Brand-new pre-probe rejection j3 after Clear records cleanly once with durationMs == nil
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j3", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .blocked, durationMs: nil, reasonCode: .edgeSSRFBlocked, timestampMs: 1_300), nodeName: "Mac A")
        XCTAssertEqual(log.records.count, 1)
        XCTAssertEqual(log.records[0].status, .blocked)
        XCTAssertEqual(log.records[0].capabilityId, EdgeMobileCapabilities.tcpBatchId)
        XCTAssertNil(log.records[0].durationMs)
        XCTAssertEqual(log.records[0].reasonTag, "SSRF")

        // Reset (Mac switch / disable / lock) wipes everything cleanly
        log.reset()
        XCTAssertTrue(log.records.isEmpty)

        // New Mac B starts fresh with strictly monotonic record IDs
        _ = log.ingest(EdgeJobActivityEvent(jobId: "j1", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: 2_000), nodeName: "Mac B")
        XCTAssertEqual(log.records.count, 1)
        XCTAssertEqual(log.records[0].nodeName, "Mac B")
        XCTAssertEqual(log.records[0].capabilityId, EdgeMobileCapabilities.dnsId)
    }

    func testActivityLogEvictedRunningJobCompletingLaterReinsertsAtTop() {
        var log = EdgeJobActivityLog(maxRecords: 3)
        _ = log.ingest(EdgeJobActivityEvent(jobId: "slow", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .started, timestampMs: 1_000), nodeName: "Mac")
        // Push 3 newer jobs so `slow` is evicted from the 3-item window while still active
        for i in 1...3 {
            _ = log.ingest(EdgeJobActivityEvent(jobId: "fast-\(i)", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: Int64(1_100 + i)), nodeName: "Mac")
            _ = log.ingest(EdgeJobActivityEvent(jobId: "fast-\(i)", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 10, timestampMs: Int64(1_110 + i)), nodeName: "Mac")
        }
        XCTAssertEqual(log.records.count, 3)
        XCTAssertFalse(log.records.contains(where: { $0.capabilityId == EdgeMobileCapabilities.tcpBatchId }))

        // Now `slow` finishes with failure -> surfaces at top (index 0) preserving original startedAtMs and keeps window <= 3
        _ = log.ingest(EdgeJobActivityEvent(jobId: "slow", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .failed, durationMs: 4_500, reasonCode: .edgeExpired, timestampMs: 5_500), nodeName: "Mac")
        XCTAssertEqual(log.records.count, 3)
        XCTAssertEqual(log.records[0].capabilityId, EdgeMobileCapabilities.tcpBatchId)
        XCTAssertEqual(log.records[0].status, .failed)
        XCTAssertEqual(log.records[0].durationMs, 4_500)
        XCTAssertEqual(log.records[0].reasonTag, "超时")
        XCTAssertEqual(log.records[0].startedAtMs, 1_000)
        XCTAssertEqual(log.records[0].updatedAtMs, 5_500)
    }

    func testActivityLogEvictedRunningJobClearedNeverResurrects() {
        // Covers #8425 ①: slow job evicted beyond 30-row window -> user taps Clear -> slow job finishes -> stays empty.
        var log = EdgeJobActivityLog()
        _ = log.ingest(EdgeJobActivityEvent(jobId: "slow", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .started, timestampMs: 1_000), nodeName: "Mac")
        for i in 0..<30 {
            let t0 = Int64(1_100 + i * 20)
            _ = log.ingest(EdgeJobActivityEvent(jobId: "fast-\(i)", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: t0), nodeName: "Mac")
            _ = log.ingest(EdgeJobActivityEvent(jobId: "fast-\(i)", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 5, timestampMs: t0 + 5), nodeName: "Mac")
        }
        XCTAssertEqual(log.records.count, 30)

        log.clear()
        XCTAssertTrue(log.records.isEmpty)

        _ = log.ingest(EdgeJobActivityEvent(jobId: "slow", capabilityId: EdgeMobileCapabilities.tcpBatchId, phase: .succeeded, durationMs: 1_400, timestampMs: 2_400), nodeName: "Mac")
        XCTAssertTrue(log.records.isEmpty)

        // Brand-new pre-probe rejection after Clear still surfaces cleanly
        _ = log.ingest(EdgeJobActivityEvent(jobId: "fresh-pre", capabilityId: EdgeMobileCapabilities.httpId, phase: .blocked, durationMs: nil, reasonCode: .edgeSSRFBlocked, timestampMs: 2_500, isPreProbeRejection: true), nodeName: "Mac")
        XCTAssertEqual(log.records.count, 1)
        XCTAssertNil(log.records.first?.durationMs)
    }

    func testActivityLogResetDropsLateNormalCompletionFromRuntimeOnForegroundReturn() async throws {
        // Covers #8425 ② & #8427: real EdgeRuntime emits `.started`, app backgrounds (`log.reset()` + `updateGate(false)`),
        // returns to foreground (`updateGate(true)`), and the held executor completes -> late `.succeeded` MUST be dropped.
        let fp = String(repeating: "e5", count: 32)
        let canon = "{}"
        let job = EdgePendingJob(
            jobId: "fb-bg-return-1",
            providerId: "device:dev-1",
            pairingEpoch: "pe-bg",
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
        let api = FeedbackMockAPI(epoch: "pe-bg", pendingJobs: [job], canonicalParams: canon)
        let exec = HeldFeedbackMockExecutor()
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
            networkEpoch: "net-bg",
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
        for _ in 0..<200 {
            if exec.held.withLock({ $0 != nil }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let held = try XCTUnwrap(exec.held.withLock { $0 })

        var log = EdgeJobActivityLog()
        let initial = emitted.withLock { $0 }
        XCTAssertEqual(initial.map(\.phase), [.started])
        for ev in initial { _ = log.ingest(ev, nodeName: "Mac") }
        XCTAssertEqual(log.records.count, 1)

        // Simulate background reset then returning to foreground before held job finishes
        log.reset()
        await rt.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
        await rt.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
        held.resume()
        await rt.waitForAllRunningJobs()

        let late = emitted.withLock { $0 }.dropFirst()
        XCTAssertFalse(late.isEmpty)
        for ev in late { _ = log.ingest(ev, nodeName: "Mac") }
        XCTAssertTrue(log.records.isEmpty, "Late normal completion after reset must not reappear")
    }

    func testActivityLogStrictlyAllowlistsCapabilitiesAndRedactsUntrustedInputs() {
        var log = EdgeJobActivityLog()
        let taintedJobId = "https://user:pass@192.168.1.1/admin?token=SECRET8394"
        let taintedCap = "mobile.net.http?secret=LEAK8394&key=abc"

        _ = log.ingest(
            EdgeJobActivityEvent(
                jobId: taintedJobId,
                capabilityId: taintedCap,
                phase: .started,
                timestampMs: 2_950
            ),
            nodeName: "Mac\n\tOffice   "
        )
        _ = log.ingest(
            EdgeJobActivityEvent(
                jobId: taintedJobId,
                capabilityId: taintedCap,
                phase: .blocked,
                durationMs: -50,
                reasonCode: .edgeDenied,
                timestampMs: 3_000
            ),
            nodeName: "Mac\n\tOffice   "
        )

        XCTAssertEqual(log.records.count, 1)
        let rec = log.records[0]
        XCTAssertEqual(rec.nodeName, "MacOffice")
        XCTAssertEqual(rec.capabilityId, "edge")
        XCTAssertEqual(rec.capabilityLabel, "edge")
        XCTAssertEqual(rec.capabilityTitle, "Edge Tool")
        XCTAssertEqual(rec.status, .blocked)
        XCTAssertEqual(rec.durationMs, 0)
        XCTAssertEqual(rec.reasonTag, "策略拦截")
        XCTAssertNotNil(EdgeJobActivityEvent.reasonDetail(rec.reasonCode))

        let dump = "\(rec)"
        XCTAssertFalse(dump.contains("SECRET8394"))
        XCTAssertFalse(dump.contains("LEAK8394"))
        XCTAssertFalse(dump.contains("192.168.1.1"))
        XCTAssertFalse(dump.contains("user:pass"))

        // All 7 fixed capabilities map to non-fallback IDs and titles
        let allSeven = [
            EdgeMobileCapabilities.pathId,
            EdgeMobileCapabilities.tcpBatchId,
            EdgeMobileCapabilities.tcpId,
            EdgeMobileCapabilities.dnsId,
            EdgeMobileCapabilities.udpId,
            EdgeMobileCapabilities.diagId,
            EdgeMobileCapabilities.httpId,
        ]
        for cap in allSeven {
            XCTAssertEqual(EdgeJobActivityEvent.sanitizeCapabilityId(cap), cap)
            XCTAssertNotEqual(EdgeJobActivityEvent.shortCapabilityLabel(cap), "edge")
            XCTAssertNotEqual(EdgeJobActivityEvent.capabilityTitle(cap), "Edge Tool")
        }
    }

    func testPillRunningMergeUsesFreshRunningPhaseStartTimestamp() {
        // Covers #8378 non-blocking polish: merging a new job during green `.done` linger refreshes `startedAtMs`
        // to the new running phase so the elapsed pill timer starts cleanly from 0.0s.
        var tracker = EdgeJobFeedbackTracker()
        _ = tracker.ingest(EdgeJobActivityEvent(jobId: "m1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: 1_000), nodeName: "Mac")
        _ = tracker.ingest(EdgeJobActivityEvent(jobId: "m1", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 1_300, timestampMs: 2_300), nodeName: "Mac")
        XCTAssertEqual(tracker.pill?.kind, .done)

        let merged = tracker.ingest(EdgeJobActivityEvent(jobId: "m2", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: 3_100), nodeName: "Mac")
        XCTAssertEqual(merged?.kind, .running)
        XCTAssertEqual(merged?.batchCount, 2)
        XCTAssertEqual(merged?.startedAtMs, 3_100)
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

private final class HeldFeedbackMockExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    let held = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)

    func execute(_ context: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        await withCheckedContinuation { cont in
            held.withLock { $0 = cont }
        }
        onStep(.executing)
        return EdgeExecutionOutput(result: ["ok": .bool(true)])
    }
}
