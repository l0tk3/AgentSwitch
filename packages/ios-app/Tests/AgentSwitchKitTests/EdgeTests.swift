import Foundation
import XCTest
@testable import AgentSwitchKit
@testable import AgentSwitchLive

final class EdgeTests: XCTestCase {

    // MARK: - 1. Cross-Platform 7 Shared `paramsDigest` Vectors (edge-params-vectors-6641.json)

    func testAllSevenSharedParamsDigestVectorsMatchByteForByte() throws {
        struct Vector: Equatable {
            let id: String
            let params: [String: EdgeJSONValue]
            let canonical: String
            let utf8Base64: String
            let paramsDigest: String
        }

        let vectors: [Vector] = [
            Vector(
                id: "http-base",
                params: [
                    "path": .string("/status"),
                    "method": .string("GET"),
                ],
                canonical: #"{"method":"GET","path":"/status"}"#,
                utf8Base64: "eyJtZXRob2QiOiJHRVQiLCJwYXRoIjoiL3N0YXR1cyJ9",
                paramsDigest: "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44"
            ),
            Vector(
                id: "http-changed-query",
                params: [
                    "path": .string("/status?view=more"),
                    "method": .string("GET"),
                ],
                canonical: #"{"method":"GET","path":"/status?view=more"}"#,
                utf8Base64: "eyJtZXRob2QiOiJHRVQiLCJwYXRoIjoiL3N0YXR1cz92aWV3PW1vcmUifQ==",
                paramsDigest: "c68d0ae5a377fa9d58b6968a286f33923ac0a4b5964fb44c1329ebf7ebe296bc"
            ),
            Vector(
                id: "encoding",
                params: [
                    "text": .string("中文 🌍"),
                    "list": .array([
                        .null,
                        .bool(false),
                        .bool(true),
                        .object(["b": .int(2), "a": .int(1)]),
                    ]),
                    "escaped": .string("quote\" slash/ backslash\\ newline\n tab\t"),
                ],
                canonical: "{\"escaped\":\"quote\\\" slash/ backslash\\\\ newline\\n tab\\t\",\"list\":[null,false,true,{\"a\":1,\"b\":2}],\"text\":\"中文 🌍\"}",
                utf8Base64: "eyJlc2NhcGVkIjoicXVvdGVcIiBzbGFzaC8gYmFja3NsYXNoXFwgbmV3bGluZVxuIHRhYlx0IiwibGlzdCI6W251bGwsZmFsc2UsdHJ1ZSx7ImEiOjEsImIiOjJ9XSwidGV4dCI6IuS4reaWhyDwn4yNIn0=",
                paramsDigest: "7b04ef607f73407889d2667c186888d6da7e4290262ea79f60809b926687fd02"
            ),
            Vector(
                id: "utf16-key-order",
                params: [
                    "\u{E000}": .int(1),
                    "😀": .int(2),
                    "中文": .int(3),
                    "abc": .int(4),
                ],
                canonical: "{\"abc\":4,\"中文\":3,\"😀\":2,\"\u{E000}\":1}",
                utf8Base64: "eyJhYmMiOjQsIuS4reaWhyI6Mywi8J+YgCI6Miwi7oCAIjoxfQ==",
                paramsDigest: "44ca46237e8accb9e08c83e74c6e280acd5744a063c3c25e79f809449a4188c4"
            ),
            Vector(
                id: "numbers",
                params: [
                    "z": .double(1e-7),
                    "y": .double(0.000001),
                    "x": .double(0.5),
                    "w": .double(0),
                    "v": .double(9_007_199_254_740_991),
                ],
                canonical: #"{"v":9007199254740991,"w":0,"x":0.5,"y":0.000001,"z":1e-7}"#,
                utf8Base64: "eyJ2Ijo5MDA3MTk5MjU0NzQwOTkxLCJ3IjowLCJ4IjowLjUsInkiOjAuMDAwMDAxLCJ6IjoxZS03fQ==",
                paramsDigest: "7d9855038f3ab8f5b7cc83420339332c27fc8788e1bac7ee6e342607a4b08ff3"
            ),
            Vector(
                id: "composed",
                params: ["text": .string("\u{00E9}")],
                canonical: "{\"text\":\"\u{00E9}\"}",
                utf8Base64: "eyJ0ZXh0Ijoiw6kifQ==",
                paramsDigest: "42d3cbf59fdccced04e5dff14433fb52d34d58e385e9770ffd896ff517d63b92"
            ),
            Vector(
                id: "decomposed",
                params: ["text": .string("e\u{0301}")],
                canonical: "{\"text\":\"e\u{0301}\"}",
                utf8Base64: "eyJ0ZXh0IjoiZcyBIn0=",
                paramsDigest: "9b53287cd41955684903378d2b1b4a3ddea9d80d67dcd026319a7c5a9a8a8b42"
            ),
        ]

        XCTAssertEqual(vectors.count, 7)
        for v in vectors {
            let canonical = EdgeCanonical.json(v.params)
            XCTAssertEqual(canonical, v.canonical, "canonical mismatch for \(v.id)")
            let b64 = Data(canonical.utf8).base64EncodedString()
            XCTAssertEqual(b64, v.utf8Base64, "utf8Base64 mismatch for \(v.id)")
            let digest = EdgeCanonical.sha256Hex(canonical)
            XCTAssertEqual(digest, v.paramsDigest, "paramsDigest mismatch for \(v.id)")

            // Also verify ExecLease single-source check passes for every vector AND ignores poisoned `lease.params`
            let lease = EdgeExecLease(
                jobId: "job-\(v.id)",
                approvalDigest: "appr-1",
                pairingEpoch: "pe-1",
                dispatchEpoch: 2,
                leaseExpiresAt: 2_000,
                params: ["poisoned": .string("must-be-ignored")],
                canonicalParamsJson: canonical
            )
            let parsed = try lease.verifyAndParseParams(
                expectedJobId: "job-\(v.id)",
                expectedPairingEpoch: "pe-1",
                expectedDispatchEpoch: 2,
                savedParamsDigest: v.paramsDigest,
                nowMs: 1_000
            )
            XCTAssertNil(parsed["poisoned"], "must parse ONLY canonicalParamsJson for \(v.id)")
            XCTAssertEqual(EdgeCanonical.sha256Hex(EdgeCanonical.json(parsed)), v.paramsDigest, v.id)
        }
    }

