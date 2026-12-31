import Foundation
import Network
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

        XCTAssertEqual(
            capsUndetermined.map(\.id),
            [
                "mobile.net.path",
                "mobile.net.tcp_batch",
                "mobile.net.tcp",
                "mobile.net.dns",
                "mobile.net.udp",
                "mobile.net.diag",
                "mobile.net.http",
            ]
        )
        XCTAssertEqual(capsUndetermined[0].runtimeAvailability.status, .available)
        XCTAssertEqual(capsUndetermined[1].runtimeAvailability.status, .needsUserAction)
        XCTAssertEqual(capsUndetermined[1].runtimeAvailability.reason, "ios_local_network_permission_undetermined")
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

        // Invalid UTF-8 bytes, NUL bytes, and binary Content-Type fail closed (#6735 B3)
        switch redactor.redactBodyBytes(Data([0xFF, 0xFE, 0x00, 0x01]), contentEncoding: "identity") {
        case .withheld(let code): XCTAssertEqual(code, .edgeWithheld)
        case .ok: XCTFail("Invalid UTF-8 must fail closed")
        }
        switch EdgeRedactor(secrets: [], maxBytes: 4096).redactBodyBytes(Data("abc\0def".utf8), contentEncoding: "identity", contentType: "text/plain") {
        case .withheld(let code): XCTAssertEqual(code, .edgeWithheld)
        case .ok: XCTFail("NUL bytes must unconditionally fail closed")
        }
        switch EdgeRedactor(secrets: [], maxBytes: 4096).redactBodyBytes(Data("ok".utf8), contentEncoding: "identity", contentType: "application/octet-stream") {
        case .withheld(let code): XCTAssertEqual(code, .edgeWithheld)
        case .ok: XCTFail("Binary Content-Type must fail closed")
        }

        // Sensitive headers and secret-bearing header names dropped unconditionally (#6735 B3)
        switch EdgeHeaderProjector.project(["Set-Cookie": "sid=1", "Authorization": "Bearer x", "X-SuperSecret99!": "val", "X-Ok": "SuperSecret99!"], redactor: redactor) {
        case .ok(let headers, _):
            XCTAssertNil(headers["set-cookie"])
            XCTAssertNil(headers["authorization"])
            XCTAssertNil(headers["x-supersecret99!"])
            XCTAssertEqual(headers["x-ok"], .string("[REDACTED:local_tok]"))
        case .withheld:
            XCTFail("Header projection should scrub X-Ok and drop Set-Cookie/Authorization/secret-name headers")
        }

        // redactJSON key collision must fail closed (#6735 B3)
        switch redactor.redactJSON(.object(["SuperSecret99!": .int(1), "[REDACTED:local_tok]": .int(2)])) {
        case .withheld(let code): XCTAssertEqual(code, .edgeWithheld)
        case .ok: XCTFail("JSON key collision after redaction must fail closed")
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
            autoApproveNoCredential: false,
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

        // SSE `event: gap` triggers full pending reconcile (cursor catches up to gap notice)
        let regBeforeGap = mockAPI.pendingCalls
        await runtime.handleSSEMessage(SSEMessage(id: nil, event: "gap", data: #"{"cursor":10,"pairingEpoch":"pe-1","requireFullReconcile":true}"#))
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

    // MARK: - 9. Pinned-IP NWConnection HTTP/1.1 Stack, Redirect Blocking & 304 Compatibility (#6725 ①, #6740)

    func testPinnedIPFieldClientSendsHostHeaderBlocks302WithLocationAllows304WithoutLocationAndDefersBeforeWrite() async throws {
        let server = try LocalHTTPStubServer()
        defer { server.stop() }
        let port = server.port

        let lookupCount = TestAtomicCounter()
        let policy = EdgeSSRFPolicy(
            forbiddenPorts: { [4714] },
            allowApprovedPrivate: true,
            allowHttp: true,
            lookupAll: { _ in
                lookupCount.increment()
                return [EdgeResolvedAddress(address: "127.0.0.1", family: 4)]
            },
            localInterfaceIps: { [] },
            testAllowLoopbackHosts: ["127.0.0.1:\(port)"]
        )
        let plan = try await EdgeSSRF.resolveAndVerifyTarget(
            origin: "http://pinned-field.invalid:\(port)",
            relativePath: "/probe?ok=1",
            policy: policy
        )
        XCTAssertEqual(lookupCount.value, 1)
        XCTAssertEqual(plan.pinnedIp, "127.0.0.1")

        let client = EdgeFieldClient()

        // 1) Normal 200: dials 127.0.0.1 directly (0 extra DNS), sends Host: pinned-field.invalid:<port>, invokes beforeWrite AFTER connect
        server.nextResponse = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"
        let beforeWriteCalled = TestAtomicCounter()
        let resp200 = try await client.send(
            plan: plan,
            method: "GET",
            headers: ["X-Test": "1"],
            body: nil,
            expectedTlsIdentity: nil,
            beforeWrite: {
                beforeWriteCalled.increment()
                return nil
            },
            timeoutSec: 5
        )
        XCTAssertEqual(lookupCount.value, 1, "send() must NEVER perform a second DNS lookup")
        XCTAssertEqual(beforeWriteCalled.value, 1)
        XCTAssertEqual(resp200.status, 200)
        XCTAssertEqual(String(data: resp200.body, encoding: .utf8), "hello")
        XCTAssertEqual(resp200.connectedIp, "127.0.0.1")
        XCTAssertTrue(server.lastRequest.contains("GET /probe?ok=1 HTTP/1.1"))
        XCTAssertTrue(server.lastRequest.contains("Host: pinned-field.invalid:\(port)"))
        XCTAssertTrue(server.lastRequest.contains("Accept-Encoding: identity"))
        XCTAssertTrue(server.lastRequest.contains("Connection: close"))

        // 2) 302 with Location -> MUST fail with edgeRedirectBlocked and responseReceived == true
        server.nextResponse = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/secret\r\nContent-Length: 0\r\n\r\n"
        do {
            _ = try await client.send(plan: plan, method: "POST", headers: [:], body: Data("x".utf8), expectedTlsIdentity: nil, timeoutSec: 5)
            XCTFail("302 with Location must be blocked")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeRedirectBlocked)
            XCTAssertTrue(err.responseReceived)
        }

        // 3) 304 Not Modified WITHOUT Location -> MUST NOT be treated as redirect (#6740, Daemon ssrf.ts:615)
        server.nextResponse = "HTTP/1.1 304 Not Modified\r\nETag: \"abc\"\r\n\r\n"
        let resp304 = try await client.send(plan: plan, method: "GET", headers: [:], body: nil, expectedTlsIdentity: nil, timeoutSec: 5)
        XCTAssertEqual(resp304.status, 304)
        XCTAssertTrue(resp304.body.isEmpty)
        XCTAssertFalse(resp304.redirectBlocked)

        // 4) Empty POST includes explicit Content-Length: 0 (#6789 P0-1)
        server.nextResponse = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
        _ = try await client.send(plan: plan, method: "POST", headers: [:], body: nil, expectedTlsIdentity: nil, timeoutSec: 5)
        XCTAssertTrue(server.lastRequest.contains("Content-Length: 0"))

        // 5) Truncated Content-Length body on EOF MUST throw (never return partial 200) (#6789 P0-1)
        server.nextResponse = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial"
        do {
            _ = try await client.send(plan: plan, method: "GET", headers: [:], body: nil, expectedTlsIdentity: nil, timeoutSec: 5)
            XCTFail("Truncated Content-Length body must fail")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeInternalError)
            XCTAssertTrue(err.responseReceived)
            XCTAssertTrue(err.requestSent)
        }

        // 6) Oversized chunk header line without CRLF MUST fail closed with edgeWithheld (#6789 P0-1)
        server.nextResponse = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + String(repeating: "a", count: 5000)
        do {
            _ = try await client.send(plan: plan, method: "GET", headers: [:], body: nil, expectedTlsIdentity: nil, timeoutSec: 5)
            XCTFail("Oversized chunk header line must fail closed")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeWithheld)
            XCTAssertTrue(err.requestSent)
        }
    }

    // MARK: - 10. Deferred Credential Unseal & Pre-DNS Network Guard (#6725 ②, #6728 ①)

    func testDeferredCredentialUnsealAndPreDNSNetworkGuard() async {
        let vault = CountingCredentialVault()
        vault.store(EdgeLocalSecretRecord(ref: "api_tok", version: "v1", value: "top-secret"))
        XCTAssertEqual(try? vault.version(ref: "api_tok"), "v1")
        XCTAssertEqual(vault.loadCount, 0, "version(ref:) must never unseal plaintext")

        let dnsCount = TestAtomicCounter()
        let executor = DefaultEdgeCapabilityExecutor(
            pathProvider: {
                EdgeNetworkPathSnapshot(
                    status: "satisfied", interfaceTypes: ["wifi"], isExpensive: false, isConstrained: false,
                    supportsIPv4: true, supportsIPv6: true, networkEpoch: "net-A", observedAtMs: 1_000, backhaulReady: .ready
                )
            },
            credentialVault: vault,
            lookupAll: { _ in
                dnsCount.increment()
                return []
            },
            localInterfaceIps: { [] }
        )

        // DNS returns empty -> 0 credential unseals
        let httpCtx = EdgeExecutionContext(
            jobId: "j-dns-empty",
            capabilityId: EdgeMobileCapabilities.httpId,
            targetOrigin: "https://example.invalid",
            targetIdentity: "tls_sha256:0000",
            credentialRef: "api_tok",
            credentialVersion: "v1",
            allowApprovedPrivate: false,
            params: ["method": .string("GET"), "path": .string("/status")],
            timeoutSec: 5,
            networkEpoch: "net-A"
        )
        do {
            _ = try await executor.execute(httpCtx) { _ in }
            XCTFail("Empty DNS must fail")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeSSRFBlocked)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(vault.loadCount, 0, "Credential must NOT be loaded when DNS fails")

        // Diag approved on net-OLD while device is on net-A -> 0 DNS lookups
        let dnsBeforeDiag = dnsCount.value
        let diagCtx = EdgeExecutionContext(
            jobId: "j-diag-stale",
            capabilityId: EdgeMobileCapabilities.diagId,
            targetOrigin: "https://example.invalid",
            targetIdentity: "tls_sha256:0000",
            credentialRef: "none",
            credentialVersion: "none",
            allowApprovedPrivate: false,
            params: [:],
            timeoutSec: 5,
            networkEpoch: "net-OLD"
        )
        do {
            _ = try await executor.execute(diagCtx) { _ in }
            XCTFail("Diag with stale networkEpoch must fail before DNS")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(dnsCount.value, dnsBeforeDiag, "Stale networkEpoch must stop diag BEFORE DNS")
    }

    // MARK: - 11. 512 KiB Final JSON Cap, #6737 Lease networkEpoch, Saved Grants, Post-Await & Disk Hardening

    func testResultSizeCapDowngradesEscapedOversizeToUnknownWithheld() async throws {
        let canonical = #"{"method":"GET","path":"/big"}"#
        let digest = EdgeCanonical.sha256Hex(canonical)
        let job = makeNetworkJob(jobId: "j-big", paramsDigest: digest, method: "GET", path: "GET /big")
        let lease = EdgeExecLease(
            jobId: "j-big", approvalDigest: "ad", pairingEpoch: "pe-1",
            networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canonical
        )
        let api = MockEdgeBackhaulAPI(pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [job], leaseToReturn: lease)
        // 360,000 newlines < 512 KiB raw, > 720 KiB once JSON-escaped! (#6711, #6740)
        let exec = StubExecutor { _ in
            EdgeExecutionOutput(result: ["status": .int(200), "body": .string(String(repeating: "\n", count: 360_000))])
        }
        let runtime = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: api, store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
        )
        _ = try await runtime.registerAndReconcile()
        _ = try await runtime.approve(jobId: "j-big", targetIdentity: "tls_sha256:aaaa")
        await runtime.waitForAllRunningJobs()

        XCTAssertEqual(exec.callCount, 1)
        XCTAssertEqual(api.submittedResults.last?.state, .unknown)
        XCTAssertEqual(api.submittedResults.last?.errorCode, .edgeWithheld)
        XCTAssertNil(api.submittedResults.last?.result)
    }

    func testNetworkLeaseMissingOrMismatchedNetworkEpochRejectedAndSavedGrantClaimsWithNetworkEpoch() async throws {
        let canonical = #"{"method":"GET","path":"/status"}"#
        let digest = EdgeCanonical.sha256Hex(canonical)

        // 1) Old-daemon lease missing `networkEpoch` on a network job MUST be rejected with edgeStaleEpoch (#6737, #6740)
        let jobMissing = makeNetworkJob(jobId: "j-missing-net", paramsDigest: digest, method: "GET", path: "GET /status")
        let badLease = EdgeExecLease(
            jobId: "j-missing-net", approvalDigest: "ad", pairingEpoch: "pe-1",
            networkEpoch: nil, dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canonical
        )
        let apiBad = MockEdgeBackhaulAPI(pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [jobMissing], leaseToReturn: badLease)
        let execBad = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
        let rtBad = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: apiBad, store: MemoryEdgePartitionStore(),
            executor: execBad,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
        )
        _ = try await rtBad.registerAndReconcile()
        do {
            _ = try await rtBad.approve(jobId: "j-missing-net", targetIdentity: "tls_sha256:aaaa")
            XCTFail("Network lease without networkEpoch must be rejected")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }
        await rtBad.waitForAllRunningJobs()
        XCTAssertEqual(execBad.callCount, 0)

        // 2) Grant saved on j-1 lets j-2 (queued, new jobId) claim with exact `networkEpoch` and execute (#6732 ①, #6744)
        let job1 = makeNetworkJob(jobId: "j-1", paramsDigest: digest, method: "GET", path: "GET /status")
        let lease1 = EdgeExecLease(
            jobId: "j-1", approvalDigest: "ad1", pairingEpoch: "pe-1",
            networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canonical
        )
        let lease2 = EdgeExecLease(
            jobId: "j-2", approvalDigest: "ad2", pairingEpoch: "pe-1",
            networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canonical
        )
        let apiGrant = MockEdgeBackhaulAPI(pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [job1], leaseToReturn: lease1)
        apiGrant.grantIdToReturn = "grant-1"
        apiGrant.grantExpiresAtToReturn = 120_000
        apiGrant.claimLeaseToReturn = lease2
        let execGrant = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
        let rtGrant = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: apiGrant, store: MemoryEdgePartitionStore(),
            executor: execGrant,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
        )
        _ = try await rtGrant.registerAndReconcile()
        _ = try await rtGrant.approve(jobId: "j-1", grantTtlSec: 300, targetIdentity: "tls_sha256:aaaa")
        await rtGrant.waitForAllRunningJobs()
        XCTAssertEqual(execGrant.callCount, 1)

        // Second queued job arrives via SSE with new jobId -> automatically claimed with `networkEpoch == "net-A"`
        let sseJob2 = """
        {"seq":2,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"job_queued","jobId":"j-2",
         "payload":{"jobId":"j-2","providerId":"device:dev-1","pairingEpoch":"pe-1","executionState":"queued",
           "dispatchEpoch":1,"deadlineAt":60000,"createdAt":2500,"capabilityId":"mobile.net.http",
           "manifestHash":"mh1","requesterScope":"local:terminal:t1:s1","requesterHandle":"daemon","effectiveRisk":"mutating",
           "method":"GET","targetOrigin":"https://192.168.1.50:8443","targetIdentity":"tls_sha256:aaaa",
           "canonicalActionPath":"GET /status","impactSummary":"Check status","credentialRef":"none",
           "credentialVersion":"none","paramsDigest":"\(digest)"},
         "createdAt":2500}
        """
        await rtGrant.handleSSEMessage(SSEMessage(id: "2", event: "job_queued", data: sseJob2))
        await rtGrant.waitForAllRunningJobs()
        XCTAssertEqual(apiGrant.claimedJobs.count, 1)
        XCTAssertEqual(apiGrant.claimedJobs.first?.jobId, "j-2")
        XCTAssertEqual(apiGrant.claimedJobs.first?.networkEpoch, "net-A")
        XCTAssertEqual(execGrant.callCount, 2)

        // 3) Grant scope widening checks (#6773 ①): changed path/digest, changed pin, or escalated risk must NEVER claim
        let sseBadPath = """
        {"seq":3,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"job_queued","jobId":"j-bad-path",
         "payload":{"jobId":"j-bad-path","providerId":"device:dev-1","pairingEpoch":"pe-1","executionState":"queued",
           "dispatchEpoch":1,"deadlineAt":60000,"createdAt":2600,"capabilityId":"mobile.net.http",
           "manifestHash":"mh1","requesterScope":"local:terminal:t1:s1","requesterHandle":"daemon","effectiveRisk":"mutating",
           "method":"GET","targetOrigin":"https://192.168.1.50:8443","targetIdentity":"tls_sha256:aaaa",
           "canonicalActionPath":"GET /version","impactSummary":"Check version","credentialRef":"none",
           "credentialVersion":"none","paramsDigest":"deadbeef"},
         "createdAt":2600}
        """
        let sseBadPin = """
        {"seq":4,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"job_queued","jobId":"j-bad-pin",
         "payload":{"jobId":"j-bad-pin","providerId":"device:dev-1","pairingEpoch":"pe-1","executionState":"queued",
           "dispatchEpoch":1,"deadlineAt":60000,"createdAt":2700,"capabilityId":"mobile.net.http",
           "manifestHash":"mh1","requesterScope":"local:terminal:t1:s1","requesterHandle":"daemon","effectiveRisk":"mutating",
           "method":"GET","targetOrigin":"https://192.168.1.50:8443","targetIdentity":"tls_sha256:bbbb",
           "canonicalActionPath":"GET /status","impactSummary":"Check status","credentialRef":"none",
           "credentialVersion":"none","paramsDigest":"\(digest)"},
         "createdAt":2700}
        """
        await rtGrant.handleSSEMessage(SSEMessage(id: "3", event: "job_queued", data: sseBadPath))
        await rtGrant.handleSSEMessage(SSEMessage(id: "4", event: "job_queued", data: sseBadPin))
        await rtGrant.waitForAllRunningJobs()
        XCTAssertEqual(apiGrant.claimedJobs.count, 1, "Scope-changed queued jobs must NOT be claimed")
        XCTAssertEqual(execGrant.callCount, 2)

        // 4) Failed first approval (mismatched lease networkEpoch) must NEVER persist a grant (#6773 ②)
        let storeBad = MemoryEdgePartitionStore()
        let jobFailGrant = makeNetworkJob(jobId: "j-fail-grant", paramsDigest: digest, method: "GET", path: "GET /status")
        let badNetLease = EdgeExecLease(
            jobId: "j-fail-grant", approvalDigest: "ad", pairingEpoch: "pe-1",
            networkEpoch: "net-WRONG", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canonical
        )
        let apiFailGrant = MockEdgeBackhaulAPI(pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [jobFailGrant], leaseToReturn: badNetLease)
        apiFailGrant.grantIdToReturn = "grant-bad"
        apiFailGrant.grantExpiresAtToReturn = 120_000
        let rtFailGrant = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: apiFailGrant, store: storeBad,
            executor: StubExecutor { _ in EdgeExecutionOutput(result: [:]) },
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
        )
        _ = try await rtFailGrant.registerAndReconcile()
        do {
            _ = try await rtFailGrant.approve(jobId: "j-fail-grant", grantTtlSec: 300, targetIdentity: "tls_sha256:aaaa")
            XCTFail("Mismatched lease networkEpoch must fail")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }
        let persistedBad = try storeBad.load(for: EdgePartitionKey(nodeFingerprint: "fp-1", deviceId: "dev-1", pairingEpoch: "pe-1"))
        XCTAssertTrue(persistedBad.savedGrants.isEmpty, "Failed approval must NEVER persist a local grant")

        // 5) Manual foreground confirmation of a `queued` job routes via `/claim` (NOT `/approval`), clears `pendingJobs`,
        //    stale `/pending` cursor never wipes newer SSE jobs, and `device_disabled` SSE immediately disables (#6789 P0-3, #6790)
        let queuedJob = EdgePendingJob(
            jobId: "j-queued-manual", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
            executionState: .queued, deliveryState: .delivered, createdAt: 3_000, deadlineAt: 60_000,
            effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
            canonicalActionPath: "GET /status", impactSummary: "Queued", credentialRef: "none",
            credentialVersion: "none", paramsDigest: digest
        )
        let queuedLease = EdgeExecLease(
            jobId: "j-queued-manual", approvalDigest: "adq", pairingEpoch: "pe-1",
            networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canonical
        )
        let apiQueued = MockEdgeBackhaulAPI(pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 5, pendingJobs: [queuedJob], leaseToReturn: queuedLease)
        apiQueued.claimLeaseToReturn = queuedLease
        let execQueued = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
        let rtQueued = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: apiQueued, store: MemoryEdgePartitionStore(),
            executor: execQueued,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 3_500 }
        )
        _ = try await rtQueued.registerAndReconcile()
        let snapQ0 = await rtQueued.currentSnapshot
        XCTAssertEqual(snapQ0.pendingApprovals.map(\.jobId), ["j-queued-manual"])
        _ = try await rtQueued.approve(jobId: "j-queued-manual", targetIdentity: "tls_sha256:aaaa")
        await rtQueued.waitForAllRunningJobs()
        XCTAssertEqual(apiQueued.claimedJobs.map(\.jobId), ["j-queued-manual"])
        XCTAssertEqual(execQueued.callCount, 1)
        let snapQ1 = await rtQueued.currentSnapshot
        XCTAssertTrue(snapQ1.pendingApprovals.isEmpty)

        // Higher-cursor SSE job must survive a stale `/pending` snapshot (cursor 5 < cursor 9)
        let sseNew = """
        {"seq":9,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"job_pending_approval","jobId":"j-newer",
         "payload":{"jobId":"j-newer","providerId":"device:dev-1","pairingEpoch":"pe-1","executionState":"pending_approval",
           "dispatchEpoch":0,"deadlineAt":60000,"createdAt":4000,"capabilityId":"mobile.net.path",
           "manifestHash":"mh1","requesterScope":"local:terminal:t1:s1","effectiveRisk":"observe",
           "canonicalActionPath":"mobile.net.path","impactSummary":"Path","credentialRef":"none",
           "credentialVersion":"none","paramsDigest":"44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a"},
         "createdAt":4000}
        """
        await rtQueued.handleSSEMessage(SSEMessage(id: "9", event: "job_pending_approval", data: sseNew))
        apiQueued.pendingJobs = [] // stale snapshot at cursor 5 does not know about seq 9
        _ = try await rtQueued.registerAndReconcile()
        let snapAfterStale = await rtQueued.currentSnapshot
        XCTAssertEqual(snapAfterStale.cursor, 9)
        XCTAssertEqual(snapAfterStale.pendingApprovals.map(\.jobId), ["j-newer"])

        // `device_disabled` SSE event requires valid deviceId, pairingEpoch, and `seq > cursor` (#6971 ③)
        await rtQueued.handleSSEMessage(SSEMessage(id: "9", event: "device_disabled", data: #"{"seq":9,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"device_disabled","jobId":null,"payload":{},"createdAt":5000}"#))
        await rtQueued.handleSSEMessage(SSEMessage(id: "10", event: "device_disabled", data: #"{"seq":10,"deviceId":"dev-1","pairingEpoch":"pe-old","eventType":"device_disabled","jobId":null,"payload":{},"createdAt":5000}"#))
        let snapStillEnabled = await rtQueued.currentSnapshot
        XCTAssertFalse(snapStillEnabled.disabledByMac)
        await rtQueued.handleSSEMessage(SSEMessage(id: "10", event: "device_disabled", data: #"{"seq":10,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"device_disabled","jobId":null,"payload":{"reason":"edge_disabled"},"createdAt":5000}"#))
        let snapDisabled = await rtQueued.currentSnapshot
        XCTAssertTrue(snapDisabled.disabledByMac)
        XCTAssertEqual(snapDisabled.backhaulReady, .offline)

        // 6) Lost-lease recovery across client + Daemon restart where `/pending` omits optional paramsDigest/risk/method (#6802, #6803)
        let lostStore = MemoryEdgePartitionStore()
        let pathJob = EdgePendingJob(
            jobId: "j-lost-lease", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 0,
            execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.pathId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: nil,
            executionState: .pendingApproval, deliveryState: .delivered, createdAt: 5_000, deadlineAt: 90_000,
            effectiveRisk: .observe, canonicalActionPath: "mobile.net.path", impactSummary: "Path",
            credentialRef: "none", credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex("{}")
        )
        let apiDrop = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [pathJob],
            leaseToReturn: EdgeExecLease(jobId: "j-lost-lease", approvalDigest: "a", pairingEpoch: "pe-1", dispatchEpoch: 1, leaseExpiresAt: 90_000, canonicalParamsJson: "{}")
        )
        apiDrop.failNextApproval = true
        let rtBeforeCrash = EdgeRuntime(
            nodeFingerprint: "fp-lost", deviceId: "dev-1", api: apiDrop, store: lostStore,
            executor: StubExecutor { _ in EdgeExecutionOutput(result: [:]) },
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 5_500 }
        )
        _ = try await rtBeforeCrash.registerAndReconcile()
        do {
            _ = try await rtBeforeCrash.approve(jobId: "j-lost-lease")
            XCTFail("Simulated 503 after server issued lease")
        } catch {}
        await rtBeforeCrash.invalidate()

        // Daemon rebooted: server `/pending` has `reconciling`, `dispatchEpoch: 1`, `execLeaseIssued: true`, and nil optional fields
        let rebootedServerJob = EdgePendingJob(
            jobId: "j-lost-lease", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            execLeaseIssued: true, capabilityId: EdgeMobileCapabilities.pathId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: nil,
            executionState: .reconciling, deliveryState: .delivered, createdAt: 5_000, deadlineAt: 90_000,
            effectiveRisk: nil, method: nil, targetIdentity: nil, canonicalActionPath: nil,
            impactSummary: nil, credentialRef: nil, credentialVersion: nil, paramsDigest: nil
        )
        let apiReboot = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 2, pendingJobs: [rebootedServerJob],
            leaseToReturn: EdgeExecLease(jobId: "j-lost-lease", approvalDigest: "a", pairingEpoch: "pe-1", dispatchEpoch: 1, leaseExpiresAt: 90_000, canonicalParamsJson: "{}")
        )
        let execReboot = StubExecutor { _ in EdgeExecutionOutput(result: [:]) }
        let rtAfterCrash = EdgeRuntime(
            nodeFingerprint: "fp-lost", deviceId: "dev-1", api: apiReboot, store: lostStore,
            executor: execReboot,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", nowMs: { 6_000 }
        )
        _ = try await rtAfterCrash.registerAndReconcile()
        XCTAssertEqual(execReboot.callCount, 0, "Lost-lease recovery must NEVER re-execute")
        XCTAssertEqual(apiReboot.submittedJobIds.last, "j-lost-lease")
        XCTAssertEqual(apiReboot.submittedResults.last?.state, .interrupted)
        XCTAssertEqual(apiReboot.submittedResults.last?.dispatchEpoch, 1)

        // 7) Continuously-online SSE after 503 lost-lease: re-press is refused, intent stays intact,
        //    and the very next healthy heartbeat reconciles & reports `.interrupted` without duplicate claim/approval (#6833, #6820)
        let onlineStore = MemoryEdgePartitionStore()
        let onlineJob = EdgePendingJob(
            jobId: "j-online-drop", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 0,
            execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.pathId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: nil,
            executionState: .pendingApproval, deliveryState: .delivered, createdAt: 7_000, deadlineAt: 90_000,
            effectiveRisk: .observe, canonicalActionPath: "mobile.net.path", impactSummary: "Path",
            credentialRef: "none", credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex("{}")
        )
        let apiOnline = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [onlineJob],
            leaseToReturn: EdgeExecLease(jobId: "j-online-drop", approvalDigest: "a", pairingEpoch: "pe-1", dispatchEpoch: 1, leaseExpiresAt: 90_000, canonicalParamsJson: "{}")
        )
        apiOnline.failNextApproval = true
        let execOnline = StubExecutor { _ in EdgeExecutionOutput(result: [:]) }
        let rtOnline = EdgeRuntime(
            nodeFingerprint: "fp-online", deviceId: "dev-1", api: apiOnline, store: onlineStore,
            executor: execOnline,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 7_500 }
        )
        _ = try await rtOnline.registerAndReconcile()
        do { _ = try await rtOnline.approve(jobId: "j-online-drop") } catch {}

        // Card is hidden from `pendingApprovals` and manual re-press is refused without touching intent
        let snapPendingIntent = await rtOnline.currentSnapshot
        XCTAssertTrue(snapPendingIntent.pendingApprovals.isEmpty)
        do {
            _ = try await rtOnline.approve(jobId: "j-online-drop")
            XCTFail("Re-approving while lease intent is unresolved must be refused")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeConflict)
        }
        let persistedIntent = try onlineStore.load(for: EdgePartitionKey(nodeFingerprint: "fp-online", deviceId: "dev-1", pairingEpoch: "pe-1"))
        XCTAssertEqual(persistedIntent.inflightLeaseRequests.count, 1)

        // Server actually issued lease before returning 503; next healthy heartbeat reconciles it into `.interrupted`
        apiOnline.pendingJobs = [
            EdgePendingJob(
                jobId: "j-online-drop", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: true, capabilityId: EdgeMobileCapabilities.pathId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: nil,
                executionState: .accepted, deliveryState: .delivered, createdAt: 7_000, deadlineAt: 90_000
            )
        ]
        await rtOnline.handleSSEMessage(SSEMessage(id: nil, event: "heartbeat", data: #"{"deviceId":"dev-1","pairingEpoch":"pe-1","connectionEpoch":"c-online","ts":8000}"#))
        XCTAssertEqual(execOnline.callCount, 0)
        XCTAssertEqual(apiOnline.submittedJobIds.last, "j-online-drop")
        XCTAssertEqual(apiOnline.submittedResults.last?.state, .interrupted)
        let afterOnlineHB = try onlineStore.load(for: EdgePartitionKey(nodeFingerprint: "fp-online", deviceId: "dev-1", pairingEpoch: "pe-1"))
        XCTAssertTrue(afterOnlineHB.inflightLeaseRequests.isEmpty)

        // 8) Cold-start reconcile cleans persisted pre-503 intent on round 1 when server never issued a lease (#6880 ①)
        let coldStore = MemoryEdgePartitionStore()
        let coldKey = EdgePartitionKey(nodeFingerprint: "fp-cold", deviceId: "dev-1", pairingEpoch: "pe-1")
        var preCold = EdgePartitionState()
        preCold.inflightLeaseRequests["j-cold"] = EdgeLeaseRequestIntent(
            jobId: "j-cold", providerId: "device:dev-1", pairingEpoch: "pe-1",
            expectedDispatchEpoch: 1, kind: "approval", recordedAtMs: 7_000
        )
        try coldStore.save(preCold, for: coldKey)
        let coldJob = EdgePendingJob(
            jobId: "j-cold", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 0,
            execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.pathId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: nil,
            executionState: .pendingApproval, deliveryState: .delivered, createdAt: 7_000, deadlineAt: 90_000,
            effectiveRisk: .observe, canonicalActionPath: "mobile.net.path", impactSummary: "Path",
            credentialRef: "none", credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex("{}")
        )
        let apiCold = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [coldJob],
            leaseToReturn: EdgeExecLease(jobId: "j-cold", approvalDigest: "a", pairingEpoch: "pe-1", dispatchEpoch: 1, leaseExpiresAt: 90_000, canonicalParamsJson: "{}")
        )
        let rtCold = EdgeRuntime(
            nodeFingerprint: "fp-cold", deviceId: "dev-1", api: apiCold, store: coldStore,
            executor: StubExecutor { _ in EdgeExecutionOutput(result: [:]) },
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 8_000 }
        )
        _ = try await rtCold.registerAndReconcile()
        let coldSnap = await rtCold.currentSnapshot
        XCTAssertEqual(coldSnap.pendingApprovals.map(\.jobId), ["j-cold"], "Unissued intent must be cleared on cold-start round 1")
        let coldDisk = try coldStore.load(for: coldKey)
        XCTAssertTrue(coldDisk.inflightLeaseRequests.isEmpty)

        // 9) Cancelling a blocking DNS lookup under deadline settles immediately with CancellationError (#6880 ③)
        let blockingPolicy = EdgeSSRFPolicy(
            lookupAll: { _ in
                // Ignores Swift task cancellation (simulates blocking getaddrinfo)
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { c.resume() }
                }
                return []
            },
            localInterfaceIps: { [] }
        )
        let dnsStart = ContinuousClock.now
        let dnsTask = Task {
            try await EdgeSSRF.resolveAndVerifyTarget(
                origin: "https://blocking-dns.invalid",
                policy: blockingPolicy,
                deadline: ContinuousClock.now + .seconds(2)
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        dnsTask.cancel()
        do {
            _ = try await dnsTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(ContinuousClock.now - dnsStart, .milliseconds(400))
        }

        // 10) Revoked same-scope grant G1 (allowApprovedPrivate=true) replaced by G2 (allowApprovedPrivate=false)
        //     must NEVER leak allowApprovedPrivate=true onto queued job 3 (#6889)
        let scopeStore = MemoryEdgePartitionStore()
        let scopeDigest = EdgeCanonical.sha256Hex(#"{"method":"GET","path":"/status"}"#)
        let g1Job = makeNetworkJob(jobId: "j-g1", paramsDigest: scopeDigest, method: "GET", path: "GET /status")
        let g2Job = makeNetworkJob(jobId: "j-g2", paramsDigest: scopeDigest, method: "GET", path: "GET /status")
        let g3Job = EdgePendingJob(
            jobId: "j-g3", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
            executionState: .queued, deliveryState: .delivered, createdAt: 3_000, deadlineAt: 60_000,
            effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
            canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
            credentialVersion: "none", paramsDigest: scopeDigest
        )
        let recordedPrivateFlags = LockedBox<[Bool]>([])
        let scopeExec = StubExecutor { ctx in
            recordedPrivateFlags.withLock { $0.append(ctx.allowApprovedPrivate) }
            return EdgeExecutionOutput(result: ["ok": .bool(true)])
        }
        let g1Lease = EdgeExecLease(jobId: "j-g1", approvalDigest: "a1", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: #"{"method":"GET","path":"/status"}"#)
        let apiScope = MockEdgeBackhaulAPI(pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [g1Job], leaseToReturn: g1Lease)
        apiScope.grantIdToReturn = "G1"
        apiScope.grantExpiresAtToReturn = 120_000
        let rtScope = EdgeRuntime(
            nodeFingerprint: "fp-scope", deviceId: "dev-1", api: apiScope, store: scopeStore,
            executor: scopeExec,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
        )
        _ = try await rtScope.registerAndReconcile()
        _ = try await rtScope.approve(jobId: "j-g1", grantTtlSec: 120, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: true)
        await rtScope.waitForAllRunningJobs()

        // G1 revoked on server -> job 2 arrives as pending_approval and is approved with allowApprovedPrivate=false + G2
        apiScope.pendingJobs = [g2Job]
        apiScope.leaseToReturn = EdgeExecLease(jobId: "j-g2", approvalDigest: "a2", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: #"{"method":"GET","path":"/status"}"#)
        apiScope.grantIdToReturn = "G2"
        _ = try await rtScope.registerAndReconcile()
        _ = try await rtScope.approve(jobId: "j-g2", grantTtlSec: 120, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: false)
        await rtScope.waitForAllRunningJobs()

        // Job 3 arrives as queued -> MUST inherit G2's allowApprovedPrivate=false (NOT revoked G1's true!)
        apiScope.pendingJobs = [g3Job]
        apiScope.claimLeaseToReturn = EdgeExecLease(jobId: "j-g3", approvalDigest: "a3", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: #"{"method":"GET","path":"/status"}"#)
        _ = try await rtScope.registerAndReconcile()
        await rtScope.waitForAllRunningJobs()
        XCTAssertEqual(recordedPrivateFlags.withLock { $0 }, [true, false, false])

        // 11) Exact `grantId` binding (#6898/#6900): queued job referencing an unknown `grantId` MUST NOT fall back to G2,
        //     and MUST surface in `pendingApprovals` for one-time foreground recovery (#6911)
        let g4MismatchJob = EdgePendingJob(
            jobId: "j-g4-mismatch", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
            execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
            executionState: .queued, deliveryState: .delivered, createdAt: 4_000, deadlineAt: 60_000,
            effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
            canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
            credentialVersion: "none", paramsDigest: scopeDigest, grantId: "G-MISSING"
        )
        apiScope.pendingJobs = [g4MismatchJob]
        apiScope.claimLeaseToReturn = EdgeExecLease(jobId: "j-g4-mismatch", approvalDigest: "a4", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: #"{"method":"GET","path":"/status"}"#)
        _ = try await rtScope.registerAndReconcile()
        await rtScope.waitForAllRunningJobs()
        XCTAssertEqual(recordedPrivateFlags.withLock { $0 }, [true, false, false])
        let missingSnap = await rtScope.currentSnapshot
        XCTAssertEqual(missingSnap.pendingApprovals.map(\.jobId), ["j-g4-mismatch"])
        // Foreground one-time confirmation goes via `/claim` with original dispatchEpoch and creates NO TTL grant (#6911)
        _ = try await rtScope.approve(jobId: "j-g4-mismatch", grantTtlSec: 300, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: false)
        await rtScope.waitForAllRunningJobs()
        XCTAssertEqual(recordedPrivateFlags.withLock { $0 }, [true, false, false, false])
        XCTAssertEqual(apiScope.claimedJobs.last?.jobId, "j-g4-mismatch")
        let diskAfterQueuedConfirm = try scopeStore.load(for: EdgePartitionKey(nodeFingerprint: "fp-scope", deviceId: "dev-1", pairingEpoch: "pe-1"))
        XCTAssertEqual(diskAfterQueuedConfirm.savedGrants.map(\.grantId), ["G2"])
    }

    func testGrantOrderOnceLateAndQueuedForegroundRecovery() async throws {
        let digest = EdgeCanonical.sha256Hex(#"{"method":"GET","path":"/status"}"#)
        let canon = #"{"method":"GET","path":"/status"}"#
        let partKey = EdgePartitionKey(nodeFingerprint: "fp-order", deviceId: "dev-1", pairingEpoch: "pe-1")

        // 1) `once` regression (#6912 ①): two concurrent pending cards J1 & J2 arrive before approval;
        //    J1 approved with 120s TTL (G1), J2 approved ONCE (nil TTL) -> G1 MUST remain valid for queued J3!
        do {
            let store = MemoryEdgePartitionStore()
            let j1 = makeNetworkJob(jobId: "once-1", paramsDigest: digest, method: "GET", path: "GET /status")
            let j2 = makeNetworkJob(jobId: "once-2", paramsDigest: digest, method: "GET", path: "GET /status")
            let j3 = EdgePendingJob(
                jobId: "once-3", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
                executionState: .queued, deliveryState: .delivered, createdAt: 3_000, deadlineAt: 60_000,
                effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
                canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
                credentialVersion: "none", paramsDigest: digest, grantId: "G1"
            )
            let exec = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [j1, j2],
                leaseToReturn: EdgeExecLease(jobId: "once-1", approvalDigest: "a1", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            api.grantIdToReturn = "G1"
            api.grantExpiresAtToReturn = 120_000
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            _ = try await rt.approve(jobId: "once-1", grantTtlSec: 120, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: true)
            await rt.waitForAllRunningJobs()

            api.leaseToReturn = EdgeExecLease(jobId: "once-2", approvalDigest: "a2", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            api.grantIdToReturn = nil
            _ = try await rt.approve(jobId: "once-2", grantTtlSec: nil, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: true)
            await rt.waitForAllRunningJobs()

            let afterOnce = try store.load(for: partKey)
            XCTAssertEqual(afterOnce.savedGrants.map(\.grantId), ["G1"], "Approving pre-existing card once must preserve G1")

            api.pendingJobs = [j3]
            api.claimLeaseToReturn = EdgeExecLease(jobId: "once-3", approvalDigest: "a3", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(exec.callCount, 3)
            XCTAssertEqual(api.claimedJobs.map(\.jobId), ["once-3"])
        }

        // 2) `late` concurrent approval (#6912 ②): delayed G1 reply returning AFTER G2 was saved
        //    MUST NOT overwrite or delete G2; queued J3 must inherit G2 (allowApprovedPrivate=false).
        do {
            let store = MemoryEdgePartitionStore()
            let j1 = makeNetworkJob(jobId: "late-1", paramsDigest: digest, method: "GET", path: "GET /status")
            let j2 = makeNetworkJob(jobId: "late-2", paramsDigest: digest, method: "GET", path: "GET /status")
            let j3 = EdgePendingJob(
                jobId: "late-3", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
                executionState: .queued, deliveryState: .delivered, createdAt: 3_000, deadlineAt: 60_000,
                effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
                canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
                credentialVersion: "none", paramsDigest: digest
            )
            let flags = LockedBox<[String: Bool]>([:])
            let exec = StubExecutor { ctx in
                flags.withLock { $0[ctx.jobId] = ctx.allowApprovedPrivate }
                return EdgeExecutionOutput(result: ["ok": .bool(true)])
            }
            let releaseG1 = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let g1Entered = LockedBox<CheckedContinuation<Void, Never>?>(nil)
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [j1],
                leaseToReturn: EdgeExecLease(jobId: "late-1", approvalDigest: "a1", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            api.approvalResponder = { jobId, _ in
                if jobId == "late-1" {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        releaseG1.withLock { $0 = c }
                        let waiter = g1Entered.withLock { let w = $0; $0 = nil; return w }
                        waiter?.resume()
                    }
                    return EdgeApprovalReply(
                        ok: true, jobId: "late-1", executionState: .accepted, dispatchEpoch: 2,
                        lease: EdgeExecLease(jobId: "late-1", approvalDigest: "a1", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canon),
                        grantId: "G1", grantExpiresAt: 120_000
                    )
                }
                return EdgeApprovalReply(
                    ok: true, jobId: jobId, executionState: .accepted, dispatchEpoch: 2,
                    lease: EdgeExecLease(jobId: jobId, approvalDigest: "a2", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canon),
                    grantId: "G2", grantExpiresAt: 120_000
                )
            }
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 2_000 }
            )
            _ = try await rt.registerAndReconcile()
            let t1 = Task {
                try await rt.approve(jobId: "late-1", grantTtlSec: 120, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: true)
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                if releaseG1.withLock({ $0 != nil }) {
                    c.resume()
                } else {
                    g1Entered.withLock { $0 = c }
                }
            }
            // Server revokes G1 & delivers J2; J2 is approved with allowApprovedPrivate=false -> G2 saved first
            api.pendingJobs = [j2]
            _ = try await rt.registerAndReconcile()
            _ = try await rt.approve(jobId: "late-2", grantTtlSec: 120, targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: false)
            // Release delayed G1 reply AFTER G2 is already saved
            let cont = releaseG1.withLock { let c = $0; $0 = nil; return c }
            cont?.resume()
            _ = try await t1.value
            await rt.waitForAllRunningJobs()

            let afterLate = try store.load(for: partKey)
            XCTAssertEqual(afterLate.savedGrants.map(\.grantId), ["G2"], "Late G1 reply must never overwrite newer G2")
            XCTAssertEqual(afterLate.savedGrants.first?.allowApprovedPrivate, false)

            api.pendingJobs = [j3]
            api.claimLeaseToReturn = EdgeExecLease(jobId: "late-3", approvalDigest: "a3", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(flags.withLock { $0["late-3"] }, false)
        }

        // 3) `lost` & `deny` recovery (#6911): after G2 503 leaves 0 local grants, queued job surfaces in `pendingApprovals`;
        //    denying it suppresses re-popping across subsequent `/pending` refreshes with 0 `/claim`.
        do {
            let store = MemoryEdgePartitionStore()
            let qLost = EdgePendingJob(
                jobId: "q-lost", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
                executionState: .queued, deliveryState: .delivered, createdAt: 4_000, deadlineAt: 60_000,
                effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
                canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
                credentialVersion: "none", paramsDigest: digest
            )
            let exec = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [qLost],
                leaseToReturn: EdgeExecLease(jobId: "q-lost", approvalDigest: "a", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 5_000 }
            )
            _ = try await rt.registerAndReconcile()
            var snap = await rt.currentSnapshot
            XCTAssertEqual(snap.pendingApprovals.map(\.jobId), ["q-lost"])
            XCTAssertTrue(api.claimedJobs.isEmpty)

            try await rt.deny(jobId: "q-lost")
            _ = try await rt.registerAndReconcile()
            snap = await rt.currentSnapshot
            XCTAssertTrue(snap.pendingApprovals.isEmpty, "Denied queued job must never re-pop")
            XCTAssertTrue(api.claimedJobs.isEmpty)
            XCTAssertEqual(exec.callCount, 0)
        }

        // 4) `/claim` 409 on revoked grant (#6918): prunes dead grant on reconcile, does NOT loop `/claim`,
        //    and surfaces job in `pendingApprovals` for explicit foreground action.
        do {
            let store = MemoryEdgePartitionStore()
            var pre = EdgePartitionState()
            pre.savedGrants = [
                EdgeSavedGrant(
                    grantId: "G-REVOKED", requesterScope: "local:terminal:t1:s1", providerId: "device:dev-1",
                    pairingEpoch: "pe-1", networkEpoch: "net-A", capabilityId: EdgeMobileCapabilities.httpId,
                    manifestHash: "mh1", effectiveRisk: .mutating, targetOrigin: "https://192.168.1.50:8443",
                    targetIdentity: "tls_sha256:aaaa", allowedMethod: "GET", actionPathScope: "GET /status",
                    paramsScopeDigest: digest, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true, expiresAtMs: 120_000, grantSeq: 1
                )
            ]
            try store.save(pre, for: partKey)
            let qRevoked = EdgePendingJob(
                jobId: "q-revoked", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
                executionState: .queued, deliveryState: .delivered, createdAt: 4_000, deadlineAt: 60_000,
                effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
                canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
                credentialVersion: "none", paramsDigest: digest, grantId: "G-REVOKED"
            )
            let exec = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [qRevoked],
                leaseToReturn: EdgeExecLease(jobId: "q-revoked", approvalDigest: "a", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            api.failClaimWithStatus = 409
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 5_000 }
            )
            _ = try await rt.registerAndReconcile()
            XCTAssertEqual(api.claimedJobs.count, 1)
            // Next two reconciles: dead grant pruned, ZERO retry `/claim` loop, surfaces in `pendingApprovals`
            _ = try await rt.registerAndReconcile()
            _ = try await rt.registerAndReconcile()
            XCTAssertEqual(api.claimedJobs.count, 1, "409-rejected queued job must not loop /claim")
            let snap = await rt.currentSnapshot
            XCTAssertEqual(snap.pendingApprovals.map(\.jobId), ["q-revoked"])
            let afterDisk = try store.load(for: partKey)
            XCTAssertTrue(afterDisk.savedGrants.isEmpty)
        }

        // 5) `/claim` reply missing, whitespace-padded, blank, or mismatched `grantId` when `job.grantId` was known (#6920, #6943 ②):
        //    refuses execution (0 calls) and retains `inflightLeaseRequests` for reconcile.
        for badReplyGrant in [nil, "", "   ", " G1 ", "G-WRONG"] as [String?] {
            let store = MemoryEdgePartitionStore()
            var pre = EdgePartitionState()
            pre.savedGrants = [
                EdgeSavedGrant(
                    grantId: "G1", requesterScope: "local:terminal:t1:s1", providerId: "device:dev-1",
                    pairingEpoch: "pe-1", networkEpoch: "net-A", capabilityId: EdgeMobileCapabilities.httpId,
                    manifestHash: "mh1", effectiveRisk: .mutating, targetOrigin: "https://192.168.1.50:8443",
                    targetIdentity: "tls_sha256:aaaa", allowedMethod: "GET", actionPathScope: "GET /status",
                    paramsScopeDigest: digest, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: false, expiresAtMs: 120_000, grantSeq: 1
                )
            ]
            try store.save(pre, for: partKey)
            let qJob = EdgePendingJob(
                jobId: "q-bad-claim", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
                executionState: .queued, deliveryState: .delivered, createdAt: 4_000, deadlineAt: 60_000,
                effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
                canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
                credentialVersion: "none", paramsDigest: digest, grantId: "G1"
            )
            let exec = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [qJob],
                leaseToReturn: EdgeExecLease(jobId: "q-bad-claim", approvalDigest: "a", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            api.overrideClaimGrantId = .some(badReplyGrant)
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 5_000 }
            )
            _ = try await rt.registerAndReconcile()
            await rt.waitForAllRunningJobs()
            XCTAssertEqual(exec.callCount, 0, "Missing or mismatched claim reply grantId must refuse execution")
            let afterDisk = try store.load(for: partKey)
            XCTAssertNotNil(afterDisk.inflightLeaseRequests["q-bad-claim"], "Intent must be retained for reconcile")
        }

        // 6) Disk save fault specifically when persisting `rejectedByServer=true` (#6943 ①):
        //    retains in-memory rejection evidence for this partition, flushes on recovery, and NEVER sends a 2nd `/claim`!
        do {
            let store = FailablePartitionStore()
            var pre = EdgePartitionState()
            pre.savedGrants = [
                EdgeSavedGrant(
                    grantId: "G-FAULT", requesterScope: "local:terminal:t1:s1", providerId: "device:dev-1",
                    pairingEpoch: "pe-1", networkEpoch: "net-A", capabilityId: EdgeMobileCapabilities.httpId,
                    manifestHash: "mh1", effectiveRisk: .mutating, targetOrigin: "https://192.168.1.50:8443",
                    targetIdentity: "tls_sha256:aaaa", allowedMethod: "GET", actionPathScope: "GET /status",
                    paramsScopeDigest: digest, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: false, expiresAtMs: 120_000, grantSeq: 1
                )
            ]
            try store.save(pre, for: partKey)
            let qFault = EdgePendingJob(
                jobId: "q-fault", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 1,
                execLeaseIssued: false, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
                requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
                executionState: .queued, deliveryState: .delivered, createdAt: 4_000, deadlineAt: 60_000,
                effectiveRisk: .mutating, method: "GET", targetIdentity: "tls_sha256:aaaa",
                canonicalActionPath: "GET /status", impactSummary: "Check status", credentialRef: "none",
                credentialVersion: "none", paramsDigest: digest, grantId: "G-FAULT"
            )
            let exec = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [qFault],
                leaseToReturn: EdgeExecLease(jobId: "q-fault", approvalDigest: "a", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            api.failClaimWithStatus = 409
            api.onBeforeClaimThrow = { store.failSave = true }
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 5_000 }
            )
            _ = try await rt.registerAndReconcile()
            XCTAssertEqual(api.claimedJobs.count, 1)
            // Disk recovers before next reconcile: MUST flush dirty rejection, prune G-FAULT, and send 0 extra `/claim`!
            store.failSave = false
            _ = try await rt.registerAndReconcile()
            _ = try await rt.registerAndReconcile()
            XCTAssertEqual(api.claimedJobs.count, 1, "Single disk fault on rejectedByServer must not cause a second /claim")
            let afterDisk = try store.load(for: partKey)
            XCTAssertTrue(afterDisk.savedGrants.isEmpty)
            XCTAssertTrue(afterDisk.inflightLeaseRequests.isEmpty)
        }

        // 7) 401 `.unauthorized` on `/progress` (#6993) and 403 `edge_disabled` on `/notice-ack` (#6984/#6990)
        //    disable runtime immediately and stop unsent execution.
        do {
            let store = MemoryEdgePartitionStore()
            let j1 = makeNetworkJob(jobId: "j-unauth", paramsDigest: digest, method: "GET", path: "GET /status")
            let exec = StubExecutor { _ in EdgeExecutionOutput(result: ["ok": .bool(true)]) }
            let api = MockEdgeBackhaulAPI(
                pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 1, pendingJobs: [j1],
                leaseToReturn: EdgeExecLease(jobId: "j-unauth", approvalDigest: "a", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 2, leaseExpiresAt: 60_000, canonicalParamsJson: canon)
            )
            api.progressError = APIError.unauthorized
            let rt = EdgeRuntime(
                nodeFingerprint: "fp-order", deviceId: "dev-1", api: api, store: store, executor: exec,
                gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                localNetwork: .granted, networkEpoch: "net-A", autoApproveNoCredential: false, nowMs: { 5_000 }
            )
            _ = try await rt.registerAndReconcile()
            _ = try await rt.approve(jobId: "j-unauth", targetIdentity: "tls_sha256:aaaa", allowApprovedPrivate: true)
            await rt.waitForAllRunningJobs()
            let snap = await rt.currentSnapshot
            XCTAssertTrue(snap.disabledByMac)
            XCTAssertFalse(snap.canAcceptNewJob)
            XCTAssertEqual(exec.callCount, 0)
        }
    }

    func testHardeningHeartbeatExpirySeqIsolationDiskFailureAndRestartUnknown() async throws {
        let nowBox = LockedBox<Int64>(10_000)
        let store = FailablePartitionStore()
        let api = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 10, pendingJobs: [],
            leaseToReturn: EdgeExecLease(jobId: "x", approvalDigest: "a", pairingEpoch: "pe-1", dispatchEpoch: 1, leaseExpiresAt: 60_000, canonicalParamsJson: "{}")
        )
        let rt = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: api, store: store,
            executor: StubExecutor { _ in EdgeExecutionOutput(result: [:]) },
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", nowMs: { nowBox.withLock { $0 } }
        )

        // 1) Disk save failure throws and sends 0 notice-acks (#6727 ②)
        store.failSave = true
        do {
            _ = try await rt.registerAndReconcile()
            XCTFail("Disk write failure must throw")
        } catch {}
        XCTAssertTrue(api.noticeAckedJobIds.isEmpty)

        // 2) Normal init + heartbeat from other device ignored + 45s expiry (#6727 ④)
        store.failSave = false
        _ = try await rt.registerAndReconcile()
        await rt.handleSSEMessage(SSEMessage(id: nil, event: "heartbeat", data: #"{"deviceId":"dev-OTHER","pairingEpoch":"pe-1","connectionEpoch":"c-bad","ts":10000}"#))
        var snap = await rt.currentSnapshot
        XCTAssertNotEqual(snap.backhaulReady, .ready)

        await rt.handleSSEMessage(SSEMessage(id: nil, event: "heartbeat", data: #"{"deviceId":"dev-1","pairingEpoch":"pe-1","connectionEpoch":"c-1","ts":10000}"#))
        snap = await rt.currentSnapshot
        XCTAssertEqual(snap.backhaulReady, .ready)

        nowBox.withLock { $0 = 56_000 } // +46s > 45s stale threshold
        snap = await rt.currentSnapshot
        XCTAssertEqual(snap.backhaulReady, .unknown)

        // 3) Replayed seq <= cursor and wrong deviceId events are ignored (#6728 ②)
        await rt.handleSSEMessage(SSEMessage(id: "9", event: "job_terminal", data: #"{"seq":9,"deviceId":"dev-1","pairingEpoch":"pe-1","eventType":"job_terminal","jobId":"old","payload":{},"createdAt":10000}"#))
        await rt.handleSSEMessage(SSEMessage(id: "12", event: "job_terminal", data: #"{"seq":12,"deviceId":"dev-OTHER","pairingEpoch":"pe-1","eventType":"job_terminal","jobId":"other","payload":{},"createdAt":10000}"#))
        snap = await rt.currentSnapshot
        XCTAssertEqual(snap.cursor, 10)

        // 4) Post-restart orphaned `requestSent` active job converts to buffered `.unknown` without re-execution (#6728 ③)
        let key = EdgePartitionKey(nodeFingerprint: "fp-1", deviceId: "dev-1", pairingEpoch: "pe-1")
        var preRestart = try store.load(for: key)
        preRestart.activeJobs["j-sent"] = EdgeActiveJobRecord(
            jobId: "j-sent", dispatchEpoch: 3, lastStep: .requestSent, resumable: false, reconciling: true, startedAtMs: 5_000
        )
        try store.save(preRestart, for: key)

        let reconJob = EdgePendingJob(
            jobId: "j-sent", providerId: "device:dev-1", pairingEpoch: "pe-1", dispatchEpoch: 3,
            execLeaseIssued: true, capabilityId: EdgeMobileCapabilities.httpId, manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1", targetOrigin: "https://192.168.1.50:8443",
            executionState: .reconciling, deliveryState: .delivered, createdAt: 5_000, deadlineAt: 90_000
        )
        let apiRestart = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1", manifestHash: "mh1", pendingCursor: 11, pendingJobs: [reconJob],
            leaseToReturn: EdgeExecLease(jobId: "j-sent", approvalDigest: "a", pairingEpoch: "pe-1", networkEpoch: "net-A", dispatchEpoch: 3, leaseExpiresAt: 90_000, canonicalParamsJson: "{}")
        )
        let execRestart = StubExecutor { _ in EdgeExecutionOutput(result: [:]) }
        let rtRestart = EdgeRuntime(
            nodeFingerprint: "fp-1", deviceId: "dev-1", api: apiRestart, store: store, executor: execRestart,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted, networkEpoch: "net-A", nowMs: { 12_000 }
        )
        _ = try await rtRestart.registerAndReconcile()
        XCTAssertEqual(execRestart.callCount, 0)
        XCTAssertEqual(apiRestart.submittedJobIds.last, "j-sent")
        XCTAssertEqual(apiRestart.submittedResults.last?.state, .unknown)
    }

    private func makeNetworkJob(jobId: String, paramsDigest: String, method: String, path: String) -> EdgePendingJob {
        EdgePendingJob(
            jobId: jobId,
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 1,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.httpId,
            manifestHash: "mh1",
            requesterScope: "local:terminal:t1:s1",
            requesterHandle: "daemon",
            targetOrigin: "https://192.168.1.50:8443",
            executionState: .pendingApproval,
            deliveryState: .pending,
            createdAt: 1_000,
            deadlineAt: 60_000,
            effectiveRisk: .mutating,
            method: method,
            targetIdentity: "tls_sha256:aaaa",
            canonicalActionPath: path,
            impactSummary: "Check status",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: paramsDigest
        )
    }

    // MARK: - 12. v1.8.6 Direct Field NWParameters Proxy Bypass & Approval ErrorCode Wire Encoding (#7589)

    func testFieldNWParametersBypassProxiesAndDisablePeerToPeerAndApprovalBodyEncoding() throws {
        let tcpParams = EdgeFieldClient.makeFieldTCPParameters()
        XCTAssertTrue(tcpParams.preferNoProxies, "Field TCP NWParameters must bypass system HTTP/SOCKS proxies")
        XCTAssertFalse(tcpParams.includePeerToPeer, "Field TCP NWParameters must disable peer-to-peer")

        let tlsParams = EdgeFieldClient.makeFieldTLSParameters(tlsOptions: NWProtocolTLS.Options())
        XCTAssertTrue(tlsParams.preferNoProxies, "Field TLS NWParameters must bypass system HTTP/SOCKS proxies")
        XCTAssertFalse(tlsParams.includePeerToPeer, "Field TLS NWParameters must disable peer-to-peer")

        let plainDenyData = try JSONEncoder().encode(EdgeApprovalBody(decision: "deny"))
        let plainDenyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: plainDenyData) as? [String: Any])
        XCTAssertEqual(plainDenyObj["decision"] as? String, "deny")
        XCTAssertNil(plainDenyObj["errorCode"], "errorCode must be omitted from JSON when nil")

        let structuredDenyData = try JSONEncoder().encode(
            EdgeApprovalBody(decision: "deny", errorCode: EdgeErrorCode.edgeSSRFBlocked.rawValue)
        )
        let structuredDenyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: structuredDenyData) as? [String: Any])
        XCTAssertEqual(structuredDenyObj["decision"] as? String, "deny")
        XCTAssertEqual(structuredDenyObj["errorCode"] as? String, "edge_ssrf_blocked")
    }

    func testEdgeDeviceInfoWireEncodingSanitizationAndManifestHashInvariance() async throws {
        // 1) EdgeRegisterBody omits deviceInfo when nil and encodes it cleanly when present (#7603, #7620)
        let caps = EdgeMobileCapabilities.manifests(localNetwork: .granted)
        let baseHash = EdgeCanonical.manifestHash(for: caps)

        let omittedData = try JSONEncoder().encode(
            EdgeRegisterBody(platform: "ios", capabilities: caps, canAcceptNewJob: true, networkEpoch: "net-1")
        )
        let omittedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: omittedData) as? [String: Any])
        XCTAssertNil(omittedObj["deviceInfo"], "deviceInfo must be omitted from JSON when nil")

        let phoneInfo = EdgeDeviceInfo(deviceType: "iphone", model: "iPhone17,1", osVersion: "iOS 18.4")
        let withInfoData = try JSONEncoder().encode(
            EdgeRegisterBody(platform: "ios", capabilities: caps, canAcceptNewJob: true, networkEpoch: "net-1", deviceInfo: phoneInfo)
        )
        let withInfoObj = try XCTUnwrap(JSONSerialization.jsonObject(with: withInfoData) as? [String: Any])
        let encodedInfo = try XCTUnwrap(withInfoObj["deviceInfo"] as? [String: Any])
        XCTAssertEqual(encodedInfo["deviceType"] as? String, "iphone")
        XCTAssertEqual(encodedInfo["model"] as? String, "iPhone17,1")
        XCTAssertEqual(encodedInfo["osVersion"] as? String, "iOS 18.4")

        // 2) Sanitization strips control chars, clamps model <= 80 & osVersion <= 64, and drops blank strings to nil
        let dirty = EdgeDeviceInfo(
            deviceType: "ipad",
            model: "  \u{0000}\u{0007}" + String(repeating: "A", count: 100) + "\n",
            osVersion: "\t\u{001B}" + String(repeating: "9", count: 80)
        )
        XCTAssertEqual(dirty.deviceType, "ipad")
        XCTAssertEqual(dirty.model?.count, 80)
        XCTAssertEqual(dirty.model, String(repeating: "A", count: 80))
        XCTAssertEqual(dirty.osVersion?.count, 64)
        XCTAssertEqual(dirty.osVersion, String(repeating: "9", count: 64))

        let blanks = EdgeDeviceInfo(deviceType: "iphone", model: " \r\n\u{0000} ", osVersion: "")
        XCTAssertNil(blanks.model)
        XCTAssertNil(blanks.osVersion)

        // 3) OS version formatting & current(isPad:) produce non-PII iphone/ipad metadata
        XCTAssertEqual(
            EdgeDeviceInfo.formatOSVersion(OperatingSystemVersion(majorVersion: 18, minorVersion: 4, patchVersion: 0)),
            "iOS 18.4"
        )
        XCTAssertEqual(
            EdgeDeviceInfo.formatOSVersion(OperatingSystemVersion(majorVersion: 18, minorVersion: 4, patchVersion: 1)),
            "iOS 18.4.1"
        )
        let curPhone = EdgeDeviceInfo.current(isPad: false)
        let curPad = EdgeDeviceInfo.current(isPad: true)
        XCTAssertEqual(curPhone.deviceType, "iphone")
        XCTAssertEqual(curPad.deviceType, "ipad")
        XCTAssertNotNil(curPhone.model)
        XCTAssertTrue(curPhone.osVersion?.hasPrefix("iOS ") == true)
        XCTAssertEqual(EdgeCanonical.manifestHash(for: EdgeMobileCapabilities.manifests(localNetwork: .granted)), baseHash)

        // 4) EdgeRuntime forwards injected deviceInfo verbatim in POST /edge/providers/register
        let mockAPI = MockEdgeBackhaulAPI(
            pairingEpoch: "pe-1",
            manifestHash: baseHash,
            pendingCursor: 1,
            pendingJobs: [],
            leaseToReturn: EdgeExecLease(
                jobId: "unused",
                approvalDigest: "d",
                pairingEpoch: "pe-1",
                dispatchEpoch: 1,
                leaseExpiresAt: 60_000,
                canonicalParamsJson: "{}"
            )
        )
        let rt = EdgeRuntime(
            nodeFingerprint: "fp-meta",
            deviceId: "dev-meta",
            api: mockAPI,
            store: MemoryEdgePartitionStore(),
            executor: StubExecutor { _ in EdgeExecutionOutput(result: [:]) },
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-1",
            deviceInfo: phoneInfo,
            nowMs: { 2_000 }
        )
        _ = try await rt.registerAndReconcile()
        XCTAssertEqual(mockAPI.registeredBodies.last?.deviceInfo, phoneInfo)
    }
}

// MARK: - Local Loopback HTTP/1.1 Stub Server & Test Doubles

private final class TestAtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LocalHTTPStubServer: @unchecked Sendable {
    private let lock = NSLock()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.edge.http.stub")
    private(set) var port: Int = 0
    private var _nextResponse = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
    private var _lastRequest = ""

    var nextResponse: String {
        get { lock.withLock { _nextResponse } }
        set { lock.withLock { _nextResponse = newValue } }
    }
    var lastRequest: String { lock.withLock { _lastRequest } }

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let ready = DispatchSemaphore(value: 0)
        let boundPortBox = LockedBox<Int>(0)
        l.stateUpdateHandler = { state in
            if case .ready = state, let p = l.port?.rawValue {
                boundPortBox.withLock { $0 = Int(p) }
                ready.signal()
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.start(queue: queue)
        let boundPort = boundPortBox.withLock { $0 }
        let waitResult = ready.wait(timeout: .now() + 5)
        let resolvedPort = boundPortBox.withLock { $0 }
        _ = boundPort
        guard waitResult == .success, resolvedPort > 0 else {
            l.cancel()
            throw EdgeFailure(.edgeInternalError, localDetail: "stub listener failed to bind")
        }
        self.port = resolvedPort
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self else { conn.cancel(); return }
            if let data, let text = String(data: data, encoding: .utf8) {
                self.lock.withLock { self._lastRequest = text }
            }
            let reply = Data(self.nextResponse.utf8)
            conn.send(content: reply, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    func stop() {
        listener.cancel()
    }
}

private final class CountingCredentialVault: EdgeCredentialVault, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: EdgeLocalSecretRecord] = [:]
    private var _loadCount = 0
    var loadCount: Int { lock.withLock { _loadCount } }

    func store(_ rec: EdgeLocalSecretRecord) { lock.withLock { records[rec.ref] = rec } }
    func version(ref: String) throws -> String? { lock.withLock { records[ref]?.version } }
    func load(ref: String) throws -> EdgeLocalSecretRecord? {
        lock.withLock {
            _loadCount += 1
            return records[ref]
        }
    }
    func save(_ record: EdgeLocalSecretRecord) throws { store(record) }
    func delete(ref: String) throws { _ = lock.withLock { records.removeValue(forKey: ref) } }
}

private final class FailablePartitionStore: EdgePartitionStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [EdgePartitionKey: EdgePartitionState] = [:]
    var failSave = false

    func load(for key: EdgePartitionKey) throws -> EdgePartitionState {
        lock.withLock { data[key] ?? EdgePartitionState() }
    }
    func save(_ state: EdgePartitionState, for key: EdgePartitionKey) throws {
        try lock.withLock {
            if failSave { throw EdgeFailure(.edgeInternalError, localDetail: "simulated disk full") }
            data[key] = state
        }
    }
    func delete(for key: EdgePartitionKey) throws {
        _ = lock.withLock { data.removeValue(forKey: key) }
    }
    func clearNode(fingerprint: String) throws {
        lock.withLock { data.removeAll() }
    }
}

private final class StubExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private let handler: @Sendable (EdgeExecutionContext) async throws -> EdgeExecutionOutput
    var callCount: Int { lock.withLock { _calls } }

    init(_ handler: @escaping @Sendable (EdgeExecutionContext) async throws -> EdgeExecutionOutput) {
        self.handler = handler
    }

    func execute(_ ctx: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        lock.withLock { _calls += 1 }
        return try await handler(ctx)
    }
}

// MARK: - Deterministic Mock Backhaul API

private final class MockEdgeBackhaulAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let lock = NSLock()
    let pairingEpoch: String
    let manifestHash: String
    let pendingCursor: Int
    var pendingJobs: [EdgePendingJob]
    var leaseToReturn: EdgeExecLease

    var noticeAckedJobIds: [String] = []
    var heartbeats: [EdgeHeartbeatBody] = []
    var progressSteps: [EdgeProgressStep] = []
    var submittedJobIds: [String] = []
    var submittedResults: [EdgeResultBody] = []
    var claimedJobs: [(jobId: String, dispatchEpoch: Int, networkEpoch: String?)] = []
    var pendingCalls = 0
    var failFirstResultSubmit = false
    var failNextApproval = false
    var grantIdToReturn: String?
    var grantExpiresAtToReturn: Int64?
    var claimLeaseToReturn: EdgeExecLease?
    var failClaimWithStatus: Int?
    var onBeforeClaimThrow: (@Sendable () -> Void)?
    var overrideClaimGrantId: String?? = nil
    var progressError: Error?
    var approvalResponder: (@Sendable (String, EdgeApprovalBody) async throws -> EdgeApprovalReply)?
    var registeredBodies: [EdgeRegisterBody] = []

    init(pairingEpoch: String, manifestHash: String, pendingCursor: Int, pendingJobs: [EdgePendingJob], leaseToReturn: EdgeExecLease) {
        self.pairingEpoch = pairingEpoch
        self.manifestHash = manifestHash
        self.pendingCursor = pendingCursor
        self.pendingJobs = pendingJobs
        self.leaseToReturn = leaseToReturn
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        lock.withLock { registeredBodies.append(body) }
        return EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: pairingEpoch, manifestHash: manifestHash)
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
        let customResponder = lock.withLock { approvalResponder }
        if let customResponder {
            return try await customResponder(jobId, body)
        }
        let (shouldFail, gid, gexp) = lock.withLock { () -> (Bool, String?, Int64?) in
            if failNextApproval {
                failNextApproval = false
                return (true, nil, nil)
            }
            pendingJobs.removeAll { $0.jobId == jobId }
            return (false, grantIdToReturn, grantExpiresAtToReturn)
        }
        if shouldFail {
            throw APIError.http(status: 503, message: "simulated lost lease reply")
        }
        return EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: body.decision == "approve" ? .accepted : .denied,
            dispatchEpoch: leaseToReturn.dispatchEpoch,
            lease: body.decision == "approve" ? leaseToReturn : nil,
            grantId: body.decision == "approve" ? gid : nil,
            grantExpiresAt: body.decision == "approve" ? gexp : nil
        )
    }

    func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply {
        try await edgeClaimJob(jobId: jobId, dispatchEpoch: dispatchEpoch, networkEpoch: nil)
    }

    func edgeClaimJob(jobId: String, dispatchEpoch: Int, networkEpoch: String?) async throws -> EdgeClaimReply {
        let (failStatus, lease, replyGrantId) = lock.withLock { () -> (Int?, EdgeExecLease, String?) in
            claimedJobs.append((jobId: jobId, dispatchEpoch: dispatchEpoch, networkEpoch: networkEpoch))
            let echoedGrant: String?
            if let override = overrideClaimGrantId {
                echoedGrant = override
            } else {
                echoedGrant = pendingJobs.first { $0.jobId == jobId }?.grantId
            }
            return (failClaimWithStatus, claimLeaseToReturn ?? leaseToReturn, echoedGrant)
        }
        if let failStatus {
            let hook = lock.withLock { onBeforeClaimThrow }
            hook?()
            throw APIError.http(status: failStatus, message: "edge_expired")
        }
        return EdgeClaimReply(ok: true, jobId: jobId, executionState: .accepted, lease: lease, grantId: replyGrantId)
    }

    func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply {
        let err = lock.withLock { () -> Error? in
            progressSteps.append(step)
            return progressError
        }
        if let err { throw err }
        return EdgeProgressReply(ok: true, jobId: jobId, executionState: .running, lastCompletedStep: step.rawValue)
    }

    func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply {
        let shouldFail = lock.withLock { () -> Bool in
            if failFirstResultSubmit {
                failFirstResultSubmit = false
                return true
            }
            submittedJobIds.append(jobId)
            submittedResults.append(body)
            return false
        }
        if shouldFail {
            throw APIError.transport("simulated drop")
        }
        return EdgeResultReply(ok: true, deliveryAcked: true, alreadyTerminal: false, jobId: jobId, executionState: body.state)
    }
}
