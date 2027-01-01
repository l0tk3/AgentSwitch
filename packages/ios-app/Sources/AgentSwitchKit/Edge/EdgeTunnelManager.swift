import Foundation

// MARK: - Strictly In-Memory Reverse Jump-Host Tunnel Manager (Rev 5 §1–§4)

/// Manages Edge v1b reverse jump-host TCP tunnels strictly in memory on iOS:
/// - **Default OFF / Never auto-approved**: every `tunnel_open_requested` requires explicit foreground user approval.
/// - **Zero persistence**: never touches `EdgePartitionStore`, SQLite, UserDefaults, Keychain, or temp files.
/// - **Zero short-job coupling**: runs on its own `wss://` path and never occupies `EdgeRuntime`'s `canAcceptNewJob` slot.
/// - **Sleep-inclusive monotonic clock (`CLOCK_MONOTONIC_RAW`)**: `assertFresh()` runs synchronously as line 1 of EVERY
///   entry point & callback (ahead of timers, immune to NTP/wall-clock shifts, fail-closed on untrusted clock).
/// - **Non-reusable revocation epochs**: gate close (lock/bg/disable), network change (`A->B->A`), Wi-Fi loss, local network
///   denial, pairingEpoch rotation, Stop tap, or `invalidate()` immediately tear down ALL non-terminal tunnels and reject stale callbacks.
public actor EdgeTunnelManager {
    private final class TunnelStreamRecord {
        let streamId: UInt32
        let conn: any EdgeTunnelStreamConnection
        var sendWindow: Int = EdgeTunnelConstants.initialWindowBytes
        var recvWindow: Int = EdgeTunnelConstants.initialWindowBytes
        var unackedConsumed: Int = 0
        var remoteFinReceived: Bool = false
        var localFinSent: Bool = false
        var isClosed: Bool = false
        var pendingWriteItems: [WriteItem] = []
        var writePumpActive: Bool = false
        var readWaiter: CheckedContinuation<Void, Never>?
        var readerTask: Task<Void, Never>?
        var writerTask: Task<Void, Never>?

        enum WriteItem {
            case data(Data)
            case fin
        }

        init(streamId: UInt32, conn: any EdgeTunnelStreamConnection) {
            self.streamId = streamId
            self.conn = conn
        }
    }

    private final class TunnelRecord {
        let instanceId = UUID()
        let request: EdgeTunnelOpenRequest
        let allowedSubnet: String?
        let lanKind: EdgeTunnelLanKind
        var egressMode: EdgeTunnelEgressMode
        let effectiveDnsServer: String?
        let pairingEpoch: String
        let networkEpoch: String
        let approvalGateEpochAtCreate: Int
        let gateEpochAtCreate: Int
        let netRevEpochAtCreate: Int
        let pairRevEpochAtCreate: Int
        let publicEgressEpochAtCreate: Int
        var publicEgressEpochAtApprove: Int
        let createdBootMonoMs: Int64
        var acceptedBootMonoMs: Int64?
        var ttlStartBootMonoMs: Int64
        var lastActivityBootMonoMs: Int64
        var lastPongBootMonoMs: Int64
        var lastPingSentBootMonoMs: Int64
        var expiresAtWallMs: Int64
        var ttlSec: Int
        var idleTimeoutSec: Int
        var state: EdgeTunnelState
        var ws: (any EdgeTunnelWebSocket)?
        var wsReaderTask: Task<Void, Never>?
        var wsSenderTask: Task<Void, Never>?
        var pendingWsFrames: [Data] = []
        var wsSendPumpActive: Bool = false
        var lastSeenStreamId: UInt32 = 0
        var nextPingNonce: UInt64 = 1
        var bytesIn: Int64 = 0
        var bytesOut: Int64 = 0
        var openingStreams: [UInt32: Task<Void, Never>] = [:]
        var streams: [UInt32: TunnelStreamRecord] = [:]

        init(
            request: EdgeTunnelOpenRequest,
            allowedSubnet: String?,
            lanKind: EdgeTunnelLanKind,
            egressMode: EdgeTunnelEgressMode,
            effectiveDnsServer: String?,
            pairingEpoch: String,
            networkEpoch: String,
            approvalGateEpochAtCreate: Int,
            gateEpochAtCreate: Int,
            netRevEpochAtCreate: Int,
            pairRevEpochAtCreate: Int,
            publicEgressEpochAtCreate: Int,
            nowBootMonoMs: Int64,
            nowWallMs: Int64
        ) {
            self.request = request
            self.allowedSubnet = allowedSubnet
            self.lanKind = lanKind
            self.egressMode = egressMode
            self.effectiveDnsServer = effectiveDnsServer
            self.pairingEpoch = pairingEpoch
            self.networkEpoch = networkEpoch
            self.approvalGateEpochAtCreate = approvalGateEpochAtCreate
            self.gateEpochAtCreate = gateEpochAtCreate
            self.netRevEpochAtCreate = netRevEpochAtCreate
            self.pairRevEpochAtCreate = pairRevEpochAtCreate
            self.publicEgressEpochAtCreate = publicEgressEpochAtCreate
            self.publicEgressEpochAtApprove = publicEgressEpochAtCreate
            self.createdBootMonoMs = nowBootMonoMs
            self.ttlStartBootMonoMs = nowBootMonoMs
            self.lastActivityBootMonoMs = nowBootMonoMs
            self.lastPongBootMonoMs = nowBootMonoMs
            self.lastPingSentBootMonoMs = nowBootMonoMs
            // Request durations are already validated in `handleOpenRequested` (never clamped upward above user-shown values, #7938 ①)
            self.ttlSec = request.ttlSec
            self.idleTimeoutSec = request.idleTimeoutSec
            self.expiresAtWallMs = min(request.expiresAt, nowWallMs + Int64(request.ttlSec) * 1000)
            self.state = .pendingApproval
        }

        func makeSummary() -> EdgeTunnelSummary {
            EdgeTunnelSummary(
                tunnelId: request.tunnelId,
                state: state,
                requesterName: request.requesterName,
                requesterLabel: request.requesterLabel,
                allowedSubnet: allowedSubnet,
                egressMode: egressMode,
                lanKind: lanKind,
                pairingEpoch: pairingEpoch,
                networkEpoch: networkEpoch,
                ttlSec: ttlSec,
                idleTimeoutSec: idleTimeoutSec,
                expiresAtWallMs: expiresAtWallMs,
                activeStreams: streams.count,
                bytesIn: bytesIn,
                bytesOut: bytesOut,
                dnsServer: effectiveDnsServer
            )
        }
    }

    private let deviceId: String
    private let api: any EdgeTunnelAPI
    private let dialer: any EdgeTunnelDialer
    private let bootMonoMsProvider: EdgeTunnelClock.BootMonoMsProvider
    private let wallNowMsProvider: @Sendable () -> Int64
    private let forbiddenPorts: @Sendable () -> Set<Int>
    private let localInterfaceIps: @Sendable () -> Set<String>
    private let dnsResolver: EdgeTunnelDNSResolver?
    private let systemDnsResolver: EdgeTunnelSystemDNSResolver?
    private let liveInterfaceObserver: (@Sendable () -> (wifi: EdgeWifiInterfaceInfo?, hotspot: EdgeHotspotInterfaceInfo?))?
    private let onLiveTopologyDrift: (@Sendable () -> Void)?
    private let testAllowLoopbackHosts: Set<String>
    private let sweepIntervalNs: UInt64
    private let onSnapshot: (@Sendable (EdgeTunnelSnapshot) -> Void)?
    private let onLocalNetworkPolicyDenied: (@Sendable () -> Void)?

    private var gate: EdgeExecutionGate
    private var localNetwork: EdgeLocalNetworkAvailability
    private var networkEpoch: String?
    private var wifiInfo: EdgeWifiInterfaceInfo?
    private var hotspotInfo: EdgeHotspotInterfaceInfo?
    private var vpnLockdownActive: Bool = false
    private var vpnOnlyUpstreamActive: Bool = false
    private var hasVerifiedNonVpnUpstreamActive: Bool = true
    private var pairingEpoch: String?
    private var allowPublicEgress: Bool = false
    private var disabledByMac: Bool = false
    private var invalidated: Bool = false

    /// Monotonic epoch bumped whenever `!gate.canAcceptNewJob` (including backgrounding),
    /// strictly invalidating pending/accepted/opening approvals so new approvals NEVER survive background (#8010 §0).
    private var approvalGateEpoch: Int = 0
    /// Monotonic epoch bumped on hard revocations (lock, app lock, disable, expired grace, invalidate) for already-active tunnels.
    private var gateEpoch: Int = 0
    private var networkRevocationEpoch: Int = 0
    private var pairingRevocationEpoch: Int = 0
    /// Monotonic epoch bumped whenever `allowPublicEgress` flips `true -> false` (#8081 ①, #8083 #5):
    /// invalidates stale public opt-in clicks & in-flight public callbacks even if the switch is turned back ON,
    /// while leaving `.lanOnly` tunnels untouched.
    private var publicEgressEpoch: Int = 0

    /// Monotonic `CLOCK_MONOTONIC_RAW` deadline for the brief <=25s iOS background grace window (#8010 §2.1).
    /// Nil whenever in foreground or when no valid OS background task grace is active.
    private var backgroundGraceDeadlineMonoMs: Int64?
    private var backgroundGraceEndsAtWallMs: Int64?

    private var lastBootMonoMs: Int64?
    private var tunnels: [String: TunnelRecord] = [:]
    private var stoppedTunnelIds: Set<String> = []
    private var lastCloseReason: String?
    private var lastClosedTunnelId: String?
    private var closeEventSeq: Int = 0
    private var sweepTask: Task<Void, Never>?

    public init(
        deviceId: String,
        api: any EdgeTunnelAPI,
        gate: EdgeExecutionGate,
        localNetwork: EdgeLocalNetworkAvailability = .undetermined,
        networkEpoch: String? = nil,
        wifiInfo: EdgeWifiInterfaceInfo? = nil,
        hotspotInfo: EdgeHotspotInterfaceInfo? = nil,
        vpnLockdown: Bool = false,
        vpnOnlyUpstream: Bool = false,
        hasVerifiedNonVpnUpstream: Bool = true,
        pairingEpoch: String? = nil,
        allowPublicEgress: Bool = false,
        dialer: any EdgeTunnelDialer = NWEdgeTunnelDialer(),
        forbiddenPorts: @escaping @Sendable () -> Set<Int> = { [4713, 4714] },
        localInterfaceIps: @escaping @Sendable () -> Set<String> = EdgeSSRF.collectLocalInterfaceIps,
        dnsResolver: EdgeTunnelDNSResolver? = nil,
        systemDnsResolver: EdgeTunnelSystemDNSResolver? = nil,
        liveInterfaceObserver: (@Sendable () -> (wifi: EdgeWifiInterfaceInfo?, hotspot: EdgeHotspotInterfaceInfo?))? = nil,
        onLiveTopologyDrift: (@Sendable () -> Void)? = nil,
        testAllowLoopbackHosts: Set<String> = [],
        bootMonoMs: @escaping EdgeTunnelClock.BootMonoMsProvider = EdgeTunnelClock.bootMonoMs,
        wallNowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        sweepIntervalNs: UInt64 = 1_000_000_000,
        onSnapshot: (@Sendable (EdgeTunnelSnapshot) -> Void)? = nil,
        onLocalNetworkPolicyDenied: (@Sendable () -> Void)? = nil
    ) {
        self.deviceId = deviceId
        self.api = api
        self.gate = gate
        self.localNetwork = localNetwork
        self.networkEpoch = networkEpoch
        self.wifiInfo = wifiInfo
        self.hotspotInfo = hotspotInfo
        self.vpnLockdownActive = vpnLockdown
        self.vpnOnlyUpstreamActive = vpnOnlyUpstream
        self.hasVerifiedNonVpnUpstreamActive = hasVerifiedNonVpnUpstream
        self.pairingEpoch = pairingEpoch
        self.allowPublicEgress = allowPublicEgress
        self.dialer = dialer
        self.forbiddenPorts = forbiddenPorts
        self.localInterfaceIps = localInterfaceIps
        self.dnsResolver = dnsResolver
        self.systemDnsResolver = systemDnsResolver
        self.liveInterfaceObserver = liveInterfaceObserver
        self.onLiveTopologyDrift = onLiveTopologyDrift
        self.testAllowLoopbackHosts = testAllowLoopbackHosts
        self.bootMonoMsProvider = bootMonoMs
        self.wallNowMsProvider = wallNowMs
        self.sweepIntervalNs = sweepIntervalNs
        self.onSnapshot = onSnapshot
        self.onLocalNetworkPolicyDenied = onLocalNetworkPolicyDenied
    }

    // MARK: - Inline Pre-Callback Expiry & Clock Integrity Guard (Rev 5 §4.2)

    /// MUST be invoked synchronously as the VERY FIRST line of EVERY entry point & callback!
    /// Returns trusted `bootMonoMs` if clock is healthy, or `nil` after immediately revoking all tunnels (`clock_untrusted`).
    @discardableResult
    public func assertFresh() -> Int64? {
        let now: Int64
        do {
            now = try bootMonoMsProvider()
        } catch {
            revokeAll(reason: "clock_untrusted", notifyRemote: true)
            return nil
        }
        guard now >= 0 else {
            revokeAll(reason: "clock_untrusted", notifyRemote: true)
            return nil
        }
        if let prev = lastBootMonoMs, now < prev {
            // Non-monotonic / backward clock jump -> immediate fail-closed revocation across ALL states (§4.2)
            revokeAll(reason: "clock_untrusted", notifyRemote: true)
            return nil
        }
        lastBootMonoMs = now

        if tunnels.isEmpty {
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            return now
        }

        // Live OS interface check for hotspot tunnels so turning off Personal Hotspot revokes immediately
        // even when `NWPathMonitor` omits a transition on the 5G default route (#8517 ④, #8533 ②).
        if let observer = liveInterfaceObserver,
           tunnels.values.contains(where: { $0.lanKind == .hotspot }) {
            let live = observer()
            let liveHotspot = live.hotspot
            let liveHotspotSubnet = EdgeTunnelACL.computeAllowedHotspotSubnet(hotspot: liveHotspot)
            let droppedHotspotIds = tunnels.values
                .filter { $0.lanKind == .hotspot && (liveHotspot?.available != true || liveHotspotSubnet != $0.allowedSubnet) }
                .map { $0.request.tunnelId }
            if !droppedHotspotIds.isEmpty {
                self.hotspotInfo = liveHotspot
                networkRevocationEpoch += 1
                for id in droppedHotspotIds {
                    closeTunnelInternal(tunnelId: id, reason: "wifi_unavailable", notifyRemote: true, emitSnapshotAfter: false)
                }
                stopSweepTimerIfIdle()
                emitSnapshot()
                onLiveTopologyDrift?()
                if tunnels.isEmpty {
                    backgroundGraceDeadlineMonoMs = nil
                    backgroundGraceEndsAtWallMs = nil
                    return now
                }
            }
        }

        // Enforce <=25s brief-background grace window inline BEFORE any WS frame, OPEN, DATA, WINDOW, or dial (#8010 §2.1).
        if !gate.isForeground {
            guard let graceDeadline = backgroundGraceDeadlineMonoMs,
                  now < graceDeadline,
                  gate.edgeEnabled,
                  gate.isDeviceUnlocked,
                  gate.isAppUnlocked else {
                let reason: String
                if !gate.edgeEnabled {
                    reason = "edge_disabled"
                } else if !gate.isDeviceUnlocked || !gate.isAppUnlocked {
                    reason = "device_locked"
                } else {
                    reason = "app_backgrounded"
                }
                backgroundGraceDeadlineMonoMs = nil
                backgroundGraceEndsAtWallMs = nil
                gateEpoch += 1
                revokeAll(reason: reason, notifyRemote: true)
                return now
            }
        }

        var expired: [(id: String, reason: String, notifyRemote: Bool)] = []
        for (id, rec) in tunnels {
            switch rec.state {
            case .pendingApproval:
                if now - rec.createdBootMonoMs >= EdgeTunnelConstants.approvalTimeoutMs {
                    expired.append((id, "approval_timeout", false))
                }
            case .accepted, .opening:
                if let accAt = rec.acceptedBootMonoMs, now - accAt >= EdgeTunnelConstants.attachTimeoutMs {
                    expired.append((id, "attach_timeout", true))
                } else if now - rec.ttlStartBootMonoMs >= Int64(rec.ttlSec) * 1000 {
                    expired.append((id, "ttl_expired", true))
                }
            case .active:
                if now - rec.ttlStartBootMonoMs >= Int64(rec.ttlSec) * 1000 {
                    expired.append((id, "ttl_expired", true))
                } else if now - rec.lastActivityBootMonoMs >= Int64(rec.idleTimeoutSec) * 1000 {
                    expired.append((id, "idle_timeout", true))
                } else if now - rec.lastPongBootMonoMs >= EdgeTunnelConstants.pongDeadlineMs {
                    expired.append((id, "pong_timeout", true))
                }
            case .closing, .closed:
                break
            }
        }
        for item in expired {
            closeTunnelInternal(tunnelId: item.id, reason: item.reason, notifyRemote: item.notifyRemote)
        }
        return now
    }

    // MARK: - Snapshot & Diagnostics (Strictly Non-Secret)

    public var currentSnapshot: EdgeTunnelSnapshot {
        _ = assertFresh()
        return buildSnapshot()
    }

    private func buildSnapshot() -> EdgeTunnelSnapshot {
        let pendingRecords = tunnels.values
            .filter { $0.state == .pendingApproval }
            .sorted { $0.createdBootMonoMs < $1.createdBootMonoMs }
        let pending = pendingRecords.map(\.request)
        var pendingModes: [String: EdgeTunnelEgressMode] = [:]
        var pendingLanKinds: [String: EdgeTunnelLanKind] = [:]
        for rec in pendingRecords {
            pendingModes[rec.request.tunnelId] = rec.egressMode
            pendingLanKinds[rec.request.tunnelId] = rec.lanKind
        }
        // Only truly `.active` tunnels appear in `activeTunnels` (never `.accepted`/`.opening` before WS 101 completes, #8029 ①).
        // `stopAllTunnels()` / `revokeAll()` still cover ALL non-terminal records in `self.tunnels`.
        let active = tunnels.values
            .filter { $0.state == .active }
            .sorted { $0.createdBootMonoMs < $1.createdBootMonoMs }
            .map { $0.makeSummary() }
        return EdgeTunnelSnapshot(
            pendingRequests: pending,
            pendingModes: pendingModes,
            pendingLanKinds: pendingLanKinds,
            activeTunnels: active,
            lastCloseReason: lastCloseReason,
            lastClosedTunnelId: lastClosedTunnelId,
            closeEventSeq: closeEventSeq,
            inBackgroundGrace: !gate.isForeground && backgroundGraceDeadlineMonoMs != nil && !active.isEmpty,
            graceEndsAtWallMs: (!gate.isForeground && !active.isEmpty) ? backgroundGraceEndsAtWallMs : nil,
            allowPublicEgress: allowPublicEgress,
            publicEgressEpoch: publicEgressEpoch
        )
    }

    private var isVpnLockdown: Bool {
        vpnLockdownActive || wifiInfo?.vpnLockdown == true
    }

    private func canActiveTunnelOperate(for rec: TunnelRecord) -> Bool {
        guard !invalidated, !disabledByMac, !isVpnLockdown,
              gate.edgeEnabled, gate.isDeviceUnlocked, gate.isAppUnlocked,
              (gate.isForeground || backgroundGraceDeadlineMonoMs != nil) else {
            return false
        }
        if rec.egressMode.allowsLan && localNetwork == .denied {
            return false
        }
        if rec.egressMode.allowsPublic {
            guard allowPublicEgress
                && !vpnOnlyUpstreamActive
                && hasVerifiedNonVpnUpstreamActive
                && publicEgressEpoch == rec.publicEgressEpochAtApprove else {
                return false
            }
        }
        return true
    }

    private func emitSnapshot() {
        onSnapshot?(buildSnapshot())
    }

    public func activeStreamCount(for tunnelId: String) -> Int {
        _ = assertFresh()
        return tunnels[tunnelId]?.streams.count ?? 0
    }

    public func nonTerminalTunnelCount() -> Int {
        _ = assertFresh()
        return tunnels.count
    }

    public func hasActiveSweepTimer() -> Bool {
        sweepTask != nil
    }

    // MARK: - Lifecycle, Gate, Network, & Pairing State Updates (Rev 5 §1.3, §4.3)

    public func updatePairingEpoch(_ next: String?) {
        _ = assertFresh()
        if pairingEpoch != next {
            pairingRevocationEpoch += 1
            pairingEpoch = next
            revokeAll(reason: "pairing_epoch_changed", notifyRemote: false)
        }
    }

    public func updateDisabledByMac(_ disabled: Bool) {
        _ = assertFresh()
        let prev = disabledByMac
        disabledByMac = disabled
        if disabled && !prev {
            approvalGateEpoch += 1
            gateEpoch += 1
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            revokeAll(reason: "edge_disabled", notifyRemote: false)
        }
    }

    /// Updates execution gate with optional iOS <=25s brief-background grace deadline (`CLOCK_MONOTONIC_RAW` ms, #8010 §2.1).
    /// - Default (`backgroundGraceDeadlineMonoMs == nil`): fail-closed immediate revocation on `!isForeground`.
    /// - Device lock, App Lock, or Edge disabled ALWAYS revoke immediately with ZERO grace.
    /// - Any `pending_approval`/`accepted`/`opening` requests are ALWAYS immediately rejected on `!isForeground`.
    /// - Valid grace applies ONLY to already-`.active` tunnels and is strictly clamped to `min(provided, now + 25_000, maxActiveTTL)`.
    public func updateGate(_ next: EdgeExecutionGate, backgroundGraceDeadlineMonoMs providedGraceDeadlineMonoMs: Int64? = nil) {
        guard let now = assertFresh() else {
            gate = next
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            return
        }
        gate = next

        if !next.edgeEnabled {
            approvalGateEpoch += 1
            gateEpoch += 1
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            revokeAll(reason: "edge_disabled", notifyRemote: true)
            return
        }

        if !next.isDeviceUnlocked || !next.isAppUnlocked {
            // Zero grace on device lock or App Lock (#8010 §2.1)
            approvalGateEpoch += 1
            gateEpoch += 1
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            revokeAll(reason: "device_locked", notifyRemote: true)
            return
        }

        if !next.isForeground {
            // Pending / accepted / opening requests AND ALL Personal Hotspot tunnels NEVER survive backgrounding (#8010 §0 #1, #8517 ④, #8533 ②)
            approvalGateEpoch += 1
            let immediateBgRevokeIds = tunnels.values
                .filter { $0.state != .active || $0.lanKind == .hotspot }
                .map { $0.request.tunnelId }
            if !immediateBgRevokeIds.isEmpty {
                for id in immediateBgRevokeIds {
                    closeTunnelInternal(tunnelId: id, reason: "app_backgrounded", notifyRemote: true)
                }
            }

            let activeRecords = tunnels.values.filter { $0.state == .active }
            guard !activeRecords.isEmpty, let provided = providedGraceDeadlineMonoMs else {
                backgroundGraceDeadlineMonoMs = nil
                backgroundGraceEndsAtWallMs = nil
                gateEpoch += 1
                if !activeRecords.isEmpty {
                    revokeAll(reason: "app_backgrounded", notifyRemote: true)
                }
                return
            }

            // Use `max` (not `min`) so a shorter sibling tunnel expiring early does not kill a longer sibling tunnel;
            // each tunnel's individual TTL is still enforced by `assertFresh()` (#8018 #3).
            let maxActiveTtlDeadlineMono = activeRecords
                .map { $0.ttlStartBootMonoMs + Int64($0.ttlSec) * 1000 }
                .max() ?? now
            let effectiveDeadline = min(
                provided,
                now + EdgeTunnelConstants.backgroundGraceMaxMs,
                maxActiveTtlDeadlineMono
            )
            guard effectiveDeadline > now else {
                backgroundGraceDeadlineMonoMs = nil
                backgroundGraceEndsAtWallMs = nil
                gateEpoch += 1
                revokeAll(reason: "app_backgrounded", notifyRemote: true)
                return
            }
            backgroundGraceDeadlineMonoMs = effectiveDeadline
            backgroundGraceEndsAtWallMs = wallNowMsProvider() + (effectiveDeadline - now)
            emitSnapshot()
            return
        }

        // Returned to foreground & unlocked before grace expired: clear grace, active tunnels continue seamlessly
        if backgroundGraceDeadlineMonoMs != nil || backgroundGraceEndsAtWallMs != nil {
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            emitSnapshot()
        }
    }

    /// Immediately terminates any active brief-background grace window (called on `beginBackgroundTask` expiration
    /// or grace timer fire, #8010 §2.1).
    public func expireBackgroundGrace() {
        _ = assertFresh()
        guard !gate.isForeground else {
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            return
        }
        backgroundGraceDeadlineMonoMs = nil
        backgroundGraceEndsAtWallMs = nil
        gateEpoch += 1
        revokeAll(reason: "app_backgrounded", notifyRemote: true)
    }

    /// Stops ALL active & pending tunnels immediately (used by Dynamic Island / Lock Screen Stop link & Stop All, #8010 §0 #3).
    public func stopAllTunnels(reason: String = "user_stopped") {
        _ = assertFresh()
        let ids = Array(tunnels.keys)
        for id in ids {
            stoppedTunnelIds.insert(id)
        }
        backgroundGraceDeadlineMonoMs = nil
        backgroundGraceEndsAtWallMs = nil
        revokeAll(reason: reason, notifyRemote: true)
    }

    /// Updates Layer-1 master switch (`allowPublicTunnelEgress`, default `false`, `#8076 §0.1`, `#8081 ①`, `#8083 #5`).
    /// Turning `true -> false` immediately bumps `publicEgressEpoch` and revokes ALL pending/accepted/opening/active
    /// tunnels whose `egressMode != .lanOnly` (`reason = "egress_disabled"`), leaving `.lanOnly` tunnels untouched.
    public func updateAllowPublicEgress(_ enabled: Bool) {
        _ = assertFresh()
        let prev = allowPublicEgress
        allowPublicEgress = enabled
        if prev && !enabled {
            publicEgressEpoch += 1
            let nonLanIds = tunnels.values
                .filter { $0.egressMode != .lanOnly }
                .map { $0.request.tunnelId }
            for id in nonLanIds {
                closeTunnelInternal(tunnelId: id, reason: "egress_disabled", notifyRemote: true, emitSnapshotAfter: false)
            }
            stopSweepTimerIfIdle()
            emitSnapshot()
        } else if !prev && enabled {
            emitSnapshot()
        }
    }

    public func updateNetwork(
        localNetwork: EdgeLocalNetworkAvailability? = nil,
        networkEpoch nextEpoch: String?,
        wifiInfo nextWifi: EdgeWifiInterfaceInfo?,
        hotspotInfo nextHotspot: EdgeHotspotInterfaceInfo? = nil,
        vpnLockdown nextVpnLockdown: Bool? = nil,
        vpnOnlyUpstream nextVpnOnlyUpstream: Bool? = nil,
        hasVerifiedNonVpnUpstream nextHasVerifiedNonVpnUpstream: Bool? = nil
    ) {
        _ = assertFresh()
        var revokeAllReason: String?
        var revokeWifiLan = false
        var revokeHotspotLan = false
        var revokePublicForVpnOnly = false
        var revokePublicForNoUpstream = false
        var revokeAllLanReason: String?
        if let localNetwork {
            self.localNetwork = localNetwork
            if localNetwork == .denied {
                revokeAllLanReason = "permission_denied"
            }
        }
        if let nextVpnLockdown {
            self.vpnLockdownActive = nextVpnLockdown
        }
        if let nextVpnOnlyUpstream {
            self.vpnOnlyUpstreamActive = nextVpnOnlyUpstream
            if nextVpnOnlyUpstream {
                revokePublicForVpnOnly = true
            }
        }
        if let nextHasVerifiedNonVpnUpstream {
            self.hasVerifiedNonVpnUpstreamActive = nextHasVerifiedNonVpnUpstream
            if !nextHasVerifiedNonVpnUpstream {
                revokePublicForNoUpstream = true
            }
        }
        let prevWifiSubnet = EdgeTunnelACL.computeAllowedSubnet(wifi: self.wifiInfo)
        let nextWifiSubnet = EdgeTunnelACL.computeAllowedSubnet(wifi: nextWifi)
        let prevHotspotSubnet = EdgeTunnelACL.computeAllowedHotspotSubnet(hotspot: self.hotspotInfo)
        let nextHotspotSubnet = EdgeTunnelACL.computeAllowedHotspotSubnet(hotspot: nextHotspot)
        let effectiveVpnLockdown = self.vpnLockdownActive || nextWifi?.vpnLockdown == true
        if self.networkEpoch != nextEpoch {
            // Any networkEpoch change (Wi-Fi <-> Cellular, hotspot toggle/subnet change, or bounce) ALWAYS revokes all tunnels (§2.2, #8517 ①)
            revokeAllReason = "network_changed"
        } else if effectiveVpnLockdown {
            if !tunnels.isEmpty {
                revokeAllReason = "vpn_lockdown"
            }
        } else {
            if prevWifiSubnet != nextWifiSubnet || nextWifi?.available != true {
                revokeWifiLan = true
            }
            if prevHotspotSubnet != nextHotspotSubnet || nextHotspot?.available != true {
                revokeHotspotLan = true
            }
        }
        self.networkEpoch = nextEpoch
        self.wifiInfo = nextWifi
        self.hotspotInfo = nextHotspot
        if let reason = revokeAllReason {
            networkRevocationEpoch += 1
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
            revokeAll(reason: reason, notifyRemote: true)
        } else {
            var idsToClose: [(id: String, reason: String)] = []
            for rec in tunnels.values {
                if (revokePublicForVpnOnly || revokePublicForNoUpstream) && rec.egressMode.allowsPublic {
                    idsToClose.append((rec.request.tunnelId, (vpnOnlyUpstreamActive || revokePublicForVpnOnly) ? "vpn_lockdown" : "network_changed"))
                } else if rec.egressMode.allowsLan {
                    if let lanReason = revokeAllLanReason {
                        idsToClose.append((rec.request.tunnelId, lanReason))
                    } else if rec.lanKind == .wifi && revokeWifiLan {
                        idsToClose.append((rec.request.tunnelId, "wifi_unavailable"))
                    } else if rec.lanKind == .hotspot && revokeHotspotLan {
                        idsToClose.append((rec.request.tunnelId, "wifi_unavailable"))
                    }
                }
            }
            if !idsToClose.isEmpty {
                networkRevocationEpoch += 1
                for item in idsToClose {
                    closeTunnelInternal(tunnelId: item.id, reason: item.reason, notifyRemote: true, emitSnapshotAfter: false)
                }
                stopSweepTimerIfIdle()
                emitSnapshot()
            }
        }
    }

    /// Permanently invalidates this tunnel manager (Mac switch, forget, disconnect). Idempotent.
    public func invalidate() {
        invalidated = true
        approvalGateEpoch += 1
        gateEpoch += 1
        networkRevocationEpoch += 1
        pairingRevocationEpoch += 1
        backgroundGraceDeadlineMonoMs = nil
        backgroundGraceEndsAtWallMs = nil
        revokeAll(reason: "invalidated", notifyRemote: false)
    }

    // MARK: - SSE Inbound Control Events (Never Persisted, Never Auto-Approved)

    /// Handles a raw SSE tunnel event forwarded by `EdgeRuntime` (`tunnel_open_requested` or `tunnel_closed`/`tunnel_canceled`/`tunnel_expired`).
    public func handleSSEEvent(eventType: String, payload: Data) {
        guard let now = assertFresh() else { return }
        guard !invalidated else { return }
        switch eventType {
        case "tunnel_open_requested":
            guard let req = try? JSONDecoder().decode(EdgeTunnelOpenRequest.self, from: payload) else { return }
            handleOpenRequested(req, nowBootMonoMs: now)
        case "tunnel_closed", "tunnel_canceled", "tunnel_expired":
            guard let ev = try? JSONDecoder().decode(EdgeTunnelRemoteCloseEvent.self, from: payload) else { return }
            if let evDev = ev.deviceId, evDev != deviceId { return }
            // Strictly require matching non-empty pairingEpoch (#7939 I2)
            guard let curPair = pairingEpoch, let evPair = ev.pairingEpoch, !evPair.isEmpty, evPair == curPair else { return }
            stoppedTunnelIds.insert(ev.tunnelId)
            closeTunnelInternal(tunnelId: ev.tunnelId, reason: ev.reason ?? eventType, notifyRemote: false)
        default:
            break
        }
    }

    /// Queues a foreground confirmation request for `tunnel_open_requested` (DEFAULT OFF — NEVER auto-activates!).
    public func handleOpenRequested(_ req: EdgeTunnelOpenRequest) {
        guard let now = assertFresh() else { return }
        handleOpenRequested(req, nowBootMonoMs: now)
    }

    private func handleOpenRequested(_ req: EdgeTunnelOpenRequest, nowBootMonoMs now: Int64) {
        guard !invalidated, !disabledByMac else { return }
        if let reqDev = req.deviceId, reqDev != deviceId { return }
        guard let curPairing = pairingEpoch, req.pairingEpoch == curPairing else { return }
        // Stopped tunnels NEVER reopen (§1.1)
        guard !stoppedTunnelIds.contains(req.tunnelId) else { return }
        guard tunnels[req.tunnelId] == nil else { return }

        // Strictly reject out-of-range durations or already-expired consent requests — NEVER clamp upward above user-shown values (#7938 ①)
        let nowWall = wallNowMsProvider()
        guard req.hasValidDurations else {
            fireAndForgetDeny(req: req, errorCode: .edgeBadRequest)
            return
        }
        guard req.expiresAt > nowWall else {
            fireAndForgetDeny(req: req, errorCode: .edgeExpired)
            return
        }

        // Gate check: locked / backgrounded / disabled -> immediately deny, never activate (§1.1)
        guard gate.canAcceptNewJob else {
            fireAndForgetDeny(req: req, errorCode: .approvalUnavailable)
            return
        }
        guard let curNet = networkEpoch, !curNet.isEmpty else {
            fireAndForgetDeny(req: req, errorCode: .edgeStaleEpoch)
            return
        }
        if let reqNet = req.networkEpoch, !reqNet.isEmpty, reqNet != curNet {
            fireAndForgetDeny(req: req, errorCode: .edgeStaleEpoch)
            return
        }
        if isVpnLockdown {
            fireAndForgetDeny(req: req, errorCode: .edgeVpnLockdown)
            return
        }

        let allowedSubnet: String?
        let lanKind: EdgeTunnelLanKind
        let initialEgressMode: EdgeTunnelEgressMode
        let validatedDns: String?

        if let lanTarget = EdgeTunnelACL.computeAllowedLanTarget(wifi: wifiInfo, hotspot: hotspotInfo) {
            // Active private Wi-Fi or Personal Hotspot path: defaults strictly to `.lanOnly`
            // (user may opt into `.lanAndPublic` per-request if master switch ON, #8485, #8533)
            guard localNetwork != .denied else {
                fireAndForgetDeny(req: req, errorCode: .edgePermissionDenied)
                return
            }
            if let rawDns = req.dnsServer, !rawDns.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let trimmedDns = rawDns.trimmingCharacters(in: .whitespacesAndNewlines)
                if testAllowLoopbackHosts.contains("\(trimmedDns):53") {
                    validatedDns = trimmedDns
                } else {
                    let valid: String?
                    switch lanTarget.kind {
                    case .wifi:
                        valid = wifiInfo.flatMap { EdgeTunnelACL.validateDnsServerIp(trimmedDns, wifi: $0, localIps: localInterfaceIps()) }
                    case .hotspot:
                        valid = hotspotInfo.flatMap { EdgeTunnelACL.validateHotspotDnsServerIp(trimmedDns, hotspot: $0, localIps: localInterfaceIps()) }
                    case .none:
                        valid = nil
                    }
                    guard let valid else {
                        fireAndForgetDeny(req: req, errorCode: .edgeSSRFBlocked)
                        return
                    }
                    validatedDns = valid
                }
            } else {
                validatedDns = nil
            }
            allowedSubnet = lanTarget.subnet
            lanKind = lanTarget.kind
            initialEgressMode = .lanOnly
        } else {
            // Non-Wi-Fi / Non-Hotspot (Cellular) path (#8076 §0.2, §2.2)
            // Never expose a VPN-only or unverified upstream as public egress (#8535 ②, #8537 ②, #8560)
            guard !vpnOnlyUpstreamActive else {
                fireAndForgetDeny(req: req, errorCode: .edgeVpnLockdown)
                return
            }
            guard hasVerifiedNonVpnUpstreamActive else {
                fireAndForgetDeny(req: req, errorCode: .edgeWifiUnavailable)
                return
            }
            guard allowPublicEgress else {
                fireAndForgetDeny(req: req, errorCode: .edgeWifiUnavailable)
                return
            }
            // Reject explicit private LAN DNS server when no active Wi-Fi/hotspot LAN is present (§0.3, §2.2, #8083 #3/#4)
            if let rawDns = req.dnsServer, !rawDns.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fireAndForgetDeny(req: req, errorCode: .edgeBadRequest)
                return
            }
            allowedSubnet = nil
            lanKind = .none
            initialEgressMode = .publicOnly
            validatedDns = nil
        }

        // Global cap: max 2 non-terminal tunnels per phone (§1.5)
        guard tunnels.count < EdgeTunnelConstants.maxNonTerminalTunnels else {
            fireAndForgetDeny(req: req, errorCode: .edgeConflict)
            return
        }

        let record = TunnelRecord(
            request: req,
            allowedSubnet: allowedSubnet,
            lanKind: lanKind,
            egressMode: initialEgressMode,
            effectiveDnsServer: validatedDns,
            pairingEpoch: curPairing,
            networkEpoch: curNet,
            approvalGateEpochAtCreate: approvalGateEpoch,
            gateEpochAtCreate: gateEpoch,
            netRevEpochAtCreate: networkRevocationEpoch,
            pairRevEpochAtCreate: pairingRevocationEpoch,
            publicEgressEpochAtCreate: publicEgressEpoch,
            nowBootMonoMs: now,
            nowWallMs: wallNowMsProvider()
        )
        tunnels[req.tunnelId] = record
        ensureSweepTimerRunning()
        emitSnapshot()
    }

    private func fireAndForgetDeny(req: EdgeTunnelOpenRequest, errorCode: EdgeErrorCode) {
        let api = self.api
        let body = EdgeTunnelAcceptBody(
            decision: "deny",
            errorCode: errorCode.rawValue,
            pairingEpoch: req.pairingEpoch,
            networkEpoch: self.networkEpoch,
            allowedSubnet: nil
        )
        Task {
            _ = try? await api.edgeTunnelAccept(tunnelId: req.tunnelId, body: body)
        }
    }

    // MARK: - Explicit Foreground User Actions (Allow / Deny / Stop)

    /// Explicit foreground user **Allow** action (§1.1, §1.3, §3.2, `#8076`, `#8081 ①③`, `#8083 #4/#5`).
    /// Runs inline `assertFresh()` first; verifies non-reusable epochs (including `publicEgressEpoch`) before & after
    /// `/accept` and WS attach, and reconciles server `reply.egressMode` fail-closed for older Daemons.
    public func approve(
        tunnelId: String,
        allowPublicEgress optInPublic: Bool = false,
        expectedPublicEgressEpoch: Int? = nil
    ) async throws {
        guard let now = assertFresh() else {
            throw EdgeFailure(.edgeExpired, localDetail: "monotonic clock untrusted")
        }
        guard !invalidated, !disabledByMac, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground unlocked state required")
        }
        guard !isVpnLockdown else {
            throw EdgeFailure(.edgeVpnLockdown, localDetail: "VPN lockdown active")
        }
        guard !stoppedTunnelIds.contains(tunnelId) else {
            throw EdgeFailure(.edgeDenied, localDetail: "tunnel already stopped")
        }
        guard let rec = tunnels[tunnelId], rec.state == .pendingApproval else {
            if localNetwork == .denied && (wifiInfo?.available == true || hotspotInfo?.available == true) {
                throw EdgeFailure(.edgePermissionDenied, localDetail: "local network permission denied")
            }
            throw EdgeFailure(.edgeExpired, localDetail: "tunnel approval request no longer pending")
        }
        // Reject expired or non-compliant consent requests before issuing /accept (#7938 ①)
        guard rec.request.hasValidDurations, wallNowMsProvider() < rec.expiresAtWallMs else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "approval_expired", notifyRemote: false)
            throw EdgeFailure(.edgeExpired, localDetail: "tunnel approval request has expired")
        }
        guard rec.approvalGateEpochAtCreate == approvalGateEpoch,
              rec.gateEpochAtCreate == gateEpoch,
              rec.netRevEpochAtCreate == networkRevocationEpoch,
              rec.pairRevEpochAtCreate == pairingRevocationEpoch,
              rec.pairingEpoch == pairingEpoch,
              rec.networkEpoch == networkEpoch else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "revoked_before_accept", notifyRemote: false)
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "gate, pairing, or network state changed before approval")
        }

        let targetMode: EdgeTunnelEgressMode
        switch rec.egressMode {
        case .publicOnly:
            guard allowPublicEgress,
                  !vpnOnlyUpstreamActive,
                  hasVerifiedNonVpnUpstreamActive,
                  rec.publicEgressEpochAtCreate == publicEgressEpoch,
                  (expectedPublicEgressEpoch == nil || expectedPublicEgressEpoch == publicEgressEpoch),
                  EdgeTunnelACL.computeAllowedLanTarget(wifi: wifiInfo, hotspot: hotspotInfo) == nil else {
                let reason = vpnOnlyUpstreamActive ? "vpn_lockdown" : (!hasVerifiedNonVpnUpstreamActive ? "network_changed" : "egress_disabled")
                let code: EdgeErrorCode = vpnOnlyUpstreamActive ? .edgeVpnLockdown : (!hasVerifiedNonVpnUpstreamActive ? .edgeWifiUnavailable : .edgeStaleEpoch)
                closeTunnelInternal(tunnelId: tunnelId, reason: reason, notifyRemote: false)
                throw EdgeFailure(code, localDetail: "public egress setting or network changed before approval")
            }
            targetMode = .publicOnly

        case .lanOnly, .lanAndPublic:
            guard localNetwork != .denied else {
                throw EdgeFailure(.edgePermissionDenied, localDetail: "local network permission denied")
            }
            let lanStillMatches: Bool
            switch rec.lanKind {
            case .wifi:
                lanStillMatches = wifiInfo?.available == true
                    && wifiInfo?.vpnLockdown != true
                    && EdgeTunnelACL.computeAllowedSubnet(wifi: wifiInfo) == rec.allowedSubnet
            case .hotspot:
                lanStillMatches = hotspotInfo?.available == true
                    && !isVpnLockdown
                    && EdgeTunnelACL.computeAllowedHotspotSubnet(hotspot: hotspotInfo) == rec.allowedSubnet
            case .none:
                lanStillMatches = false
            }
            guard lanStillMatches else {
                closeTunnelInternal(tunnelId: tunnelId, reason: "revoked_before_accept", notifyRemote: false)
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "LAN subnet changed before approval")
            }
            if optInPublic {
                guard !vpnOnlyUpstreamActive else {
                    throw EdgeFailure(.edgeVpnLockdown, localDetail: "VPN 独占通道不可作为公网跳板出口")
                }
                guard hasVerifiedNonVpnUpstreamActive else {
                    throw EdgeFailure(.edgeWifiUnavailable, localDetail: "当前无可用非 VPN 公网上游，不可开启公网跳板出口")
                }
                // Fail closed if master switch was turned OFF or cycled OFF->ON since checkbox was ticked (#8081 ①, #8083 #5)
                guard allowPublicEgress,
                      (expectedPublicEgressEpoch == nil || expectedPublicEgressEpoch == publicEgressEpoch) else {
                    throw EdgeFailure(.edgeStaleEpoch, localDetail: "公网出口总开关已变更，请重新确认授权范围")
                }
                targetMode = .lanAndPublic
            } else {
                targetMode = .lanOnly
            }
        }

        let egressEpochAtApprove = publicEgressEpoch
        rec.egressMode = targetMode
        rec.publicEgressEpochAtApprove = egressEpochAtApprove

        // Transition pending_approval -> accepted synchronously BEFORE awaiting network
        rec.state = .accepted
        rec.acceptedBootMonoMs = now
        rec.ttlStartBootMonoMs = now
        rec.lastActivityBootMonoMs = now
        rec.lastPongBootMonoMs = now
        emitSnapshot()

        let acceptBody = EdgeTunnelAcceptBody(
            decision: "approve",
            errorCode: nil,
            pairingEpoch: rec.pairingEpoch,
            networkEpoch: rec.networkEpoch,
            allowedSubnet: rec.allowedSubnet,
            egressMode: targetMode.rawValue
        )

        let reply: EdgeTunnelAcceptReply
        do {
            reply = try await api.edgeTunnelAccept(tunnelId: tunnelId, body: acceptBody)
        } catch {
            // Re-run inline freshness & verify this record is still the live one (never emit late notice after revocation, #8105)
            _ = assertFresh()
            let publicStillValidOnErr = !targetMode.allowsPublic
                || (allowPublicEgress && !vpnOnlyUpstreamActive && hasVerifiedNonVpnUpstreamActive && publicEgressEpoch == egressEpochAtApprove)
            guard tunnels[tunnelId] === rec,
                  !invalidated, !disabledByMac, !isVpnLockdown,
                  publicStillValidOnErr,
                  rec.approvalGateEpochAtCreate == approvalGateEpoch,
                  rec.gateEpochAtCreate == gateEpoch,
                  rec.netRevEpochAtCreate == networkRevocationEpoch,
                  rec.pairRevEpochAtCreate == pairingRevocationEpoch else {
                if tunnels[tunnelId] === rec {
                    closeTunnelInternal(tunnelId: tunnelId, reason: "revoked_during_accept", notifyRemote: false)
                }
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "tunnel revoked while accept was in flight")
            }
            let isHttp400: Bool
            if case APIError.http(let status, _) = error {
                isHttp400 = (status == 400)
            } else {
                isHttp400 = false
            }
            // Distinguish `public_only` HTTP 400 (e.g. older v1.8.8 Daemon rejecting null `allowedSubnet` or invalid params)
            // from regular LAN/5xx failures without asserting every 400 is an old version (#8084, #8093, #8104).
            let closeReason = (targetMode == .publicOnly && isHttp400) ? "public_egress_rejected" : "accept_failed"
            closeTunnelInternal(tunnelId: tunnelId, reason: closeReason, notifyRemote: false)
            if closeReason == "public_egress_rejected" {
                throw EdgeFailure(
                    .edgeBadRequest,
                    localDetail: EdgeTunnelCloseNotice.message(forCloseReason: closeReason) ?? error.localizedDescription
                )
            }
            throw error
        }

        // Post-await inline freshness & revocation epoch check BEFORE opening WebSocket (§1.3, §4.2, #8081 ①, #8083 #5)
        let publicStillValid = !targetMode.allowsPublic
            || (allowPublicEgress && !vpnOnlyUpstreamActive && hasVerifiedNonVpnUpstreamActive && publicEgressEpoch == egressEpochAtApprove)
        let lanStillValid = !targetMode.allowsLan || (localNetwork != .denied)
        guard let afterAcceptNow = assertFresh(),
              tunnels[tunnelId] === rec,
              !invalidated, !disabledByMac, !isVpnLockdown, gate.canAcceptNewJob,
              lanStillValid, publicStillValid,
              rec.state == .accepted,
              rec.approvalGateEpochAtCreate == approvalGateEpoch,
              rec.gateEpochAtCreate == gateEpoch,
              rec.netRevEpochAtCreate == networkRevocationEpoch,
              rec.pairRevEpochAtCreate == pairingRevocationEpoch,
              rec.pairingEpoch == pairingEpoch,
              rec.networkEpoch == networkEpoch else {
            if tunnels[tunnelId] === rec {
                closeTunnelInternal(tunnelId: tunnelId, reason: "revoked_during_accept", notifyRemote: true)
            } else if reply.ok {
                // Best-effort close on Daemon if `/accept` succeeded after local revocation already removed `rec`
                let apiRef = self.api
                let closeBody = EdgeTunnelCloseBody(reason: "revoked_during_accept", pairingEpoch: rec.pairingEpoch, networkEpoch: rec.networkEpoch)
                Task { _ = try? await apiRef.edgeTunnelClose(tunnelId: tunnelId, body: closeBody) }
            }
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "tunnel revoked while accept was in flight")
        }

        guard reply.ok,
              reply.tunnelId == tunnelId,
              let attachToken = reply.attachToken,
              !attachToken.isEmpty else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "invalid_accept_reply", notifyRemote: true)
            throw EdgeFailure(.edgeConflict, localDetail: "invalid accept reply or missing attachToken")
        }

        // Strict bidirectional backward-compat check on `reply.egressMode` (#8081 ③, #8083 #4):
        // Never display or dial public egress when an older Daemon omits `egressMode` or confirms only `lan_only`.
        let confirmedMode: EdgeTunnelEgressMode
        if let rawServerMode = reply.egressMode {
            guard let parsed = EdgeTunnelEgressMode(rawValue: rawServerMode) else {
                closeTunnelInternal(tunnelId: tunnelId, reason: "invalid_egress_mode", notifyRemote: true)
                throw EdgeFailure(.edgeConflict, localDetail: "server returned unknown egressMode")
            }
            switch targetMode {
            case .lanOnly:
                guard parsed == .lanOnly else {
                    closeTunnelInternal(tunnelId: tunnelId, reason: "egress_mode_mismatch", notifyRemote: true)
                    throw EdgeFailure(.edgeConflict, localDetail: "server escalated egressMode beyond lan_only")
                }
                confirmedMode = .lanOnly
            case .publicOnly:
                guard parsed == .publicOnly else {
                    closeTunnelInternal(tunnelId: tunnelId, reason: "egress_mode_mismatch", notifyRemote: true)
                    throw EdgeFailure(.edgeConflict, localDetail: "Mac Daemon 未确认公网出口授权")
                }
                confirmedMode = .publicOnly
            case .lanAndPublic:
                if parsed == .lanAndPublic {
                    confirmedMode = .lanAndPublic
                } else if parsed == .lanOnly {
                    confirmedMode = .lanOnly
                } else {
                    closeTunnelInternal(tunnelId: tunnelId, reason: "egress_mode_mismatch", notifyRemote: true)
                    throw EdgeFailure(.edgeConflict, localDetail: "server returned mismatched egressMode")
                }
            }
        } else {
            // Older v1.8.8 Daemon omitting `egressMode`:
            // - `public_only` (no LAN subnet) CANNOT operate safely -> fail closed!
            // - `lan_and_public` / `lan_only` -> strictly narrow to `.lanOnly`!
            switch targetMode {
            case .publicOnly:
                closeTunnelInternal(tunnelId: tunnelId, reason: "egress_unsupported", notifyRemote: true)
                throw EdgeFailure(.edgeConflict, localDetail: "Mac Daemon 版本过旧，不支持仅公网/蜂窝跳板出口")
            case .lanOnly, .lanAndPublic:
                confirmedMode = .lanOnly
            }
        }
        rec.egressMode = confirmedMode

        if let serverIdle = reply.idleTimeoutSec, serverIdle > 0 {
            // Only narrow (never exceed what the user consented to, #7938 ①)
            rec.idleTimeoutSec = min(rec.idleTimeoutSec, serverIdle)
        }
        // Switch `expiresAtWallMs` from the 30s approval deadline to the active tunnel TTL expiry (capped by server `expiresAt`, #7949)
        let localPostApprovalWallExp = wallNowMsProvider() + Int64(rec.ttlSec) * 1000
        if let serverExp = reply.expiresAt, serverExp > 0 {
            rec.expiresAtWallMs = min(localPostApprovalWallExp, serverExp)
        } else {
            rec.expiresAtWallMs = localPostApprovalWallExp
        }

        // Enforce strict wsPath == "/edge/tunnel/ws" before opening WebSocket (#7939 I3)
        let wsPath = reply.wsPath ?? "/edge/tunnel/ws"
        guard wsPath == "/edge/tunnel/ws" else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "invalid_ws_path", notifyRemote: true)
            throw EdgeFailure(.edgeBadRequest, localDetail: "server returned disallowed wsPath")
        }

        // Transition accepted -> opening and dial TLS-pinned `wss://` bounded by remaining attachTimeout (10s, #7939 I3)
        rec.state = .opening
        emitSnapshot()

        let elapsedAttachMs = afterAcceptNow - (rec.acceptedBootMonoMs ?? afterAcceptNow)
        let remainingAttachMs = EdgeTunnelConstants.attachTimeoutMs - elapsedAttachMs
        guard remainingAttachMs > 0 else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "attach_timeout", notifyRemote: true)
            throw EdgeFailure(.edgeExpired, localDetail: "attach timeout elapsed before WebSocket open")
        }

        let ws: any EdgeTunnelWebSocket
        do {
            ws = try await openWebSocketWithDeadline(
                tunnelId: tunnelId,
                attachToken: attachToken,
                pairingEpoch: rec.pairingEpoch,
                networkEpoch: rec.networkEpoch,
                wsPath: wsPath,
                timeoutMs: remainingAttachMs
            )
        } catch {
            _ = assertFresh()
            if tunnels[tunnelId] === rec {
                closeTunnelInternal(tunnelId: tunnelId, reason: "ws_connect_failed", notifyRemote: true)
            }
            throw error
        }

        // Post-connect inline freshness & revocation epoch check BEFORE activating (§1.3, §4.2, #8081 ①, #8083 #5)
        let publicStillValidPostWs = !rec.egressMode.allowsPublic
            || (allowPublicEgress && !vpnOnlyUpstreamActive && hasVerifiedNonVpnUpstreamActive && publicEgressEpoch == egressEpochAtApprove)
        let lanStillValidPostWs = !rec.egressMode.allowsLan || (localNetwork != .denied)
        guard let afterWsNow = assertFresh(),
              tunnels[tunnelId] === rec,
              !invalidated, !disabledByMac, !isVpnLockdown, gate.canAcceptNewJob,
              lanStillValidPostWs, publicStillValidPostWs,
              rec.state == .opening,
              rec.approvalGateEpochAtCreate == approvalGateEpoch,
              rec.gateEpochAtCreate == gateEpoch,
              rec.netRevEpochAtCreate == networkRevocationEpoch,
              rec.pairRevEpochAtCreate == pairingRevocationEpoch,
              rec.pairingEpoch == pairingEpoch,
              rec.networkEpoch == networkEpoch else {
            ws.close(code: .goingAway, reason: "revoked_during_ws_open")
            if tunnels[tunnelId] === rec {
                closeTunnelInternal(tunnelId: tunnelId, reason: "revoked_during_ws_open", notifyRemote: true)
            }
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "tunnel revoked while WebSocket was opening")
        }

        // attachToken goes out of scope right here — never retained on TunnelRecord!
        rec.ws = ws
        rec.state = .active
        rec.lastActivityBootMonoMs = afterWsNow
        rec.lastPongBootMonoMs = afterWsNow
        rec.lastPingSentBootMonoMs = afterWsNow
        _ = afterAcceptNow // suppress unused warning if needed

        let recInstanceId = rec.instanceId
        rec.wsReaderTask = Task { [weak self] in
            await self?.runWebSocketReceiveLoop(tunnelId: tunnelId, instanceId: recInstanceId, ws: ws)
        }
        ensureSweepTimerRunning()
        emitSnapshot()
    }

    /// Explicit foreground user **Deny** action (§1.1).
    public func deny(tunnelId: String) async {
        _ = assertFresh()
        stoppedTunnelIds.insert(tunnelId)
        guard let rec = tunnels[tunnelId], rec.state == .pendingApproval else { return }
        let body = EdgeTunnelAcceptBody(
            decision: "deny",
            errorCode: EdgeErrorCode.edgeDenied.rawValue,
            pairingEpoch: rec.pairingEpoch,
            networkEpoch: rec.networkEpoch,
            allowedSubnet: nil
        )
        closeTunnelInternal(tunnelId: tunnelId, reason: "user_denied", notifyRemote: false)
        _ = try? await api.edgeTunnelAccept(tunnelId: tunnelId, body: body)
    }

    /// User taps **Stop** on the active banner or Settings (§1.1, §4.3). Idempotent and NEVER auto-reopens.
    public func stopTunnel(tunnelId: String, reason: String = "user_stopped") async {
        _ = assertFresh()
        stoppedTunnelIds.insert(tunnelId)
        closeTunnelInternal(tunnelId: tunnelId, reason: reason, notifyRemote: true)
    }

    // MARK: - WebSocket Binary Mux Loop & Frame Dispatch (Rev 5 §2.2)

    private func runWebSocketReceiveLoop(tunnelId: String, instanceId: UUID, ws: any EdgeTunnelWebSocket) async {
        while !Task.isCancelled {
            let rawFrame: Data
            do {
                rawFrame = try await ws.receiveBinary()
            } catch {
                break
            }
            // Synchronous inline `assertFresh()` on every frame BEFORE updating any timestamp or touching any stream!
            guard let now = assertFresh() else { return }
            guard let rec = tunnels[tunnelId], rec.instanceId == instanceId, rec.state == .active else { return }
            await handleIncomingBinaryFrame(rawFrame, tunnelId: tunnelId, record: rec, nowBootMonoMs: now)
            if tunnels[tunnelId]?.instanceId != instanceId || rec.state != .active { return }
        }
        _ = assertFresh()
        if let rec = tunnels[tunnelId], rec.instanceId == instanceId, !rec.state.isTerminal {
            closeTunnelInternal(tunnelId: tunnelId, reason: "ws_closed", notifyRemote: false)
        }
    }

    /// Exposed internally for deterministic wake/protocol unit tests without waiting on a timer.
    internal func handleIncomingBinaryFrame(_ raw: Data, tunnelId: String) async {
        guard let now = assertFresh() else { return }
        guard let rec = tunnels[tunnelId], rec.state == .active else { return }
        await handleIncomingBinaryFrame(raw, tunnelId: tunnelId, record: rec, nowBootMonoMs: now)
    }

    private func handleIncomingBinaryFrame(
        _ raw: Data,
        tunnelId: String,
        record rec: TunnelRecord,
        nowBootMonoMs now: Int64
    ) async {
        let frame: EdgeTunnelMuxFrame
        do {
            frame = try EdgeTunnelMuxFrame.decode(raw)
        } catch EdgeTunnelMuxCodecError.unknownVersion, EdgeTunnelMuxCodecError.unknownType,
                EdgeTunnelMuxCodecError.tooShort, EdgeTunnelMuxCodecError.payloadLengthMismatch {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            return
        } catch EdgeTunnelMuxCodecError.oversizedMessage, EdgeTunnelMuxCodecError.payloadTooLarge {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .messageTooBig)
            return
        } catch {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            return
        }

        switch frame.type {
        case .ping:
            guard let nonce = frame.decodeNonce() else {
                closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
                return
            }
            // PING/PONG NEVER resets `lastActivityBootMonoMs` (§4.2)
            sendFrameBestEffort(EdgeTunnelMuxFrame.pong(nonce: nonce), on: rec)

        case .pong:
            guard frame.decodeNonce() != nil else {
                closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
                return
            }
            // Update dead-man liveness timestamp ONLY after `assertFresh()` already succeeded; NEVER resets idle timer (§4.2)
            rec.lastPongBootMonoMs = now

        case .open:
            handleOpenFrame(frame, tunnelId: tunnelId, record: rec, nowBootMonoMs: now)

        case .data:
            handleDataFrame(frame, tunnelId: tunnelId, record: rec, nowBootMonoMs: now)

        case .window:
            handleWindowFrame(frame, tunnelId: tunnelId, record: rec)

        case .fin:
            handleFinFrame(frame, tunnelId: tunnelId, record: rec)

        case .rst:
            handleRstFrame(frame, tunnelId: tunnelId, record: rec)

        case .openOk, .openErr:
            // Unexpected Phone->Daemon frame received from Daemon -> protocol error
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
        }
    }

    private func handleOpenFrame(
        _ frame: EdgeTunnelMuxFrame,
        tunnelId: String,
        record rec: TunnelRecord,
        nowBootMonoMs now: Int64
    ) {
        let sid = frame.streamId
        // StreamId must be strictly monotonically increasing (> 0, never reused) (§2.2)
        guard sid > 0, sid > rec.lastSeenStreamId else {
            if sid == 0 {
                closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            } else {
                sendFrameBestEffort(EdgeTunnelMuxFrame.rst(streamId: sid, reason: .protocolError), on: rec)
            }
            return
        }
        rec.lastSeenStreamId = sid
        if sid == UInt32.max {
            // Reaching 0xFFFFFFFF tears down tunnel cleanly (§2.2)
            sendOpenErr(streamId: sid, code: .limitExceeded, on: rec)
            closeTunnelInternal(tunnelId: tunnelId, reason: "stream_id_exhausted", notifyRemote: true)
            return
        }

        // OPEN resets idle activity (ONLY after `assertFresh()` already passed)
        rec.lastActivityBootMonoMs = now

        guard rec.streams.count + rec.openingStreams.count < EdgeTunnelConstants.maxConcurrentStreams else {
            sendOpenErr(streamId: sid, code: .limitExceeded, on: rec)
            return
        }

        guard let openPayload = try? JSONDecoder().decode(EdgeTunnelOpenPayload.self, from: frame.payload) else {
            sendOpenErr(streamId: sid, code: .aclDenied, on: rec)
            return
        }

        // Snapshot current Wi-Fi, Hotspot, LAN kind, egress mode, ports, local IPs, and revocation epochs for independent phone-side ACL & dial
        let wifiSnap = self.wifiInfo
        let hotspotSnap = self.hotspotInfo
        let lanKindSnap = rec.lanKind
        let egressModeSnap = rec.egressMode
        let vpnLockdownSnap = self.isVpnLockdown
        let dnsServer = rec.effectiveDnsServer
        let localIps = self.localInterfaceIps()
        let blockedPorts = self.forbiddenPorts()
        let loopbackAllow = self.testAllowLoopbackHosts
        let resolver = self.dnsResolver
        let sysResolver = self.systemDnsResolver
        let dialer = self.dialer
        let expectedGate = rec.gateEpochAtCreate
        let expectedNetRev = rec.netRevEpochAtCreate
        let expectedPairRev = rec.pairRevEpochAtCreate
        let expectedPublicEpoch = rec.publicEgressEpochAtApprove
        let recInstanceId = rec.instanceId

        let task = Task { [weak self] in
            guard let self else { return }
            let aclResult = await EdgeTunnelACL.resolveAndVerifyOpen(
                openPayload,
                wifi: wifiSnap,
                hotspot: hotspotSnap,
                lanKind: lanKindSnap,
                egressMode: egressModeSnap,
                vpnLockdown: vpnLockdownSnap,
                explicitDnsServer: dnsServer,
                localIps: localIps,
                forbiddenPorts: blockedPorts,
                testAllowLoopbackHosts: loopbackAllow,
                dnsResolver: resolver,
                systemDnsResolver: sysResolver
            )
            switch aclResult {
            case .failure(let errCode):
                if errCode == .permDenied {
                    await self.handleStreamPolicyDenied(tunnelId: tunnelId, expectedNetRev: expectedNetRev)
                }
                await self.finishOpeningWithError(tunnelId: tunnelId, instanceId: recInstanceId, streamId: sid, code: errCode)
            case .success(let target):
                // Mandatory post-DNS / pre-dial freshness & revocation epoch check BEFORE opening any new socket (#7848 ①, #7939 I4, #8076)
                let stillAllowed = await self.canProceedToDial(
                    tunnelId: tunnelId,
                    instanceId: recInstanceId,
                    streamId: sid,
                    isPublicTarget: target.isPublicTarget,
                    expectedGate: expectedGate,
                    expectedNetRev: expectedNetRev,
                    expectedPairRev: expectedPairRev,
                    expectedPublicEpoch: expectedPublicEpoch
                )
                guard stillAllowed, !Task.isCancelled else { return }

                let dialResult = await dialer.dial(
                    target: target,
                    timeoutSec: EdgeTunnelConstants.openConnectTimeoutSec,
                    onPolicyDenied: { [weak self] in
                        Task { await self?.handleStreamPolicyDenied(tunnelId: tunnelId, expectedNetRev: expectedNetRev) }
                    }
                )
                switch dialResult {
                case .failure(let errCode):
                    await self.finishOpeningWithError(tunnelId: tunnelId, instanceId: recInstanceId, streamId: sid, code: errCode)
                case .success(let conn):
                    await self.finishOpeningWithConnection(
                        tunnelId: tunnelId,
                        instanceId: recInstanceId,
                        streamId: sid,
                        conn: conn,
                        isPublicTarget: target.isPublicTarget,
                        expectedGate: expectedGate,
                        expectedNetRev: expectedNetRev,
                        expectedPairRev: expectedPairRev,
                        expectedPublicEpoch: expectedPublicEpoch
                    )
                }
            }
        }
        rec.openingStreams[sid] = task
    }

    private func canProceedToDial(
        tunnelId: String,
        instanceId: UUID,
        streamId: UInt32,
        isPublicTarget: Bool,
        expectedGate: Int,
        expectedNetRev: Int,
        expectedPairRev: Int,
        expectedPublicEpoch: Int
    ) -> Bool {
        guard assertFresh() != nil,
              gateEpoch == expectedGate,
              networkRevocationEpoch == expectedNetRev,
              pairingRevocationEpoch == expectedPairRev,
              let rec = tunnels[tunnelId],
              rec.instanceId == instanceId,
              rec.state == .active,
              canActiveTunnelOperate(for: rec),
              rec.openingStreams[streamId] != nil else {
            return false
        }
        if isPublicTarget {
            guard rec.egressMode.allowsPublic,
                  allowPublicEgress,
                  publicEgressEpoch == expectedPublicEpoch else {
                return false
            }
        }
        return true
    }

    private func openWebSocketWithDeadline(
        tunnelId: String,
        attachToken: String,
        pairingEpoch: String,
        networkEpoch: String,
        wsPath: String,
        timeoutMs: Int64
    ) async throws -> any EdgeTunnelWebSocket {
        let apiRef = self.api
        let shot = SingleShotContinuation<any EdgeTunnelWebSocket>()
        let taskBox = LockedBox<Task<Void, Never>?>(nil)
        let remSec = max(0.05, Double(timeoutMs) / 1000.0)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<any EdgeTunnelWebSocket, Error>) in
                shot.install(cont)
                if Task.isCancelled {
                    shot.finish(.failure(CancellationError()))
                    return
                }
                let timerQueue = DispatchQueue(label: "com.agentswitch.edge.tunnel.attach.deadline")
                timerQueue.asyncAfter(deadline: .now() + remSec) {
                    if shot.finish(.failure(EdgeFailure(.edgeExpired, localDetail: "WebSocket attach timed out"))) {
                        taskBox.withLock { $0?.cancel() }
                    }
                }
                let openTask = Task {
                    do {
                        let ws = try await apiRef.edgeTunnelOpenWebSocket(
                            tunnelId: tunnelId,
                            attachToken: attachToken,
                            pairingEpoch: pairingEpoch,
                            networkEpoch: networkEpoch,
                            wsPath: wsPath
                        )
                        if !shot.finish(.success(ws)) {
                            ws.close(code: .goingAway, reason: "attach_timeout")
                        }
                    } catch {
                        shot.finish(.failure(error))
                    }
                }
                taskBox.withLock { $0 = openTask }
            }
        } onCancel: {
            if shot.finish(.failure(CancellationError())) {
                taskBox.withLock { $0?.cancel() }
            }
        }
    }

    private func handleStreamPolicyDenied(tunnelId: String, expectedNetRev: Int) {
        _ = assertFresh()
        guard networkRevocationEpoch == expectedNetRev else { return }
        localNetwork = .denied
        networkRevocationEpoch += 1
        onLocalNetworkPolicyDenied?()
        revokeAll(reason: "permission_denied", notifyRemote: true)
    }

    private func finishOpeningWithError(
        tunnelId: String,
        instanceId: UUID,
        streamId: UInt32,
        code: EdgeTunnelOpenErrCode
    ) {
        _ = assertFresh()
        guard let rec = tunnels[tunnelId],
              rec.instanceId == instanceId,
              rec.state == .active,
              rec.openingStreams.removeValue(forKey: streamId) != nil else {
            return
        }
        sendOpenErr(streamId: streamId, code: code, on: rec)
    }

    private func finishOpeningWithConnection(
        tunnelId: String,
        instanceId: UUID,
        streamId: UInt32,
        conn: any EdgeTunnelStreamConnection,
        isPublicTarget: Bool,
        expectedGate: Int,
        expectedNetRev: Int,
        expectedPairRev: Int,
        expectedPublicEpoch: Int
    ) {
        // Inline freshness & revocation epoch check BEFORE replying OPEN_OK or forwarding a single byte (§1.5, §4.2, #8076)
        guard let now = assertFresh(),
              let rec = tunnels[tunnelId],
              rec.instanceId == instanceId,
              rec.state == .active,
              canActiveTunnelOperate(for: rec),
              (!isPublicTarget || (rec.egressMode.allowsPublic && allowPublicEgress && publicEgressEpoch == expectedPublicEpoch)),
              gateEpoch == expectedGate,
              networkRevocationEpoch == expectedNetRev,
              pairingRevocationEpoch == expectedPairRev,
              rec.openingStreams.removeValue(forKey: streamId) != nil,
              rec.streams.count < EdgeTunnelConstants.maxConcurrentStreams else {
            conn.cancel()
            return
        }

        rec.lastActivityBootMonoMs = now
        let streamRec = TunnelStreamRecord(streamId: streamId, conn: conn)
        rec.streams[streamId] = streamRec

        if let okFrame = try? EdgeTunnelMuxFrame.openOk(streamId: streamId, ip: conn.connectedIp, port: conn.connectedPort) {
            sendFrameBestEffort(okFrame, on: rec)
        }
        emitSnapshot()

        // Start LAN -> Daemon reader pump bounded by `sendWindow` (64 KiB initial window)
        streamRec.readerTask = Task { [weak self] in
            await self?.runStreamReaderLoop(tunnelId: tunnelId, instanceId: instanceId, streamId: streamId)
        }
    }

    private func handleDataFrame(
        _ frame: EdgeTunnelMuxFrame,
        tunnelId: String,
        record rec: TunnelRecord,
        nowBootMonoMs now: Int64
    ) {
        let sid = frame.streamId
        guard sid > 0 else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            return
        }
        guard let stream = rec.streams[sid], !stream.isClosed else {
            sendFrameBestEffort(EdgeTunnelMuxFrame.rst(streamId: sid, reason: .reset), on: rec)
            return
        }
        // Reject DATA > 32 KiB, DATA after remote FIN, or DATA exceeding remaining recvWindow -> RST(protocol_error) (§2.2)
        if frame.payload.count > EdgeTunnelConstants.maxFramePayload
            || stream.remoteFinReceived
            || frame.payload.count > stream.recvWindow {
            destroyStream(streamId: sid, record: rec, sendRstReason: .protocolError)
            return
        }
        rec.lastActivityBootMonoMs = now
        rec.bytesIn += Int64(frame.payload.count)
        stream.recvWindow -= frame.payload.count
        stream.pendingWriteItems.append(.data(frame.payload))
        startStreamWriterIfNeeded(tunnelId: tunnelId, record: rec, stream: stream)
    }

    private func handleWindowFrame(_ frame: EdgeTunnelMuxFrame, tunnelId: String, record rec: TunnelRecord) {
        let sid = frame.streamId
        guard sid > 0 else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            return
        }
        guard let stream = rec.streams[sid], !stream.isClosed else {
            return
        }
        guard let delta = frame.decodeWindowDelta(), delta > 0 else {
            // delta == 0 or malformed WINDOW -> RST(protocol_error) (§2.2)
            destroyStream(streamId: sid, record: rec, sendRstReason: .protocolError)
            return
        }
        let nextWindow = Int64(stream.sendWindow) + Int64(delta)
        guard nextWindow <= Int64(EdgeTunnelConstants.maxWindowBytes) else {
            // Tight overflow guard (> 262_144) -> RST(protocol_error) (§2.2)
            destroyStream(streamId: sid, record: rec, sendRstReason: .protocolError)
            return
        }
        stream.sendWindow = Int(nextWindow)
        if let waiter = stream.readWaiter {
            stream.readWaiter = nil
            waiter.resume()
        }
    }

    private func handleFinFrame(_ frame: EdgeTunnelMuxFrame, tunnelId: String, record rec: TunnelRecord) {
        let sid = frame.streamId
        guard sid > 0 else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            return
        }
        guard frame.payload.isEmpty else {
            destroyStream(streamId: sid, record: rec, sendRstReason: .protocolError)
            return
        }
        guard let stream = rec.streams[sid], !stream.isClosed else {
            return
        }
        guard !stream.remoteFinReceived else { return }
        stream.remoteFinReceived = true
        stream.pendingWriteItems.append(.fin)
        startStreamWriterIfNeeded(tunnelId: tunnelId, record: rec, stream: stream)
    }

    private func handleRstFrame(_ frame: EdgeTunnelMuxFrame, tunnelId: String, record rec: TunnelRecord) {
        let sid = frame.streamId
        guard sid > 0 else {
            closeTunnelInternal(tunnelId: tunnelId, reason: "protocol_error", notifyRemote: true, wsCloseCode: .protocolError)
            return
        }
        if let opening = rec.openingStreams.removeValue(forKey: sid) {
            opening.cancel()
        }
        if rec.streams[sid] != nil {
            destroyStream(streamId: sid, record: rec, sendRstReason: nil)
        }
    }

    // MARK: - Stream Serialized Writer (FIFO DATA + SHUT_WR FIN + Batched >=16KB WINDOW Replenishment)

    private func startStreamWriterIfNeeded(tunnelId: String, record rec: TunnelRecord, stream: TunnelStreamRecord) {
        guard !stream.writePumpActive, !stream.isClosed else { return }
        stream.writePumpActive = true
        let instanceId = rec.instanceId
        let sid = stream.streamId
        stream.writerTask = Task { [weak self] in
            await self?.runStreamWriterLoop(tunnelId: tunnelId, instanceId: instanceId, streamId: sid)
        }
    }

    private func runStreamWriterLoop(tunnelId: String, instanceId: UUID, streamId: UInt32) async {
        while !Task.isCancelled {
            guard assertFresh() != nil,
                  let rec = tunnels[tunnelId],
                  rec.instanceId == instanceId,
                  rec.state == .active,
                  let stream = rec.streams[streamId],
                  !stream.isClosed else {
                tunnels[tunnelId]?.streams[streamId]?.writePumpActive = false
                return
            }
            guard !stream.pendingWriteItems.isEmpty else {
                stream.writePumpActive = false
                return
            }
            let item = stream.pendingWriteItems.removeFirst()
            let conn = stream.conn
            switch item {
            case .data(let chunk):
                do {
                    try await conn.write(chunk)
                } catch {
                    if let curRec = tunnels[tunnelId], curRec.instanceId == instanceId,
                       let curStream = curRec.streams[streamId] {
                        curStream.writePumpActive = false
                        if !curStream.isClosed {
                            destroyStream(streamId: streamId, record: curRec, sendRstReason: .reset)
                        }
                    }
                    return
                }
                guard assertFresh() != nil,
                      let curRec = tunnels[tunnelId], curRec.instanceId == instanceId, curRec.state == .active,
                      let curStream = curRec.streams[streamId], !curStream.isClosed else {
                    tunnels[tunnelId]?.streams[streamId]?.writePumpActive = false
                    return
                }
                curStream.unackedConsumed += chunk.count
                // Batched credit replenishment once >= 16 KiB drained to local socket (§2.2)
                if !curStream.remoteFinReceived && curStream.unackedConsumed >= EdgeTunnelConstants.windowReplenishThreshold {
                    let credit = curStream.unackedConsumed
                    curStream.unackedConsumed = 0
                    curStream.recvWindow += credit
                    sendFrameBestEffort(EdgeTunnelMuxFrame.window(streamId: streamId, delta: UInt32(credit)), on: curRec)
                }

            case .fin:
                do {
                    try await conn.sendHalfClose()
                } catch {
                    if let curRec = tunnels[tunnelId], curRec.instanceId == instanceId,
                       let curStream = curRec.streams[streamId] {
                        curStream.writePumpActive = false
                        if !curStream.isClosed {
                            destroyStream(streamId: streamId, record: curRec, sendRstReason: .reset)
                        }
                    }
                    return
                }
                guard assertFresh() != nil,
                      let curRec = tunnels[tunnelId], curRec.instanceId == instanceId,
                      let curStream = curRec.streams[streamId], !curStream.isClosed else {
                    tunnels[tunnelId]?.streams[streamId]?.writePumpActive = false
                    return
                }
                if curStream.remoteFinReceived && curStream.localFinSent {
                    curStream.writePumpActive = false
                    destroyStream(streamId: streamId, record: curRec, sendRstReason: nil)
                    return
                }
            }
        }
        tunnels[tunnelId]?.streams[streamId]?.writePumpActive = false
    }

    // MARK: - Stream LAN Reader (Window-Paced Backpressure + Half-Close FIN)

    private func runStreamReaderLoop(tunnelId: String, instanceId: UUID, streamId: UInt32) async {
        while !Task.isCancelled {
            guard assertFresh() != nil,
                  let rec = tunnels[tunnelId],
                  rec.instanceId == instanceId,
                  rec.state == .active,
                  let stream = rec.streams[streamId],
                  !stream.isClosed,
                  !stream.localFinSent else {
                return
            }

            // Pause reading whenever peer sendWindow == 0 until WINDOW frame arrives (§2.2)
            while let curRec = tunnels[tunnelId], curRec.instanceId == instanceId, curRec.state == .active,
                  let curStream = curRec.streams[streamId], !curStream.isClosed, curStream.sendWindow <= 0 {
                guard !Task.isCancelled else { return }
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if curStream.isClosed || curStream.sendWindow > 0 || tunnels[tunnelId]?.instanceId != instanceId || curRec.state != .active {
                        cont.resume()
                    } else {
                        curStream.readWaiter = cont
                    }
                }
                guard assertFresh() != nil else { return }
            }

            guard let activeRec = tunnels[tunnelId],
                  activeRec.instanceId == instanceId,
                  activeRec.state == .active,
                  let activeStream = activeRec.streams[streamId],
                  !activeStream.isClosed,
                  !activeStream.localFinSent else {
                return
            }

            let readCap = min(activeStream.sendWindow, EdgeTunnelConstants.maxFramePayload)
            let conn = activeStream.conn
            let chunk: Data
            let isEOF: Bool
            do {
                (chunk, isEOF) = try await conn.read(maxLength: readCap)
            } catch {
                _ = assertFresh()
                if let curRec = tunnels[tunnelId], curRec.instanceId == instanceId,
                   let curStream = curRec.streams[streamId], !curStream.isClosed {
                    destroyStream(streamId: streamId, record: curRec, sendRstReason: .reset)
                }
                return
            }

            // Inline freshness check BEFORE forwarding any bytes or updating activity!
            guard let now = assertFresh(),
                  let curRec = tunnels[tunnelId],
                  curRec.instanceId == instanceId,
                  curRec.state == .active,
                  let curStream = curRec.streams[streamId],
                  !curStream.isClosed else {
                return
            }

            if !chunk.isEmpty {
                var offset = 0
                while offset < chunk.count {
                    let sliceEnd = min(offset + EdgeTunnelConstants.maxFramePayload, chunk.count)
                    let slice = chunk.subdata(in: offset..<sliceEnd)
                    curStream.sendWindow = max(0, curStream.sendWindow - slice.count)
                    curRec.bytesOut += Int64(slice.count)
                    curRec.lastActivityBootMonoMs = now
                    sendFrameBestEffort(EdgeTunnelMuxFrame.data(streamId: streamId, bytes: slice), on: curRec)
                    offset = sliceEnd
                }
            }

            if isEOF {
                curStream.localFinSent = true
                sendFrameBestEffort(EdgeTunnelMuxFrame.fin(streamId: streamId), on: curRec)
                if curStream.remoteFinReceived && curStream.pendingWriteItems.isEmpty && !curStream.writePumpActive {
                    destroyStream(streamId: streamId, record: curRec, sendRstReason: nil)
                }
                return
            }
        }
    }

    // MARK: - Stream & Tunnel Teardown Helpers (Idempotent, Zero-Leak)

    private func sendOpenErr(streamId: UInt32, code: EdgeTunnelOpenErrCode, on rec: TunnelRecord) {
        if let frame = try? EdgeTunnelMuxFrame.openErr(streamId: streamId, code: code) {
            sendFrameBestEffort(frame, on: rec)
        }
    }

    private func sendFrameBestEffort(_ frame: EdgeTunnelMuxFrame, on rec: TunnelRecord) {
        guard rec.ws != nil, let raw = try? frame.encode() else { return }
        rec.pendingWsFrames.append(raw)
        startWsSenderIfNeeded(for: rec)
    }

    private func startWsSenderIfNeeded(for rec: TunnelRecord) {
        guard !rec.wsSendPumpActive, let ws = rec.ws else { return }
        rec.wsSendPumpActive = true
        let tunnelId = rec.request.tunnelId
        let instanceId = rec.instanceId
        rec.wsSenderTask = Task { [weak self] in
            await self?.runWsSenderLoop(tunnelId: tunnelId, instanceId: instanceId, ws: ws)
        }
    }

    private func runWsSenderLoop(tunnelId: String, instanceId: UUID, ws: any EdgeTunnelWebSocket) async {
        while !Task.isCancelled {
            // Line-1 inline freshness check before sending any outbound mux frame (#7939 I4)
            guard assertFresh() != nil,
                  let rec = tunnels[tunnelId],
                  rec.instanceId == instanceId,
                  rec.state == .active else {
                return
            }
            guard !rec.pendingWsFrames.isEmpty else {
                rec.wsSendPumpActive = false
                return
            }
            let nextFrame = rec.pendingWsFrames.removeFirst()
            do {
                try await ws.sendBinary(nextFrame)
            } catch {
                if let curRec = tunnels[tunnelId], curRec.instanceId == instanceId {
                    curRec.wsSendPumpActive = false
                    _ = assertFresh()
                    if tunnels[tunnelId]?.instanceId == instanceId && !curRec.state.isTerminal {
                        closeTunnelInternal(tunnelId: tunnelId, reason: "ws_send_failed", notifyRemote: false)
                    }
                }
                return
            }
        }
        if let curRec = tunnels[tunnelId], curRec.instanceId == instanceId {
            curRec.wsSendPumpActive = false
        }
    }

    private func destroyStream(streamId: UInt32, record rec: TunnelRecord, sendRstReason: EdgeTunnelRstReason?) {
        guard let stream = rec.streams.removeValue(forKey: streamId) else { return }
        stream.isClosed = true
        stream.pendingWriteItems.removeAll()
        if let waiter = stream.readWaiter {
            stream.readWaiter = nil
            waiter.resume()
        }
        stream.readerTask?.cancel()
        stream.readerTask = nil
        stream.writerTask?.cancel()
        stream.writerTask = nil
        stream.conn.cancel()
        if let reason = sendRstReason {
            sendFrameBestEffort(EdgeTunnelMuxFrame.rst(streamId: streamId, reason: reason), on: rec)
        }
        emitSnapshot()
    }

    private func closeTunnelInternal(
        tunnelId: String,
        reason: String,
        notifyRemote: Bool,
        wsCloseCode: URLSessionWebSocketTask.CloseCode = .goingAway,
        emitSnapshotAfter: Bool = true
    ) {
        guard let rec = tunnels.removeValue(forKey: tunnelId) else {
            stopSweepTimerIfIdle()
            return
        }
        let wasActiveOrOpening = (rec.state == .accepted || rec.state == .opening || rec.state == .active)
        rec.state = .closing
        lastCloseReason = reason
        lastClosedTunnelId = tunnelId
        closeEventSeq += 1

        // Cancel all opening dials synchronously
        for task in rec.openingStreams.values {
            task.cancel()
        }
        rec.openingStreams.removeAll()

        // Cancel all active streams & sockets synchronously (zero-leak teardown even on blackhole/airplane mode)
        let activeStreams = Array(rec.streams.values)
        rec.streams.removeAll()
        for stream in activeStreams {
            stream.isClosed = true
            stream.pendingWriteItems.removeAll()
            if let waiter = stream.readWaiter {
                stream.readWaiter = nil
                waiter.resume()
            }
            stream.readerTask?.cancel()
            stream.readerTask = nil
            stream.writerTask?.cancel()
            stream.writerTask = nil
            stream.conn.cancel()
        }

        // Tear down WebSocket, sender & reader tasks synchronously
        rec.wsReaderTask?.cancel()
        rec.wsReaderTask = nil
        rec.wsSenderTask?.cancel()
        rec.wsSenderTask = nil
        rec.pendingWsFrames.removeAll()
        rec.wsSendPumpActive = false
        let ws = rec.ws
        rec.ws = nil
        ws?.close(code: wsCloseCode, reason: reason)

        rec.state = .closed
        if !tunnels.values.contains(where: { $0.state == .active }) {
            backgroundGraceDeadlineMonoMs = nil
            backgroundGraceEndsAtWallMs = nil
        }
        stopSweepTimerIfIdle()
        if emitSnapshotAfter {
            emitSnapshot()
        }

        if notifyRemote && wasActiveOrOpening {
            let api = self.api
            let body = EdgeTunnelCloseBody(
                reason: reason,
                pairingEpoch: rec.pairingEpoch,
                networkEpoch: rec.networkEpoch
            )
            Task {
                _ = try? await api.edgeTunnelClose(tunnelId: tunnelId, body: body)
            }
        }
    }

    private func revokeAll(reason: String, notifyRemote: Bool) {
        let ids = Array(tunnels.keys)
        for id in ids {
            // Suppress per-tunnel intermediate snapshots (2->1->0) during bulk revoke (#8047 ①)
            closeTunnelInternal(tunnelId: id, reason: reason, notifyRemote: notifyRemote, emitSnapshotAfter: false)
        }
        stopSweepTimerIfIdle()
        if !ids.isEmpty {
            emitSnapshot()
        }
    }

    // MARK: - Periodic 1s Sweep & 10s Dead-Man PING Loop (Active ONLY While Tunnels Exist)

    private func ensureSweepTimerRunning() {
        guard sweepTask == nil, !tunnels.isEmpty, !invalidated else { return }
        let interval = sweepIntervalNs
        sweepTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                if Task.isCancelled { break }
                guard let self else { break }
                let keepGoing = await self.runSweepTick()
                if !keepGoing { break }
            }
        }
    }

    private func stopSweepTimerIfIdle() {
        guard tunnels.isEmpty else { return }
        sweepTask?.cancel()
        sweepTask = nil
    }

    @discardableResult
    public func runSweepTick() -> Bool {
        guard let now = assertFresh() else {
            stopSweepTimerIfIdle()
            return false
        }
        for rec in tunnels.values where rec.state == .active {
            if now - rec.lastPingSentBootMonoMs >= EdgeTunnelConstants.pingIntervalMs {
                let nonce = rec.nextPingNonce
                rec.nextPingNonce &+= 1
                rec.lastPingSentBootMonoMs = now
                sendFrameBestEffort(EdgeTunnelMuxFrame.ping(nonce: nonce), on: rec)
            }
        }
        if tunnels.isEmpty {
            stopSweepTimerIfIdle()
            return false
        }
        return true
    }
}