    func testExecLeaseRejectsMissingOrTamperedCanonicalJsonAndExpiredLease() {
        let baseDigest = "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44"

        let missingCanonical = EdgeExecLease(
            jobId: "j1", approvalDigest: "a1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            leaseExpiresAt: 5_000, params: ["method": .string("GET")], canonicalParamsJson: nil
        )
        XCTAssertThrowsError(try missingCanonical.verifyAndParseParams(
            expectedJobId: "j1", expectedPairingEpoch: "pe-1", expectedDispatchEpoch: 1,
            savedParamsDigest: baseDigest, nowMs: 1_000
        )) { err in
            XCTAssertEqual((err as? EdgeFailure)?.code, .edgeConflict)
        }

        let tampered = EdgeExecLease(
            jobId: "j1", approvalDigest: "a1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            leaseExpiresAt: 5_000, params: nil, canonicalParamsJson: #"{"method":"DELETE","path":"/status"}"#
        )
        XCTAssertThrowsError(try tampered.verifyAndParseParams(
            expectedJobId: "j1", expectedPairingEpoch: "pe-1", expectedDispatchEpoch: 1,
            savedParamsDigest: baseDigest, nowMs: 1_000
        )) { err in
            XCTAssertEqual((err as? EdgeFailure)?.code, .edgeConflict)
        }

        let expired = EdgeExecLease(
            jobId: "j1", approvalDigest: "a1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            leaseExpiresAt: 999, params: nil, canonicalParamsJson: #"{"method":"GET","path":"/status"}"#
        )
        XCTAssertThrowsError(try expired.verifyAndParseParams(
            expectedJobId: "j1", expectedPairingEpoch: "pe-1", expectedDispatchEpoch: 1,
            savedParamsDigest: baseDigest, nowMs: 1_000
        )) { err in
            XCTAssertEqual((err as? EdgeFailure)?.code, .edgeExpired)
        }
    }

    // MARK: - 2. Static Manifest Hash Stability & TN3179 Three-State Availability

