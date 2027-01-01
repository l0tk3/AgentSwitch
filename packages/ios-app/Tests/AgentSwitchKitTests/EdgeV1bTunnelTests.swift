import AgentSwitchLive
import Darwin
import Foundation
import Network
import os
import XCTest
@testable import AgentSwitchKit

final class EdgeV1bTunnelTests: XCTestCase {
    private let sampleWifi = EdgeWifiInterfaceInfo(
        available: true,
        interfaceName: "en0",
        ipv4: "192.168.31.42",
        prefixLength: 24,
        cidr: "192.168.31.0/24",
        ipv6: ["fd12:3456:789a:0001::42"],
        gateway: "192.168.31.1",
        dnsServers: ["192.168.31.1"],
        vpnActive: false,
        vpnLockdown: false
    )

    private func openGate() -> EdgeExecutionGate {
        EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
    }

    private func makeOpenRequest(
        id: String = "tun-1",
        pairingEpoch: String = "pe-1",
        networkEpoch: String? = "net-A",
        ttlSec: Int = 300,
        idleTimeoutSec: Int = 180,
        dnsServer: String? = nil
    ) -> EdgeTunnelOpenRequest {
        EdgeTunnelOpenRequest(
            tunnelId: id,
            deviceId: "dev-1",
            pairingEpoch: pairingEpoch,
            networkEpoch: networkEpoch,
            requesterName: "Studio Mac",
            requesterLabel: "Terminal #1 · zsh",
            ttlSec: ttlSec,
            idleTimeoutSec: idleTimeoutSec,
            expiresAt: 1_000_000,
            dnsServer: dnsServer
        )
    }

    // MARK: - 1. 9-Byte Binary Multiplex Codec & Strict Protocol Validation (§2.2)

    func testMuxFrameCodecRoundTripAndRejections() throws {
        // OPEN_OK
        let ok = try EdgeTunnelMuxFrame.openOk(streamId: 7, ip: "192.168.31.10", port: 22)
        let okBytes = try ok.encode()
        XCTAssertEqual(okBytes[0], 0x01)
        XCTAssertEqual(okBytes[1], 0x02)
        let okDecoded = try EdgeTunnelMuxFrame.decode(okBytes)
        XCTAssertEqual(okDecoded, ok)

        // WINDOW
        let win = EdgeTunnelMuxFrame.window(streamId: 9, delta: 32_768)
        let winDecoded = try EdgeTunnelMuxFrame.decode(try win.encode())
        XCTAssertEqual(winDecoded.decodeWindowDelta(), 32_768)

        // PING / PONG
        let ping = EdgeTunnelMuxFrame.ping(nonce: 0x0102030405060708)
        let pingDecoded = try EdgeTunnelMuxFrame.decode(try ping.encode())
        XCTAssertEqual(pingDecoded.streamId, 0)
        XCTAssertEqual(pingDecoded.decodeNonce(), 0x0102030405060708)

        // RST
        let rst = EdgeTunnelMuxFrame.rst(streamId: 3, reason: .protocolError)
        let rstDecoded = try EdgeTunnelMuxFrame.decode(try rst.encode())
        XCTAssertEqual(rstDecoded.decodeRstReason(), .protocolError)

        // Unknown version -> error
        var badVer = okBytes
        badVer[0] = 0x02
        XCTAssertThrowsError(try EdgeTunnelMuxFrame.decode(badVer)) { err in
            XCTAssertEqual(err as? EdgeTunnelMuxCodecError, .unknownVersion(0x02))
        }

        // Unknown type -> error
        var badType = okBytes
        badType[1] = 0x7F
        XCTAssertThrowsError(try EdgeTunnelMuxFrame.decode(badType)) { err in
            XCTAssertEqual(err as? EdgeTunnelMuxCodecError, .unknownType(0x7F))
        }

        // Length mismatch -> error
        XCTAssertThrowsError(try EdgeTunnelMuxFrame.decode(okBytes.dropLast())) { err in
            XCTAssertEqual(err as? EdgeTunnelMuxCodecError, .payloadLengthMismatch)
        }

        // DATA > 32 KiB rejected on encode
        let bigData = EdgeTunnelMuxFrame.data(streamId: 1, bytes: Data(repeating: 0x41, count: 32_769))
        XCTAssertThrowsError(try bigData.encode()) { err in
            XCTAssertEqual(err as? EdgeTunnelMuxCodecError, .payloadTooLarge)
        }
    }

    // MARK: - 2. Phone-Side Independent Hard ACL & DNS Rebinding Defense (§1.5)

