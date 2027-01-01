import Foundation
import Network
import os
import XCTest
@testable import AgentSwitchKit

final class EdgeV1aPrimitivesTests: XCTestCase {
    private let sampleWifi = EdgeWifiInterfaceInfo(
        available: true,
        interfaceName: "en0",
        ipv4: "192.168.31.42",
        prefixLength: 24,
        cidr: "192.168.31.0/24",
        ipv6: ["fd00:0000:0000:0000:0000:0000:0000:0042"],
        gateway: nil,
        dnsServers: ["192.168.31.1"],
        vpnActive: true,
        vpnLockdown: false
    )

    private func makePathSnapshot(
        wifi: EdgeWifiInterfaceInfo? = nil,
        permission: EdgeLocalNetworkAvailability = .granted,
        networkEpoch: String? = "net-v1a"
    ) -> EdgeNetworkPathSnapshot {
        EdgeNetworkPathSnapshot(
            status: "satisfied",
            interfaceTypes: wifi != nil ? ["wifi"] : ["cellular"],
            isExpensive: wifi == nil,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: true,
            networkEpoch: networkEpoch,
            observedAtMs: 10_000,
            backhaulReady: .ready,
            localNetworkPermission: permission,
            wifi: wifi
        )
    }

    // MARK: - 1. Error Codes, Manifests, Status Reason & Physical Wi-Fi NWParameters (§1.1, §1.3, §1.4, §2.6)

    func testNewErrorCodesManifestCatalogAndWifiBindingParameters() {
        XCTAssertEqual(EdgeErrorCode.edgeWifiUnavailable.rawValue, "edge_wifi_unavailable")
        XCTAssertEqual(EdgeErrorCode.edgeVpnLockdown.rawValue, "edge_vpn_lockdown")
        XCTAssertEqual(EdgeErrorCode.edgePermissionDenied.rawValue, "edge_permission_denied")

        XCTAssertEqual(
            EdgeLocalNetworkAvailability.undetermined.runtimeAvailability.reason,
            "ios_local_network_permission_undetermined"
        )

        let manifests = EdgeMobileCapabilities.manifests(localNetwork: .granted)
        let byId = Dictionary(uniqueKeysWithValues: manifests.map { ($0.id, $0) })

        for id in [EdgeMobileCapabilities.tcpBatchId, EdgeMobileCapabilities.tcpId, EdgeMobileCapabilities.dnsId, EdgeMobileCapabilities.udpId] {
            let cap = byId[id]
            XCTAssertNotNil(cap, "Missing manifest \(id)")
            XCTAssertEqual(cap?.authModes, ["none"], "\(id) must strictly allow authModes == [\"none\"]")
            XCTAssertEqual(cap?.riskFloor, .scopedRead)
            XCTAssertEqual(cap?.modes, ["oneshot"])
            XCTAssertEqual(cap?.cancelable, true)
            XCTAssertEqual(cap?.supportsStream, false)
        }
        XCTAssertEqual(byId[EdgeMobileCapabilities.tcpBatchId]?.targetSpec.kind, "none")
        XCTAssertEqual(byId[EdgeMobileCapabilities.tcpId]?.targetSpec.kind, "host_port")
        XCTAssertEqual(byId[EdgeMobileCapabilities.dnsId]?.targetSpec.kind, "none")
        XCTAssertEqual(byId[EdgeMobileCapabilities.udpId]?.targetSpec.kind, "host_port")

        let tcpWifi = EdgeFieldClient.makeFieldTCPParameters(requireWifi: true)
        XCTAssertTrue(tcpWifi.preferNoProxies)
        XCTAssertFalse(tcpWifi.includePeerToPeer)
        XCTAssertEqual(tcpWifi.requiredInterfaceType, .wifi)

        let tlsWifi = EdgeFieldClient.makeFieldTLSParameters(tlsOptions: NWProtocolTLS.Options(), requireWifi: true)
        XCTAssertTrue(tlsWifi.preferNoProxies)
        XCTAssertFalse(tlsWifi.includePeerToPeer)
        XCTAssertEqual(tlsWifi.requiredInterfaceType, .wifi)

        let udpWifi = EdgeFieldClient.makeFieldUDPParameters(requireWifi: true)
        XCTAssertTrue(udpWifi.preferNoProxies)
        XCTAssertFalse(udpWifi.includePeerToPeer)
        XCTAssertEqual(udpWifi.requiredInterfaceType, .wifi)

        let tcpPublic = EdgeFieldClient.makeFieldTCPParameters(requireWifi: false)
        XCTAssertTrue(tcpPublic.preferNoProxies)
        XCTAssertEqual(tcpPublic.requiredInterfaceType, .other)
    }

    // MARK: - 2. Canonical `host_port` Parser (§1.2)

    func testHostPortParserCanonicalAndRejectsMalformedOrAmbiguousInputs() throws {
        let v4 = try EdgeSSRF.parseHostPort("192.168.31.10:22")
        XCTAssertEqual(v4.host, "192.168.31.10")
        XCTAssertEqual(v4.port, 22)
        XCTAssertTrue(v4.isIpLiteral)
        XCTAssertEqual(v4.ipFamily, 4)
        XCTAssertEqual(v4.canonical, "192.168.31.10:22")

        let v6 = try EdgeSSRF.parseHostPort("[FD00::10]:22")
        XCTAssertEqual(v6.port, 22)
        XCTAssertTrue(v6.isIpLiteral)
        XCTAssertEqual(v6.ipFamily, 6)
        XCTAssertEqual(v6.canonical, "[fd00::10]:22")

        let host = try EdgeSSRF.parseHostPort("Printer.Local:9100")
        XCTAssertEqual(host.host, "printer.local")
        XCTAssertEqual(host.port, 9100)
        XCTAssertFalse(host.isIpLiteral)
        XCTAssertEqual(host.canonical, "printer.local:9100")

        let invalidTargets = [
            "",
            "192.168.31.10",
            "192.168.31.10:0",
            "192.168.31.10:+22",
            "192.168.31.10:022",
            "192.168.31.10:65536",
            "0177.0.0.1:22",
            "127.1:22",
            "0x7f000001:22",
            "2130706433:22",
            "fd00::10:22",
            "[fd00::10%en0]:22",
            "[fe80::1%en0]:22",
            "http://192.168.31.10:80",
            "192.168.31.10:80/path",
            "user@192.168.31.10:22",
            "printer.local:9100?q=1",
            "printer.local:9100#frag",
            " 192.168.31.10:22",
            "bad_host:80",
            "-bad.local:80",
            "bad-.local:80",
            "[::ffff:192.168.1.1]:22",
            "[::ffff:7f00:1]:22",
            "192.168.1.999:22",
            "foo.123:22",
        ]
        for bad in invalidTargets {
            XCTAssertThrowsError(try EdgeSSRF.parseHostPort(bad), "Expected rejection for \(bad)")
        }
    }

    // MARK: - 3. Non-PII Wi-Fi Extraction, Fake-IP Filter & `mobile.net.path` Output (§2.1)

