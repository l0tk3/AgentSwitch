import Foundation
import Network
import XCTest
@testable import AgentSwitchKit

/// Comprehensive regression suite for `#8485`, `#8517`, `#8533`, `#8535`, `#8536`, `#8537`, `#8538`:
/// - Non-PII iOS Personal Hotspot (`bridge*`) interface scanning & 5G + offline `en0` private LAN preservation.
/// - Zero-broadcast/no-callback topology & `networkEpoch` rotation.
/// - Explicit `NWParameters` binding (`requiredLocalEndpoint` + prohibited `.cellular`, never `.wifi` on hotspot, fail-closed).
/// - `mobile.net.tcp_batch` hotspot private (<=256), public cellular (<=32 with switch ON), mixed private+public blocking,
///   VPN lockdown & VPN-only upstream refusal, and `publicEgressEpoch` mid-flight cancellation + OFF->ON non-revival + private isolation.
/// - `mobile.net.dns` filtered system DNS fallback without Wi-Fi (blocks loopback/metadata/CGNAT/Fake-IP/VPN DNS).
/// - Pure hotspot literal-IP DNS skip on `http`/`diag`/`tcp`/`udp` + own gateway & directed broadcast blocking.
/// - `edge_tunnel` pure hotspot `lan_only`/`lan_and_public`, VPN-only refusal, and zero-grace lock/bg/hotspot-off revocations.
/// - Copy alignment (`edge_wifi_unavailable` -> `"无局域网"` while keeping wire code unchanged).
final class EdgeHotspotCellularTests: XCTestCase {
    private let sampleWifi = EdgeWifiInterfaceInfo(
        available: true,
        interfaceName: "en0",
        ipv4: "192.168.31.42",
        prefixLength: 24,
        cidr: "192.168.31.0/24",
        ipv6: ["fd00:0000:0000:0000:0000:0000:0000:0042"],
        gateway: "192.168.31.1",
        dnsServers: ["192.168.31.1"],
        vpnActive: false,
        vpnLockdown: false
    )

    private let sampleHotspot = EdgeHotspotInterfaceInfo(
        available: true,
        interfaceName: "bridge100",
        ipv4: "172.20.10.1",
        prefixLength: 28,
        cidr: "172.20.10.0/28",
        ipv6: ["fd00:2020:0000:0000:0000:0000:0000:0001"]
    )

    private func makePathSnapshot(
        status: String = "satisfied",
        interfaceTypes: [String] = ["cellular", "hotspot"],
        wifi: EdgeWifiInterfaceInfo? = nil,
        hotspot: EdgeHotspotInterfaceInfo? = nil,
        vpnLockdown: Bool = false,
        networkEpoch: String? = "net-hs-1"
    ) -> EdgeNetworkPathSnapshot {
        EdgeNetworkPathSnapshot(
            status: status,
            interfaceTypes: interfaceTypes,
            isExpensive: true,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: true,
            networkEpoch: networkEpoch,
            observedAtMs: 50_000,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            wifi: wifi,
            hotspot: hotspot,
            vpnLockdown: vpnLockdown
        )
    }

    // MARK: - 1. Non-PII `bridge*` Hotspot Discovery & 5G Coexisting Offline `en0`