    func testHardACLBlocksForbiddenAndOutOfSubnetTargets() async {
        // Wider /16 Wi-Fi must clamp to /24 around phone's own IPv4 (10.20.30.42 -> 10.20.30.0/24)
        let wideWifi = EdgeWifiInterfaceInfo(
            available: true,
            interfaceName: "en0",
            ipv4: "10.20.30.42",
            prefixLength: 16,
            cidr: "10.20.0.0/16",
            ipv6: ["fd12:3456:789a:0001::42"],
            gateway: "10.20.30.1",
            dnsServers: ["10.20.30.1"],
            vpnActive: false,
            vpnLockdown: false
        )
        XCTAssertEqual(EdgeTunnelACL.computeAllowedSubnet(wifi: wideWifi), "10.20.30.0/24")

        let localIps: Set<String> = ["10.20.30.42", "fd12:3456:789a:0001:0000:0000:0000:0042"]
        let blockedPorts: Set<Int> = [4713, 4714, 9443]

        // Allowed host inside clamped /24 (explicitly pinned to Wi-Fi local IP)
        let okV4 = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "10.20.30.10", port: 22, hostType: "ipv4"),
            wifi: wideWifi, explicitDnsServer: nil, localIps: localIps, forbiddenPorts: blockedPorts
        )
        XCTAssertEqual(okV4, .success(EdgeTunnelDialTarget(pinnedIp: "10.20.30.10", family: 4, port: 22, dialBinding: .wifi(localIp: "10.20.30.42"))))

        // Allowed IPv6 ULA in same /64 (explicitly pinned to Wi-Fi local ULA IP)
        let okV6 = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "fd12:3456:789a:1::10", port: 22, hostType: "ipv6"),
            wifi: wideWifi, explicitDnsServer: nil, localIps: localIps, forbiddenPorts: blockedPorts
        )
        XCTAssertEqual(okV6, .success(EdgeTunnelDialTarget(pinnedIp: "fd12:3456:789a:0001:0000:0000:0000:0010", family: 6, port: 22, dialBinding: .wifi(localIp: "fd12:3456:789a:0001:0000:0000:0000:0042"))))

        // Hard-blocked destinations
        let deniedCases: [(String, Int, String)] = [
            ("127.0.0.1", 22, "ipv4"),            // loopback
            ("::1", 22, "ipv6"),                  // IPv6 loopback
            ("10.20.30.42", 22, "ipv4"),          // phone's own IP
            ("10.20.30.0", 22, "ipv4"),           // clamped /24 network
            ("10.20.30.255", 22, "ipv4"),         // clamped /24 directed broadcast
            ("10.20.31.10", 22, "ipv4"),          // outside clamped /24 even though inside /16
            ("169.254.169.254", 80, "ipv4"),      // AWS metadata
            ("100.100.100.200", 80, "ipv4"),      // Alibaba metadata
            ("fd00:ec2::254", 80, "ipv6"),        // IPv6 AWS IMDS
            ("198.18.0.5", 22, "ipv4"),           // Fake-IP
            ("224.0.0.1", 22, "ipv4"),            // multicast
            ("8.8.8.8", 53, "ipv4"),              // public IP
            ("::ffff:10.20.30.10", 22, "ipv6"),   // IPv4-mapped IPv6
            ("10.20.30.10", 4713, "ipv4"),        // daemon control port
            ("10.20.30.10", 4714, "ipv4"),        // clash control port
            ("10.20.30.10", 9443, "ipv4"),        // paired Mac port
            ("0177.0.0.1", 22, "ipv4"),           // ambiguous octal IP
            ("fd12:3456:789a:0002::10", 22, "ipv6"), // different /64 ULA
            ("fd12:3456:789a:0001::", 22, "ipv6"),   // subnet-router anycast
        ]
        for (host, port, kind) in deniedCases {
            let res = await EdgeTunnelACL.resolveAndVerifyOpen(
                EdgeTunnelOpenPayload(host: host, port: port, hostType: kind),
                wifi: wideWifi, explicitDnsServer: nil, localIps: localIps, forbiddenPorts: blockedPorts
            )
            XCTAssertEqual(res, .failure(.aclDenied), "Expected acl_denied for \(host):\(port) (\(kind))")
        }

        // Wi-Fi unavailable & VPN lockdown
        let noWifi = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "10.20.30.10", port: 22, hostType: "ipv4"),
            wifi: nil, explicitDnsServer: nil, localIps: localIps, forbiddenPorts: blockedPorts
        )
        XCTAssertEqual(noWifi, .failure(.wifiUnavailable))

        let lockdownWifi = EdgeWifiInterfaceInfo(
            available: true, interfaceName: "en0", ipv4: "10.20.30.42", prefixLength: 24,
            cidr: "10.20.30.0/24", gateway: "10.20.30.1", vpnActive: true, vpnLockdown: true
        )
        let lockdown = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "10.20.30.10", port: 22, hostType: "ipv4"),
            wifi: lockdownWifi, explicitDnsServer: nil, localIps: localIps, forbiddenPorts: blockedPorts
        )
        XCTAssertEqual(lockdown, .failure(.vpnLockdown))
    }

    func testDomainResolutionFailsWithoutExplicitOrGatewayDnsAndBlocksRebinding() async {
        let localIps: Set<String> = ["192.168.31.42"]
        let blockedPorts: Set<Int> = [4713, 4714]

        // iOS without explicit dnsServer and without wifi.gateway -> dns_failed, NEVER calls resolver/getaddrinfo!
        let wifiNoGateway = EdgeWifiInterfaceInfo(
            available: true, interfaceName: "en0", ipv4: "192.168.31.42", prefixLength: 24,
            cidr: "192.168.31.0/24", gateway: nil, dnsServers: [], vpnActive: false, vpnLockdown: false
        )
        let resolverCalls = OSAllocatedUnfairLock(initialState: 0)
        let noDnsRes = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "nas.lan", port: 22, hostType: "domain"),
            wifi: wifiNoGateway,
            explicitDnsServer: nil,
            localIps: localIps,
            forbiddenPorts: blockedPorts,
            dnsResolver: { _, _ in
                resolverCalls.withLock { $0 += 1 }
                return [EdgeResolvedAddress(address: "192.168.31.10", family: 4)]
            }
        )
        XCTAssertEqual(noDnsRes, .failure(.dnsFailed))
        XCTAssertEqual(resolverCalls.withLock { $0 }, 0, "Must never attempt DNS or getaddrinfo when neither explicit dnsServer nor gateway exists")

        // Mixed-record DNS rebinding response [192.168.31.10, 127.0.0.1] -> acl_denied!
        let rebindRes = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "rebind.lan", port: 22, hostType: "domain"),
            wifi: sampleWifi,
            explicitDnsServer: "192.168.31.1",
            localIps: localIps,
            forbiddenPorts: blockedPorts,
            dnsResolver: { _, _ in
                [
                    EdgeResolvedAddress(address: "192.168.31.10", family: 4),
                    EdgeResolvedAddress(address: "127.0.0.1", family: 4),
                ]
            }
        )
        XCTAssertEqual(rebindRes, .failure(.aclDenied))

        // Clean LAN-only resolution -> pinned literal IP
        let cleanRes = await EdgeTunnelACL.resolveAndVerifyOpen(
            EdgeTunnelOpenPayload(host: "nas.lan", port: 22, hostType: "domain"),
            wifi: sampleWifi,
            explicitDnsServer: "192.168.31.1",
            localIps: localIps,
            forbiddenPorts: blockedPorts,
            dnsResolver: { _, server in
                XCTAssertEqual(server, "192.168.31.1")
                return [EdgeResolvedAddress(address: "192.168.31.55", family: 4)]
            }
        )
        XCTAssertEqual(cleanRes, .success(EdgeTunnelDialTarget(pinnedIp: "192.168.31.55", family: 4, port: 22, dialBinding: .wifi(localIp: "192.168.31.42"))))
    }

    // MARK: - 3. Default OFF, Explicit Foreground Approval, Stop Never Reopens, Non-Disclosure (§1.1, §1.2)

    func testDefaultOffDenyStopAndNoAttachTokenInSSEOrSummary() async throws {
        let clock = MutableMonoClock(initial: 10_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 }
        )

        // Arrival of tunnel_open_requested MUST NOT auto-activate (default OFF)
        let req = makeOpenRequest(id: "tun-default-off")
        await mgr.handleOpenRequested(req)
        let snap1 = await mgr.currentSnapshot
        XCTAssertEqual(snap1.pendingRequests.count, 1)
        XCTAssertTrue(snap1.activeTunnels.isEmpty)
        XCTAssertEqual(api.acceptCalls.count, 0)
        XCTAssertEqual(api.wsOpenCalls.count, 0)

        // Explicit Deny sends deny and prevents re-opening
        await mgr.deny(tunnelId: "tun-default-off")
        let snap2 = await mgr.currentSnapshot
        XCTAssertTrue(snap2.pendingRequests.isEmpty)
        XCTAssertTrue(snap2.activeTunnels.isEmpty)
        XCTAssertEqual(api.acceptCalls.last?.body.decision, "deny")

        // Re-sending same stopped tunnelId is ignored
        await mgr.handleOpenRequested(req)
        let snap3 = await mgr.currentSnapshot
        XCTAssertTrue(snap3.pendingRequests.isEmpty)

        // Explicit Allow -> sends accept, attaches WS with attachToken strictly in header (never summary/URL)
        let req2 = makeOpenRequest(id: "tun-allow-stop")
        await mgr.handleOpenRequested(req2)
        try await mgr.approve(tunnelId: "tun-allow-stop")

        let snapActive = await mgr.currentSnapshot
        XCTAssertEqual(snapActive.activeTunnels.count, 1)
        XCTAssertEqual(snapActive.activeTunnels.first?.state, .active)
        XCTAssertEqual(snapActive.activeTunnels.first?.allowedSubnet, "192.168.31.0/24")
        XCTAssertEqual(api.wsOpenCalls.last?.attachToken, "secret-attach-tok-2")
        XCTAssertFalse(api.wsOpenCalls.last?.wsPath.contains("secret-attach-tok") ?? true)
        // Verify summary contains zero secret text
        let summaryDesc = String(describing: snapActive)
        XCTAssertFalse(summaryDesc.contains("secret-attach-tok"))

        // Tap Stop -> closes immediately, closes WS, sends /close, NEVER auto-reopens!
        await mgr.stopTunnel(tunnelId: "tun-allow-stop")
        // Repeated Stop is idempotent
        await mgr.stopTunnel(tunnelId: "tun-allow-stop")
        let snapStopped = await mgr.currentSnapshot
        XCTAssertTrue(snapStopped.activeTunnels.isEmpty)
        XCTAssertEqual(api.lastWs?.closeCount, 1)
        let hasTimer = await mgr.hasActiveSweepTimer()
        XCTAssertFalse(hasTimer, "Sweep timer must stop when 0 tunnels remain")

        // Re-sending stopped tunnelId after Stop MUST NOT re-queue
        await mgr.handleOpenRequested(req2)
        let snapAfterReplay = await mgr.currentSnapshot
        XCTAssertTrue(snapAfterReplay.pendingRequests.isEmpty)
        XCTAssertTrue(snapAfterReplay.activeTunnels.isEmpty)
    }

    // MARK: - 4. Full Revocation Matrix Across ALL Phases (pending_approval, accepted, opening, active) (§1.3, §4.3)

    func testRevocationDuringAcceptAndWsOpenAcrossLockBgDisableAndNetBounce() async throws {
        let modes = ["lock_unlock", "bg_fg", "disable_reenable", "net_ABA", "local_net_deny_restore", "pair_rotate"]
        let phases = ["during_accept", "during_ws"]

        for phase in phases {
            for mode in modes {
                let clock = MutableMonoClock(initial: 10_000)
                let api = MockTunnelAPI()
                let mgr = EdgeTunnelManager(
                    deviceId: "dev-1",
                    api: api,
                    gate: openGate(),
                    localNetwork: .granted,
                    networkEpoch: "net-A",
                    wifiInfo: sampleWifi,
                    pairingEpoch: "pe-1",
                    dialer: FakeTunnelDialer(),
                    localInterfaceIps: { ["192.168.31.42"] },
                    bootMonoMs: { try clock.now() },
                    wallNowMs: { 50_000 }
                )

                let wifi = self.sampleWifi
                let trigger: @Sendable () async -> Void = {
                    switch mode {
                    case "lock_unlock":
                        await mgr.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: false, isAppUnlocked: true, edgeEnabled: true))
                        await mgr.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                    case "bg_fg":
                        await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                        await mgr.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                    case "disable_reenable":
                        await mgr.updateDisabledByMac(true)
                        await mgr.updateDisabledByMac(false)
                    case "net_ABA":
                        await mgr.updateNetwork(localNetwork: .granted, networkEpoch: "net-B", wifiInfo: wifi)
                        await mgr.updateNetwork(localNetwork: .granted, networkEpoch: "net-A", wifiInfo: wifi)
                    case "local_net_deny_restore":
                        await mgr.updateNetwork(localNetwork: .denied, networkEpoch: "net-A", wifiInfo: wifi)
                        await mgr.updateNetwork(localNetwork: .granted, networkEpoch: "net-A", wifiInfo: wifi)
                    case "pair_rotate":
                        await mgr.updatePairingEpoch("pe-2")
                        await mgr.updatePairingEpoch("pe-1")
                    default:
                        break
                    }
                }

                if phase == "during_accept" {
                    api.onAcceptHook.withLock { $0 = trigger }
                } else {
                    api.onWsOpenHook.withLock { $0 = trigger }
                }

                await mgr.handleOpenRequested(makeOpenRequest(id: "tun-\(phase)-\(mode)"))
                do {
                    try await mgr.approve(tunnelId: "tun-\(phase)-\(mode)")
                    XCTFail("Expected stale/revoked error for \(phase)/\(mode)")
                } catch let err as EdgeFailure {
                    XCTAssertEqual(err.code, .edgeStaleEpoch, "\(phase)/\(mode)")
                }

                let snap = await mgr.currentSnapshot
                XCTAssertTrue(snap.activeTunnels.isEmpty, "\(phase)/\(mode) must not activate")
                XCTAssertTrue(snap.pendingRequests.isEmpty, "\(phase)/\(mode) must clear pending")
                if phase == "during_accept" {
                    XCTAssertEqual(api.wsOpenCalls.count, 0, "\(phase)/\(mode) must not open WS")
                } else {
                    XCTAssertEqual(api.lastWs?.closeCount, 1, "\(phase)/\(mode) must close just-opened WS")
                }
                let timerAlive = await mgr.hasActiveSweepTimer()
                XCTAssertFalse(timerAlive, "\(phase)/\(mode) must leave 0 timers")
            }
        }
    }

    // MARK: - 5. Sleep + Exact-Cancelled Wall Clock + Ahead-of-Timers Wake Callback & Untrusted Clock (§4.2, §4.4 #7)

    func testSleepBeyondDeadlineWithCancelledWallClockInPendingAndActive() async throws {
        // Part A: `pending_approval` — bootMonoMs advances +31s while wall clock stays frozen at 50_000 (simulating sleep + -31s NTP step),
        // zero timers fired, approve() arrives directly upon wake -> inline assertFresh() revokes immediately with 0 /accept calls!
        do {
            let clock = MutableMonoClock(initial: 100_000)
            let api = MockTunnelAPI()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 }, // Wall clock did NOT advance!
                sweepIntervalNs: 60_000_000_000 // Timer will NOT fire during test
            )
            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-sleep-pending"))
            // System sleeps 31s past 30s approval timeout while wall clock stays constant
            clock.advance(by: 31_000)
            // Wake callback (`approve`) arrives ahead of timers
            do {
                try await mgr.approve(tunnelId: "tun-sleep-pending")
                XCTFail("Stale approval after sleep must fail closed")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeExpired)
            }
            XCTAssertEqual(api.acceptCalls.count, 0, "Zero /accept requests after sleep expiry")
            let count = await mgr.nonTerminalTunnelCount()
            XCTAssertEqual(count, 0)
            let timerAlive = await mgr.hasActiveSweepTimer()
            XCTAssertFalse(timerAlive)
        }

        // Part B: `active` — bootMonoMs advances past idleTimeoutSec (60s) while wall clock stays frozen,
        // incoming OPEN/DATA frame arrives ahead of timers -> inline assertFresh() tears down BEFORE updating lastActivity or opening stream!
        do {
            let clock = MutableMonoClock(initial: 200_000)
            let api = MockTunnelAPI()
            let dialer = FakeTunnelDialer()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: dialer,
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 }, // Frozen wall clock!
                sweepIntervalNs: 60_000_000_000 // Timer will NOT fire
            )
            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-sleep-active", ttlSec: 300, idleTimeoutSec: 60))
            try await mgr.approve(tunnelId: "tun-sleep-active")

            // Sleep 61s (> idleTimeoutSec 60s) while wall clock unchanged
            clock.advance(by: 61_000)
            let openPayload = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))
            let openRaw = try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: openPayload).encode()
            await mgr.handleIncomingBinaryFrame(openRaw, tunnelId: "tun-sleep-active")

            XCTAssertEqual(dialer.dialCalls.withLock { $0 }, 0, "Expired tunnel must dial 0 streams on wake")
            XCTAssertEqual(api.lastWs?.closeCount, 1, "WS must close immediately on inline expiry")
            let count = await mgr.nonTerminalTunnelCount()
            XCTAssertEqual(count, 0)
            let snap = await mgr.currentSnapshot
            XCTAssertEqual(snap.lastCloseReason, "idle_timeout")
        }
    }

    func testUntrustedClockFailClosedInPendingAndActive() async throws {
        // Test both backward jump AND throwing clock in both `pending_approval` and `active`
        for mode in ["backward", "throw"] {
            for state in ["pending", "active"] {
                let clock = MutableMonoClock(initial: 50_000)
                let api = MockTunnelAPI()
                let dialer = FakeTunnelDialer()
                let mgr = EdgeTunnelManager(
                    deviceId: "dev-1",
                    api: api,
                    gate: openGate(),
                    localNetwork: .granted,
                    networkEpoch: "net-A",
                    wifiInfo: sampleWifi,
                    pairingEpoch: "pe-1",
                    dialer: dialer,
                    localInterfaceIps: { ["192.168.31.42"] },
                    bootMonoMs: { try clock.now() },
                    wallNowMs: { 50_000 },
                    sweepIntervalNs: 60_000_000_000
                )
                await mgr.handleOpenRequested(makeOpenRequest(id: "tun-clk-\(mode)-\(state)"))
                if state == "active" {
                    try await mgr.approve(tunnelId: "tun-clk-\(mode)-\(state)")
                }

                if mode == "backward" {
                    clock.set(49_999)
                } else {
                    clock.failNext(true)
                }

                if state == "pending" {
                    _ = try? await mgr.approve(tunnelId: "tun-clk-\(mode)-\(state)")
                    XCTAssertEqual(api.acceptCalls.count, 0, "\(mode)/\(state)")
                } else {
                    let openPayload = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))
                    let openRaw = try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: openPayload).encode()
                    await mgr.handleIncomingBinaryFrame(openRaw, tunnelId: "tun-clk-\(mode)-\(state)")
                    XCTAssertEqual(dialer.dialCalls.withLock { $0 }, 0, "\(mode)/\(state)")
                    XCTAssertEqual(api.lastWs?.closeCount, 1, "\(mode)/\(state)")
                }
                let snap = await mgr.currentSnapshot
                XCTAssertEqual(snap.lastCloseReason, "clock_untrusted", "\(mode)/\(state)")
                XCTAssertTrue(snap.activeTunnels.isEmpty)
                XCTAssertTrue(snap.pendingRequests.isEmpty)
                let timerAlive = await mgr.hasActiveSweepTimer()
                XCTAssertFalse(timerAlive)
            }
        }
    }

    // MARK: - 6. Dead-Man PING/PONG Liveness & PING/PONG Must NEVER Reset Idle Timeout (§4.2, §4.3)

    func testPingPongNeverResetsIdleAndBlackholePongTearsDown() async throws {
        // Part A: PONG blackhole tears down after 25s
        do {
            let clock = MutableMonoClock(initial: 10_000)
            let api = MockTunnelAPI()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 },
                sweepIntervalNs: 60_000_000_000
            )
            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-pong-blackhole", ttlSec: 300, idleTimeoutSec: 180))
            try await mgr.approve(tunnelId: "tun-pong-blackhole")

            // At +10s: sweep sends PING
            clock.advance(by: 10_000)
            _ = await mgr.runSweepTick()
            try await Task.sleep(for: .milliseconds(20))
            let sentFrames = api.lastWs?.decodedSentFrames() ?? []
            XCTAssertTrue(sentFrames.contains(where: { $0.type == .ping && $0.streamId == 0 }))

            // At +25s with no PONG: sweep tears down with pong_timeout
            clock.advance(by: 15_000)
            _ = await mgr.runSweepTick()
            let snap = await mgr.currentSnapshot
            XCTAssertTrue(snap.activeTunnels.isEmpty)
            XCTAssertEqual(snap.lastCloseReason, "pong_timeout")
        }

        // Part B: Continuous PING/PONG every 10s keeps liveness alive, yet idle timeout (30s) STILL fires!
        do {
            let clock = MutableMonoClock(initial: 10_000)
            let api = MockTunnelAPI()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 },
                sweepIntervalNs: 60_000_000_000
            )
            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-ping-idle", ttlSec: 300, idleTimeoutSec: 30))
            try await mgr.approve(tunnelId: "tun-ping-idle")

            for step in 1...2 {
                clock.advance(by: 10_000)
                let pongRaw = try EdgeTunnelMuxFrame.pong(nonce: UInt64(step)).encode()
                await mgr.handleIncomingBinaryFrame(pongRaw, tunnelId: "tun-ping-idle")
                let pingRaw = try EdgeTunnelMuxFrame.ping(nonce: UInt64(step)).encode()
                await mgr.handleIncomingBinaryFrame(pingRaw, tunnelId: "tun-ping-idle")
                let count = await mgr.nonTerminalTunnelCount()
                XCTAssertEqual(count, 1)
            }
            // At +30s total with ZERO OPEN/DATA: idle timeout MUST fire despite fresh PONG!
            clock.advance(by: 10_000)
            _ = await mgr.runSweepTick()
            let snap = await mgr.currentSnapshot
            XCTAssertTrue(snap.activeTunnels.isEmpty)
            XCTAssertEqual(snap.lastCloseReason, "idle_timeout")
        }
    }

    // MARK: - 7. Real Loopback End-to-End: >256KB Backpressure, FIN Half-Close, WINDOW Overflow, 17th Stream Limit, 0 FD Leak (§2.2, §4.4 #5/#7)

    func testLoopbackBackpressureOver256KBHalfCloseFinAndZeroFDLeaks() async throws {
        let server = try LocalHalfCloseAndLargeReplyTCPServer()
        defer { server.stop() }

        let baselineFDs = Self.countOpenFDs()
        let clock = MutableMonoClock(initial: 10_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: NWEdgeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            testAllowLoopbackHosts: ["127.0.0.1:\(server.port)"],
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-loopback"))
        try await mgr.approve(tunnelId: "tun-loopback")
        let ws = try XCTUnwrap(api.lastWs)

        // Open stream 1 to loopback server
        let openPayload = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "127.0.0.1", port: server.port, hostType: "ipv4"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: openPayload).encode(), tunnelId: "tun-loopback")

        // Wait for OPEN_OK
        try await waitUntil(timeoutMs: 3_000) {
            ws.decodedSentFrames().contains(where: { $0.streamId == 1 && $0.type == .openOk })
        }

        // Send 300 KiB of data in 32 KiB chunks + FIN half-close; server waits for client EOF (`SHUT_WR`),
        // then replies with 270 KiB back! Exercises BOTH directions of 64KB window backpressure & >=16KB WINDOW replenishment!
        let totalSend = 80_000 // > 64 KiB initial window -> requires Phone to send >=16 KiB WINDOW credits!
        var sentOffset = 0
        var peerRecvWindow = EdgeTunnelConstants.initialWindowBytes
        var seenWindowCursor = 0
        while sentOffset < totalSend {
            // Pull any WINDOW credits sent by Phone
            let frames = ws.decodedSentFrames()
            if frames.count > seenWindowCursor {
                for f in frames[seenWindowCursor...] where f.streamId == 1 && f.type == .window {
                    if let delta = f.decodeWindowDelta() {
                        peerRecvWindow += Int(delta)
                    }
                }
                seenWindowCursor = frames.count
            }
            if peerRecvWindow == 0 {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            let chunkLen = min(min(16_384, totalSend - sentOffset), peerRecvWindow)
            let chunk = Data(repeating: 0x58, count: chunkLen)
            peerRecvWindow -= chunkLen
            sentOffset += chunkLen
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.data(streamId: 1, bytes: chunk).encode(), tunnelId: "tun-loopback")
        }
        // Send FIN (half-close SHUT_WR): server MUST see EOF and reply with 270 KiB!
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.fin(streamId: 1).encode(), tunnelId: "tun-loopback")

        // Pump WINDOW credits to Phone as Phone sends 270 KiB back (64 KiB initial window -> needs multiple WINDOW frames)
        var receivedBytes = 0
        var receivedFin = false
        var scanIdx = 0
        var unacked = 0
        let deadline = ContinuousClock.now + .seconds(5)
        while !receivedFin && ContinuousClock.now < deadline {
            let frames = ws.decodedSentFrames()
            if frames.count > scanIdx {
                for f in frames[scanIdx...] where f.streamId == 1 {
                    if f.type == .data {
                        receivedBytes += f.payload.count
                        unacked += f.payload.count
                    } else if f.type == .fin {
                        receivedFin = true
                    }
                }
                scanIdx = frames.count
            }
            if unacked >= 16_384 {
                let credit = UInt32(unacked)
                unacked = 0
                await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.window(streamId: 1, delta: credit).encode(), tunnelId: "tun-loopback")
            }
            if !receivedFin {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        XCTAssertTrue(receivedFin, "Server response after SHUT_WR FIN must complete with peer FIN")
        XCTAssertEqual(receivedBytes, LocalHalfCloseAndLargeReplyTCPServer.replySize, "Full >256KB reply must transfer cleanly across 64KB window backpressure")
        XCTAssertTrue(ws.decodedSentFrames().contains(where: { $0.streamId == 1 && $0.type == .window }), "Phone must replenish >=16KB WINDOW credits")

        // Stream 1 cleaned up cleanly after both sides FIN
        try await waitUntil(timeoutMs: 2_000) {
            await mgr.activeStreamCount(for: "tun-loopback") == 0
        }

        // Stop tunnel and stop loopback server, then verify 0 leaked FDs
        await mgr.stopTunnel(tunnelId: "tun-loopback")
        server.stop()
        try await Task.sleep(for: .milliseconds(100))
        let afterFDs = Self.countOpenFDs()
        XCTAssertLessThanOrEqual(afterFDs, baselineFDs + 2, "Must not leak file descriptors (baseline=\(baselineFDs), after=\(afterFDs))")
    }

    func testWindowOverflowStreamLimitNonReusableStreamIdAndProtocolErrors() async throws {
        let clock = MutableMonoClock(initial: 10_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: dialer,
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-limits"))
        try await mgr.approve(tunnelId: "tun-limits")
        let ws = try XCTUnwrap(api.lastWs)

        let openPayload = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))

        // Open 16 concurrent streams
        for sid in UInt32(1)...UInt32(16) {
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: sid, payload: openPayload).encode(), tunnelId: "tun-limits")
        }
        try await waitUntil(timeoutMs: 2_000) {
            await mgr.activeStreamCount(for: "tun-limits") == 16
        }

        // 17th concurrent stream -> OPEN_ERR(limit_exceeded)
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 17, payload: openPayload).encode(), tunnelId: "tun-limits")
        try await waitUntil(timeoutMs: 1_000) {
            ws.decodedSentFrames().contains(where: { f in
                f.streamId == 17 && f.type == .openErr
                    && (try? JSONDecoder().decode(EdgeTunnelOpenErrPayload.self, from: f.payload))?.code == .limitExceeded
            })
        }

        // Reusing old StreamId 10 -> RST(protocol_error)
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 10, payload: openPayload).encode(), tunnelId: "tun-limits")
        try await waitUntil(timeoutMs: 1_000) {
            ws.decodedSentFrames().contains(where: { $0.streamId == 10 && $0.type == .rst && $0.decodeRstReason() == .protocolError })
        }

        // Stream 1: WINDOW delta == 0 -> RST(protocol_error)
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.window(streamId: 1, delta: 0).encode(), tunnelId: "tun-limits")
        try await waitUntil(timeoutMs: 1_000) {
            ws.decodedSentFrames().contains(where: { $0.streamId == 1 && $0.type == .rst && $0.decodeRstReason() == .protocolError })
        }

        // Stream 2: WINDOW overflow (> 262_144) -> RST(protocol_error)
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.window(streamId: 2, delta: 200_000).encode(), tunnelId: "tun-limits")
        try await waitUntil(timeoutMs: 1_000) {
            ws.decodedSentFrames().contains(where: { $0.streamId == 2 && $0.type == .rst && $0.decodeRstReason() == .protocolError })
        }

        // Stream 3: RST destroys stream immediately and cancels underlying connection
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.rst(streamId: 3, reason: .eof).encode(), tunnelId: "tun-limits")
        // Stream 4: DATA after FIN -> RST(protocol_error)
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.fin(streamId: 4).encode(), tunnelId: "tun-limits")
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.data(streamId: 4, bytes: Data("late".utf8)).encode(), tunnelId: "tun-limits")
        try await waitUntil(timeoutMs: 1_000) {
            ws.decodedSentFrames().contains(where: { $0.streamId == 4 && $0.type == .rst && $0.decodeRstReason() == .protocolError })
        }

        // Stream 5: DATA exceeding 64 KiB recvWindow (with paused writes so credit cannot drain yet) -> RST(protocol_error)
        dialer.pauseWrites.withLock { $0 = true }
        let block32k = Data(repeating: 0x41, count: 32_768)
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.data(streamId: 5, bytes: block32k).encode(), tunnelId: "tun-limits")
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.data(streamId: 5, bytes: block32k).encode(), tunnelId: "tun-limits")
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.data(streamId: 5, bytes: Data([0x42])).encode(), tunnelId: "tun-limits")
        dialer.pauseWrites.withLock { $0 = false }
        try await waitUntil(timeoutMs: 1_000) {
            ws.decodedSentFrames().contains(where: { $0.streamId == 5 && $0.type == .rst && $0.decodeRstReason() == .protocolError })
        }

        let remaining = await mgr.activeStreamCount(for: "tun-limits")
        XCTAssertEqual(remaining, 11)

        // Unknown version frame -> closes WS with 1002 and destroys all remaining 11 connections
        var badFrame = try EdgeTunnelMuxFrame.ping(nonce: 1).encode()
        badFrame[0] = 0x99
        await mgr.handleIncomingBinaryFrame(badFrame, tunnelId: "tun-limits")
        XCTAssertEqual(ws.lastCloseCode, .protocolError)
        let afterProtoErr = await mgr.nonTerminalTunnelCount()
        XCTAssertEqual(afterProtoErr, 0)
        XCTAssertEqual(dialer.activeConnectionsCount(), 0, "All stream connections must be cancelled on protocol error teardown")
    }

    // MARK: - 8. Independence From Short-Job EdgeRuntime & SSE Tunnel Forwarding (§1.5, §4.1)

    func testActiveTunnelDoesNotOccupyShortJobSlotAndReceivesSSEEvents() async throws {
        let fp = String(repeating: "c7", count: 32)
        let tunnelApi = MockTunnelAPI()
        let clock = MutableMonoClock(initial: 10_000)
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: tunnelApi,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        let backhaulApi = TunnelRuntimeMockAPI(epoch: "pe-1")
        let store = MemoryEdgePartitionStore()
        let rt = EdgeRuntime(
            nodeFingerprint: fp,
            deviceId: "dev-1",
            api: backhaulApi,
            store: store,
            executor: TunnelDummyExecutor(),
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            autoApproveNoCredential: false,
            nowMs: { 50_000 },
            onTunnelEvent: { eventType, payload, pairEpoch in
                Task {
                    await mgr.updatePairingEpoch(pairEpoch)
                    await mgr.handleSSEEvent(eventType: eventType, payload: payload)
                }
            }
        )

        _ = try await rt.registerAndReconcile()

        // Deliver direct SSE `tunnel_open_requested` event via EdgeRuntime
        let reqData = try JSONEncoder().encode(makeOpenRequest(id: "tun-via-sse"))
        await rt.handleSSEMessage(SSEMessage(id: nil, event: "tunnel_open_requested", data: String(decoding: reqData, as: UTF8.self)))

        try await waitUntil(timeoutMs: 2_000) {
            let snap = await mgr.currentSnapshot
            return snap.pendingRequests.contains(where: { $0.tunnelId == "tun-via-sse" })
        }

        try await mgr.approve(tunnelId: "tun-via-sse")

        // Verify EdgeRuntime short-job slot is completely untouched & zero tunnel state persisted to EdgePartitionStore
        let rtSnap = await rt.currentSnapshot
        XCTAssertTrue(rtSnap.canAcceptNewJob)
        XCTAssertTrue(rtSnap.activeJobs.isEmpty)
        XCTAssertTrue(rtSnap.pendingApprovals.isEmpty)

        await mgr.invalidate()
    }

    // MARK: - 9. Regression Tests for #7938 ①②③ & #7939 I2–I4

    func testOutOfRangeOrExpiredConsentRequestsRejectedWithoutUpwardClamp() async throws {
        let clock = MutableMonoClock(initial: 10_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        // Out-of-range durations (including < min, > max, and idle > ttl) MUST be rejected, never clamped upward (#7938 ①)
        let invalidPairs: [(Int, Int)] = [(59, 30), (60, 29), (1, 1), (901, 60), (300, 601), (120, 180)]
        for (idx, (ttl, idle)) in invalidPairs.enumerated() {
            await mgr.handleOpenRequested(makeOpenRequest(id: "bad-dur-\(idx)", ttlSec: ttl, idleTimeoutSec: idle))
        }

        // Already-expired expiresAt <= nowWall MUST be rejected (#7938 ①)
        let expiredReq = EdgeTunnelOpenRequest(
            tunnelId: "expired-req",
            deviceId: "dev-1",
            pairingEpoch: "pe-1",
            networkEpoch: "net-A",
            requesterName: "Studio Mac",
            requesterLabel: "Term",
            ttlSec: 300,
            idleTimeoutSec: 180,
            expiresAt: 50_000 // == nowWall
        )
        await mgr.handleOpenRequested(expiredReq)

        let snap = await mgr.currentSnapshot
        XCTAssertTrue(snap.pendingRequests.isEmpty, "Invalid/expired requests must never enter pending_approval")
        XCTAssertTrue(snap.activeTunnels.isEmpty)

        // Valid request preserves exact user-visible duration (never longer than shown)
        await mgr.handleOpenRequested(makeOpenRequest(id: "ok-dur", ttlSec: 60, idleTimeoutSec: 30))
        try await mgr.approve(tunnelId: "ok-dur")
        let activeSnap = await mgr.currentSnapshot
        XCTAssertEqual(activeSnap.activeTunnels.first?.ttlSec, 60)
        XCTAssertEqual(activeSnap.activeTunnels.first?.idleTimeoutSec, 30)
        await mgr.invalidate()
    }

    func testSameNetworkPolicyDenialRevokesImmediatelyAndRejectsSlash31And32WifiMasks() async throws {
        // /31 and /32 point-to-point/host Wi-Fi masks MUST NOT be widened to /30 (#7939 I4)
        for pfx in [31, 32] {
            let narrowWifi = EdgeWifiInterfaceInfo(
                available: true, interfaceName: "en0", ipv4: "192.168.31.2", prefixLength: pfx,
                cidr: "192.168.31.2/\(pfx)", gateway: "192.168.31.1", dnsServers: [], vpnActive: false, vpnLockdown: false
            )
            XCTAssertNil(EdgeTunnelACL.computeAllowedSubnet(wifi: narrowWifi), "/\(pfx) must not widen to /30")
            let res = await EdgeTunnelACL.resolveAndVerifyOpen(
                EdgeTunnelOpenPayload(host: "192.168.31.1", port: 22, hostType: "ipv4"),
                wifi: narrowWifi, explicitDnsServer: nil, localIps: ["192.168.31.2"], forbiddenPorts: [4713, 4714]
            )
            XCTAssertEqual(res, .failure(.aclDenied), "/\(pfx) must deny sibling IP")
        }

        // Same-network policy denial with NO networkEpoch change immediately revokes active + pending tunnels (#7938 ②)
        let clock = MutableMonoClock(initial: 10_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-active"))
        try await mgr.approve(tunnelId: "tun-active")
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-pending"))

        // Policy denied on exact SAME networkEpoch "net-A"
        await mgr.updateNetwork(localNetwork: .denied, networkEpoch: "net-A", wifiInfo: sampleWifi)
        let snapAfterDeny = await mgr.currentSnapshot
        XCTAssertTrue(snapAfterDeny.activeTunnels.isEmpty)
        XCTAssertTrue(snapAfterDeny.pendingRequests.isEmpty)
        XCTAssertEqual(api.lastWs?.closeCount, 1)

        // Late approval fails closed
        do {
            try await mgr.approve(tunnelId: "tun-pending")
            XCTFail("Late approval after policy denial must fail")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgePermissionDenied)
        }
    }

    func testWebSocketConnectRejectsHttp403BlackholeTimeoutAndBadWsPath() async throws {
        // 1) HTTP 403 immediately fails `URLSessionEdgeTunnelWebSocket.connect` (never enters `.active`) (#7939 I3)
        let listener403 = try NWListener(using: .tcp)
        let q403 = DispatchQueue(label: "test.v1b.ws403")
        let port403Box = OSAllocatedUnfairLock(initialState: UInt16(0))
        let sem403 = DispatchSemaphore(value: 0)
        listener403.stateUpdateHandler = { st in
            if case .ready = st {
                port403Box.withLock { $0 = listener403.port?.rawValue ?? 0 }
                sem403.signal()
            }
        }
        listener403.newConnectionHandler = { conn in
            conn.start(queue: q403)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let resp = Data("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                conn.send(content: resp, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        listener403.start(queue: q403)
        defer { listener403.cancel() }
        XCTAssertEqual(sem403.wait(timeout: .now() + 3), .success)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let wsTask403 = session.webSocketTask(with: URLRequest(url: URL(string: "ws://127.0.0.1:\(port403Box.withLock { $0 })/edge/tunnel/ws")!))
        do {
            _ = try await URLSessionEdgeTunnelWebSocket.connect(task: wsTask403, timeoutSec: 2.0)
            XCTFail("HTTP 403 must fail WebSocket connect BEFORE returning")
        } catch {
            // Expected failure
        }

        // 2) Blackhole TCP listener times out cleanly within timeoutSec (#7939 I3)
        let listenerHole = try NWListener(using: .tcp)
        let qHole = DispatchQueue(label: "test.v1b.wshole")
        let portHoleBox = OSAllocatedUnfairLock(initialState: UInt16(0))
        let semHole = DispatchSemaphore(value: 0)
        let heldConns = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
        listenerHole.stateUpdateHandler = { st in
            if case .ready = st {
                portHoleBox.withLock { $0 = listenerHole.port?.rawValue ?? 0 }
                semHole.signal()
            }
        }
        listenerHole.newConnectionHandler = { conn in
            conn.start(queue: qHole)
            heldConns.withLock { $0.append(conn) }
            // Silently hold without answering HTTP 101
        }
        listenerHole.start(queue: qHole)
        defer {
            listenerHole.cancel()
            for c in heldConns.withLock({ $0 }) { c.cancel() }
        }
        XCTAssertEqual(semHole.wait(timeout: .now() + 3), .success)

        let wsTaskHole = session.webSocketTask(with: URLRequest(url: URL(string: "ws://127.0.0.1:\(portHoleBox.withLock { $0 })/edge/tunnel/ws")!))
        do {
            _ = try await URLSessionEdgeTunnelWebSocket.connect(task: wsTaskHole, timeoutSec: 0.2)
            XCTFail("Blackhole WS handshake must time out")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeExpired)
        }

        // 3) Non-`/edge/tunnel/ws` wsPath rejected by `EdgeTunnelManager.approve` (#7939 I3)
        let clock = MutableMonoClock(initial: 10_000)
        let api = MockTunnelAPI()
        api.overrideWsPath.withLock { $0 = "/edge/tunnel/ws?evil=1" }
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-bad-path"))
        do {
            try await mgr.approve(tunnelId: "tun-bad-path")
            XCTFail("Disallowed wsPath must fail")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
        XCTAssertEqual(api.wsOpenCalls.count, 0)
    }

    // MARK: - 10. iOS <=25s Brief-Background Grace, Idle Timer & Live Activity Routing (#8010 §2)

    func testBackgroundGraceAllowsActiveTunnelWithin25sWhileImmediatelyRejectingPendingRequests() async throws {
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: dialer,
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        // Tunnel 1: active; Tunnel 2: pending_approval
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-active-grace", ttlSec: 300, idleTimeoutSec: 180))
        try await mgr.approve(tunnelId: "tun-active-grace")
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-pending-grace", ttlSec: 300, idleTimeoutSec: 180))

        // Transition to brief background with valid 25s OS background-task grace deadline
        let bgGate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        await mgr.updateGate(bgGate, backgroundGraceDeadlineMonoMs: 100_000 + 25_000)

        let snapInGrace = await mgr.currentSnapshot
        XCTAssertTrue(snapInGrace.pendingRequests.isEmpty, "Pending approval requests MUST be rejected immediately on backgrounding")
        XCTAssertEqual(snapInGrace.activeTunnels.count, 1, "Active tunnel survives within <=25s grace")
        XCTAssertTrue(snapInGrace.inBackgroundGrace)
        XCTAssertNotNil(snapInGrace.graceEndsAtWallMs)

        // Advance +10s (still within 25s grace) -> active tunnel still handles OPEN cleanly
        clock.advance(by: 10_000)
        let openPayload = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: openPayload).encode(), tunnelId: "tun-active-grace")
        try await waitUntil(timeoutMs: 1_000) {
            await mgr.activeStreamCount(for: "tun-active-grace") == 1
        }
        XCTAssertEqual(dialer.dialCalls.withLock { $0 }, 1)

        // Return to foreground before grace expires -> clears grace, active tunnel continues seamlessly!
        clock.advance(by: 5_000) // total 15s < 25s
        await mgr.updateGate(openGate())
        let snapBackFg = await mgr.currentSnapshot
        XCTAssertEqual(snapBackFg.activeTunnels.count, 1)
        XCTAssertFalse(snapBackFg.inBackgroundGrace)
        XCTAssertNil(snapBackFg.graceEndsAtWallMs)

        // Advance past old grace deadline while keeping PONG fresh in foreground -> tunnel STILL alive!
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.pong(nonce: 1).encode(), tunnelId: "tun-active-grace")
        for step in 2...4 {
            clock.advance(by: 10_000)
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.pong(nonce: UInt64(step)).encode(), tunnelId: "tun-active-grace")
        }
        let countStillAlive = await mgr.nonTerminalTunnelCount()
        XCTAssertEqual(countStillAlive, 1)
        await mgr.invalidate()
    }

    func testMultiTunnelGraceUsesMaxActiveTTLWithoutKillingLongSibling() async throws {
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        // Short sibling: 60s TTL; run 55s in foreground (5s left), then open long sibling (300s TTL)
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-short", ttlSec: 60, idleTimeoutSec: 60))
        try await mgr.approve(tunnelId: "tun-short")
        for step in 1...5 {
            clock.advance(by: 10_000)
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.pong(nonce: UInt64(step)).encode(), tunnelId: "tun-short")
        }
        clock.advance(by: 5_000) // now 155_000; tun-short expires at 160_000 (5s left)
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-long", ttlSec: 300, idleTimeoutSec: 180))
        try await mgr.approve(tunnelId: "tun-long") // expires at 455_000 (300s left)

        // Enter background grace (25s -> deadline 180_000 based on maxActiveTunnelExpiresMonoMs, NOT 160_000!)
        let bgGate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        await mgr.updateGate(bgGate, backgroundGraceDeadlineMonoMs: 155_000 + 25_000)

        // At +6s (161_000): tun-short expires individually on TTL, while tun-long stays alive in grace!
        clock.advance(by: 6_000)
        let snapMid = await mgr.currentSnapshot
        XCTAssertEqual(snapMid.activeTunnels.map(\.tunnelId), ["tun-long"], "Short sibling TTL must NOT kill longer sibling during 25s grace")
        XCTAssertTrue(snapMid.inBackgroundGrace)

        // At +25s total (180_000): grace expires -> tun-long revoked!
        clock.advance(by: 19_000)
        let snapEnd = await mgr.currentSnapshot
        XCTAssertTrue(snapEnd.activeTunnels.isEmpty)
        XCTAssertEqual(snapEnd.lastCloseReason, "app_backgrounded")
    }

    func testInFlightApprovalRaceOnStopAndBackgroundNeverResurrectsAndRepeatedStopIsIdempotent() async throws {
        for phase in ["during_accept", "during_ws"] {
            for triggerKind in ["stop", "bg_with_grace"] {
                let clock = MutableMonoClock(initial: 100_000)
                let api = MockTunnelAPI()
                let mgr = EdgeTunnelManager(
                    deviceId: "dev-1",
                    api: api,
                    gate: openGate(),
                    localNetwork: .granted,
                    networkEpoch: "net-A",
                    wifiInfo: sampleWifi,
                    pairingEpoch: "pe-1",
                    dialer: FakeTunnelDialer(),
                    localInterfaceIps: { ["192.168.31.42"] },
                    bootMonoMs: { try clock.now() },
                    wallNowMs: { 50_000 },
                    sweepIntervalNs: 60_000_000_000
                )

                let hook: @Sendable () async -> Void = {
                    if triggerKind == "stop" {
                        await mgr.stopAllTunnels(reason: "user_stopped")
                        await mgr.stopAllTunnels(reason: "user_stopped") // repeated Stop idempotent
                    } else {
                        let bg = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
                        await mgr.updateGate(bg, backgroundGraceDeadlineMonoMs: 125_000)
                        await mgr.updateGate(EdgeExecutionGate(isForeground: true, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true))
                    }
                }
                if phase == "during_accept" {
                    api.onAcceptHook.withLock { $0 = hook }
                } else {
                    api.onWsOpenHook.withLock { $0 = hook }
                }

                await mgr.handleOpenRequested(makeOpenRequest(id: "tun-race-\(phase)-\(triggerKind)"))
                do {
                    try await mgr.approve(tunnelId: "tun-race-\(phase)-\(triggerKind)")
                    XCTFail("In-flight approval race (\(phase)/\(triggerKind)) must fail closed")
                } catch let err as EdgeFailure {
                    XCTAssertEqual(err.code, .edgeStaleEpoch)
                }

                let snap = await mgr.currentSnapshot
                XCTAssertTrue(snap.activeTunnels.isEmpty, "Late callback after \(triggerKind) must NEVER activate or resurrect tunnel")
                XCTAssertTrue(snap.pendingRequests.isEmpty)
                let timerAlive = await mgr.hasActiveSweepTimer()
                XCTAssertFalse(timerAlive)
            }
        }
    }

    func testBackgroundGraceExpiryBeforeTimerRevokesInlineWithZeroDialsAndZeroBytes() async throws {
        let clock = MutableMonoClock(initial: 200_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: dialer,
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000 // Timer will NOT fire
        )

        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-grace-race", ttlSec: 300, idleTimeoutSec: 180))
        try await mgr.approve(tunnelId: "tun-grace-race")

        let bgGate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        // Even if caller passes 999s, manager MUST hard-cap grace at 25s!
        await mgr.updateGate(bgGate, backgroundGraceDeadlineMonoMs: 200_000 + 999_000)

        // Advance +25_000ms (exact grace boundary) ahead of any timer -> incoming OPEN triggers inline assertFresh() revocation!
        clock.advance(by: 25_000)
        let openPayload = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: openPayload).encode(), tunnelId: "tun-grace-race")

        XCTAssertEqual(dialer.dialCalls.withLock { $0 }, 0, "Expired grace must dial 0 connections on pre-timer wake callback")
        XCTAssertEqual(api.lastWs?.closeCount, 1)
        let snap = await mgr.currentSnapshot
        XCTAssertTrue(snap.activeTunnels.isEmpty)
        XCTAssertEqual(snap.lastCloseReason, "app_backgrounded")
        XCTAssertFalse(snap.inBackgroundGrace)
    }

    func testZeroGraceOnLockAppLockDisableNetworkChangeLocalNetDenyAndNilDeadline() async throws {
        let cases: [(name: String, expectedReason: String)] = [
            ("device_lock", "device_locked"),
            ("app_lock", "device_locked"),
            ("edge_disabled", "edge_disabled"),
            ("network_change", "network_changed"),
            ("local_net_denied", "permission_denied"),
            ("nil_deadline", "app_backgrounded"),
        ]

        for c in cases {
            let clock = MutableMonoClock(initial: 100_000)
            let api = MockTunnelAPI()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 },
                sweepIntervalNs: 60_000_000_000
            )
            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-nograce-\(c.name)"))
            try await mgr.approve(tunnelId: "tun-nograce-\(c.name)")

            switch c.name {
            case "device_lock":
                await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: false, isAppUnlocked: true, edgeEnabled: true), backgroundGraceDeadlineMonoMs: 125_000)
            case "app_lock":
                await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: false, edgeEnabled: true), backgroundGraceDeadlineMonoMs: 125_000)
            case "edge_disabled":
                await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: false), backgroundGraceDeadlineMonoMs: 125_000)
            case "network_change":
                await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true), backgroundGraceDeadlineMonoMs: 125_000)
                await mgr.updateNetwork(localNetwork: .granted, networkEpoch: "net-B", wifiInfo: sampleWifi)
            case "local_net_denied":
                await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true), backgroundGraceDeadlineMonoMs: 125_000)
                await mgr.updateNetwork(localNetwork: .denied, networkEpoch: "net-A", wifiInfo: sampleWifi)
            case "nil_deadline":
                await mgr.updateGate(EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true), backgroundGraceDeadlineMonoMs: nil)
            default:
                break
            }

            let snap = await mgr.currentSnapshot
            XCTAssertTrue(snap.activeTunnels.isEmpty, "\(c.name) must immediately revoke with zero grace")
            XCTAssertEqual(snap.lastCloseReason, c.expectedReason, "\(c.name)")
            XCTAssertFalse(snap.inBackgroundGrace, "\(c.name)")
            XCTAssertEqual(api.lastWs?.closeCount, 1, "\(c.name)")
        }
    }

    func testBackgroundGraceCappedByRemainingTunnelTTL() async throws {
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        // 60s TTL tunnel; advance 50s in foreground (keeping PONG/activity fresh) so only 10s TTL remains!
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-ttl-cap", ttlSec: 60, idleTimeoutSec: 60))
        try await mgr.approve(tunnelId: "tun-ttl-cap")
        for step in 1...5 {
            clock.advance(by: 10_000)
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame.pong(nonce: UInt64(step)).encode(), tunnelId: "tun-ttl-cap")
        }
        // Now at 150_000 (10s left of 60s TTL). Enter background with 25s requested grace -> must cap at 10s (160_000)!
        let bgGate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
        await mgr.updateGate(bgGate, backgroundGraceDeadlineMonoMs: 150_000 + 25_000)

        clock.advance(by: 9_000) // 159_000 < 160_000 -> still alive
        let aliveCount = await mgr.nonTerminalTunnelCount()
        XCTAssertEqual(aliveCount, 1)

        clock.advance(by: 1_000) // 160_000 == remaining TTL cap -> immediately revoked!
        let afterCapCount = await mgr.nonTerminalTunnelCount()
        XCTAssertEqual(afterCapCount, 0)
    }

    func testIdleTimerControllerAndEdgeTunnelLiveLinkRouting() throws {
        var events: [Bool] = []
        var ctrl = EdgeTunnelIdleTimerController { events.append($0) }

        // Inactive initially -> no write
        ctrl.reconcile(keepScreenAwake: true, isForeground: true, hasActiveTunnels: false)
        XCTAssertEqual(events, [])
        XCTAssertFalse(ctrl.isHeld)

        // Foreground + active tunnel + opt-in -> acquires once
        ctrl.reconcile(keepScreenAwake: true, isForeground: true, hasActiveTunnels: true)
        ctrl.reconcile(keepScreenAwake: true, isForeground: true, hasActiveTunnels: true)
        XCTAssertEqual(events, [true])
        XCTAssertTrue(ctrl.isHeld)

        // Background -> immediately releases
        ctrl.reconcile(keepScreenAwake: true, isForeground: false, hasActiveTunnels: true)
        XCTAssertEqual(events, [true, false])
        XCTAssertFalse(ctrl.isHeld)

        // Foreground again -> re-acquires; then toggle OFF -> releases
        ctrl.reconcile(keepScreenAwake: true, isForeground: true, hasActiveTunnels: true)
        ctrl.reconcile(keepScreenAwake: false, isForeground: true, hasActiveTunnels: true)
        XCTAssertEqual(events, [true, false, true, false])

        // Re-acquire then unconditional release on teardown
        ctrl.reconcile(keepScreenAwake: true, isForeground: true, hasActiveTunnels: true)
        ctrl.release()
        ctrl.release()
        XCTAssertEqual(events, [true, false, true, false, true, false])
        XCTAssertFalse(ctrl.isHeld)

        // Deep-link routing for Live Activity / Dynamic Island (#8010 §2.3)
        XCTAssertEqual(EdgeTunnelLink.route(from: EdgeTunnelLink.stopURL), .stop)
        XCTAssertEqual(EdgeTunnelLink.route(from: EdgeTunnelLink.focusURL), .focus)
        XCTAssertEqual(EdgeTunnelLink.route(from: URL(string: "agentswitch://edge-tunnel/stop/")!), .stop)
        XCTAssertNil(EdgeTunnelLink.route(from: URL(string: "agentswitch://edge-tunnel/other")!))
        XCTAssertNil(EdgeTunnelLink.route(from: URL(string: "agentswitch://pair?p=abc")!))
        XCTAssertNil(EdgeTunnelLink.route(from: URL(string: "https://edge-tunnel/stop")!))

        // Privacy-minimized LiveState + synthetic canary test (#8010 §2.3, §2.5 #5, #8016 ②)
        let canaryToken = "CANARY_TOKEN_9f8e7d"
        let canaryMacName = "CANARY_MAC_NAME_ALICE"
        let canarySubnet = "192.168.77.0/24"
        let snapWithCanaries = EdgeTunnelSnapshot(
            activeTunnels: [
                EdgeTunnelSummary(
                    tunnelId: "tun-canary-1",
                    state: .active,
                    requesterName: canaryMacName,
                    requesterLabel: canaryToken,
                    allowedSubnet: canarySubnet,
                    pairingEpoch: "pe-canary",
                    networkEpoch: "net-canary",
                    ttlSec: 300,
                    idleTimeoutSec: 180,
                    expiresAtWallMs: 1_800_000_000_000,
                    activeStreams: 2,
                    bytesIn: 0,
                    bytesOut: 0
                ),
            ],
            inBackgroundGrace: true,
            graceEndsAtWallMs: 1_800_000_025_000
        )
        let singleState = EdgeTunnelLiveState(
            tunnelCount: snapWithCanaries.activeTunnels.count,
            expiresAt: Date(timeIntervalSince1970: Double(snapWithCanaries.activeTunnels[0].expiresAtWallMs) / 1000.0),
            inBackgroundGrace: snapWithCanaries.inBackgroundGrace,
            graceEndsAt: snapWithCanaries.graceEndsAtWallMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) },
            classicLook: true
        )
        let encodedSingle = try JSONEncoder().encode(singleState)
        let jsonStr = String(decoding: encodedSingle, as: UTF8.self)
        XCTAssertFalse(jsonStr.contains(canaryToken), "Live Activity state must never leak tokens")
        XCTAssertFalse(jsonStr.contains(canaryMacName), "Live Activity state must never leak requester/Mac names")
        XCTAssertFalse(jsonStr.contains(canarySubnet), "Live Activity state must never leak LAN subnets")
        XCTAssertEqual(singleState.stopLabel, "停止")

        let multiState = EdgeTunnelLiveState(
            tunnelCount: 2,
            expiresAt: singleState.expiresAt,
            inBackgroundGrace: false,
            graceEndsAt: nil,
            classicLook: false
        )
        XCTAssertEqual(multiState.stopLabel, "全部停止")
        let decoded = try JSONDecoder().decode(EdgeTunnelLiveState.self, from: encodedSingle)
        XCTAssertEqual(decoded, singleState)
    }

    func testUnactivatedAcceptedOpeningTunnelsExcludedFromActiveSnapshotAndBoundedWaitReturnsOnTime() async throws {
        // #8029 ①: While `/accept` or WS `101` is in flight (`accepted` / `opening`), `activeTunnels` MUST remain empty
        // (never shown as active or holding keep-awake), yet `stopAllTunnels()` still covers & aborts them!
        for phase in ["accepted", "opening"] {
            let clock = MutableMonoClock(initial: 100_000)
            let api = MockTunnelAPI()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 },
                sweepIntervalNs: 60_000_000_000
            )

            let observedCount = OSAllocatedUnfairLock<Int>(initialState: -1)
            let checkHook: @Sendable () async -> Void = {
                let snap = await mgr.currentSnapshot
                observedCount.withLock { $0 = snap.activeTunnels.count }
            }
            if phase == "accepted" {
                api.onAcceptHook.withLock { $0 = checkHook }
            } else {
                api.onWsOpenHook.withLock { $0 = checkHook }
            }

            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-in-flight-\(phase)"))
            try await mgr.approve(tunnelId: "tun-in-flight-\(phase)")
            XCTAssertEqual(observedCount.withLock { $0 }, 0, "Tunnel in \(phase) state must NOT appear in activeTunnels")
            let afterActive = await mgr.currentSnapshot
            XCTAssertEqual(afterActive.activeTunnels.count, 1)
            XCTAssertEqual(afterActive.activeTunnels.first?.state, .active)
            await mgr.invalidate()
        }

        // #8029 ②: `EdgeTunnelBoundedWait.runWithTimeout` returns promptly at timeout even when inner cleanup
        // ignores cooperative cancellation, and `EdgeTunnelOneShotRelease` invokes release strictly ONCE!
        let releasedCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let releaser = EdgeTunnelOneShotRelease<Int>(handle: 42, invalid: 0) { _ in
            releasedCount.withLock { $0 += 1 }
        }
        let start = ContinuousClock.now
        await EdgeTunnelBoundedWait.runWithTimeout(timeoutSeconds: 0.15) {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.9) { c.resume() }
            }
        }
        let elapsed = start.duration(to: .now)
        let elapsedSec = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        XCTAssertLessThan(elapsedSec, 0.45, "Bounded wait must return promptly at timeout even with non-cancellable cleanup (elapsed=\(elapsedSec)s)")

        XCTAssertTrue(releaser.releaseOnce())
        XCTAssertFalse(releaser.releaseOnce())
        XCTAssertFalse(releaser.releaseOnce())
        XCTAssertEqual(releasedCount.withLock { $0 }, 1, "Background task handle must be released strictly once")

        // #8030 J2 & #8031: Monotonic epoch gate prevents (1) late sync after endAll from creating a zombie card,
        // (2) newer sync superseding an earlier sync from killing the reused card, and (3) stale endAll from clobbering a newer sync round's card!
        let gate = EdgeTunnelLiveActivityEpochGate()
        let syncGen0 = gate.beginSync()
        XCTAssertTrue(gate.registerStartedActivity(id: "reused-act-0", for: syncGen0))
        let syncGen1 = gate.beginSync()
        XCTAssertFalse(gate.shouldEndAfterSupersededSync(activityId: "reused-act-0", forSyncGen: syncGen0), "Newer sync superseding older sync MUST NOT kill the reused live activity")
        XCTAssertTrue(gate.isCurrentSync(syncGen1))
        let endGen2 = gate.beginEndAll()
        XCTAssertFalse(gate.isCurrentSync(syncGen1), "Late sync(gen1) after endAll(gen2) must be rejected")
        XCTAssertFalse(gate.registerStartedActivity(id: "zombie-act-1", for: syncGen1), "Mid-flight Activity.request after endAll must fail registration so caller ends it immediately")
        XCTAssertTrue(gate.shouldEndAfterSupersededSync(activityId: "zombie-act-1", forSyncGen: syncGen1), "Teardown-superseded sync MUST end zombie card")
        XCTAssertTrue(gate.shouldEnd(activityId: "zombie-act-1", forEndGen: endGen2))

        // Start a brand-new round (gen3) before stale endAll(gen2) finishes
        let syncGen3 = gate.beginSync()
        XCTAssertTrue(gate.registerStartedActivity(id: "fresh-act-3", for: syncGen3))
        XCTAssertFalse(gate.isCurrentEnd(endGen2), "Stale endAll(gen2) must see it was superseded by sync(gen3)")
        XCTAssertFalse(gate.shouldEnd(activityId: "fresh-act-3", forEndGen: endGen2), "Stale endAll(gen2) MUST NOT clobber newer round's fresh-act-3")
        XCTAssertTrue(gate.shouldEndAfterSupersededSync(activityId: "dup-act-1", forSyncGen: syncGen1), "Superseded duplicate distinct from fresh-act-3 SHOULD be cleaned")

        // #8044: Two consecutive endAll reservations (A from revokeAndEndLiveActivityBeforeReleasingBgTask, then B
        // from empty snapshot emitted during revoke) with NO intervening sync MUST NOT short-circuit A before actual
        // dismissal / bounded timeout completes, AND a prior-epoch endAll before a later sync MUST still be rejected!
        for (stubDelayMs, expectEndDoneBeforeRelease) in [(60, true), (900, false)] {
            let g2 = EdgeTunnelLiveActivityEpochGate()
            _ = g2.beginSync()
            let endA = g2.beginEndAll()
            let endB = g2.beginEndAll() // consecutive empty snapshot during revoke — NO intervening sync
            XCTAssertTrue(g2.isCurrentEnd(endA), "Consecutive endB without sync must NOT invalidate endA")
            XCTAssertTrue(g2.shouldEnd(activityId: "card-1", forEndGen: endA))
            XCTAssertTrue(g2.isCurrentEnd(endB))

            let events = OSAllocatedUnfairLock<[String]>(initialState: [])
            let rel = EdgeTunnelOneShotRelease<Int>(handle: 7, invalid: 0) { _ in
                events.withLock { $0.append("release") }
            }
            let t0 = ContinuousClock.now
            await EdgeTunnelBoundedWait.runWithTimeout(timeoutSeconds: 0.18) {
                guard g2.isCurrentEnd(endA), g2.shouldEnd(activityId: "card-1", forEndGen: endA) else { return }
                events.withLock { $0.append("end-start") }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(stubDelayMs)) { c.resume() }
                }
                events.withLock { $0.append("end-done") }
            }
            XCTAssertTrue(rel.releaseOnce())
            XCTAssertFalse(rel.releaseOnce())
            let dt = t0.duration(to: .now)
            let dtSec = Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18
            let log = events.withLock { $0 }
            if expectEndDoneBeforeRelease {
                XCTAssertEqual(log, ["end-start", "end-done", "release"], "Fast cleanup after double endAll must finish end BEFORE release")
                XCTAssertGreaterThanOrEqual(dtSec, 0.04)
            } else {
                XCTAssertEqual(log.first, "end-start", "Slow cleanup after double endAll must start end BEFORE release")
                XCTAssertTrue(log.contains("release"))
                XCTAssertGreaterThanOrEqual(dtSec, 0.14, "Must wait until bounded timeout before release (not <1ms short-circuit)")
                XCTAssertLessThan(dtSec, 0.55)
            }

            // After a new sync + later end, stale endA from the prior epoch MUST be rejected
            _ = g2.beginSync()
            let endLater = g2.beginEndAll()
            XCTAssertFalse(g2.isCurrentEnd(endA), "Prior-epoch endA must be rejected after a newer sync round")
            XCTAssertFalse(g2.shouldEnd(activityId: "card-2", forEndGen: endA))
            XCTAssertTrue(g2.isCurrentEnd(endLater))
        }
    }

    func testTwoTunnelRevokeAllEmitsZeroIntermediateSnapshotAndStopsActivePlusInFlightTogether() async throws {
        // #8047 ①: Stopping 2 active tunnels simultaneously (stopAllTunnels / expireBackgroundGrace / device lock)
        // MUST emit directly 2 -> 0 with ZERO intermediate `1 active` snapshot, so Live Activity teardown holding
        // `bgTask` is never invalidated by a bogus `sync` reservation.
        for trigger in ["stop_all", "grace_expire", "device_lock"] {
            let clock = MutableMonoClock(initial: 100_000)
            let api = MockTunnelAPI()
            let emittedCounts = OSAllocatedUnfairLock<[Int]>(initialState: [])
            let recording = OSAllocatedUnfairLock<Bool>(initialState: false)
            let gate = EdgeTunnelLiveActivityEpochGate()
            let mgr = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 },
                sweepIntervalNs: 60_000_000_000,
                onSnapshot: { snap in
                    guard recording.withLock({ $0 }) else { return }
                    let liveCount = snap.activeTunnels.filter { $0.state == .active }.count
                    emittedCounts.withLock { $0.append(liveCount) }
                    if liveCount == 0 {
                        _ = gate.beginEndAll()
                    } else {
                        _ = gate.beginSync()
                    }
                }
            )

            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-2a-\(trigger)", ttlSec: 300, idleTimeoutSec: 180))
            try await mgr.approve(tunnelId: "tun-2a-\(trigger)")
            await mgr.handleOpenRequested(makeOpenRequest(id: "tun-2b-\(trigger)", ttlSec: 300, idleTimeoutSec: 180))
            try await mgr.approve(tunnelId: "tun-2b-\(trigger)")
            let before = await mgr.currentSnapshot
            XCTAssertEqual(before.activeTunnels.count, 2)

            if trigger == "grace_expire" {
                let bg = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: true, isAppUnlocked: true, edgeEnabled: true)
                await mgr.updateGate(bg, backgroundGraceDeadlineMonoMs: 125_000)
            }

            _ = gate.beginSync()
            let endA = gate.beginEndAll()
            recording.withLock { $0 = true }
            switch trigger {
            case "stop_all":
                await mgr.stopAllTunnels(reason: "user_stopped")
            case "grace_expire":
                await mgr.expireBackgroundGrace()
            default:
                let locked = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: false, isAppUnlocked: true, edgeEnabled: true)
                await mgr.updateGate(locked, backgroundGraceDeadlineMonoMs: nil)
            }
            recording.withLock { $0 = false }

            let counts = emittedCounts.withLock { $0 }
            XCTAssertFalse(counts.contains(1), "\(trigger) MUST NOT emit intermediate 1-active snapshot (got \(counts))")
            XCTAssertEqual(counts.last, 0, "\(trigger) must emit final 0-active snapshot (got \(counts))")
            XCTAssertTrue(gate.isCurrentEnd(endA), "endA holding bgTask MUST remain valid after bulk revoke (\(trigger))")

            let events = OSAllocatedUnfairLock<[String]>(initialState: [])
            let rel = EdgeTunnelOneShotRelease<Int>(handle: 9, invalid: 0) { _ in
                events.withLock { $0.append("release") }
            }
            await EdgeTunnelBoundedWait.runWithTimeout(timeoutSeconds: 0.5) {
                guard gate.isCurrentEnd(endA), gate.shouldEnd(activityId: "card-2", forEndGen: endA) else { return }
                events.withLock { $0.append("end-start") }
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { c.resume() }
                }
                events.withLock { $0.append("end-done") }
            }
            XCTAssertTrue(rel.releaseOnce())
            XCTAssertEqual(events.withLock { $0 }, ["end-start", "end-done", "release"], "Dismissal must complete BEFORE bgTask release (\(trigger))")
            await mgr.invalidate()
        }

        // #8047 ②: Unified `stopAllTunnels` (used by BOTH top banner and Lock Screen Stop) with 1 active + 1 in-flight
        // opening tunnel revokes BOTH immediately and prevents the in-flight tunnel from activating.
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-active-1"))
        try await mgr.approve(tunnelId: "tun-active-1")
        let activeSnap = await mgr.currentSnapshot
        XCTAssertEqual(activeSnap.activeTunnels.count, 1)

        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-opening-2"))
        api.onWsOpenHook.withLock {
            $0 = {
                await mgr.stopAllTunnels(reason: "user_stopped")
            }
        }
        do {
            try await mgr.approve(tunnelId: "tun-opening-2")
            XCTFail("In-flight opening tunnel must fail closed when unified stopAllTunnels fires")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }
        let finalSnap = await mgr.currentSnapshot
        XCTAssertTrue(finalSnap.activeTunnels.isEmpty, "Unified stopAllTunnels must close active tunnel AND abort establishing tunnel")
        XCTAssertTrue(finalSnap.pendingRequests.isEmpty)

        // #8049 reverse control: while an older teardown `oldEnd` is still in flight, an independent new round
        // starts a fresh Live Activity ("new-round-card"). When `oldEnd` iterates or finishes, it MUST NOT kill
        // "new-round-card", which must remain alive!
        let revGate = EdgeTunnelLiveActivityEpochGate()
        let oldEnd = revGate.beginEndAll()
        let endedIds = OSAllocatedUnfairLock<[String]>(initialState: [])
        let oldEndTask = Task {
            await EdgeTunnelBoundedWait.runWithTimeout(timeoutSeconds: 0.5) {
                try? await Task.sleep(for: .milliseconds(80))
                guard revGate.isCurrentEnd(oldEnd) else { return }
                for id in ["old-card", "new-round-card"] {
                    guard revGate.shouldEnd(activityId: id, forEndGen: oldEnd) else { continue }
                    endedIds.withLock { $0.append(id) }
                }
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        let newRoundSync = revGate.beginSync()
        XCTAssertTrue(revGate.registerStartedActivity(id: "new-round-card", for: newRoundSync))
        await oldEndTask.value
        XCTAssertFalse(endedIds.withLock { $0.contains("new-round-card") }, "In-flight oldEnd MUST NOT kill independent new round's card (#8049)")
        XCTAssertTrue(revGate.isCurrentSync(newRoundSync), "New round's card must remain current after oldEnd completes")

        // #8053 same-card ending race: old card "A" has entered `await end()` while STILL listed as `.active` by
        // ActivityKit (`hideAtStart == false`). A new round arrives before `end("A")` resolves. Because `beginEnding`
        // marked "A" as retiring, `sync` MUST NOT reuse "A" (filters `!isEnding("A")`) and instead requests fresh "B";
        // when `end("A")` finishes, "B" remains alive in the visible activity list!
        for hideAtStart in [true, false] {
            let g3 = EdgeTunnelLiveActivityEpochGate()
            let visible = OSAllocatedUnfairLock<[String]>(initialState: ["A"])
            let oldEnd3 = g3.beginEndAll()
            let releaseEndA = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            let endStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
            let endATask = Task {
                guard g3.isCurrentEnd(oldEnd3) else { return }
                for id in visible.withLock({ $0 }) {
                    guard g3.beginEnding(activityId: id, forEndGen: oldEnd3) else { continue }
                    if hideAtStart {
                        visible.withLock { $0.removeAll { $0 == id } }
                    }
                    endStarted.withLock { $0 = true }
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        releaseEndA.withLock { $0 = c }
                    }
                    visible.withLock { $0.removeAll { $0 == id } }
                }
            }
            try await waitUntil(timeoutMs: 1_000) { endStarted.withLock { $0 } && releaseEndA.withLock { $0 != nil } }

            // New round arrives while A.end() is still in flight (and A may still appear in `visible`!)
            let newGen = g3.beginSync()
            let reusable = visible.withLock { $0 }.filter { !g3.isEnding(activityId: $0) }
            XCTAssertTrue(reusable.isEmpty, "Ending card A MUST NOT be reusable (hideAtStart=\(hideAtStart))")
            visible.withLock { $0.append("B") }
            XCTAssertTrue(g3.registerStartedActivity(id: "B", for: newGen))

            // Complete A.end() -> A is removed, B MUST remain visible!
            releaseEndA.withLock { c -> CheckedContinuation<Void, Never>? in
                let cur = c
                c = nil
                return cur
            }?.resume()
            await endATask.value
            XCTAssertEqual(visible.withLock { $0 }, ["B"], "New round card B MUST survive after A.end() finishes (hideAtStart=\(hideAtStart))")
            XCTAssertTrue(g3.isCurrentSync(newGen))
            XCTAssertFalse(g3.isEnding(activityId: "B"))
        }
        await mgr.invalidate()
    }

    func testPublicEgressDefaultOffPreservesWifiUnavailableAndBlocksPublicTargetsOnWifi() async throws {
        // Default `allowPublicEgress == false`: cellular (no Wi-Fi) immediately denies `edge_wifi_unavailable`
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let cellMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .denied,
            networkEpoch: "net-A",
            wifiInfo: nil,
            pairingEpoch: "pe-1",
            dialer: dialer,
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await cellMgr.handleOpenRequested(makeOpenRequest(id: "tun-cell-default-off"))
        try await waitUntil(timeoutMs: 1_000) { !api.acceptCalls.isEmpty }
        XCTAssertEqual(api.acceptCalls.last?.body.decision, "deny")
        XCTAssertEqual(api.acceptCalls.last?.body.errorCode, EdgeErrorCode.edgeWifiUnavailable.rawValue)
        let cellSnap = await cellMgr.currentSnapshot
        XCTAssertTrue(cellSnap.pendingRequests.isEmpty)
        XCTAssertFalse(cellSnap.allowPublicEgress)
        await cellMgr.invalidate()

        // Wi-Fi with default OFF: opt-in public approval fails closed; plain LAN approval blocks public targets
        let wifiApi = MockTunnelAPI()
        let wifiDialer = FakeTunnelDialer()
        let wifiMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: wifiApi,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            dialer: wifiDialer,
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await wifiMgr.handleOpenRequested(makeOpenRequest(id: "tun-wifi-default-off"))
        do {
            try await wifiMgr.approve(tunnelId: "tun-wifi-default-off", allowPublicEgress: true)
            XCTFail("Public opt-in must fail closed when Layer-1 master switch is OFF")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }
        try await wifiMgr.approve(tunnelId: "tun-wifi-default-off")
        XCTAssertEqual(wifiApi.acceptCalls.last?.body.egressMode, "lan_only")
        for (idx, pubHost) in [("1.1.1.1", "ipv4"), ("2606:4700:4700::1111", "ipv6")].enumerated() {
            let sid = UInt32(idx + 1)
            let p = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: pubHost.0, port: 443, hostType: pubHost.1))
            await wifiMgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: sid, payload: p).encode(), tunnelId: "tun-wifi-default-off")
        }
        try await waitUntil(timeoutMs: 1_000) {
            (wifiApi.lastWs?.decodedSentFrames().filter { $0.type == .openErr }.count ?? 0) == 2
        }
        XCTAssertEqual(wifiDialer.dialCalls.withLock { $0 }, 0)
        await wifiMgr.invalidate()
    }

    func testPublicOnlyCellularOptInACLsDnsRebindingAndVpnLockdown() async throws {
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let dnsOverride = OSAllocatedUnfairLock<[EdgeResolvedAddress]>(initialState: [
            EdgeResolvedAddress(address: "1.1.1.1", family: 4),
            EdgeResolvedAddress(address: "8.8.8.8", family: 4),
        ])
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .denied, // Cellular public_only does NOT require Local Network permission (§2.2)
            networkEpoch: "net-A",
            wifiInfo: nil,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: dialer,
            forbiddenPorts: { [4713, 4714] },
            localInterfaceIps: { ["10.200.1.5", "198.51.100.9", "203.0.113.5", "1.2.3.4"] }, // includes synthetic cellular self IP "1.2.3.4"
            systemDnsResolver: { _ in dnsOverride.withLock { $0 } },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        // Explicit LAN dnsServer on cellular public_only MUST be denied immediately with `edge_bad_request` (#8083 #3/#4)
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-cell-bad-dns", dnsServer: "192.168.31.1"))
        try await waitUntil(timeoutMs: 1_000) { !api.acceptCalls.isEmpty }
        XCTAssertEqual(api.acceptCalls.last?.body.decision, "deny")
        XCTAssertEqual(api.acceptCalls.last?.body.errorCode, EdgeErrorCode.edgeBadRequest.rawValue)

        // Valid cellular open enters pending_approval with mode .publicOnly and allowedSubnet == nil
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-cell-ok"))
        let pendingSnap = await mgr.currentSnapshot
        XCTAssertEqual(pendingSnap.pendingRequests.count, 1)
        XCTAssertEqual(pendingSnap.pendingModes["tun-cell-ok"], .publicOnly)

        try await mgr.approve(tunnelId: "tun-cell-ok")
        XCTAssertEqual(api.acceptCalls.last?.body.egressMode, "public_only")
        XCTAssertNil(api.acceptCalls.last?.body.allowedSubnet)
        let activeSnap = await mgr.currentSnapshot
        XCTAssertEqual(activeSnap.activeTunnels.first?.egressMode, .publicOnly)
        XCTAssertNil(activeSnap.activeTunnels.first?.allowedSubnet)

        // All blocked destinations in public_only (loopback, metadata, CGNAT, Fake-IP, RFC1918/ULA, multicast,
        // broadcast, IPv4-mapped IPv6, ambiguous IP, own cellular IP, forbiddenPort, localhost, .local)
        let blocked: [(String, Int, String)] = [
            ("127.0.0.1", 80, "ipv4"),
            ("::1", 80, "ipv6"),
            ("169.254.169.254", 80, "ipv4"),
            ("fd00:ec2::254", 80, "ipv6"),
            ("100.64.0.1", 80, "ipv4"),
            ("198.18.0.1", 80, "ipv4"),
            ("10.0.0.1", 80, "ipv4"),
            ("192.168.31.10", 22, "ipv4"),
            ("172.16.0.1", 80, "ipv4"),
            ("fd00::10", 22, "ipv6"),
            ("224.0.0.1", 80, "ipv4"),
            ("255.255.255.255", 80, "ipv4"),
            ("::ffff:1.1.1.1", 443, "ipv6"),
            ("0177.0.0.1", 80, "ipv4"),
            ("1.2.3.4", 443, "ipv4"), // phone's own cellular IP (#8083 #2)
            ("1.1.1.1", 4714, "ipv4"), // forbidden paired Mac control port
            ("localhost", 80, "domain"),
            ("sub.localhost", 80, "domain"),
            ("printer.local", 9100, "domain"), // .local rejected in public_only (#8083 #3)
        ]
        var nextSid: UInt32 = 1
        for b in blocked {
            let p = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: b.0, port: b.1, hostType: b.2))
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: nextSid, payload: p).encode(), tunnelId: "tun-cell-ok")
            nextSid += 1
        }
        // Full-set DNS rebinding defense (#8083 #3): mixed [1.1.1.1, 198.18.0.5] and [1.1.1.1, 192.168.1.1] MUST fail entire OPEN!
        dnsOverride.withLock {
            $0 = [EdgeResolvedAddress(address: "1.1.1.1", family: 4), EdgeResolvedAddress(address: "198.18.0.5", family: 4)]
        }
        let rebind1 = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "fakeip.example.com", port: 443, hostType: "domain"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: nextSid, payload: rebind1).encode(), tunnelId: "tun-cell-ok")
        nextSid += 1

        dnsOverride.withLock {
            $0 = [EdgeResolvedAddress(address: "1.1.1.1", family: 4), EdgeResolvedAddress(address: "192.168.1.1", family: 4)]
        }
        let rebind2 = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "privrebind.example.com", port: 443, hostType: "domain"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: nextSid, payload: rebind2).encode(), tunnelId: "tun-cell-ok")
        nextSid += 1

        let expectedBlockedCount = blocked.count + 2
        try await waitUntil(timeoutMs: 1_500) {
            (api.lastWs?.decodedSentFrames().filter { $0.type == .openErr }.count ?? 0) == expectedBlockedCount
        }
        XCTAssertEqual(dialer.dialCalls.withLock { $0 }, 0, "Zero blocked/rebound public_only targets may dial")

        // Allowed public IPv4, public IPv6, and clean public domain -> all dial with `requireWifi == false`
        let okV4 = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "1.1.1.1", port: 443, hostType: "ipv4"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: nextSid, payload: okV4).encode(), tunnelId: "tun-cell-ok")
        nextSid += 1
        try await waitUntil(timeoutMs: 1_000) { dialer.dialCalls.withLock { $0 } == 1 }
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.requireWifi, false)
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.isPublicTarget, true)

        let okV6 = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "2606:4700:4700::1111", port: 443, hostType: "ipv6"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: nextSid, payload: okV6).encode(), tunnelId: "tun-cell-ok")
        nextSid += 1
        try await waitUntil(timeoutMs: 1_000) { dialer.dialCalls.withLock { $0 } == 2 }
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.requireWifi, false)

        dnsOverride.withLock {
            $0 = [EdgeResolvedAddress(address: "1.1.1.1", family: 4), EdgeResolvedAddress(address: "8.8.8.8", family: 4)]
        }
        let okDom = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "api.example.com", port: 443, hostType: "domain"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: nextSid, payload: okDom).encode(), tunnelId: "tun-cell-ok")
        nextSid += 1
        try await waitUntil(timeoutMs: 1_000) { dialer.dialCalls.withLock { $0 } == 3 }
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.pinnedIp, "1.1.1.1")
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.requireWifi, false)

        // VPN lockdown on cellular (wifiInfo == nil) MUST immediately revoke active public_only tunnel (#8083 #1)
        await mgr.updateNetwork(networkEpoch: "net-A", wifiInfo: nil, vpnLockdown: true)
        let lockedSnap = await mgr.currentSnapshot
        XCTAssertTrue(lockedSnap.activeTunnels.isEmpty)
        XCTAssertEqual(lockedSnap.lastCloseReason, "vpn_lockdown")

        // Subsequent cellular request under VPN lockdown MUST be denied `edge_vpn_lockdown`
        let priorAccepts = api.acceptCalls.count
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-cell-vpn-locked"))
        try await waitUntil(timeoutMs: 1_000) { api.acceptCalls.count > priorAccepts }
        XCTAssertEqual(api.acceptCalls.last?.body.errorCode, EdgeErrorCode.edgeVpnLockdown.rawValue)
        await mgr.invalidate()
    }

    func testLanAndPublicWifiOptInRoutingAndHardACLs() async throws {
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let rfcCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let rfcAnswer = OSAllocatedUnfairLock<[EdgeResolvedAddress]>(initialState: [
            EdgeResolvedAddress(address: "1.1.1.1", family: 4)
        ])
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: dialer,
            forbiddenPorts: { [4713, 4714] },
            localInterfaceIps: { ["192.168.31.42"] },
            dnsResolver: { _, _ in
                rfcCalls.withLock { $0 += 1 }
                return rfcAnswer.withLock { $0 }
            },
            systemDnsResolver: { _ in
                XCTFail("Wi-Fi RFC 1035 DNS should be preferred first when gateway/Wi-Fi DNS is present")
                return []
            },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-wifi-both"))
        try await mgr.approve(tunnelId: "tun-wifi-both", allowPublicEgress: true)
        XCTAssertEqual(api.acceptCalls.last?.body.egressMode, "lan_and_public")
        XCTAssertEqual(api.acceptCalls.last?.body.allowedSubnet, "192.168.31.0/24")

        // 1) Active Wi-Fi LAN IP -> dials bound to physical Wi-Fi (`requireWifi == true`)
        let lanOpen = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: lanOpen).encode(), tunnelId: "tun-wifi-both")
        try await waitUntil(timeoutMs: 1_000) { dialer.dialCalls.withLock { $0 } == 1 }
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.requireWifi, true)
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.isPublicTarget, false)

        // 2) Public unicast IP -> dials via default route (`requireWifi == false`)
        let pubOpen = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "1.1.1.1", port: 443, hostType: "ipv4"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 2, payload: pubOpen).encode(), tunnelId: "tun-wifi-both")
        try await waitUntil(timeoutMs: 1_000) { dialer.dialCalls.withLock { $0 } == 2 }
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.requireWifi, false)
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.isPublicTarget, true)

        // 3) Out-of-subnet private, loopback, metadata, CGNAT, Fake-IP, own Wi-Fi IP -> ALL blocked (`acl_denied`)
        let blocked: [(String, Int, String)] = [
            ("192.168.99.10", 22, "ipv4"),
            ("10.0.0.5", 22, "ipv4"),
            ("100.64.0.1", 80, "ipv4"),
            ("198.18.0.1", 80, "ipv4"),
            ("127.0.0.1", 80, "ipv4"),
            ("169.254.169.254", 80, "ipv4"),
            ("192.168.31.42", 80, "ipv4"),
            ("1.1.1.1", 4714, "ipv4"),
        ]
        var sid: UInt32 = 3
        for b in blocked {
            let p = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: b.0, port: b.1, hostType: b.2))
            await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: sid, payload: p).encode(), tunnelId: "tun-wifi-both")
            sid += 1
        }
        // Mixed DNS rebinding [1.1.1.1, 10.0.0.5] (out-of-subnet private) -> ENTIRE OPEN rejected
        rfcAnswer.withLock {
            $0 = [EdgeResolvedAddress(address: "1.1.1.1", family: 4), EdgeResolvedAddress(address: "10.0.0.5", family: 4)]
        }
        let badDom = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "mixed.example.com", port: 443, hostType: "domain"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: sid, payload: badDom).encode(), tunnelId: "tun-wifi-both")
        sid += 1
        try await waitUntil(timeoutMs: 1_500) {
            (api.lastWs?.decodedSentFrames().filter { $0.type == .openErr }.count ?? 0) == blocked.count + 1
        }
        XCTAssertEqual(dialer.dialCalls.withLock { $0 }, 2)
        XCTAssertEqual(rfcCalls.withLock { $0 }, 1)

        // Clean public domain via Wi-Fi RFC 1035 -> dials default route (`requireWifi == false`)
        rfcAnswer.withLock { $0 = [EdgeResolvedAddress(address: "1.1.1.1", family: 4)] }
        let goodPubDom = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "pub.example.com", port: 443, hostType: "domain"))
        await mgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: sid, payload: goodPubDom).encode(), tunnelId: "tun-wifi-both")
        sid += 1
        try await waitUntil(timeoutMs: 1_000) { dialer.dialCalls.withLock { $0 } == 3 }
        XCTAssertEqual(dialer.lastTarget.withLock { $0 }?.requireWifi, false)
        XCTAssertEqual(rfcCalls.withLock { $0 }, 2)
        await mgr.invalidate()
    }

    func testMasterSwitchDisableRevokesPublicTunnelsSparesLanOnlyAndBlocksStaleCycles() async throws {
        // #8076 §0.1, #8081 ①, #8083 #5:
        // 1) Turning master switch OFF immediately revokes `lan_and_public` while leaving `lan_only` active & untouched!
        let clock = MutableMonoClock(initial: 100_000)
        let api = MockTunnelAPI()
        let dialer = FakeTunnelDialer()
        let mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: dialer,
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )

        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-lan-keep"))
        try await mgr.approve(tunnelId: "tun-lan-keep", allowPublicEgress: false)
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-pub-revoke"))
        try await mgr.approve(tunnelId: "tun-pub-revoke", allowPublicEgress: true)
        let bothActiveSnap = await mgr.currentSnapshot
        XCTAssertEqual(bothActiveSnap.activeTunnels.count, 2)

        let epochBeforeOff = await mgr.currentSnapshot.publicEgressEpoch
        await mgr.updateAllowPublicEgress(false)
        let snapAfterOff = await mgr.currentSnapshot
        XCTAssertEqual(snapAfterOff.activeTunnels.map(\.tunnelId), ["tun-lan-keep"], "Disabling public egress MUST revoke public tunnel while sparing lan_only")
        XCTAssertEqual(snapAfterOff.lastCloseReason, "egress_disabled")
        XCTAssertGreaterThan(snapAfterOff.publicEgressEpoch, epochBeforeOff)

        // 2) Pending Wi-Fi tunnel: user ticked checkbox at `epochBeforeOff`, master switch cycled OFF -> ON;
        //    stale delayed tap with `expectedPublicEgressEpoch == epochBeforeOff` MUST be rejected (#8081 ①),
        //    while pure `lan_only` approval still succeeds!
        await mgr.updateAllowPublicEgress(true)
        let snapReEnabled = await mgr.currentSnapshot
        let epochBeforeCycle = snapReEnabled.publicEgressEpoch
        await mgr.handleOpenRequested(makeOpenRequest(id: "tun-wifi-pending-cycle"))
        await mgr.updateAllowPublicEgress(false)
        await mgr.updateAllowPublicEgress(true)
        do {
            try await mgr.approve(
                tunnelId: "tun-wifi-pending-cycle",
                allowPublicEgress: true,
                expectedPublicEgressEpoch: epochBeforeCycle
            )
            XCTFail("Delayed tap carrying pre-OFF->ON publicEgressEpoch MUST fail closed (#8081 ①)")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch)
        }
        // Pure lan_only approval of the same pending Wi-Fi request still works
        try await mgr.approve(tunnelId: "tun-wifi-pending-cycle", allowPublicEgress: false)
        let afterLanOnlySnap = await mgr.currentSnapshot
        XCTAssertEqual(afterLanOnlySnap.activeTunnels.count, 2)
        await mgr.invalidate()

        // 3) In-flight approve (both during /accept AND during WS open): master switch OFF -> ON MUST prevent activation (#8081 ①, #8083 #5)
        for phase in ["during_accept", "during_ws_open"] {
            let api2 = MockTunnelAPI()
            let mgr2 = EdgeTunnelManager(
                deviceId: "dev-1",
                api: api2,
                gate: openGate(),
                localNetwork: .granted,
                networkEpoch: "net-A",
                wifiInfo: sampleWifi,
                pairingEpoch: "pe-1",
                allowPublicEgress: true,
                dialer: FakeTunnelDialer(),
                localInterfaceIps: { ["192.168.31.42"] },
                bootMonoMs: { try clock.now() },
                wallNowMs: { 50_000 },
                sweepIntervalNs: 60_000_000_000
            )
            let hook: @Sendable () async -> Void = {
                await mgr2.updateAllowPublicEgress(false)
                await mgr2.updateAllowPublicEgress(true)
            }
            if phase == "during_accept" {
                api2.onAcceptHook.withLock { $0 = hook }
            } else {
                api2.onWsOpenHook.withLock { $0 = hook }
            }
            await mgr2.handleOpenRequested(makeOpenRequest(id: "tun-inflight-\(phase)"))
            do {
                try await mgr2.approve(tunnelId: "tun-inflight-\(phase)", allowPublicEgress: true)
                XCTFail("In-flight public approval (\(phase)) across OFF->ON switch cycle MUST fail closed")
            } catch let err as EdgeFailure {
                XCTAssertEqual(err.code, .edgeStaleEpoch)
            }
            let inFlightSnap = await mgr2.currentSnapshot
            XCTAssertTrue(inFlightSnap.activeTunnels.isEmpty)
            await mgr2.invalidate()
        }

        // 4) Network change (Wi-Fi -> Cellular) MUST immediately revoke active tunnel (never silently morph)
        let api3 = MockTunnelAPI()
        let mgr3 = EdgeTunnelManager(
            deviceId: "dev-1",
            api: api3,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await mgr3.handleOpenRequested(makeOpenRequest(id: "tun-morph-check"))
        try await mgr3.approve(tunnelId: "tun-morph-check", allowPublicEgress: true)
        await mgr3.updateNetwork(networkEpoch: "net-cell-B", wifiInfo: nil)
        let morphSnap = await mgr3.currentSnapshot
        XCTAssertTrue(morphSnap.activeTunnels.isEmpty)
        XCTAssertEqual(morphSnap.lastCloseReason, "network_changed")
        await mgr3.invalidate()
    }

    func testBidirectionalBackwardCompatibilityWithOlderDaemonOmittingEgressMode() async throws {
        // #8081 ③, #8083 #4: Older v1.8.8 Daemon omits `egressMode` in `/accept` reply.
        let clock = MutableMonoClock(initial: 100_000)

        // 1) Cellular `public_only` against old Daemon omitting `egressMode` -> MUST fail closed (never display public approved!)
        let oldApiCell = MockTunnelAPI()
        oldApiCell.overrideReplyEgressMode.withLock { $0 = .some(nil) }
        let cellMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: oldApiCell,
            gate: openGate(),
            localNetwork: .denied,
            networkEpoch: "net-A",
            wifiInfo: nil,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await cellMgr.handleOpenRequested(makeOpenRequest(id: "tun-old-daemon-cell"))
        do {
            try await cellMgr.approve(tunnelId: "tun-old-daemon-cell")
            XCTFail("public_only MUST fail closed when older Daemon omits egressMode")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeConflict)
        }
        let oldCellSnap = await cellMgr.currentSnapshot
        XCTAssertTrue(oldCellSnap.activeTunnels.isEmpty)
        await cellMgr.invalidate()

        // 2) Wi-Fi `lan_and_public` against old Daemon omitting `egressMode` -> MUST downgrade strictly to `.lanOnly`!
        let oldApiWifi = MockTunnelAPI()
        oldApiWifi.overrideReplyEgressMode.withLock { $0 = .some(nil) }
        let dialerWifi = FakeTunnelDialer()
        let wifiMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: oldApiWifi,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: dialerWifi,
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await wifiMgr.handleOpenRequested(makeOpenRequest(id: "tun-old-daemon-wifi"))
        try await wifiMgr.approve(tunnelId: "tun-old-daemon-wifi", allowPublicEgress: true)
        let downgradedSnap = await wifiMgr.currentSnapshot
        XCTAssertEqual(downgradedSnap.activeTunnels.first?.egressMode, .lanOnly, "Missing server egressMode MUST downgrade lan_and_public to lan_only")
        XCTAssertEqual(downgradedSnap.activeTunnels.first?.egressMode.displayScope(allowedSubnet: downgradedSnap.activeTunnels.first?.allowedSubnet), "192.168.31.0/24")

        // Public target MUST be rejected after downgrade, while LAN target still works
        let pubOpen = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "1.1.1.1", port: 443, hostType: "ipv4"))
        await wifiMgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 1, payload: pubOpen).encode(), tunnelId: "tun-old-daemon-wifi")
        try await waitUntil(timeoutMs: 1_000) {
            (oldApiWifi.lastWs?.decodedSentFrames().filter { $0.type == .openErr }.count ?? 0) == 1
        }
        XCTAssertEqual(dialerWifi.dialCalls.withLock { $0 }, 0)

        let lanOpen = try JSONEncoder().encode(EdgeTunnelOpenPayload(host: "192.168.31.10", port: 22, hostType: "ipv4"))
        await wifiMgr.handleIncomingBinaryFrame(try EdgeTunnelMuxFrame(type: .open, streamId: 2, payload: lanOpen).encode(), tunnelId: "tun-old-daemon-wifi")
        try await waitUntil(timeoutMs: 1_000) { dialerWifi.dialCalls.withLock { $0 } == 1 }
        await wifiMgr.invalidate()

        // 3) Server attempting unauthorized escalation (`lan_only` request -> server replies `public_only`) -> MUST fail closed!
        let rogueApi = MockTunnelAPI()
        rogueApi.overrideReplyEgressMode.withLock { $0 = .some("public_only") }
        let rogueMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: rogueApi,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await rogueMgr.handleOpenRequested(makeOpenRequest(id: "tun-rogue-escalate"))
        do {
            try await rogueMgr.approve(tunnelId: "tun-rogue-escalate", allowPublicEgress: false)
            XCTFail("Server escalation beyond lan_only MUST fail closed")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeConflict)
        }
        let rogueSnap = await rogueMgr.currentSnapshot
        XCTAssertTrue(rogueSnap.activeTunnels.isEmpty)
        XCTAssertEqual(rogueSnap.lastCloseReason, "egress_mode_mismatch")
        XCTAssertNotNil(EdgeTunnelCloseNotice.message(forCloseReason: rogueSnap.lastCloseReason))
        await rogueMgr.invalidate()

        // 4) Real v1.8.8 Daemon HTTP 400 on `public_only` (allowedSubnet: null) vs LAN HTTP 400 vs 500 vs revoked-during-accept (#8084, #8093, #8104, #8105)
        let http400CellApi = MockTunnelAPI()
        http400CellApi.overrideAcceptError.withLock { $0 = APIError.http(status: 400, message: "allowedSubnet required") }
        let http400CellMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: http400CellApi,
            gate: openGate(),
            localNetwork: .denied,
            networkEpoch: "net-A",
            wifiInfo: nil,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        let seqBefore400 = await http400CellMgr.currentSnapshot.closeEventSeq
        await http400CellMgr.handleOpenRequested(makeOpenRequest(id: "tun-pub-400"))
        do {
            try await http400CellMgr.approve(tunnelId: "tun-pub-400")
            XCTFail("public_only HTTP 400 MUST fail closed")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeBadRequest)
        }
        let snapAfter400 = await http400CellMgr.currentSnapshot
        XCTAssertTrue(snapAfter400.activeTunnels.isEmpty)
        XCTAssertEqual(snapAfter400.lastCloseReason, "public_egress_rejected")
        XCTAssertGreaterThan(snapAfter400.closeEventSeq, seqBefore400)
        let msg400 = EdgeTunnelCloseNotice.message(forCloseReason: snapAfter400.lastCloseReason)
        XCTAssertNotNil(msg400)
        XCTAssertTrue(msg400?.contains("未获授权") == true)
        XCTAssertTrue(msg400?.contains("参数") == true, "Must not assert every HTTP 400 is solely an older Daemon version (#8093/#8104)")
        await http400CellMgr.invalidate()

        // Control: LAN_ONLY HTTP 400 MUST record `accept_failed` (NOT `public_egress_rejected`)
        let http400LanApi = MockTunnelAPI()
        http400LanApi.overrideAcceptError.withLock { $0 = APIError.http(status: 400, message: "bad request") }
        let http400LanMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: http400LanApi,
            gate: openGate(),
            localNetwork: .granted,
            networkEpoch: "net-A",
            wifiInfo: sampleWifi,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            localInterfaceIps: { ["192.168.31.42"] },
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await http400LanMgr.handleOpenRequested(makeOpenRequest(id: "tun-lan-400"))
        do {
            try await http400LanMgr.approve(tunnelId: "tun-lan-400", allowPublicEgress: false)
            XCTFail("LAN HTTP 400 must fail")
        } catch {
            // expected
        }
        let lan400Snap = await http400LanMgr.currentSnapshot
        XCTAssertEqual(lan400Snap.lastCloseReason, "accept_failed")
        XCTAssertNil(EdgeTunnelCloseNotice.message(forCloseReason: lan400Snap.lastCloseReason))
        await http400LanMgr.invalidate()

        // Control: public_only HTTP 500 MUST record `accept_failed` (NOT `public_egress_rejected`)
        let http500CellApi = MockTunnelAPI()
        http500CellApi.overrideAcceptError.withLock { $0 = APIError.http(status: 500, message: "internal") }
        let http500CellMgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: http500CellApi,
            gate: openGate(),
            localNetwork: .denied,
            networkEpoch: "net-A",
            wifiInfo: nil,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        await http500CellMgr.handleOpenRequested(makeOpenRequest(id: "tun-pub-500"))
        do {
            try await http500CellMgr.approve(tunnelId: "tun-pub-500")
            XCTFail("public_only HTTP 500 must fail")
        } catch {
            // expected
        }
        let cell500Snap = await http500CellMgr.currentSnapshot
        XCTAssertEqual(cell500Snap.lastCloseReason, "accept_failed")
        await http500CellMgr.invalidate()

        // Control (#8105): Late HTTP 400 arriving AFTER local revocation (master switch OFF mid-accept) MUST NOT
        // emit a false-positive `public_egress_rejected` notice!
        let revoked400Api = MockTunnelAPI()
        revoked400Api.overrideAcceptError.withLock { $0 = APIError.http(status: 400, message: "allowedSubnet required") }
        let revoked400Mgr = EdgeTunnelManager(
            deviceId: "dev-1",
            api: revoked400Api,
            gate: openGate(),
            localNetwork: .denied,
            networkEpoch: "net-A",
            wifiInfo: nil,
            pairingEpoch: "pe-1",
            allowPublicEgress: true,
            dialer: FakeTunnelDialer(),
            bootMonoMs: { try clock.now() },
            wallNowMs: { 50_000 },
            sweepIntervalNs: 60_000_000_000
        )
        revoked400Api.onAcceptHook.withLock {
            $0 = {
                await revoked400Mgr.updateAllowPublicEgress(false)
            }
        }
        await revoked400Mgr.handleOpenRequested(makeOpenRequest(id: "tun-revoked-400"))
        do {
            try await revoked400Mgr.approve(tunnelId: "tun-revoked-400")
            XCTFail("Revoked-during-accept must fail closed")
        } catch let err as EdgeFailure {
            XCTAssertEqual(err.code, .edgeStaleEpoch, "Late 400 after revocation must throw edgeStaleEpoch, not false-positive 400")
        }
        let revoked400Snap = await revoked400Mgr.currentSnapshot
        XCTAssertEqual(revoked400Snap.lastCloseReason, "egress_disabled", "Late 400 after revocation must NOT overwrite closeReason with public_egress_rejected")
        XCTAssertNil(EdgeTunnelCloseNotice.message(forCloseReason: revoked400Snap.lastCloseReason))
        await revoked400Mgr.invalidate()

        // 5) Out-of-sheet notice retention across unrelated B approval & explicit dismiss (#8105, #8110):
        //    A fails (400 or missing egressMode) while B's sheet covers root -> user approves B -> returns to root ->
        //    A's unacknowledged notice MUST remain visible until user explicitly taps "知道了" (`dismiss()`).
        for reason in ["public_egress_rejected", "egress_unsupported"] {
            for flow in ["no_B", "B_dismissed", "B_approved"] {
                var tracker = EdgeTunnelNoticeTracker()
                tracker.willApprove(tunnelId: "A")
                tracker.applySnapshot(EdgeTunnelSnapshot(
                    lastCloseReason: reason,
                    lastClosedTunnelId: "A",
                    closeEventSeq: 1
                ))
                let expectedMsg = EdgeTunnelCloseNotice.message(forCloseReason: reason)
                XCTAssertEqual(tracker.tunnelNotice, expectedMsg)
                XCTAssertEqual(tracker.tunnelNoticeTunnelId, "A")

                if flow == "B_approved" {
                    tracker.willApprove(tunnelId: "B")
                    XCTAssertEqual(tracker.tunnelNotice, expectedMsg, "Approving unrelated B MUST NOT clear A's unread notice (\(reason))")
                }
                // Return to root after B succeeds or is dismissed
                tracker.applySnapshot(EdgeTunnelSnapshot(
                    lastCloseReason: reason,
                    lastClosedTunnelId: "A",
                    closeEventSeq: 1
                ))
                XCTAssertEqual(tracker.tunnelNotice, expectedMsg, "A's notice must still be visible back on root (\(reason)/\(flow))")

                // Explicit tap on "知道了" clears notice
                tracker.dismiss()
                XCTAssertNil(tracker.tunnelNotice)
                XCTAssertNil(tracker.tunnelNoticeTunnelId)
            }
        }
        // Control: retrying the SAME tunnelId ("A") clears A's prior notice
        var retryTracker = EdgeTunnelNoticeTracker()
        retryTracker.applySnapshot(EdgeTunnelSnapshot(lastCloseReason: "public_egress_rejected", lastClosedTunnelId: "A", closeEventSeq: 1))
        XCTAssertNotNil(retryTracker.tunnelNotice)
        retryTracker.willApprove(tunnelId: "A")
        XCTAssertNil(retryTracker.tunnelNotice)

        // 6) #8114 cross-tunnel attribution guard & delayed fallback after acknowledgement:
        for reason in ["public_egress_rejected", "egress_unsupported"] {
            let snapA = EdgeTunnelSnapshot(lastCloseReason: reason, lastClosedTunnelId: "A", closeEventSeq: 1)
            let expectedA = EdgeTunnelCloseNotice.message(forCloseReason: reason)!

            // 6a) Delayed fallback for A arriving AFTER user already tapped "知道了" MUST NOT resurface A's notice!
            var delayed = EdgeTunnelNoticeTracker()
            delayed.applySnapshot(snapA)
            XCTAssertEqual(delayed.tunnelNotice, expectedA)
            delayed.dismiss()
            XCTAssertNil(delayed.tunnelNotice)
            delayed.recordApproveFailureFallback(tunnelId: "A", snapshot: snapA, errorMessage: "late A error")
            XCTAssertNil(delayed.tunnelNotice, "Acknowledged A notice MUST NOT resurface on delayed fallback (\(reason))")

            // 6b) A's notice dismissed -> B fails with generic error BEFORE (and AFTER) B's close snapshot arrives:
            //     MUST NOT attribute A's `lastCloseReason` to B!
            for snapshotFirst in [false, true] {
                var cross = EdgeTunnelNoticeTracker()
                cross.applySnapshot(snapA)
                cross.dismiss()
                cross.willApprove(tunnelId: "B")
                let snapBClosed = EdgeTunnelSnapshot(lastCloseReason: "accept_failed", lastClosedTunnelId: "B", closeEventSeq: 2)
                let currentSnap = snapshotFirst ? snapBClosed : snapA
                if snapshotFirst {
                    cross.applySnapshot(snapBClosed)
                }
                cross.recordApproveFailureFallback(tunnelId: "B", snapshot: currentSnap, errorMessage: "synthetic B")
                if !snapshotFirst {
                    cross.applySnapshot(snapBClosed)
                }
                XCTAssertNotEqual(cross.tunnelNotice, expectedA, "B's generic failure MUST NOT borrow A's \(reason) (snapshotFirst=\(snapshotFirst))")
                XCTAssertEqual(cross.tunnelNotice, "跳板隧道未获授权：synthetic B")
                XCTAssertEqual(cross.tunnelNoticeTunnelId, "B")
            }

            // 6c) Reverse order (#8116/#8120): A's fallback notice appears FIRST -> user taps "知道了" -> A's first close
            //     snapshot arrives later -> MUST NOT resurface A's notice! Controls: unacknowledged A still updates,
            //     retrying A (`willApprove("A")`) allows new notice, and distinct B with same reason still displays!
            var rev = EdgeTunnelNoticeTracker()
            rev.willApprove(tunnelId: "A")
            rev.recordApproveFailureFallback(tunnelId: "A", snapshot: EdgeTunnelSnapshot(), errorMessage: "late fallback A")
            XCTAssertNotNil(rev.tunnelNotice)
            rev.dismiss()
            XCTAssertNil(rev.tunnelNotice)
            rev.applySnapshot(snapA)
            XCTAssertNil(rev.tunnelNotice, "Late close snapshot for already-dismissed A MUST NOT resurface notice (\(reason))")

            // Control: another tunnel B with the same reason still displays cleanly
            let snapB = EdgeTunnelSnapshot(lastCloseReason: reason, lastClosedTunnelId: "B", closeEventSeq: 2)
            rev.applySnapshot(snapB)
            XCTAssertEqual(rev.tunnelNotice, expectedA)
            XCTAssertEqual(rev.tunnelNoticeTunnelId, "B")

            // Control: unacknowledged A fallback still updates on arriving close snapshot
            var unack = EdgeTunnelNoticeTracker()
            unack.willApprove(tunnelId: "A")
            unack.recordApproveFailureFallback(tunnelId: "A", snapshot: EdgeTunnelSnapshot(), errorMessage: "fallback A")
            unack.applySnapshot(snapA)
            XCTAssertEqual(unack.tunnelNotice, expectedA)
            XCTAssertEqual(unack.tunnelNoticeTunnelId, "A")

            // Control: explicit new approval attempt for A clears dismissed state so a new failure displays
            unack.dismiss()
            XCTAssertNil(unack.tunnelNotice)
            unack.willApprove(tunnelId: "A")
            unack.applySnapshot(EdgeTunnelSnapshot(lastCloseReason: reason, lastClosedTunnelId: "A", closeEventSeq: 2))
            XCTAssertEqual(unack.tunnelNotice, expectedA)
        }
    }

    // MARK: - Helpers

    private func waitUntil(timeoutMs: Int, _ predicate: @escaping @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while ContinuousClock.now < deadline {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition after \(timeoutMs)ms")
    }

    private static func countOpenFDs() -> Int {
        var count = 0
        for fd in Int32(0)..<Int32(256) {
            if fcntl(fd, F_GETFD) != -1 { count += 1 }
        }
        return count
    }
}