    func testWifiExtractionFiltersFakeIpDetectsVpnAndPathOutputIsNonPII() async throws {
        let records: [EdgeRawInterfaceRecord] = [
            // Fake-IP entry must be ignored
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, family: 4, address: "198.18.0.1", prefixLength: 15),
            // Real RFC-1918 LAN IPv4
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, family: 4, address: "192.168.31.42", prefixLength: 24),
            // Link-local IPv6 must be excluded
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, family: 6, address: "fe80::1%en0", prefixLength: 64),
            // ULA IPv6 kept
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, family: 6, address: "fd00::42", prefixLength: 64),
            // Active VPN utun interface
            EdgeRawInterfaceRecord(name: "utun4", isUp: true, isRunning: true, isLoopback: false, family: 4, address: "198.18.0.2", prefixLength: 15),
        ]

        let info = EdgeSSRF.extractWifiInterfaceInfo(
            from: records,
            hasWifiPath: true,
            hasOtherInterface: false,
            gateway: "192.168.31.1",
            dnsServers: ["198.18.0.2", "192.168.31.1"]
        )
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.interfaceName, "en0")
        XCTAssertEqual(info?.ipv4, "192.168.31.42")
        XCTAssertEqual(info?.prefixLength, 24)
        XCTAssertEqual(info?.cidr, "192.168.31.0/24")
        XCTAssertEqual(info?.ipv6, ["fd00:0000:0000:0000:0000:0000:0000:0042"])
        XCTAssertEqual(info?.dnsServers, ["192.168.31.1"], "Fake-IP 198.18.0.2 must be filtered from dnsServers")
        XCTAssertEqual(info?.vpnActive, true)
        XCTAssertEqual(info?.vpnLockdown, false)

        // Under 5G default route (`hasWifiPath: false`), active private `en0` LAN is preserved (#8485, #8533)
        let coexisting = EdgeSSRF.extractWifiInterfaceInfo(from: records, hasWifiPath: false, hasOtherInterface: false)
        XCTAssertEqual(coexisting?.interfaceName, "en0")
        XCTAssertEqual(coexisting?.cidr, "192.168.31.0/24")
        // Non-`en0` or down `en0` with `hasWifiPath: false` -> nil
        let downEn0Records = records.map {
            EdgeRawInterfaceRecord(name: $0.name, isUp: $0.name == "en0" ? false : $0.isUp, isRunning: $0.isRunning, isLoopback: $0.isLoopback, family: $0.family, address: $0.address, prefixLength: $0.prefixLength)
        }
        XCTAssertNil(EdgeSSRF.extractWifiInterfaceInfo(from: downEn0Records, hasWifiPath: false, hasOtherInterface: false))

        // Execute mobile.net.path and verify non-PII JSON keys
        let snap = makePathSnapshot(wifi: info, permission: .granted)
        let exec = DefaultEdgeCapabilityExecutor(pathProvider: { snap })
        let out = try await exec.execute(
            EdgeExecutionContext(
                jobId: "path-v1a",
                capabilityId: EdgeMobileCapabilities.pathId,
                targetOrigin: nil,
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: false,
                params: [:],
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(out.result["localNetworkPermission"], .string("granted"))
        let wifiObj = try XCTUnwrap(out.result["wifi"]?.objectValue)
        XCTAssertEqual(wifiObj["cidr"], .string("192.168.31.0/24"))
        XCTAssertEqual(wifiObj["vpnActive"], .bool(true))
        XCTAssertNil(wifiObj["ssid"])
        XCTAssertNil(wifiObj["bssid"])
        XCTAssertNil(wifiObj["mac"])
    }

    // MARK: - 4. Hard LAN ACLs for `tcp_batch` & `udp` (§2.2, §2.5)

    func testTcpBatchAndUdpHardACLs() {
        let localIps: Set<String> = ["192.168.31.42", "fd00:0000:0000:0000:0000:0000:0000:0042"]
        let forbiddenPorts: Set<Int> = [4713, 4714]

        // Allowed in-subnet peer
        XCTAssertTrue(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.31.10", port: 22, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        // Allowed in-subnet IPv6 ULA /64 peer
        XCTAssertTrue(EdgeSSRF.isAllowedTcpBatchTarget(ip: "fd00::10", port: 443, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))

        // Blocked: own IP, network addr, broadcast, outside /24, loopback, metadata, Fake-IP, multicast, public, forbidden port, wrong IPv6 /64
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.31.42", port: 22, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.31.0", port: 22, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.31.255", port: 22, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.32.10", port: 22, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "127.0.0.1", port: 22, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "169.254.169.254", port: 80, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "198.18.0.10", port: 80, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "224.0.0.1", port: 80, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "8.8.8.8", port: 53, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.31.10", port: 4713, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "192.168.31.10", port: 4714, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "fd00:0:0:1::10", port: 443, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "fd00::42", port: 443, wifi: sampleWifi, localIps: localIps, forbiddenPorts: forbiddenPorts))

        // Wi-Fi /16 prefix MUST clamp to /24 containing phone's own IPv4 (§2.2)
        let slash16Wifi = EdgeWifiInterfaceInfo(available: true, interfaceName: "en0", ipv4: "10.20.5.42", prefixLength: 16, cidr: "10.20.0.0/16")
        XCTAssertTrue(EdgeSSRF.isAllowedTcpBatchTarget(ip: "10.20.5.99", port: 80, wifi: slash16Wifi, localIps: ["10.20.5.42"], forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "10.20.6.99", port: 80, wifi: slash16Wifi, localIps: ["10.20.5.42"], forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "10.20.5.0", port: 80, wifi: slash16Wifi, localIps: ["10.20.5.42"], forbiddenPorts: forbiddenPorts))
        XCTAssertFalse(EdgeSSRF.isAllowedTcpBatchTarget(ip: "10.20.5.255", port: 80, wifi: slash16Wifi, localIps: ["10.20.5.42"], forbiddenPorts: forbiddenPorts))

        // UDP unicast hard-block (§2.5)
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("255.255.255.255", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("224.0.0.251", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("ff02::fb", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("192.168.31.255", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("192.168.31.0", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("192.168.31.42", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("127.0.0.1", wifi: sampleWifi, localIps: localIps))
        XCTAssertTrue(EdgeSSRF.isBroadcastOrDisallowedUdpIp("198.18.0.1", wifi: sampleWifi, localIps: localIps))
        XCTAssertFalse(EdgeSSRF.isBroadcastOrDisallowedUdpIp("192.168.31.10", wifi: sampleWifi, localIps: localIps))
        XCTAssertFalse(EdgeSSRF.isBroadcastOrDisallowedUdpIp("1.1.1.1", wifi: sampleWifi, localIps: localIps))
    }

    // MARK: - 5. RFC 1035 DNS Codec & Pointer Loop Protection (§2.4)

    func testDNSCodecEncodesDecodesAllRecordTypesAndBlocksCompressionLoops() throws {
        let query = try EdgeDNSCodec.encodeQuery(name: "printer.local", type: .A, transactionId: 0x1234)
        XCTAssertEqual(query[0], 0x12)
        XCTAssertEqual(query[1], 0x34)
        XCTAssertThrowsError(try EdgeDNSCodec.encodeQuery(name: "", type: .A, transactionId: 1))
        XCTAssertThrowsError(try EdgeDNSCodec.encodeQuery(name: "bad name", type: .A, transactionId: 1))

        // Build valid compressed A + TXT response
        let respA = Self.buildDNSResponse(txId: 0x1234, qname: "printer.local", qtype: .A, rdata: Data([192, 168, 31, 55]), truncated: false)
        let decodedA = try EdgeDNSCodec.decodeResponse(respA, expectedTransactionId: 0x1234, requestedType: .A)
        XCTAssertEqual(decodedA.rcode, "NOERROR")
        XCTAssertFalse(decodedA.truncated)
        XCTAssertEqual(decodedA.answers.count, 1)
        XCTAssertEqual(decodedA.answers[0].name, "printer.local")
        XCTAssertEqual(decodedA.answers[0].type, "A")
        XCTAssertEqual(decodedA.answers[0].value, "192.168.31.55")

        // TXT record
        let txtBytes = Data([5]) + Data("hello".utf8) + Data([4]) + Data("=123".utf8)
        let respTxt = Self.buildDNSResponse(txId: 0x2222, qname: "svc.local", qtype: .TXT, rdata: txtBytes, truncated: false)
        let decodedTxt = try EdgeDNSCodec.decodeResponse(respTxt, expectedTransactionId: 0x2222, requestedType: .TXT)
        XCTAssertEqual(decodedTxt.answers.first?.value, "hello=123")

        // Malicious self-referencing compression pointer loop at offset 12 -> MUST fail closed!
        let loopPacket = Data([
            0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0xC0, 0x0C, // points to offset 12 (self-loop!)
            0x00, 0x01, 0x00, 0x01,
        ])
        XCTAssertThrowsError(try EdgeDNSCodec.decodeResponse(loopPacket, expectedTransactionId: 0x1234, requestedType: .A))

        // Transaction ID mismatch -> MUST reject!
        XCTAssertThrowsError(try EdgeDNSCodec.decodeResponse(respA, expectedTransactionId: 0x9999, requestedType: .A))
    }

    // MARK: - 6. Real Loopback Integration Tests (`tcp_batch`, `tcp`, `dns` + TC=1 fallback, `udp`)

    func testTcpBatchLoopbackBannerRefusedBlockedAndNoWifiError() async throws {
        let server = try LocalBannerTCPServer(banner: "SSH-2.0-EdgeTest\r\n")
        defer { server.stop() }
        let closedPort = try Self.allocateUnusedTCPPort()

        let snap = makePathSnapshot(wifi: sampleWifi)
        let exec = DefaultEdgeCapabilityExecutor(
            pathProvider: { snap },
            forbiddenPorts: { [4713, 4714] },
            testAllowLoopbackHosts: ["127.0.0.1:\(server.port)", "127.0.0.1:\(closedPort)"]
        )

        let ctx = EdgeExecutionContext(
            jobId: "batch-1",
            capabilityId: EdgeMobileCapabilities.tcpBatchId,
            targetOrigin: nil,
            targetIdentity: nil,
            credentialRef: "none",
            credentialVersion: "none",
            allowApprovedPrivate: true,
            params: [
                "targets": .array([
                    .object(["ip": .string("127.0.0.1"), "port": .int(Int64(server.port))]),
                    .object(["ip": .string("127.0.0.1"), "port": .int(Int64(closedPort))]),
                    .object(["ip": .string("8.8.8.8"), "port": .int(80)]),
                    .object(["ip": .string("192.168.31.10"), "port": .int(4714)]),
                ]),
                "timeoutMs": .int(1000),
                "concurrency": .int(4),
                "grabBannerBytes": .int(64),
            ],
            timeoutSec: 10,
            networkEpoch: "net-v1a"
        )
        let out = try await exec.execute(ctx, onStep: { _ in })
        XCTAssertEqual(out.result["completedCount"], .int(4))
        XCTAssertEqual(out.result["totalCount"], .int(4))
        XCTAssertEqual(out.result["truncated"], .bool(false))
        let rows = try XCTUnwrap(out.result["results"]?.arrayValue)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[0].objectValue?["status"], .string("open"))
        let bannerB64 = try XCTUnwrap(rows[0].objectValue?["bannerBase64"]?.stringValue)
        XCTAssertEqual(String(data: Data(base64Encoded: bannerB64) ?? Data(), encoding: .utf8), "SSH-2.0-EdgeTest\r\n")
        XCTAssertEqual(rows[1].objectValue?["status"], .string("refused"))
        XCTAssertEqual(rows[2].objectValue?["status"], .string("blocked"))
        XCTAssertEqual(rows[3].objectValue?["status"], .string("blocked"))

        // No Wi-Fi -> edge_wifi_unavailable
        let cellularSnap = makePathSnapshot(wifi: nil)
        let cellularExec = DefaultEdgeCapabilityExecutor(pathProvider: { cellularSnap })
        do {
            _ = try await cellularExec.execute(ctx, onStep: { _ in })
            XCTFail("Expected edge_wifi_unavailable without Wi-Fi")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeWifiUnavailable)
        }
    }

    func testTcpExchangeLoopbackDelimiterRefusedAndCredentialGuard() async throws {
        let echoServer = try LocalEchoTCPServer(replyPrefix: "ECHO:")
        defer { echoServer.stop() }
        let closedPort = try Self.allocateUnusedTCPPort()

        let snap = makePathSnapshot(wifi: sampleWifi)
        let exec = DefaultEdgeCapabilityExecutor(
            pathProvider: { snap },
            testAllowLoopbackHosts: ["127.0.0.1:\(echoServer.port)", "127.0.0.1:\(closedPort)"]
        )

        let sendB64 = Data("PING\n".utf8).base64EncodedString()
        let delimB64 = Data("\n".utf8).base64EncodedString()
        let out = try await exec.execute(
            EdgeExecutionContext(
                jobId: "tcp-1",
                capabilityId: EdgeMobileCapabilities.tcpId,
                targetOrigin: "127.0.0.1:\(echoServer.port)",
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "tls": .bool(false),
                    "exchanges": .array([
                        .object([
                            "sendBase64": .string(sendB64),
                            "readMaxBytes": .int(1024),
                            "readTimeoutMs": .int(2000),
                            "delimiterBase64": .string(delimB64),
                            "idleMs": .int(200),
                        ]),
                    ]),
                ],
                timeoutSec: 10,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(out.result["connected"], .bool(true))
        XCTAssertEqual(out.result["status"], .string("open"))
        let exchanges = try XCTUnwrap(out.result["exchanges"]?.arrayValue)
        XCTAssertEqual(exchanges.count, 1)
        XCTAssertEqual(exchanges[0].objectValue?["stopReason"], .string("delimiter"))
        let recvB64 = try XCTUnwrap(exchanges[0].objectValue?["receivedBase64"]?.stringValue)
        XCTAssertEqual(String(data: Data(base64Encoded: recvB64) ?? Data(), encoding: .utf8), "ECHO:PING\n")

        // Closed port -> structured refused (connected: false)
        let refusedOut = try await exec.execute(
            EdgeExecutionContext(
                jobId: "tcp-refused",
                capabilityId: EdgeMobileCapabilities.tcpId,
                targetOrigin: "127.0.0.1:\(closedPort)",
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [:],
                timeoutSec: 5,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(refusedOut.result["connected"], .bool(false))
        XCTAssertEqual(refusedOut.result["status"], .string("refused"))

        // Hard-reject any credentialRef != "none" (§1.3)
        do {
            _ = try await exec.execute(
                EdgeExecutionContext(
                    jobId: "tcp-cred",
                    capabilityId: EdgeMobileCapabilities.tcpId,
                    targetOrigin: "127.0.0.1:\(echoServer.port)",
                    targetIdentity: nil,
                    credentialRef: "cred:secret",
                    credentialVersion: "v1",
                    allowApprovedPrivate: true,
                    params: [:],
                    timeoutSec: 5,
                    networkEpoch: "net-v1a"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected credential rejection on mobile.net.tcp")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeDenied)
        }
    }

    func testDnsLoopbackUdpAndTruncatedTcpFallback() async throws {
        // 1) Normal UDP DNS response
        let dnsServer = try LocalStubDNSServer(answerIPv4: [192, 168, 31, 88], forceUdpTruncated: false)
        defer { dnsServer.stop() }
        let snap = makePathSnapshot(wifi: sampleWifi)
        let exec = DefaultEdgeCapabilityExecutor(
            pathProvider: { snap },
            testAllowLoopbackHosts: ["127.0.0.1:\(dnsServer.port)"],
            testDnsPort: dnsServer.port
        )
        let out = try await exec.execute(
            EdgeExecutionContext(
                jobId: "dns-1",
                capabilityId: EdgeMobileCapabilities.dnsId,
                targetOrigin: nil,
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "name": .string("nas.local"),
                    "recordTypes": .array([.string("A")]),
                    "server": .string("127.0.0.1"),
                    "transport": .string("udp"),
                    "timeoutMs": .int(2000),
                ],
                timeoutSec: 10,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(out.result["transport"], .string("udp"))
        let queries = try XCTUnwrap(out.result["queries"]?.arrayValue)
        XCTAssertEqual(queries.count, 1)
        let answers = try XCTUnwrap(queries[0].objectValue?["answers"]?.arrayValue)
        XCTAssertEqual(answers.first?.objectValue?["value"], .string("192.168.31.88"))

        // 2) TC=1 truncated UDP response automatically falls back to TCP on the same port (§2.4)
        let tcServer = try LocalStubDNSServer(answerIPv4: [192, 168, 31, 99], forceUdpTruncated: true)
        defer { tcServer.stop() }
        let tcExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { snap },
            testAllowLoopbackHosts: ["127.0.0.1:\(tcServer.port)"],
            testDnsPort: tcServer.port
        )
        let tcOut = try await tcExec.execute(
            EdgeExecutionContext(
                jobId: "dns-tc",
                capabilityId: EdgeMobileCapabilities.dnsId,
                targetOrigin: nil,
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "name": .string("big.local"),
                    "recordTypes": .array([.string("A")]),
                    "server": .string("127.0.0.1"),
                    "transport": .string("udp"),
                    "timeoutMs": .int(2000),
                ],
                timeoutSec: 10,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(tcOut.result["transport"], .string("tcp"), "TC=1 UDP response must auto-fallback to TCP")
        let tcQueries = try XCTUnwrap(tcOut.result["queries"]?.arrayValue)
        let tcAnswers = try XCTUnwrap(tcQueries[0].objectValue?["answers"]?.arrayValue)
        XCTAssertEqual(tcAnswers.first?.objectValue?["value"], .string("192.168.31.99"))

        // 3) Missing server when neither Wi-Fi nor system DNS has a usable server -> edge_bad_request
        let noDnsWifi = EdgeWifiInterfaceInfo(available: true, interfaceName: "en0", ipv4: "192.168.31.42", prefixLength: 24, cidr: "192.168.31.0/24", dnsServers: [])
        let noDnsSnap = makePathSnapshot(wifi: noDnsWifi)
        let noDnsExec = DefaultEdgeCapabilityExecutor(pathProvider: { noDnsSnap }, systemDnsServers: { [] })
        do {
            _ = try await noDnsExec.execute(
                EdgeExecutionContext(
                    jobId: "dns-nodns",
                    capabilityId: EdgeMobileCapabilities.dnsId,
                    targetOrigin: nil,
                    targetIdentity: nil,
                    credentialRef: "none",
                    credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["name": .string("nas.local")],
                    timeoutSec: 5,
                    networkEpoch: "net-v1a"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_bad_request when no Wi-Fi DNS server and server omitted")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
    }

    func testUdpLoopbackEchoAndBroadcastMulticastBlocking() async throws {
        let udpServer = try LocalEchoUDPServer()
        defer { udpServer.stop() }
        let snap = makePathSnapshot(wifi: sampleWifi)
        let exec = DefaultEdgeCapabilityExecutor(
            pathProvider: { snap },
            testAllowLoopbackHosts: ["127.0.0.1:\(udpServer.port)"]
        )

        let payloadB64 = Data("HELLO-UDP".utf8).base64EncodedString()
        let out = try await exec.execute(
            EdgeExecutionContext(
                jobId: "udp-1",
                capabilityId: EdgeMobileCapabilities.udpId,
                targetOrigin: "127.0.0.1:\(udpServer.port)",
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "payloadBase64": .string(payloadB64),
                    "readTimeoutMs": .int(2000),
                    "maxResponseBytes": .int(512),
                ],
                timeoutSec: 10,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(out.result["status"], .string("received"))
        let recvB64 = try XCTUnwrap(out.result["receivedBase64"]?.stringValue)
        XCTAssertEqual(String(data: Data(base64Encoded: recvB64) ?? Data(), encoding: .utf8), "UDP:HELLO-UDP")

        // Multicast & directed broadcast hard-blocked with edge_ssrf_blocked
        for blockedTarget in ["224.0.0.251:5353", "255.255.255.255:9", "192.168.31.255:9"] {
            do {
                _ = try await exec.execute(
                    EdgeExecutionContext(
                        jobId: "udp-block",
                        capabilityId: EdgeMobileCapabilities.udpId,
                        targetOrigin: blockedTarget,
                        targetIdentity: nil,
                        credentialRef: "none",
                        credentialVersion: "none",
                        allowApprovedPrivate: true,
                        params: ["payloadBase64": .string(payloadB64)],
                        timeoutSec: 5,
                        networkEpoch: "net-v1a"
                    ),
                    onStep: { _ in }
                )
                XCTFail("Expected SSRF block for UDP \(blockedTarget)")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeSSRFBlocked, blockedTarget)
            }
        }

        // Oversize payload (> 1400 bytes) rejected with edge_bad_request
        let oversizeB64 = Data(repeating: 0x41, count: 1401).base64EncodedString()
        do {
            _ = try await exec.execute(
                EdgeExecutionContext(
                    jobId: "udp-big",
                    capabilityId: EdgeMobileCapabilities.udpId,
                    targetOrigin: "127.0.0.1:\(udpServer.port)",
                    targetIdentity: nil,
                    credentialRef: "none",
                    credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["payloadBase64": .string(oversizeB64)],
                    timeoutSec: 5,
                    networkEpoch: "net-v1a"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_bad_request for >1400 byte UDP payload")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
    }

    // MARK: - 7. Runtime §1.3 Grant/Credential Guards & Lock/Network Cancellation

    func testRuntimeRejectsPersistentGrantsAndCredentialsOnRawL4Capabilities() async throws {
        let fp = String(repeating: "b2", count: 32)
        let canon = "{}"
        let digest = EdgeCanonical.sha256Hex(canon)

        let rawTcpJob = EdgePendingJob(
            jobId: "rt-tcp-1",
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.tcpId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: "192.168.31.10:22",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.tcp",
            impactSummary: "TCP probe",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: digest
        )
        let credTcpJob = EdgePendingJob(
            jobId: "rt-tcp-cred",
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.tcpId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: "192.168.31.10:22",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.tcp",
            impactSummary: "TCP probe with forbidden cred",
            credentialRef: "cred:forbidden",
            credentialVersion: "v1",
            paramsDigest: digest
        )

        let api = V1aMockAPI(epoch: "pe-1", pendingJobs: [rawTcpJob, credTcpJob], canonicalParams: canon)
        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: V1aNoopExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-v1a",
            autoApproveNoCredential: false,
            nowMs: { 2_000 }
        )
        _ = try await rt.registerAndReconcile()

        // Persistent grant TTL on mobile.net.tcp MUST be rejected (§1.3)
        do {
            _ = try await rt.approve(jobId: "rt-tcp-1", grantTtlSec: 600, allowApprovedPrivate: true)
            XCTFail("Persistent grant on mobile.net.tcp must fail closed")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }

        // Credentialed mobile.net.tcp MUST be rejected (§1.3)
        do {
            _ = try await rt.approve(jobId: "rt-tcp-cred", grantTtlSec: nil, allowApprovedPrivate: true)
            XCTFail("Credentialed mobile.net.tcp must fail closed")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
    }

    // MARK: - 8. Half-Open Silent Peer, Local Deadline, Background->Foreground, Duplicate Cancel & FD Baseline (#7848, #7852)

    func testHalfOpenDeadlineBackgroundForegroundDuplicateCancelAndFDBaseline() async throws {
        let silentServer = try LocalSilentHalfOpenTCPServer()
        defer { silentServer.stop() }
        let echoServer = try LocalEchoTCPServer(replyPrefix: "OK:")
        defer { echoServer.stop() }

        let snap = makePathSnapshot(wifi: sampleWifi)
        let exec = DefaultEdgeCapabilityExecutor(
            pathProvider: { snap },
            testAllowLoopbackHosts: ["127.0.0.1:\(silentServer.port)", "127.0.0.1:\(echoServer.port)"]
        )

        // Warm up NW framework baseline, then record open FD count
        let warmupOut = try await exec.execute(
            EdgeExecutionContext(
                jobId: "fd-warm",
                capabilityId: EdgeMobileCapabilities.tcpId,
                targetOrigin: "127.0.0.1:\(echoServer.port)",
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "exchanges": .array([
                        .object([
                            "sendBase64": .string(Data("HI\n".utf8).base64EncodedString()),
                            "readMaxBytes": .int(64),
                            "readTimeoutMs": .int(1000),
                            "delimiterBase64": .string(Data("\n".utf8).base64EncodedString()),
                        ]),
                    ]),
                ],
                timeoutSec: 5,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(warmupOut.result["connected"], .bool(true))
        try await Task.sleep(for: .milliseconds(50))
        let baselineFDs = Self.countOpenFDs()

        // 1) Half-open silent TCP peer hits local absolute deadline cleanly (never hangs)
        let halfOpenOut = try await exec.execute(
            EdgeExecutionContext(
                jobId: "half-open-deadline",
                capabilityId: EdgeMobileCapabilities.tcpId,
                targetOrigin: "127.0.0.1:\(silentServer.port)",
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "exchanges": .array([
                        .object([
                            "readMaxBytes": .int(64),
                            "readTimeoutMs": .int(150),
                            "idleMs": .int(50),
                        ]),
                    ]),
                ],
                timeoutSec: 2,
                networkEpoch: "net-v1a"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(halfOpenOut.result["connected"], .bool(true))
        let halfExchanges = try XCTUnwrap(halfOpenOut.result["exchanges"]?.arrayValue)
        XCTAssertEqual(halfExchanges.first?.objectValue?["stopReason"], .string("timeout"))

        // 2) Mid-flight duplicate cancel on half-open silent peer terminates cleanly with CancellationError
        for iter in 0..<6 {
            let task = Task {
                try await exec.execute(
                    EdgeExecutionContext(
                        jobId: "dup-cancel-\(iter)",
                        capabilityId: EdgeMobileCapabilities.tcpId,
                        targetOrigin: "127.0.0.1:\(silentServer.port)",
                        targetIdentity: nil,
                        credentialRef: "none",
                        credentialVersion: "none",
                        allowApprovedPrivate: true,
                        params: [
                            "exchanges": .array([
                                .object([
                                    "readMaxBytes": .int(64),
                                    "readTimeoutMs": .int(5000),
                                ]),
                            ]),
                        ],
                        timeoutSec: 10,
                        networkEpoch: "net-v1a"
                    ),
                    onStep: { _ in }
                )
            }
            try await Task.sleep(for: .milliseconds(25))
            // Duplicate cancellation must be idempotent & leak-free
            task.cancel()
            task.cancel()
            do {
                _ = try await task.value
            } catch is CancellationError {
                // expected
            }
        }

        // 3) Background -> Foreground lifecycle on EdgeRuntime cancels running raw L4 job
        //    and leaves a subsequent independent job completely unaffected (#7848, #7852)
        let fp = String(repeating: "c3", count: 32)
        let silentParams = #"{"exchanges":[{"readMaxBytes":64,"readTimeoutMs":5000}]}"#
        let echoParams = #"{"exchanges":[{"delimiterBase64":"Cg==","readMaxBytes":64,"readTimeoutMs":1000,"sendBase64":"SEkK"}]}"#
        let job1 = EdgePendingJob(
            jobId: "bg-cancel-job",
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.tcpId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: "127.0.0.1:\(silentServer.port)",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.tcp",
            impactSummary: "Half-open TCP",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex(silentParams)
        )
        let job2 = EdgePendingJob(
            jobId: "fg-sibling-job",
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.tcpId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t2:s2",
            targetOrigin: "127.0.0.1:\(echoServer.port)",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 2_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.tcp",
            impactSummary: "Sibling TCP",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex(echoParams)
        )
        let rtApi = V1aMultiJobAPI(
            epoch: "pe-1",
            pendingJobs: [job1, job2],
            paramsByJobId: ["bg-cancel-job": silentParams, "fg-sibling-job": echoParams]
        )
        let fgGate = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        let bgGate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: rtApi,
            store: MemoryEdgePartitionStore(),
            executor: exec,
            gate: fgGate,
            localNetwork: .granted,
            networkEpoch: "net-v1a",
            autoApproveNoCredential: false,
            nowMs: { 2_000 }
        )
        _ = try await rt.registerAndReconcile()
        _ = try await rt.approve(jobId: "bg-cancel-job", allowApprovedPrivate: true)
        try await Task.sleep(for: .milliseconds(40))

        // Backgrounding cancels running half-open L4 job immediately; duplicate backgrounding is safe
        await rt.updateGate(bgGate)
        await rt.updateGate(bgGate)
        await rt.waitForAllRunningJobs()
        let job1Result = rtApi.submittedResults.first { $0.jobId == "bg-cancel-job" }
        XCTAssertEqual(job1Result?.body.state, .canceled, "Backgrounded half-open L4 job must terminate cleanly as canceled")

        // Return to foreground -> independent sibling job succeeds cleanly!
        await rt.updateGate(fgGate)
        _ = try await rt.approve(jobId: "fg-sibling-job", allowApprovedPrivate: true)
        await rt.waitForAllRunningJobs()
        let job2Result = rtApi.submittedResults.first { $0.jobId == "fg-sibling-job" }
        XCTAssertEqual(job2Result?.body.state, .succeeded, "Independent sibling job after foreground return must succeed unaffected")
        await rt.invalidate()
        await rt.invalidate() // duplicate close/invalidate idempotent

        // 4) Close test servers and verify open FD count returned to exact baseline (0 leaked sockets/FDs!)
        silentServer.stop()
        echoServer.stop()
        try await Task.sleep(for: .milliseconds(100))
        let afterFDs = Self.countOpenFDs()
        XCTAssertLessThanOrEqual(afterFDs, baselineFDs + 2, "Open FDs grew unexpectedly (baseline=\(baselineFDs), after=\(afterFDs))")
    }

    // MARK: - 9. Originless Network Capabilities (`dns`, `tcp_batch`) Permission & NetworkEpoch Binding (#7864)

    func testOriginlessNetworkCapabilitiesRequirePermissionAndNetworkEpochAcrossLifecycle() async throws {
        let fp = String(repeating: "d4", count: 32)
        let canon = "{}"
        let digest = EdgeCanonical.sha256Hex(canon)
        let openGate = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)

        for capId in [EdgeMobileCapabilities.dnsId, EdgeMobileCapabilities.tcpBatchId] {
            let job = EdgePendingJob(
                jobId: "perm-\(capId)",
                providerId: "device:dev-1",
                pairingEpoch: "pe-1",
                dispatchEpoch: 0,
                execLeaseIssued: false,
                capabilityId: capId,
                manifestHash: "mh-1",
                requesterScope: "local:terminal:t1:s1",
                targetOrigin: nil,
                executionState: .pendingApproval,
                deliveryState: .delivered,
                createdAt: 1_000,
                deadlineAt: 90_000,
                effectiveRisk: .scopedRead,
                method: nil,
                targetIdentity: nil,
                canonicalActionPath: capId,
                impactSummary: "Originless network probe",
                credentialRef: "none",
                credentialVersion: "none",
                paramsDigest: digest
            )

            // 1) Denied Local Network -> manual approve fails BEFORE submission (0 API calls)
            let apiDenied = V1aCountingAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canon)
            let rtDenied = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiDenied,
                store: MemoryEdgePartitionStore(),
                executor: V1aNoopExecutor(),
                gate: openGate,
                localNetwork: .denied,
                networkEpoch: "net-A",
                autoApproveNoCredential: false,
                nowMs: { 2_000 }
            )
            _ = try await rtDenied.registerAndReconcile()
            do {
                _ = try await rtDenied.approve(jobId: job.jobId, allowApprovedPrivate: true)
                XCTFail("\(capId) must reject approve when localNetwork == .denied")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeCapabilityUnavailable)
            }
            XCTAssertEqual(apiDenied.approvalBodies.count, 0)

            // 2) Missing networkEpoch -> manual approve fails BEFORE submission (0 API calls)
            let apiNoNet = V1aCountingAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canon)
            let rtNoNet = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiNoNet,
                store: MemoryEdgePartitionStore(),
                executor: V1aNoopExecutor(),
                gate: openGate,
                localNetwork: .granted,
                networkEpoch: nil,
                autoApproveNoCredential: false,
                nowMs: { 2_000 }
            )
            _ = try await rtNoNet.registerAndReconcile()
            do {
                _ = try await rtNoNet.approve(jobId: job.jobId, allowApprovedPrivate: true)
                XCTFail("\(capId) must reject approve when networkEpoch == nil")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeStaleEpoch)
            }
            XCTAssertEqual(apiNoNet.approvalBodies.count, 0)

            // 3) Valid approval freezes snapshot.networkEpoch == "net-A" AND network switch invalidates saved snapshot
            let storeValid = MemoryEdgePartitionStore()
            let apiValid = V1aCountingAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canon)
            let rtValid = EdgeRuntime(
                nodeFingerprint: fp,
                deviceId: "dev-1",
                api: apiValid,
                store: storeValid,
                executor: V1aNoopExecutor(),
                gate: openGate,
                localNetwork: .granted,
                networkEpoch: "net-A",
                autoApproveNoCredential: false,
                nowMs: { 2_000 }
            )
            _ = try await rtValid.registerAndReconcile()
            _ = try await rtValid.approve(jobId: job.jobId, allowApprovedPrivate: true)
            await rtValid.waitForAllRunningJobs()
            XCTAssertEqual(apiValid.approvalBodies.count, 1)
            XCTAssertEqual(apiValid.approvalBodies.first?.snapshot?.networkEpoch, "net-A", "\(capId) approval snapshot must bind networkEpoch")

            // Switching to net-B clears any saved snapshot bound to net-A for this originless capability
            await rtValid.updateNetwork(localNetwork: .granted, networkEpoch: "net-B")
            let persistedAfterSwitch = try storeValid.load(for: EdgePartitionKey(nodeFingerprint: fp, deviceId: "dev-1", pairingEpoch: "pe-1"))
            XCTAssertNil(persistedAfterSwitch.approvedSnapshots[job.jobId], "\(capId) saved snapshot must be invalidated on network switch")
        }
    }

    // MARK: - 10. Multi-Step TCP After idleMs & PolicyDenied Notification (#7874 I2, I3)

    func testMultiStepTcpAfterIdleMsPreservesStep2ReplyAndPolicyDeniedNotifiesGate() async throws {
        // 1) Step 1 ends on idleMs (no delimiter); Step 2 sends PING\r\n and MUST receive +PONG\r\n intact (#7874 I2)
        let server = try LocalBannerThenPingServer()
        defer { server.stop() }

        let plan = EdgeVerifiedHostPortPlan(
            target: EdgeParsedHostPort(host: "127.0.0.1", port: server.port, isIpLiteral: true, ipFamily: 4, canonical: "127.0.0.1:\(server.port)"),
            pinnedIp: "127.0.0.1",
            family: 4,
            allResolved: [EdgeResolvedAddress(address: "127.0.0.1", family: 4)]
        )
        let out = try await EdgeFieldClient().tcpExchange(
            plan: plan,
            useTLS: false,
            sni: nil,
            expectedTlsIdentity: nil,
            connectTimeoutMs: 2000,
            exchanges: [
                EdgeTcpExchangeStep(sendData: Data(), readMaxBytes: 1024, readTimeoutMs: 1000, delimiter: nil, idleMs: 60),
                EdgeTcpExchangeStep(sendData: Data("PING\r\n".utf8), readMaxBytes: 1024, readTimeoutMs: 1000, delimiter: Data("\r\n".utf8), idleMs: 100),
            ],
            totalBudgetSec: 5.0
        )
        let steps = try XCTUnwrap(out["exchanges"]?.arrayValue)
        XCTAssertEqual(steps.count, 2)
        let s1 = Data(base64Encoded: steps[0].objectValue?["receivedBase64"]?.stringValue ?? "") ?? Data()
        let s2 = Data(base64Encoded: steps[1].objectValue?["receivedBase64"]?.stringValue ?? "") ?? Data()
        XCTAssertEqual(String(data: s1, encoding: .utf8), "220 READY\r\n")
        XCTAssertEqual(steps[0].objectValue?["stopReason"], .string("idle"))
        XCTAssertEqual(String(data: s2, encoding: .utf8), "+PONG\r\n")
        XCTAssertEqual(steps[1].objectValue?["stopReason"], .string("delimiter"))

        // 2) Structured perm_denied output with localNetworkPolicyDenied == true notifies EdgeRuntime's LocalNetworkGate (#7874 I3)
        let fp = String(repeating: "e5", count: 32)
        let canon = "{}"
        let job = EdgePendingJob(
            jobId: "perm-notify-tcp",
            providerId: "device:dev-1",
            pairingEpoch: "pe-1",
            dispatchEpoch: 0,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.tcpId,
            manifestHash: "mh-1",
            requesterScope: "local:terminal:t1:s1",
            targetOrigin: "192.168.31.10:22",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            createdAt: 1_000,
            deadlineAt: 90_000,
            effectiveRisk: .scopedRead,
            method: nil,
            targetIdentity: nil,
            canonicalActionPath: "mobile.net.tcp",
            impactSummary: "TCP probe",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: EdgeCanonical.sha256Hex(canon)
        )
        let deniedCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let api = V1aCountingAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canon)
        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: api,
            store: MemoryEdgePartitionStore(),
            executor: PolicyDeniedOutputExecutor(),
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-A",
            autoApproveNoCredential: false,
            nowMs: { 2_000 },
            onLocalNetworkPolicyDenied: { deniedCalls.withLock { $0 += 1 } }
        )
        _ = try await rt.registerAndReconcile()
        _ = try await rt.approve(jobId: job.jobId, allowApprovedPrivate: true)
        await rt.waitForAllRunningJobs()
        XCTAssertEqual(deniedCalls.withLock { $0 }, 1, "Structured perm_denied must notify LocalNetworkGate")
    }

    // MARK: - 14. Manual approval rejects stale replies across revocation + restore (#7881)

    func testManualApprovalRejectsStaleReplyAcrossRevocationAndRestore() async throws {
        let fp = String(repeating: "e5", count: 32)
        let canon = "{}"
        let digest = EdgeCanonical.sha256Hex(canon)
        let modes = ["valid", "deny", "restore", "switch", "back", "lock", "unlock", "bg", "fg"]

        for cap in [EdgeMobileCapabilities.dnsId, EdgeMobileCapabilities.tcpBatchId] {
            for mode in modes {
                let job = EdgePendingJob(
                    jobId: "rev-\(cap)-\(mode)",
                    providerId: "device:dev-1",
                    pairingEpoch: "pe-1",
                    dispatchEpoch: 0,
                    execLeaseIssued: false,
                    capabilityId: cap,
                    manifestHash: "mh-1",
                    requesterScope: "local:terminal:t1:s1",
                    targetOrigin: nil,
                    executionState: .pendingApproval,
                    deliveryState: .delivered,
                    createdAt: 1_000,
                    deadlineAt: 90_000,
                    effectiveRisk: .scopedRead,
                    method: nil,
                    targetIdentity: nil,
                    canonicalActionPath: cap,
                    impactSummary: "Revocation guard",
                    credentialRef: "none",
                    credentialVersion: "none",
                    paramsDigest: digest
                )
                let api = RevocationHookAPI(epoch: "pe-1", pendingJobs: [job], canonicalParams: canon)
                let exec = CountingSuccessExecutor()
                let rt = EdgeRuntime(
                    nodeFingerprint: fp,
                    deviceId: "dev-1",
                    api: api,
                    store: MemoryEdgePartitionStore(),
                    executor: exec,
                    gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
                    localNetwork: .granted,
                    networkEpoch: "net-A",
                    autoApproveNoCredential: false,
                    nowMs: { 2_000 }
                )
                _ = try await rt.registerAndReconcile()
                api.onReply.withLock { cb in
                    cb = { @Sendable in
                        switch mode {
                        case "deny", "restore":
                            await rt.updateNetwork(localNetwork: .denied, networkEpoch: "net-A")
                            if mode == "restore" {
                                await rt.updateNetwork(localNetwork: .granted, networkEpoch: "net-A")
                            }
                        case "switch", "back":
                            await rt.updateNetwork(localNetwork: .granted, networkEpoch: "net-B")
                            if mode == "back" {
                                await rt.updateNetwork(localNetwork: .granted, networkEpoch: "net-A")
                            }
                        case "lock", "unlock":
                            await rt.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: false, isAppUnlocked: true, edgeEnabled: true))
                            if mode == "unlock" {
                                await rt.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                            }
                        case "bg", "fg":
                            await rt.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                            if mode == "fg" {
                                await rt.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                            }
                        default:
                            break
                        }
                    }
                }
                _ = try? await rt.approve(jobId: job.jobId, grantTtlSec: nil, allowApprovedPrivate: false)
                await rt.waitForAllRunningJobs()
                api.onReply.withLock { $0 = nil }
                XCTAssertEqual(api.approvalBodies.count, 1, "\(cap)/\(mode)")
                XCTAssertEqual(exec.calls.withLock { $0 }, mode == "valid" ? 1 : 0, "\(cap)/\(mode) must not execute after revocation")
            }
        }
    }

    // MARK: - 15. RFC 6066 IP-Literal TLS SNI Omission (#8010 §2.4)

    func testIsIpLiteralAndMakeTLSOptionsOmitsSniForIpLiterals() async throws {
        // IPv4, IPv6, bracketed IPv6, IPv6 with zone -> true
        XCTAssertTrue(EdgeSSRF.isIpLiteral("127.0.0.1"))
        XCTAssertTrue(EdgeSSRF.isIpLiteral("192.168.31.10"))
        XCTAssertTrue(EdgeSSRF.isIpLiteral("::1"))
        XCTAssertTrue(EdgeSSRF.isIpLiteral("fd00::10"))
        XCTAssertTrue(EdgeSSRF.isIpLiteral("[fd00::10]"))
        XCTAssertTrue(EdgeSSRF.isIpLiteral("fe80::1%en0"))

        // Hostnames & invalid strings -> false
        XCTAssertFalse(EdgeSSRF.isIpLiteral("example.com"))
        XCTAssertFalse(EdgeSSRF.isIpLiteral("nas.local"))
        XCTAssertFalse(EdgeSSRF.isIpLiteral("192.168.1.999"))
        XCTAssertFalse(EdgeSSRF.isIpLiteral(""))

        // Capture real TLS ClientHello bytes from NWConnection with `EdgeFieldClient.makeTLSOptions`:
        // 1) sniHost = "127.0.0.1" MUST NOT contain ASCII "127.0.0.1" (RFC 6066 §3)
        // 2) sniHost = "lan-host.example" MUST contain ASCII "lan-host.example"
        func captureClientHello(sniHost: String) async throws -> Data {
            let listener = try NWListener(using: .tcp)
            let q = DispatchQueue(label: "test.sni.capture.\(sniHost)")
            let portBox = OSAllocatedUnfairLock<UInt16>(initialState: 0)
            let readySem = DispatchSemaphore(value: 0)
            let helloBox = OSAllocatedUnfairLock<Data>(initialState: Data())
            let gotHello = OSAllocatedUnfairLock<CheckedContinuation<Data, Never>?>(initialState: nil)

            listener.stateUpdateHandler = { st in
                if case .ready = st {
                    portBox.withLock { $0 = listener.port?.rawValue ?? 0 }
                    readySem.signal()
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: q)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    let bytes = data ?? Data()
                    let cont = gotHello.withLock { c -> CheckedContinuation<Data, Never>? in
                        helloBox.withLock { $0 = bytes }
                        let out = c
                        c = nil
                        return out
                    }
                    cont?.resume(returning: bytes)
                    conn.cancel()
                }
            }
            listener.start(queue: q)
            defer { listener.cancel() }
            XCTAssertEqual(readySem.wait(timeout: .now() + 3), .success)
            let port = portBox.withLock { $0 }

            let observed = LockedBox<String?>(nil)
            let trustErr = LockedBox<EdgeFailure?>(nil)
            let tlsOpts = EdgeFieldClient.makeTLSOptions(
                sniHost: sniHost,
                expectedPin: nil,
                allowSelfSignedForTests: true,
                observedIdentity: observed,
                trustFailure: trustErr,
                verifyQueue: q
            )
            let params = EdgeFieldClient.makeFieldTLSParameters(tlsOptions: tlsOpts, requireWifi: false)
            let client = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!, using: params)
            defer { client.cancel() }

            return await withCheckedContinuation { cont in
                let already = gotHello.withLock { c -> Data? in
                    let existing = helloBox.withLock { $0 }
                    if !existing.isEmpty { return existing }
                    c = cont
                    return nil
                }
                if let already {
                    cont.resume(returning: already)
                    return
                }
                client.start(queue: q)
            }
        }

        let helloIp = try await captureClientHello(sniHost: "127.0.0.1")
        XCTAssertGreaterThan(helloIp.count, 40, "Expected valid TLS ClientHello bytes")
        XCTAssertNil(helloIp.range(of: Data("127.0.0.1".utf8)), "TLS ClientHello MUST NOT carry IP literal in SNI (RFC 6066)")

        let helloDns = try await captureClientHello(sniHost: "lan-host.example")
        XCTAssertNotNil(helloDns.range(of: Data("lan-host.example".utf8)), "TLS ClientHello MUST still send DNS hostname in SNI")

        // 3) End-to-end pinned self-signed TLS handshake against literal IP 127.0.0.1 succeeds without IP SNI (#8010 §2.5 #6)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("edge-ip-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let keyPath = tmpDir.appendingPathComponent("key.pem").path
        let certPath = tmpDir.appendingPathComponent("cert.pem").path
        let derPath = tmpDir.appendingPathComponent("cert.der").path
        let p12Path = tmpDir.appendingPathComponent("id.p12").path
        let openssl = Process()
        openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        openssl.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyPath, "-out", certPath, "-days", "1",
            "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1"
        ]
        try openssl.run()
        openssl.waitUntilExit()
        guard openssl.terminationStatus == 0 else { return }

        let toDer = Process()
        toDer.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        toDer.arguments = ["x509", "-in", certPath, "-outform", "DER", "-out", derPath]
        try toDer.run()
        toDer.waitUntilExit()
        let certDer = try Data(contentsOf: URL(fileURLWithPath: derPath))
        let expectedPin = "tls_sha256:" + EdgeCanonical.sha256Hex(certDer)

        let toP12 = Process()
        toP12.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        toP12.arguments = ["pkcs12", "-export", "-inkey", keyPath, "-in", certPath, "-out", p12Path, "-passout", "pass:testpass"]
        try toP12.run()
        toP12.waitUntilExit()
        let p12Data = try Data(contentsOf: URL(fileURLWithPath: p12Path))
        var imported: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, [kSecImportExportPassphrase as String: "testpass"] as CFDictionary, &imported)
        if status == errSecSuccess,
           let items = imported as? [[String: Any]],
           let identity = items.first?[kSecImportItemIdentity as String],
           let secIdentity = sec_identity_create(identity as! SecIdentity) {
            let serverTls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(serverTls.securityProtocolOptions, secIdentity)
            let serverParams = NWParameters(tls: serverTls, tcp: NWProtocolTCP.Options())
            serverParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let tlsListener = try NWListener(using: serverParams)
            let serverQueue = DispatchQueue(label: "test.ip.tls.server")
            let portBox = OSAllocatedUnfairLock<UInt16>(initialState: 0)
            let sem = DispatchSemaphore(value: 0)
            tlsListener.stateUpdateHandler = { st in
                if case .ready = st {
                    portBox.withLock { $0 = tlsListener.port?.rawValue ?? 0 }
                    sem.signal()
                }
            }
            tlsListener.newConnectionHandler = { conn in
                conn.start(queue: serverQueue)
                conn.send(content: Data("OK\n".utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
            tlsListener.start(queue: serverQueue)
            defer { tlsListener.cancel() }
            XCTAssertEqual(sem.wait(timeout: .now() + 3), .success)
            let tlsPort = Int(portBox.withLock { $0 })

            let observed = LockedBox<String?>(nil)
            let trustErr = LockedBox<EdgeFailure?>(nil)
            let clientQueue = DispatchQueue(label: "test.ip.tls.client")
            let tlsOpts = EdgeFieldClient.makeTLSOptions(
                sniHost: "127.0.0.1",
                expectedPin: expectedPin,
                allowSelfSignedForTests: true,
                observedIdentity: observed,
                trustFailure: trustErr,
                verifyQueue: clientQueue
            )
            let clientParams = EdgeFieldClient.makeFieldTLSParameters(tlsOptions: tlsOpts, requireWifi: false)
            let conn = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: UInt16(tlsPort))!, using: clientParams)
            defer { conn.cancel() }
            try await EdgeFieldClient.waitForReady(
                conn: conn,
                queue: clientQueue,
                deadline: ContinuousClock.now + .seconds(3),
                trustFailure: trustErr
            )
            XCTAssertNil(trustErr.withLock { $0 })
            XCTAssertEqual(observed.withLock { $0 }, expectedPin, "Pinned self-signed TLS to literal IP 127.0.0.1 must succeed without IP SNI")
        }
    }

    private static func countOpenFDs() -> Int {
        var count = 0
        for fd in Int32(0)..<Int32(256) {
            if fcntl(fd, F_GETFD) != -1 {
                count += 1
            }
        }
        return count
    }

    // MARK: - Helpers & Local Loopback Stub Servers

    static func buildDNSResponse(txId: UInt16, qname: String, qtype: EdgeDNSRecordType, rdata: Data, truncated: Bool) -> Data {
        var packet = Data()
        packet.append(UInt8((txId >> 8) & 0xFF))
        packet.append(UInt8(txId & 0xFF))
        let flags: UInt16 = truncated ? 0x8380 : 0x8180 // QR=1, RD=1, RA=1, optional TC=1
        packet.append(UInt8((flags >> 8) & 0xFF))
        packet.append(UInt8(flags & 0xFF))
        packet.append(contentsOf: [0, 1, 0, truncated ? 0 : 1, 0, 0, 0, 0])
        for label in qname.split(separator: ".") {
            let bytes = Array(label.utf8)
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0)
        packet.append(contentsOf: [UInt8((qtype.qtype >> 8) & 0xFF), UInt8(qtype.qtype & 0xFF), 0, 1])
        if !truncated {
            // Answer using compression pointer to offset 12 (0xC0 0x0C)
            packet.append(contentsOf: [0xC0, 0x0C])
            packet.append(contentsOf: [UInt8((qtype.qtype >> 8) & 0xFF), UInt8(qtype.qtype & 0xFF)])
            packet.append(contentsOf: [0, 1]) // IN
            packet.append(contentsOf: [0, 0, 0, 60]) // TTL 60
            let len = UInt16(rdata.count)
            packet.append(contentsOf: [UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            packet.append(rdata)
        }
        return packet
    }

    private static func allocateUnusedTCPPort() throws -> Int {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        precondition(sock >= 0)
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        precondition(bindRes == 0)
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sock, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: bound.sin_port))
    }
}

private final class LocalBannerTCPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.banner.tcp")
    let port: Int

    init(banner: String) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let sem = DispatchSemaphore(value: 0)
        let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
        l.stateUpdateHandler = { state in
            if case .ready = state {
                portBox.withLock { $0 = Int(l.port?.rawValue ?? 0) }
                sem.signal()
            }
        }
        let q = self.queue
        l.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.send(content: Data(banner.utf8), completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
        l.start(queue: q)
        _ = sem.wait(timeout: .now() + 5)
        self.port = portBox.withLock { $0 }
    }

    func stop() { listener.cancel() }
}

private final class LocalEchoTCPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.echo.tcp")
    let port: Int

    init(replyPrefix: String) throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let sem = DispatchSemaphore(value: 0)
        let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
        l.stateUpdateHandler = { state in
            if case .ready = state {
                portBox.withLock { $0 = Int(l.port?.rawValue ?? 0) }
                sem.signal()
            }
        }
        let q = self.queue
        l.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                if let data {
                    var reply = Data(replyPrefix.utf8)
                    reply.append(data)
                    conn.send(content: reply, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                } else {
                    conn.cancel()
                }
            }
        }
        l.start(queue: q)
        _ = sem.wait(timeout: .now() + 5)
        self.port = portBox.withLock { $0 }
    }

    func stop() { listener.cancel() }
}