    func testHotspotBridgeDiscoveryRejectsVpnFakeIpCgnatInvalidPrefixAndPreservesOfflineEn0() async throws {
        // 1) All non-bridge, VPN, down, point-to-point, Fake-IP, CGNAT, link-local, public, and /31+/32 interfaces rejected
        let rejectedRecords: [EdgeRawInterfaceRecord] = [
            EdgeRawInterfaceRecord(name: "utun4", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "10.8.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "tun0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "10.9.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "wg0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "10.66.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "ppp0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "10.0.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "ipsec0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "10.1.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "lo0", isUp: true, isRunning: true, isLoopback: true, isPointToPoint: false, family: 4, address: "127.0.0.1", prefixLength: 8),
            EdgeRawInterfaceRecord(name: "pdp_ip0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "10.20.30.40", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "192.168.31.42", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "bridge100", isUp: false, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.10.1", prefixLength: 28),
            EdgeRawInterfaceRecord(name: "bridge101", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "172.20.10.1", prefixLength: 28),
            EdgeRawInterfaceRecord(name: "bridge102", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "198.18.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "bridge103", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "100.64.0.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "bridge104", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "169.254.1.1", prefixLength: 16),
            EdgeRawInterfaceRecord(name: "bridge105", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "8.8.8.8", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "bridge106", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.10.1", prefixLength: 31),
            EdgeRawInterfaceRecord(name: "bridge107", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.10.1", prefixLength: 32),
            EdgeRawInterfaceRecord(name: "bridge108", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 6, address: "fe80::1%bridge108", prefixLength: 64),
            EdgeRawInterfaceRecord(name: "bridge109", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 6, address: "fd00:0ec2::254", prefixLength: 64),
        ]
        XCTAssertNil(EdgeSSRF.extractHotspotInterfaceInfo(from: rejectedRecords))

        // 2) Active `bridge100` preferred over `bridge101` with strictly non-PII JSON
        let validRecords: [EdgeRawInterfaceRecord] = [
            EdgeRawInterfaceRecord(name: "bridge101", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.11.1", prefixLength: 28),
            EdgeRawInterfaceRecord(name: "bridge100", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.10.1", prefixLength: 28),
            EdgeRawInterfaceRecord(name: "bridge100", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 6, address: "fe80::1%bridge100", prefixLength: 64),
            EdgeRawInterfaceRecord(name: "bridge100", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 6, address: "fd00:2020::1%bridge100", prefixLength: 64),
        ]
        let hs = try XCTUnwrap(EdgeSSRF.extractHotspotInterfaceInfo(from: validRecords))
        XCTAssertTrue(hs.available)
        XCTAssertEqual(hs.interfaceName, "bridge100")
        XCTAssertEqual(hs.ipv4, "172.20.10.1")
        XCTAssertEqual(hs.prefixLength, 28)
        XCTAssertEqual(hs.cidr, "172.20.10.0/28")
        XCTAssertEqual(hs.ipv6, ["fd00:2020:0000:0000:0000:0000:0000:0001"])

        let hsObj = try XCTUnwrap(hs.jsonValue.objectValue)
        XCTAssertEqual(Set(hsObj.keys), ["available", "interfaceName", "ipv4", "prefixLength", "cidr", "ipv6"])

        // 3) 5G default route (`hasWifiPath: false`) preserves active private `en0` but rejects non-`en0`, public, Fake-IP, CGNAT, and /31+/32
        let offlineEn0Records: [EdgeRawInterfaceRecord] = [
            EdgeRawInterfaceRecord(name: "pdp_ip0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "100.64.5.10", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "192.168.50.12", prefixLength: 24),
        ]
        let preservedEn0 = try XCTUnwrap(EdgeSSRF.extractWifiInterfaceInfo(from: offlineEn0Records, hasWifiPath: false, hasOtherInterface: false))
        XCTAssertEqual(preservedEn0.interfaceName, "en0")
        XCTAssertEqual(preservedEn0.ipv4, "192.168.50.12")
        XCTAssertEqual(preservedEn0.cidr, "192.168.50.0/24")

        let badCoexist: [EdgeRawInterfaceRecord] = [
            EdgeRawInterfaceRecord(name: "en1", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "192.168.50.12", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "1.1.1.1", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "100.64.1.2", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "198.18.0.5", prefixLength: 15),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "192.168.50.12", prefixLength: 32),
        ]
        XCTAssertNil(EdgeSSRF.extractWifiInterfaceInfo(from: badCoexist, hasWifiPath: false, hasOtherInterface: false))

        // 4) `mobile.net.path` surfaces `hotspot` without PII
        let snap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: hs)
        let exec = DefaultEdgeCapabilityExecutor(pathProvider: { snap })
        let pathOut = try await exec.execute(
            EdgeExecutionContext(
                jobId: "path-hs",
                capabilityId: EdgeMobileCapabilities.pathId,
                targetOrigin: nil,
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: false,
                params: [:],
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        let pathHs = try XCTUnwrap(pathOut.result["hotspot"]?.objectValue)
        XCTAssertEqual(pathHs["cidr"], .string("172.20.10.0/28"))
        XCTAssertEqual(pathHs["interfaceName"], .string("bridge100"))
        XCTAssertNil(pathHs["ssid"])
        XCTAssertNil(pathHs["mac"])
    }

    // MARK: - 2. Zero-Callback Topology & `networkEpoch` Rotation

    func testTopologyTrackerRotatesEpochOnHotspotStartDriftStopAndOfflineEn0WithoutPathCallback() {
        var tracker = EdgeNetworkTopologyTracker()
        var seq = 0
        func nextEpoch() -> String {
            seq += 1
            return "net-ep-\(seq)"
        }

        // Initial 5G cellular path
        let s1 = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["cellular"],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: true,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: true,
            wifi: nil,
            hotspot: nil,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 1_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s1.networkEpoch, "net-ep-1")
        XCTAssertNil(s1.hotspot)

        // Unchanged poll -> nil (no spurious epoch churn)
        XCTAssertNil(tracker.pollLocalInterfaces(
            wifi: nil,
            hotspot: nil,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 2_000,
            makeEpoch: nextEpoch
        ))

        // Hotspot turns ON without any NWPathMonitor callback -> rotates epoch immediately
        let s2 = tracker.pollLocalInterfaces(
            wifi: nil,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 3_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s2?.networkEpoch, "net-ep-2")
        XCTAssertEqual(s2?.hotspot?.cidr, "172.20.10.0/28")
        XCTAssertTrue(s2?.interfaceTypes.contains("hotspot") == true)

        // Hotspot subnet drifts -> rotates epoch immediately
        let driftedHs = EdgeHotspotInterfaceInfo(available: true, interfaceName: "bridge100", ipv4: "172.20.10.17", prefixLength: 28, cidr: "172.20.10.16/28")
        let s3 = tracker.pollLocalInterfaces(
            wifi: nil,
            hotspot: driftedHs,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 4_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s3?.networkEpoch, "net-ep-3")
        XCTAssertEqual(s3?.hotspot?.cidr, "172.20.10.16/28")

        // Hotspot turns OFF without callback -> immediately clears hotspot & rotates epoch (zero throttle lag)
        let s4 = tracker.pollLocalInterfaces(
            wifi: nil,
            hotspot: nil,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 5_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s4?.networkEpoch, "net-ep-4")
        XCTAssertNil(s4?.hotspot)
        XCTAssertFalse(s4?.interfaceTypes.contains("hotspot") == true)

        // Offline field Wi-Fi `en0` attaches under 5G without default-path callback -> rotates epoch & preserves `en0`
        let s5 = tracker.pollLocalInterfaces(
            wifi: sampleWifi,
            hotspot: nil,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 6_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s5?.networkEpoch, "net-ep-5")
        XCTAssertEqual(s5?.wifi?.cidr, "192.168.31.0/24")
        XCTAssertTrue(s5?.interfaceTypes.contains("wifi") == true)
    }

    // MARK: - 3. Explicit `NWParameters` Interface Binding & Fail-Closed Hotspot

    func testFieldParametersBindHotspotLocalEndpointProhibitCellularAndNeverForceWifi() throws {
        let hsTcp = try EdgeFieldClient.makeFieldTCPParameters(binding: .hotspot(localIp: "172.20.10.1"))
        let hsTls = try EdgeFieldClient.makeFieldTLSParameters(tlsOptions: NWProtocolTLS.Options(), binding: .hotspot(localIp: "172.20.10.1"))
        let hsUdp = try EdgeFieldClient.makeFieldUDPParameters(binding: .hotspot(localIp: "172.20.10.1"))
        let expectedV4 = NWEndpoint.hostPort(host: .ipv4(try XCTUnwrap(IPv4Address("172.20.10.1"))), port: .any)

        for params in [hsTcp, hsTls, hsUdp] {
            XCTAssertTrue(params.preferNoProxies)
            XCTAssertFalse(params.includePeerToPeer)
            XCTAssertEqual(params.requiredLocalEndpoint, expectedV4)
            XCTAssertEqual(params.prohibitedInterfaceTypes, [.cellular])
            XCTAssertNotEqual(params.requiredInterfaceType, .wifi, "hotspot MUST NOT force .wifi")
            XCTAssertEqual(params.requiredInterfaceType, .other)
        }

        // Invalid hotspot local endpoints MUST fail closed (never fall back to unbound default/cellular)
        for bad in ["", "not-an-ip", "172.20.10.1%bridge100", "::ffff:172.20.10.1", "0177.0.0.1"] {
            XCTAssertThrowsError(try EdgeFieldClient.makeFieldTCPParameters(binding: .hotspot(localIp: bad))) { err in
                XCTAssertEqual((err as? EdgeFailure)?.code, .edgeWifiUnavailable)
            }
            XCTAssertThrowsError(try EdgeFieldClient.makeFieldUDPParameters(binding: .hotspot(localIp: bad))) { err in
                XCTAssertEqual((err as? EdgeFailure)?.code, .edgeWifiUnavailable)
            }
        }

        // Wi-Fi binding sets `.wifi`, prohibits `.cellular`, and binds `en0` local IP when provided
        let wifiTcp = try EdgeFieldClient.makeFieldTCPParameters(binding: .wifi(localIp: "192.168.31.42"))
        XCTAssertEqual(wifiTcp.requiredInterfaceType, .wifi)
        XCTAssertEqual(wifiTcp.prohibitedInterfaceTypes, [.cellular])
        XCTAssertEqual(
            wifiTcp.requiredLocalEndpoint,
            NWEndpoint.hostPort(host: .ipv4(try XCTUnwrap(IPv4Address("192.168.31.42"))), port: .any)
        )

        // Default route leaves local endpoint & prohibited types unset
        let pubTcp = try EdgeFieldClient.makeFieldTCPParameters(binding: .defaultRoute)
        XCTAssertNil(pubTcp.requiredLocalEndpoint)
        XCTAssertNil(pubTcp.prohibitedInterfaceTypes)
        XCTAssertEqual(pubTcp.requiredInterfaceType, .other)
    }

    func testPrivateLanRouteSelectionDispatchesBySubnetAndFailsClosed() throws {
        // Dual Wi-Fi + Hotspot selects matching interface per target subnet
        let wifiPick = try EdgeSSRF.selectPrivateLanBinding(
            targetIp: "192.168.31.10",
            family: 4,
            wifi: sampleWifi,
            hotspot: sampleHotspot
        )
        XCTAssertEqual(wifiPick.kind, .wifi)
        XCTAssertEqual(wifiPick.binding, .wifi(localIp: "192.168.31.42"))

        let hsPick = try EdgeSSRF.selectPrivateLanBinding(
            targetIp: "172.20.10.2",
            family: 4,
            wifi: sampleWifi,
            hotspot: sampleHotspot
        )
        XCTAssertEqual(hsPick.kind, .hotspot)
        XCTAssertEqual(hsPick.binding, .hotspot(localIp: "172.20.10.1"))

        // Pure hotspot: out-of-subnet private fails closed (never routes over cellular)
        XCTAssertThrowsError(try EdgeSSRF.selectPrivateLanBinding(
            targetIp: "192.168.31.10",
            family: 4,
            wifi: nil,
            hotspot: sampleHotspot
        )) { err in
            XCTAssertEqual((err as? EdgeFailure)?.code, .edgeWifiUnavailable)
        }

        // Hotspot IPv6 target on IPv4-only hotspot fails closed (missing IPv6 local endpoint)
        let v4OnlyHs = EdgeHotspotInterfaceInfo(available: true, interfaceName: "bridge100", ipv4: "172.20.10.1", prefixLength: 28, cidr: "172.20.10.0/28", ipv6: [])
        XCTAssertThrowsError(try EdgeSSRF.selectPrivateLanBinding(
            targetIp: "fd00:2020::2",
            family: 6,
            wifi: nil,
            hotspot: v4OnlyHs
        )) { err in
            XCTAssertEqual((err as? EdgeFailure)?.code, .edgeWifiUnavailable)
        }
    }

    // MARK: - 4. Pure Hotspot Literal IP Skips DNS & Blocks Gateway/Broadcast (`#8535 ①`, `#8537 ①`, `#8538 ②`)

    func testPureHotspotLiteralIpSkipsDnsAndBlocksOwnGatewayAndDirectedBroadcast() async throws {
        let dnsCalled = LockedBox(0)
        let neverDns: EdgeSSRFPolicy.LookupAllFn = { _ in
            dnsCalled.withLock { $0 += 1 }
            throw EdgeFailure(.edgeSSRFBlocked, localDetail: "DNS should not be called for literal IP")
        }

        let hsSnap = makePathSnapshot(
            status: "unsatisfied",
            interfaceTypes: ["hotspot"],
            wifi: nil,
            hotspot: sampleHotspot
        )
        let exec = DefaultEdgeCapabilityExecutor(
            pathProvider: { hsSnap },
            lookupAll: neverDns,
            localInterfaceIps: { [] }
        )

        // Own hotspot gateway (172.20.10.1) & directed broadcast (172.20.10.15) & network (172.20.10.0) blocked across http/diag/tcp/udp with ZERO DNS calls
        for blockedIp in ["172.20.10.1", "172.20.10.0", "172.20.10.15"] {
            for cap in [EdgeMobileCapabilities.httpId, EdgeMobileCapabilities.diagId] {
                do {
                    _ = try await exec.execute(
                        EdgeExecutionContext(
                            jobId: "hs-\(cap)-\(blockedIp)",
                            capabilityId: cap,
                            targetOrigin: "http://\(blockedIp):8080",
                            targetIdentity: nil,
                            credentialRef: "none",
                            credentialVersion: "none",
                            allowApprovedPrivate: true,
                            params: cap == EdgeMobileCapabilities.httpId ? ["method": .string("GET"), "path": .string("/")] : [:],
                            timeoutSec: 5,
                            networkEpoch: "net-hs-1"
                        ),
                        onStep: { _ in }
                    )
                    XCTFail("Expected edge_ssrf_blocked for \(cap) -> \(blockedIp)")
                } catch let err as EdgeFailure {
                    XCTAssertEqual(err.code, .edgeSSRFBlocked, "cap=\(cap) ip=\(blockedIp)")
                }
            }
            for cap in [EdgeMobileCapabilities.tcpId, EdgeMobileCapabilities.udpId] {
                let params: [String: EdgeJSONValue] = cap == EdgeMobileCapabilities.udpId
                    ? ["payloadBase64": .string(Data("hi".utf8).base64EncodedString())]
                    : [:]
                do {
                    _ = try await exec.execute(
                        EdgeExecutionContext(
                            jobId: "hs-\(cap)-\(blockedIp)",
                            capabilityId: cap,
                            targetOrigin: "\(blockedIp):8080",
                            targetIdentity: nil,
                            credentialRef: "none",
                            credentialVersion: "none",
                            allowApprovedPrivate: true,
                            params: params,
                            timeoutSec: 5,
                            networkEpoch: "net-hs-1"
                        ),
                        onStep: { _ in }
                    )
                    XCTFail("Expected edge_ssrf_blocked for \(cap) -> \(blockedIp)")
                } catch let err as EdgeFailure {
                    XCTAssertEqual(err.code, .edgeSSRFBlocked, "cap=\(cap) ip=\(blockedIp)")
                }
            }
        }

        // Out-of-subnet private literal IP on pure hotspot -> edge_wifi_unavailable with ZERO DNS calls
        for cap in [EdgeMobileCapabilities.httpId, EdgeMobileCapabilities.diagId] {
            do {
                _ = try await exec.execute(
                    EdgeExecutionContext(
                        jobId: "hs-oos-\(cap)",
                        capabilityId: cap,
                        targetOrigin: "http://192.168.31.10:8080",
                        targetIdentity: nil,
                        credentialRef: "none",
                        credentialVersion: "none",
                        allowApprovedPrivate: true,
                        params: cap == EdgeMobileCapabilities.httpId ? ["method": .string("GET"), "path": .string("/")] : [:],
                        timeoutSec: 5,
                        networkEpoch: "net-hs-1"
                    ),
                    onStep: { _ in }
                )
                XCTFail("Expected edge_wifi_unavailable for out-of-subnet private IP")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeWifiUnavailable)
            }
        }
        XCTAssertEqual(dnsCalled.withLock { $0 }, 0, "literal IPs on pure hotspot must NEVER call system DNS")
    }

    // MARK: - 5. `tcp_batch`: Hotspot, Public Cap <=32, Mixed Blocking, VPN Lockdown & VPN-Only Refusal

    func testTcpBatchHotspotPublicLimitsMixedBlockingAndVpnGuards() async throws {
        let dialedTargets = LockedBox<[(String, Int, EdgeFieldDialBinding)]>([])
        let virtualClient = EdgeFieldClient(testTcpBatchProbeOverride: { target, binding, _ in
            dialedTargets.withLock { $0.append((target.ip, target.port, binding)) }
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 3, bannerBase64: nil, tlsIdentity: nil)
        })

        // 1) Pure hotspot with public switch OFF: dials hotspot peers via `.hotspot(localIp:)`, blocks own gateway/broadcast/out-of-subnet/public
        let hsSnap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: sampleHotspot)
        let hsExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { hsSnap },
            fieldClient: virtualClient,
            forbiddenPorts: { [4713, 4714] },
            localInterfaceIps: { [] },
            publicEgressController: EdgePublicEgressController(enabled: false)
        )
        let hsOut = try await hsExec.execute(
            EdgeExecutionContext(
                jobId: "batch-hs-1",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil,
                targetIdentity: nil,
                credentialRef: "none",
                credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "targets": .array([
                        .object(["ip": .string("172.20.10.2"), "port": .int(22)]),   // allowed hotspot peer
                        .object(["ip": .string("172.20.10.1"), "port": .int(22)]),   // own gateway -> blocked
                        .object(["ip": .string("172.20.10.0"), "port": .int(22)]),   // network -> blocked
                        .object(["ip": .string("172.20.10.15"), "port": .int(22)]),  // broadcast -> blocked
                        .object(["ip": .string("172.20.10.16"), "port": .int(22)]),  // outside /28 -> blocked
                        .object(["ip": .string("1.1.1.1"), "port": .int(443)]),      // public with switch OFF -> blocked
                    ]),
                ],
                timeoutSec: 10,
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(hsOut.result["wifiCidr"], .string("172.20.10.0/28"))
        let hsRows = try XCTUnwrap(hsOut.result["results"]?.arrayValue)
        XCTAssertEqual(hsRows.map { $0.objectValue?["status"]?.stringValue }, ["open", "blocked", "blocked", "blocked", "blocked", "blocked"])
        let hsDials = dialedTargets.withLock { $0 }
        XCTAssertEqual(hsDials.count, 1)
        XCTAssertEqual(hsDials.first?.0, "172.20.10.2")
        XCTAssertEqual(hsDials.first?.2, .hotspot(localIp: "172.20.10.1"))

        // 2) Cellular-only: switch OFF -> edge_wifi_unavailable; switch ON + 33 public -> edge_bad_request; switch ON + private-only -> edge_wifi_unavailable
        dialedTargets.withLock { $0.removeAll() }
        let cellSnap = makePathSnapshot(interfaceTypes: ["cellular"], wifi: nil, hotspot: nil)
        let cellOffExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { cellSnap },
            fieldClient: virtualClient,
            publicEgressController: EdgePublicEgressController(enabled: false)
        )
        do {
            _ = try await cellOffExec.execute(
                EdgeExecutionContext(
                    jobId: "batch-cell-off",
                    capabilityId: EdgeMobileCapabilities.tcpBatchId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["targets": .array([.object(["ip": .string("1.1.1.1"), "port": .int(443)])])],
                    timeoutSec: 10, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_wifi_unavailable on cellular with public switch OFF")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeWifiUnavailable)
        }

        let cellOnExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { cellSnap },
            fieldClient: virtualClient,
            forbiddenPorts: { [4713, 4714] },
            localInterfaceIps: { [] },
            publicEgressController: EdgePublicEgressController(enabled: true)
        )
        let tooManyPublic: [EdgeJSONValue] = (1...33).map { i in .object(["ip": .string("1.1.1.\(i)"), "port": .int(443)]) }
        do {
            _ = try await cellOnExec.execute(
                EdgeExecutionContext(
                    jobId: "batch-cell-33",
                    capabilityId: EdgeMobileCapabilities.tcpBatchId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["targets": .array(tooManyPublic)],
                    timeoutSec: 10, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_bad_request when >32 public targets")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
        XCTAssertTrue(dialedTargets.withLock { $0.isEmpty })

        // Private-only on cellular even with switch ON -> edge_wifi_unavailable
        do {
            _ = try await cellOnExec.execute(
                EdgeExecutionContext(
                    jobId: "batch-cell-priv-only",
                    capabilityId: EdgeMobileCapabilities.tcpBatchId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["targets": .array([.object(["ip": .string("192.168.1.10"), "port": .int(22)])])],
                    timeoutSec: 10, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_wifi_unavailable for private-only batch on cellular")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeWifiUnavailable)
        }

        // Mixed public + private + forbidden on cellular with switch ON -> ONLY valid public dials; all private/forbidden blocked
        let mixedOut = try await cellOnExec.execute(
            EdgeExecutionContext(
                jobId: "batch-cell-mixed",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "targets": .array([
                        .object(["ip": .string("1.1.1.1"), "port": .int(443)]),
                        .object(["ip": .string("192.168.1.10"), "port": .int(22)]),
                        .object(["ip": .string("127.0.0.1"), "port": .int(80)]),
                        .object(["ip": .string("169.254.169.254"), "port": .int(80)]),
                        .object(["ip": .string("100.64.0.1"), "port": .int(80)]),
                        .object(["ip": .string("198.18.0.2"), "port": .int(80)]),
                        .object(["ip": .string("240.0.0.1"), "port": .int(80)]),
                        .object(["ip": .string("1.1.1.1"), "port": .int(4714)]),
                    ]),
                ],
                timeoutSec: 10, networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(mixedOut.result["wifiCidr"], .string("public"))
        let mixedRows = try XCTUnwrap(mixedOut.result["results"]?.arrayValue)
        XCTAssertEqual(
            mixedRows.map { $0.objectValue?["status"]?.stringValue },
            ["open", "blocked", "blocked", "blocked", "blocked", "blocked", "blocked", "blocked"]
        )
        XCTAssertEqual(dialedTargets.withLock { $0.map(\.0) }, ["1.1.1.1"])

        // 3) VPN lockdown + active hotspot + switch ON -> public 1.1.1.1 MUST be refused with edge_vpn_lockdown (#8535 ④, #8536 ②)
        dialedTargets.withLock { $0.removeAll() }
        let lockdownHsSnap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: sampleHotspot, vpnLockdown: true)
        let lockdownExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { lockdownHsSnap },
            fieldClient: virtualClient,
            publicEgressController: EdgePublicEgressController(enabled: true)
        )
        do {
            _ = try await lockdownExec.execute(
                EdgeExecutionContext(
                    jobId: "batch-lockdown-pub",
                    capabilityId: EdgeMobileCapabilities.tcpBatchId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["targets": .array([.object(["ip": .string("1.1.1.1"), "port": .int(443)])])],
                    timeoutSec: 10, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_vpn_lockdown when VPN lockdown is active even with hotspot")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeVpnLockdown)
        }
        XCTAssertTrue(dialedTargets.withLock { $0.isEmpty })

        // 4) VPN-only upstream + hotspot + switch ON -> public 1.1.1.1 MUST be refused with edge_vpn_lockdown (#8535 ②, #8537 ②)
        let vpnOnlyHsSnap = makePathSnapshot(interfaceTypes: ["other", "hotspot"], wifi: nil, hotspot: sampleHotspot)
        let vpnOnlyExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { vpnOnlyHsSnap },
            fieldClient: virtualClient,
            publicEgressController: EdgePublicEgressController(enabled: true)
        )
        do {
            _ = try await vpnOnlyExec.execute(
                EdgeExecutionContext(
                    jobId: "batch-vpnonly-pub",
                    capabilityId: EdgeMobileCapabilities.tcpBatchId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["targets": .array([.object(["ip": .string("1.1.1.1"), "port": .int(443)])])],
                    timeoutSec: 10, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_vpn_lockdown when upstream is VPN-only")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeVpnLockdown)
        }
        XCTAssertTrue(dialedTargets.withLock { $0.isEmpty })
    }

    // MARK: - 6. Public `tcp_batch` `publicEgressEpoch` Mid-Flight Cancel, OFF->ON Non-Revival & Private Isolation (`#8536 ①`, `#8538 ①`)

    func testTcpBatchPublicEgressEpochBlocksQueuedOnOffAndOffToOnWithoutHurtingPrivateLan() async throws {
        // Case A: concurrency=1, flip OFF -> ON after first public dial -> second public target MUST NOT dial!
        let ctrlA = EdgePublicEgressController(enabled: true)
        let dialsA = LockedBox<[String]>([])
        let clientA = EdgeFieldClient(testTcpBatchProbeOverride: { target, _, _ in
            dialsA.withLock { $0.append(target.ip) }
            if target.ip == "1.1.1.1" {
                // Simulate user toggling OFF then back ON before the queued 2nd public target runs
                ctrlA.setEnabled(false)
                ctrlA.setEnabled(true)
            }
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 5, bannerBase64: nil, tlsIdentity: nil)
        })
        let cellSnap = makePathSnapshot(interfaceTypes: ["cellular"], wifi: nil, hotspot: nil)
        let execA = DefaultEdgeCapabilityExecutor(
            pathProvider: { cellSnap },
            fieldClient: clientA,
            publicEgressController: ctrlA
        )
        let resA = try await execA.execute(
            EdgeExecutionContext(
                jobId: "batch-epoch-off-on",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "concurrency": .int(1),
                    "targets": .array([
                        .object(["ip": .string("1.1.1.1"), "port": .int(443)]),
                        .object(["ip": .string("8.8.8.8"), "port": .int(443)]),
                    ]),
                ],
                timeoutSec: 10, networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(dialsA.withLock { $0 }, ["1.1.1.1"], "OFF->ON must NEVER revive queued public target in prior batch")
        let rowsA = try XCTUnwrap(resA.result["results"]?.arrayValue)
        XCTAssertEqual(rowsA.map { $0.objectValue?["status"]?.stringValue }, ["blocked", "blocked"], "revoked in-flight & queued public targets must both report blocked")

        // Case B: mixed hotspot private + public targets with concurrency=1; flipping OFF after 1st public target
        // blocks 2nd public target while private hotspot target STILL dials and reports open!
        let ctrlB = EdgePublicEgressController(enabled: true)
        let dialsB = LockedBox<[(String, EdgeFieldDialBinding)]>([])
        let clientB = EdgeFieldClient(testTcpBatchProbeOverride: { target, binding, _ in
            dialsB.withLock { $0.append((target.ip, binding)) }
            if target.ip == "1.1.1.1" {
                ctrlB.setEnabled(false)
            }
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 4, bannerBase64: nil, tlsIdentity: nil)
        })
        let hsSnap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: sampleHotspot)
        let execB = DefaultEdgeCapabilityExecutor(
            pathProvider: { hsSnap },
            fieldClient: clientB,
            localInterfaceIps: { [] },
            publicEgressController: ctrlB
        )
        let resB = try await execB.execute(
            EdgeExecutionContext(
                jobId: "batch-epoch-mixed",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "concurrency": .int(1),
                    "targets": .array([
                        .object(["ip": .string("1.1.1.1"), "port": .int(443)]),
                        .object(["ip": .string("8.8.8.8"), "port": .int(443)]),
                        .object(["ip": .string("172.20.10.2"), "port": .int(22)]),
                    ]),
                ],
                timeoutSec: 10, networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        let bDials = dialsB.withLock { $0 }
        XCTAssertEqual(bDials.map(\.0), ["1.1.1.1", "172.20.10.2"])
        XCTAssertEqual(bDials.last?.1, .hotspot(localIp: "172.20.10.1"))
        let rowsB = try XCTUnwrap(resB.result["results"]?.arrayValue)
        XCTAssertEqual(rowsB.map { $0.objectValue?["status"]?.stringValue }, ["blocked", "blocked", "open"])

        // Case C: in-flight public probe cancelled IMMEDIATELY when switch flips OFF mid-dial
        let ctrlC = EdgePublicEgressController(enabled: true)
        let startedExp = expectation(description: "public probe started")
        let cancelledBox = LockedBox(false)
        let clientC = EdgeFieldClient(testTcpBatchProbeOverride: { target, _, _ in
            startedExp.fulfill()
            do {
                try await Task.sleep(for: .seconds(5))
            } catch is CancellationError {
                cancelledBox.withLock { $0 = true }
                throw CancellationError()
            }
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 1, bannerBase64: nil, tlsIdentity: nil)
        })
        let execC = DefaultEdgeCapabilityExecutor(
            pathProvider: { cellSnap },
            fieldClient: clientC,
            publicEgressController: ctrlC
        )
        let runTask = Task {
            try await execC.execute(
                EdgeExecutionContext(
                    jobId: "batch-inflight-cancel",
                    capabilityId: EdgeMobileCapabilities.tcpBatchId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["targets": .array([.object(["ip": .string("1.1.1.1"), "port": .int(443)])])],
                    timeoutSec: 10, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
        }
        await fulfillment(of: [startedExp], timeout: 2.0)
        ctrlC.setEnabled(false)
        let outC = try await runTask.value
        XCTAssertTrue(cancelledBox.withLock { $0 }, "in-flight public probe must cancel immediately on OFF")
        let rowsC = try XCTUnwrap(outC.result["results"]?.arrayValue)
        XCTAssertEqual(rowsC.first?.objectValue?["status"], .string("blocked"))
    }

    // MARK: - 7. System DNS Fallback Filtering & VPN Isolation (`#8517 ③`, `#8535 ③`, `#8537 ④`)

    func testSystemDnsFilteringBlocksForbiddenClassesAndVpnDnsFallback() async throws {
        let filtered = EdgeSSRF.filterSystemDnsServers(
            [
                "127.0.0.1",
                "::1",
                "0.0.0.0",
                "169.254.169.254",
                "169.254.1.10",
                "100.100.100.200",
                "100.64.0.1",
                "198.18.0.2",
                "fe80::1",
                "fd00:0ec2::254",
                "224.0.0.251",
                "172.20.10.1",
                "172.20.10.15",
                "223.5.5.5",
                "8.8.8.8",
                "2001:4860:4860::8888",
            ],
            localIps: ["172.20.10.1"],
            wifi: nil,
            hotspot: sampleHotspot
        )
        XCTAssertEqual(filtered, ["223.5.5.5", "8.8.8.8", "2001:4860:4860:0000:0000:0000:0000:8888"])

        // VPN-only upstream MUST NOT fall back to system DNS or allow explicit public DNS server
        let vpnOnlySnap = makePathSnapshot(interfaceTypes: ["other", "hotspot"], wifi: nil, hotspot: sampleHotspot)
        let vpnOnlyExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { vpnOnlySnap },
            localInterfaceIps: { [] },
            systemDnsServers: { ["223.5.5.5", "10.8.0.1"] }
        )
        do {
            _ = try await vpnOnlyExec.execute(
                EdgeExecutionContext(
                    jobId: "dns-vpnonly-default",
                    capabilityId: EdgeMobileCapabilities.dnsId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["name": .string("example.com")],
                    timeoutSec: 5, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_bad_request when VPN-only upstream has no routable LAN DNS")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }

        // Cellular-only with only forbidden/unroutable VPN private DNS (`10.8.0.1`) in system DNS -> edge_bad_request (never dials VPN DNS)
        let cellOnlySnap = makePathSnapshot(interfaceTypes: ["cellular"], wifi: nil, hotspot: nil)
        let cellVpnDnsExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { cellOnlySnap },
            localInterfaceIps: { [] },
            systemDnsServers: { ["127.0.0.1", "198.18.0.2", "100.64.0.1", "169.254.169.254", "10.8.0.1"] }
        )
        do {
            _ = try await cellVpnDnsExec.execute(
                EdgeExecutionContext(
                    jobId: "dns-cell-vpndns-only",
                    capabilityId: EdgeMobileCapabilities.dnsId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["name": .string("example.com")],
                    timeoutSec: 5, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_bad_request when system DNS contains only forbidden/unroutable VPN private IPs")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }

        // Public `mobile.net.dns` with VPN lockdown active -> edge_vpn_lockdown
        let lockdownSnap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: sampleHotspot, vpnLockdown: true)
        let lockdownDnsExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { lockdownSnap },
            localInterfaceIps: { [] },
            systemDnsServers: { ["223.5.5.5"] }
        )
        do {
            _ = try await lockdownDnsExec.execute(
                EdgeExecutionContext(
                    jobId: "dns-lockdown",
                    capabilityId: EdgeMobileCapabilities.dnsId,
                    targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true,
                    params: ["name": .string("example.com")],
                    timeoutSec: 5, networkEpoch: "net-hs-1"
                ),
                onStep: { _ in }
            )
            XCTFail("Expected edge_vpn_lockdown on default DNS when VPN lockdown is active")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeVpnLockdown)
        }

        // Explicit CGNAT, Fake-IP, own hotspot gateway, or directed broadcast DNS server -> edge_ssrf_blocked
        let hsSnap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: sampleHotspot)
        let hsDnsExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { hsSnap },
            localInterfaceIps: { [] },
            systemDnsServers: { [] }
        )
        for badServer in ["100.64.0.1", "198.18.0.2", "172.20.10.1", "172.20.10.15", "127.0.0.1", "169.254.169.254"] {
            do {
                _ = try await hsDnsExec.execute(
                    EdgeExecutionContext(
                        jobId: "dns-bad-\(badServer)",
                        capabilityId: EdgeMobileCapabilities.dnsId,
                        targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                        allowApprovedPrivate: true,
                        params: ["name": .string("example.com"), "server": .string(badServer)],
                        timeoutSec: 5, networkEpoch: "net-hs-1"
                    ),
                    onStep: { _ in }
                )
                XCTFail("Expected edge_ssrf_blocked for DNS server \(badServer)")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeSSRFBlocked, "server=\(badServer)")
            }
        }
    }

    // MARK: - 8. `edge_tunnel` Pure Hotspot (`lan_only`/`lan_and_public`), ACLs, VPN-Only Refusal & Immediate Revocation

    func testEdgeTunnelPureHotspotModesACLsAndZeroGraceRevocations() async throws {
        // 1) Pure hotspot ACL tests (`lan_only` & `lan_and_public`)
        XCTAssertEqual(EdgeTunnelACL.computeAllowedHotspotSubnet(hotspot: sampleHotspot), "172.20.10.0/28")

        let okLan = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "172.20.10.2", port: 22, hostType: "ipv4"),
            wifi: nil,
            hotspot: sampleHotspot,
            lanKind: .hotspot,
            egressMode: .lanOnly,
            explicitDnsServer: nil,
            localIps: [],
            forbiddenPorts: [4713, 4714]
        )
        XCTAssertEqual(
            okLan,
            .success(EdgeTunnelDialTarget(
                pinnedIp: "172.20.10.2",
                family: 4,
                port: 22,
                requireWifi: false,
                isPublicTarget: false,
                dialBinding: .hotspot(localIp: "172.20.10.1")
            ))
        )

        // Blocked in hotspot `lan_only`: own gateway, network, broadcast, outside /28, other RFC1918, CGNAT, Fake-IP, loopback, metadata, public, forbidden port
        let blockedLanCases: [(String, Int, String)] = [
            ("172.20.10.1", 22, "ipv4"),
            ("172.20.10.0", 22, "ipv4"),
            ("172.20.10.15", 22, "ipv4"),
            ("172.20.10.16", 22, "ipv4"),
            ("192.168.31.10", 22, "ipv4"),
            ("100.64.0.1", 22, "ipv4"),
            ("198.18.0.2", 22, "ipv4"),
            ("127.0.0.1", 22, "ipv4"),
            ("169.254.169.254", 80, "ipv4"),
            ("1.1.1.1", 443, "ipv4"),
            ("172.20.10.2", 4714, "ipv4"),
        ]
        for (h, p, t) in blockedLanCases {
            let res = await EdgeTunnelACL.resolveAndVerifyOpen(
                EdgeTunnelOpenPayload(host: h, port: p, hostType: t),
                wifi: nil,
                hotspot: sampleHotspot,
                lanKind: .hotspot,
                egressMode: .lanOnly,
                explicitDnsServer: nil,
                localIps: [],
                forbiddenPorts: [4713, 4714]
            )
            XCTAssertEqual(res, .failure(.aclDenied), "Expected aclDenied in hotspot lan_only for \(h):\(p)")
        }

        // Hotspot `lan_and_public`: hotspot peer -> `.hotspot(localIp:)`, public -> `.defaultRoute`, own gateway/broadcast/other-private -> `.aclDenied`
        let okPub = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "1.1.1.1", port: 443, hostType: "ipv4"),
            wifi: nil,
            hotspot: sampleHotspot,
            lanKind: .hotspot,
            egressMode: .lanAndPublic,
            explicitDnsServer: nil,
            localIps: [],
            forbiddenPorts: [4713, 4714]
        )
        XCTAssertEqual(
            okPub,
            .success(EdgeTunnelDialTarget(
                pinnedIp: "1.1.1.1",
                family: 4,
                port: 443,
                requireWifi: false,
                isPublicTarget: true,
                dialBinding: .defaultRoute
            ))
        )
        let deniedGwInMixed = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "172.20.10.1", port: 22, hostType: "ipv4"),
            wifi: nil,
            hotspot: sampleHotspot,
            lanKind: .hotspot,
            egressMode: .lanAndPublic,
            explicitDnsServer: nil,
            localIps: [],
            forbiddenPorts: [4713, 4714]
        )
        XCTAssertEqual(deniedGwInMixed, .failure(.aclDenied))

        // Domain in hotspot `lan_only` without explicit hotspot DNS -> `.dnsFailed` (never calls getaddrinfo);
        // Domain in hotspot `lan_and_public` validates every resolved IP (rejects rebinding to own gateway)
        let hsLanOnlyDomainNoDns = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "device.lan", port: 22, hostType: "domain"),
            wifi: nil,
            hotspot: sampleHotspot,
            lanKind: .hotspot,
            egressMode: .lanOnly,
            explicitDnsServer: nil,
            localIps: [],
            forbiddenPorts: [4713, 4714],
            systemDnsResolver: { _ in
                XCTFail("lan_only on hotspot must NEVER invoke system DNS")
                return [EdgeResolvedAddress(address: "172.20.10.2", family: 4)]
            }
        )
        XCTAssertEqual(hsLanOnlyDomainNoDns, .failure(.dnsFailed))

