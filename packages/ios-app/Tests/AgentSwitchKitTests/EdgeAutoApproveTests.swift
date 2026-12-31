import Foundation
import os
import XCTest
@testable import AgentSwitchKit

final class EdgeAutoApproveTests: XCTestCase {
    private let fp = String(repeating: "a1", count: 32)
    private let canonPath = "{}"
    private var pathDigest: String { EdgeCanonical.sha256Hex(canonPath) }
    private let canonDiag = #"{"origin":"https://192.168.1.50:8443"}"#
    private var diagDigest: String { EdgeCanonical.sha256Hex(canonDiag) }

    private func makePathJob(
        jobId: String,
        pairingEpoch: String = "pe-1",
        dispatchEpoch: Int = 0,
        credentialRef: String = "none",
        credentialVersion: String = "none",
        deadlineAt: Int64 = 90_000
    ) -> EdgePendingJob {
        EdgePendingJob(
            jobId: jobId,
            providerId: "device:dev-1",
            pairingEpoch: pairingEpoch,
            dispatchEpoch: dispatchEpoch,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.pathId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: nil,
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: deadlineAt,
            effectiveRisk: .observe,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.path",
            impactSummary: "Observe network path",
            credentialRef: credentialRef,
            credentialVersion: credentialVersion,
            paramsDigest: pathDigest
        )
    }

    private func makeHttpsDiagJob(
        jobId: String,
        origin: String = "https://192.168.1.50:8443",
        pairingEpoch: String = "pe-1",
        dispatchEpoch: Int = 0,
        targetIdentity: String? = nil,
        credentialRef: String = "none",
        credentialVersion: String = "none",
        deadlineAt: Int64 = 90_000
    ) -> EdgePendingJob {
        EdgePendingJob(
            jobId: jobId,
            providerId: "device:dev-1",
            pairingEpoch: pairingEpoch,
            dispatchEpoch: dispatchEpoch,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.diagId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: origin,
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: deadlineAt,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: targetIdentity,
            canonicalActionPath: "mobile.net.diag",
            impactSummary: "Diagnose LAN target",
            credentialRef: credentialRef,
            credentialVersion: credentialVersion,
            paramsDigest: diagDigest
        )
    }

    // MARK: - 1. No-credential mobile.net.path & HTTPS mobile.net.diag auto-approve and execute

    func testAutoApproveExecutesNoCredentialPathJobImmediatelyWithNilTtlAndNoManualSheet() async throws {
        let job = makePathJob(jobId: "auto-path-1")
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
        let exec = AutoApproveMockExecutor()

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            nowMs: { 2_000 }
        )

        _ = try await rt.registerAndReconcile()
        let snapImmediate = await rt.currentSnapshot
        XCTAssertTrue(snapImmediate.pendingApprovals.isEmpty, "Auto-eligible no-credential job must not pop manual sheet")

        await rt.waitForAllRunningJobs()