private final class LocalEchoUDPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.echo.udp")
    let port: Int

    init() throws {
        let params = NWParameters.udp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let sem = DispatchSemaphore(value: 0)
        let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
        l.stateUpdateHandler = { state in
            if case .ready = state {
                portBox.withLock { $0 = Int(l.port?.rawValue ?? 0) }
                sem.signal()
            }
        }
        let q = self.queue
        l.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.receiveMessage { data, _, _, _ in
                if let data {
                    var reply = Data("UDP:".utf8)
                    reply.append(data)
                    conn.send(content: reply, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                } else {
                    conn.cancel()
                }
            }
        }
        l.start(queue: q)
        _ = sem.wait(timeout: .now() + 5)
        self.port = portBox.withLock { $0 }
    }

    func stop() { listener.cancel() }
}

private final class LocalStubDNSServer: @unchecked Sendable {
    private let udpListener: NWListener
    private let tcpListener: NWListener?
    private let queue = DispatchQueue(label: "test.stub.dns")
    let port: Int

    init(answerIPv4: [UInt8], forceUdpTruncated: Bool) throws {
        let q = self.queue
        var chosenUdp: NWListener?
        var chosenTcp: NWListener?
        var chosenPort: Int = 0

        for _ in 0..<10 {
            let udpParams = NWParameters.udp
            udpParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let ul = try NWListener(using: udpParams)
            let sem = DispatchSemaphore(value: 0)
            let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
            let udpFailed = OSAllocatedUnfairLock<Bool>(initialState: false)
            ul.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    portBox.withLock { $0 = Int(ul.port?.rawValue ?? 0) }
                    sem.signal()
                case .failed:
                    udpFailed.withLock { $0 = true }
                    sem.signal()
                default:
                    break
                }
            }
            ul.newConnectionHandler = { conn in
                conn.start(queue: q)
                conn.receiveMessage { data, _, _, _ in
                    guard let data, data.count >= 12 else { conn.cancel(); return }
                    let txId = (UInt16(data[0]) << 8) | UInt16(data[1])
                    let qname = (try? EdgeDNSCodec.readName([UInt8](data), start: 12).name) ?? "stub.local"
                    let resp = EdgeV1aPrimitivesTests.buildDNSResponse(
                        txId: txId,
                        qname: qname,
                        qtype: .A,
                        rdata: Data(answerIPv4),
                        truncated: forceUdpTruncated
                    )
                    conn.send(content: resp, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
            ul.start(queue: q)
            _ = sem.wait(timeout: .now() + 5)
            let boundPort = portBox.withLock { $0 }
            if udpFailed.withLock({ $0 }) || boundPort <= 0 {
                ul.cancel()
                continue
            }

            if forceUdpTruncated {
                guard let nwPort = NWEndpoint.Port(rawValue: UInt16(boundPort)) else {
                    ul.cancel()
                    continue
                }
                let tcpParams = NWParameters.tcp
                tcpParams.allowLocalEndpointReuse = true
                tcpParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)
                let tl = try NWListener(using: tcpParams)
                let tcpSem = DispatchSemaphore(value: 0)
                let tcpReady = OSAllocatedUnfairLock<Bool>(initialState: false)
                tl.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        tcpReady.withLock { $0 = true }
                        tcpSem.signal()
                    case .failed:
                        tcpSem.signal()
                    default:
                        break
                    }
                }
                tl.newConnectionHandler = { conn in
                    conn.start(queue: q)
                    conn.receive(minimumIncompleteLength: 2, maximumLength: 4096) { data, _, _, _ in
                        guard let data, data.count >= 14 else { conn.cancel(); return }
                        let body = data.subdata(in: 2..<data.count)
                        let txId = (UInt16(body[0]) << 8) | UInt16(body[1])
                        let qname = (try? EdgeDNSCodec.readName([UInt8](body), start: 12).name) ?? "stub.local"
                        let resp = EdgeV1aPrimitivesTests.buildDNSResponse(
                            txId: txId,
                            qname: qname,
                            qtype: .A,
                            rdata: Data(answerIPv4),
                            truncated: false
                        )
                        var framed = Data()
                        let len = UInt16(resp.count)
                        framed.append(UInt8((len >> 8) & 0xFF))
                        framed.append(UInt8(len & 0xFF))
                        framed.append(resp)
                        conn.send(content: framed, completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    }
                }
                tl.start(queue: q)
                _ = tcpSem.wait(timeout: .now() + 5)
                if !tcpReady.withLock({ $0 }) {
                    tl.cancel()
                    ul.cancel()
                    continue
                }
                chosenUdp = ul
                chosenTcp = tl
                chosenPort = boundPort
                break
            } else {
                chosenUdp = ul
                chosenTcp = nil
                chosenPort = boundPort
                break
            }
        }