        let hsMixedRebind = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "rebind.example", port: 443, hostType: "domain"),
            wifi: nil,
            hotspot: sampleHotspot,
            lanKind: .hotspot,
            egressMode: .lanAndPublic,
            explicitDnsServer: nil,
            localIps: [],
            forbiddenPorts: [4713, 4714],
            systemDnsResolver: { _ in
                [
                    EdgeResolvedAddress(address: "1.1.1.1", family: 4),
                    EdgeResolvedAddress(address: "172.20.10.1", family: 4), // phone's own hotspot gateway!
                ]
            }
        )
        XCTAssertEqual(hsMixedRebind, .failure(.aclDenied))

        // Public HTTP/Diag/TCP/UDP under VPN lockdown with active hotspot -> edge_vpn_lockdown
        let lockdownSnap = makePathSnapshot(interfaceTypes: ["cellular", "hotspot"], wifi: nil, hotspot: sampleHotspot, vpnLockdown: true)
        let lockdownExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { lockdownSnap },
            localInterfaceIps: { [] }
        )
        for (cap, target, params) in [
            (EdgeMobileCapabilities.httpId, "https://1.1.1.1:443", ["method": EdgeJSONValue.string("GET"), "path": .string("/")]),
            (EdgeMobileCapabilities.diagId, "https://1.1.1.1:443", [:]),
            (EdgeMobileCapabilities.tcpId, "1.1.1.1:443", [:]),
            (EdgeMobileCapabilities.udpId, "1.1.1.1:53", ["payloadBase64": .string(Data("hi".utf8).base64EncodedString())]),
        ] as [(String, String, [String: EdgeJSONValue])] {
            do {
                _ = try await lockdownExec.execute(
                    EdgeExecutionContext(
                        jobId: "lockdown-\(cap)",
                        capabilityId: cap,
                        targetOrigin: target,
                        targetIdentity: nil,
                        credentialRef: "none",
                        credentialVersion: "none",
                        allowApprovedPrivate: true,
                        params: params,
                        timeoutSec: 5,
                        networkEpoch: "net-hs-1"
                    ),
                    onStep: { _ in }
                )
                XCTFail("Expected edge_vpn_lockdown for public \(cap) under VPN lockdown + hotspot")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeVpnLockdown, "cap=\(cap)")
            }
        }

        // 2) Full `EdgeTunnelManager` lifecycle on pure hotspot: manual approval, `lan_and_public`, ZERO background grace, live hotspot-off revocation without callback
        let api = HotspotMockTunnelAPI()
        let dialer = HotspotRecordingDialer()
        let liveHotspotBox = LockedBox<EdgeHotspotInterfaceInfo?>(sampleHotspot)
        let driftNotified = LockedBox(0)
        let monoClock = LockedBox<Int64>(10_000)
        let gateOpen = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)

        let mgr = EdgeTunnelManager(
            deviceId: "dev-hs",
            api: api,
            gate: gateOpen,
            localNetwork: .granted,
            networkEpoch: "net-hs-1",
            wifiInfo: nil,
            hotspotInfo: sampleHotspot,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: dialer,
            localInterfaceIps: { [] },
            liveInterfaceObserver: { (nil, liveHotspotBox.withLock { $0 }) },
            onLiveTopologyDrift: { driftNotified.withLock { $0 += 1 } },
            bootMonoMs: { monoClock.withLock { $0 } },
            wallNowMs: { 1_700_000_000_000 }
        )

        let req1 = EdgeTunnelOpenRequest(
            tunnelId: "t-hs-1",
            deviceId: "dev-hs",
            pairingEpoch: "pe-1",
            networkEpoch: "net-hs-1",
            requesterName: "Mac",
            requesterLabel: "term",
            ttlSec: 300,
            idleTimeoutSec: 120,
            expiresAt: 1_700_000_060_000
        )
        await mgr.handleOpenRequested(req1)
        let pendingSnap = await mgr.currentSnapshot
        XCTAssertEqual(pendingSnap.pendingRequests.count, 1)
        XCTAssertEqual(pendingSnap.pendingModes["t-hs-1"], .lanOnly)
        XCTAssertEqual(pendingSnap.pendingLanKinds["t-hs-1"], .hotspot)
        XCTAssertTrue(pendingSnap.activeTunnels.isEmpty, "must require explicit foreground manual approval")

        // Approve `lan_and_public` on pure hotspot
        try await mgr.approve(tunnelId: "t-hs-1", allowPublicEgress: true, expectedPublicEgressEpoch: 0)
        let activeSnap = await mgr.currentSnapshot
        XCTAssertEqual(activeSnap.activeTunnels.count, 1)
        XCTAssertEqual(activeSnap.activeTunnels.first?.allowedSubnet, "172.20.10.0/28")
        XCTAssertEqual(activeSnap.activeTunnels.first?.egressMode, .lanAndPublic)
        XCTAssertEqual(activeSnap.activeTunnels.first?.lanKind, .hotspot)

        // Turning off hotspot WITHOUT calling `updateNetwork` (no NWPathMonitor callback!) -> `assertFresh()` immediately revokes & notifies drift!
        liveHotspotBox.withLock { $0 = nil }
        monoClock.withLock { $0 += 500 }
        _ = await mgr.assertFresh()
        let afterHotspotDrop = await mgr.currentSnapshot
        XCTAssertTrue(afterHotspotDrop.activeTunnels.isEmpty, "hotspot off must revoke active hotspot tunnel immediately even without NWPathMonitor callback")
        XCTAssertEqual(afterHotspotDrop.lastCloseReason, "wifi_unavailable")
        XCTAssertEqual(driftNotified.withLock { $0 }, 1)

        // Re-enable hotspot and verify ZERO background grace on hotspot tunnel (revokes immediately even if grace deadline supplied!)
        let restoredHotspot = sampleHotspot
        liveHotspotBox.withLock { $0 = restoredHotspot }
        await mgr.updateNetwork(networkEpoch: "net-hs-2", wifiInfo: nil, hotspotInfo: restoredHotspot)
        let req2 = EdgeTunnelOpenRequest(
            tunnelId: "t-hs-2",
            deviceId: "dev-hs",
            pairingEpoch: "pe-1",
            networkEpoch: "net-hs-2",
            requesterName: "Mac",
            requesterLabel: "term",
            ttlSec: 300,
            idleTimeoutSec: 120,
            expiresAt: 1_700_000_060_000
        )
        await mgr.handleOpenRequested(req2)
        try await mgr.approve(tunnelId: "t-hs-2", allowPublicEgress: false)
        let activeCountBeforeBg = await mgr.currentSnapshot.activeTunnels.count
        XCTAssertEqual(activeCountBeforeBg, 1)

        let bgGate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        await mgr.updateGate(bgGate, backgroundGraceDeadlineMonoMs: monoClock.withLock { $0 } + 25_000)
        let afterBg = await mgr.currentSnapshot
        XCTAssertTrue(afterBg.activeTunnels.isEmpty, "hotspot tunnel must revoke immediately on background with ZERO grace")
        XCTAssertEqual(afterBg.lastCloseReason, "app_backgrounded")

        // VPN-only upstream + hotspot: `lan_and_public` opt-in MUST fail closed with `.edgeVpnLockdown`, while `lan_only` still succeeds
        await mgr.updateGate(gateOpen, backgroundGraceDeadlineMonoMs: nil)
        await mgr.updateNetwork(networkEpoch: "net-hs-3", wifiInfo: nil, hotspotInfo: sampleHotspot, vpnOnlyUpstream: true)
        let req3 = EdgeTunnelOpenRequest(
            tunnelId: "t-hs-3",
            deviceId: "dev-hs",
            pairingEpoch: "pe-1",
            networkEpoch: "net-hs-3",
            requesterName: "Mac",
            requesterLabel: "term",
            ttlSec: 300,
            idleTimeoutSec: 120,
            expiresAt: 1_700_000_060_000
        )
        await mgr.handleOpenRequested(req3)
        do {
            try await mgr.approve(tunnelId: "t-hs-3", allowPublicEgress: true, expectedPublicEgressEpoch: 0)
            XCTFail("Expected edge_vpn_lockdown for lan_and_public on VPN-only upstream")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeVpnLockdown)
        }
        // `lan_only` on the same hotspot still succeeds
        try await mgr.approve(tunnelId: "t-hs-3", allowPublicEgress: false)
        let activeLanOnly = await mgr.currentSnapshot.activeTunnels
        XCTAssertEqual(activeLanOnly.count, 1)
        XCTAssertEqual(activeLanOnly.first?.egressMode, .lanOnly)

        // Device lock revokes immediately
        let lockedGate = EdgeExecutionGate(isForeground: true, isDeviceUnlocked: false, isAppUnlocked: true, edgeEnabled: true)
        await mgr.updateGate(lockedGate, backgroundGraceDeadlineMonoMs: nil)
        let lockedTunnels = await mgr.currentSnapshot.activeTunnels
        XCTAssertTrue(lockedTunnels.isEmpty)
    }

    // MARK: - 9. Raw Upstream Provenance Separation (`#8560`, `#8561`, `#8562`) & Banner Revocation

    func testRawUpstreamProvenanceSeparatedFromOfflineEn0AndHotspotAcrossAllPrimitivesAndTunnel() async throws {
        let offlineEn0 = try XCTUnwrap(EdgeSSRF.extractWifiInterfaceInfo(from: [
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false,
                                   family: 4, address: "192.168.50.12", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "utun4", isUp: true, isRunning: true, isLoopback: false,
                                   isPointToPoint: true, family: 4, address: "10.8.0.2", prefixLength: 24),
        ], hasWifiPath: false, hasOtherInterface: true))

        // Case A: VPN-only raw upstream (`["other"]`) + offline `en0` + `hotspot`
        var tracker = EdgeNetworkTopologyTracker()
        let vpnSnap = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["other"],
            hasWifiPath: false,
            hasOtherPath: true,
            isExpensive: false,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: false,
            wifi: offlineEn0,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 1_000,
            makeEpoch: { "net-vpn-offline" }
        )
        XCTAssertEqual(vpnSnap.upstreamInterfaceTypes, ["other"])
        XCTAssertTrue(vpnSnap.interfaceTypes.contains("wifi"))
        XCTAssertTrue(vpnSnap.interfaceTypes.contains("hotspot"))
        XCTAssertTrue(vpnSnap.isVpnOnlyUpstream)
        XCTAssertFalse(vpnSnap.hasVerifiedNonVpnUpstream)

        // Switching raw upstream from `["other"]` to `["wifi", "other"]` with identical offline `en0` MUST rotate epoch
        let upgradedSnap = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["wifi", "other"],
            hasWifiPath: true,
            hasOtherPath: true,
            isExpensive: false,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: false,
            wifi: offlineEn0,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 2_000,
            makeEpoch: { "net-wifi-upgraded" }
        )
        XCTAssertEqual(upgradedSnap.upstreamInterfaceTypes, ["wifi", "other"])
        XCTAssertFalse(upgradedSnap.isVpnOnlyUpstream)
        XCTAssertTrue(upgradedSnap.hasVerifiedNonVpnUpstream)
        XCTAssertNotEqual(upgradedSnap.networkEpoch, vpnSnap.networkEpoch)

        // Under VPN-only upstream + offline `en0` + `hotspot`:
        // 1) Public `tcp_batch` blocked with `.edgeVpnLockdown` (0 virtual dials)
        // 2) Public `http`/`diag`/`tcp`/`udp`/`dns` (explicit public server) blocked with `.edgeVpnLockdown`
        // 3) Default `dns` NEVER invokes `systemDnsServers()`
        // 4) Private offline `en0` AND private hotspot `tcp_batch` remain usable with explicit bindings
        let vpnDials = LockedBox<[EdgeFieldDialBinding]>([])
        let vpnDnsReads = LockedBox<Int>(0)
        let vpnClient = EdgeFieldClient(testTcpBatchProbeOverride: { target, binding, _ in
            vpnDials.withLock { $0.append(binding) }
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 1, bannerBase64: nil, tlsIdentity: nil)
        })
        let vpnExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { vpnSnap },
            fieldClient: vpnClient,
            localInterfaceIps: { [] },
            publicEgressController: EdgePublicEgressController(enabled: true),
            systemDnsServers: {
                vpnDnsReads.withLock { $0 += 1 }
                return ["1.1.1.1"]
            }
        )

        do {
            _ = try await vpnExec.execute(EdgeExecutionContext(
                jobId: "vpn-pub-batch", capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: ["targets": .array([.object(["ip": .string("1.1.1.1"), "port": .int(443)])])],
                networkEpoch: "net-vpn-offline"
            ), onStep: { _ in })
            XCTFail("Expected edge_vpn_lockdown for public tcp_batch")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeVpnLockdown)
        }
        XCTAssertTrue(vpnDials.withLock { $0.isEmpty })

        for (cap, target, params) in [
            (EdgeMobileCapabilities.httpId, "https://1.1.1.1:443", ["method": EdgeJSONValue.string("GET"), "path": .string("/")]),
            (EdgeMobileCapabilities.diagId, "https://1.1.1.1:443", [:]),
            (EdgeMobileCapabilities.tcpId, "1.1.1.1:443", [:]),
            (EdgeMobileCapabilities.udpId, "1.1.1.1:53", ["payloadBase64": .string(Data("hi".utf8).base64EncodedString())]),
            (EdgeMobileCapabilities.dnsId, nil as String?, ["name": .string("example.com"), "server": .string("1.1.1.1")]),
        ] as [(String, String?, [String: EdgeJSONValue])] {
            do {
                _ = try await vpnExec.execute(EdgeExecutionContext(
                    jobId: "vpn-pub-\(cap)", capabilityId: cap,
                    targetOrigin: target, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true, params: params, timeoutSec: 5, networkEpoch: "net-vpn-offline"
                ), onStep: { _ in })
                XCTFail("Expected edge_vpn_lockdown for public \(cap)")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeVpnLockdown, "cap=\(cap)")
            }
        }

        do {
            _ = try await vpnExec.execute(EdgeExecutionContext(
                jobId: "vpn-def-dns", capabilityId: EdgeMobileCapabilities.dnsId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true, params: ["name": .string("example.com")], networkEpoch: "net-vpn-offline"
            ), onStep: { _ in })
            XCTFail("Expected no usable DNS under VPN-only upstream")
        } catch {}
        XCTAssertEqual(vpnDnsReads.withLock { $0 }, 0)

        // Private offline `en0` AND private hotspot probes still dial explicit LAN bindings
        _ = try await vpnExec.execute(EdgeExecutionContext(
            jobId: "vpn-priv-batch", capabilityId: EdgeMobileCapabilities.tcpBatchId,
            targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
            allowApprovedPrivate: true,
            params: ["targets": .array([
                .object(["ip": .string("192.168.50.20"), "port": .int(443)]),
                .object(["ip": .string("172.20.10.2"), "port": .int(22)]),
            ])],
            networkEpoch: "net-vpn-offline"
        ), onStep: { _ in })
        XCTAssertEqual(
            Set(vpnDials.withLock { $0 }.map { "\($0)" }),
            Set(["\(EdgeFieldDialBinding.wifi(localIp: "192.168.50.12"))", "\(EdgeFieldDialBinding.hotspot(localIp: "172.20.10.1"))"])
        )

        // Case B: Unverified / offline-only LAN (`rawTypes: []`, `status: "unsatisfied"`) + offline `en0` + `hotspot`
        var offlineTracker = EdgeNetworkTopologyTracker()
        let noUpstreamSnap = offlineTracker.applyPathTransition(
            status: "unsatisfied",
            rawTypes: [],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: false,
            isConstrained: false,
            supportsIPv4: false,
            supportsIPv6: false,
            wifi: offlineEn0,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 3_000,
            makeEpoch: { "net-lan-only" }
        )
        XCTAssertEqual(noUpstreamSnap.upstreamInterfaceTypes, [])
        XCTAssertFalse(noUpstreamSnap.isVpnOnlyUpstream)
        XCTAssertFalse(noUpstreamSnap.hasVerifiedNonVpnUpstream)

        let offlineDials = LockedBox<[EdgeFieldDialBinding]>([])
        let offlineDnsReads = LockedBox<Int>(0)
        let offlineExec = DefaultEdgeCapabilityExecutor(
            pathProvider: { noUpstreamSnap },
            fieldClient: EdgeFieldClient(testTcpBatchProbeOverride: { target, binding, _ in
                offlineDials.withLock { $0.append(binding) }
                return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 1, bannerBase64: nil, tlsIdentity: nil)
            }),
            localInterfaceIps: { [] },
            publicEgressController: EdgePublicEgressController(enabled: true),
            systemDnsServers: {
                offlineDnsReads.withLock { $0 += 1 }
                return ["1.1.1.1"]
            }
        )

        for (cap, target, params) in [
            (EdgeMobileCapabilities.tcpBatchId, nil as String?, ["targets": EdgeJSONValue.array([.object(["ip": .string("1.1.1.1"), "port": .int(443)])])]),
            (EdgeMobileCapabilities.httpId, "https://1.1.1.1:443", ["method": .string("GET"), "path": .string("/")]),
            (EdgeMobileCapabilities.diagId, "https://1.1.1.1:443", [:]),
            (EdgeMobileCapabilities.tcpId, "1.1.1.1:443", [:]),
            (EdgeMobileCapabilities.udpId, "1.1.1.1:53", ["payloadBase64": .string(Data("hi".utf8).base64EncodedString())]),
            (EdgeMobileCapabilities.dnsId, nil, ["name": .string("example.com"), "server": .string("1.1.1.1")]),
        ] as [(String, String?, [String: EdgeJSONValue])] {
            do {
                _ = try await offlineExec.execute(EdgeExecutionContext(
                    jobId: "offline-pub-\(cap)", capabilityId: cap,
                    targetOrigin: target, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                    allowApprovedPrivate: true, params: params, timeoutSec: 5, networkEpoch: "net-lan-only"
                ), onStep: { _ in })
                XCTFail("Expected edge_wifi_unavailable for public \(cap) without verified non-VPN upstream")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeWifiUnavailable, "cap=\(cap)")
            }
        }
        do {
            _ = try await offlineExec.execute(EdgeExecutionContext(
                jobId: "offline-def-dns", capabilityId: EdgeMobileCapabilities.dnsId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true, params: ["name": .string("example.com")], networkEpoch: "net-lan-only"
            ), onStep: { _ in })
            XCTFail("Expected no usable DNS without verified non-VPN upstream")
        } catch {}
        XCTAssertEqual(offlineDnsReads.withLock { $0 }, 0)
        XCTAssertTrue(offlineDials.withLock { $0.isEmpty })

        // Private offline `en0` still works when no public upstream exists
        _ = try await offlineExec.execute(EdgeExecutionContext(
            jobId: "offline-priv-en0", capabilityId: EdgeMobileCapabilities.tcpBatchId,
            targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
            allowApprovedPrivate: true,
            params: ["targets": .array([.object(["ip": .string("192.168.50.20"), "port": .int(80)])])],
            networkEpoch: "net-lan-only"
        ), onStep: { _ in })
        XCTAssertEqual(offlineDials.withLock { $0 }, [.wifi(localIp: "192.168.50.12")])

        // Tunnel manager enforces `hasVerifiedNonVpnUpstream == false`: rejects `lan_and_public` opt-in while allowing `lan_only`
        let api = HotspotMockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-offline-en0",
            api: api,
            gate: EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true),
            localNetwork: .granted,
            networkEpoch: "net-lan-only",
            wifiInfo: offlineEn0,
            hotspotInfo: sampleHotspot,
            vpnLockdown: noUpstreamSnap.isVpnLockdown,
            vpnOnlyUpstream: noUpstreamSnap.isVpnOnlyUpstream,
            hasVerifiedNonVpnUpstream: noUpstreamSnap.hasVerifiedNonVpnUpstream,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: HotspotRecordingDialer(),
            localInterfaceIps: { [] },
            bootMonoMs: { 10_000 },
            wallNowMs: { 1_700_000_000_000 }
        )
        let req = EdgeTunnelOpenRequest(
            tunnelId: "t-offline-1", deviceId: "dev-offline-en0", pairingEpoch: "pe-1",
            networkEpoch: "net-lan-only", requesterName: "Mac", requesterLabel: "term",
            ttlSec: 300, idleTimeoutSec: 120, expiresAt: 1_700_000_060_000
        )
        await mgr.handleOpenRequested(req)
        do {
            try await mgr.approve(tunnelId: "t-offline-1", allowPublicEgress: true, expectedPublicEgressEpoch: 0)
            XCTFail("Expected edge_wifi_unavailable when opting into public egress without verified upstream")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeWifiUnavailable)
        }
        try await mgr.approve(tunnelId: "t-offline-1", allowPublicEgress: false)
        let active = await mgr.currentSnapshot.activeTunnels
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active.first?.egressMode, .lanOnly)
    }

    func testTcpBatchBannerRevocationReturnsBlockedWithoutThrowingCancellationError() async throws {
        // Ephemeral local loopback listener that accepts TCP without writing banner bytes so `receiveChunk` blocks
        // until `publicEgressController.setEnabled(false)` cancels the connection (`#8562 ②`).
        let listenerQueue = DispatchQueue(label: "test.banner.revoke.listener")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        let acceptedBox = LockedBox<(accepted: Bool, waiter: CheckedContinuation<Void, Never>?, conns: [NWConnection])>((false, nil, []))
        let readyPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let done = LockedBox(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if done.withLock({ let p = $0; $0 = true; return !p }), let port = listener.port?.rawValue {
                        cont.resume(returning: port)
                    }
                case .failed(let err):
                    if done.withLock({ let p = $0; $0 = true; return !p }) {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: listenerQueue)
                let waiter: CheckedContinuation<Void, Never>? = acceptedBox.withLock { s in
                    s.conns.append(conn)
                    s.accepted = true
                    let w = s.waiter
                    s.waiter = nil
                    return w
                }
                waiter?.resume()
            }
            listener.start(queue: listenerQueue)
        }
        defer {
            listener.cancel()
            acceptedBox.withLock { s in
                for c in s.conns { c.cancel() }
                s.conns.removeAll()
            }
        }

        let ctrl = EdgePublicEgressController(enabled: true)
        let epochAtStart = ctrl.snapshot.epoch
        let client = EdgeFieldClient()
        let probeTask = Task {
            try await client.probeOneBatchTarget(
                target: EdgeTcpBatchTarget(ip: "127.0.0.1", port: Int(readyPort)),
                binding: .defaultRoute,
                isPublic: true,
                expectedPublicEpoch: epochAtStart,
                publicEgressController: ctrl,
                isPublicStillAuthorized: {
                    let s = ctrl.snapshot
                    return s.enabled && s.epoch == epochAtStart
                },
                perTargetTimeoutMs: 2_000,
                grabBannerBytes: 64,
                probeTls: false,
                overallDeadline: ContinuousClock.now + .seconds(5)
            )
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already: Bool = acceptedBox.withLock { s in
                if s.accepted { return true }
                s.waiter = cont
                return false
            }
            if already { cont.resume() }
        }
        // Let `probeOneBatchTarget` enter `receiveChunk`, then revoke public egress mid-read
        try await Task.sleep(for: .milliseconds(30))
        ctrl.setEnabled(false)

        let result = try await probeTask.value
        XCTAssertEqual(result.status, "blocked", "mid-banner revocation must return blocked instead of throwing CancellationError")
        XCTAssertNil(result.bannerBase64)
        XCTAssertNil(result.rttMs)
    }

    // MARK: - 10. Real-Device Hotspot Convergence (`#8583`): Stale `en0`, `hotspotCidr`/Timeout, & Same-Topology Epoch Stability

    func testStaleEn0FilteredWhenWifiMonitorUnavailableOrHotspotActiveWhilePreservingOfflineFieldWifi() throws {
        let staleEn0WithActiveHotspot: [EdgeRawInterfaceRecord] = [
            EdgeRawInterfaceRecord(name: "pdp_ip0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "100.64.5.10", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "192.168.31.105", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "bridge100", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.10.1", prefixLength: 28),
        ]

        // 1) 5G + active Personal Hotspot (`hasWifiPath == false`): stale `en0` MUST be suppressed even if `allowCoexistingEn0` is true,
        //    so `mobile.net.path` does not misreport Wi-Fi and `edge_tunnel` binds `.hotspot` (`172.20.10.0/28`) instead of stale `en0`.
        let extractedWithHotspot = EdgeSSRF.extractLocalInterfaces(
            from: staleEn0WithActiveHotspot,
            hasWifiPath: false,
            hasOtherInterface: false,
            allowCoexistingEn0: true
        )
        XCTAssertNil(extractedWithHotspot.wifi, "stale en0 must not be reported while Personal Hotspot is active under non-Wi-Fi default route")
        XCTAssertEqual(extractedWithHotspot.hotspot?.cidr, "172.20.10.0/28")
        let tunnelLan = try XCTUnwrap(EdgeTunnelACL.computeAllowedLanTarget(wifi: extractedWithHotspot.wifi, hotspot: extractedWithHotspot.hotspot))
        XCTAssertEqual(tunnelLan.kind, .hotspot)
        XCTAssertEqual(tunnelLan.subnet, "172.20.10.0/28")

        // Direct `extractWifiInterfaceInfo` also rejects stale `en0` when an active `bridge*` hotspot coexists under `hasWifiPath == false`
        XCTAssertNil(EdgeSSRF.extractWifiInterfaceInfo(
            from: staleEn0WithActiveHotspot,
            hasWifiPath: false,
            hasOtherInterface: false,
            allowCoexistingEn0: true
        ))

        // 2) No hotspot, `wifiMonitor` reports Wi-Fi unavailable (`allowCoexistingEn0 == false`): stale `en0` MUST be rejected
        let staleEn0NoHotspot: [EdgeRawInterfaceRecord] = [
            EdgeRawInterfaceRecord(name: "pdp_ip0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: true, family: 4, address: "100.64.5.10", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "en0", isUp: true, isRunning: true, isLoopback: false, isPointToPoint: false, family: 4, address: "192.168.31.105", prefixLength: 24),
            EdgeRawInterfaceRecord(name: "bridge100", isUp: false, isRunning: false, isLoopback: false, isPointToPoint: false, family: 4, address: "172.20.10.1", prefixLength: 28),
        ]
        let rejectedByWifiMonitor = EdgeSSRF.extractLocalInterfaces(
            from: staleEn0NoHotspot,
            hasWifiPath: false,
            hasOtherInterface: false,
            allowCoexistingEn0: false
        )
        XCTAssertNil(rejectedByWifiMonitor.wifi, "stale en0 must be filtered when wifiMonitor reports Wi-Fi unavailable")
        XCTAssertNil(rejectedByWifiMonitor.hotspot)

        // 3) Real no-internet field Wi-Fi + 5G coexistence (`allowCoexistingEn0 == true`, no active hotspot): `en0` MUST remain preserved!
        let preservedOfflineWifi = EdgeSSRF.extractLocalInterfaces(
            from: staleEn0NoHotspot,
            hasWifiPath: false,
            hasOtherInterface: false,
            allowCoexistingEn0: true
        )
        XCTAssertEqual(preservedOfflineWifi.wifi?.interfaceName, "en0")
        XCTAssertEqual(preservedOfflineWifi.wifi?.cidr, "192.168.31.0/24")
        XCTAssertNil(preservedOfflineWifi.hotspot)

        // 4) True Wi-Fi default route (`hasWifiPath == true`) + active hotspot (e.g. USB/dual STA+AP): BOTH preserved
        let dualStaAndHotspot = EdgeSSRF.extractLocalInterfaces(
            from: staleEn0WithActiveHotspot,
            hasWifiPath: true,
            hasOtherInterface: false,
            allowCoexistingEn0: false
        )
        XCTAssertEqual(dualStaAndHotspot.wifi?.cidr, "192.168.31.0/24")
        XCTAssertEqual(dualStaAndHotspot.hotspot?.cidr, "172.20.10.0/28")
    }

    func testTcpBatchReportsHotspotCidrWithoutMisleadingWifiCidrAndRaisesHotspotTimeoutDefaultsAndCap() async throws {
        // 1) Pure timeout resolver + manifest schema assertions
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: nil, hasHotspotTarget: true), 1500)
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: nil, hasHotspotTarget: false), 800)
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: 2600, hasHotspotTarget: true), 2600)
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: 3000, hasHotspotTarget: false), 3000)
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: 5000, hasHotspotTarget: true), 3000)
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: 400, hasHotspotTarget: true), 400)
        XCTAssertEqual(EdgeFieldClient.resolveTcpBatchTimeoutMs(requestedTimeoutMs: 50, hasHotspotTarget: true), 150)

        let manifests = EdgeMobileCapabilities.manifests(localNetwork: .granted)
        let tcpBatchManifest = try XCTUnwrap(manifests.first { $0.id == EdgeMobileCapabilities.tcpBatchId })
        let timeoutSchema = try XCTUnwrap(tcpBatchManifest.paramsSchema["properties"]?.objectValue?["timeoutMs"]?.objectValue)
        XCTAssertEqual(timeoutSchema["maximum"], .int(3000))
        let resultProps = try XCTUnwrap(tcpBatchManifest.resultSchema["properties"]?.objectValue)
        XCTAssertNotNil(resultProps["hotspotCidr"])

        // 2) End-to-end executor verification using virtual probe deadline observation (zero real sockets)
        let observedBudgetsMs = LockedBox<[Int]>([])
        let recordingClient = EdgeFieldClient(testTcpBatchProbeOverride: { target, _, deadline in
            let rem = deadline - ContinuousClock.now
            let remMs = Int(((Double(rem.components.seconds) + Double(rem.components.attoseconds) / 1e18) * 1000.0).rounded())
            observedBudgetsMs.withLock { $0.append(remMs) }
            return EdgeTcpBatchItemResult(ip: target.ip, port: target.port, status: "open", rttMs: 1, bannerBase64: nil, tlsIdentity: nil)
        })

        // Dual Wi-Fi + Hotspot snapshot with pure hotspot targets:
        // - MUST report `hotspotCidr == "172.20.10.0/28"` AND MUST NOT mislead `wifiCidr` with `"192.168.31.0/24"`
        // - Omitted `timeoutMs` MUST use ~1500ms default (clears 1000ms first SYN retransmit)
        let dualSnap = makePathSnapshot(interfaceTypes: ["wifi", "hotspot"], wifi: sampleWifi, hotspot: sampleHotspot)
        let dualExec = DefaultEdgeCapabilityExecutor(pathProvider: { dualSnap }, fieldClient: recordingClient, localInterfaceIps: { [] })

        observedBudgetsMs.withLock { $0.removeAll() }
        let pureHsOut = try await dualExec.execute(
            EdgeExecutionContext(
                jobId: "batch-pure-hs-dual",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: ["targets": .array([
                    .object(["ip": .string("172.20.10.2"), "port": .int(80)]),
                    .object(["ip": .string("172.20.10.1"), "port": .int(80)]), // blocked own gateway
                ])],
                timeoutSec: 15,
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(pureHsOut.result["hotspotCidr"], .string("172.20.10.0/28"))
        XCTAssertEqual(pureHsOut.result["wifiCidr"], .string("172.20.10.0/28"), "pure hotspot target batch must not mislead with Wi-Fi CIDR")
        let hsDefaultBudget = try XCTUnwrap(observedBudgetsMs.withLock { $0.first })
        XCTAssertGreaterThan(hsDefaultBudget, 1100, "omitted timeoutMs for hotspot target must default to 1500ms (observed \(hsDefaultBudget)ms)")
        XCTAssertLessThanOrEqual(hsDefaultBudget, 1650)

        // Pure Wi-Fi targets on same dual snapshot: keeps Wi-Fi CIDR, still exposes `hotspotCidr`, defaults to ~800ms
        observedBudgetsMs.withLock { $0.removeAll() }
        let wifiOnlyOut = try await dualExec.execute(
            EdgeExecutionContext(
                jobId: "batch-wifi-dual",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: ["targets": .array([.object(["ip": .string("192.168.31.10"), "port": .int(80)])])],
                timeoutSec: 15,
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(wifiOnlyOut.result["wifiCidr"], .string("192.168.31.0/24"))
        XCTAssertEqual(wifiOnlyOut.result["hotspotCidr"], .string("172.20.10.0/28"))
        let wifiDefaultBudget = try XCTUnwrap(observedBudgetsMs.withLock { $0.first })
        XCTAssertGreaterThan(wifiDefaultBudget, 400)
        XCTAssertLessThan(wifiDefaultBudget, 1100, "non-hotspot default timeoutMs must remain 800ms (observed \(wifiDefaultBudget)ms)")

        // Explicit `timeoutMs: 2600` honored (above old 2000ms cap), and `timeoutMs: 9000` clamped to 3000ms
        observedBudgetsMs.withLock { $0.removeAll() }
        _ = try await dualExec.execute(
            EdgeExecutionContext(
                jobId: "batch-hs-2600",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "targets": .array([.object(["ip": .string("172.20.10.2"), "port": .int(80)])]),
                    "timeoutMs": .int(2600),
                ],
                timeoutSec: 15,
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        let custom2600 = try XCTUnwrap(observedBudgetsMs.withLock { $0.first })
        XCTAssertGreaterThan(custom2600, 2200)
        XCTAssertLessThanOrEqual(custom2600, 2750)

        observedBudgetsMs.withLock { $0.removeAll() }
        _ = try await dualExec.execute(
            EdgeExecutionContext(
                jobId: "batch-hs-cap-3000",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: [
                    "targets": .array([.object(["ip": .string("172.20.10.2"), "port": .int(80)])]),
                    "timeoutMs": .int(9000),
                ],
                timeoutSec: 15,
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        let capped3000 = try XCTUnwrap(observedBudgetsMs.withLock { $0.first })
        XCTAssertGreaterThan(capped3000, 2600)
        XCTAssertLessThanOrEqual(capped3000, 3150)

        // Pure Wi-Fi without hotspot reports `hotspotCidr: null`
        let wifiOnlySnap = makePathSnapshot(interfaceTypes: ["wifi"], wifi: sampleWifi, hotspot: nil)
        let wifiExec = DefaultEdgeCapabilityExecutor(pathProvider: { wifiOnlySnap }, fieldClient: recordingClient, localInterfaceIps: { [] })
        let noHsOut = try await wifiExec.execute(
            EdgeExecutionContext(
                jobId: "batch-no-hs",
                capabilityId: EdgeMobileCapabilities.tcpBatchId,
                targetOrigin: nil, targetIdentity: nil, credentialRef: "none", credentialVersion: "none",
                allowApprovedPrivate: true,
                params: ["targets": .array([.object(["ip": .string("192.168.31.10"), "port": .int(80)])])],
                timeoutSec: 15,
                networkEpoch: "net-hs-1"
            ),
            onStep: { _ in }
        )
        XCTAssertEqual(noHsOut.result["wifiCidr"], .string("192.168.31.0/24"))
        XCTAssertEqual(noHsOut.result["hotspotCidr"], .null)
    }

    func testApplyPathTransitionPreservesNetworkEpochOnSameTopologyMetadataRefreshAndRollsOnRealChange() {
        var tracker = EdgeNetworkTopologyTracker()
        var seq = 0
        func nextEpoch() -> String {
            seq += 1
            return "net-stable-\(seq)"
        }

        // 1) Initial observation rolls epoch #1
        let s1 = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["cellular"],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: true,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: false,
            wifi: nil,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 1_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s1.networkEpoch, "net-stable-1")
        XCTAssertEqual(seq, 1)

        // 2) Metadata-only `NWPathMonitor` callback with identical topology MUST keep `"net-stable-1"` (zero epoch churn!)
        let s2 = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["cellular"],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: false,
            isConstrained: true,
            supportsIPv4: true,
            supportsIPv6: true,
            wifi: nil,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 2_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s2.networkEpoch, "net-stable-1", "same-topology path metadata refresh must preserve networkEpoch")
        XCTAssertEqual(seq, 1, "makeEpoch must not be invoked when topology signature is unchanged")
        XCTAssertEqual(s2.isConstrained, true)
        XCTAssertEqual(s2.supportsIPv6, true)

        // 3) Real topology drop (`unsatisfied`, no LAN) clears epoch immediately
        let s3 = tracker.applyPathTransition(
            status: "unsatisfied",
            rawTypes: [],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: false,
            isConstrained: false,
            supportsIPv4: false,
            supportsIPv6: false,
            wifi: nil,
            hotspot: nil,
            backhaulReady: .offline,
            localNetworkPermission: .granted,
            nowMs: 3_000,
            makeEpoch: nextEpoch
        )
        XCTAssertNil(s3.networkEpoch)

        // 4) Returning to the original topology (A -> B -> A) rolls a brand-new non-reusable epoch #2
        let s4 = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["cellular"],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: true,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: false,
            wifi: nil,
            hotspot: sampleHotspot,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 4_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s4.networkEpoch, "net-stable-2")
        XCTAssertNotEqual(s4.networkEpoch, s1.networkEpoch)

        // 5) Genuine topology change (hotspot turns OFF) rolls epoch #3 immediately
        let s5 = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["cellular"],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: true,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: false,
            wifi: nil,
            hotspot: nil,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 5_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s5.networkEpoch, "net-stable-3")

        // 6) If `currentEpoch` was cleared externally (nil), next `applyPathTransition` with same signature rolls fresh epoch #4
        tracker.syncCurrentEpoch(nil)
        let s6 = tracker.applyPathTransition(
            status: "satisfied",
            rawTypes: ["cellular"],
            hasWifiPath: false,
            hasOtherPath: false,
            isExpensive: true,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: false,
            wifi: nil,
            hotspot: nil,
            backhaulReady: .ready,
            localNetworkPermission: .granted,
            nowMs: 6_000,
            makeEpoch: nextEpoch
        )
        XCTAssertEqual(s6.networkEpoch, "net-stable-4")
    }

    // MARK: - 11. `edge_wifi_unavailable` Display Copy & Wire Code Parity

    func testWifiUnavailableCopyUpdatedToNoLanWhileKeepingWireCode() {
        XCTAssertEqual(EdgeErrorCode.edgeWifiUnavailable.rawValue, "edge_wifi_unavailable")
        XCTAssertEqual(EdgeJobActivityEvent.shortReasonTag(.edgeWifiUnavailable), "无局域网")
        let detail = EdgeJobActivityEvent.reasonDetail(.edgeWifiUnavailable) ?? ""
        XCTAssertTrue(detail.contains("Wi-Fi") && detail.contains("热点"))
    }
}

// MARK: - Lightweight Local Test Doubles

private final class HotspotMockWebSocket: EdgeTunnelWebSocket, @unchecked Sendable {
    private let box = LockedBox<(closed: Bool, waiter: CheckedContinuation<Data, Error>?)>((false, nil))

    func sendBinary(_ data: Data) async throws {}

    func receiveBinary() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let alreadyClosed: Bool = box.withLock { s in
                if s.closed { return true }
                s.waiter = cont
                return false
            }
            if alreadyClosed {
                cont.resume(throwing: CancellationError())
            }
        }
    }

    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) {
        let waiter: CheckedContinuation<Data, Error>? = box.withLock { s in
            s.closed = true
            let w = s.waiter
            s.waiter = nil
            return w
        }
        waiter?.resume(throwing: CancellationError())
    }
}

