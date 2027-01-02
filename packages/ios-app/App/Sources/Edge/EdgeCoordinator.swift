import AgentSwitchKit
import Foundation
import Network
import Observation
import os
import UIKit

/// App-level `@MainActor @Observable` coordinator bridging:
/// 1. Mobile outgoing Edge provider (`EdgeRuntime`, per-node allow-list `EdgeNodeAllowList`, `NWPathMonitor`, `AppLock`, TN3179).
/// 2. Isolated remote Mac local approvals (`/edge/local-approvals/*`) — completely separate state, never mixed into
///    `EdgePendingJob`, never claiming `ExecLease`, never running mobile TLS probes (`#7191`).
@MainActor
@Observable
final class EdgeCoordinator {
    private static let credRefsKey = "edgeLocalCredentialRefs"
    private static let allowPublicTunnelEgressKey = "edgeAllowPublicTunnelEgress"

    struct EnrolledCredentialSummary: Identifiable, Equatable {
        let ref: String
        let version: String
        var id: String { ref }
    }

    /// Durable per-node allow-list (fail-closed on upgrade; never reads legacy global `edgeToolsEnabled`, `#7191`).
    @ObservationIgnored let allowList: EdgeNodeAllowList

    /// Observable mirror of `allowList.allEntries()` so SwiftUI views track per-node toggle updates cleanly.
    private(set) var nodePermissions: [String: EdgeNodePermissionEntry] = [:]
    private(set) var activeProfile: ServerProfile?

    private(set) var snapshot = EdgeRuntimeSnapshot()
    private(set) var pathSnapshot: EdgeNetworkPathSnapshot
    private(set) var lastError: String?
    private(set) var busyJobId: String?
    private(set) var probedCertByJob: [String: String] = [:]
    private(set) var probingCertJobId: String?
    private(set) var enrolledCredentials: [EnrolledCredentialSummary] = []

    /// Pending mobile approval currently presented as a foreground sheet.
    var presentedApproval: EdgePendingJob?

    /// Pure in-memory floating feedback pill state for active & recently finished Edge jobs (Plan A, `#8337`, `#8342`).
    private(set) var jobFeedbackPill: EdgeJobFeedbackPillState?

    /// Pure in-memory ring buffer of the most recent 30 redacted Edge tool invocations (Plan C, `#8394`).
    private(set) var recentJobActivities: [EdgeJobActivityRecord] = []

    /// One-shot focus token set when tapping the Plan A pill to scroll `EdgeSettingsView` directly to Recent Activity (`#8394`).
    /// Automatically cleared inside `clearJobFeedbackState()` on Mac switch, disable, lock, background, epoch change, or teardown.
    private(set) var recentActivityFocusToken: UInt64?

    // MARK: - Strictly In-Memory Reverse Jump-Host Tunnel State (Edge v1b, Rev 5)

    private(set) var tunnelSnapshot = EdgeTunnelSnapshot()
    private(set) var busyTunnelId: String?
    private(set) var tunnelError: String?
    /// Scopes `tunnelError` strictly to the originating `tunnelId` so A's late failure never bleeds onto B's sheet (#8105).
    private(set) var tunnelErrorTunnelId: String?
    /// Persistent out-of-sheet user notice for tunnel authorization rejections (e.g. `public_only` HTTP 400 or
    /// older Daemon missing `egressMode`) that outlives approval-sheet dismissal (`#8084`, `#8093`, `#8104`, `#8105`).
    private(set) var tunnelNotice: String?
    /// Layer-1 phone Settings master switch for opt-in cellular / public jump tunnel egress (persisted, default `false`, `#8076`).
    private(set) var allowPublicTunnelEgress: Bool = false
    var presentedTunnelApproval: EdgeTunnelOpenRequest?

    func tunnelError(for tunnelId: String) -> String? {
        tunnelErrorTunnelId == tunnelId ? tunnelError : nil
    }

    func dismissTunnelNotice() {
        tunnelNoticeTracker.dismiss()
        tunnelNotice = nil
    }

    var currentAllowedTunnelSubnet: String? {
        EdgeTunnelACL.computeAllowedLanTarget(wifi: pathSnapshot.wifi, hotspot: pathSnapshot.hotspot)?.subnet
    }

    var currentAllowedTunnelLanKind: EdgeTunnelLanKind {
        EdgeTunnelACL.computeAllowedLanTarget(wifi: pathSnapshot.wifi, hotspot: pathSnapshot.hotspot)?.kind ?? .none
    }

    /// True ONLY when `NWPathMonitor` explicitly reports `.cellular` without `.wifi` (`#8081 ②`, `#8560`).
    /// Uses raw upstream interface types so locally discovered offline `en0` does not hide confirmed cellular upstream.
    var isConfirmedCellularPath: Bool {
        let up = pathSnapshot.effectiveUpstreamInterfaceTypes
        return up.contains("cellular") && !up.contains("wifi")
    }

    func pendingTunnelEgressMode(for tunnelId: String) -> EdgeTunnelEgressMode {
        if let known = tunnelSnapshot.pendingModes[tunnelId] {
            return known
        }
        return currentAllowedTunnelSubnet != nil ? .lanOnly : .publicOnly
    }

    func pendingTunnelLanKind(for tunnelId: String) -> EdgeTunnelLanKind {
        if let known = tunnelSnapshot.pendingLanKinds[tunnelId] {
            return known
        }
        return currentAllowedTunnelLanKind
    }

    func setAllowPublicTunnelEgress(_ enabled: Bool) {
        #if DEBUG
        if isDemoMode {
            allowPublicTunnelEgress = enabled
            publicEgressController.setEnabled(enabled)
            if !enabled,
               let shown = presentedTunnelApproval,
               pendingTunnelEgressMode(for: shown.tunnelId) != .lanOnly {
                presentedTunnelApproval = nil
            }
            return
        }
        #endif
        UserDefaults.standard.set(enabled, forKey: Self.allowPublicTunnelEgressKey)
        allowPublicTunnelEgress = enabled
        // Synchronously bumps `publicEgressEpoch` and immediately cancels all in-flight/queued public `tcp_batch` probes (#8536 ①, #8538 ①)
        publicEgressController.setEnabled(enabled)
        if !enabled,
           let shown = presentedTunnelApproval,
           pendingTunnelEgressMode(for: shown.tunnelId) != .lanOnly {
            presentedTunnelApproval = nil
        }
        // Serialize switch updates in strict FIFO order so rapid toggles cannot race on the actor (#8104)
        pendingPublicEgressUpdates.append(enabled)
        drainPublicEgressUpdatesIfNeeded()
    }

    private func drainPublicEgressUpdatesIfNeeded() {
        guard publicEgressSyncTask == nil else { return }
        publicEgressSyncTask = Task { @MainActor [weak self] in
            while let self, !self.pendingPublicEgressUpdates.isEmpty {
                let next = self.pendingPublicEgressUpdates.removeFirst()
                if let mgr = self.tunnelManager {
                    await mgr.updateAllowPublicEgress(next)
                }
            }
            self?.publicEgressSyncTask = nil
        }
    }

    // MARK: - Isolated Remote Mac Local Approvals (`GET /edge/local-approvals/pending`, `#7191`)

    /// Pending local PC (`pc.*`) approval requests on the currently connected Mac.
    /// Completely isolated from mobile `EdgeRuntime`, `EdgePendingJob`, and `disabledByMac`.
    private(set) var remoteLocalApprovals: [EdgeLocalPendingApproval] = []
    private(set) var remoteLocalNodeName: String?
    private(set) var remoteLocalNodeFingerprint: String?
    private(set) var busyRemoteLocalJobId: String?
    private(set) var remoteLocalError: String?
    var presentedRemoteLocalApproval: EdgeLocalPendingApproval?

    let localNetwork = LocalNetworkGate()

    @ObservationIgnored private var runtime: EdgeRuntime?
    @ObservationIgnored private var tunnelManager: EdgeTunnelManager?
    @ObservationIgnored private let tunnelLiveActivity = EdgeTunnelLiveActivityController()
    @ObservationIgnored private var idleTimerController: EdgeTunnelIdleTimerController
    /// Per-request opted-in active tunnel IDs (always defaults to false per request, zero carryover, #8010 §2.2, #8016 ①).
    @ObservationIgnored private var keepAwakeTunnelIds: Set<String> = []
    @ObservationIgnored private var backgroundTaskReleaser: EdgeTunnelOneShotRelease<UIBackgroundTaskIdentifier>?
    private struct JobActivityQueueState: Sendable {
        var events: [(gen: Int, event: EdgeJobActivityEvent)] = []
        var drainScheduled = false
    }

    @ObservationIgnored private var fullTeardownInFlightCount: Int = 0
    @ObservationIgnored private var tunnelNoticeTracker = EdgeTunnelNoticeTracker()
    @ObservationIgnored private var jobFeedbackTracker = EdgeJobFeedbackTracker()
    @ObservationIgnored private var jobActivityLog = EdgeJobActivityLog()
    @ObservationIgnored private var nextRecentActivityFocusToken: UInt64 = 1
    @ObservationIgnored private var jobFeedbackTimerTask: Task<Void, Never>?
    @ObservationIgnored private let jobActivityQueue = OSAllocatedUnfairLock(initialState: JobActivityQueueState())
    @ObservationIgnored private var pendingPublicEgressUpdates: [Bool] = []
    @ObservationIgnored private var publicEgressSyncTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundGraceActiveDeadlineMonoMs: Int64?
    @ObservationIgnored private var backgroundGraceTimerTask: Task<Void, Never>?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var probeGen = 0
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var wifiMonitor: NWPathMonitor?
    @ObservationIgnored private let wifiMonitorAvailableBox = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private var interfacePollTask: Task<Void, Never>?
    @ObservationIgnored private var topologyTracker = EdgeNetworkTopologyTracker()
    @ObservationIgnored private let pathBox: OSAllocatedUnfairLock<EdgeNetworkPathSnapshot>
    @ObservationIgnored private let portsBox: OSAllocatedUnfairLock<Set<Int>>
    @ObservationIgnored private let publicEgressController: EdgePublicEgressController
    @ObservationIgnored private var boundKey: String?
    @ObservationIgnored private var boundFingerprint: String?
    @ObservationIgnored private var boundDeviceId: String?
    @ObservationIgnored private var pendingNotificationJob: (jobId: String, nodeFingerprint: String, seq: Int)?
    @ObservationIgnored private var notificationSeq = 0
    @ObservationIgnored private var flushingNotificationKey: (gen: Int, seq: Int)?
    @ObservationIgnored private var bindingGen = 0
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var isAppUnlocked = true
    @ObservationIgnored private var isDeviceUnlocked = true
    @ObservationIgnored private var isDemoMode = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    // Isolated remote Mac local-approval polling state
    @ObservationIgnored private var remoteLocalAPI: (any EdgeLocalApprovalsAPI)?
    @ObservationIgnored private var remoteLocalPollTask: Task<Void, Never>?
    @ObservationIgnored private var remoteLocalBoundKey: String?
    @ObservationIgnored private var remoteLocalGen = 0
    @ObservationIgnored private var remoteLocalFetchSeq = 0
    @ObservationIgnored private var retiringRuntimesByFingerprint: [String: [EdgeRuntime]] = [:]
    @ObservationIgnored private var nodeForgetGenByFingerprint: [String: Int] = [:]

    var currentRemoteLocalBindingGen: Int { remoteLocalGen }