// MARK: - Test Doubles & Real Loopback Server

private final class MutableMonoClock: @unchecked Sendable {
    private struct State {
        var value: Int64
        var shouldThrow = false
    }
    private let box: OSAllocatedUnfairLock<State>

    init(initial: Int64) {
        self.box = OSAllocatedUnfairLock(initialState: State(value: initial))
    }

    func now() throws -> Int64 {
        try box.withLock { s in
            if s.shouldThrow {
                throw EdgeFailure(.edgeInternalError, localDetail: "simulated clock failure")
            }
            return s.value
        }
    }

    func advance(by delta: Int64) {
        box.withLock { $0.value += delta }
    }

    func set(_ value: Int64) {
        box.withLock { $0.value = value }
    }

    func failNext(_ flag: Bool) {
        box.withLock { $0.shouldThrow = flag }
    }
}

private final class FakeWebSocket: EdgeTunnelWebSocket, @unchecked Sendable {
    private struct State {
        var sent: [Data] = []
        var closeCount = 0
        var lastCloseCode: URLSessionWebSocketTask.CloseCode?
        var closed = false
        var receiveCont: CheckedContinuation<Data, Error>?
    }
    private let box = OSAllocatedUnfairLock(initialState: State())

    var closeCount: Int { box.withLock { $0.closeCount } }
    var lastCloseCode: URLSessionWebSocketTask.CloseCode? { box.withLock { $0.lastCloseCode } }

