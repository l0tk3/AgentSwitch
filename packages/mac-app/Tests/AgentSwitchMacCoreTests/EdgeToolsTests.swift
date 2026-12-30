import AgentSwitchMacCore
import Foundation
import XCTest

final class EdgeToolsTests: XCTestCase {
    private final class StubTransport: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: (URLRequest) throws -> (Data, Int)
        private var _requests: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { _requests } }

        init(handler: @escaping (URLRequest) throws -> (Data, Int)) {
            self.handler = handler
        }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let (data, status) = try lock.withLock {
                _requests.append(request)
                return try handler(request)
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (data, resp)
        }
    }

    func testDecodeProvidersDevicesGrantsAndPendingContracts() throws {
        let providersJSON = """
        {
          "enabled": true,
          "providers": [
            {
              "providerId": "local",
              "kind": "local",
              "platform": "macos",
              "name": "MacBook",
              "transport": "inproc",
              "pairingEpoch": "local-ep-1",
              "availability": {
                "backhaulReady": "ready",
                "canAcceptNewJob": true,
                "activeJobs": [{"jobId": "j1", "resumable": false}],
                "targetReachable": {},
                "networkEpoch": null,
                "lastHeartbeatAt": null,
                "connectionEpoch": null
              },
              "capabilities": [
                {
                  "id": "pc.net.http",
                  "version": "1.0.0",
                  "title": "PC HTTP",
                  "summary": "Scoped HTTP",
                  "riskFloor": "scoped_read",
                  "modes": ["oneshot"],
                  "cancelable": true,
                  "supportsStream": false,
                  "targetSpec": {"required": true, "kind": "origin", "schemes": ["https", "http"], "identityPinning": ["tls_sha256"]},
                  "authModes": ["none"],
                  "limits": {"maxTimeoutSec": 30, "maxRequestBytes": 65536, "maxResponseBytes": 524288},
                  "runtimeAvailability": {"status": "available"},
                  "paramsSchema": {"type": "object"},
                  "resultSchema": {"type": "object"},
                  "approvalTemplate": {"action": "HTTP request"}
                }
              ],
              "manifestHash": "abc123"
            }
          ]
        }
        """
        let providers = try JSONDecoder().decode(EdgeProvidersResponse.self, from: Data(providersJSON.utf8))
        XCTAssertTrue(providers.enabled)
        XCTAssertEqual(providers.providers.count, 1)
        XCTAssertEqual(providers.providers[0].providerId, "local")
        XCTAssertEqual(providers.providers[0].availability.backhaulReady, .ready)
        XCTAssertEqual(providers.providers[0].availability.activeJobs.count, 1)
        XCTAssertEqual(providers.providers[0].capabilities.first?.id, "pc.net.http")
        XCTAssertEqual(providers.providers[0].capabilities.first?.riskFloor, .scopedRead)

        let pendingJSON = """
        {
          "pending": [
            {
              "jobId": "job-1",
              "providerId": "local",
              "capabilityId": "pc.net.http",
              "effectiveRisk": "scoped_read",
              "targetOrigin": "https://api.example.com",
              "targetIdentity": "tls_sha256:abcd",
              "method": "GET",
              "canonicalActionPath": "/v1/health",
              "impactSummary": "GET https://api.example.com/v1/health",
              "credentialRef": "none",
              "credentialVersion": "0",
              "requesterScope": "local:terminal:t1:s1",
              "requesterHandle": "@claude",
              "pairingEpoch": "local-ep-1",
              "manifestHash": "mh1",
              "paramsDigest": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
              "createdAt": 1700000000000,
              "deadlineAt": 1700000120000,
              "allowApprovedPrivate": false,
              "readOnlyUnverified": true
            }
          ]
        }
        """
        let pending = try JSONDecoder().decode(EdgePendingResponse.self, from: Data(pendingJSON.utf8)).pending
        XCTAssertEqual(pending.count, 1)
        XCTAssertTrue(pending[0].readOnlyUnverified)
        XCTAssertFalse(pending[0].allowApprovedPrivate)
        XCTAssertEqual(pending[0].method, "GET")
        XCTAssertEqual(pending[0].requesterHandle, "@claude")

        // Omitting optional readOnlyUnverified defaults cleanly to false.
        let minimalPendingJSON = pendingJSON.replacingOccurrences(of: #","readOnlyUnverified": true"#, with: "")
            .replacingOccurrences(of: ",\n      \"readOnlyUnverified\": true", with: "")
            .replacingOccurrences(of: "\"readOnlyUnverified\": true", with: "\"allowApprovedPrivate\": false")
        let decodedMinimal = try JSONDecoder().decode(EdgePendingResponse.self, from: Data(minimalPendingJSON.utf8)).pending
        XCTAssertFalse(decodedMinimal[0].readOnlyUnverified)
    }

    func testApprovalPolicyEnforcesGrantAndPrivateTargetRules() {
        let localNetworkJob = EdgePendingApproval(
            jobId: "j-net",
            providerId: "local",
            capabilityId: "pc.net.http",
            effectiveRisk: .scopedRead,
            targetOrigin: "https://internal.example.com",
            targetIdentity: nil,
            method: "GET",
            canonicalActionPath: "/metrics",
            impactSummary: "GET internal",
            credentialRef: "none",
            credentialVersion: "0",
            requesterScope: "local:terminal:t1:s1",
            requesterHandle: nil,
            pairingEpoch: "ep1",
            manifestHash: "m1",
            paramsDigest: "d1",
            createdAt: 1000,
            deadlineAt: 60000,
            allowApprovedPrivate: false,
            readOnlyUnverified: true
        )
        // PC network jobs cannot create persistent grants (networkEpoch == null in daemon jobs.ts:650).
        XCTAssertFalse(EdgeApprovalPolicy.supportsGrant(for: localNetworkJob))
        XCTAssertEqual(EdgeApprovalPolicy.grantTtlPresets(for: localNetworkJob), [])

        // Default approval sets allowApprovedPrivate=false and strips disallowed grantTtlSec.
        let defaultApprove = EdgeApprovalPolicy.buildDecision(for: localNetworkJob, approve: true, grantTtlSec: 600, allowApprovedPrivate: false)
        XCTAssertEqual(defaultApprove.decision, .approve)
        XCTAssertNil(defaultApprove.grantTtlSec)
        XCTAssertEqual(defaultApprove.allowApprovedPrivate, false)

        // Explicit opt-in sets allowApprovedPrivate=true.
        let privateApprove = EdgeApprovalPolicy.buildDecision(for: localNetworkJob, approve: true, grantTtlSec: nil, allowApprovedPrivate: true)
        XCTAssertEqual(privateApprove.allowApprovedPrivate, true)

        // Deny omits allowApprovedPrivate and grantTtlSec even if caller passes them.
        let deny = EdgeApprovalPolicy.buildDecision(for: localNetworkJob, approve: false, grantTtlSec: 300, allowApprovedPrivate: true)
        XCTAssertEqual(deny.decision, .deny)
        XCTAssertNil(deny.grantTtlSec)
        XCTAssertNil(deny.allowApprovedPrivate)

        // Non-network local job (e.g. pc.system.info) allows grants; mutating caps at 600s.
        let localObserveJob = EdgePendingApproval(
            jobId: "j-sys",
            providerId: "local",
            capabilityId: "pc.system.info",
            effectiveRisk: .observe,
            targetOrigin: nil,
            targetIdentity: nil,
            method: nil,
            canonicalActionPath: "/system/info",
            impactSummary: "Read system info",
            credentialRef: "none",
            credentialVersion: "0",
            requesterScope: "local:terminal:t1:s1",
            requesterHandle: "@codex",
            pairingEpoch: "ep1",
            manifestHash: "m1",
            paramsDigest: "d2",
            createdAt: 1000,
            deadlineAt: 60000
        )
        XCTAssertTrue(EdgeApprovalPolicy.supportsGrant(for: localObserveJob))
        XCTAssertEqual(EdgeApprovalPolicy.grantTtlPresets(for: localObserveJob), [300, 600, 3600])
        let observeGrant = EdgeApprovalPolicy.buildDecision(for: localObserveJob, approve: true, grantTtlSec: 3600, allowApprovedPrivate: true)
        XCTAssertEqual(observeGrant.grantTtlSec, 3600)
        // Non-network job forces allowApprovedPrivate=false.
        XCTAssertEqual(observeGrant.allowApprovedPrivate, false)

        let localMutatingJob = EdgePendingApproval(
            jobId: "j-mut",
            providerId: "local",
            capabilityId: "pc.custom.write",
            effectiveRisk: .mutating,
            targetOrigin: nil,
            targetIdentity: nil,
            method: "POST",
            canonicalActionPath: "/write",
            impactSummary: "Mutating local action",
            credentialRef: "none",
            credentialVersion: "0",
            requesterScope: "local:terminal:t1:s1",
            requesterHandle: nil,
            pairingEpoch: "ep1",
            manifestHash: "m1",
            paramsDigest: "d3",
            createdAt: 1000,
            deadlineAt: 60000
        )
        XCTAssertEqual(EdgeApprovalPolicy.grantTtlPresets(for: localMutatingJob), [300, 600])
        let clamped = EdgeApprovalPolicy.buildDecision(for: localMutatingJob, approve: true, grantTtlSec: 3600, allowApprovedPrivate: false)
        XCTAssertEqual(clamped.grantTtlSec, 600)
    }

    func testRemoteNodeClientIsStrictlyBlockedForLocalEdgeAdminRoutes() async {
        let transport = StubTransport { _ in
            XCTFail("Remote client must not issue network requests for local-only Edge admin routes")
            return (Data("{}".utf8), 200)
        }
        let remoteClient = DaemonClient(port: 4711, transport: transport).onNode("peer-node-1")

        do {
            _ = try await remoteClient.edgeProviders()
            XCTFail("Expected 403 edge_forbidden")
        } catch DaemonError.http(status: 403, message: "edge_forbidden") {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await remoteClient.edgeAdminPending()
            XCTFail("Expected 403 edge_forbidden")
        } catch DaemonError.http(status: 403, message: "edge_forbidden") {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await remoteClient.getEdgeSettings()
            XCTFail("Expected 403 edge_forbidden")
        } catch DaemonError.http(status: 403, message: "edge_forbidden") {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await remoteClient.setEdgeSettings(localAutoApprove: false)
            XCTFail("Expected 403 edge_forbidden")
        } catch DaemonError.http(status: 403, message: "edge_forbidden") {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await remoteClient.setEdgeSettings(remotePhoneApprovals: true)
            XCTFail("Expected 403 edge_forbidden")
        } catch DaemonError.http(status: 403, message: "edge_forbidden") {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await remoteClient.decideEdgeAdminJob(id: "j1", decision: EdgeDecisionRequest(decision: .deny))
            XCTFail("Expected 403 edge_forbidden")
        } catch DaemonError.http(status: 403, message: "edge_forbidden") {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testLocalClientSendsExpectedPathsMethodsAndPayloads() async throws {
        let transport = StubTransport { req in
            let path = req.url?.path ?? ""
            switch (req.httpMethod, path) {
            case ("GET", "/edge/settings"):
                return (Data(#"{"settings":{"localAutoApprove":true,"remotePhoneApprovals":false}}"#.utf8), 200)
            case ("PATCH", "/edge/settings"):
                let body = try XCTUnwrap(req.httpBody)
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
                if let auto = obj["localAutoApprove"] as? Bool {
                    XCTAssertEqual(Set(obj.keys), ["localAutoApprove"])
                    XCTAssertEqual(auto, false)
                    return (Data(#"{"settings":{"localAutoApprove":false,"remotePhoneApprovals":false}}"#.utf8), 200)
                }
                XCTAssertEqual(Set(obj.keys), ["remotePhoneApprovals"])
                XCTAssertEqual(obj["remotePhoneApprovals"] as? Bool, true)
                return (Data(#"{"settings":{"localAutoApprove":false,"remotePhoneApprovals":true}}"#.utf8), 200)
            case ("GET", "/edge/devices"):
                return (Data(#"""
                {"devices":[
                  {"deviceId":"phone-1","name":"iPhone","platform":"ios","role":"phone","fingerprint":null,"edgeEnabled":true,"pairingEpoch":"ep-p1","updatedAt":1000},
                  {"deviceId":"node-1","name":"Mac Studio","platform":"macos","role":"node","fingerprint":"a1b2c3d4e5f67890","edgeEnabled":false,"pairingEpoch":"ep-n1","updatedAt":1100},
                  {"deviceId":"legacy-1","name":"Old Phone","platform":"ios","role":null,"edgeEnabled":false,"pairingEpoch":"ep-old","updatedAt":900}
                ]}
                """#.utf8), 200)
            case ("PATCH", "/edge/devices/dev-1"):
                let body = try XCTUnwrap(req.httpBody)
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                XCTAssertEqual(obj?["edgeEnabled"] as? Bool, true)
                return (Data(#"{"setting":{"deviceId":"dev-1","edgeEnabled":true,"pairingEpoch":"ep2","updatedAt":1234}}"#.utf8), 200)
            case ("DELETE", "/edge/grants/g-1"):
                return (Data(#"{"ok":true}"#.utf8), 200)
            case ("POST", "/edge/admin/jobs/job-9/decision"):
                let body = try XCTUnwrap(req.httpBody)
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                XCTAssertEqual(obj?["decision"] as? String, "approve")
                XCTAssertEqual(obj?["allowApprovedPrivate"] as? Bool, true)
                return (Data(#"{"job":{"id":"job-9","executionState":"succeeded"}}"#.utf8), 200)
            default:
                XCTFail("Unexpected request: \(req.httpMethod ?? "?") \(path)")
                return (Data("{}".utf8), 404)
            }
        }
        let client = DaemonClient(port: 4711, transport: transport)
        let initialSettings = try await client.getEdgeSettings()
        XCTAssertTrue(initialSettings.localAutoApprove)
        XCTAssertTrue(initialSettings.localAutoApproveSupported)
        XCTAssertFalse(initialSettings.remotePhoneApprovals)
        let updatedAuto = try await client.setEdgeSettings(localAutoApprove: false)
        XCTAssertFalse(updatedAuto.localAutoApprove)
        XCTAssertTrue(updatedAuto.localAutoApproveSupported)
        let updatedSettings = try await client.setEdgeSettings(remotePhoneApprovals: true)
        XCTAssertFalse(updatedSettings.localAutoApprove)
        XCTAssertTrue(updatedSettings.remotePhoneApprovals)

        // Legacy v1.8.2 daemon omits `localAutoApprove`: defaults `localAutoApprove = true` and marks `localAutoApproveSupported = false`.
        let legacyDecoded = try JSONDecoder().decode(
            EdgeSettings.self,
            from: Data(#"{"remotePhoneApprovals":false}"#.utf8)
        )
        XCTAssertTrue(legacyDecoded.localAutoApprove)
        XCTAssertFalse(legacyDecoded.localAutoApproveSupported)
        XCTAssertFalse(legacyDecoded.remotePhoneApprovals)

        let devices = try await client.edgeDevices()
        XCTAssertEqual(devices.count, 3)
        XCTAssertTrue(devices[0].isPhone)
        XCTAssertFalse(devices[0].isPeerNode)
        XCTAssertTrue(devices[0].canToggleEdge)
        XCTAssertNil(devices[0].shortFingerprint)

        XCTAssertFalse(devices[1].isPhone)
        XCTAssertTrue(devices[1].isPeerNode)
        XCTAssertTrue(devices[1].canToggleEdge)
        XCTAssertEqual(devices[1].fingerprint, "a1b2c3d4e5f67890")
        XCTAssertEqual(devices[1].shortFingerprint, "a1b2c3d4")

        XCTAssertTrue(devices[2].isMissingRole)
        XCTAssertFalse(devices[2].canToggleEdge)

        let patched = try await client.setEdgeDeviceEnabled(id: "dev-1", enabled: true)
        XCTAssertTrue(patched.edgeEnabled)
        try await client.revokeEdgeGrant(id: "g-1")
        let outcome = try await client.decideEdgeAdminJob(
            id: "job-9",
            decision: EdgeDecisionRequest(decision: .approve, allowApprovedPrivate: true)
        )
        XCTAssertEqual(outcome.job.executionState, "succeeded")
        XCTAssertEqual(transport.requests.count, 7)
    }

    func testTargetReachabilityDowngradesMismatchedNullAndExpiredEpochsToUnverified() {
        let now = Date(timeIntervalSince1970: 1_798_600_000)
        let nowMs = now.timeIntervalSince1970 * 1000
        let origin = "https://status.example.com"

        // 1) Matching non-nil epoch + fresh evidence -> preserves reachable / unreachable.
        let fresh = EdgeProviderHealth(
            backhaulReady: .ready,
            canAcceptNewJob: true,
            targetReachable: [origin: EdgeTargetReachability(status: .reachable, networkEpoch: "net-B", checkedAt: nowMs - 30_000)],
            networkEpoch: "net-B"
        )
        XCTAssertEqual(fresh.effectiveReachability(for: origin, now: now), .reachable)

        // 2) Late result from network A after switching to network B -> downgraded to unverified (#6678).
        let mismatched = EdgeProviderHealth(
            backhaulReady: .ready,
            canAcceptNewJob: true,
            targetReachable: [origin: EdgeTargetReachability(status: .reachable, networkEpoch: "net-A", checkedAt: nowMs - 10_000)],
            networkEpoch: "net-B"
        )
        XCTAssertEqual(mismatched.effectiveReachability(for: origin, now: now), .unverified)

        // 3) Provider reported networkEpoch == nil -> downgraded to unverified even if stale reachable exists.
        let nullEpoch = EdgeProviderHealth(
            backhaulReady: .ready,
            canAcceptNewJob: true,
            targetReachable: [origin: EdgeTargetReachability(status: .reachable, networkEpoch: "net-A", checkedAt: nowMs - 10_000)],
            networkEpoch: nil
        )
        XCTAssertEqual(nullEpoch.effectiveReachability(for: origin, now: now), .unverified)

        // 4) Exact 5-minute (300_000ms) boundary aligned with daemon 0aad893c (#6695 / #6709):
        //    300_000ms remains reachable; 300_001ms is downgraded to unverified.
        let atBoundary = EdgeProviderHealth(
            backhaulReady: .ready,
            canAcceptNewJob: true,
            targetReachable: [origin: EdgeTargetReachability(status: .reachable, networkEpoch: "net-B", checkedAt: nowMs - 300_000)],
            networkEpoch: "net-B"
        )
        XCTAssertEqual(atBoundary.effectiveReachability(for: origin, now: now), .reachable)

        let pastBoundary = EdgeProviderHealth(
            backhaulReady: .ready,
            canAcceptNewJob: true,
            targetReachable: [origin: EdgeTargetReachability(status: .reachable, networkEpoch: "net-B", checkedAt: nowMs - 300_001)],
            networkEpoch: "net-B"
        )
        XCTAssertEqual(pastBoundary.effectiveReachability(for: origin, now: now), .unverified)

        // 5) Active grant filtering excludes expired and revoked grants (#6718).
        let active = EdgeGrant(id: "g-ok", requesterScope: "s", providerId: "local", pairingEpoch: "e", capabilityId: "pc.system.info", manifestHash: "m", effectiveRisk: .observe, createdAt: nowMs - 10_000, expiresAt: nowMs + 60_000, revokedAt: nil)
        let expired = EdgeGrant(id: "g-exp", requesterScope: "s", providerId: "local", pairingEpoch: "e", capabilityId: "pc.system.info", manifestHash: "m", effectiveRisk: .observe, createdAt: nowMs - 10_000, expiresAt: nowMs - 1, revokedAt: nil)
        let revoked = EdgeGrant(id: "g-rev", requesterScope: "s", providerId: "local", pairingEpoch: "e", capabilityId: "pc.system.info", manifestHash: "m", effectiveRisk: .observe, createdAt: nowMs - 10_000, expiresAt: nowMs + 60_000, revokedAt: nowMs - 500)
        XCTAssertTrue(active.isActive(now: now))
        XCTAssertFalse(expired.isActive(now: now))
        XCTAssertFalse(revoked.isActive(now: now))

        // 6) Stale reverse_sse heartbeat (>45_000ms) decays to unknown/paused while preserving activeJobs; local inproc untouched (#6761).
        let mobile = EdgeProvider(
            providerId: "device:p1",
            kind: .mobile,
            platform: .android,
            name: "Phone",
            transport: .reverseSse,
            pairingEpoch: "ep",
            availability: EdgeProviderHealth(
                backhaulReady: .ready,
                canAcceptNewJob: true,
                activeJobs: [EdgeActiveJobSummary(jobId: "j1", resumable: true)],
                networkEpoch: "net-B",
                lastHeartbeatAt: nowMs - 45_001
            ),
            capabilities: [],
            manifestHash: "m"
        )
        let decayed = mobile.decayingStaleHeartbeat(now: now)
        XCTAssertEqual(decayed.availability.backhaulReady, .unknown)
        XCTAssertFalse(decayed.availability.canAcceptNewJob)
        XCTAssertEqual(decayed.availability.activeJobs.count, 1)

        let freshMobile = mobile.decayingStaleHeartbeat(now: Date(timeIntervalSince1970: (nowMs - 1) / 1000))
        XCTAssertEqual(freshMobile.availability.backhaulReady, .ready)

        let localPC = EdgeProvider(
            providerId: "local",
            kind: .local,
            platform: .macos,
            name: "Mac",
            transport: .inproc,
            pairingEpoch: "ep",
            availability: EdgeProviderHealth(backhaulReady: .ready, canAcceptNewJob: true, lastHeartbeatAt: nowMs - 999_999),
            capabilities: [],
            manifestHash: "m"
        )
        XCTAssertEqual(localPC.decayingStaleHeartbeat(now: now).availability.backhaulReady, .ready)
    }
}