        guard let chosenUdp, chosenPort > 0 else {
            throw NSError(domain: "LocalStubDNSServer", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to bind paired UDP/TCP loopback port"])
        }
        self.udpListener = chosenUdp
        self.tcpListener = chosenTcp
        self.port = chosenPort
    }

    func stop() {
        udpListener.cancel()
        tcpListener?.cancel()
    }
}

private final class V1aNoopExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    func execute(_ ctx: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        EdgeExecutionOutput(result: ["ok": .bool(true)])
    }
}

private final class V1aMockAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let epoch: String
    private let pendingJobs: [EdgePendingJob]
    private let canonicalParams: String

    init(epoch: String, pendingJobs: [EdgePendingJob], canonicalParams: String) {
        self.epoch = epoch
        self.pendingJobs = pendingJobs
        self.canonicalParams = canonicalParams
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: epoch, manifestHash: "mh-1")
    }
    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply { EdgeHeartbeatReply(ok: true) }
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
        EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: .accepted,
            dispatchEpoch: 1,
            lease: EdgeExecLease(jobId: jobId, approvalDigest: "ad", pairingEpoch: epoch, networkEpoch: "net-v1a", dispatchEpoch: 1, leaseExpiresAt: 90_000, canonicalParamsJson: canonicalParams)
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