    func testManifestHashExcludesDynamicRuntimeAvailability() {
        let capsUndetermined = EdgeMobileCapabilities.manifests(localNetwork: .undetermined)
        let capsGranted = EdgeMobileCapabilities.manifests(localNetwork: .granted)
        let capsDenied = EdgeMobileCapabilities.manifests(localNetwork: .denied)

        XCTAssertEqual(capsUndetermined.map(\.id), ["mobile.net.path", "mobile.net.diag", "mobile.net.http"])
        XCTAssertEqual(capsUndetermined[0].runtimeAvailability.status, .available)
        XCTAssertEqual(capsUndetermined[1].runtimeAvailability.status, .needsUserAction)
        XCTAssertEqual(capsGranted[1].runtimeAvailability.status, .available)
        XCTAssertEqual(capsDenied[1].runtimeAvailability.status, .unavailable)
        XCTAssertEqual(capsDenied[1].runtimeAvailability.reason, "permission_denied")

        let h1 = EdgeCanonical.manifestHash(for: capsUndetermined)
        let h2 = EdgeCanonical.manifestHash(for: capsGranted)
        let h3 = EdgeCanonical.manifestHash(for: capsDenied)
        XCTAssertEqual(h1, h2)
        XCTAssertEqual(h2, h3)
    }

    // MARK: - 3. SSRF, IP Classification, DNS Mixed-Record Defense, & Isolated Field Stack

    func testSSRFBlocksLoopbackMetadataTransitionsAmbiguousAndTraversal() async {
        // Ambiguous IP spellings
        for badHost in ["0177.0.0.1", "0x7f.0.0.1", "127.1", "2130706433", "010.0.0.1"] {
            XCTAssertTrue(EdgeSSRF.hasAmbiguousIpSpelling(badHost), badHost)
            XCTAssertThrowsError(try EdgeSSRF.parseStructuredTarget(origin: "https://\(badHost)", relativePath: "/"))
        }

        // Userinfo / origin with path / plaintext http without allowHttp
        XCTAssertThrowsError(try EdgeSSRF.parseStructuredTarget(origin: "https://user:pass@example.com"))
        XCTAssertThrowsError(try EdgeSSRF.parseStructuredTarget(origin: "https://example.com/extra"))
        XCTAssertThrowsError(try EdgeSSRF.parseStructuredTarget(origin: "http://example.com", allowHttp: false))

        // Path traversal
        for badPath in ["//evil.com", "/a/../b", "/a/%2e%2e/b", "/a/%5cb", "/ok#frag", "relative"] {
            XCTAssertThrowsError(try EdgeSSRF.assertSafeRelativePath(badPath), badPath)
        }
        XCTAssertEqual(try? EdgeSSRF.assertSafeRelativePath("/api/v1/health?ok=1"), "/api/v1/health?ok=1")

        // IP classifications
        let localSet: Set<String> = ["192.168.1.99"]
        let forbiddenIps = [
            "127.0.0.1", "0.0.0.0", "169.254.169.254", "100.100.100.200",
            "224.0.0.1", "240.0.0.1", "192.0.2.1", "198.18.0.1",
            "::1", "::", "fe80::1", "ff02::1", "fd00:0ec2::0254",
            "::ffff:127.0.0.1", "::ffff:7f00:1", "64:ff9b::1.2.3.4",
            "2002::1", "2001:0::1", "100::1", "2001:db8::1", "192.168.1.99",
        ]
        for ip in forbiddenIps {
            XCTAssertEqual(EdgeSSRF.classifyIp(ip, localIps: localSet), .forbidden, "Expected forbidden: \(ip)")
        }

        for lanIp in ["10.0.0.5", "172.16.1.2", "192.168.1.50", "100.64.0.1", "fd12::1"] {
            XCTAssertEqual(EdgeSSRF.classifyIp(lanIp, localIps: localSet), .privateLAN, "Expected private_lan: \(lanIp)")
        }
        XCTAssertEqual(EdgeSSRF.classifyIp("93.184.216.34", localIps: localSet), .public)

        // Mixed A/AAAA DNS containing ONE forbidden address must reject entire request
        let mixedPolicy = EdgeSSRFPolicy(
            forbiddenPorts: { [4714] },
            allowApprovedPrivate: true,
            allowHttp: false,
            lookupAll: { _ in [EdgeResolvedAddress(address: "93.184.216.34", family: 4), EdgeResolvedAddress(address: "::ffff:127.0.0.1", family: 6)] },
            localInterfaceIps: { [] }
        )
        do {
            _ = try await EdgeSSRF.resolveAndVerifyTarget(origin: "https://dual.example.com", relativePath: "/", policy: mixedPolicy)
            XCTFail("Mixed DNS containing loopback must be rejected")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeSSRFBlocked)
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        // Private LAN requires explicit allowApprovedPrivate
        let strictLanPolicy = EdgeSSRFPolicy(allowApprovedPrivate: false, localInterfaceIps: { [] })
        do {
            _ = try await EdgeSSRF.resolveAndVerifyTarget(origin: "https://192.168.1.50:8443", relativePath: "/status", policy: strictLanPolicy)
            XCTFail("Private LAN without allowApprovedPrivate must be blocked")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeSSRFBlocked)
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        let approvedLanPolicy = EdgeSSRFPolicy(allowApprovedPrivate: true, localInterfaceIps: { [] })
        let plan = try? await EdgeSSRF.resolveAndVerifyTarget(origin: "https://192.168.1.50:8443", relativePath: "/status", policy: approvedLanPolicy)
        XCTAssertEqual(plan?.pinnedIp, "192.168.1.50")

        // Protected control port 4714 blocked even if public
        let portPolicy = EdgeSSRFPolicy(
            forbiddenPorts: { [4714, 9443] },
            allowApprovedPrivate: true,
            localInterfaceIps: { [] }
        )
        do {
            _ = try await EdgeSSRF.resolveAndVerifyTarget(origin: "https://192.168.1.50:4714", relativePath: "/", policy: portPolicy)
            XCTFail("Control port 4714 must be blocked")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeSSRFBlocked)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testIsolatedFieldConfigurationAndRedirectBlockingDelegate() {
        let cfg = EdgeFieldClient.isolatedConfiguration(timeoutSec: 12)
        XCTAssertFalse(cfg.waitsForConnectivity)
        XCTAssertNil(cfg.urlCache)
        XCTAssertNil(cfg.httpCookieStorage)
        XCTAssertFalse(cfg.httpShouldSetCookies)
        XCTAssertNil(cfg.urlCredentialStorage)
        XCTAssertEqual(cfg.httpMaximumConnectionsPerHost, 1)
        XCTAssertEqual(cfg.connectionProxyDictionary?.count, 0)

        let delegate = EdgeFieldSessionDelegate()
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://example.com/start")!
        let task = session.dataTask(with: url)
        let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://127.0.0.1/steal"])!
        let nextReq = URLRequest(url: URL(string: "https://127.0.0.1/steal")!)

        let exp = expectation(description: "redirect blocked")
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: nextReq) { result in
            XCTAssertNil(result, "Field stack must NEVER follow redirects")
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2)
        XCTAssertTrue(delegate.redirectBlocked)
    }

