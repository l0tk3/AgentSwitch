import AgentSwitchKit
import Foundation
import Network
import Observation
import os
import UIKit

/// App-level `@MainActor @Observable` coordinator bridging `EdgeRuntime`, `NWPathMonitor`, `AppLock`,
/// `LocalNetworkGate` (TN3179), and foreground approval presentation.
@MainActor
@Observable
final class EdgeCoordinator {
    private static let enabledKey = "edgeToolsEnabled"

    private(set) var enabled: Bool
    private(set) var snapshot = EdgeRuntimeSnapshot()
    private(set) var pathSnapshot: EdgeNetworkPathSnapshot
    private(set) var lastError: String?
    private(set) var busyJobId: String?
    private(set) var probedCertByJob: [String: String] = [:]
    private(set) var probingCertJobId: String?

    /// Pending approval currently presented as a foreground sheet.
    var presentedApproval: EdgePendingJob?

    let localNetwork = LocalNetworkGate()

    @ObservationIgnored private var runtime: EdgeRuntime?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private let pathBox: OSAllocatedUnfairLock<EdgeNetworkPathSnapshot>
    @ObservationIgnored private var boundKey: String?
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var isAppUnlocked = true
    @ObservationIgnored private var isDeviceUnlocked = true
    @ObservationIgnored private var forbiddenPorts: Set<Int> = [4714]
    @ObservationIgnored private var isDemoMode = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        let on = UserDefaults.standard.bool(forKey: Self.enabledKey)
        self.enabled = on
        let initialPath = EdgeNetworkPathSnapshot(
            status: "unsatisfied",
            interfaceTypes: [],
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
        self.isDeviceUnlocked = UIApplication.shared.isProtectedDataAvailable
        startPathMonitor()
        observeDeviceLock()
    }

    var currentGate: EdgeExecutionGate {
        EdgeExecutionGate(
            isForeground: isForeground,
            isDeviceUnlocked: isDeviceUnlocked,
            isAppUnlocked: isAppUnlocked,
            edgeEnabled: enabled
        )
    }

    var capabilities: [EdgeCapabilityManifest] {
        EdgeMobileCapabilities.manifests(localNetwork: localNetwork.state)
    }

    var pendingApprovalCount: Int {
        snapshot.pendingApprovals.count
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if !on {
            stopStream()
            snapshot = EdgeRuntimeSnapshot(
                backhaulReady: .offline,
                canAcceptNewJob: false,
                pairingEpoch: snapshot.pairingEpoch,
                connectionEpoch: nil,
                cursor: snapshot.cursor,
                pendingApprovals: [],
                activeJobs: snapshot.activeJobs,
                pendingResultCount: snapshot.pendingResultCount,
                disabledByMac: false
            )
            presentedApproval = nil
        }
        syncGate()
    }

    /// Re-bind `EdgeRuntime` whenever the active paired Mac, connection endpoint, or enabled flag changes.
    func syncConnection(profile: ServerProfile?, api: AgentSwitchAPI?, endpoint: APIEndpoint?) {
        #if DEBUG
        if isDemoMode { return }
        #endif

        if endpoint?.kind == .lan {
            localNetwork.markGrantedFromLAN()
        }
        if let profile {
            forbiddenPorts = [4714, profile.port]
        }

        guard enabled, let profile, let api, endpoint != nil else {
            stopStream()
            boundKey = nil
            runtime = nil
            if !enabled {
                snapshot = EdgeRuntimeSnapshot()
            } else {
                snapshot = EdgeRuntimeSnapshot(
                    backhaulReady: .offline,
                    canAcceptNewJob: false,
                    pairingEpoch: snapshot.pairingEpoch,
                    connectionEpoch: nil,
                    cursor: snapshot.cursor,
                    pendingApprovals: snapshot.pendingApprovals,
                    activeJobs: snapshot.activeJobs,
                    pendingResultCount: snapshot.pendingResultCount,
                    disabledByMac: snapshot.disabledByMac
                )
            }
            return
        }

        let nextKey = "\(profile.fingerprint)|\(profile.deviceId)|\(endpoint?.host ?? ""):\(endpoint?.port ?? 0)"
        if boundKey == nextKey, streamTask != nil {
            syncGate()
            return
        }

        stopStream()
        boundKey = nextKey
        let store: any EdgePartitionStoring = (try? FileEdgePartitionStore.standard()) ?? MemoryEdgePartitionStore()
        let portsSnapshot = forbiddenPorts
        let box = pathBox
        let executor = DefaultEdgeCapabilityExecutor(
            pathProvider: { box.withLock { $0 } },
            forbiddenPorts: { portsSnapshot }
        )
        let rt = EdgeRuntime(
            nodeFingerprint: profile.fingerprint,
            deviceId: profile.deviceId,
            api: api,
            store: store,
            executor: executor,
            gate: currentGate,
            localNetwork: localNetwork.state,
            networkEpoch: pathSnapshot.networkEpoch,
            onSnapshot: { [weak self] next in
                Task { @MainActor [weak self] in
                    self?.applySnapshot(next)
                }
            }
        )
        runtime = rt
        startStreamLoop(runtime: rt)
    }