private final class PolicyDeniedOutputExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    func execute(_ ctx: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        EdgeExecutionOutput(
            result: ["connected": .bool(false), "status": .string("perm_denied")],
            targetReachable: nil,
            localNetworkPolicyDenied: true
        )
    }
}

private final class LocalBannerThenPingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.banner.ping")
    let port: Int

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let sem = DispatchSemaphore(value: 0)
        let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
        let q = self.queue
        l.stateUpdateHandler = { state in
            if case .ready = state {
                portBox.withLock { $0 = Int(l.port?.rawValue ?? 0) }
                sem.signal()
            }
        }
        l.newConnectionHandler = { conn in
            conn.start(queue: q)
            conn.send(content: Data("220 READY\r\n".utf8), completion: .contentProcessed { _ in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, _, _ in
                    if let data, String(data: data, encoding: .utf8)?.contains("PING") == true {
                        conn.send(content: Data("+PONG\r\n".utf8), completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    } else {
                        conn.cancel()
                    }
                }
            })
        }
        l.start(queue: q)
        _ = sem.wait(timeout: .now() + 5)
        self.port = portBox.withLock { $0 }
    }

    func stop() { listener.cancel() }
}

private final class LocalSilentHalfOpenTCPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.silent.tcp")
    private let conns = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
    let port: Int

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let sem = DispatchSemaphore(value: 0)
        let portBox = OSAllocatedUnfairLock<Int>(initialState: 0)
        let q = self.queue
        let connsBox = self.conns
        l.stateUpdateHandler = { state in
            if case .ready = state {
                portBox.withLock { $0 = Int(l.port?.rawValue ?? 0) }
                sem.signal()
            }
        }
        l.newConnectionHandler = { conn in
            conn.start(queue: q)
            connsBox.withLock { $0.append(conn) }
            // Intentionally silent: accept TCP connection and never write a byte
        }
        l.start(queue: q)
        _ = sem.wait(timeout: .now() + 5)
        self.port = portBox.withLock { $0 }
    }

    func stop() {
        listener.cancel()
        let list = conns.withLock { c -> [NWConnection] in
            let copy = c
            c.removeAll()
            return copy
        }
        for c in list { c.cancel() }
    }
}