    // MARK: - 4. Local Redaction & Fail-Closed `edge_withheld`

    func testRedactorScrubsMultiEncodingSecretsAndFailsClosedOnCompressedOrBinary() {
        let secret = EdgeInjectedSecret(label: "local_tok", value: "SuperSecret99!", account: "admin")
        let redactor = EdgeRedactor(secrets: [secret], maxBytes: 4096)

        let b64 = Data("admin:SuperSecret99!".utf8).base64EncodedString()
        let raw = "raw=SuperSecret99! b64=\(b64) upper=SUPERSECRET99!"
        switch redactor.redactText(raw) {
        case .ok(let clean, let count):
            XCTAssertFalse(clean.contains("SuperSecret99!"))
            XCTAssertFalse(clean.contains(b64))
            XCTAssertGreaterThanOrEqual(count, 3)
            XCTAssertTrue(clean.contains("[REDACTED:local_tok]"))
        case .withheld:
            XCTFail("Expected text redaction to succeed")
        }

        // Non-identity Content-Encoding fails closed
        switch redactor.redactBodyBytes(Data("ok".utf8), contentEncoding: "gzip") {
        case .withheld(let code): XCTAssertEqual(code, .edgeWithheld)
        case .ok: XCTFail("Non-identity Content-Encoding must fail closed")
        }

        // Invalid UTF-8 bytes fail closed
        switch redactor.redactBodyBytes(Data([0xFF, 0xFE, 0x00, 0x01]), contentEncoding: "identity") {
        case .withheld(let code): XCTAssertEqual(code, .edgeWithheld)
        case .ok: XCTFail("Invalid UTF-8 must fail closed")
        }

        // Sensitive headers dropped unconditionally
        switch EdgeHeaderProjector.project(["Set-Cookie": "sid=1", "Authorization": "Bearer x", "X-Ok": "SuperSecret99!"], redactor: redactor) {
        case .ok(let headers, _):
            XCTAssertNil(headers["set-cookie"])
            XCTAssertNil(headers["authorization"])
            XCTAssertEqual(headers["x-ok"], .string("[REDACTED:local_tok]"))
        case .withheld:
            XCTFail("Header projection should scrub X-Ok and drop Set-Cookie/Authorization")
        }
    }

