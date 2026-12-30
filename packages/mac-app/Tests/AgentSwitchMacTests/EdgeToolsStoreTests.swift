@testable import AgentSwitchMac
import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest

@MainActor
final class EdgeToolsStoreTests: XCTestCase {
    private final class MockTransport: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: (URLRequest) throws -> (Data, Int)
        private var _calls: [(method: String, path: String, body: Data?)] = []
        var calls: [(method: String, path: String, body: Data?)] { lock.withLock { _calls } }

        init(handler: @escaping (URLRequest) throws -> (Data, Int)) {
            self.handler = handler
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (data, status) = try lock.withLock {
                _calls.append((request.httpMethod ?? "GET", request.url?.path ?? "", request.httpBody))
                return try handler(request)
            }
            let headers = status == 404 && String(decoding: data, as: UTF8.self) == "404 Not Found"
                ? ["Content-Type": "text/plain"]
                : ["Content-Type": "application/json"]
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (data, resp)
        }
    }

    private func samplePendingJSON(jobId: String = "job-1") -> String {
        """
        {
          "jobId": "\(jobId)",
          "providerId": "local",
          "capabilityId": "pc.net.http",
          "effectiveRisk": "scoped_read",
          "targetOrigin": "https://api.example.com",
          "targetIdentity": "tls_sha256:abcd",
          "method": "GET",
          "canonicalActionPath": "/status",
          "impactSummary": "GET https://api.example.com/status",
          "credentialRef": "none",
          "credentialVersion": "0",
          "requesterScope": "local:terminal:t1:s1",
          "requesterHandle": "@claude",
          "pairingEpoch": "ep-1",
          "manifestHash": "mh-1",
          "paramsDigest": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
          "createdAt": 1700000000000,
          "deadlineAt": 1900000000000,
          "allowApprovedPrivate": false,
          "readOnlyUnverified": true
        }
        """
    }

    func testRefreshAllAndPollPendingStateTransitions() async throws {
        var pendingItems = [samplePendingJSON(jobId: "job-1")]
        var phoneEnabled = false
        var grants: [String] = [
            """
            {
              "id": "grant-1",
              "requesterScope": "local:terminal:t1:s1",
              "providerId": "local",
              "pairingEpoch": "ep-1",
              "networkEpoch": null,
              "capabilityId": "pc.system.info",
              "manifestHash": "mh-1",
              "effectiveRisk": "observe",
              "targetOrigin": null,
              "targetIdentity": null,
              "allowedMethods": null,
              "actionPathScope": "/system/info",
              "paramsScopeDigest": null,
              "credentialRef": "none",
              "credentialVersion": "0",
              "createdAt": 1700000000000,
              "expiresAt": 1900000000000,
              "revokedAt": null
            }
            """
        ]

        let transport = MockTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/edge/providers"):
                return (Data(#"{"enabled":true,"providers":[]}"#.utf8), 200)
            case ("GET", "/edge/devices"):
                return (Data("""
                {"devices":[{"deviceId":"phone-1","name":"iPhone","platform":"ios","role":"phone","edgeEnabled":\(phoneEnabled),"pairingEpoch":"ep-p1","updatedAt":1000}]}
                """.utf8), 200)
            case ("PATCH", "/edge/devices/phone-1"):
                phoneEnabled = true
                return (Data(#"{"setting":{"deviceId":"phone-1","edgeEnabled":true,"pairingEpoch":"ep-p1","updatedAt":2000}}"#.utf8), 200)
            case ("GET", "/edge/grants"):
                return (Data("{\"grants\":[\(grants.joined(separator: ","))]}".utf8), 200)
            case ("DELETE", "/edge/grants/grant-1"):
                grants.removeAll()
                return (Data(#"{"ok":true}"#.utf8), 200)
            case ("GET", "/edge/admin/pending"):
                return (Data("{\"pending\":[\(pendingItems.joined(separator: ","))]}".utf8), 200)
            case ("POST", "/edge/admin/jobs/job-1/decision"):
                pendingItems.removeAll()
                return (Data(#"{"job":{"id":"job-1","executionState":"succeeded"}}"#.utf8), 200)
            default:
                return (Data("404 Not Found".utf8), 404)
            }
        }

        let client = DaemonClient(port: 4711, transport: transport)
        let store = EdgeToolsStore()
        var arrivedCount = 0
        store.onPendingArrived = { arrivedCount += 1 }

        // First poll discovers job-1 and fires arrival notification once.
        await store.pollPending(client: client)
        XCTAssertEqual(store.pending.count, 1)
        XCTAssertEqual(arrivedCount, 1)

        // Second poll with same job-1 does not re-trigger popup.
        await store.pollPending(client: client)
        XCTAssertEqual(arrivedCount, 1)

        // Dismissing popup defers popup without denying or removing job from Settings list.
        store.dismissPopup(for: ["job-1"])
        XCTAssertEqual(store.pending.count, 1)
        XCTAssertTrue(store.popupPending.isEmpty)

        // Full refresh populates devices and grants.
        await store.refreshAll(client: client)
        XCTAssertEqual(store.pairedPhones.count, 1)
        XCTAssertFalse(store.pairedPhones[0].edgeEnabled)
        XCTAssertEqual(store.grants.count, 1)

        // Toggle phone enabled updates state.
        await store.setDeviceEnabled(store.pairedPhones[0], enabled: true, client: client)
        XCTAssertTrue(store.pairedPhones[0].edgeEnabled)

        // Revoke grant removes it.
        await store.revokeGrant(store.grants[0], client: client)
        XCTAssertTrue(store.grants.isEmpty)

        // Decide pending job with explicit allowApprovedPrivate=true (matching live draft) sends correct payload and clears queue.
        let item = try XCTUnwrap(store.pending.first)
        store.setAllowApprovedPrivate(true, for: item.jobId)
        await store.submitDecision(for: item, approve: true, grantTtlSec: nil, allowApprovedPrivate: true, client: client)
        XCTAssertTrue(store.pending.isEmpty)
        XCTAssertNil(store.errorMessage)
        let decisionCall = transport.calls.last { $0.path == "/edge/admin/jobs/job-1/decision" }
        let body = try XCTUnwrap(decisionCall?.body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["decision"] as? String, "approve")
        XCTAssertEqual(json["allowApprovedPrivate"] as? Bool, true)
    }

    func testOlderDaemonPlain404MarksUnsupportedGracefully() async {
        let transport = MockTransport { _ in (Data("404 Not Found".utf8), 404) }
        let client = DaemonClient(port: 4711, transport: transport)
        let store = EdgeToolsStore()

        await store.refreshAll(client: client)
        XCTAssertTrue(store.unsupported)
        XCTAssertNil(store.errorMessage)
    }

    func testExpiredJob409RemovesStalePendingAndExplains() async throws {
        let transport = MockTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/edge/admin/pending"):
                return (Data(#"{"pending":[]}"#.utf8), 200)
            case ("POST", "/edge/admin/jobs/job-exp/decision"):
                return (Data(#"{"error":"edge_expired"}"#.utf8), 409)
            default:
                return (Data("{}".utf8), 200)
            }
        }
        let client = DaemonClient(port: 4711, transport: transport)
        let store = EdgeToolsStore()
        // Populate pending queue first so submitDecision finds the current item before receiving server 409.
        let initialTransport = MockTransport { _ in
            (Data("{\"pending\":[\(self.samplePendingJSON(jobId: "job-exp"))]}".utf8), 200)
        }
        await store.pollPending(client: DaemonClient(port: 4711, transport: initialTransport))
        let stale = try XCTUnwrap(store.pending.first)
        await store.submitDecision(for: stale, approve: true, grantTtlSec: nil, allowApprovedPrivate: false, client: client)
        XCTAssertTrue(store.pending.isEmpty)
        XCTAssertEqual(store.errorMessage, "This approval request expired or was already decided.")
    }

    func testCardSwitchStaleCallbackAndLateResponseDoNotApproveOrCloseReplacementJob() async throws {
        // 1) A is pending; owner ticks allowApprovedPrivate on A without submitting.
        var queueJSON = [samplePendingJSON(jobId: "job-A")]
        let pollTransport = MockTransport { req in
            switch (req.httpMethod ?? "GET", req.url?.path ?? "") {
            case ("GET", "/edge/admin/pending"):
                return (Data("{\"pending\":[\(queueJSON.joined(separator: ","))]}".utf8), 200)
            case ("POST", _):
                XCTFail("Stale or drifted callback must not send a decision request")
                return (Data("{}".utf8), 500)
            default:
                return (Data("{}".utf8), 200)
            }
        }
        let pollClient = DaemonClient(port: 4711, transport: pollTransport)
        let store = EdgeToolsStore()
        await store.pollPending(client: pollClient)
        let jobA = try XCTUnwrap(store.pending.first)
        store.setAllowApprovedPrivate(true, for: jobA.jobId)
        XCTAssertTrue(store.draft(for: "job-A").allowApprovedPrivate)

        // 2) Poll expires A and replaces slot 0 with B -> B must default unchecked and A's draft is pruned.
        queueJSON = [samplePendingJSON(jobId: "job-B")]
        await store.pollPending(client: pollClient)
        let jobB = try XCTUnwrap(store.pending.first)
        XCTAssertEqual(jobB.jobId, "job-B")
        XCTAssertFalse(store.draft(for: "job-B").allowApprovedPrivate)
        XCTAssertFalse(store.draft(for: "job-A").allowApprovedPrivate)

        // 3) Stale button callback for A cannot approve B and sends zero POSTs.
        await store.submitDecision(for: jobA, approve: true, grantTtlSec: nil, allowApprovedPrivate: true, client: pollClient)
        XCTAssertEqual(store.pending.map(\.jobId), ["job-B"])
        XCTAssertEqual(pollTransport.calls.filter { $0.method == "POST" }.count, 0)

        // 4) Drifted paramsDigest / deadlineAt for B is also rejected before sending POST.
        let driftedB = EdgePendingApproval(
            jobId: jobB.jobId,
            providerId: jobB.providerId,
            capabilityId: jobB.capabilityId,
            effectiveRisk: jobB.effectiveRisk,
            targetOrigin: jobB.targetOrigin,
            targetIdentity: jobB.targetIdentity,
            method: jobB.method,
            canonicalActionPath: jobB.canonicalActionPath,
            impactSummary: jobB.impactSummary,
            credentialRef: jobB.credentialRef,
            credentialVersion: jobB.credentialVersion,
            requesterScope: jobB.requesterScope,
            requesterHandle: jobB.requesterHandle,
            pairingEpoch: jobB.pairingEpoch,
            manifestHash: jobB.manifestHash,
            paramsDigest: "0000000000000000000000000000000000000000000000000000000000000000",
            createdAt: jobB.createdAt,
            deadlineAt: jobB.deadlineAt
        )
        await store.submitDecision(for: driftedB, approve: true, grantTtlSec: nil, allowApprovedPrivate: false, client: pollClient)
        XCTAssertEqual(store.pending.map(\.jobId), ["job-B"])
        XCTAssertEqual(pollTransport.calls.filter { $0.method == "POST" }.count, 0)

        // 5) Late response from in-flight decision for A must NOT wipe or close replacement job B.
        final class SuspendedDecisionTransport: HTTPTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var resumeDecision: CheckedContinuation<(Data, HTTPURLResponse), Error>?
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var decisionEntered = false
            private var earlyReleaseURL: URL?
            private var _pendingPayload: String

            init(pendingPayload: String) { self._pendingPayload = pendingPayload }

            func setPendingPayload(_ next: String) {
                lock.withLock { _pendingPayload = next }
            }

            private func currentPendingPayload() -> String {
                lock.withLock { _pendingPayload }
            }

            func waitForDecisionInFlight() async {
                let already = lock.withLock { decisionEntered }
                if already { return }
                await withCheckedContinuation { cont in
                    let doneNow = lock.withLock { () -> Bool in
                        if decisionEntered { return true }
                        enteredWaiter = cont
                        return false
                    }
                    if doneNow { cont.resume() }
                }
            }

            func releaseDecision(url: URL) {
                let cont = lock.withLock { () -> CheckedContinuation<(Data, HTTPURLResponse), Error>? in
                    if let c = resumeDecision {
                        resumeDecision = nil
                        return c
                    }
                    earlyReleaseURL = url
                    return nil
                }
                if let cont {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    cont.resume(returning: (Data(#"{"job":{"id":"job-A2","executionState":"succeeded"}}"#.utf8), resp))
                }
            }

            private func storeContinuation(_ cont: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
                let (waiter, earlyURL) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, URL?) in
                    decisionEntered = true
                    let w = enteredWaiter
                    enteredWaiter = nil
                    if let u = earlyReleaseURL {
                        earlyReleaseURL = nil
                        return (w, u)
                    }
                    resumeDecision = cont
                    return (w, nil)
                }
                waiter?.resume()
                if let earlyURL {
                    let resp = HTTPURLResponse(url: earlyURL, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                    cont.resume(returning: (Data(#"{"job":{"id":"job-A2","executionState":"succeeded"}}"#.utf8), resp))
                }
            }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let path = request.url?.path ?? ""
                if path == "/edge/admin/jobs/job-A2/decision" {
                    return try await withCheckedThrowingContinuation { cont in
                        storeContinuation(cont)
                    }
                }
                let data: Data
                if path == "/edge/admin/pending" {
                    data = Data(currentPendingPayload().utf8)
                } else {
                    data = Data(#"{"grants":[]}"#.utf8)
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (data, resp)
            }
        }

        let lateTransport = SuspendedDecisionTransport(pendingPayload: "{\"pending\":[\(samplePendingJSON(jobId: "job-A2"))]}")
        let lateClient = DaemonClient(port: 4711, transport: lateTransport)
        let lateStore = EdgeToolsStore()
        await lateStore.pollPending(client: lateClient)
        let jobA2 = try XCTUnwrap(lateStore.pending.first)

        let inFlight = Task {
            await lateStore.submitDecision(for: jobA2, approve: true, grantTtlSec: nil, allowApprovedPrivate: false, client: lateClient)
        }
        await lateTransport.waitForDecisionInFlight()

        // While A2 is in flight, a newer poll delivers replacement job B2.
        lateTransport.setPendingPayload("{\"pending\":[\(samplePendingJSON(jobId: "job-B2"))]}")
        await lateStore.pollPending(client: lateClient)
        XCTAssertEqual(lateStore.pending.map(\.jobId), ["job-B2"])

        // Now A2's late response completes -> B2 must remain open and panel must NOT close.
        lateTransport.releaseDecision(url: URL(string: "http://127.0.0.1:4711/edge/admin/jobs/job-A2/decision")!)
        await inFlight.value
        XCTAssertEqual(lateStore.pending.map(\.jobId), ["job-B2"])
        XCTAssertFalse(lateStore.shouldCloseApprovalPanel)

        // 6) Switching Settings navigation to a remote node keeps Edge admin client strictly local.
        let model = AppModel()
        let nav = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        nav.deskNode = "peer-remote-node"
        nav.channelsNode = "peer-remote-node"
        XCTAssertFalse(model.client.isRemote)
    }

    func testInterleavedRefreshWritesStaleOptOutAndUpgradeRecovery() async throws {
        actor InterleavedTransport: HTTPTransport {
            var pending: String
            var phone = false
            var revoked = false
            var old = false
            var providerNetworkEpoch = "net-A"
            var held: String?
            var continuation: CheckedContinuation<Void, Never>?
            var nextPendingAfterPost: String?
            var posts = 0
            var readPaths = Set<String>()

            init(_ pending: String = "") { self.pending = pending }
            func setPending(_ value: String) { pending = value }
            func setNextPendingAfterPost(_ value: String?) { nextPendingAfterPost = value }
            func setOld(_ value: Bool) { old = value }
            func setProviderEpoch(_ value: String) { providerNetworkEpoch = value }
            func hold(_ path: String) { held = path; readPaths.removeAll() }
            func waitHeld() async throws {
                for _ in 0..<500 {
                    if continuation != nil { return }
                    try await Task.sleep(for: .milliseconds(2))
                }
                throw URLError(.timedOut)
            }
            func waitForReadSet() async throws {
                for _ in 0..<500 {
                    if readPaths.count >= 4 { return }
                    try await Task.sleep(for: .milliseconds(2))
                }
                throw URLError(.timedOut)
            }
            func release() { continuation?.resume(); continuation = nil }
            func postCount() -> Int { posts }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let path = request.url!.path
                let verb = request.httpMethod ?? "GET"
                let body: String
                var status = 200
                switch (verb, path) {
                case ("GET", "/edge/providers"):
                    body = """
                    {"enabled":true,"providers":[{"providerId":"device:d","kind":"mobile","platform":"android","name":"Android","transport":"reverse_sse","pairingEpoch":"p","availability":{"backhaulReady":"ready","canAcceptNewJob":true,"activeJobs":[],"targetReachable":{},"networkEpoch":"\(providerNetworkEpoch)"},"capabilities":[],"manifestHash":"m"}]}
                    """
                case ("GET", "/edge/admin/pending"):
                    body = old ? "404 Not Found" : "{\"pending\":[\(pending)]}"
                    if old { status = 404 }
                case ("GET", "/edge/devices"):
                    body = """
                    {"devices":[{"deviceId":"d","name":"Android","platform":"android","role":"phone","edgeEnabled":\(phone),"pairingEpoch":"p","updatedAt":100}]}
                    """
                case ("PATCH", "/edge/devices/d"):
                    phone = true
                    body = #"{"setting":{"deviceId":"d","edgeEnabled":true,"pairingEpoch":"p","updatedAt":101}}"#
                case ("GET", "/edge/grants"):
                    body = revoked
                        ? #"{"grants":[]}"#
                        : #"{"grants":[{"id":"g","requesterScope":"test","providerId":"local","pairingEpoch":"ep","capabilityId":"pc.system.info","manifestHash":"hash","effectiveRisk":"observe","credentialRef":"none","credentialVersion":"0","createdAt":10,"expiresAt":2000000000000}]}"#
                case ("DELETE", "/edge/grants/g"):
                    revoked = true
                    body = #"{"ok":true}"#
                case ("POST", _):
                    posts += 1
                    pending = nextPendingAfterPost ?? ""
                    nextPendingAfterPost = nil
                    body = #"{"job":{"id":"A","executionState":"succeeded"}}"#
                default:
                    throw URLError(.badURL)
                }
                if verb == "GET" { readPaths.insert(path) }
                if path == held {
                    held = nil
                    await withCheckedContinuation { continuation = $0 }
                }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }

        // ① Old refreshAll returning empty pending must NOT dismiss newer pollPending(B).
        do {
            let t = InterleavedTransport()
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await t.hold("/edge/admin/pending")
            let old = Task { await s.refreshAll(client: c) }
            try await t.waitHeld()
            await t.setPending(samplePendingJSON(jobId: "B"))
            await s.pollPending(client: c)
            XCTAssertEqual(s.pending.first?.jobId, "B")
            await t.release()
            await old.value
            XCTAssertEqual(s.pending.first?.jobId, "B")
        }

        // ② Poll started during decision must NOT resurrect decided job A.
        do {
            let t = InterleavedTransport(samplePendingJSON(jobId: "A"))
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await s.pollPending(client: c)
            let a = try XCTUnwrap(s.pending.first)
            await t.hold("/edge/admin/jobs/A/decision")
            let decision = Task { await s.submitDecision(for: a, approve: true, client: c) }
            try await t.waitHeld()
            let stalePollTransport = InterleavedTransport(samplePendingJSON(jobId: "A"))
            await stalePollTransport.hold("/edge/admin/pending")
            let poll = Task { await s.pollPending(client: DaemonClient(port: 4711, transport: stalePollTransport)) }
            try await stalePollTransport.waitHeld()
            await t.release()
            await decision.value
            XCTAssertTrue(s.pending.isEmpty)
            await stalePollTransport.release()
            await poll.value
            XCTAssertTrue(s.pending.isEmpty)
        }

        // ③ Stale refreshAll cannot undo device toggle or grant revocation.
        do {
            let t = InterleavedTransport()
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await s.refreshAll(client: c)
            let d = try XCTUnwrap(s.devices.first)
            let g = try XCTUnwrap(s.grants.first)
            await t.hold("/edge/admin/pending")
            let refresh = Task { await s.refreshAll(client: c) }
            try await t.waitHeld()
            try await t.waitForReadSet()
            await s.setDeviceEnabled(d, enabled: true, client: c)
            await s.revokeGrant(g, client: c)
            XCTAssertTrue(s.grants.isEmpty)
            XCTAssertEqual(s.devices.first?.edgeEnabled, true)
            await t.release()
            await refresh.value
            XCTAssertEqual(s.devices.first?.edgeEnabled, true)
            XCTAssertTrue(s.grants.isEmpty)
        }

        // ④ Stale callback from another window cannot approve with allowApprovedPrivate=true after opt-out.
        do {
            let t = InterleavedTransport(samplePendingJSON(jobId: "A"))
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await s.pollPending(client: c)
            let a = try XCTUnwrap(s.pending.first)
            s.setAllowApprovedPrivate(true, for: "A")
            s.setAllowApprovedPrivate(false, for: "A")
            await s.submitDecision(for: a, approve: true, allowApprovedPrivate: true, client: c)
            let postCount = await t.postCount()
            XCTAssertEqual(postCount, 0)
        }

        // ⑤ Older 404 daemon recovers automatically after backoff and pollWatched refreshes providers.
        do {
            let t = InterleavedTransport(samplePendingJSON(jobId: "A"))
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await t.setOld(true)
            await s.pollPending(client: c)
            XCTAssertTrue(s.unsupported)
            await t.setOld(false)
            s.clock = { Date(timeIntervalSince1970: 1_800_000_000) }
            await s.pollPending(client: c)
            XCTAssertFalse(s.unsupported)
            XCTAssertEqual(s.pending.first?.jobId, "A")
            await t.setProviderEpoch("net-B")
            await s.pollWatched(client: c)
            XCTAssertEqual(s.providers.first?.availability.networkEpoch, "net-B")
        }

        // ⑥ Later on A keeps A deferred when B arrives, and deciding B allows popup to close while A stays in Settings (#6716, #6718).
        do {
            let t = InterleavedTransport(samplePendingJSON(jobId: "A"))
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await s.pollPending(client: c)
            s.dismissPopup(for: ["A"])
            XCTAssertTrue(s.popupPending.isEmpty)
            XCTAssertTrue(s.shouldCloseApprovalPanel)

            // B arrives alongside deferred A -> popup shows ONLY B.
            await t.setPending("\(samplePendingJSON(jobId: "A")),\(samplePendingJSON(jobId: "B"))")
            await s.pollPending(client: c)
            XCTAssertEqual(s.pending.map(\.jobId), ["A", "B"])
            XCTAssertEqual(s.popupPending.map(\.jobId), ["B"])
            XCTAssertFalse(s.shouldCloseApprovalPanel)

            // Decide B (server still keeps deferred A) -> popup closes while A stays in Settings.
            let b = try XCTUnwrap(s.popupPending.first)
            await t.setNextPendingAfterPost(samplePendingJSON(jobId: "A"))
            await s.submitDecision(for: b, approve: false, client: c)
            XCTAssertEqual(s.pending.map(\.jobId), ["A"])
            XCTAssertTrue(s.popupPending.isEmpty)
            XCTAssertTrue(s.shouldCloseApprovalPanel)
        }

        // ⑦ Brand-new sibling B first seen on post-decision refresh still fires onPendingArrived, and late 404 after resetUnsupported cannot re-arm backoff (#6760).
        do {
            let t = InterleavedTransport(samplePendingJSON(jobId: "A"))
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            var shown = 0
            s.onPendingArrived = { shown += 1 }
            await s.pollPending(client: c)
            let a = try XCTUnwrap(s.pending.first)
            await t.setNextPendingAfterPost(samplePendingJSON(jobId: "B"))
            await s.submitDecision(for: a, approve: true, client: c)
            XCTAssertEqual(s.popupPending.map(\.jobId), ["B"])
            XCTAssertEqual(shown, 2)
        }
        do {
            let t = InterleavedTransport(samplePendingJSON(jobId: "A"))
            let c = DaemonClient(port: 4711, transport: t)
            let s = EdgeToolsStore()
            await t.setOld(true)
            await t.hold("/edge/admin/pending")
            let stale404 = Task { await s.pollPending(client: c) }
            try await t.waitHeld()
            s.resetUnsupported()
            await t.setOld(false)
            await t.release()
            await stale404.value
            await s.pollPending(client: c)
            XCTAssertEqual(s.popupPending.map(\.jobId), ["A"])
        }
    }

    func testEdgeApprovalCardAndSettingsRenderCleanlyInClassicAndPixel() async throws {
        let model = AppModel()
        let now = Date(timeIntervalSince1970: 1_798_600_000)
        let pending = EdgePendingApproval(
            jobId: "job-ui-1",
            providerId: "local",
            capabilityId: "pc.net.http",
            effectiveRisk: .scopedRead,
            targetOrigin: "https://api.example.com",
            targetIdentity: "tls_sha256:abcd",
            method: "GET",
            canonicalActionPath: "/v1/status",
            impactSummary: "GET https://api.example.com/v1/status",
            credentialRef: "none",
            credentialVersion: "0",
            requesterScope: "local:terminal:t1:s1",
            requesterHandle: "@claude",
            pairingEpoch: "ep-1",
            manifestHash: "mh-1",
            paramsDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            createdAt: now.timeIntervalSince1970 * 1000 - 10_000,
            deadlineAt: now.timeIntervalSince1970 * 1000 + 90_000,
            allowApprovedPrivate: false,
            readOnlyUnverified: true
        )
        model.edgeTools.loadDemo(enabled: true, providers: [], devices: [], grants: [], pending: [pending], now: now)

        for look in [InterfaceLook.classic, InterfaceLook.pixel] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 640),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = NSHostingView(
                rootView: EdgeToolsSettingsView()
                    .environment(model)
                    .environment(\.interfaceLook, look)
                    .frame(width: 620, height: 640)
            )
            window.contentView = host
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 0)
            window.contentView = nil
            window.close()
        }
    }
}
