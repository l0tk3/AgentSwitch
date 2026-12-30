import Foundation
import os
import XCTest
@testable import AgentSwitchKit

final class EdgeSovereignTests: XCTestCase {
    private let fpA = String(repeating: "a1", count: 32)
    private let fpB = String(repeating: "b2", count: 32)

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.agentswitch.tests.edge-sovereign.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    private func makeServer(name: String, fp: String, deviceId: String) -> ServerProfile {
        ServerProfile(
            name: name,
            port: 4713,
            fingerprint: fp,
            lan: ["192.168.1.10"],
            tailnet: [],
            bonjour: name,
            deviceId: deviceId,
            pairedAt: Date()
        )
    }

    // MARK: - 1. Per-Node Allow-List Isolation & Fail-Closed Upgrade

    func testPerNodeIsolation_EnablingNodeADoesNotEnableNodeB() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let list = EdgeNodeAllowList(store: UserDefaultsEdgeNodeAllowListStore(defaults: defaults))
        let macA = makeServer(name: "Mac A", fp: fpA, deviceId: "dev-a")
        let macB = makeServer(name: "Mac B", fp: fpB, deviceId: "dev-b")

        XCTAssertFalse(list.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertFalse(list.isEnabled(fingerprint: fpB, deviceId: "dev-b"))
        XCTAssertEqual(list.enabledCount(among: [macA, macB]), 0)

        // Enable Node A with uppercase/whitespace fingerprint to verify normalization
        list.setEnabled(true, fingerprint: "  \(fpA.uppercased()) \n", deviceId: "dev-a")

        XCTAssertTrue(list.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertFalse(list.isEnabled(fingerprint: fpB, deviceId: "dev-b"))
        XCTAssertEqual(list.enabledCount(among: [macA, macB]), 1)

        // Persists across reloads
        let reloaded = EdgeNodeAllowList(store: UserDefaultsEdgeNodeAllowListStore(defaults: defaults))
        XCTAssertTrue(reloaded.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertFalse(reloaded.isEnabled(fingerprint: fpB, deviceId: "dev-b"))
    }

    func testFailClosedUpgrade_LegacyGlobalEdgeToolsEnabledIsIgnored() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Simulate legacy global setting ON before upgrade
        defaults.set(true, forKey: "edgeToolsEnabled")

        let list = EdgeNodeAllowList(store: UserDefaultsEdgeNodeAllowListStore(defaults: defaults))
        let macA = makeServer(name: "Mac A", fp: fpA, deviceId: "dev-a")
        let macB = makeServer(name: "Mac B", fp: fpB, deviceId: "dev-b")

        XCTAssertFalse(list.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertFalse(list.isEnabled(fingerprint: fpB, deviceId: "dev-b"))
        XCTAssertEqual(list.enabledCount(among: [macA, macB]), 0)
    }

    func testDeviceIdMismatchOnRePairStaysOff() {
        let list = EdgeNodeAllowList(store: MemoryEdgeNodeAllowListStore())
        list.setEnabled(true, fingerprint: fpA, deviceId: "dev-old")

        XCTAssertTrue(list.isEnabled(fingerprint: fpA, deviceId: "dev-old"))
        XCTAssertFalse(list.isEnabled(fingerprint: fpA, deviceId: "dev-repaired"))

        let repairedServer = makeServer(name: "Mac A", fp: fpA, deviceId: "dev-repaired")
        XCTAssertEqual(list.enabledCount(among: [repairedServer]), 0)
        XCTAssertEqual(
            list.reconcilePairingEpoch("pe-1", fingerprint: fpA, deviceId: "dev-repaired"),
            .notEnabled
        )
    }

    func testPairingEpochBindMatchAndRotationReset() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let list = EdgeNodeAllowList(store: UserDefaultsEdgeNodeAllowListStore(defaults: defaults))
        list.setEnabled(true, fingerprint: fpA, deviceId: "dev-a")
        XCTAssertNil(list.entry(for: fpA)?.pairingEpoch)

        // First registration binds epoch
        XCTAssertEqual(
            list.reconcilePairingEpoch("pe-1", fingerprint: fpA, deviceId: "dev-a"),
            .bound("pe-1")
        )
        XCTAssertEqual(list.entry(for: fpA)?.pairingEpoch, "pe-1")
        XCTAssertTrue(list.isEnabled(fingerprint: fpA, deviceId: "dev-a"))

        // Same epoch matches
        XCTAssertEqual(
            list.reconcilePairingEpoch("pe-1", fingerprint: fpA, deviceId: "dev-a"),
            .matched("pe-1")
        )

        // Epoch rotation immediately resets enabled = false and clears pairingEpoch durably
        XCTAssertEqual(
            list.reconcilePairingEpoch("pe-2", fingerprint: fpA, deviceId: "dev-a"),
            .rotated(previous: "pe-1", observed: "pe-2")
        )
        XCTAssertFalse(list.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertNil(list.entry(for: fpA)?.pairingEpoch)

        // Verify persisted on reload
        let reloaded = EdgeNodeAllowList(store: UserDefaultsEdgeNodeAllowListStore(defaults: defaults))
        XCTAssertFalse(reloaded.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertNil(reloaded.entry(for: fpA)?.pairingEpoch)
    }

    func testForgetPurgesAllowListAndPartitionStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-sovereign-forget-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let partStore = FileEdgePartitionStore(directory: dir)
        let allowList = EdgeNodeAllowList(store: MemoryEdgeNodeAllowListStore())

        allowList.setEnabled(true, fingerprint: fpA, deviceId: "dev-a")
        allowList.setEnabled(true, fingerprint: fpB, deviceId: "dev-b")

        let keyA = EdgePartitionKey(nodeFingerprint: fpA, deviceId: "dev-a", pairingEpoch: "pe-a")
        let keyB = EdgePartitionKey(nodeFingerprint: fpB, deviceId: "dev-b", pairingEpoch: "pe-b")
        var stateA = EdgePartitionState(); stateA.cursor = 42
        var stateB = EdgePartitionState(); stateB.cursor = 99
        try partStore.save(stateA, for: keyA)
        try partStore.save(stateB, for: keyB)

        // Forget Node A
        allowList.remove(fingerprint: fpA)
        try partStore.clearNode(fingerprint: fpA)

        XCTAssertNil(allowList.entry(for: fpA))
        XCTAssertFalse(allowList.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertEqual(try partStore.load(for: keyA).cursor, 0)

        // Node B stays intact
        XCTAssertTrue(allowList.isEnabled(fingerprint: fpB, deviceId: "dev-b"))
        XCTAssertEqual(try partStore.load(for: keyB).cursor, 99)
    }

    func testFilePartitionStoreClearNodeFullFingerprintIsolation_SamePrefixPreserved() throws {
        // Directly covers #7239 / NodeCleanup7191: two distinct 64-hex fingerprints sharing the first 16 chars
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-prefix-iso-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FileEdgePartitionStore(directory: dir)
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "a", count: 16) + String(repeating: "c", count: 48)
        let p1 = EdgePartitionKey(nodeFingerprint: a, deviceId: "a1", pairingEpoch: "p1")
        let p2 = EdgePartitionKey(nodeFingerprint: a, deviceId: "a2", pairingEpoch: "p2")
        let other = EdgePartitionKey(nodeFingerprint: b, deviceId: "b1", pairingEpoch: "p3")

        for (i, key) in [p1, p2, other].enumerated() {
            var state = EdgePartitionState()
            state.cursor = i + 1
            state.completedJobIds = ["fixture-\(i)"]
            try store.save(state, for: key)
        }

        try store.clearNode(fingerprint: " \(a.uppercased())\n")
        XCTAssertEqual(try store.load(for: p1).cursor, 0)
        XCTAssertEqual(try store.load(for: p2).cursor, 0)
        XCTAssertEqual(try store.load(for: other).cursor, 3)
        XCTAssertEqual(try store.load(for: other).completedJobIds, ["fixture-2"])
    }

    func testInvalidateNowPreventsPostForgetStaleWriteback() async throws {
        // Directly covers #7239: if forget() runs while `/pending` is suspended in flight,
        // the late response MUST NOT write the forgotten node's partition file back to disk.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-forget-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = FileEdgePartitionStore(directory: dir)
        let api = SuspendedPendingBackhaulAPI(epoch: "pe-1")
        let rt = EdgeRuntime(
            nodeFingerprint: fpA,
            deviceId: "dev-a",
            api: api,
            store: store,
            executor: NoopEdgeExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-1"
        )

        let task = Task { try? await rt.registerAndReconcile() }
        await api.waitUntilPendingSuspended()

        // Simulate AppModel.forget(): synchronously invalidate + clear node storage while `/pending` is in flight
        rt.invalidateNow()
        try store.clearNode(fingerprint: fpA)

        // Release late `/pending` response
        api.resumePending()
        _ = await task.value

        let key = EdgePartitionKey(nodeFingerprint: fpA, deviceId: "dev-a", pairingEpoch: "pe-1")
        XCTAssertEqual(try store.load(for: key).cursor, 0, "Late response after forget() must not resurrect partition file")
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.isEmpty, "No partition files should be written back after forget()")
    }

    func testColdStartRegisterPendingEpochMismatchResetsAllowListAndStops() async throws {
        // Covers #7248 ①: cold start (`partitionKey == nil`) where `/register` returns P1 and `/pending` returns P2
        let allowList = EdgeNodeAllowList(store: MemoryEdgeNodeAllowListStore())
        let fp = fpA
        allowList.setEnabled(true, fingerprint: fp, deviceId: "dev-a")

        let api = MockEpochBackhaulAPI(registerEpoch: "P1", pendingEpoch: "P2")
        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-a",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: NoopEdgeExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-1",
            onVerifyPairingEpoch: { observed in
                switch allowList.reconcilePairingEpoch(observed, fingerprint: fp, deviceId: "dev-a") {
                case .bound, .matched: return true
                case .rotated, .notEnabled: return false
                }
            }
        )

        let first = try? await rt.registerAndReconcile()
        XCTAssertNil(first)
        XCTAssertFalse(allowList.isEnabled(fingerprint: fp, deviceId: "dev-a"))
        XCTAssertNil(allowList.entry(for: fp)?.pairingEpoch)
        let snap = await rt.currentSnapshot
        XCTAssertFalse(snap.canAcceptNewJob)
        XCTAssertEqual(snap.backhaulReady, .offline)

        // Subsequent reconcile must be rejected immediately (zero extra `/pending` calls)
        let second = try? await rt.registerAndReconcile()
        XCTAssertNil(second)
        XCTAssertEqual(api.pendingCalls, 1)
    }