    // MARK: - 5. Partition Store Isolation (`fullNodeFingerprint, deviceId, pairingEpoch`)

    func testPartitionStoreIsolatesNodesAndPairingEpochs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileEdgePartitionStore(directory: dir)

        let keyA1 = EdgePartitionKey(nodeFingerprint: "AAAA1111", deviceId: "dev-1", pairingEpoch: "pe-1")
        let keyA2 = EdgePartitionKey(nodeFingerprint: "aaaa1111", deviceId: "dev-1", pairingEpoch: "pe-2")
        let keyB1 = EdgePartitionKey(nodeFingerprint: "bbbb2222", deviceId: "dev-2", pairingEpoch: "pe-1")

        var stateA1 = EdgePartitionState()
        stateA1.cursor = 42
        stateA1.completedJobIds.insert("job-old")
        try store.save(stateA1, for: keyA1)

        // Switching to Mac B sees a clean empty partition
        XCTAssertEqual(try store.load(for: keyB1).cursor, 0)
        XCTAssertTrue(try store.load(for: keyB1).completedJobIds.isEmpty)

        // Re-pairing Mac A (new pairingEpoch) NEVER inherits old cursor or jobs
        XCTAssertEqual(try store.load(for: keyA2).cursor, 0)
        XCTAssertTrue(try store.load(for: keyA2).completedJobIds.isEmpty)

        // Switching back to original Mac A partition restores cursor 42
        XCTAssertEqual(try store.load(for: keyA1).cursor, 42)
        XCTAssertTrue(try store.load(for: keyA1).completedJobIds.contains("job-old"))