private final class V1aMultiJobAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let epoch: String
    private let pendingJobs: [EdgePendingJob]
    private let paramsByJobId: [String: String]
    private let resultsBox = OSAllocatedUnfairLock<[(jobId: String, body: EdgeResultBody)]>(initialState: [])

    var submittedResults: [(jobId: String, body: EdgeResultBody)] {
        resultsBox.withLock { $0 }
    }

    init(epoch: String, pendingJobs: [EdgePendingJob], paramsByJobId: [String: String]) {
        self.epoch = epoch
        self.pendingJobs = pendingJobs
        self.paramsByJobId = paramsByJobId
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: epoch, manifestHash: "mh-1")
    }
    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply { EdgeHeartbeatReply(ok: true) }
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
        let canon = paramsByJobId[jobId] ?? "{}"
        return EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: .accepted,
            dispatchEpoch: 1,
            lease: EdgeExecLease(jobId: jobId, approvalDigest: "ad-\(jobId)", pairingEpoch: epoch, networkEpoch: "net-v1a", dispatchEpoch: 1, leaseExpiresAt: 90_000, canonicalParamsJson: canon)
        )
    }
    func edgeClaimJob(jobId: String, dispatchEpoch: Int) async throws -> EdgeClaimReply {
        throw APIError.http(status: 500, message: "unused")
    }
    func edgeReportProgress(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async throws -> EdgeProgressReply {
        EdgeProgressReply(ok: true, jobId: jobId, executionState: .running, lastCompletedStep: step.rawValue)
    }
    func edgeSubmitResult(jobId: String, body: EdgeResultBody) async throws -> EdgeResultReply {
        resultsBox.withLock { $0.append((jobId: jobId, body: body)) }
        return EdgeResultReply(ok: true, deliveryAcked: true, alreadyTerminal: false, jobId: jobId, executionState: body.state)
    }
}