private final class HotspotMockTunnelAPI: EdgeTunnelAPI, @unchecked Sendable {
    func edgeTunnelAccept(tunnelId: String, body: EdgeTunnelAcceptBody) async throws -> EdgeTunnelAcceptReply {
        EdgeTunnelAcceptReply(
            ok: true,
            tunnelId: tunnelId,
            attachToken: "tok-\(tunnelId)",
            wsPath: "/edge/tunnel/ws",
            expiresAt: 1_700_000_900_000,
            idleTimeoutSec: 120,
            egressMode: body.egressMode
        )
    }

    func edgeTunnelClose(tunnelId: String, body: EdgeTunnelCloseBody) async throws -> EdgeTunnelCloseReply {
        EdgeTunnelCloseReply(ok: true)
    }

    func edgeTunnelOpenWebSocket(
        tunnelId: String,
        attachToken: String,
        pairingEpoch: String,
        networkEpoch: String,
        wsPath: String
    ) async throws -> any EdgeTunnelWebSocket {
        HotspotMockWebSocket()
    }
}

private final class HotspotRecordingDialer: EdgeTunnelDialer, @unchecked Sendable {
    func dial(
        target: EdgeTunnelDialTarget,
        timeoutSec: TimeInterval,
        onPolicyDenied: @escaping @Sendable () -> Void
    ) async -> Result<any EdgeTunnelStreamConnection, EdgeTunnelOpenErrCode> {
        .failure(.refused)
    }
}