        // Clearing Mac A removes only Mac A partitions
        var stateB = EdgePartitionState()
        stateB.cursor = 7
        try store.save(stateB, for: keyB1)
        try store.clearNode(fingerprint: "aaaa1111")
        XCTAssertEqual(try store.load(for: keyA1).cursor, 0)
        XCTAssertEqual(try store.load(for: keyB1).cursor, 7)
    }

    // MARK: - 6. Atomic `pending → stream`, `gap`, Heartbeat, AppLock Gate, & Single-Source Lease Execution

    func testEdgeRuntimeLifecycleReconcileGapHeartbeatLockGateAndSingleSourceLease() async throws {
        let canonicalParams = "{}"
        let paramsDigest = EdgeCanonical.sha256Hex(canonicalParams)
        let manifestHash = EdgeCanonical.manifestHash(for: EdgeMobileCapabilities.manifests(localNetwork: .granted))

        let pendingJob = EdgePendingJob(
            jobId: "job-path-1",
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 1,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.pathId,
            manifestHash: manifestHash,
            requesterScope: "local:terminal:t1:se1",
            requesterHandle: "daemon",
            targetOrigin: nil,
            executionState: .pendingApproval,
            deliveryState: .pending,
            createdAt: 1_000,
            deadlineAt: 60_000,
            effectiveRisk: .observe,
            canonicalActionPath: "/",
            impactSummary: "Observe network path",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: paramsDigest
        )

        let mockAPI = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1",
            manifestHash: manifestHash,
            pendingCursor: 10,
            pendingJobs: [pendingJob],
            leaseToReturn: EdgeExecLease(
                jobId: "job-path-1",
                approvalDigest: "appr-digest",
                pairingEpoch: "pe-1",
                dispatchEpoch: 2,
                leaseExpiresAt: 60_000,
                params: ["poisoned": .string("ignored")],
                canonicalParamsJson: canonicalParams
            )
        )
        let store = MemoryEdgePartitionStore()
        let executor = DefaultEdgeCapabilityExecutor(pathProvider: {
            EdgeNetworkPathSnapshot(
                status: "satisfied",
                interfaceTypes: ["wifi"],
                isExpensive: false,
                isConstrained: false,
                supportsIPv4: true,
                supportsIPv6: true,
                networkEpoch: "net-abc",
                observedAtMs: 1_500,
                backhaulReady: .ready
            )
        })

        // Start LOCKED (AppLock locked): can register/receive notice-ack, CANNOT approve!
        let runtime = EdgeRuntime(
            nodeFingerprint: "fp-mac-1",
            deviceId: "dev-1",
            api: mockAPI,
            store: store,
            executor: executor,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: false, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-abc",
            nowMs: { 2_000 }
        )

        let cursor = try await runtime.registerAndReconcile()
        XCTAssertEqual(cursor, 10)
        // Notice-ack sent for pending job, but NOT executed!
        XCTAssertEqual(mockAPI.noticeAckedJobIds, ["job-path-1"])
        XCTAssertTrue(mockAPI.submittedResults.isEmpty)

        // Attempt approval while AppLock is locked -> MUST fail closed with approvalUnavailable
        do {
            _ = try await runtime.approve(jobId: "job-path-1")
            XCTFail("Locked AppLock must block Edge approval")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .approvalUnavailable)
        }

        // Authenticated SSE heartbeat -> replies POST /edge/heartbeat with (pairingEpoch, connectionEpoch)
        let hbData = #"{"deviceId":"dev-1","pairingEpoch":"pe-1","connectionEpoch":"conn-99","ts":2000}"#
        await runtime.handleSSEMessage(SSEMessage(id: nil, event: "heartbeat", data: hbData))
        let snapAfterHB = await runtime.currentSnapshot
        XCTAssertEqual(snapAfterHB.backhaulReady, .ready)
        XCTAssertEqual(snapAfterHB.connectionEpoch, "conn-99")
        XCTAssertEqual(mockAPI.heartbeats.last?.connectionEpoch, "conn-99")

        // SSE `event: gap` triggers full pending reconcile
        let regBeforeGap = mockAPI.pendingCalls
        await runtime.handleSSEMessage(SSEMessage(id: nil, event: "gap", data: #"{"cursor":15,"pairingEpoch":"pe-1","requireFullReconcile":true}"#))
        XCTAssertGreaterThan(mockAPI.pendingCalls, regBeforeGap)

        // Unlock AppLock -> foreground approve -> verifies ExecLease -> executes mobile.net.path -> reports fixed steps & result
        await runtime.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
        mockAPI.failFirstResultSubmit = true // Verify idempotent retry buffers until deliveryAcked == true
        let approvalReply = try await runtime.approve(jobId: "job-path-1")
        XCTAssertEqual(approvalReply.dispatchEpoch, 2)
        await runtime.waitForAllRunningJobs()

        // First result POST failed -> still buffered in partition store!
        let snapBuffered = await runtime.currentSnapshot
        XCTAssertEqual(snapBuffered.pendingResultCount, 1)

        // Reconnect reconcile flushes buffered result idempotently until deliveryAcked == true
        mockAPI.failFirstResultSubmit = false
        await runtime.flushPendingResults()
        let snapFinal = await runtime.currentSnapshot
        XCTAssertEqual(snapFinal.pendingResultCount, 0)
        XCTAssertEqual(mockAPI.submittedResults.last?.state, .succeeded)
        XCTAssertEqual(mockAPI.submittedResults.last?.result?["interfaceTypes"], .array([.string("wifi")]))
        XCTAssertTrue(mockAPI.progressSteps.contains(.started))
        XCTAssertTrue(mockAPI.progressSteps.contains(.uploading))
    }

    // MARK: - 7. APNs `PushAlert` `edge_job` Route Compatibility

    func testPushAlertSupportsEdgeJobRouteWithoutBreakingLegacyAlerts() throws {
        let legacyJSON = #"{"kind":"needsYou","title":"Terminal","body":"Waiting","terminal":"t1","mac":"aabb","at":1000}"#
        let legacy = try JSONDecoder().decode(PushAlert.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.terminal, "t1")
        XCTAssertNil(legacy.route)
        XCTAssertNil(legacy.jobId)

        let edgeJSON = #"{"kind":"needsYou","title":"Edge Approval","body":"mobile.net.http","route":"edge_job","jobId":"job-99","nodeFingerprint":"ccdd","at":2000}"#
        let edgeAlert = try JSONDecoder().decode(PushAlert.self, from: Data(edgeJSON.utf8))
        XCTAssertEqual(edgeAlert.route, "edge_job")
        XCTAssertEqual(edgeAlert.jobId, "job-99")
        XCTAssertEqual(edgeAlert.nodeFingerprint, "ccdd")
    }

    // MARK: - 8. Daemon `4bcff851` Wire Compatibility (#6673, #6676, #6677)

    func testWireFixturesMixedRestartSsePayloadCancelRequestedAndDispatchEpochRules() async throws {
        // 1) Mixed-after-restart: reconciling job missing `paramsDigest`/`method` + fresh pending_approval on same page
        let mixedJSON = """
        {"snapshot":true,"cursor":4,"pairingEpoch":"pe-wire","jobs":[
          {"jobId":"ejob_recon","providerId":"device:dev-1","pairingEpoch":"pe-wire","dispatchEpoch":1,"execLeaseIssued":true,
           "capabilityId":"mobile.net.http","manifestHash":"mh1","requesterScope":"local:terminal:f:1","requesterHandle":null,
           "targetOrigin":"https://fixture.invalid:8443","executionState":"reconciling","deliveryState":"delivered",
           "cancelRequestedAt":null,"createdAt":1800000000000,"deadlineAt":1800000060000},
          {"jobId":"ejob_new","providerId":"device:dev-1","pairingEpoch":"pe-wire","dispatchEpoch":0,"execLeaseIssued":false,
           "capabilityId":"mobile.net.http","manifestHash":"mh1","requesterScope":"local:terminal:f:1","requesterHandle":null,
           "targetOrigin":"https://fixture.invalid:8443","executionState":"pending_approval","deliveryState":"pending",
           "cancelRequestedAt":null,"createdAt":1800000000500,"deadlineAt":1800000060500,
           "effectiveRisk":"mutating","method":"GET","targetIdentity":null,"canonicalActionPath":"GET /status",
           "impactSummary":"Fixture HTTPS","credentialRef":"none","credentialVersion":"none",
           "paramsDigest":"66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44"}
        ]}
        """
        let mixed = try JSONDecoder().decode(EdgePendingResponse.self, from: Data(mixedJSON.utf8))
        XCTAssertEqual(mixed.jobs.count, 2)
        XCTAssertEqual(mixed.jobs[0].executionState, .reconciling)
        XCTAssertNil(mixed.jobs[0].paramsDigest)
        XCTAssertEqual(mixed.jobs[1].executionState, .pendingApproval)
        XCTAssertEqual(mixed.jobs[1].dispatchEpoch, 0)

        // 2) SSE `job_pending_approval` data.payload omits execLeaseIssued/deliveryState/cancelRequestedAt
        let ssePayload = """
        {"seq":1,"deviceId":"dev-1","pairingEpoch":"pe-wire","eventType":"job_pending_approval","jobId":"ejob_sse",
         "payload":{"jobId":"ejob_sse","providerId":"device:dev-1","pairingEpoch":"pe-wire","executionState":"pending_approval",
           "dispatchEpoch":0,"deadlineAt":1800000060000,"createdAt":1800000000000,"capabilityId":"mobile.net.http",
           "manifestHash":"mh1","requesterScope":"local:terminal:f:1","requesterHandle":null,"effectiveRisk":"mutating",
           "method":"GET","targetOrigin":"https://fixture.invalid:8443","targetIdentity":null,"canonicalActionPath":"GET /status",
           "impactSummary":"Fixture","credentialRef":"local_device_secret","credentialVersion":"pending_device",
           "paramsDigest":"66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44"},
         "createdAt":1800000000000}
        """
        let mockAPI = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-wire",
            manifestHash: "mh1",
            pendingCursor: 0,
            pendingJobs: [],
            leaseToReturn: EdgeExecLease(
                jobId: "ejob_sse",
                approvalDigest: "ad",
                pairingEpoch: "pe-wire",
                dispatchEpoch: 1,
                leaseExpiresAt: 1_800_000_060_000,
                params: nil,
                canonicalParamsJson: #"{"method":"GET","path":"/status"}"#
            )
        )
        let store = MemoryEdgePartitionStore()
        let executor = DefaultEdgeCapabilityExecutor(pathProvider: {
            EdgeNetworkPathSnapshot(status: "satisfied", interfaceTypes: ["wifi"], isExpensive: false, isConstrained: false,
                                    supportsIPv4: true, supportsIPv6: true, networkEpoch: "net-1", observedAtMs: 1_800_000_000_000, backhaulReady: .ready)
        })
        let runtime = EdgeRuntime(
            nodeFingerprint: "fp-wire",
            deviceId: "dev-1",
            api: mockAPI,
            store: store,
            executor: executor,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: nil,
            nowMs: { 1_800_000_000_500 }
        )
        _ = try await runtime.registerAndReconcile()
        await runtime.handleSSEMessage(SSEMessage(id: "1", event: "job_pending_approval", data: ssePayload))
        let snap1 = await runtime.currentSnapshot
        XCTAssertEqual(snap1.pendingApprovals.map(\.jobId), ["ejob_sse"])
        XCTAssertEqual(snap1.cursor, 1)

        // 3) Network capability rejects missing networkEpoch, missing tls_sha256:, and unresolved `pending_device` (#6676)
        do {
            _ = try await runtime.approve(jobId: "ejob_sse", targetIdentity: "tls_sha256:aaaa", credentialVersion: "v1")
            XCTFail("nil networkEpoch must be rejected for network target")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }

        await runtime.updateNetwork(networkEpoch: "net-1")
        do {
            _ = try await runtime.approve(jobId: "ejob_sse", targetIdentity: nil, credentialVersion: "v1")
            XCTFail("HTTPS target without tls_sha256: must be rejected")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
        do {
            _ = try await runtime.approve(jobId: "ejob_sse", targetIdentity: "tls_sha256:aaaa", credentialVersion: nil)
            XCTFail("Unresolved pending_device credentialVersion must be rejected")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }

        // 4) SSE `job_cancel_requested` removes pending job and blocks subsequent approval (#6677)
        let cancelSSE = #"{"seq":2,"deviceId":"dev-1","pairingEpoch":"pe-wire","eventType":"job_cancel_requested","jobId":"ejob_sse","payload":{"jobId":"ejob_sse","executionState":"canceled","cancelRequestedAt":1800000000500},"createdAt":1800000000500}"#
        await runtime.handleSSEMessage(SSEMessage(id: "2", event: "job_cancel_requested", data: cancelSSE))
        let snap2 = await runtime.currentSnapshot
        XCTAssertTrue(snap2.pendingApprovals.isEmpty)
        XCTAssertEqual(snap2.cursor, 2)
    }
}