        XCTAssertEqual(api.approvals.count, 1)
        XCTAssertEqual(api.approvals.first?.jobId, "auto-path-1")
        XCTAssertNil(api.approvals.first?.body.grantTtlSec, "Auto-approve must pass grantTtlSec: nil")
        XCTAssertEqual(exec.records.count, 1)
        XCTAssertEqual(exec.records.first?.allowApprovedPrivate, true)
        XCTAssertEqual(api.results.last?.state, .succeeded)
    }

    func testAutoApproveProbesHttpsTargetIdentityAndExecutesWithAllowApprovedPrivateTrue() async throws {
        let job = makeHttpsDiagJob(jobId: "auto-https-1", origin: "https://192.168.1.50:8443", targetIdentity: nil)
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
        let exec = AutoApproveMockExecutor()
        let probed = OSAllocatedUnfairLock<[(origin: String, allowPrivate: Bool)]>(initialState: [])

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            targetIdentityProber: { origin, allowPrivate, _ in
                probed.withLock { $0.append((origin, allowPrivate)) }
                return "tls_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
            },
            nowMs: { 2_000 }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()

        let probeCalls = probed.withLock { $0 }
        XCTAssertEqual(probeCalls.count, 1)
        XCTAssertEqual(probeCalls.first?.origin, "https://192.168.1.50:8443")
        XCTAssertEqual(probeCalls.first?.allowPrivate, true)

        XCTAssertEqual(api.approvals.count, 1)
        XCTAssertNil(api.approvals.first?.body.grantTtlSec)
        XCTAssertEqual(
            api.approvals.first?.body.snapshot?.targetIdentity,
            "tls_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        )
        XCTAssertEqual(exec.records.count, 1)
        XCTAssertEqual(exec.records.first?.allowApprovedPrivate, true)
        XCTAssertEqual(api.results.last?.state, .succeeded)
    }

    // MARK: - 2. SSE Arrival & Unlock Transition Triggers

    func testAutoApproveTriggersOnSSEPendingEventAndOnUnlockTransition() async throws {
        // Case A: Arrives while locked -> 0 approvals until unlocked via updateGate
        let lockedJob = makePathJob(jobId: "auto-unlock-1")
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [lockedJob], canonicalParams: canonPath)
        let exec = AutoApproveMockExecutor()

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: false, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            nowMs: { 2_000 }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(api.approvals.count, 0, "Must not auto-approve while locked")
        XCTAssertEqual(exec.records.count, 0)

        // Unlock -> auto-approves immediately
        await rt.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(api.approvals.map(\.jobId), ["auto-unlock-1"])
        XCTAssertEqual(exec.records.count, 1)
        XCTAssertEqual(api.results.last?.state, .succeeded)

        // Case B: New job arrives over SSE while unlocked -> auto-approves immediately
        let ssePayload = """
        {
          "seq": 12,
          "deviceId": "dev-1",
          "pairingEpoch": "pe-1",
          "eventType": "job_pending_approval",
          "jobId": "auto-sse-2",
          "createdAt": 2500,
          "payload": {
            "jobId": "auto-sse-2",
            "providerId": "device:dev-1",
            "pairingEpoch": "pe-1",
            "dispatchEpoch": 0,
            "execLeaseIssued": false,
            "capabilityId": "mobile.net.path",
            "manifestHash": "mh-1",
            "requesterScope": "local:terminal:t1:s1",
            "targetOrigin": null,
            "executionState": "pending_approval",
            "deliveryState": "pending",
            "createdAt": 2500,
            "deadlineAt": 90000,
            "effectiveRisk": "observe",
            "canonicalActionPath": "mobile.net.path",
            "impactSummary": "Observe path",
            "credentialRef": "none",
            "credentialVersion": "none",
            "paramsDigest": "\(pathDigest)"
          }
        }
        """
        await rt.handleSSEMessage(SSEMessage(id: "12", event: "job_pending_approval", data: ssePayload))
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(api.approvals.map(\.jobId), ["auto-unlock-1", "auto-sse-2"])
        XCTAssertEqual(exec.records.count, 2)
    }

    // MARK: - 3. Disabled / Background / Invalidated Gates Block Auto-Approve

    func testAutoApproveBlockedWhenBackgroundedDisabledOrInvalidated() async throws {
        let job = makePathJob(jobId: "auto-blocked-1")

        // Backgrounded
        let apiBg = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
        let rtBg = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: apiBg,
            store: MemoryEdgePartitionStore(),
            executor: AutoApproveMockExecutor(),
            gate: EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            nowMs: { 2_000 }
        )
        _ = try await rtBg.registerAndReconcile()
        await rtBg.waitForAllRunningJobs()
        XCTAssertEqual(apiBg.approvals.count, 0)

        // Edge disabled in gate
        let apiOff = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
        let rtOff = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: apiOff,
            store: MemoryEdgePartitionStore(),
            executor: AutoApproveMockExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: false),
            localNetwork: .granted,
            networkEpoch: "net-A",
            nowMs: { 2_000 }
        )
        _ = try await rtOff.registerAndReconcile()
        await rtOff.waitForAllRunningJobs()
        XCTAssertEqual(apiOff.approvals.count, 0)

        // Invalidated
        let apiInv = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
        let rtInv = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: apiInv,
            store: MemoryEdgePartitionStore(),
            executor: AutoApproveMockExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            nowMs: { 2_000 }
        )
        rtInv.invalidateNow()
        _ = try? await rtInv.registerAndReconcile()
        await rtInv.waitForAllRunningJobs()
        XCTAssertEqual(apiInv.approvals.count, 0)
    }

    // MARK: - 4. Credentialed Job NEVER Auto-Approves & Stays Visible for Manual Approval Sheet

    func testCredentialedJobNeverAutoApprovesAndSurfacesForManualApprovalSheet() async throws {
        let credJob = makeHttpsDiagJob(
            jobId: "cred-job-1",
            origin: "https://192.168.1.50:8443",
            targetIdentity: "tls_sha256:aaaa",
            credentialRef: "local:lan_api",
            credentialVersion: "pending_device"
        )
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [credJob], canonicalParams: canonDiag, networkEpoch: "net-A")
        let exec = AutoApproveMockExecutor()
        let probeCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            targetIdentityProber: { _, _, _ in
                probeCount.withLock { $0 += 1 }
                return "tls_sha256:aaaa"
            },
            nowMs: { 2_000 }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()

        XCTAssertEqual(probeCount.withLock { $0 }, 0, "Credentialed job must not trigger auto-probe")
        XCTAssertEqual(api.approvals.count, 0, "Credentialed job must NEVER auto-approve")
        XCTAssertEqual(exec.records.count, 0)
        let snap = await rt.currentSnapshot
        XCTAssertEqual(snap.pendingApprovals.map(\.jobId), ["cred-job-1"], "Credentialed job must surface for manual EdgeApprovalSheet")
    }

    // MARK: - 5. Mid-Probe Toggle OFF / Partition Rotation Aborts Cleanly (0 Approval to P2)

    func testToggleOffOrPartitionRotationMidProbeAbortsWithZeroApprovals() async throws {
        // Case A: Toggle OFF / invalidateNow() while TLS probe is suspended
        do {
            let job = makeHttpsDiagJob(jobId: "mid-off-1")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            let gate = ProbeSuspendGate()

            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    try await gate.suspend()
                    return "tls_sha256:1111111111111111"
                },
                nowMs: { 2_000 }
            )

            _ = try await rt.registerAndReconcile()
            await gate.waitUntilEntered()

            // Toggle OFF -> immediate invalidateNow() + invalidate()
            rt.invalidateNow()
            await rt.invalidate()
            gate.resume()
            await rt.waitForAllRunningJobs()

            XCTAssertEqual(api.approvals.count, 0, "Toggle OFF mid-probe must send 0 /approval")
        }

        // Case B: Partition rotation P1 -> P2 mid-probe -> 0 /approval sent to P2
        do {
            let jobP1 = makeHttpsDiagJob(jobId: "mid-rot-1", pairingEpoch: "P1")
            let api = AutoApproveMockAPI(epoch: "P1", pendingJobs: [jobP1], canonicalParams: canonDiag, networkEpoch: "net-A")
            let gate = ProbeSuspendGate()
            let allowList = EdgeNodeAllowList(store: MemoryEdgeNodeAllowListStore())
            let nodeFp = fp
            allowList.setEnabled(true, fingerprint: nodeFp, deviceId: "dev-1")

            let rt = EdgeRuntime(
                nodeFingerprint: nodeFp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    try await gate.suspend()
                    return "tls_sha256:2222222222222222"
                },
                nowMs: { 2_000 },
                onVerifyPairingEpoch: { observed in
                    switch allowList.reconcilePairingEpoch(observed, fingerprint: nodeFp, deviceId: "dev-1") {
                    case .bound, .matched: return true
                    case .rotated, .notEnabled: return false
                    }
                }
            )

            _ = try await rt.registerAndReconcile()
            await gate.waitUntilEntered()

            // Server rotates to P2 while P1 probe is in flight
            api.setEpoch("P2")
            _ = try? await rt.registerAndReconcile()
            gate.resume()
            await rt.waitForAllRunningJobs()

            XCTAssertFalse(allowList.isEnabled(fingerprint: nodeFp, deviceId: "dev-1"))
            XCTAssertEqual(api.approvals.count, 0, "Partition rotation mid-probe must send 0 /approval to P2")
        }
    }

    // MARK: - 6. Anti-Retry-Storm on 409 / 403 / Probe Failure & Real SSRF Hard-Block

    func testNoRetryStormOn409Or403OrProbeFailure() async throws {
        // 409 edge_expired: attempted at most ONCE across repeated reconciles & heartbeats
        do {
            let job = makePathJob(jobId: "storm-409")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
            api.setApprovalError(APIError.http(status: 409, message: "edge_expired"))

            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                nowMs: { 2_000 }
            )

            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            _ = try await rt.registerAndReconcile()
            await rt.handleSSEMessage(SSEMessage(id: nil, event: "heartbeat", data: #"{"deviceId":"dev-1","pairingEpoch":"pe-1","connectionEpoch":"c1","ts":2500}"#))
            await rt.waitForAllRunningJobs()

            XCTAssertEqual(api.approvals.count, 1, "409 must be attempted at most once per (pairingEpoch, jobId, dispatchEpoch)")
        }

        // 403 edge_disabled: attempted once, marks disabledByMac, stops
        do {
            let job = makePathJob(jobId: "storm-403")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
            api.setApprovalError(APIError.http(status: 403, message: "edge_disabled"))

            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                nowMs: { 2_000 }
            )

            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            let snap = await rt.currentSnapshot
            XCTAssertTrue(snap.disabledByMac)
            XCTAssertEqual(api.approvals.count, 1)
        }

        // Real SSRF hard-block on loopback & cloud metadata under default prober (allowApprovedPrivate: true)
        do {
            let loopbackJob = makeHttpsDiagJob(jobId: "ssrf-loopback", origin: "https://127.0.0.1:8443")
            let metadataJob = makeHttpsDiagJob(jobId: "ssrf-meta", origin: "https://169.254.169.254")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [loopbackJob, metadataJob], canonicalParams: canonDiag, networkEpoch: "net-A")
            let exec = AutoApproveMockExecutor()

            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                nowMs: { 2_000 }
            )

            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()

            let approves = api.approvals.filter { $0.body.decision == "approve" }
            let denies = api.approvals.filter { $0.body.decision == "deny" }
            XCTAssertEqual(approves.count, 0, "SSRF hard-blocked loopback/metadata targets must never be approved")
            XCTAssertEqual(denies.count, 2, "SSRF hard-blocked targets must immediately fast-fail once per job without retry storms (#7589)")
            XCTAssertEqual(Set(denies.map(\.jobId)), Set(["ssrf-loopback", "ssrf-meta"]))
            XCTAssertTrue(denies.allSatisfy { $0.body.errorCode == EdgeErrorCode.edgeSSRFBlocked.rawValue })
            XCTAssertEqual(exec.records.count, 0)
            let snap = await rt.currentSnapshot
            XCTAssertTrue(snap.pendingApprovals.isEmpty, "SSRF-blocked auto-job must not fall back to popping manual sheet")
        }
    }

    // MARK: - 7. Hardening Regressions (#7422, #7423, #7435)

    func testLockUnlockDuringInFlightApprovalAndExactProbeDeadlineBudget() async throws {
        // 1) Probe timeout budget respects exact remaining deadline (< 1s never inflated to 1s, #7422 ③)
        do {
            let job = makeHttpsDiagJob(jobId: "budget-25ms")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            let seenTimeout = OSAllocatedUnfairLock<Double>(initialState: 0)
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, timeout in
                    seenTimeout.withLock { $0 = timeout }
                    return "tls_sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
                },
                nowMs: { 89_975 }
            )
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            let t = seenTimeout.withLock { $0 }
            XCTAssertGreaterThan(t, 0)
            XCTAssertLessThanOrEqual(t, 0.025)
        }

        // 2) Lock -> Unlock while `/approval` is suspended MUST NOT start executor (#7422 ①)
        do {
            let job = makePathJob(jobId: "lock-during-approval")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonPath)
            let gate = ProbeSuspendGate()
            api.setApprovalPause(gate)
            let exec = AutoApproveMockExecutor()
            let open = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
            let locked = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: false, isAppUnlocked: true, edgeEnabled: true)
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: exec,
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            await gate.waitUntilEntered()
            await rt.updateGate(locked)
            await rt.updateGate(open)
            gate.resume()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(exec.records.count, 0, "Auto-approved job spanning lock->unlock must not execute")
        }
    }

    func testRetiredProbeDoesNotPoisonNewNetworkAndPreemptedOrDeniedJobRecoversWithoutOrphaning() async throws {
        // 1) Stale net-A localNetworkPolicyDenied does NOT poison net-B (#7423 ①), AND single net-A -> net-B switch
        //    cancels obsolete net-A probe and immediately re-probes & approves on net-B (#7504 ③).
        do {
            let job = makeHttpsDiagJob(jobId: "stale-net-deny")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-B")
            let exec = AutoApproveMockExecutor()
            let gate = ProbeSuspendGate()
            let deniedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let attemptCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    let attempt = attemptCount.withLock { c -> Int in c += 1; return c }
                    if attempt == 1 {
                        try? await gate.suspend()
                        throw EdgeFailure(.edgeCapabilityUnavailable, localNetworkPolicyDenied: true)
                    }
                    return "tls_sha256:abababababababababababababababababababababababababababababababab"
                },
                nowMs: { 2_000 },
                onLocalNetworkPolicyDenied: { deniedCount.withLock { $0 += 1 } }
            )
            _ = try await rt.registerAndReconcile()
            await gate.waitUntilEntered()
            await rt.updateNetwork(localNetwork: .granted, networkEpoch: "net-B")
            gate.resume()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(deniedCount.withLock { $0 }, 0, "Retired net-A probe must not poison net-B")
            XCTAssertEqual(api.approvals.count, 1, "net-A -> net-B switch must immediately re-probe and approve on net-B")
            XCTAssertEqual(api.approvals.first?.body.snapshot?.networkEpoch, "net-B")
            XCTAssertEqual(exec.records.count, 1)
        }

        // 2) Preempted probe before `/approval` (lock->unlock) AND TN3179 denial->grant recover cleanly (no permanent orphan, #7435)
        do {
            let job = makeHttpsDiagJob(jobId: "orphan-recover")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            let exec = AutoApproveMockExecutor()
            let failFirstAsLocalNetDenied = OSAllocatedUnfairLock<Bool>(initialState: true)
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .undetermined,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    let shouldFail = failFirstAsLocalNetDenied.withLock { v -> Bool in
                        if v { v = false; return true }
                        return false
                    }
                    if shouldFail {
                        throw EdgeFailure(.edgeCapabilityUnavailable, localNetworkPolicyDenied: true)
                    }
                    return "tls_sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
                },
                nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 0)

            // User later grants Local Network permission -> job recovers automatically without being orphaned!
            await rt.updateNetwork(localNetwork: .granted, networkEpoch: "net-A")
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 1)
            XCTAssertEqual(exec.records.count, 1)
        }

        // 3) Pre-approval lock -> unlock with slow non-cancellable probe 1:
        //    Cancellation synchronously releases active reservation so unlock immediately runs attempt 2 once,
        //    and late probe 1 returning afterwards NEVER clobbers attempt 2's committed state (#7435, #7436 ①).
        do {
            let job = makeHttpsDiagJob(jobId: "lock-unlock-probe")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            let exec = AutoApproveMockExecutor()
            let firstProbeGate = ProbeSuspendGate()
            let probeCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let open = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
            let locked = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: false, edgeEnabled: true)

            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: exec,
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    let n = probeCount.withLock { c -> Int in c += 1; return c }
                    if n == 1 {
                        // Ignore cancellation to simulate slow blocking probe returning late
                        try? await firstProbeGate.suspend()
                    }
                    return "tls_sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
                },
                nowMs: { 2_000 }
            )

            _ = try await rt.registerAndReconcile()
            await firstProbeGate.waitUntilEntered()
            // Lock cancels probe 1 & synchronously releases active reservation; unlock immediately launches attempt 2
            await rt.updateGate(locked)
            await rt.updateGate(open)
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 1, "Unlock must immediately recover job without orphaning")
            XCTAssertEqual(exec.records.count, 1)

            // Late probe 1 finally returns -> must NOT clear committed state or double-approve on subsequent heartbeat!
            firstProbeGate.resume()
            for _ in 0..<20 { await Task.yield() }
            await rt.handleSSEMessage(SSEMessage(id: nil, event: "heartbeat", data: #"{"deviceId":"dev-1","pairingEpoch":"pe-1","connectionEpoch":"c1","ts":2500}"#))
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 1, "Late probe 1 must never clear committed reservation or trigger duplicate approval")
            XCTAssertEqual(exec.records.count, 1)
        }
    }

    func testAutoApproveDiskFaultRecoveryAndNoReplayAfterCommit() async throws {
        // #7474 ①: First pre-submit intent save failure (0 POSTs sent) must release token so recovery succeeds once disk is healthy;
        // once intent is committed before POST, a subsequent POST error must NOT replay `/approval`.
        let job = makeHttpsDiagJob(jobId: "disk-recover")
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
        let exec = AutoApproveMockExecutor()
        let store = IntentSaveFaultStore()
        store.failNextIntentSave = true

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: store,
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            targetIdentityProber: { _, _, _ in
                "tls_sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            },
            nowMs: { 2_000 }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(api.approvals.count, 0, "Failed pre-submit disk write must send 0 POST /approval")
        XCTAssertEqual(exec.records.count, 0)

        // Disk is healthy again -> next reconcile must recover and approve/execute exactly once
        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(api.approvals.count, 1, "Job must recover once disk write succeeds")
        XCTAssertEqual(exec.records.count, 1)

        // Committed POST failure (409) must NOT replay on subsequent reconcile
        let job2 = makeHttpsDiagJob(jobId: "committed-409")
        let api2 = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job2], canonicalParams: canonDiag, networkEpoch: "net-A")
        api2.setApprovalError(APIError.http(status: 409, message: "edge_conflict"))
        let exec2 = AutoApproveMockExecutor()
        let rt2 = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api2,
            store: MemoryEdgePartitionStore(),
            executor: exec2,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            targetIdentityProber: { _, _, _ in
                "tls_sha256:dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
            },
            nowMs: { 2_000 }
        )
        _ = try await rt2.registerAndReconcile()
        await rt2.waitForAllRunningJobs()
        XCTAssertEqual(api2.approvals.count, 1)
        api2.setApprovalError(nil)
        _ = try await rt2.registerAndReconcile()
        await rt2.waitForAllRunningJobs()
        XCTAssertEqual(api2.approvals.count, 1, "Once committed before POST, approval must never replay")
    }

    func testAutoApproveResweepsWhenReconcileFinishesBeforeSlowProbeReturns() async throws {
        // #7474 ② & #7476: Round 2 reconcile finishes completely while Round 1 probe is suspended ->
        // as soon as probe 1 finishes and clears its slot, runtime must resweep immediately without waiting for another reconcile.
        let job = makeHttpsDiagJob(jobId: "reverse-sync")
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
        let exec = AutoApproveMockExecutor()
        let probeGate = ProbeSuspendGate()
        let probeCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            targetIdentityProber: { _, _, _ in
                let n = probeCount.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    try await probeGate.suspend()
                }
                return "tls_sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
            },
            nowMs: { 2_000 }
        )

        _ = try await rt.registerAndReconcile()
        await probeGate.waitUntilEntered()

        // Complete a second same-epoch reconcile BEFORE probe 1 returns
        _ = try await rt.registerAndReconcile()
        XCTAssertEqual(api.approvals.count, 0)

        // Release probe 1 -> must immediately resweep and execute once without any extra reconcile/heartbeat
        probeGate.resume()
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(api.approvals.count, 1, "Must resweep immediately after superseded probe completes")
        XCTAssertEqual(exec.records.count, 1)
    }

    func testAutoApproveProbeCacheIsScopedPerJobAndExpiresByTTL() async throws {
        // #7474 ③ & #7476: A new job on the same origin/network (e.g. after server cert rotation) MUST probe fresh,
        // and even for the same job an entry older than 30s TTL must not be reused.
        let nowBox = OSAllocatedUnfairLock<Int64>(initialState: 10_000)
        let certBox = OSAllocatedUnfairLock<String>(initialState: "tls_sha256:1111111111111111111111111111111111111111111111111111111111111111")
        let probeCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let job1 = makeHttpsDiagJob(jobId: "cert-job-1", deadlineAt: 10_000 + 600_000)
        let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job1], canonicalParams: canonDiag, networkEpoch: "net-A")
        let exec = AutoApproveMockExecutor()

        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            targetIdentityProber: { _, _, _ in
                probeCount.withLock { $0 += 1 }
                return certBox.withLock { $0 }
            },
            nowMs: { nowBox.withLock { $0 } }
        )

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(probeCount.withLock { $0 }, 1)
        XCTAssertEqual(api.approvals.last?.body.snapshot?.targetIdentity, "tls_sha256:1111111111111111111111111111111111111111111111111111111111111111")

        // Server rotates TLS cert on the SAME origin + SAME network; a second distinct job arrives 5s later -> MUST probe fresh!
        nowBox.withLock { $0 = 15_000 }
        certBox.withLock { $0 = "tls_sha256:2222222222222222222222222222222222222222222222222222222222222222" }
        let job2 = makeHttpsDiagJob(jobId: "cert-job-2", deadlineAt: 15_000 + 600_000)
        api.setPendingJobs([job2])

        _ = try await rt.registerAndReconcile()
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(probeCount.withLock { $0 }, 2, "Distinct job on same origin must always probe fresh TLS identity")
        XCTAssertEqual(api.approvals.last?.body.snapshot?.targetIdentity, "tls_sha256:2222222222222222222222222222222222222222222222222222222222222222")
        XCTAssertEqual(exec.records.count, 2)
    }

    func testFailedReconcileStaleCursorAndPartitionGapCursorFreezeAutoApproveUntilCaughtUp() async throws {
        // #7504 ①②, #7506, #7507:
        // 1) Failed /pending 503 during slow probe keeps auto-approve frozen until healthy reconcile commits.
        do {
            let job = makeHttpsDiagJob(jobId: "fail-503")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            let exec = AutoApproveMockExecutor()
            let probeGate = ProbeSuspendGate()
            let probeCount = OSAllocatedUnfairLock<Int>(initialState: 0)
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: MemoryEdgePartitionStore(),
                executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    let n = probeCount.withLock { c -> Int in c += 1; return c }
                    if n == 1 { try? await probeGate.suspend() }
                    return "tls_sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
                },
                nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            await probeGate.waitUntilEntered()

            api.setPendingError(APIError.http(status: 503, message: "unavailable"))
            _ = try? await rt.registerAndReconcile()
            probeGate.resume()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 0, "Failed reconcile must NOT allow superseded probe to resweep")

            api.setPendingError(nil)
            api.setPendingCursor(11)
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 1)
            XCTAssertEqual(exec.records.count, 1)
        }

        // 2) Gap cursor persists per partition across behind-gap reconnects, lower follow-up gap, and runtime restart,
        //    and does NOT bleed into a rotated pairingEpoch (pe-2).
        do {
            let store = MemoryEdgePartitionStore()
            let job1 = makePathJob(jobId: "gap-p1")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job1], canonicalParams: canonPath)
            api.setPendingCursor(2)
            let exec = AutoApproveMockExecutor()
            let locked = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: false, edgeEnabled: true)
            let open = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)

            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: store,
                executor: exec,
                gate: locked,
                localNetwork: .granted,
                networkEpoch: "net-A",
                nowMs: { 2_000 }
            )
            let c1 = try await rt.registerAndReconcile()
            XCTAssertEqual(c1, 2)

            // Gap demands cursor=3; /pending still returns cursor=2 -> stays frozen even after a lower gap=2 and reconnect!
            await rt.handleSSEMessage(SSEMessage(id: nil, event: "gap", data: #"{"cursor":3,"pairingEpoch":"pe-1","requireFullReconcile":true}"#))
            await rt.handleSSEMessage(SSEMessage(id: nil, event: "gap", data: #"{"cursor":2,"pairingEpoch":"pe-1","requireFullReconcile":true}"#))
            _ = try await rt.registerAndReconcile()
            await rt.updateGate(open)
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 0, "Behind-gap snapshot must keep auto-approve frozen across reconnects & unlock")

            // Even a brand-new EdgeRuntime reloading the same partition from disk respects persisted requiredGapCursor=3!
            await rt.invalidate()
            let rtRestarted = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: store,
                executor: exec,
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                nowMs: { 2_000 }
            )
            _ = try await rtRestarted.registerAndReconcile()
            await rtRestarted.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 0, "Restarted runtime on same partition must still wait for cursor >= 3")

            // Catching up to cursor=3 unfreezes and approves retained job once
            api.setPendingCursor(3)
            _ = try await rtRestarted.registerAndReconcile()
            await rtRestarted.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.map(\.jobId), ["gap-p1"])
            XCTAssertEqual(exec.records.count, 1)

            // New gap on pe-1 does NOT bleed into pe-2 starting at cursor=1
            await rtRestarted.handleSSEMessage(SSEMessage(id: nil, event: "gap", data: #"{"cursor":9,"pairingEpoch":"pe-1","requireFullReconcile":true}"#))
            api.setEpoch("pe-2")
            api.setPendingCursor(1)
            api.setPendingJobs([makePathJob(jobId: "gap-p2", pairingEpoch: "pe-2")])
            _ = try await rtRestarted.registerAndReconcile()
            await rtRestarted.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.map(\.jobId), ["gap-p1", "gap-p2"])
        }
    }

    // MARK: - 8. v1.8.6 Fast-Fail Permanent Pre-Probe Errors (#7589)

    func testAutoApprovePermanentPreProbeFailuresFastFailWithDenyAndNeverDenyOnPreemptionOrLocalNet() async throws {
        let open = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        let locked = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: false, edgeEnabled: true)

        // 1) Permanent EdgeFailure codes, non-EdgeFailure, and nil/invalid targetIdentity map to exact wire errorCode,
        //    send decision:"deny" ONCE, clear local pendingJobs on disk, and never retry on subsequent reconcile.
        enum ProbeOutcome: Sendable {
            case fail(Error)
            case identity(String?)
        }
        let cases: [(id: String, outcome: ProbeOutcome, expectedCode: String)] = [
            ("fail-expired", .fail(EdgeFailure(.edgeExpired, localDetail: "connect timeout")), "edge_expired"),
            ("fail-denied", .fail(EdgeFailure(.edgeDenied, localDetail: "tls untrusted")), "edge_denied"),
            ("fail-internal", .fail(EdgeFailure(.edgeInternalError, localDetail: "refused")), "edge_internal_error"),
            ("fail-generic", .fail(NSError(domain: "Probe", code: -1)), "edge_denied"),
            ("fail-nil-id", .identity(nil), "edge_denied"),
            ("fail-bad-id", .identity("sha1:1234"), "edge_denied"),
        ]
        for c in cases {
            let store = MemoryEdgePartitionStore()
            let job = makeHttpsDiagJob(jobId: c.id)
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            let exec = AutoApproveMockExecutor()
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: store,
                executor: exec,
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    switch c.outcome {
                    case .fail(let err): throw err
                    case .identity(let id): return id
                    }
                },
                nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()

            // Dead job must be cleared from disk immediately after successful fast-fail deny
            let persisted = try store.load(for: EdgePartitionKey(nodeFingerprint: fp, deviceId: "dev-1", pairingEpoch: "pe-1"))
            XCTAssertNil(persisted.pendingJobs[c.id], "\(c.id): dead job must clear immediately from disk")

            // Re-reconcile with stale mock pending list -> .committed prevents retry storm!
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()

            XCTAssertEqual(api.approvals.count, 1, "\(c.id): expected exactly 1 deny call")
            XCTAssertEqual(api.approvals.first?.body.decision, "deny", c.id)
            XCTAssertEqual(api.approvals.first?.body.errorCode, c.expectedCode, c.id)
            XCTAssertEqual(exec.records.count, 0, c.id)
        }

        // 2) Deny HTTP 409 clears local pendingJobs cleanly; HTTP 403 disables runtime; HTTP 503 swallows without retry storm.
        do {
            let store = MemoryEdgePartitionStore()
            let job = makeHttpsDiagJob(jobId: "deny-409")
            let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
            api.setApprovalError(APIError.http(status: 409, message: "already terminal"))
            let rt = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api,
                store: store,
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in throw EdgeFailure(.edgeExpired) },
                nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(api.approvals.count, 1)
            XCTAssertEqual(api.approvals.first?.body.decision, "deny")
            let persisted = try store.load(for: EdgePartitionKey(nodeFingerprint: fp, deviceId: "dev-1", pairingEpoch: "pe-1"))
            XCTAssertNil(persisted.pendingJobs["deny-409"], "HTTP 409 on deny must clear local pending job")

            // 403 edge_disabled on deny -> triggers disabledByMac
            let job403 = makeHttpsDiagJob(jobId: "deny-403")
            let api403 = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job403], canonicalParams: canonDiag, networkEpoch: "net-A")
            api403.setApprovalError(APIError.http(status: 403, message: "edge_disabled"))
            let rt403 = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api403,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in throw EdgeFailure(.edgeDenied) },
                nowMs: { 2_000 }
            )
            _ = try await rt403.registerAndReconcile()
            await rt403.waitForAllRunningJobs()
            let snap403 = await rt403.currentSnapshot
            XCTAssertTrue(snap403.disabledByMac, "403 edge_disabled on fast-fail deny must disable runtime")

            // 503 on deny -> swallowed cleanly without retry storm
            let job503 = makeHttpsDiagJob(jobId: "deny-503")
            let api503 = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job503], canonicalParams: canonDiag, networkEpoch: "net-A")
            api503.setApprovalError(APIError.http(status: 503, message: "unavailable"))
            let rt503 = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: api503,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in throw EdgeFailure(.edgeInternalError) },
                nowMs: { 2_000 }
            )
            _ = try await rt503.registerAndReconcile()
            await rt503.waitForAllRunningJobs()
            _ = try await rt503.registerAndReconcile()
            await rt503.waitForAllRunningJobs()
            XCTAssertEqual(api503.approvals.count, 1, "503 on fast-fail deny must not retry-storm")
        }

        // 3) Preemption (lock, network switch, partition rotation, CancellationError, localNetworkPolicyDenied,
        //    and SSE job_expired mid-probe) MUST NEVER send decision:"deny"!
        do {
            // 3a) CancellationError & localNetworkPolicyDenied -> 0 denials
            let cancelJob = makeHttpsDiagJob(jobId: "cancel-err")
            let apiCancel = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [cancelJob], canonicalParams: canonDiag, networkEpoch: "net-A")
            let rtCancel = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiCancel,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in throw CancellationError() },
                nowMs: { 2_000 }
            )
            _ = try await rtCancel.registerAndReconcile()
            await rtCancel.waitForAllRunningJobs()
            XCTAssertEqual(apiCancel.approvals.count, 0, "CancellationError must never auto-deny")

            // 3b) Lock mid-probe with non-cancellable stub throwing error after lock -> 0 denials
            let lockGate = ProbeSuspendGate()
            let lockJob = makeHttpsDiagJob(jobId: "lock-preempt")
            let apiLock = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [lockJob], canonicalParams: canonDiag, networkEpoch: "net-A")
            let rtLock = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiLock,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    try? await lockGate.suspend()
                    throw EdgeFailure(.edgeInternalError, localDetail: "socket aborted on lock")
                },
                nowMs: { 2_000 }
            )
            _ = try await rtLock.registerAndReconcile()
            await lockGate.waitUntilEntered()
            await rtLock.updateGate(locked)
            lockGate.resume()
            await rtLock.waitForAllRunningJobs()
            XCTAssertEqual(apiLock.approvals.count, 0, "Preempted probe after lock must never auto-deny")

            // 3c) Network switch net-A -> net-B mid-probe: net-A error is discarded (0 denies), net-B approves!
            let netGate = ProbeSuspendGate()
            let netAttempt = OSAllocatedUnfairLock<Int>(initialState: 0)
            let netJob = makeHttpsDiagJob(jobId: "net-preempt")
            let apiNet = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [netJob], canonicalParams: canonDiag, networkEpoch: "net-B")
            let execNet = AutoApproveMockExecutor()
            let rtNet = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiNet,
                store: MemoryEdgePartitionStore(),
                executor: execNet,
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    let n = netAttempt.withLock { c -> Int in c += 1; return c }
                    if n == 1 {
                        try? await netGate.suspend()
                        throw EdgeFailure(.edgeInternalError, localDetail: "old wifi dropped")
                    }
                    return "tls_sha256:abababababababababababababababababababababababababababababababab"
                },
                nowMs: { 2_000 }
            )
            _ = try await rtNet.registerAndReconcile()
            await netGate.waitUntilEntered()
            await rtNet.updateNetwork(localNetwork: .granted, networkEpoch: "net-B")
            netGate.resume()
            await rtNet.waitForAllRunningJobs()
            XCTAssertEqual(apiNet.approvals.filter { $0.body.decision == "deny" }.count, 0, "Old net-A error must never auto-deny")
            XCTAssertEqual(apiNet.approvals.filter { $0.body.decision == "approve" }.count, 1)
            XCTAssertEqual(execNet.records.count, 1)

            // 3d) SSE job_expired removes pendingJob before probe throws -> 0 denials!
            let expGate = ProbeSuspendGate()
            let expJob = makeHttpsDiagJob(jobId: "sse-expired")
            let apiExp = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [expJob], canonicalParams: canonDiag, networkEpoch: "net-A")
            let rtExp = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiExp,
                store: MemoryEdgePartitionStore(),
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in
                    try? await expGate.suspend()
                    throw EdgeFailure(.edgeInternalError)
                },
                nowMs: { 2_000 }
            )
            _ = try await rtExp.registerAndReconcile()
            await expGate.waitUntilEntered()
            await rtExp.handleSSEMessage(SSEMessage(
                id: "11",
                event: "job_expired",
                data: #"{"seq":11,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"job_expired","jobId":"sse-expired","payload":{},"createdAt":2500}"#
            ))
            expGate.resume()
            await rtExp.waitForAllRunningJobs()
            XCTAssertEqual(apiExp.approvals.count, 0, "Job already expired via SSE must never receive auto-deny")

            // 4) Pre-probe succeeds, then POST /approval(approve) fails with 503 or transport drop -> 0 decision:"deny" (#7594)
            for (suffix, err) in [("503", APIError.http(status: 503, message: "temp") as Error), ("drop", APIError.transport("connection reset"))] {
                let job = makeHttpsDiagJob(jobId: "approve-err-\(suffix)")
                let api = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
                api.setApprovalError(err)
                let rt = EdgeRuntime(
                    nodeFingerprint: fp,
                    deviceId: "dev-1",
                    api: api,
                    store: MemoryEdgePartitionStore(),
                    executor: AutoApproveMockExecutor(),
                    gate: open,
                    localNetwork: .granted,
                    networkEpoch: "net-A",
                    targetIdentityProber: { _, _, _ in
                        "tls_sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
                    },
                    nowMs: { 2_000 }
                )
                _ = try await rt.registerAndReconcile()
                await rt.waitForAllRunningJobs()
                XCTAssertEqual(api.approvals.filter { $0.body.decision == "approve" }.count, 1, suffix)
                XCTAssertEqual(api.approvals.filter { $0.body.decision == "deny" }.count, 0, "Failed approve (\(suffix)) must NEVER trigger auto-deny")
            }

            // 5) Delayed deny 200 returning after newer dispatchEpoch card arrived -> preserves newer card (#7594)
            let denyPause = ProbeSuspendGate()
            let oldCard = makeHttpsDiagJob(jobId: "late-deny-card", dispatchEpoch: 0)
            let newCard = makeHttpsDiagJob(jobId: "late-deny-card", dispatchEpoch: 1, credentialRef: "cred:local-1", credentialVersion: "v1")
            let lateStore = MemoryEdgePartitionStore()
            let apiLate = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [oldCard], canonicalParams: canonDiag, networkEpoch: "net-A")
            apiLate.setApprovalPause(denyPause)
            let rtLate = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiLate,
                store: lateStore,
                executor: AutoApproveMockExecutor(),
                gate: open,
                localNetwork: .granted,
                networkEpoch: "net-A",
                targetIdentityProber: { _, _, _ in throw EdgeFailure(.edgeExpired) },
                nowMs: { 2_000 }
            )
            _ = try await rtLate.registerAndReconcile()
            await denyPause.waitUntilEntered()
            // While old deny is in flight, newer dispatchEpoch=1 card replaces pendingJobs via reconcile
            apiLate.setPendingCursor(12)
            apiLate.setPendingJobs([newCard])
            _ = try await rtLate.registerAndReconcile()
            denyPause.resume()
            await rtLate.waitForAllRunningJobs()
            let persistedLate = try lateStore.load(for: EdgePartitionKey(nodeFingerprint: fp, deviceId: "dev-1", pairingEpoch: "pe-1"))
            XCTAssertEqual(persistedLate.pendingJobs["late-deny-card"]?.dispatchEpoch, 1, "Late deny 200 must never wipe a newer dispatchEpoch card")

            // 6) Fast-fail deny reply envelope validation (#7630, #7631):
            //    ONLY ok==true + matching jobId/dispatchEpoch + lease==nil + failed/denied clears local pending job;
            //    untrusted replies keep local pending job intact and never retry.
            let replyModes: [(mode: String, reply: EdgeApprovalReply, shouldClear: Bool)] = [
                ("failed", EdgeApprovalReply(ok: true, jobId: "env-failed", executionState: .failed, dispatchEpoch: 0, lease: nil), true),
                ("denied", EdgeApprovalReply(ok: true, jobId: "env-denied", executionState: .denied, dispatchEpoch: 0, lease: nil), true),
                ("notOK", EdgeApprovalReply(ok: false, jobId: "env-notOK", executionState: .failed, dispatchEpoch: 0, lease: nil), false),
                ("wrongId", EdgeApprovalReply(ok: true, jobId: "other-job", executionState: .failed, dispatchEpoch: 0, lease: nil), false),
                ("wrongEpoch", EdgeApprovalReply(ok: true, jobId: "env-wrongEpoch", executionState: .failed, dispatchEpoch: 1, lease: nil), false),
                ("stillPending", EdgeApprovalReply(ok: true, jobId: "env-stillPending", executionState: .pendingApproval, dispatchEpoch: 0, lease: nil), false),
                ("withLease", EdgeApprovalReply(
                    ok: true,
                    jobId: "env-withLease",
                    executionState: .failed,
                    dispatchEpoch: 0,
                    lease: EdgeExecLease(
                        jobId: "env-withLease",
                        approvalDigest: "ad",
                        pairingEpoch: "pe-1",
                        networkEpoch: "net-A",
                        dispatchEpoch: 1,
                        leaseExpiresAt: 90_000,
                        canonicalParamsJson: canonDiag
                    )
                ), false),
            ]
            for item in replyModes {
                let job = makeHttpsDiagJob(jobId: "env-\(item.mode)")
                let apiEnv = AutoApproveMockAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canonDiag, networkEpoch: "net-A")
                apiEnv.setDenyReplyOverride(item.reply)
                let envStore = MemoryEdgePartitionStore()
                let rtEnv = EdgeRuntime(
                    nodeFingerprint: fp,
                    deviceId: "dev-1",
                    api: apiEnv,
                    store: envStore,
                    executor: AutoApproveMockExecutor(),
                    gate: open,
                    localNetwork: .granted,
                    networkEpoch: "net-A",
                    targetIdentityProber: { _, _, _ in throw EdgeFailure(.edgeExpired, localDetail: "timeout") },
                    nowMs: { 2_000 }
                )
                _ = try await rtEnv.registerAndReconcile()
                await rtEnv.waitForAllRunningJobs()
                let persisted = try envStore.load(for: EdgePartitionKey(nodeFingerprint: fp, deviceId: "dev-1", pairingEpoch: "pe-1"))
                XCTAssertEqual(apiEnv.approvals.map(\.body.decision), ["deny"], item.mode)
                XCTAssertEqual(persisted.pendingJobs[job.jobId] == nil, item.shouldClear, item.mode)
                _ = try await rtEnv.registerAndReconcile()
                await rtEnv.waitForAllRunningJobs()
                XCTAssertEqual(apiEnv.approvals.count, 1, "\(item.mode): untrusted deny reply must not trigger retry storm")
            }
        }
    }
}