    init(allowList: EdgeNodeAllowList = EdgeNodeAllowList()) {
        self.allowList = allowList
        self.nodePermissions = allowList.allEntries()
        let initialPublicEgress = UserDefaults.standard.bool(forKey: Self.allowPublicTunnelEgressKey)
        self.allowPublicTunnelEgress = initialPublicEgress
        self.publicEgressController = EdgePublicEgressController(enabled: initialPublicEgress)
        self.idleTimerController = EdgeTunnelIdleTimerController { disabled in
            MainActor.assumeIsolated {
                UIApplication.shared.isIdleTimerDisabled = disabled
            }
        }
        let initialPath = EdgeNetworkPathSnapshot(
            status: "unsatisfied",
            interfaceTypes: [],
            upstreamInterfaceTypes: [],
            isExpensive: false,
            isConstrained: false,
            supportsIPv4: false,
            supportsIPv6: false,
            networkEpoch: nil,
            observedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            backhaulReady: .offline
        )
        self.pathSnapshot = initialPath
        self.pathBox = OSAllocatedUnfairLock(initialState: initialPath)
        self.portsBox = OSAllocatedUnfairLock(initialState: [4713, 4714])
        self.isDeviceUnlocked = UIApplication.shared.isProtectedDataAvailable
        reloadEnrolledCredentials()
        startPathMonitor()
        observeDeviceLock()
        let liveCtrl = self.tunnelLiveActivity
        Task {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "uiDemo") { return }
            #endif
            await liveCtrl.cleanupOrphanedOnLaunch()
        }
    }

    // MARK: - Per-Node Outgoing Edge Allow-List (`#7191`)

    func reloadNodePermissions() {
        #if DEBUG
        if isDemoMode { return }
        #endif
        nodePermissions = allowList.allEntries()
    }

    func isNodeEnabled(fingerprint: String, deviceId: String) -> Bool {
        let norm = EdgeNodeAllowList.normalizeFingerprint(fingerprint)
        let cleanDev = deviceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !norm.isEmpty, !cleanDev.isEmpty, let entry = nodePermissions[norm] else { return false }
        return entry.enabled && entry.deviceId == cleanDev
    }

    func isNodeEnabled(_ profile: ServerProfile?) -> Bool {
        guard let profile else { return false }
        return isNodeEnabled(fingerprint: profile.fingerprint, deviceId: profile.deviceId)
    }

    func nodeEntry(for fingerprint: String) -> EdgeNodePermissionEntry? {
        let norm = EdgeNodeAllowList.normalizeFingerprint(fingerprint)
        return nodePermissions[norm]
    }

    func enabledNodeCount(among servers: [ServerProfile]) -> Int {
        servers.reduce(into: 0) { count, server in
            if isNodeEnabled(fingerprint: server.fingerprint, deviceId: server.deviceId) {
                count += 1
            }
        }
    }

    /// Whether the currently active paired Mac is enabled on this phone's outgoing Edge allow-list.
    var isActiveNodeEnabled: Bool {
        isNodeEnabled(activeProfile)
    }

    /// Toggle outgoing `mobile.*` Edge Tools for a specific paired Mac `(fingerprint, deviceId)`.
    func setNodeEnabled(_ on: Bool, fingerprint: String, deviceId: String) {
        let norm = EdgeNodeAllowList.normalizeFingerprint(fingerprint)
        guard !norm.isEmpty else { return }
        #if DEBUG
        if isDemoMode {
            nodePermissions[norm] = EdgeNodePermissionEntry(
                enabled: on,
                deviceId: deviceId,
                pairingEpoch: on ? nodePermissions[norm]?.pairingEpoch : nil
            )
            if !on, let active = activeProfile, EdgeNodeAllowList.normalizeFingerprint(active.fingerprint) == norm {
                snapshot = EdgeRuntimeSnapshot()
                tunnelSnapshot = EdgeTunnelSnapshot()
                presentedTunnelApproval = nil
                presentedApproval = nil
                clearJobFeedbackState()
            }
            return
        }
        #endif
        allowList.setEnabled(on, fingerprint: norm, deviceId: deviceId)
        if on {
            nodeForgetGenByFingerprint[norm, default: 0] += 1
        }
        reloadNodePermissions()
        if !on, boundFingerprint == norm {
            teardownActiveRuntime()
            boundKey = nil
            boundFingerprint = nil
            boundDeviceId = nil
            snapshot = EdgeRuntimeSnapshot()
            clearJobFeedbackState()
        }
        syncGate()
    }

    // MARK: - Device-Local Field Credentials (Keychain `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, #6735 B3)

    func reloadEnrolledCredentials() {
        let refs = UserDefaults.standard.stringArray(forKey: Self.credRefsKey) ?? []
        let vault = KeychainEdgeCredentialVault()
        var rows: [EnrolledCredentialSummary] = []
        for ref in refs {
            if let ver = try? vault.version(ref: ref), !ver.isEmpty {
                rows.append(EnrolledCredentialSummary(ref: ref, version: ver))
            }
        }
        enrolledCredentials = rows
    }

    func credentialVersion(ref: String) -> String? {
        try? KeychainEdgeCredentialVault().version(ref: ref)
    }

    func saveLocalCredential(ref: String, account: String?, value: String) throws {
        let cleanRef = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRef.isEmpty, cleanRef != "none", !value.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "credential ref and secret value are required")
        }
        let version = "v-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())"
        let cleanAccount = account?.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = EdgeLocalSecretRecord(
            ref: cleanRef,
            version: version,
            value: value,
            account: (cleanAccount?.isEmpty == false) ? cleanAccount : nil
        )
        try KeychainEdgeCredentialVault().save(record)
        var refs = UserDefaults.standard.stringArray(forKey: Self.credRefsKey) ?? []
        if !refs.contains(cleanRef) {
            refs.append(cleanRef)
            UserDefaults.standard.set(refs, forKey: Self.credRefsKey)
        }
        reloadEnrolledCredentials()
    }

    func deleteLocalCredential(ref: String) {
        do {
            try KeychainEdgeCredentialVault().delete(ref: ref)
            var refs = UserDefaults.standard.stringArray(forKey: Self.credRefsKey) ?? []
            refs.removeAll { $0 == ref }
            UserDefaults.standard.set(refs, forKey: Self.credRefsKey)
            reloadEnrolledCredentials()
        } catch {
            // Keep ref visible and surface error if Keychain delete failed (#6849)
            lastError = "删除本地凭据失败：\(error.localizedDescription)"
        }
    }

    var currentGate: EdgeExecutionGate {
        EdgeExecutionGate(
            isForeground: isForeground,
            isDeviceUnlocked: isDeviceUnlocked,
            isAppUnlocked: isAppUnlocked,
            edgeEnabled: isActiveNodeEnabled
        )
    }

    var capabilities: [EdgeCapabilityManifest] {
        EdgeMobileCapabilities.manifests(localNetwork: localNetwork.state)
    }

    var pendingApprovalCount: Int {
        snapshot.pendingApprovals.count + remoteLocalApprovals.count
    }

    /// Re-bind `EdgeRuntime` and remote Mac local-approval polling whenever the active paired Mac,
    /// connection endpoint, paired ports, or per-node enablement changes (`#7191`).
    func syncConnection(
        profile: ServerProfile?,
        api: AgentSwitchAPI?,
        endpoint: APIEndpoint?,
        allPairedPorts: Set<Int> = []
    ) {
        #if DEBUG
        if isDemoMode { return }
        #endif

        activeProfile = profile

        if endpoint?.kind == .lan {
            localNetwork.markGrantedFromLAN()
            syncPathSnapshotPermission()
        }

        // Collect ALL paired Mac control ports + default daemon 4713 + Clash 4714 dynamically (#6711, #6735 P1)
        var ports = allPairedPorts
        ports.insert(4713)
        ports.insert(4714)
        if let profile { ports.insert(profile.port) }
        if let ep = endpoint { ports.insert(ep.port) }
        let snapshotPorts = ports
        portsBox.withLock { $0 = snapshotPorts }

        // 1. Remote Mac local approvals run independently of outgoing `mobile.*` allow-list toggle (#7191)
        syncRemoteLocalApprovals(profile: profile, api: api, endpoint: endpoint)

        // 2. Outgoing mobile Edge provider requires explicit per-node `(fingerprint, deviceId)` enablement BEFORE register/SSE
        let activeAllowed = profile.map { allowList.isEnabled(fingerprint: $0.fingerprint, deviceId: $0.deviceId) } ?? false
        guard activeAllowed, let profile, let api, let endpoint else {
            teardownActiveRuntime()
            boundKey = nil
            boundFingerprint = nil
            boundDeviceId = nil
            if !activeAllowed {
                snapshot = EdgeRuntimeSnapshot()
            } else {
                snapshot = EdgeRuntimeSnapshot(
                    backhaulReady: .offline,
                    canAcceptNewJob: false,
                    pairingEpoch: snapshot.pairingEpoch,
                    connectionEpoch: nil,
                    cursor: snapshot.cursor,
                    pendingApprovals: [],
                    activeJobs: snapshot.activeJobs,
                    pendingResultCount: snapshot.pendingResultCount,
                    disabledByMac: snapshot.disabledByMac
                )
            }
            return
        }

        let normFp = EdgeNodeAllowList.normalizeFingerprint(profile.fingerprint)
        let nextKey = "\(normFp)|\(profile.deviceId)|\(endpoint.host):\(endpoint.port)"
        if boundKey == nextKey, streamTask != nil {
            syncGate()
            return
        }

        // Switching Mac / re-binding: invalidate old runtime, clear approval UI & cert previews (#6728)
        teardownActiveRuntime()
        nodeForgetGenByFingerprint[normFp, default: 0] += 1
        boundKey = nextKey
        boundFingerprint = normFp
        boundDeviceId = profile.deviceId
        bindingGen += 1
        let gen = bindingGen

        // Production MUST use durable disk store — NEVER silently fall back to MemoryEdgePartitionStore (#6727 ②)
        let store: FileEdgePartitionStore
        do {
            store = try FileEdgePartitionStore.standard()
        } catch {
            lastError = "本地 Edge 持久化存储不可用，已暂停 Edge Tools"
            snapshot = EdgeRuntimeSnapshot(backhaulReady: .offline, canAcceptNewJob: false)
            return
        }

        let box = pathBox
        let pBox = portsBox
        let egressCtrl = publicEgressController
        let allowListRef = allowList
        let devId = profile.deviceId
        let executor = DefaultEdgeCapabilityExecutor(
            pathProvider: { box.withLock { $0 } },
            forbiddenPorts: { pBox.withLock { $0 } },
            allowPublicEgressProvider: { egressCtrl.snapshot.enabled },
            publicEgressController: egressCtrl
        )
        let wifiAvailBox = wifiMonitorAvailableBox
        let tm = EdgeTunnelManager(
            deviceId: devId,
            api: api,
            gate: currentGate,
            localNetwork: localNetwork.state,
            networkEpoch: pathSnapshot.networkEpoch,
            wifiInfo: pathSnapshot.wifi,
            hotspotInfo: pathSnapshot.hotspot,
            vpnLockdown: pathSnapshot.isVpnLockdown,
            vpnOnlyUpstream: pathSnapshot.isVpnOnlyUpstream,
            hasVerifiedNonVpnUpstream: pathSnapshot.hasVerifiedNonVpnUpstream,
            pairingEpoch: snapshot.pairingEpoch,
            allowPublicEgress: allowPublicTunnelEgress,
            forbiddenPorts: { pBox.withLock { $0 } },
            liveInterfaceObserver: {
                EdgeSSRF.collectLocalInterfaces(
                    hasWifiPath: false,
                    hasOtherInterface: false,
                    allowCoexistingEn0: wifiAvailBox.withLock { $0 }
                )
            },
            onLiveTopologyDrift: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshLocalInterfacesIfChanged()
                }
            },
            onSnapshot: { [weak self] nextTunnelSnap in
                Task { @MainActor [weak self] in
                    guard let self, self.bindingGen == gen else { return }
                    self.applyTunnelSnapshot(nextTunnelSnap)
                }
            },
            onLocalNetworkPolicyDenied: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.bindingGen == gen else { return }
                    self.localNetwork.markPolicyDenied()
                    self.syncPathSnapshotPermission()
                    if let rt = self.runtime {
                        await rt.updateNetwork(localNetwork: .denied, networkEpoch: self.pathSnapshot.networkEpoch)
                    }
                }
            }
        )
        tunnelManager = tm

        let rt = EdgeRuntime(
            nodeFingerprint: normFp,
            deviceId: devId,
            api: api,
            store: store,
            executor: executor,
            gate: currentGate,
            localNetwork: localNetwork.state,
            networkEpoch: pathSnapshot.networkEpoch,
            autoApproveNoCredential: true,
            deviceInfo: EdgeDeviceInfo.current(),
            forbiddenPorts: { pBox.withLock { $0 } },
            pathProvider: { box.withLock { $0 } },
            onVerifyPairingEpoch: { [weak self] observedEpoch in
                let outcome = allowListRef.reconcilePairingEpoch(
                    observedEpoch,
                    fingerprint: normFp,
                    deviceId: devId
                )
                switch outcome {
                case .bound:
                    Task { @MainActor [weak self] in
                        self?.reloadNodePermissions()
                    }
                    return true
                case .matched:
                    return true
                case .rotated, .notEnabled:
                    Task { @MainActor [weak self] in
                        self?.handlePairingEpochRotated(fingerprint: normFp, gen: gen)
                    }
                    return false
                }
            },
            onSnapshot: { [weak self] next in
                Task { @MainActor [weak self] in
                    guard let self, self.bindingGen == gen else { return }
                    self.applySnapshot(next)
                }
            },
            onLocalNetworkPolicyDenied: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.bindingGen == gen else { return }
                    self.localNetwork.markPolicyDenied()
                    self.syncPathSnapshotPermission()
                    if let mgr = self.tunnelManager {
                        await mgr.updateNetwork(
                            localNetwork: .denied,
                            networkEpoch: self.pathSnapshot.networkEpoch,
                            wifiInfo: self.pathSnapshot.wifi,
                            hotspotInfo: self.pathSnapshot.hotspot
                        )
                    }
                }
            },
            onTunnelEvent: { eventType, payload, verifiedPairingEpoch in
                Task {
                    await tm.updatePairingEpoch(verifiedPairingEpoch)
                    await tm.handleSSEEvent(eventType: eventType, payload: payload)
                }
            },
            onJobActivity: { [weak self] event in
                self?.enqueueJobActivity(event, gen: gen)
            }
        )
        runtime = rt
        startStreamLoop(runtime: rt, gen: gen)
        Task { await flushPendingNotificationIfReady() }
    }

    func updateLifecycle(foreground: Bool, appLocked: Bool) {
        #if DEBUG
        if isDemoMode { return }
        #endif
        let wasForeground = isForeground
        isForeground = foreground
        isAppUnlocked = !appLocked
        isDeviceUnlocked = UIApplication.shared.isProtectedDataAvailable
        // Returning from background/lock rotates networkEpoch if disconnected so stale previews cannot carry over (#6725 ③)
        if !wasForeground && foreground && pathSnapshot.status == "satisfied" && pathSnapshot.networkEpoch == nil {
            rotateNetworkEpoch(satisfied: true)
        }
        syncGate()
        reconcileIdleTimer()
        let activeUI = foreground && !appLocked && isDeviceUnlocked
        if !activeUI {
            interfacePollTask?.cancel()
            interfacePollTask = nil
            probeGen += 1
            probeTask?.cancel()
            probeTask = nil
            probingCertJobId = nil
            remoteLocalPollTask?.cancel()
            remoteLocalPollTask = nil
            clearJobFeedbackState()
        } else {
            ensureInterfacePollLoopRunning()
            refreshLocalInterfacesIfChanged()
            if isActiveNodeEnabled, let rt = runtime, streamTask == nil {
                startStreamLoop(runtime: rt, gen: bindingGen)
            }
            if let localAPI = remoteLocalAPI, remoteLocalPollTask == nil {
                startRemoteLocalPollLoop(api: localAPI, gen: remoteLocalGen)
            }
            Task { await flushPendingNotificationIfReady() }
        }
    }

    /// Synchronously clears active mobile runtime and remote Mac local approvals when switching or disconnecting Macs (`#7191`).
    func resetSession() {
        #if DEBUG
        if isDemoMode { return }
        #endif
        teardownActiveRuntime()
        boundKey = nil
        boundFingerprint = nil
        boundDeviceId = nil
        snapshot = EdgeRuntimeSnapshot()
        teardownRemoteLocalApprovals()
        clearPendingNotification()
    }

    /// Removes both the per-node allow-list entry and the node's durable partition storage (called on `AppModel.forget()`, `#7191`, `#7239`, `#7253 ①`).
    func clearNodeStorage(fingerprint: String) {
        let norm = EdgeNodeAllowList.normalizeFingerprint(fingerprint)
        guard !norm.isEmpty else { return }
        let forgetGen = (nodeForgetGenByFingerprint[norm] ?? 0) + 1
        nodeForgetGenByFingerprint[norm] = forgetGen
        allowList.remove(fingerprint: norm)
        reloadNodePermissions()
        if boundFingerprint == norm {
            teardownActiveRuntime()
            boundKey = nil
            boundFingerprint = nil
            boundDeviceId = nil
            snapshot = EdgeRuntimeSnapshot()
        }
        if remoteLocalNodeFingerprint == norm {
            teardownRemoteLocalApprovals()
        }
        let toDrain = retiringRuntimesByFingerprint[norm] ?? []
        if let store = try? FileEdgePartitionStore.standard() {
            try? store.clearNode(fingerprint: norm)
            if !toDrain.isEmpty {
                // After actor-serialized invalidation drains any in-flight save, sweep once more unless re-added (#7239, #7253 ①).
                let allowListRef = allowList
                Task { [weak self] in
                    for rt in toDrain {
                        await rt.invalidate()
                    }
                    await MainActor.run { [weak self] in
                        guard let self,
                              self.nodeForgetGenByFingerprint[norm] == forgetGen,
                              self.boundFingerprint != norm,
                              allowListRef.entry(for: norm) == nil else { return }
                        try? store.clearNode(fingerprint: norm)
                    }
                }
            }
        }
    }

    func requestLocalNetworkPermission() async {
        await localNetwork.requestForegroundPermission()
        syncPathSnapshotPermission()
        if let mgr = tunnelManager {
            await mgr.updateNetwork(
                localNetwork: localNetwork.state,
                networkEpoch: pathSnapshot.networkEpoch,
                wifiInfo: pathSnapshot.wifi,
                hotspotInfo: pathSnapshot.hotspot,
                vpnLockdown: pathSnapshot.isVpnLockdown,
                vpnOnlyUpstream: pathSnapshot.isVpnOnlyUpstream,
                hasVerifiedNonVpnUpstream: pathSnapshot.hasVerifiedNonVpnUpstream
            )
        }
        if let rt = runtime {
            await rt.updateNetwork(localNetwork: localNetwork.state, networkEpoch: pathSnapshot.networkEpoch)
            _ = try? await rt.registerAndReconcile()
        }
    }

    private func syncPathSnapshotPermission() {
        let cur = pathSnapshot
        let updated = EdgeNetworkPathSnapshot(
            status: cur.status,
            interfaceTypes: cur.interfaceTypes,
            upstreamInterfaceTypes: cur.upstreamInterfaceTypes,
            isExpensive: cur.isExpensive,
            isConstrained: cur.isConstrained,
            supportsIPv4: cur.supportsIPv4,
            supportsIPv6: cur.supportsIPv6,
            networkEpoch: cur.networkEpoch,
            observedAtMs: cur.observedAtMs,
            backhaulReady: cur.backhaulReady,
            localNetworkPermission: localNetwork.state,
            wifi: cur.wifi,
            hotspot: cur.hotspot,
            vpnLockdown: cur.vpnLockdown
        )
        pathSnapshot = updated
        pathBox.withLock { $0 = updated }
    }

    @discardableResult
    func refreshPending() async -> Bool {
        await refreshRemoteLocalApprovals()
        guard let rt = runtime else { return false }
        do {
            _ = try await rt.registerAndReconcile()
            lastError = nil
            return true
        } catch let err as EdgeFailure where err.code == .edgeDisabled {
            lastError = "Mac 端未开启此手机的 Edge Tools"
            return false
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Remote Mac Local Approvals Actions (`#7191`)

    func refreshRemoteLocalApprovals() async {
        #if DEBUG
        if isDemoMode { return }
        #endif
        guard isForeground && isAppUnlocked && isDeviceUnlocked,
              let api = remoteLocalAPI else { return }
        let gen = remoteLocalGen
        remoteLocalFetchSeq += 1
        let seq = remoteLocalFetchSeq
        do {
            let outcome = try await EdgeRemoteLocalApprovalsService.fetchPending(api: api)
            guard remoteLocalGen == gen, remoteLocalFetchSeq == seq else { return }
            applyRemoteLocalFetchOutcome(outcome)
        } catch is CancellationError {
            // Cancelled cleanly on Mac switch or lifecycle pause
        } catch {
            // Keep quiet on unexpected poll error
        }
    }

    func approveRemoteLocal(
        item: EdgeLocalPendingApproval,
        allowApprovedPrivate: Bool,
        expectedGen: Int? = nil,
        expectedFingerprint: String? = nil
    ) async {
        #if DEBUG
        if isDemoMode {
            remoteLocalApprovals.removeAll { $0.jobId == item.jobId }
            if presentedRemoteLocalApproval?.jobId == item.jobId {
                presentedRemoteLocalApproval = nil
            }
            return
        }
        #endif
        guard isForeground && isAppUnlocked && isDeviceUnlocked else {
            remoteLocalError = "请先解锁应用后再审批 Mac 请求"
            return
        }
        guard let api = remoteLocalAPI else {
            remoteLocalError = "当前未连接到 Mac"
            return
        }
        let gen = remoteLocalGen
        if let expectedGen, expectedGen != gen { return }
        if let expectedFingerprint, expectedFingerprint != remoteLocalNodeFingerprint { return }
        // Verify exact frozen item is still live on the current Mac and not already busy (#7249 ①)
        guard busyRemoteLocalJobId == nil,
              remoteLocalApprovals.contains(item) else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard nowMs < item.deadlineAt else {
            remoteLocalError = "该审批请求已过期"
            return
        }
        busyRemoteLocalJobId = item.jobId
        remoteLocalError = nil
        defer {
            if remoteLocalGen == gen && busyRemoteLocalJobId == item.jobId {
                busyRemoteLocalJobId = nil
            }
        }

        let outcome = await EdgeRemoteLocalApprovalsService.approveOnce(
            api: api,
            item: item,
            allowApprovedPrivate: allowApprovedPrivate
        )
        guard remoteLocalGen == gen else { return }
        handleRemoteLocalDecisionOutcome(outcome, jobId: item.jobId)
    }

    func denyRemoteLocal(
        item: EdgeLocalPendingApproval,
        expectedGen: Int? = nil,
        expectedFingerprint: String? = nil
    ) async {
        #if DEBUG
        if isDemoMode {
            remoteLocalApprovals.removeAll { $0.jobId == item.jobId }
            if presentedRemoteLocalApproval?.jobId == item.jobId {
                presentedRemoteLocalApproval = nil
            }
            return
        }
        #endif
        guard isForeground && isAppUnlocked && isDeviceUnlocked else {
            remoteLocalError = "请先解锁应用后再审批 Mac 请求"
            return
        }
        guard let api = remoteLocalAPI else { return }
        let gen = remoteLocalGen
        if let expectedGen, expectedGen != gen { return }
        if let expectedFingerprint, expectedFingerprint != remoteLocalNodeFingerprint { return }
        // Verify exact frozen item is still live on the current Mac and not already busy (#7249 ①)
        guard busyRemoteLocalJobId == nil,
              remoteLocalApprovals.contains(item) else { return }
        busyRemoteLocalJobId = item.jobId
        remoteLocalError = nil
        defer {
            if remoteLocalGen == gen && busyRemoteLocalJobId == item.jobId {
                busyRemoteLocalJobId = nil
            }
        }

        let outcome = await EdgeRemoteLocalApprovalsService.deny(api: api, item: item)
        guard remoteLocalGen == gen else { return }
        handleRemoteLocalDecisionOutcome(outcome, jobId: item.jobId)
    }

    private func handleRemoteLocalDecisionOutcome(_ outcome: EdgeRemoteLocalDecisionOutcome, jobId: String) {
        switch outcome {
        case .decided:
            remoteLocalFetchSeq += 1
            remoteLocalApprovals.removeAll { $0.jobId == jobId }
            if presentedRemoteLocalApproval?.jobId == jobId { presentedRemoteLocalApproval = nil }
            remoteLocalError = nil
            Task { await refreshRemoteLocalApprovals() }
        case .stale:
            remoteLocalFetchSeq += 1
            remoteLocalApprovals.removeAll { $0.jobId == jobId }
            if presentedRemoteLocalApproval?.jobId == jobId { presentedRemoteLocalApproval = nil }
            remoteLocalError = nil
            Task { await refreshRemoteLocalApprovals() }
        case .disabled:
            remoteLocalFetchSeq += 1
            remoteLocalApprovals = []
            presentedRemoteLocalApproval = nil
            remoteLocalError = nil
        case .unauthorized:
            remoteLocalFetchSeq += 1
            remoteLocalApprovals = []
            presentedRemoteLocalApproval = nil
            remoteLocalError = nil
            remoteLocalPollTask?.cancel()
            remoteLocalPollTask = nil
        case .failed(let message):
            remoteLocalError = message
        }
    }

    private func applyRemoteLocalFetchOutcome(_ outcome: EdgeRemoteLocalFetchOutcome) {
        switch outcome {
        case .items(let items):
            remoteLocalApprovals = items
            if let shown = presentedRemoteLocalApproval,
               !items.contains(where: { $0.jobId == shown.jobId }) {
                presentedRemoteLocalApproval = nil
            }
            remoteLocalError = nil
        case .disabledOrUnsupported:
            remoteLocalApprovals = []
            presentedRemoteLocalApproval = nil
            remoteLocalError = nil
        case .unauthorized:
            remoteLocalApprovals = []
            presentedRemoteLocalApproval = nil
            remoteLocalError = nil
        case .transientError:
            break
        }
    }

    private func syncRemoteLocalApprovals(
        profile: ServerProfile?,
        api: AgentSwitchAPI?,
        endpoint: APIEndpoint?
    ) {
        guard let profile, let api, let endpoint else {
            teardownRemoteLocalApprovals()
            return
        }
        let normFp = EdgeNodeAllowList.normalizeFingerprint(profile.fingerprint)
        let nextKey = "\(normFp)|\(profile.deviceId)|\(endpoint.host):\(endpoint.port)"
        if remoteLocalBoundKey == nextKey {
            remoteLocalNodeName = profile.name
            if isForeground && isAppUnlocked && isDeviceUnlocked, remoteLocalPollTask == nil {
                startRemoteLocalPollLoop(api: api, gen: remoteLocalGen)
            }
            return
        }
        teardownRemoteLocalApprovals()
        remoteLocalGen += 1
        let gen = remoteLocalGen
        remoteLocalBoundKey = nextKey
        remoteLocalNodeFingerprint = normFp
        remoteLocalNodeName = profile.name
        remoteLocalAPI = api
        if isForeground && isAppUnlocked && isDeviceUnlocked {
            startRemoteLocalPollLoop(api: api, gen: gen)
        }
    }

    private func teardownRemoteLocalApprovals() {
        remoteLocalGen += 1
        remoteLocalFetchSeq += 1
        remoteLocalPollTask?.cancel()
        remoteLocalPollTask = nil
        remoteLocalAPI = nil
        remoteLocalBoundKey = nil
        remoteLocalNodeFingerprint = nil
        remoteLocalNodeName = nil
        remoteLocalApprovals = []
        presentedRemoteLocalApproval = nil
        busyRemoteLocalJobId = nil
        remoteLocalError = nil
    }

    private func startRemoteLocalPollLoop(api: any EdgeLocalApprovalsAPI, gen: Int) {
        remoteLocalPollTask?.cancel()
        remoteLocalPollTask = Task { [weak self] in
            var transientBackoffSec: Double = 8
            while !Task.isCancelled {
                let seq: Int? = await MainActor.run { [weak self] in
                    guard let self, self.remoteLocalGen == gen else { return nil }
                    self.remoteLocalFetchSeq += 1
                    return self.remoteLocalFetchSeq
                }
                guard let seq else { break }
                let outcome: EdgeRemoteLocalFetchOutcome
                do {
                    outcome = try await EdgeRemoteLocalApprovalsService.fetchPending(api: api)
                } catch is CancellationError {
                    break
                } catch {
                    outcome = .transientError(error.localizedDescription)
                }
                if Task.isCancelled { break }
                let stillActive = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.remoteLocalGen == gen else { return false }
                    if self.remoteLocalFetchSeq == seq {
                        self.applyRemoteLocalFetchOutcome(outcome)
                    }
                    return self.isForeground && self.isAppUnlocked && self.isDeviceUnlocked
                }
                if !stillActive { break }

                let sleepSec: Double
                switch outcome {
                case .items:
                    transientBackoffSec = 8
                    sleepSec = 5
                case .disabledOrUnsupported(let status):
                    transientBackoffSec = 8
                    sleepSec = (status == 404) ? 60 : 30
                case .unauthorized:
                    sleepSec = 0
                case .transientError:
                    sleepSec = transientBackoffSec
                    transientBackoffSec = min(transientBackoffSec * 2, 30)
                }
                if sleepSec <= 0 { break }
                try? await Task.sleep(for: .seconds(sleepSec))
            }
            await MainActor.run { [weak self] in
                if let self, self.remoteLocalGen == gen {
                    self.remoteLocalPollTask = nil
                }
            }
        }
    }

    // MARK: - APNs Notification Handling

    /// Invalidates any queued Edge notification tap (e.g. when a newer notification or Mac switch supersedes it, #6958).
    func clearPendingNotification() {
        notificationSeq += 1
        pendingNotificationJob = nil
        flushingNotificationKey = nil
    }

    /// Handle an APNs `edge_job` notification tap AFTER `AppModel.openPushed` verified `nodeFingerprint`.
    /// Synchronously assigns `notificationSeq` and enqueues on MainActor before spawning async refresh so a same-turn
    /// later notification tap (`dropOpenRequests` -> `clearPendingNotification`) cleanly supersedes it (#6735 P1, #6849, #6958, #6976 ①).
    func openFromNotification(jobId: String, nodeFingerprint: String) {
        notificationSeq += 1
        let seq = notificationSeq
        pendingNotificationJob = (jobId: jobId, nodeFingerprint: EdgeNodeAllowList.normalizeFingerprint(nodeFingerprint), seq: seq)
        Task { await flushPendingNotificationIfReady() }
    }

    private func flushPendingNotificationIfReady() async {
        guard let req = pendingNotificationJob else { return }
        guard currentGate.canAcceptNewJob else {
            lastError = "请先解锁应用后再审批端侧任务"
            return
        }
        guard boundFingerprint == req.nodeFingerprint, let rt = runtime else { return }
        let genAtStart = bindingGen
        // Coalesce concurrent/re-entrant refresh attempts for the same `(bindingGen, notificationSeq)` (#6958)
        if let active = flushingNotificationKey, active.gen == genAtStart, active.seq == req.seq {
            return
        }
        flushingNotificationKey = (gen: genAtStart, seq: req.seq)
        defer {
            if flushingNotificationKey?.gen == genAtStart && flushingNotificationKey?.seq == req.seq {
                flushingNotificationKey = nil
            }
        }
        let refreshed = await refreshPending()
        guard refreshed,
              bindingGen == genAtStart,
              notificationSeq == req.seq,
              currentGate.canAcceptNewJob,
              pendingNotificationJob?.seq == req.seq,
              pendingNotificationJob?.jobId == req.jobId else { return }
        let latestSnap = await rt.currentSnapshot
        guard bindingGen == genAtStart,
              notificationSeq == req.seq,
              currentGate.canAcceptNewJob,
              pendingNotificationJob?.seq == req.seq,
              pendingNotificationJob?.jobId == req.jobId else { return }
        pendingNotificationJob = nil
        if let job = latestSnap.pendingApprovals.first(where: { $0.jobId == req.jobId }) {
            presentedRemoteLocalApproval = nil
            presentedApproval = job
        }
    }

    // MARK: - Mobile Certificate Probe & Approval

    /// Foreground one-tap certificate probe for unpinned `https://` targets so user sees exact `tls_sha256:` before approving.
    /// Bound to current foreground/unlocked gate, job deadline, local network permission, `networkEpoch`, and `bindingGen` (#6725 ①③, #6800 ①).
    func probeCertificate(for job: EdgePendingJob, allowApprovedPrivate: Bool) async {
        guard let origin = job.targetOrigin, origin.lowercased().hasPrefix("https://") else { return }
        guard currentGate.canAcceptNewJob else {
            lastError = "请在前台解锁状态下核验 TLS 证书"
            return
        }
        guard localNetwork.state != .denied else {
            lastError = "本地网络权限已被拒绝，请先在 iOS 设置中开启"
            return
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard nowMs < job.deadlineAt else {
            lastError = "该审批请求已过期"
            return
        }
        guard snapshot.canAcceptNewJob,
              !snapshot.disabledByMac,
              snapshot.pairingEpoch == job.pairingEpoch,
              snapshot.pendingApprovals.contains(where: { $0.jobId == job.jobId }) else {
            lastError = "该审批请求已失效"
            return
        }
        guard let epochAtStart = pathSnapshot.networkEpoch else {
            lastError = "当前网络代次未知，无法核验 TLS 证书"
            return
        }
        let genAtStart = bindingGen
        let remSec = min(10.0, Double(job.deadlineAt - nowMs) / 1000.0)
        probeGen += 1
        let myProbeGen = probeGen
        probeTask?.cancel()
        probingCertJobId = job.jobId
        lastError = nil

        let pBox = portsBox
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.probeGen == myProbeGen {
                    if self.probingCertJobId == job.jobId { self.probingCertJobId = nil }
                    self.probeTask = nil
                }
            }
            do {
                let snapNow = self.pathSnapshot
                let policy = EdgeSSRFPolicy(
                    forbiddenPorts: { pBox.withLock { $0 } },
                    allowApprovedPrivate: allowApprovedPrivate,
                    allowHttp: false
                )
                let diag = try await EdgeFieldClient().diagnose(
                    origin: origin,
                    policy: policy,
                    wifi: snapNow.wifi,
                    hotspot: snapNow.hotspot,
                    enforceExplicitLanPresence: true,
                    vpnLockdown: snapNow.isVpnLockdown,
                    isVpnOnlyUpstream: snapNow.isVpnOnlyUpstream,
                    hasVerifiedNonVpnUpstream: snapNow.hasVerifiedNonVpnUpstream,
                    timeoutSec: remSec
                )
                let nowAfter = Int64(Date().timeIntervalSince1970 * 1000)
                guard !Task.isCancelled,
                      self.probeGen == myProbeGen,
                      self.currentGate.canAcceptNewJob,
                      self.snapshot.canAcceptNewJob,
                      !self.snapshot.disabledByMac,
                      self.snapshot.pairingEpoch == job.pairingEpoch,
                      self.localNetwork.state != .denied,
                      nowAfter < job.deadlineAt,
                      self.snapshot.pendingApprovals.contains(where: { $0.jobId == job.jobId }),
                      self.bindingGen == genAtStart,
                      self.pathSnapshot.networkEpoch == epochAtStart else {
                    if self.probeGen == myProbeGen {
                        self.lastError = "状态、网络或请求已变化，请重新核验 TLS 证书"
                    }
                    return
                }
                if let identity = diag.tlsIdentity {
                    self.probedCertByJob[job.jobId] = identity
                } else {
                    self.lastError = "未能读取服务器 TLS 证书指纹"
                }
            } catch is CancellationError {
                // Cancelled cleanly on lock/background/switch/network change
            } catch let err as EdgeFailure where err.localNetworkPolicyDenied {
                guard self.probeGen == myProbeGen else { return }
                await self.handleLocalNetworkPolicyDenied()
                self.lastError = "系统已拒绝本地网络权限，请在 iOS 设置 › AgentSwitch › 本地网络中开启"
            } catch {
                guard self.probeGen == myProbeGen else { return }
                self.lastError = error.localizedDescription
            }
        }
        probeTask = task
        await task.value
    }

    func cancelProbe(for jobId: String) {
        guard probingCertJobId == jobId else { return }
        probeGen += 1
        probeTask?.cancel()
        probeTask = nil
        probingCertJobId = nil
    }

    func approve(job: EdgePendingJob, grantTtlSec: Int?, allowApprovedPrivate: Bool, expectedCredentialVersion: String? = nil) async {
        #if DEBUG
        if isDemoMode {
            snapshot = EdgeRuntimeSnapshot(
                backhaulReady: snapshot.backhaulReady,
                canAcceptNewJob: snapshot.canAcceptNewJob,
                pairingEpoch: snapshot.pairingEpoch,
                connectionEpoch: snapshot.connectionEpoch,
                cursor: snapshot.cursor,
                pendingApprovals: snapshot.pendingApprovals.filter { $0.jobId != job.jobId },
                activeJobs: snapshot.activeJobs,
                pendingResultCount: snapshot.pendingResultCount,
                disabledByMac: false
            )
            if presentedApproval?.jobId == job.jobId { presentedApproval = nil }
            return
        }
        #endif
        guard let rt = runtime else {
            lastError = "当前未连接到 Mac"
            return
        }
        busyJobId = job.jobId
        lastError = nil
        defer { if busyJobId == job.jobId { busyJobId = nil } }
        do {
            let identity = job.targetIdentity ?? probedCertByJob[job.jobId]
            // Non-secret version lookup ONLY — verify matches version displayed to user (#6725 ②, #6800 ③)
            let resolvedCredVer: String?
            if job.resolvedCredentialVersion == "pending_device" {
                let liveVer = try? KeychainEdgeCredentialVault().version(ref: job.resolvedCredentialRef)
                if let expected = expectedCredentialVersion, liveVer != expected {
                    throw EdgeFailure(.edgeStaleEpoch, localDetail: "本地凭据版本已变更，请重新核对后再批准")
                }
                resolvedCredVer = liveVer
            } else {
                resolvedCredVer = nil
            }
            _ = try await rt.approve(
                jobId: job.jobId,
                grantTtlSec: grantTtlSec,
                targetIdentity: identity,
                credentialVersion: resolvedCredVer,
                allowApprovedPrivate: allowApprovedPrivate
            )
            probedCertByJob.removeValue(forKey: job.jobId)
            if presentedApproval?.jobId == job.jobId { presentedApproval = nil }
        } catch let err as EdgeFailure where err.localNetworkPolicyDenied {
            await handleLocalNetworkPolicyDenied()
            lastError = "系统已拒绝本地网络权限，请在 iOS 设置 › AgentSwitch › 本地网络中开启"
        } catch {
            lastError = error.localizedDescription
        }
    }

    func deny(job: EdgePendingJob) async {
        #if DEBUG
        if isDemoMode {
            snapshot = EdgeRuntimeSnapshot(
                backhaulReady: snapshot.backhaulReady,
                canAcceptNewJob: snapshot.canAcceptNewJob,
                pairingEpoch: snapshot.pairingEpoch,
                connectionEpoch: snapshot.connectionEpoch,
                cursor: snapshot.cursor,
                pendingApprovals: snapshot.pendingApprovals.filter { $0.jobId != job.jobId },
                activeJobs: snapshot.activeJobs,
                pendingResultCount: snapshot.pendingResultCount,
                disabledByMac: false
            )
            if presentedApproval?.jobId == job.jobId { presentedApproval = nil }
            return
        }
        #endif
        guard let rt = runtime else { return }
        busyJobId = job.jobId
        lastError = nil
        defer { if busyJobId == job.jobId { busyJobId = nil } }
        do {
            try await rt.deny(jobId: job.jobId)
            probedCertByJob.removeValue(forKey: job.jobId)
            if presentedApproval?.jobId == job.jobId { presentedApproval = nil }
        } catch let err as EdgeFailure where err.localNetworkPolicyDenied {
            await handleLocalNetworkPolicyDenied()
            lastError = "系统已拒绝本地网络权限，请在 iOS 设置 › AgentSwitch › 本地网络中开启"
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Unified system Local Network policy-denial handler: immediately revokes BOTH short-job runtime AND jump tunnels
    /// even when no extra `NWPathMonitor` transition occurs on the same Wi-Fi (#7938 ②).
    private func handleLocalNetworkPolicyDenied() async {
        localNetwork.markPolicyDenied()
        syncPathSnapshotPermission()
        presentedTunnelApproval = nil
        if let mgr = tunnelManager {
            await mgr.updateNetwork(
                localNetwork: .denied,
                networkEpoch: pathSnapshot.networkEpoch,
                wifiInfo: pathSnapshot.wifi,
                hotspotInfo: pathSnapshot.hotspot
            )
        }
        if let rt = runtime {
            await rt.updateNetwork(localNetwork: .denied, networkEpoch: pathSnapshot.networkEpoch)
        }
    }

    // MARK: - Reverse Jump-Host Tunnel Foreground Actions (Edge v1b, Rev 5)

    func approveTunnel(
        _ req: EdgeTunnelOpenRequest,
        keepScreenAwake: Bool = false,
        allowPublicEgress: Bool = false,
        expectedPublicEgressEpoch: Int? = nil
    ) async {
        #if DEBUG
        if isDemoMode {
            if presentedTunnelApproval?.tunnelId == req.tunnelId {
                presentedTunnelApproval = nil
            }
            return
        }
        #endif
        guard let mgr = tunnelManager else {
            tunnelError = "当前未连接到 Mac"
            tunnelErrorTunnelId = req.tunnelId
            return
        }
        let capturedGen = bindingGen
        busyTunnelId = req.tunnelId
        if tunnelErrorTunnelId == req.tunnelId {
            tunnelError = nil
            tunnelErrorTunnelId = nil
        }
        // Only clear an existing notice if it belonged to THIS same tunnelId; never wipe A's unread notice when approving B (#8110)
        tunnelNoticeTracker.willApprove(tunnelId: req.tunnelId)
        tunnelNotice = tunnelNoticeTracker.tunnelNotice
        if keepScreenAwake {
            keepAwakeTunnelIds.insert(req.tunnelId)
        } else {
            keepAwakeTunnelIds.remove(req.tunnelId)
        }
        defer { if busyTunnelId == req.tunnelId { busyTunnelId = nil } }
        do {
            try await mgr.approve(
                tunnelId: req.tunnelId,
                allowPublicEgress: allowPublicEgress,
                expectedPublicEgressEpoch: expectedPublicEgressEpoch
            )
            if keepScreenAwake {
                keepAwakeTunnelIds.insert(req.tunnelId)
            }
            if presentedTunnelApproval?.tunnelId == req.tunnelId {
                presentedTunnelApproval = nil
            }
            reconcileIdleTimer()
        } catch {
            keepAwakeTunnelIds.remove(req.tunnelId)
            reconcileIdleTimer()
            // Drop late errors after Mac switch / teardown / local revocation so no stale notice fires (#8105)
            guard bindingGen == capturedGen, tunnelManager === mgr else { return }
            if error is CancellationError { return }
            if let edgeErr = error as? EdgeFailure,
               edgeErr.code == .edgeStaleEpoch || edgeErr.code == .edgeDenied {
                if presentedTunnelApproval?.tunnelId == req.tunnelId {
                    tunnelError = edgeErr.localizedDescription
                    tunnelErrorTunnelId = req.tunnelId
                }
                return
            }
            if presentedTunnelApproval?.tunnelId == req.tunnelId {
                tunnelError = error.localizedDescription
                tunnelErrorTunnelId = req.tunnelId
            } else {
                tunnelNoticeTracker.recordApproveFailureFallback(
                    tunnelId: req.tunnelId,
                    snapshot: tunnelSnapshot,
                    errorMessage: error.localizedDescription
                )
                tunnelNotice = tunnelNoticeTracker.tunnelNotice
            }
        }
    }

    func denyTunnel(_ req: EdgeTunnelOpenRequest) async {
        #if DEBUG
        if isDemoMode {
            if presentedTunnelApproval?.tunnelId == req.tunnelId {
                presentedTunnelApproval = nil
            }
            return
        }
        #endif
        guard let mgr = tunnelManager else {
            if presentedTunnelApproval?.tunnelId == req.tunnelId {
                presentedTunnelApproval = nil
            }
            return
        }
        busyTunnelId = req.tunnelId
        if tunnelErrorTunnelId == req.tunnelId {
            tunnelError = nil
            tunnelErrorTunnelId = nil
        }
        defer { if busyTunnelId == req.tunnelId { busyTunnelId = nil } }
        await mgr.deny(tunnelId: req.tunnelId)
        if presentedTunnelApproval?.tunnelId == req.tunnelId {
            presentedTunnelApproval = nil
        }
    }

    func stopTunnel(tunnelId: String) async {
        #if DEBUG
        if isDemoMode {
            tunnelSnapshot = EdgeTunnelSnapshot(
                pendingRequests: tunnelSnapshot.pendingRequests,
                activeTunnels: tunnelSnapshot.activeTunnels.filter { $0.tunnelId != tunnelId },
                lastCloseReason: "user_stopped"
            )
            reconcileIdleTimer()
            return
        }
        #endif
        guard let mgr = tunnelManager else {
            let releaser = takeBackgroundTaskReleaser()
            let endGen = tunnelLiveActivity.reserveEndGeneration()
            reconcileIdleTimer()
            await tunnelLiveActivity.endAllWithShortTimeout(generation: endGen, timeoutSeconds: 1.0)
            releaser?.releaseOnce()
            return
        }
        await mgr.stopTunnel(tunnelId: tunnelId, reason: "user_stopped")
    }

    /// Immediately stops ALL active & pending jump tunnels (e.g., from Dynamic Island / Lock Screen `agentswitch://edge-tunnel/stop`, #8010 §0 #3, §2.3).
    func stopAllTunnels() async {
        #if DEBUG
        if isDemoMode {
            tunnelSnapshot = EdgeTunnelSnapshot(lastCloseReason: "user_stopped")
            presentedTunnelApproval = nil
            keepAwakeTunnelIds.removeAll()
            reconcileIdleTimer()
            return
        }
        #endif
        presentedTunnelApproval = nil
        keepAwakeTunnelIds.removeAll()
        reconcileIdleTimer()
        let releaser = takeBackgroundTaskReleaser()
        let endGen = tunnelLiveActivity.reserveEndGeneration()
        fullTeardownInFlightCount += 1
        if let mgr = tunnelManager {
            await mgr.stopAllTunnels(reason: "user_stopped")
        }
        // Drain any pre-revoke MainActor snapshot while suppressed, then reopen BEFORE `endAllWithShortTimeout` so an
        // independent brand-new tunnel approved during slow dismissal can still sync and remain protected (#8047 ①, #8049).
        await Task.yield()
        fullTeardownInFlightCount = max(0, fullTeardownInFlightCount - 1)
        tunnelSnapshot = EdgeTunnelSnapshot(lastCloseReason: "user_stopped")
        await tunnelLiveActivity.endAllWithShortTimeout(generation: endGen, timeoutSeconds: 1.0)
        releaser?.releaseOnce()
    }

    private func reconcileIdleTimer() {
        let liveActive = tunnelSnapshot.activeTunnels.filter { $0.state == .active }
        let anyOptedInActive = liveActive.contains { keepAwakeTunnelIds.contains($0.tunnelId) }
        idleTimerController.reconcile(
            keepScreenAwake: anyOptedInActive,
            isForeground: isForeground,
            hasActiveTunnels: !liveActive.isEmpty
        )
    }

    private func takeBackgroundTaskReleaser() -> EdgeTunnelOneShotRelease<UIBackgroundTaskIdentifier>? {
        backgroundGraceTimerTask?.cancel()
        backgroundGraceTimerTask = nil
        backgroundGraceActiveDeadlineMonoMs = nil
        let rel = backgroundTaskReleaser
        backgroundTaskReleaser = nil
        return rel
    }

    private func endBackgroundGraceHold() {
        takeBackgroundTaskReleaser()?.releaseOnce()
    }

    /// Ordered teardown preserving OS background execution until tunnels are revoked AND Live Activity `.immediate`
    /// ends (or 1.0s bounded timeout elapses), THEN releasing `UIBackgroundTaskIdentifier` strictly once (#8018 #4, #8029 ②, #8030 J1/J2).
    private func revokeAndEndLiveActivityBeforeReleasingBgTask(
        manager: EdgeTunnelManager?,
        revoke: @escaping @Sendable (EdgeTunnelManager) async -> Void
    ) {
        let releaser = takeBackgroundTaskReleaser()
        let liveCtrl = tunnelLiveActivity
        let endGen = liveCtrl.reserveEndGeneration()
        fullTeardownInFlightCount += 1
        Task { @MainActor [weak self] in
            if let manager {
                await revoke(manager)
            }
            await Task.yield()
            if let self {
                self.fullTeardownInFlightCount = max(0, self.fullTeardownInFlightCount - 1)
            }
            await liveCtrl.endAllWithShortTimeout(generation: endGen, timeoutSeconds: 1.0)
            releaser?.releaseOnce()
        }
    }

    /// Grace expiry / OS expirationHandler: revoke tunnels FIRST, then end Live Activity `.immediate` with non-blocking
    /// bounded timeout BEFORE releasing `UIBackgroundTaskIdentifier` strictly once (#8018 #4, #8029 ②, #8030 J1).
    private func expireBackgroundGrace() {
        keepAwakeTunnelIds.removeAll()
        reconcileIdleTimer()
        revokeAndEndLiveActivityBeforeReleasingBgTask(manager: tunnelManager) { mgr in
            await mgr.expireBackgroundGrace()
        }
    }

    private func applyTunnelSnapshot(_ next: EdgeTunnelSnapshot) {
        let liveActive = next.activeTunnels.filter { $0.state == .active }
        // Ignore stale pre-revoke active snapshots arriving while a full teardown is in flight so they never
        // reserve a bogus `sync` generation that would invalidate the teardown holding `bgTask` (#8047 ①).
        if fullTeardownInFlightCount > 0 && !liveActive.isEmpty {
            return
        }
        tunnelSnapshot = next
        tunnelNoticeTracker.applySnapshot(next)
        tunnelNotice = tunnelNoticeTracker.tunnelNotice
        var retainedIds = Set(liveActive.map(\.tunnelId))
        if let inFlight = busyTunnelId {
            retainedIds.insert(inFlight)
        }
        keepAwakeTunnelIds.formIntersection(retainedIds)
        reconcileIdleTimer()
        let liveCtrl = tunnelLiveActivity
        let classic = InterfaceLook.current.isClassic
        if liveActive.isEmpty {
            let releaser = takeBackgroundTaskReleaser()
            let endGen = liveCtrl.reserveEndGeneration()
            Task { @MainActor in
                await liveCtrl.endAllWithShortTimeout(generation: endGen, timeoutSeconds: 1.0)
                releaser?.releaseOnce()
            }
        } else {
            let syncGen = liveCtrl.reserveSyncGeneration()
            Task { await liveCtrl.sync(snapshot: next, classicLook: classic, generation: syncGen) }
        }

        if !currentGate.canAcceptNewJob || snapshot.disabledByMac {
            presentedTunnelApproval = nil
            return
        }
        if let shown = presentedTunnelApproval,
           !next.pendingRequests.contains(where: { $0.tunnelId == shown.tunnelId }) {
            presentedTunnelApproval = nil
        }
        if presentedTunnelApproval == nil,
           let first = next.pendingRequests.first {
            presentedApproval = nil
            presentedRemoteLocalApproval = nil
            presentedTunnelApproval = first
        }
    }

    // MARK: - Internals

    private func handlePairingEpochRotated(fingerprint: String, gen: Int) {
        reloadNodePermissions()
        guard bindingGen == gen, boundFingerprint == fingerprint else { return }
        teardownActiveRuntime()
        boundKey = nil
        boundFingerprint = nil
        boundDeviceId = nil
        snapshot = EdgeRuntimeSnapshot()
    }

    private func teardownActiveRuntime() {
        bindingGen += 1
        streamTask?.cancel()
        streamTask = nil
        probeGen += 1
        probeTask?.cancel()
        probeTask = nil
        let fp = boundFingerprint
        if let old = runtime {
            old.invalidateNow()
            runtime = nil
            if let fp {
                retiringRuntimesByFingerprint[fp, default: []].append(old)
            }
            Task { [weak self] in
                await old.invalidate()
                await MainActor.run { [weak self] in
                    guard let self, let fp else { return }
                    self.retiringRuntimesByFingerprint[fp]?.removeAll { $0 === old }
                    if self.retiringRuntimesByFingerprint[fp]?.isEmpty == true {
                        self.retiringRuntimesByFingerprint.removeValue(forKey: fp)
                    }
                }
            }
        }
        let oldTunnel = tunnelManager
        tunnelManager = nil
        publicEgressSyncTask?.cancel()
        publicEgressSyncTask = nil
        pendingPublicEgressUpdates.removeAll()
        tunnelNoticeTracker.reset()
        clearJobFeedbackState()
        tunnelSnapshot = EdgeTunnelSnapshot()
        presentedTunnelApproval = nil
        busyTunnelId = nil
        tunnelError = nil
        tunnelErrorTunnelId = nil
        tunnelNotice = nil
        keepAwakeTunnelIds.removeAll()
        idleTimerController.release()
        // Ordered teardown: invalidate tunnel -> short-timeout end Live Activity -> release bgTask (#8030 J1/J2)
        revokeAndEndLiveActivityBeforeReleasingBgTask(manager: oldTunnel) { mgr in
            await mgr.invalidate()
        }
        presentedApproval = nil
        probedCertByJob.removeAll()
        probingCertJobId = nil
        busyJobId = nil
        lastError = nil
    }

    private func applySnapshot(_ next: EdgeRuntimeSnapshot) {
        let prevEpoch = snapshot.pairingEpoch
        snapshot = next
        let cur = pathSnapshot
        let updated = EdgeNetworkPathSnapshot(
            status: cur.status,
            interfaceTypes: cur.interfaceTypes,
            upstreamInterfaceTypes: cur.upstreamInterfaceTypes,
            isExpensive: cur.isExpensive,
            isConstrained: cur.isConstrained,
            supportsIPv4: cur.supportsIPv4,
            supportsIPv6: cur.supportsIPv6,
            networkEpoch: cur.networkEpoch,
            observedAtMs: cur.observedAtMs,
            backhaulReady: next.backhaulReady,
            localNetworkPermission: cur.localNetworkPermission,
            wifi: cur.wifi,
            hotspot: cur.hotspot,
            vpnLockdown: cur.vpnLockdown
        )
        pathSnapshot = updated
        pathBox.withLock { $0 = updated }

        let runtimeUnavailable = !next.canAcceptNewJob || next.disabledByMac || next.pairingEpoch == nil
        if let mgr = tunnelManager {
            let pairEpoch = next.pairingEpoch
            let macDisabled = next.disabledByMac
            Task {
                await mgr.updatePairingEpoch(pairEpoch)
                await mgr.updateDisabledByMac(macDisabled)
            }
        }
        if runtimeUnavailable {
            presentedTunnelApproval = nil
        }
        if next.disabledByMac || next.pairingEpoch == nil || (prevEpoch != nil && next.pairingEpoch != prevEpoch) {
            clearJobFeedbackState()
        }
        if let shown = presentedApproval,
           (runtimeUnavailable || next.pairingEpoch != shown.pairingEpoch || !next.pendingApprovals.contains(where: { $0.jobId == shown.jobId })) {
            // Dismissing a short-job approval card NEVER touches the independent jump-tunnel manager (#7938 ③, #7939 I1)
            presentedApproval = nil
        }
        if let probingId = probingCertJobId,
           (runtimeUnavailable || !next.pendingApprovals.contains(where: { $0.jobId == probingId })) {
            probeGen += 1
            probeTask?.cancel()
            probeTask = nil
            probingCertJobId = nil
        }
        if next.backhaulReady == .ready,
           let req = pendingNotificationJob,
           currentGate.canAcceptNewJob,
           !(flushingNotificationKey?.gen == bindingGen && flushingNotificationKey?.seq == req.seq) {
            Task { await flushPendingNotificationIfReady() }
        }
    }

    private func syncGate() {
        let g = currentGate
        if !g.canAcceptNewJob {
            presentedTunnelApproval = nil
        }
        // Always keep `EdgeRuntime` (v1a short jobs) strictly foreground/unlocked (#8010 §0 #1)
        if let rt = runtime {
            Task { await rt.updateGate(g) }
        }

        guard let mgr = tunnelManager else {
            endBackgroundGraceHold()
            return
        }

        // Brief <=25s background grace ONLY when truly `.active` non-hotspot tunnels exist, device & App Lock are unlocked,
        // Edge is enabled, and `beginBackgroundTask` succeeds (#8010 §2.1, #8029 ①).
        // Personal Hotspot tunnels ALWAYS revoke immediately on backgrounding with zero grace (#8517 ④, #8533 ②).
        let hasLiveActiveTunnels = tunnelSnapshot.activeTunnels.contains { $0.state == .active && $0.lanKind != .hotspot }
        if !g.isForeground && g.edgeEnabled && g.isDeviceUnlocked && g.isAppUnlocked
            && !snapshot.disabledByMac && hasLiveActiveTunnels {
            let deadlineMono: Int64?
            if backgroundTaskReleaser != nil, let existing = backgroundGraceActiveDeadlineMonoMs {
                deadlineMono = existing
            } else {
                let bgId = UIApplication.shared.beginBackgroundTask(withName: "AgentSwitchEdgeTunnelGrace") { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.expireBackgroundGrace()
                    }
                }
                if bgId != .invalid, let nowMono = try? EdgeTunnelClock.bootMonoMs() {
                    let dl = nowMono + EdgeTunnelConstants.backgroundGraceMaxMs
                    backgroundTaskReleaser = EdgeTunnelOneShotRelease(handle: bgId, invalid: .invalid) { id in
                        Task { @MainActor in
                            UIApplication.shared.endBackgroundTask(id)
                        }
                    }
                    backgroundGraceActiveDeadlineMonoMs = dl
                    backgroundGraceTimerTask?.cancel()
                    backgroundGraceTimerTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(EdgeTunnelConstants.backgroundGraceMaxSec))
                        guard !Task.isCancelled else { return }
                        await MainActor.run { [weak self] in
                            self?.expireBackgroundGrace()
                        }
                    }
                    deadlineMono = dl
                } else {
                    if bgId != .invalid {
                        UIApplication.shared.endBackgroundTask(bgId)
                    }
                    deadlineMono = nil
                }
            }
            Task { await mgr.updateGate(g, backgroundGraceDeadlineMonoMs: deadlineMono) }
        } else if g.isForeground && g.canAcceptNewJob {
            // Returning to foreground & unlocked: release background task hold while keeping active tunnels open
            endBackgroundGraceHold()
            Task { await mgr.updateGate(g, backgroundGraceDeadlineMonoMs: nil) }
        } else {
            // Locked, App Lock, disabled, or background without grace: revoke -> short-timeout end Live Activity -> release bgTask (#8030 J1)
            keepAwakeTunnelIds.removeAll()
            reconcileIdleTimer()
            revokeAndEndLiveActivityBeforeReleasingBgTask(manager: mgr) { manager in
                await manager.updateGate(g, backgroundGraceDeadlineMonoMs: nil)
            }
        }
    }

    private func startStreamLoop(runtime rt: EdgeRuntime, gen: Int) {
        streamTask?.cancel()
        streamTask = Task { [weak self] in
            var backoffSec: Double = 2
            while !Task.isCancelled {
                do {
                    try await rt.runStreamOnce()
                    backoffSec = 2
                } catch is CancellationError {
                    break
                } catch let err as EdgeFailure where err.code == .edgeDisabled {
                    backoffSec = 30
                } catch let err as EdgeFailure where err.code == .edgeStaleEpoch {
                    let stillAllowed = await MainActor.run { [weak self] in
                        guard let self, self.bindingGen == gen else { return false }
                        return self.isActiveNodeEnabled
                    }
                    if !stillAllowed { break }
                    backoffSec = min(backoffSec * 2, 20)
                } catch {
                    backoffSec = min(backoffSec * 2, 20)
                }
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(backoffSec))
            }
            await MainActor.run { [weak self] in
                if let self, self.bindingGen == gen, self.runtime === rt {
                    self.streamTask = nil
                }
            }
        }
    }

    private func freshNetworkEpoch() -> String {
        "net-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
    }

    private func rotateNetworkEpoch(satisfied: Bool) {
        let cur = pathSnapshot
        let hasLan = cur.wifi?.available == true || cur.hotspot?.available == true
        let newEpoch: String? = (satisfied || hasLan) ? freshNetworkEpoch() : nil
        topologyTracker.syncCurrentEpoch(newEpoch)
        probedCertByJob.removeAll()
        let updated = EdgeNetworkPathSnapshot(
            status: cur.status,
            interfaceTypes: cur.interfaceTypes,
            upstreamInterfaceTypes: cur.upstreamInterfaceTypes,
            isExpensive: cur.isExpensive,
            isConstrained: cur.isConstrained,
            supportsIPv4: cur.supportsIPv4,
            supportsIPv6: cur.supportsIPv6,
            networkEpoch: newEpoch,
            observedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            backhaulReady: snapshot.backhaulReady,
            localNetworkPermission: cur.localNetworkPermission,
            wifi: cur.wifi,
            hotspot: cur.hotspot,
            vpnLockdown: cur.vpnLockdown
        )
        pathSnapshot = updated
        pathBox.withLock { $0 = updated }
        if let mgr = tunnelManager {
            let wifi = updated.wifi
            let hotspot = updated.hotspot
            let lock = updated.isVpnLockdown
            let vpnOnly = updated.isVpnOnlyUpstream
            let verifiedUp = updated.hasVerifiedNonVpnUpstream
            Task {
                await mgr.updateNetwork(
                    networkEpoch: newEpoch,
                    wifiInfo: wifi,
                    hotspotInfo: hotspot,
                    vpnLockdown: lock,
                    vpnOnlyUpstream: vpnOnly,
                    hasVerifiedNonVpnUpstream: verifiedUp
                )
            }
        }
        if let rt = runtime {
            Task { await rt.updateNetwork(networkEpoch: newEpoch) }
        }
    }

    private nonisolated static func isWifiMonitorInterfaceAvailable(_ path: NWPath) -> Bool {
        path.status == .satisfied || path.availableInterfaces.contains { $0.type == .wifi }
    }

    private func startPathMonitor() {
        let queue = DispatchQueue(label: "com.agentswitch.edge.path")

        // Start dedicated Wi-Fi monitor FIRST on the shared serial path queue so `wifiMonitorAvailableBox`
        // reflects live Wi-Fi availability and filters stale `en0` entries when 5G + Personal Hotspot is active (`#8485`, `#8533`, `#8583`).
        let wMon = NWPathMonitor(requiredInterfaceType: .wifi)
        wifiMonitor = wMon
        let wifiAvailBox = wifiMonitorAvailableBox
        wMon.pathUpdateHandler = { [weak self] wPath in
            let wifiAvailable = Self.isWifiMonitorInterfaceAvailable(wPath)
            wifiAvailBox.withLock { $0 = wifiAvailable }
            Task { @MainActor [weak self] in
                await self?.pollObservedNetworkTopology()
            }
        }
        wMon.start(queue: queue)

        let mon = NWPathMonitor()
        monitor = mon
        mon.pathUpdateHandler = { [weak self] path in
            let rawTypes: [String] = [
                path.usesInterfaceType(.wifi) ? "wifi" : nil,
                path.usesInterfaceType(.cellular) ? "cellular" : nil,
                path.usesInterfaceType(.wiredEthernet) ? "wired" : nil,
                path.usesInterfaceType(.other) ? "other" : nil,
            ].compactMap { $0 }
            let status: String = switch path.status {
            case .satisfied: "satisfied"
            case .unsatisfied: "unsatisfied"
            case .requiresConnection: "requires_connection"
            @unknown default: "unsatisfied"
            }
            let hasWifiPath = path.usesInterfaceType(.wifi)
            let hasOtherPath = path.usesInterfaceType(.other)
            let isExpensive = path.isExpensive
            let isConstrained = path.isConstrained
            let supportsIPv4 = path.supportsIPv4
            let supportsIPv6 = path.supportsIPv6
            Task { @MainActor [weak self] in
                guard let self else { return }
                #if DEBUG
                if self.isDemoMode { return }
                #endif
                let allowEn0 = self.wifiMonitorAvailableBox.withLock { $0 }
                let localIfaces = EdgeSSRF.collectLocalInterfaces(
                    hasWifiPath: hasWifiPath,
                    hasOtherInterface: hasOtherPath,
                    allowCoexistingEn0: allowEn0
                )
                let updated = self.topologyTracker.applyPathTransition(
                    status: status,
                    rawTypes: rawTypes,
                    hasWifiPath: hasWifiPath,
                    hasOtherPath: hasOtherPath,
                    isExpensive: isExpensive,
                    isConstrained: isConstrained,
                    supportsIPv4: supportsIPv4,
                    supportsIPv6: supportsIPv6,
                    wifi: localIfaces.wifi,
                    hotspot: localIfaces.hotspot,
                    backhaulReady: self.snapshot.backhaulReady,
                    localNetworkPermission: self.localNetwork.state,
                    nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                    makeEpoch: { self.freshNetworkEpoch() }
                )
                await self.commitObservedTopology(updated)
            }
        }
        mon.start(queue: queue)
        ensureInterfacePollLoopRunning()
    }

    private func ensureInterfacePollLoopRunning() {
        guard interfacePollTask == nil else { return }
        interfacePollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { break }
                guard self.isForeground && self.isAppUnlocked && self.isDeviceUnlocked else { break }
                await self.pollObservedNetworkTopology()
            }
            self?.interfacePollTask = nil
        }
    }

    private func refreshLocalInterfacesIfChanged() {
        Task { @MainActor [weak self] in
            await self?.pollObservedNetworkTopology()
        }
    }

    private func pollObservedNetworkTopology() async {
        #if DEBUG
        if isDemoMode { return }
        #endif
        let allowEn0 = wifiMonitorAvailableBox.withLock { $0 }
        let localIfaces = EdgeSSRF.collectLocalInterfaces(
            hasWifiPath: topologyTracker.lastHasWifiPath,
            hasOtherInterface: topologyTracker.lastHasOtherPath,
            allowCoexistingEn0: allowEn0
        )
        guard let updated = topologyTracker.pollLocalInterfaces(
            wifi: localIfaces.wifi,
            hotspot: localIfaces.hotspot,
            backhaulReady: snapshot.backhaulReady,
            localNetworkPermission: localNetwork.state,
            nowMs: Int64(Date().timeIntervalSince1970 * 1000),
            makeEpoch: { self.freshNetworkEpoch() }
        ) else {
            return
        }
        await commitObservedTopology(updated)
    }

    private func commitObservedTopology(_ updated: EdgeNetworkPathSnapshot) async {
        let epochChanged = (pathSnapshot.networkEpoch != updated.networkEpoch)
        if epochChanged {
            // Invalidate any cached certificate previews & cancel in-flight cert probe whenever networkEpoch rotates (#6725 ③, #6849, #8583)
            probedCertByJob.removeAll()
            probeGen += 1
            probeTask?.cancel()
            probeTask = nil
            probingCertJobId = nil
        }

        pathSnapshot = updated
        pathBox.withLock { $0 = updated }
        if let mgr = tunnelManager {
            await mgr.updateNetwork(
                localNetwork: localNetwork.state,
                networkEpoch: updated.networkEpoch,
                wifiInfo: updated.wifi,
                hotspotInfo: updated.hotspot,
                vpnLockdown: updated.isVpnLockdown,
                vpnOnlyUpstream: updated.isVpnOnlyUpstream,
                hasVerifiedNonVpnUpstream: updated.hasVerifiedNonVpnUpstream
            )
        }
        if let rt = runtime {
            await rt.updateNetwork(networkEpoch: updated.networkEpoch)
        }
    }

    private func observeDeviceLock() {
        let center = NotificationCenter.default
        let lockedObs = center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isDeviceUnlocked = false
                self.interfacePollTask?.cancel()
                self.interfacePollTask = nil
                self.clearJobFeedbackState()
                self.keepAwakeTunnelIds.removeAll()
                self.reconcileIdleTimer()
                self.probeGen += 1
                self.probeTask?.cancel()
                self.probeTask = nil
                self.probingCertJobId = nil
                self.remoteLocalPollTask?.cancel()
                self.remoteLocalPollTask = nil
                // Revoke tunnels with zero grace, end Live Activity `.immediate` with non-blocking bounded timeout,
                // THEN release `UIBackgroundTaskIdentifier` strictly once (#8018 #4, #8029 ②, #8030 J1/J2)
                let g = self.currentGate
                self.presentedTunnelApproval = nil
                if let rt = self.runtime {
                    Task { await rt.updateGate(g) }
                }
                self.revokeAndEndLiveActivityBeforeReleasingBgTask(manager: self.tunnelManager) { mgr in
                    await mgr.updateGate(g, backgroundGraceDeadlineMonoMs: nil)
                }
            }
        }
        let unlockedObs = center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isDeviceUnlocked = true
                self.syncGate()
                if self.isForeground && self.isAppUnlocked {
                    self.ensureInterfacePollLoopRunning()
                    self.refreshLocalInterfacesIfChanged()
                }
                if self.isForeground && self.isAppUnlocked, let api = self.remoteLocalAPI, self.remoteLocalPollTask == nil {
                    self.startRemoteLocalPollLoop(api: api, gen: self.remoteLocalGen)
                }
            }
        }
        observers = [lockedObs, unlockedObs]
    }

    /// Enqueues redacted activity events synchronously in strict FIFO actor-emission order so independent
    /// MainActor tasks can never reorder `.started` behind `.succeeded`/`.blocked` (#8367 ①).
    nonisolated private func enqueueJobActivity(_ event: EdgeJobActivityEvent, gen: Int) {
        let shouldSchedule = jobActivityQueue.withLock { state -> Bool in
            state.events.append((gen: gen, event: event))
            if state.drainScheduled { return false }
            state.drainScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        Task { @MainActor [weak self] in
            self?.drainJobActivityQueue()
        }
    }

    private func drainJobActivityQueue() {
        while true {
            let batch = jobActivityQueue.withLock { state -> [(gen: Int, event: EdgeJobActivityEvent)] in
                if state.events.isEmpty {
                    state.drainScheduled = false
                    return []
                }
                let items = state.events
                state.events.removeAll(keepingCapacity: true)
                return items
            }
            if batch.isEmpty { break }
            for item in batch where item.gen == bindingGen {
                handleJobActivity(item.event)
            }
        }
    }

    private static func monotonicNowMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1_000.0)
    }

    /// User tapped the floating Edge feedback pill or expanded card header to expand/collapse in place (`#8474`).
    /// Expanding pauses auto-dismiss; collapsing resumes the remaining linger without interrupting the active screen.
    func toggleJobFeedbackPillExpanded() {
        guard let current = jobFeedbackPill else { return }
        jobFeedbackPill = jobFeedbackTracker.setExpanded(!current.isExpanded, nowMs: Self.monotonicNowMs())
        scheduleJobFeedbackTimerIfNeeded()
    }

    /// User tapped outside the expanded card (backdrop) to collapse it cleanly (`#8474`).
    func collapseJobFeedbackPill() {
        guard jobFeedbackPill?.isExpanded == true else { return }
        jobFeedbackPill = jobFeedbackTracker.setExpanded(false, nowMs: Self.monotonicNowMs())
        scheduleJobFeedbackTimerIfNeeded()
    }

    /// User manually swiped the floating Edge feedback pill/card away or tapped "全部记录 ›".
    /// Keeps `recentJobActivities` intact so opening full records lands on the exact recent invocations (`#8394`, `#8474`).
    func dismissJobFeedbackPill() {
        jobFeedbackTimerTask?.cancel()
        jobFeedbackTimerTask = nil
        jobFeedbackTracker.dismiss()
        jobFeedbackPill = nil
    }

    /// Requests `EdgeSettingsView` to scroll directly to Recent Activity on its next appearance or update (`#8394`).
    func requestFocusRecentActivity() {
        let token = nextRecentActivityFocusToken
        nextRecentActivityFocusToken &+= 1
        if nextRecentActivityFocusToken == 0 { nextRecentActivityFocusToken = 1 }
        recentActivityFocusToken = token
    }

    /// Consumes a one-shot Recent Activity focus token once `EdgeSettingsView` handles it.
    func consumeFocusRecentActivity(_ token: UInt64) {
        if recentActivityFocusToken == token {
            recentActivityFocusToken = nil
        }
    }

    /// User manually tapped "清空" in `Settings › Edge Tools › Recent Activity` (`#8394`).
    func clearRecentJobActivities() {
        jobActivityLog.clear()
        recentJobActivities = []
    }

    private func clearJobFeedbackState() {
        jobActivityQueue.withLock { state in
            state.events.removeAll()
        }
        jobFeedbackTimerTask?.cancel()
        jobFeedbackTimerTask = nil
        jobFeedbackTracker.reset()
        jobFeedbackPill = nil
        jobActivityLog.reset()
        recentJobActivities = []
        recentActivityFocusToken = nil
    }

    private func handleJobActivity(_ event: EdgeJobActivityEvent) {
        guard isForeground,
              isAppUnlocked,
              isDeviceUnlocked,
              isActiveNodeEnabled,
              !snapshot.disabledByMac,
              snapshot.pairingEpoch != nil else {
            return
        }
        let nodeName = activeProfile?.name
        // Normalize event timestamp onto monotonic uptime so NTP/DST wall-clock jumps cannot stall or prematurely dismiss timers (#8367 ③).
        let monotonicEvent = EdgeJobActivityEvent(
            jobId: event.jobId,
            capabilityId: event.capabilityId,
            phase: event.phase,
            durationMs: event.durationMs,
            reasonCode: event.reasonCode,
            timestampMs: Self.monotonicNowMs(),
            isPreProbeRejection: event.isPreProbeRejection,
            commandSummary: event.commandSummary
        )
        jobFeedbackPill = jobFeedbackTracker.ingest(monotonicEvent, nodeName: nodeName)
        scheduleJobFeedbackTimerIfNeeded()

        // Record strictly redacted wall-clock entry in the pure in-memory 30-item Recent Activity log (Plan C, #8394, #8474).
        let wallTs = event.timestampMs > 0 ? event.timestampMs : Int64(Date().timeIntervalSince1970 * 1_000)
        let logEvent = EdgeJobActivityEvent(
            jobId: event.jobId,
            capabilityId: event.capabilityId,
            phase: event.phase,
            durationMs: event.durationMs,
            reasonCode: event.reasonCode,
            timestampMs: wallTs,
            isPreProbeRejection: event.isPreProbeRejection,
            commandSummary: event.commandSummary
        )
        recentJobActivities = jobActivityLog.ingest(logEvent, nodeName: nodeName)
    }

    private func scheduleJobFeedbackTimerIfNeeded() {
        jobFeedbackTimerTask?.cancel()
        jobFeedbackTimerTask = nil
        guard let deadlineMs = jobFeedbackTracker.nextDeadlineMs else { return }
        let nowMs = Self.monotonicNowMs()
        let maxBoundMs = EdgeJobFeedbackTracker.defaultAlertLingerMs + EdgeJobFeedbackTracker.defaultMinRunningDisplayMs
        let delayMs = min(max(0, deadlineMs - nowMs), maxBoundMs)
        let gen = bindingGen
        jobFeedbackTimerTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, let self, self.bindingGen == gen else { return }
            let tickNow = Self.monotonicNowMs()
            self.jobFeedbackPill = self.jobFeedbackTracker.tick(nowMs: max(tickNow, deadlineMs))
            self.scheduleJobFeedbackTimerIfNeeded()
        }
    }

    #if DEBUG
    /// Populates realistic sample per-node allow-list + remote Mac local approval + mobile approval state
    /// for `-uiDemoScreen edgesettings|edgeapproval|edgelocalapproval|edgepill*`.
    func loadDemo(screen: String, servers: [ServerProfile] = [], active: ServerProfile? = nil) {
        isDemoMode = true
        isForeground = true
        isDeviceUnlocked = true
        isAppUnlocked = true
        localNetwork.setDemoState(.granted)
        activeProfile = active ?? servers.first
        let primary = active ?? servers.first
        var demoPerms: [String: EdgeNodePermissionEntry] = [:]
        if let primary {
            let norm = EdgeNodeAllowList.normalizeFingerprint(primary.fingerprint)
            demoPerms[norm] = EdgeNodePermissionEntry(
                enabled: true,
                deviceId: primary.deviceId,
                pairingEpoch: "pe-7b4d92a1"
            )
        }
        for other in servers where other.fingerprint != primary?.fingerprint {
            let norm = EdgeNodeAllowList.normalizeFingerprint(other.fingerprint)
            demoPerms[norm] = EdgeNodePermissionEntry(
                enabled: false,
                deviceId: other.deviceId,
                pairingEpoch: nil
            )
        }
        nodePermissions = demoPerms

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let sampleJob = EdgePendingJob(
            jobId: "job_8f3a2c91",
            providerId: "device:iphone-17-pro",
            pairingEpoch: "pe-7b4d92a1",
            dispatchEpoch: 1,
            execLeaseIssued: false,
            capabilityId: EdgeMobileCapabilities.httpId,
            manifestHash: EdgeCanonical.manifestHash(for: EdgeMobileCapabilities.manifests(localNetwork: .granted)),
            requesterScope: "local:terminal:a1b2c3d4:se-41c8",
            requesterHandle: "daemon",
            targetOrigin: "https://192.168.1.50:8443",
            executionState: .pendingApproval,
            deliveryState: .delivered,
            cancelRequestedAt: nil,
            createdAt: now - 15_000,
            deadlineAt: now + 105_000,
            effectiveRisk: .mutating,
            method: "GET",
            targetIdentity: "tls_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
            canonicalActionPath: "GET /api/v1/health",
            impactSummary: "Read service health summary from approved LAN endpoint (no credentials)",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44",
            readOnlyUnverified: true
        )
        let sampleLocal = EdgeLocalPendingApproval(
            jobId: "job_local_4d8a1f",
            providerId: "local",
            capabilityId: "pc.net.diag",
            effectiveRisk: .scopedRead,
            targetOrigin: "https://192.168.1.20:8443",
            targetIdentity: nil,
            method: nil,
            canonicalActionPath: "pc.net.diag",
            impactSummary: "PC Network Diagnostic (scoped_read) · Run DNS, TCP, and TLS diagnostic from Mac mini against internal staging host",
            credentialRef: "none",
            credentialVersion: "none",
            requesterScope: "local:terminal:a1b2c3d4:se-41c8",
            requesterHandle: "@agentswitch-dev-agy",
            pairingEpoch: "local-5124c239c8f8df49",
            manifestHash: "9569166caffc2985af2c6660f0aa9aab02715ef7853c1f3c69242adf27670da0",
            paramsDigest: "ecb592976fbd6f2b85159238d47ccdf6321a064d2ca9dd349fe4bc22462e3d0a",
            createdAt: now - 12_000,
            deadlineAt: now + 108_000,
            allowApprovedPrivate: false,
            readOnlyUnverified: nil
        )

        let pathSnap = EdgeNetworkPathSnapshot(
            status: "satisfied",
            interfaceTypes: ["wifi"],
            upstreamInterfaceTypes: ["wifi"],
            isExpensive: false,
            isConstrained: false,
            supportsIPv4: true,
            supportsIPv6: true,
            networkEpoch: "net-a94f10bc3e21",
            observedAtMs: now,
            backhaulReady: .ready
        )
        pathSnapshot = pathSnap
        pathBox.withLock { $0 = pathSnap }
        snapshot = EdgeRuntimeSnapshot(
            backhaulReady: .ready,
            canAcceptNewJob: true,
            pairingEpoch: "pe-7b4d92a1",
            connectionEpoch: "conn-e19c420b",
            cursor: 14,
            pendingApprovals: [sampleJob],
            activeJobs: [
                EdgeActiveJobRecord(
                    jobId: "demo-r1",
                    dispatchEpoch: 1,
                    lastStep: .executing,
                    resumable: false,
                    reconciling: false,
                    startedAtMs: now - 1_200
                ),
            ],
            pendingResultCount: 0,
            disabledByMac: false
        )
        remoteLocalNodeName = primary?.name ?? "Mac mini"
        remoteLocalNodeFingerprint = primary.map { EdgeNodeAllowList.normalizeFingerprint($0.fingerprint) }
        remoteLocalApprovals = [sampleLocal]

        // Populate realistic strictly redacted in-memory Recent Activity sample rows via `EdgeJobActivityLog` (Plan C, #8394, #8474).
        let demoNodeName = primary?.name ?? "Mac mini"
        jobActivityLog.reset()
        let demoEvents: [EdgeJobActivityEvent] = [
            EdgeJobActivityEvent(jobId: "demo-c1", capabilityId: EdgeMobileCapabilities.tcpId, phase: .started, timestampMs: now - 240_000, commandSummary: "TCP 192.168.31.10:22"),
            EdgeJobActivityEvent(jobId: "demo-c1", capabilityId: EdgeMobileCapabilities.tcpId, phase: .canceled, durationMs: 210, timestampMs: now - 239_790, commandSummary: "TCP 192.168.31.10:22"),
            EdgeJobActivityEvent(jobId: "demo-f1", capabilityId: EdgeMobileCapabilities.diagId, phase: .started, timestampMs: now - 180_000, commandSummary: "DIAG https://192.168.31.20:8443"),
            EdgeJobActivityEvent(jobId: "demo-f1", capabilityId: EdgeMobileCapabilities.diagId, phase: .failed, durationMs: 10_000, reasonCode: .edgeExpired, timestampMs: now - 170_000, commandSummary: "DIAG https://192.168.31.20:8443"),
            EdgeJobActivityEvent(jobId: "demo-b1", capabilityId: EdgeMobileCapabilities.httpId, phase: .blocked, durationMs: nil, reasonCode: .edgeSSRFBlocked, timestampMs: now - 125_000, isPreProbeRejection: true),
            EdgeJobActivityEvent(jobId: "demo-s1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: now - 62_000, commandSummary: "PATH"),
            EdgeJobActivityEvent(jobId: "demo-s1", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 14, timestampMs: now - 61_986, commandSummary: "PATH"),
            EdgeJobActivityEvent(jobId: "demo-s2", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: now - 24_000, commandSummary: "DNS A example.com @ 223.5.5.5"),
            EdgeJobActivityEvent(jobId: "demo-s2", capabilityId: EdgeMobileCapabilities.dnsId, phase: .succeeded, durationMs: 42, timestampMs: now - 23_958, commandSummary: "DNS A example.com @ 223.5.5.5"),
            EdgeJobActivityEvent(jobId: "demo-r1", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: now - 1_200, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace"),
        ]
        for ev in demoEvents {
            _ = jobActivityLog.ingest(ev, nodeName: demoNodeName)
        }
        recentJobActivities = jobActivityLog.records
        if screen == "edgeactivity" || screen == "edgeactivitydetail" {
            requestFocusRecentActivity()
        }

        let demoMono = Self.monotonicNowMs()
        if screen == "edgeapproval" {
            presentedApproval = sampleJob
        } else if screen == "edgelocalapproval" {
            presentedRemoteLocalApproval = sampleLocal
        } else if screen == "edgepill" {
            jobFeedbackTracker.reset()
            let ev = EdgeJobActivityEvent(jobId: "dp-1", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: demoMono - 400, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace")
            _ = jobFeedbackTracker.ingest(ev, nodeName: demoNodeName)
            jobFeedbackPill = EdgeJobFeedbackPillState(
                kind: .running,
                nodeName: demoNodeName,
                capabilityId: EdgeMobileCapabilities.httpId,
                capabilityLabel: "http",
                commandSummary: "GET https://1.1.1.1/cdn-cgi/trace",
                activeCount: 1,
                batchCount: 1,
                startedAtMs: demoMono - 400,
                durationMs: 400,
                reasonTag: nil,
                items: jobFeedbackTracker.pill?.items ?? [],
                isExpanded: false
            )
        } else if screen == "edgepilldone" {
            jobFeedbackTracker.reset()
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "dp-2", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: demoMono - 1_500, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace"), nodeName: demoNodeName)
            jobFeedbackPill = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "dp-2", capabilityId: EdgeMobileCapabilities.httpId, phase: .succeeded, durationMs: 380, timestampMs: demoMono - 100, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace"), nodeName: demoNodeName)
        } else if screen == "edgepillmulti" {
            jobFeedbackTracker.reset()
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "dp-m1", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: demoMono - 700, commandSummary: "DNS A example.com @ 223.5.5.5"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "dp-m2", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: demoMono - 600, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace"), nodeName: demoNodeName)
            jobFeedbackPill = EdgeJobFeedbackPillState(
                kind: .running,
                nodeName: demoNodeName,
                capabilityId: EdgeMobileCapabilities.httpId,
                capabilityLabel: "http",
                commandSummary: "GET https://1.1.1.1/cdn-cgi/trace",
                activeCount: 2,
                batchCount: 2,
                startedAtMs: demoMono - 600,
                durationMs: 600,
                reasonTag: nil,
                items: jobFeedbackTracker.pill?.items ?? [],
                isExpanded: false
            )
        } else if screen == "edgepillexpanded" {
            jobFeedbackTracker.reset()
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-1", capabilityId: EdgeMobileCapabilities.pathId, phase: .started, timestampMs: demoMono - 2_000, commandSummary: "PATH"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-1", capabilityId: EdgeMobileCapabilities.pathId, phase: .succeeded, durationMs: 12, timestampMs: demoMono - 1_988, commandSummary: "PATH"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-2", capabilityId: EdgeMobileCapabilities.tcpId, phase: .started, timestampMs: demoMono - 1_800, commandSummary: "TCP 192.168.31.10:22"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-2", capabilityId: EdgeMobileCapabilities.tcpId, phase: .succeeded, durationMs: 38, timestampMs: demoMono - 1_762, commandSummary: "TCP 192.168.31.10:22"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-3", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: demoMono - 1_500, commandSummary: "DNS A example.com @ 223.5.5.5"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-3", capabilityId: EdgeMobileCapabilities.dnsId, phase: .succeeded, durationMs: 42, timestampMs: demoMono - 1_458, commandSummary: "DNS A example.com @ 223.5.5.5"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-4", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: demoMono - 1_300, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "de-4", capabilityId: EdgeMobileCapabilities.httpId, phase: .succeeded, durationMs: 186, timestampMs: demoMono - 200, commandSummary: "GET https://1.1.1.1/cdn-cgi/trace"), nodeName: demoNodeName)
            jobFeedbackPill = jobFeedbackTracker.setExpanded(true, nowMs: demoMono)
        } else if screen == "edgepillexpandedblocked" {
            jobFeedbackTracker.reset()
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "deb-1", capabilityId: EdgeMobileCapabilities.dnsId, phase: .started, timestampMs: demoMono - 800, commandSummary: "DNS A example.com @ 223.5.5.5"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "deb-1", capabilityId: EdgeMobileCapabilities.dnsId, phase: .succeeded, durationMs: 42, timestampMs: demoMono - 758, commandSummary: "DNS A example.com @ 223.5.5.5"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "deb-2", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: demoMono - 340, commandSummary: "GET https://192.168.31.1/status"), nodeName: demoNodeName)
            _ = jobFeedbackTracker.ingest(EdgeJobActivityEvent(jobId: "deb-2", capabilityId: EdgeMobileCapabilities.httpId, phase: .blocked, durationMs: 30, reasonCode: .edgeSSRFBlocked, timestampMs: demoMono - 300, commandSummary: "GET https://192.168.31.1/status"), nodeName: demoNodeName)
            jobFeedbackPill = jobFeedbackTracker.setExpanded(true, nowMs: demoMono)
        } else if screen == "edgepillblocked" || screen == "edgepilltunnel" {
            jobFeedbackTracker.reset()
            _ = jobFeedbackTracker.ingest(
                EdgeJobActivityEvent(jobId: "dp-blk", capabilityId: EdgeMobileCapabilities.httpId, phase: .started, timestampMs: demoMono - 330, commandSummary: "GET https://192.168.31.1/status"),
                nodeName: demoNodeName
            )
            jobFeedbackPill = jobFeedbackTracker.ingest(
                EdgeJobActivityEvent(jobId: "dp-blk", capabilityId: EdgeMobileCapabilities.httpId, phase: .blocked, durationMs: 30, reasonCode: .edgeSSRFBlocked, timestampMs: demoMono - 300, commandSummary: "GET https://192.168.31.1/status"),
                nodeName: demoNodeName
            )
            if screen == "edgepilltunnel" {
                tunnelSnapshot = EdgeTunnelSnapshot(
                    activeTunnels: [
                        EdgeTunnelSummary(
                            tunnelId: "tun_demo_01",
                            state: .active,
                            requesterName: demoNodeName,
                            requesterLabel: "@agentswitch-dev-agy",
                            allowedSubnet: "192.168.31.0/24",
                            egressMode: .lanOnly,
                            pairingEpoch: "pe-7b4d92a1",
                            networkEpoch: "net-a94f10bc3e21",
                            ttlSec: 180,
                            idleTimeoutSec: 90,
                            expiresAtWallMs: now + 180_000,
                            activeStreams: 2,
                            bytesIn: 4_096,
                            bytesOut: 2_048,
                            dnsServer: nil
                        ),
                    ]
                )
            }
        }
    }
    #endif
}