    func decodedSentFrames() -> [EdgeTunnelMuxFrame] {
        box.withLock { $0.sent }.compactMap { try? EdgeTunnelMuxFrame.decode($0) }
    }

    func sendBinary(_ data: Data) async throws {
        let closed = box.withLock { s -> Bool in
            if s.closed { return true }
            s.sent.append(data)
            return false
        }
        if closed { throw CancellationError() }
    }

    func receiveBinary() async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let closed = box.withLock { s -> Bool in
                if s.closed { return true }
                s.receiveCont = cont
                return false
            }
            if closed { cont.resume(throwing: CancellationError()) }
        }
    }

    func close(code: URLSessionWebSocketTask.CloseCode, reason: String?) {
        let cont = box.withLock { s -> CheckedContinuation<Data, Error>? in
            s.closeCount += 1
            s.lastCloseCode = code
            s.closed = true
            let c = s.receiveCont
            s.receiveCont = nil
            return c
        }
        cont?.resume(throwing: CancellationError())
    }
}

private final class MockTunnelAPI: EdgeTunnelAPI, @unchecked Sendable {
    struct AcceptCall { let tunnelId: String; let body: EdgeTunnelAcceptBody }
    struct WsOpenCall { let tunnelId: String; let attachToken: String; let wsPath: String }