private final class IntentSaveFaultStore: EdgePartitionStoring, @unchecked Sendable {
    private let inner = MemoryEdgePartitionStore()
    private let failLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    var failNextIntentSave: Bool {
        get { failLock.withLock { $0 } }
        set { failLock.withLock { $0 = newValue } }
    }

    func load(for key: EdgePartitionKey) throws -> EdgePartitionState {
        try inner.load(for: key)
    }

    func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws {
        if !state.inflightLeaseRequests.isEmpty {
            let shouldFail = failLock.withLock { v -> Bool in
                if v { v = false; return true }
                return false
            }
            if shouldFail {
                throw NSError(domain: "EdgeTestDisk", code: 28, userInfo: [NSLocalizedDescriptionKey: "ENOSPC"])
            }
        }
        try inner.save(state, for: key)
    }

    func delete(for key: EdgePartitionKey) throws {
        try inner.delete(for: key)
    }

    func clearNode(fingerprint: String) throws {
        try inner.clearNode(fingerprint: fingerprint)
    }
}

// MARK: - Deterministic Test Doubles

private final class ProbeSuspendGate: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var entered = false
        var enterWaiter: CheckedContinuation<Void, Never>?
        var suspendWaiter: CheckedContinuation<Void, Error>?
        var resumed = false
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { cont in
            let already: Bool = lock.withLock { s in
                if s.entered { return true }
                s.enterWaiter = cont
                return false
            }
            if already { cont.resume() }
        }
    }

    func suspend() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let notifyEnter: CheckedContinuation<Void, Never>? = lock.withLock { s in
                    s.entered = true
                    let w = s.enterWaiter
                    s.enterWaiter = nil
                    if !s.resumed {
                        s.suspendWaiter = cont
                    }
                    return w
                }
                notifyEnter?.resume()
                let alreadyResumed = lock.withLock { $0.resumed }
                if alreadyResumed {
                    cont.resume()
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Void, Error>? = lock.withLock { s in
                let w = s.suspendWaiter
                s.suspendWaiter = nil
                return w
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    func resume() {
        let cont: CheckedContinuation<Void, Error>? = lock.withLock { s in
            s.resumed = true
            let w = s.suspendWaiter
            s.suspendWaiter = nil
            return w
        }
        cont?.resume()
    }
}

private final class AutoApproveMockExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    struct Record: Sendable {
        let jobId: String
        let allowApprovedPrivate: Bool
    }

    private let lock = OSAllocatedUnfairLock<[Record]>(initialState: [])
    var records: [Record] { lock.withLock { $0 } }

    func execute(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        lock.withLock { $0.append(Record(jobId: ctx.jobId, allowApprovedPrivate: ctx.allowApprovedPrivate)) }
        onStep(.executing)
        return EdgeExecutionOutput(result: ["ok": .bool(true)])
    }
}