// MARK: - Deterministic Mock Backhaul API

private final class MockEdgeBackhaulAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let lock = NSLock()
    let pairingEpoch: String
    let manifestHash: String
    let pendingCursor: Int
    var pendingJobs: [EdgePendingJob]
    let leaseToReturn: EdgeExecLease

    var noticeAckedJobIds: [String] = []
    var heartbeats: [EdgeHeartbeatBody] = []
    var progressSteps: [EdgeProgressStep] = []
    var submittedResults: [EdgeResultBody] = []
    var pendingCalls = 0
    var failFirstResultSubmit = false

    init(pairingEpoch: String, manifestHash: String, pendingCursor: Int, pendingJobs: [EdgePendingJob], leaseToReturn: EdgeExecLease) {
        self.pairingEpoch = pairingEpoch
        self.manifestHash = manifestHash
        self.pendingCursor = pendingCursor
        self.pendingJobs = pendingJobs
        self.leaseToReturn = leaseToReturn
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: pairingEpoch, manifestHash: manifestHash)
    }

    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply {
        lock.withLock { heartbeats.append(body) }
        return EdgeHeartbeatReply(ok: true)
    }

    func edgePendingJobs() async throws -> EdgePendingResponse {
        lock.withLock {
            pendingCalls += 1
            return EdgePendingResponse(snapshot: true, cursor: pendingCursor, pairingEpoch: pairingEpoch, jobs: pendingJobs)
        }
    }

    func edgeStream(after cursor: Int) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let resp = HTTPURLResponse(url: URL(string: "https://127.0.0.1/edge/stream")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let stream = AsyncThrowingStream<Data, Error> { $0.finish() }
        return (resp, stream)
    }

    func edgeNoticeAck(jobId: String) async throws -> EdgeNoticeAckReply {
        lock.withLock { noticeAckedJobIds.append(jobId) }
        return EdgeNoticeAckReply(ok: true, jobId: jobId, deliveryState: .delivered)
    }

    func edgeSubmitApproval(jobId: String, body: EdgeApprovalBody) async throws -> EdgeApprovalReply {
        lock.withLock { pendingJobs.removeAll { $0.jobId == jobId } }
        return EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: body.decision == "approve" ? .accepted : .denied,
            dispatchEpoch: leaseToReturn.dispatchEpoch,
            lease: body.decision == "approve" ? leaseToReturn : nil
        )
    }

    func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply {
        EdgeClaimReply(ok: true, jobId: jobId, executionState: .accepted, lease: leaseToReturn)
    }

    func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply {
        lock.withLock { progressSteps.append(step) }
        return EdgeProgressReply(ok: true, jobId: jobId, executionState: .running, lastCompletedStep: step.rawValue)
    }

    func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply {
        let shouldFail = lock.withLock { () -> Bool in
            if failFirstResultSubmit {
                failFirstResultSubmit = false
                return true
            }
            submittedResults.append(body)
            return false
        }
        if shouldFail {
            throw APIError.transport("simulated drop")
        }
        return EdgeResultReply(ok: true, deliveryAcked: true, alreadyTerminal: false, jobId: jobId, executionState: body.state)
    }
}