    func testInvalidateNowBlocksRegisterPendingAndAllowListMutation() async throws {
        // Covers #7248 ②: synchronous `invalidateNow()` immediately blocks new `registerAndReconcile()` calls
        let allowList = EdgeNodeAllowList(store: MemoryEdgeNodeAllowListStore())
        let fp = fpA
        allowList.setEnabled(true, fingerprint: fp, deviceId: "dev-a")

        let api = MockEpochBackhaulAPI(registerEpoch: "P1", pendingEpoch: "P1")
        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-a",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: NoopEdgeExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-1",
            onVerifyPairingEpoch: { observed in
                switch allowList.reconcilePairingEpoch(observed, fingerprint: fp, deviceId: "dev-a") {
                case .bound, .matched: return true
                case .rotated, .notEnabled: return false
                }
            }
        )

        rt.invalidateNow()
        let out = try? await rt.registerAndReconcile()
        XCTAssertNil(out)
        XCTAssertEqual(api.registerCalls, 0)
        XCTAssertEqual(api.pendingCalls, 0)
        XCTAssertNil(allowList.entry(for: fp)?.pairingEpoch)
    }

    func testLegacyUnownedSamePrefixPartitionPreservedOnClearNode() throws {
        // Covers #7248 ③: legacy file lacking `ownerFingerprint` (or unreadable) sharing 16-char prefix with A is NOT deleted on clearNode(A)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-legacy-iso-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let store = FileEdgePartitionStore(directory: dir)
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "a", count: 16) + String(repeating: "b", count: 48)
        let keyB = EdgePartitionKey(nodeFingerprint: b, deviceId: "dev-b", pairingEpoch: "P1")

        // Write a legacy v1.8.0-format file for B without `ownerFingerprint`
        var legacyState = EdgePartitionState()
        legacyState.cursor = 17
        let legacyURL = dir.appendingPathComponent("\(String(b.prefix(16)))-\(keyB.storageId).json")
        try JSONEncoder().encode(legacyState).write(to: legacyURL)
        XCTAssertEqual(try store.load(for: keyB).cursor, 17)

        // Clearing A must NOT delete B's legacy file
        try store.clearNode(fingerprint: a)
        XCTAssertEqual(try store.load(for: keyB).cursor, 17)

        // Saving B migrates it to the full-hash filename and removes legacy file cleanly
        legacyState.cursor = 21
        try store.save(legacyState, for: keyB)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        XCTAssertEqual(try store.load(for: keyB).cursor, 21)

        // Clearing B now removes B cleanly
        try store.clearNode(fingerprint: b)
        XCTAssertEqual(try store.load(for: keyB).cursor, 0)
    }

    // MARK: - 2. EdgeRuntime Pairing-Epoch Rotation Gate (Zero Post-Rotation Acceptance)

    func testEdgeRuntimeBindsFirstEpochThenStopsImmediatelyOnRotationWithZeroPostRotationCalls() async throws {
        let allowList = EdgeNodeAllowList(store: MemoryEdgeNodeAllowListStore())
        allowList.setEnabled(true, fingerprint: fpA, deviceId: "dev-a")

        let api = MockEpochBackhaulAPI(epoch: "pe-1")
        let store = MemoryEdgePartitionStore()
        let executor = NoopEdgeExecutor()

        let fp = fpA
        let makeRuntime: () -> EdgeRuntime = {
            EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-a",
                api: api,
                store: store,
                executor: executor,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted,
                networkEpoch: "net-1",
                onVerifyPairingEpoch: { observed in
                    switch allowList.reconcilePairingEpoch(observed, fingerprint: fp, deviceId: "dev-a") {
                    case .bound, .matched: return true
                    case .rotated, .notEnabled: return false
                    }
                }
            )
        }

        // First registration binds "pe-1"
        let rt1 = makeRuntime()
        let cursor = try await rt1.registerAndReconcile()
        XCTAssertEqual(cursor, 5)
        XCTAssertEqual(allowList.entry(for: fpA)?.pairingEpoch, "pe-1")
        XCTAssertTrue(allowList.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertEqual(api.pendingCalls, 1)

        // Server rotates pairingEpoch to "pe-2"
        api.setEpoch("pe-2")
        api.resetCounts()

        let rt2 = makeRuntime()
        do {
            _ = try await rt2.registerAndReconcile()
            XCTFail("Expected registerAndReconcile to fail closed on pairingEpoch rotation")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }

        // Zero post-rotation /pending, notice-ack, or claim calls!
        XCTAssertEqual(api.pendingCalls, 0)
        XCTAssertEqual(api.noticeAckCalls, 0)
        XCTAssertEqual(api.claimCalls, 0)

        // Allow-list durably flipped OFF & cleared pairingEpoch
        XCTAssertFalse(allowList.isEnabled(fingerprint: fpA, deviceId: "dev-a"))
        XCTAssertNil(allowList.entry(for: fpA)?.pairingEpoch)

        let snap = await rt2.currentSnapshot
        XCTAssertFalse(snap.canAcceptNewJob)
        XCTAssertEqual(snap.backhaulReady, .offline)
        XCTAssertTrue(snap.pendingApprovals.isEmpty)
    }

    // MARK: - 3. Remote Mac Local-Approvals Contract, 11-Field Snapshot, grantTtlSec Omission & 403/404 Isolation

    func testRemoteLocalApproval11FieldSnapshotPassThroughAndOmittedGrantTtlSec() async throws {
        let nowMs: Int64 = 1_735_560_000_000
        let sampleJSON = """
        {
          "enabled": true,
          "pending": [
            {
              "jobId": "job-local-1",
              "providerId": "local",
              "capabilityId": "pc.net.diag",
              "effectiveRisk": "observe",
              "targetOrigin": "https://192.168.1.20:8443",
              "targetIdentity": "tls_sha256:abcdef0123456789",
              "method": "GET",
              "canonicalActionPath": "pc.net.diag:https://192.168.1.20:8443/very/long/untouched/path",
              "impactSummary": "Run local diagnostic",
              "credentialRef": "none",
              "credentialVersion": "none",
              "requesterScope": "local:terminal:abc:se-1",
              "requesterHandle": "@agentswitch-dev-agy",
              "pairingEpoch": "local",
              "manifestHash": "mh-1234567890",
              "paramsDigest": "pd-9876543210",
              "createdAt": \(nowMs),
              "deadlineAt": \(nowMs + 60_000),
              "allowApprovedPrivate": false,
              "readOnlyUnverified": true
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(EdgeLocalApprovalsPendingReply.self, from: Data(sampleJSON.utf8))
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.pending.count, 1)
        let item = decoded.pending[0]

        let api = MockLocalApprovalsAPI(pendingResult: .success(decoded))
        let outcome = await EdgeRemoteLocalApprovalsService.approveOnce(
            api: api,
            item: item,
            allowApprovedPrivate: true
        )
        guard case .decided(let reply) = outcome else {
            return XCTFail("Expected .decided, got \(outcome)")
        }
        XCTAssertTrue(reply.ok)
        XCTAssertEqual(reply.jobId, "job-local-1")

        // Inspect exact encoded wire JSON
        let sentBody = try XCTUnwrap(api.lastDecisionBody)
        let encodedData = try JSONEncoder().encode(sentBody)
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: encodedData) as? [String: Any])

        XCTAssertEqual(wire["decision"] as? String, "approve")
        XCTAssertNil(wire["grantTtlSec"], "grantTtlSec MUST be omitted for one-time approval")
        XCTAssertEqual(wire["allowApprovedPrivate"] as? Bool, true)
        XCTAssertEqual(wire["targetIdentity"] as? String, "tls_sha256:abcdef0123456789")

        let snap = try XCTUnwrap(wire["snapshot"] as? [String: Any])
        XCTAssertEqual(snap.count, 11, "Frozen snapshot must carry exact 11 fields")
        XCTAssertEqual(snap["capabilityId"] as? String, "pc.net.diag")
        XCTAssertEqual(snap["manifestHash"] as? String, "mh-1234567890")
        XCTAssertEqual(snap["paramsDigest"] as? String, "pd-9876543210")
        XCTAssertEqual(snap["effectiveRisk"] as? String, "observe")
        XCTAssertEqual(snap["requesterScope"] as? String, "local:terminal:abc:se-1")
        XCTAssertEqual(snap["targetOrigin"] as? String, "https://192.168.1.20:8443")
        XCTAssertEqual(snap["method"] as? String, "GET")
        XCTAssertEqual(snap["canonicalActionPath"] as? String, "pc.net.diag:https://192.168.1.20:8443/very/long/untouched/path")
        XCTAssertEqual(snap["credentialRef"] as? String, "none")
        XCTAssertEqual(snap["credentialVersion"] as? String, "none")
        XCTAssertEqual(snap["pairingEpoch"] as? String, "local")
    }

    func testRemoteLocalApprovalSnapshotEncodesExplicitNullsAndRejectsZeroTtl() throws {
        let item = EdgeLocalPendingApproval(
            jobId: "job-null-fields",
            capabilityId: "pc.net.path",
            effectiveRisk: .observe,
            targetOrigin: nil,
            targetIdentity: nil,
            method: nil,
            canonicalActionPath: "pc.net.path:local",
            impactSummary: "Observe network path",
            requesterScope: "local:terminal:1",
            manifestHash: "mh-1",
            paramsDigest: "pd-1",
            createdAt: 1000,
            deadlineAt: 61000
        )

        // Even if 0 is passed defensively, grantTtlSec must be omitted (Zod min(1))
        let req = EdgeLocalApprovalDecisionRequest.approve(item: item, grantTtlSec: 0, allowApprovedPrivate: false)
        let data = try JSONEncoder().encode(req)
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(wire["grantTtlSec"])

        let snap = try XCTUnwrap(wire["snapshot"] as? [String: Any])
        XCTAssertEqual(snap.count, 11)
        XCTAssertTrue(snap["targetOrigin"] is NSNull, "targetOrigin must be explicit JSON null, not omitted")
        XCTAssertTrue(snap["method"] is NSNull, "method must be explicit JSON null, not omitted")
    }

    func testRemoteLocalApprovals403And404HandledQuietlyAndFiltersLocalOnly() async throws {
        let api403 = MockLocalApprovalsAPI(pendingResult: .failure(APIError.http(status: 403, message: "edge_disabled")))
        let out403 = try await EdgeRemoteLocalApprovalsService.fetchPending(api: api403)
        XCTAssertEqual(out403, .disabledOrUnsupported(status: 403))

        let api404 = MockLocalApprovalsAPI(pendingResult: .failure(APIError.http(status: 404, message: "not found")))
        let out404 = try await EdgeRemoteLocalApprovalsService.fetchPending(api: api404)
        XCTAssertEqual(out404, .disabledOrUnsupported(status: 404))

        let api401 = MockLocalApprovalsAPI(pendingResult: .failure(APIError.unauthorized))
        let out401 = try await EdgeRemoteLocalApprovalsService.fetchPending(api: api401)
        XCTAssertEqual(out401, .unauthorized)

        // Defense-in-depth: filters out any non-local providerId
        let localItem = EdgeLocalPendingApproval(
            jobId: "j-local",
            providerId: "local",
            capabilityId: "pc.net.diag",
            effectiveRisk: .observe,
            canonicalActionPath: "pc.net.diag",
            impactSummary: "local",
            requesterScope: "local:t1",
            manifestHash: "mh",
            paramsDigest: "pd",
            createdAt: 1,
            deadlineAt: 2
        )
        let mobileItem = EdgeLocalPendingApproval(
            jobId: "j-mobile",
            providerId: "device:phone-1",
            capabilityId: "mobile.net.path",
            effectiveRisk: .observe,
            canonicalActionPath: "mobile.net.path",
            impactSummary: "mobile",
            requesterScope: "local:t1",
            manifestHash: "mh",
            paramsDigest: "pd",
            createdAt: 1,
            deadlineAt: 2
        )
        let apiMixed = MockLocalApprovalsAPI(
            pendingResult: .success(EdgeLocalApprovalsPendingReply(enabled: true, pending: [localItem, mobileItem]))
        )
        let outMixed = try await EdgeRemoteLocalApprovalsService.fetchPending(api: apiMixed)
        XCTAssertEqual(outMixed, .items([localItem]))
    }

    func testRemoteLocalApprovalDecisionErrorClassifications() async {
        let item = EdgeLocalPendingApproval(
            jobId: "j-stale",
            capabilityId: "pc.net.diag",
            effectiveRisk: .observe,
            canonicalActionPath: "pc.net.diag",
            impactSummary: "diag",
            requesterScope: "local:t1",
            manifestHash: "mh",
            paramsDigest: "pd",
            createdAt: 1,
            deadlineAt: 2
        )

        let apiStale = MockLocalApprovalsAPI(
            decisionResult: .failure(APIError.http(status: 409, message: "edge_stale_epoch"))
        )
        let resStale = await EdgeRemoteLocalApprovalsService.approveOnce(api: apiStale, item: item)
        XCTAssertEqual(resStale, .stale(.edgeStaleEpoch))

        let apiExpired = MockLocalApprovalsAPI(
            decisionResult: .failure(APIError.http(status: 409, message: "edge_expired"))
        )
        let resExpired = await EdgeRemoteLocalApprovalsService.approveOnce(api: apiExpired, item: item)
        XCTAssertEqual(resExpired, .stale(.edgeExpired))

        let apiDisabled = MockLocalApprovalsAPI(
            decisionResult: .failure(APIError.http(status: 403, message: "edge_disabled"))
        )
        let resDisabled = await EdgeRemoteLocalApprovalsService.deny(api: apiDisabled, item: item)
        XCTAssertEqual(resDisabled, .disabled)

        let apiUnauth = MockLocalApprovalsAPI(decisionResult: .failure(APIError.unauthorized))
        let resUnauth = await EdgeRemoteLocalApprovalsService.deny(api: apiUnauth, item: item)
        XCTAssertEqual(resUnauth, .unauthorized)
    }

    func testRealDaemonField7191PendingSamplesRoundTrip() throws {
        // Exact Daemon 07b11db8 output shapes from Field7191.json (#7225, #7226, #7231)
        let json = """
        {
          "enabled": true,
          "pending": [
            {
              "jobId": "ejob_d9c650e3-5b2",
              "providerId": "local",
              "capabilityId": "pc.net.http",
              "effectiveRisk": "mutating",
              "targetOrigin": "https://device.example.test",
              "targetIdentity": null,
              "method": "GET",
              "canonicalActionPath": "GET /status",
              "impactSummary": "PC Scoped HTTP(S) Request (mutating)",
              "credentialRef": "none",
              "credentialVersion": "none",
              "requesterScope": "local:terminal:sample:session",
              "requesterHandle": null,
              "pairingEpoch": "local-5124c239c8f8df49",
              "manifestHash": "9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0",
              "paramsDigest": "d533f995ae8690f94f971ba22e3f3ceeb16e4aa68919d08edfdcb2a9d1ed71f0",
              "createdAt": 1798640891564,
              "deadlineAt": 1798640951564,
              "allowApprovedPrivate": false,
              "readOnlyUnverified": true
            },
            {
              "jobId": "ejob_4a53708d-6b1",
              "providerId": "local",
              "capabilityId": "pc.net.diag",
              "effectiveRisk": "scoped_read",
              "targetOrigin": "https://printer.example.test",
              "targetIdentity": null,
              "method": null,
              "canonicalActionPath": "pc.net.diag",
              "impactSummary": "PC Network Diagnostic (scoped_read)",
              "credentialRef": "none",
              "credentialVersion": "none",
              "requesterScope": "local:terminal:sample:session",
              "requesterHandle": null,
              "pairingEpoch": "local-5124c239c8f8df49",
              "manifestHash": "9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0",
              "paramsDigest": "ecb592976fbd6f2b85159238d47ccdf6321a064d2ca9dd349fe4bc22462e3d0a",
              "createdAt": 1798640891563,
              "deadlineAt": 1798640951563,
              "allowApprovedPrivate": false
            }
          ]
        }
        """
        let reply = try JSONDecoder().decode(EdgeLocalApprovalsPendingReply.self, from: Data(json.utf8))
        XCTAssertEqual(reply.pending.count, 2)

        let httpItem = reply.pending[0]
        XCTAssertEqual(httpItem.effectiveRisk, .mutating)
        XCTAssertEqual(httpItem.readOnlyUnverified, true)
        XCTAssertEqual(httpItem.pairingEpoch, "local-5124c239c8f8df49")

        let diagItem = reply.pending[1]
        XCTAssertNil(diagItem.method)
        XCTAssertNil(diagItem.readOnlyUnverified)
        XCTAssertEqual(diagItem.pairingEpoch, "local-5124c239c8f8df49")

        let req = EdgeLocalApprovalDecisionRequest.approve(item: diagItem, grantTtlSec: nil, allowApprovedPrivate: false)
        let encoded = try JSONEncoder().encode(req)
        let wire = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(wire["grantTtlSec"])
        let snap = try XCTUnwrap(wire["snapshot"] as? [String: Any])
        XCTAssertEqual(snap.count, 11)
        XCTAssertTrue(snap["method"] is NSNull, "pc.net.diag snapshot must preserve explicit method: null")
        XCTAssertEqual(snap["pairingEpoch"] as? String, "local-5124c239c8f8df49")
        XCTAssertEqual(snap["targetOrigin"] as? String, "https://printer.example.test")
    }
}

// MARK: - Test Doubles

private final class MockEpochBackhaulAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var registerEpoch: String = "pe-1"
        var pendingEpoch: String = "pe-1"
        var registerCalls = 0
        var pendingCalls = 0
        var noticeAckCalls = 0
        var claimCalls = 0
    }

    init(epoch: String) {
        lock.withLock {
            $0.registerEpoch = epoch
            $0.pendingEpoch = epoch
        }
    }

    init(registerEpoch: String, pendingEpoch: String) {
        lock.withLock {
            $0.registerEpoch = registerEpoch
            $0.pendingEpoch = pendingEpoch
        }
    }

    func setEpoch(_ epoch: String) {
        lock.withLock {
            $0.registerEpoch = epoch
            $0.pendingEpoch = epoch
        }
    }

    func resetCounts() {
        lock.withLock {
            $0.registerCalls = 0
            $0.pendingCalls = 0
            $0.noticeAckCalls = 0
            $0.claimCalls = 0
        }
    }

    var registerCalls: Int { lock.withLock { $0.registerCalls } }
    var pendingCalls: Int { lock.withLock { $0.pendingCalls } }
    var noticeAckCalls: Int { lock.withLock { $0.noticeAckCalls } }
    var claimCalls: Int { lock.withLock { $0.claimCalls } }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        let ep = lock.withLock { state -> String in
            state.registerCalls += 1
            return state.registerEpoch
        }
        return EdgeRegisteredProvider(providerId: "device:dev-a", pairingEpoch: ep, manifestHash: "mh-1")
    }

    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply {
        EdgeHeartbeatReply(ok: true)
    }

    func edgePendingJobs() async throws -> EdgePendingResponse {
        let ep = lock.withLock { state -> String in
            state.pendingCalls += 1
            return state.pendingEpoch
        }
        return EdgePendingResponse(snapshot: true, cursor: 5, pairingEpoch: ep, jobs: [])
    }

    func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply {
        lock.withLock { $0.noticeAckCalls += 1 }
        return EdgeNoticeAckReply(ok: true, jobId: jobId, deliveryState: .delivered)
    }

    func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply {
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply {
        lock.withLock { $0.claimCalls += 1 }
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply {
        EdgeProgressReply(ok: true, jobId: jobId, executionState: .running, lastCompletedStep: step.rawValue)
    }

    func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply {
        EdgeResultReply(ok: true, deliveryAcked: true, alreadyTerminal: false, jobId: jobId, executionState: body.state)
    }
}

private final class NoopEdgeExecutor: EdgeCapabilityExecuting, Sendable {
    func execute(
        _ ctx: EdgeExecutionContext,
        onStep: @escaping @Sendable (EdgeProgressStep) -> Void
    ) async throws -> EdgeExecutionOutput {
        EdgeExecutionOutput(result: [:], targetReachable: nil)
    }
}

private final class MockLocalApprovalsAPI: EdgeLocalApprovalsAPI, @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<State>

    private struct State {
        var pendingResult: Result<EdgeLocalApprovalsPendingReply, Error>
        var decisionResult: Result<EdgeLocalApprovalDecisionReply, Error>
        var lastDecisionBody: EdgeLocalApprovalDecisionRequest?
    }

    init(
        pendingResult: Result<EdgeLocalApprovalsPendingReply, Error> = .success(EdgeLocalApprovalsPendingReply(enabled: true, pending: [])),
        decisionResult: Result<EdgeLocalApprovalDecisionReply, Error> = .success(
            EdgeLocalApprovalDecisionReply(ok: true, jobId: "job-local-1", executionState: .running)
        )
    ) {
        self.lock = OSAllocatedUnfairLock(initialState: State(
            pendingResult: pendingResult,
            decisionResult: decisionResult,
            lastDecisionBody: nil
        ))
    }

    var lastDecisionBody: EdgeLocalApprovalDecisionRequest? {
        lock.withLock { $0.lastDecisionBody }
    }

    func edgeLocalApprovalsPending() async throws -> EdgeLocalApprovalsPendingReply {
        try lock.withLock { $0.pendingResult }.get()
    }

    func edgeLocalApprovalDecide(
        jobId: String,
        body: EdgeLocalApprovalDecisionRequest
    ) async throws -> EdgeLocalApprovalDecisionReply {
        lock.withLock { $0.lastDecisionBody = body }
        return try lock.withLock { $0.decisionResult }.get()
    }
}

private final class SuspendedPendingBackhaulAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let epoch: String
    private let lock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var entered = false
        var enteredWaiter: CheckedContinuation<Void, Never>?
        var resumeWaiter: CheckedContinuation<Void, Never>?
        var resumed = false
    }

    init(epoch: String) {
        self.epoch = epoch
    }

    func waitUntilPendingSuspended() async {
        await withCheckedContinuation { cont in
            let already: Bool = lock.withLock { s in
                if s.entered { return true }
                s.enteredWaiter = cont
                return false
            }
            if already { cont.resume() }
        }
    }

    func resumePending() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock { s in
            s.resumed = true
            let w = s.resumeWaiter
            s.resumeWaiter = nil
            return w
        }
        waiter?.resume()
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-a", pairingEpoch: epoch, manifestHash: "mh-1")
    }

    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply {
        EdgeHeartbeatReply(ok: true)
    }

    func edgePendingJobs() async throws -> EdgePendingResponse {
        let enteredCont: CheckedContinuation<Void, Never>? = lock.withLock { s in
            s.entered = true
            let w = s.enteredWaiter
            s.enteredWaiter = nil
            return w
        }
        enteredCont?.resume()
        await withCheckedContinuation { cont in
            let already: Bool = lock.withLock { s in
                if s.resumed { return true }
                s.resumeWaiter = cont
                return false
            }
            if already { cont.resume() }
        }
        return EdgePendingResponse(snapshot: true, cursor: 77, pairingEpoch: epoch, jobs: [])
    }

    func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        throw APIError.http(status: 500, message: "unused")
    }

    func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply {
        EdgeNoticeAckReply(ok: true, jobId: jobId, deliveryState: .delivered)
    }

    func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply {
        throw APIError.http(status: 500, message: "unused")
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