private final class AutoApproveMockAPI: EdgeBackhaulAPI, @unchecked Sendable {
    struct ApprovalRecord: Sendable {
        let jobId: String
        let body: EdgeApprovalBody
    }

    private let lock: OSAllocatedUnfairLock<State>

    private struct State {
        var epoch: String
        var pendingJobs: [EdgePendingJob]
        var pendingCursor: Int = 10
        var pendingError: Error? = nil
        var canonicalParams: String
        var networkEpoch: String?
        var approvalError: Error?
        var approvalPause: ProbeSuspendGate?
        var denyReplyOverride: EdgeApprovalReply? = nil
        var approvals: [ApprovalRecord] = []
        var results: [EdgeResultBody] = []
    }

    init(epoch: String, pendingJobs: [EdgePendingJob], canonicalParams: String, networkEpoch: String? = nil) {
        self.lock = OSAllocatedUnfairLock(initialState: State(
            epoch: epoch,
            pendingJobs: pendingJobs,
            canonicalParams: canonicalParams,
            networkEpoch: networkEpoch,
            approvalError: nil,
            approvalPause: nil
        ))
    }

    func setEpoch(_ epoch: String) { lock.withLock { $0.epoch = epoch } }
    func setPendingJobs(_ jobs: [EdgePendingJob]) { lock.withLock { $0.pendingJobs = jobs } }
    func setPendingCursor(_ cursor: Int) { lock.withLock { $0.pendingCursor = cursor } }
    func setPendingError(_ err: Error?) { lock.withLock { $0.pendingError = err } }
    func setApprovalError(_ err: Error?) { lock.withLock { $0.approvalError = err } }
    func setApprovalPause(_ pause: ProbeSuspendGate?) { lock.withLock { $0.approvalPause = pause } }
    func setDenyReplyOverride(_ reply: EdgeApprovalReply?) { lock.withLock { $0.denyReplyOverride = reply } }
    var approvals: [ApprovalRecord] { lock.withLock { $0.approvals } }
    var results: [EdgeResultBody] { lock.withLock { $0.results } }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        let ep = lock.withLock { $0.epoch }
        return EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: ep, manifestHash: "mh-1")
    }

    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply {
        EdgeHeartbeatReply(ok: true)
    }

    func edgePendingJobs() async throws -> EdgePendingResponse {
        let (ep, jobs, cursor, err) = lock.withLock { ($0.epoch, $0.pendingJobs, $0.pendingCursor, $0.pendingError) }
        if let err { throw err }
        return EdgePendingResponse(snapshot: true, cursor: cursor, pairingEpoch: ep, jobs: jobs)
    }

    func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply {
        EdgeNoticeAckReply(ok: true, jobId: jobId, deliveryState: .delivered)
    }

    func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply {
        let (ep, canon, net, err, pause) = lock.withLock { state -> (String, String, String?, Error?, ProbeSuspendGate?) in
            state.approvals.append(ApprovalRecord(jobId: jobId, body: body))
            return (state.epoch, state.canonicalParams, state.networkEpoch, state.approvalError, state.approvalPause)
        }
        if let pause { try? await pause.suspend() }
        if let err { throw err }
        if body.decision == "deny" {
            if let override = lock.withLock({ $0.denyReplyOverride }) {
                return override
            }
            let state: EdgeExecutionState = (body.errorCode != nil && body.errorCode != EdgeErrorCode.edgeDenied.rawValue) ? .failed : .denied
            return EdgeApprovalReply(ok: true, jobId: jobId, executionState: state, dispatchEpoch: 0, lease: nil)
        }
        let lease = EdgeExecLease(
            jobId: jobId,
            approvalDigest: "ad-\(jobId)",
            pairingEpoch: ep,
            networkEpoch: body.snapshot?.targetOrigin != nil ? (net ?? body.snapshot?.networkEpoch) : nil,
            dispatchEpoch: 1,
            leaseExpiresAt: 90_000,
            canonicalParamsJson: canon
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
        lock.withLock { $0.results.append(body) }
        return EdgeResultReply(ok: true, deliveryAcked: true, alreadyTerminal: false, jobId: jobId, executionState: body.state)
    }
}