    let onAcceptHook = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    let onWsOpenHook = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    let overrideWsPath = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// `nil` = echo `body.egressMode`; `.some(nil)` = simulate old v1.8.8 Daemon omitting `egressMode`; `.some(mode)` = force mode.
    let overrideReplyEgressMode = OSAllocatedUnfairLock<String??>(initialState: nil)
    let overrideAcceptError = OSAllocatedUnfairLock<Error?>(initialState: nil)

    private let state = OSAllocatedUnfairLock<(accepts: [AcceptCall], closes: [String], wsOpens: [WsOpenCall], lastWs: FakeWebSocket?, seq: Int)>(
        initialState: ([], [], [], nil, 0)
    )

    var acceptCalls: [AcceptCall] { state.withLock { $0.accepts } }
    var wsOpenCalls: [WsOpenCall] { state.withLock { $0.wsOpens } }
    var lastWs: FakeWebSocket? { state.withLock { $0.lastWs } }

    func edgeTunnelAccept(tunnelId: String, body: EdgeTunnelAcceptBody) async throws -> EdgeTunnelAcceptReply {
        let seq = state.withLock { s -> Int in
            s.accepts.append(AcceptCall(tunnelId: tunnelId, body: body))
            s.seq += 1
            return s.seq
        }
        let hook = onAcceptHook.withLock { $0 }
        await hook?()
        if let err = overrideAcceptError.withLock({ $0 }) {
            throw err
        }
        let path = overrideWsPath.withLock { $0 } ?? "/edge/tunnel/ws"
        let replyMode: String?
        if let override = overrideReplyEgressMode.withLock({ $0 }) {
            replyMode = override
        } else {
            replyMode = body.egressMode
        }
        return EdgeTunnelAcceptReply(
            ok: true,
            tunnelId: tunnelId,
            attachToken: body.decision == "approve" ? "secret-attach-tok-\(seq)" : nil,
            wsPath: path,
            expiresAt: 1_000_000,
            idleTimeoutSec: 180,
            egressMode: replyMode
        )
    }