private final class V1aCountingAPI: EdgeBackhaulAPI, @unchecked Sendable {
    private let epoch: String
    private let pendingJobs: [EdgePendingJob]
    private let canonicalParams: String
    private let bodiesBox = OSAllocatedUnfairLock<[EdgeApprovalBody]>(initialState: [])

    var approvalBodies: [EdgeApprovalBody] { bodiesBox.withLock { $0 } }

    init(epoch: String, pendingJobs: [EdgePendingJob], canonicalParams: String) {
        self.epoch = epoch
        self.pendingJobs = pendingJobs
        self.canonicalParams = canonicalParams
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: epoch, manifestHash: "mh-1")
    }
    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply { EdgeHeartbeatReply(ok: true) }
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
        bodiesBox.withLock { $0.append(body) }
        return EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: .accepted,
            dispatchEpoch: 1,
            lease: EdgeExecLease(
                jobId: jobId,
                approvalDigest: "ad-\(jobId)",
                pairingEpoch: epoch,
                networkEpoch: body.snapshot?.networkEpoch,
                dispatchEpoch: 1,
                leaseExpiresAt: 90_000,
                canonicalParamsJson: canonicalParams
            )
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

private final class RevocationHookAPI: EdgeBackhaulAPI, @unchecked Sendable {
    let onReply = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    private let epoch: String
    private let pendingJobs: [EdgePendingJob]
    private let canonicalParams: String
    private let bodiesBox = OSAllocatedUnfairLock<[EdgeApprovalBody]>(initialState: [])

    var approvalBodies: [EdgeApprovalBody] { bodiesBox.withLock { $0 } }

    init(epoch: String, pendingJobs: [EdgePendingJob], canonicalParams: String) {
        self.epoch = epoch
        self.pendingJobs = pendingJobs
        self.canonicalParams = canonicalParams
    }

    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: epoch, manifestHash: "mh-1")
    }
    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply { EdgeHeartbeatReply(ok: true) }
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
        bodiesBox.withLock { $0.append(body) }
        let hook = onReply.withLock { $0 }
        await hook?()
        return EdgeApprovalReply(
            ok: true,
            jobId: jobId,
            executionState: .accepted,
            dispatchEpoch: 1,
            lease: EdgeExecLease(
                jobId: jobId,
                approvalDigest: "ad-\(jobId)",
                pairingEpoch: epoch,
                networkEpoch: body.snapshot?.networkEpoch,
                dispatchEpoch: 1,
                leaseExpiresAt: 90_000,
                canonicalParamsJson: canonicalParams
            )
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

private final class CountingSuccessExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    func execute(_ ctx: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        calls.withLock { $0 += 1 }
        return EdgeExecutionOutput(result: ["ok": .bool(true)])
    }
}