    func updateLifecycle(foreground: Bool, appLocked: Bool) {
        isForeground = foreground
        isAppUnlocked = !appLocked
        isDeviceUnlocked = UIApplication.shared.isProtectedDataAvailable
        syncGate()
        if foreground && !appLocked && isDeviceUnlocked && enabled, let rt = runtime, streamTask == nil {
            startStreamLoop(runtime: rt)
        }
    }

    func clearNodeStorage(fingerprint: String) {
        if let store = try? FileEdgePartitionStore.standard() {
            try? store.clearNode(fingerprint: fingerprint)
        }
    }

    func requestLocalNetworkPermission() async {
        await localNetwork.requestForegroundPermission()
        if let rt = runtime {
            await rt.updateNetwork(localNetwork: localNetwork.state, networkEpoch: pathSnapshot.networkEpoch)
            _ = try? await rt.registerAndReconcile()
        }
    }

    func refreshPending() async {
        guard let rt = runtime else { return }
        do {
            _ = try await rt.registerAndReconcile()
            lastError = nil
        } catch let err as EdgeFailure where err.code == .edgeDisabled {
            lastError = "Mac 端未开启此手机的 Edge Tools"
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Handle an APNs `edge_job` notification tap AFTER `AppModel.openPushed` verified `nodeFingerprint`.
    /// Never grants execution; re-fetches fresh `GET /edge/jobs/pending` and opens the foreground approval card if still pending.
    func openFromNotification(jobId: String) async {
        guard currentGate.canAcceptNewJob else {
            lastError = "请先解锁应用后再审批端侧任务"
            return
        }
        await refreshPending()
        if let job = snapshot.pendingApprovals.first(where: { $0.jobId == jobId }) {
            presentedApproval = job
        }
    }

    /// Foreground one-tap certificate probe for unpinned `https://` targets so user sees exact `tls_sha256:` before approving.
    func probeCertificate(for job: EdgePendingJob, allowApprovedPrivate: Bool) async {
        guard let origin = job.targetOrigin, origin.lowercased().hasPrefix("https://") else { return }
        probingCertJobId = job.jobId
        lastError = nil
        defer { if probingCertJobId == job.jobId { probingCertJobId = nil } }
        do {
            let ports = forbiddenPorts
            let policy = EdgeSSRFPolicy(
                forbiddenPorts: { ports },
                allowApprovedPrivate: allowApprovedPrivate,
                allowHttp: false
            )
            let diag = try await EdgeFieldClient().diagnose(origin: origin, policy: policy, timeoutSec: 10)
            if let identity = diag.tlsIdentity {
                probedCertByJob[job.jobId] = identity
            } else {
                lastError = "未能读取服务器 TLS 证书指纹"
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func approve(job: EdgePendingJob, grantTtlSec: Int?, allowApprovedPrivate: Bool) async {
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
            let resolvedCredVer: String?
            if job.resolvedCredentialVersion == "pending_device" {
                resolvedCredVer = (try? KeychainEdgeCredentialVault().load(ref: job.resolvedCredentialRef))?.version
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
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Internals

    private func applySnapshot(_ next: EdgeRuntimeSnapshot) {
        snapshot = next
        // Update stored path snapshot's backhaulReady without altering networkEpoch
        let cur = pathSnapshot
        let updated = EdgeNetworkPathSnapshot(
            status: cur.status,
            interfaceTypes: cur.interfaceTypes,
            isExpensive: cur.isExpensive,
            isConstrained: cur.isConstrained,
            supportsIPv4: cur.supportsIPv4,
            supportsIPv6: cur.supportsIPv6,
            networkEpoch: cur.networkEpoch,
            observedAtMs: cur.observedAtMs,
            backhaulReady: next.backhaulReady
        )
        pathSnapshot = updated
        pathBox.withLock { $0 = updated }

        // Keep presentedApproval in sync: auto-close if canceled/expired on server
        if let shown = presentedApproval, !next.pendingApprovals.contains(where: { $0.jobId == shown.jobId }) {
            presentedApproval = nil
        }
    }

    private func syncGate() {
        let g = currentGate
        guard let rt = runtime else { return }
        Task { await rt.updateGate(g) }
    }

    private func startStreamLoop(runtime rt: EdgeRuntime) {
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
                } catch {
                    backoffSec = min(backoffSec * 2, 20)
                }
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(backoffSec))
            }
            await MainActor.run { [weak self] in
                if self?.runtime === rt { self?.streamTask = nil }
            }
        }
    }

    private func stopStream() {
        streamTask?.cancel()
        streamTask = nil
    }

    private func startPathMonitor() {
        let mon = NWPathMonitor()
        monitor = mon
        let queue = DispatchQueue(label: "com.agentswitch.edge.path")
        mon.pathUpdateHandler = { [weak self] path in
            let types: [String] = [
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
            // Deterministic sanitized networkEpoch (interface types + IP stack capability, zero SSID/MAC/IPs)
            let epochSeed = "\(status)|\(types.joined(separator: ","))|\(path.supportsIPv4)|\(path.supportsIPv6)|\(path.isExpensive)"
            let epoch = path.status == .satisfied ? "net-" + String(EdgeCanonical.sha256Hex(epochSeed).prefix(12)) : nil
            let snap = EdgeNetworkPathSnapshot(
                status: status,
                interfaceTypes: types,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained,
                supportsIPv4: path.supportsIPv4,
                supportsIPv6: path.supportsIPv6,
                networkEpoch: epoch,
                observedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                backhaulReady: .unknown
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = EdgeNetworkPathSnapshot(
                    status: snap.status,
                    interfaceTypes: snap.interfaceTypes,
                    isExpensive: snap.isExpensive,
                    isConstrained: snap.isConstrained,
                    supportsIPv4: snap.supportsIPv4,
                    supportsIPv6: snap.supportsIPv6,
                    networkEpoch: snap.networkEpoch,
                    observedAtMs: snap.observedAtMs,
                    backhaulReady: self.snapshot.backhaulReady
                )
                self.pathSnapshot = updated
                self.pathBox.withLock { $0 = updated }
                if let rt = self.runtime {
                    await rt.updateNetwork(networkEpoch: updated.networkEpoch)
                }
            }
        }
        mon.start(queue: queue)
    }

    private func observeDeviceLock() {
        let center = NotificationCenter.default
        let lockedObs = center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isDeviceUnlocked = false
                self?.syncGate()
            }
        }
        let unlockedObs = center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isDeviceUnlocked = true
                self?.syncGate()
            }
        }
        observers = [lockedObs, unlockedObs]
    }

    #if DEBUG
    /// Populates realistic sample pending approval + settings state for `-uiDemoScreen edgeapproval|edgesettings`.
    func loadDemo(screen: String) {
        isDemoMode = true
        enabled = true
        isForeground = true
        isDeviceUnlocked = true
        isAppUnlocked = true
        localNetwork.setDemoState(.granted)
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
            effectiveRisk: .scopedRead,
            method: "GET",
            targetIdentity: "tls_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
            canonicalActionPath: "/api/v1/health?detail=summary",
            impactSummary: "Read service health summary from approved LAN endpoint (no credentials)",
            credentialRef: "none",
            credentialVersion: "none",
            paramsDigest: "66c222dbbed34b5e8a6bb09d96b4fa57a8caa37d8ab8b85d54325c59191eda44",
            readOnlyUnverified: true
        )
        let pathSnap = EdgeNetworkPathSnapshot(
            status: "satisfied",
            interfaceTypes: ["wifi"],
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
            activeJobs: [],
            pendingResultCount: 0,
            disabledByMac: false
        )
        if screen == "edgeapproval" {
            presentedApproval = sampleJob
        }
    }
    #endif
}