    func edgeTunnelClose(tunnelId: String, body: EdgeTunnelCloseBody) async throws -> EdgeTunnelCloseReply {
        state.withLock { $0.closes.append(tunnelId) }
        return EdgeTunnelCloseReply(ok: true)
    }

    func edgeTunnelOpenWebSocket(
        tunnelId: String,
        attachToken: String,
        pairingEpoch: String,
        networkEpoch: String,
        wsPath: String
    ) async throws -> any EdgeTunnelWebSocket {
        let ws = FakeWebSocket()
        state.withLock { s in
            s.wsOpens.append(WsOpenCall(tunnelId: tunnelId, attachToken: attachToken, wsPath: wsPath))
            s.lastWs = ws
        }
        let hook = onWsOpenHook.withLock { $0 }
        await hook?()
        return ws
    }
}

private final class FakeStreamConn: EdgeTunnelStreamConnection, @unchecked Sendable {
    let connectedIp: String
    let connectedPort: Int
    private let cancelledBox = OSAllocatedUnfairLock(initialState: false)
    private let readCont = OSAllocatedUnfairLock<CheckedContinuation<(data: Data, isEOF: Bool), Error>?>(initialState: nil)
    private let pauseWrites: OSAllocatedUnfairLock<Bool>
    private let onCancelCb: @Sendable () -> Void

    init(ip: String, port: Int, pauseWrites: OSAllocatedUnfairLock<Bool>, onCancel: @escaping @Sendable () -> Void) {
        self.connectedIp = ip
        self.connectedPort = port
        self.pauseWrites = pauseWrites
        self.onCancelCb = onCancel
    }

    func write(_ data: Data) async throws {
        while pauseWrites.withLock({ $0 }) {
            if cancelledBox.withLock({ $0 }) { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
        if cancelledBox.withLock({ $0 }) { throw CancellationError() }
    }

    func sendHalfClose() async throws {
        if cancelledBox.withLock({ $0 }) { throw CancellationError() }
    }

    func read(maxLength: Int) async throws -> (data: Data, isEOF: Bool) {
        try await withCheckedThrowingContinuation { cont in
            let cancelled = cancelledBox.withLock { $0 }
            if cancelled {
                cont.resume(throwing: CancellationError())
            } else {
                readCont.withLock { $0 = cont }
            }
        }
    }

    func cancel() {
        let first = cancelledBox.withLock { c -> Bool in
            if c { return false }
            c = true
            return true
        }
        guard first else { return }
        onCancelCb()
        let c = readCont.withLock { r -> CheckedContinuation<(data: Data, isEOF: Bool), Error>? in
            let out = r
            r = nil
            return out
        }
        c?.resume(throwing: CancellationError())
    }
}

private final class FakeTunnelDialer: EdgeTunnelDialer, @unchecked Sendable {
    let dialCalls = OSAllocatedUnfairLock(initialState: 0)
    let pauseWrites = OSAllocatedUnfairLock(initialState: false)
    let lastTarget = OSAllocatedUnfairLock<EdgeTunnelDialTarget?>(initialState: nil)
    private let activeCount = OSAllocatedUnfairLock(initialState: 0)

    func activeConnectionsCount() -> Int { activeCount.withLock { $0 } }

    func dial(
        target: EdgeTunnelDialTarget,
        timeoutSec: TimeInterval,
        onPolicyDenied: @escaping @Sendable () -> Void
    ) async -> Result<any EdgeTunnelStreamConnection, EdgeTunnelOpenErrCode> {
        lastTarget.withLock { $0 = target }
        dialCalls.withLock { $0 += 1 }
        activeCount.withLock { $0 += 1 }
        let counter = activeCount
        let conn = FakeStreamConn(ip: target.pinnedIp, port: target.port, pauseWrites: pauseWrites) {
            counter.withLock { $0 = max(0, $0 - 1) }
        }
        return .success(conn)
    }
}

/// Real loopback TCP server: reads until client sends TCP FIN (`SHUT_WR`), then writes 270 KiB back and closes.
private final class LocalHalfCloseAndLargeReplyTCPServer: @unchecked Sendable {
    static let replySize = 270_000
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.v1b.halfclose.tcp")
    private let conns = OSAllocatedUnfairLock<[NWConnection]>(initialState: [])
    let port: Int

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        self.listener = l
        let sem = DispatchSemaphore(value: 0)
        let portBox = OSAllocatedUnfairLock(initialState: 0)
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
            @Sendable func drainUntilEOF() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, isComplete, err in
                    if err != nil {
                        conn.cancel()
                        return
                    }
                    if isComplete {
                        let reply = Data(repeating: 0x59, count: LocalHalfCloseAndLargeReplyTCPServer.replySize)
                        conn.send(content: reply, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    } else {
                        drainUntilEOF()
                    }
                }
            }
            drainUntilEOF()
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

private final class TunnelRuntimeMockAPI: EdgeBackhaulAPI, @unchecked Sendable {
    let epoch: String
    init(epoch: String) { self.epoch = epoch }
    func edgeRegisterProvider(_ body: EdgeRegisterBody) async throws -> EdgeRegisteredProvider {
        EdgeRegisteredProvider(providerId: "device:dev-1", pairingEpoch: epoch, manifestHash: "mh-1")
    }
    func edgeHeartbeat(_ body: EdgeHeartbeatBody) async throws -> EdgeHeartbeatReply { EdgeHeartbeatReply(ok: true) }
    func edgePendingJobs() async throws -> EdgePendingResponse {
        EdgePendingResponse(snapshot: true, cursor: 10, pairingEpoch: epoch, jobs: [])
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

private final class TunnelDummyExecutor: EdgeCapabilityExecuting, @unchecked Sendable {
    func execute(_ ctx: EdgeExecutionContext, onStep: @escaping @Sendable (EdgeProgressStep) -> Void) async throws -> EdgeExecutionOutput {
        EdgeExecutionOutput(result: ["ok": .bool(true)])
    }
}
