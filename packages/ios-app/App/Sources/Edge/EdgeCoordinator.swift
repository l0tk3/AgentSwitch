import AgentSwitchKit
import Foundation
import Network
import Observation
import os
import UIKit

/// App-level `@MainActor @Observable` coordinator bridging `EdgeRuntime`, `NWPathMonitor`, `AppLock`,
/// `LocalNetworkGate` (TN3179), and foreground approval presentation.
///
/// Hardening (#6711, #6725, #6727, #6728):
/// - Generates a fresh random `networkEpoch` on every launch, WiFi/interface switch, and reconnect; clears stale cert previews.
/// - Tracks monotonic `bindingGen` and invalidates replaced runtimes so stale Mac callbacks/cards never cross-contaminate.
/// - Uses non-secret `KeychainEdgeCredentialVault.version(ref:)` during approval (never unseals Keychain plaintext upfront).
/// - Refuses to fall back to in-memory storage if `FileEdgePartitionStore` is unavailable.
/// - Blocks all paired Mac control ports (`macs.servers.map(\.port)` + 4714) dynamically.
@MainActor
@Observable
final class EdgeCoordinator {
    private static let enabledKey = "edgeToolsEnabled"
    private static let credRefsKey = "edgeLocalCredentialRefs"

    struct EnrolledCredentialSummary: Identifiable, Equatable {
        let ref: String
        let version: String
        var id: String { ref }
    }

    private(set) var enabled: Bool
    private(set) var snapshot = EdgeRuntimeSnapshot()
    private(set) var pathSnapshot: EdgeNetworkPathSnapshot
    private(set) var lastError: String?
    private(set) var busyJobId: String?
    private(set) var probedCertByJob: [String: String] = [:]
    private(set) var probingCertJobId: String?
    private(set) var enrolledCredentials: [EnrolledCredentialSummary] = []

    /// Pending approval currently presented as a foreground sheet.
    var presentedApproval: EdgePendingJob?

    let localNetwork = LocalNetworkGate()

    @ObservationIgnored private var runtime: EdgeRuntime?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    @ObservationIgnored private var probeGen = 0
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private let pathBox: OSAllocatedUnfairLock<EdgeNetworkPathSnapshot>
    @ObservationIgnored private let portsBox: OSAllocatedUnfairLock<Set<Int>>
    @ObservationIgnored private var boundKey: String?
    @ObservationIgnored private var boundFingerprint: String?
    @ObservationIgnored private var pendingNotificationJob: (jobId: String, nodeFingerprint: String, seq: Int)?
    @ObservationIgnored private var notificationSeq = 0
    @ObservationIgnored private var flushingNotificationKey: (gen: Int, seq: Int)?
    @ObservationIgnored private var bindingGen = 0
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var isAppUnlocked = true
    @ObservationIgnored private var isDeviceUnlocked = true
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
        self.portsBox = OSAllocatedUnfairLock(initialState: [4713, 4714])
        self.isDeviceUnlocked = UIApplication.shared.isProtectedDataAvailable
        reloadEnrolledCredentials()
        startPathMonitor()
        observeDeviceLock()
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
            teardownActiveRuntime()
            snapshot = EdgeRuntimeSnapshot()
            presentedApproval = nil
            probedCertByJob.removeAll()
            probingCertJobId = nil
        }
        syncGate()
    }

    /// Re-bind `EdgeRuntime` whenever the active paired Mac, connection endpoint, paired ports, or enabled flag changes.
    func syncConnection(
        profile: ServerProfile?,
        api: AgentSwitchAPI?,
        endpoint: APIEndpoint?,
        allPairedPorts: Set<Int> = []
    ) {
        #if DEBUG
        if isDemoMode { return }
        #endif

        if endpoint?.kind == .lan {
            localNetwork.markGrantedFromLAN()
        }

        // Collect ALL paired Mac control ports + default daemon 4713 + Clash 4714 dynamically (#6711, #6735 P1)
        var ports = allPairedPorts
        ports.insert(4713)
        ports.insert(4714)
        if let profile { ports.insert(profile.port) }
        if let ep = endpoint { ports.insert(ep.port) }
        let snapshotPorts = ports
        portsBox.withLock { $0 = snapshotPorts }

        guard enabled, let profile, let api, let endpoint else {
            teardownActiveRuntime()
            boundKey = nil
            boundFingerprint = nil
            if !enabled {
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

        let nextKey = "\(profile.fingerprint)|\(profile.deviceId)|\(endpoint.host):\(endpoint.port)"
        if boundKey == nextKey, streamTask != nil {
            syncGate()
            return
        }

        // Switching Mac / re-binding: invalidate old runtime, clear approval UI & cert previews (#6728)
        teardownActiveRuntime()
        boundKey = nextKey
        boundFingerprint = profile.fingerprint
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
        let executor = DefaultEdgeCapabilityExecutor(
            pathProvider: { box.withLock { $0 } },
            forbiddenPorts: { pBox.withLock { $0 } }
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
                    guard let self, self.bindingGen == gen else { return }
                    self.applySnapshot(next)
                }
            },
            onLocalNetworkPolicyDenied: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.bindingGen == gen else { return }
                    self.localNetwork.markPolicyDenied()
                }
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
        if !currentGate.canAcceptNewJob {
            probeGen += 1
            probeTask?.cancel()
            probeTask = nil
            probingCertJobId = nil
        }
        if foreground && !appLocked && isDeviceUnlocked && enabled {
            if let rt = runtime, streamTask == nil {
                startStreamLoop(runtime: rt, gen: bindingGen)
            }
            Task { await flushPendingNotificationIfReady() }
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

    @discardableResult
    func refreshPending() async -> Bool {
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
        pendingNotificationJob = (jobId: jobId, nodeFingerprint: nodeFingerprint, seq: seq)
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
            presentedApproval = job
        }
    }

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
                let policy = EdgeSSRFPolicy(
                    forbiddenPorts: { pBox.withLock { $0 } },
                    allowApprovedPrivate: allowApprovedPrivate,
                    allowHttp: false
                )
                let diag = try await EdgeFieldClient().diagnose(origin: origin, policy: policy, timeoutSec: remSec)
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
                self.localNetwork.markPolicyDenied()
                if let rt = self.runtime {
                    await rt.updateNetwork(localNetwork: .denied, networkEpoch: self.pathSnapshot.networkEpoch)
                }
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
            localNetwork.markPolicyDenied()
            if let rt = runtime {
                await rt.updateNetwork(localNetwork: .denied, networkEpoch: pathSnapshot.networkEpoch)
            }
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
            localNetwork.markPolicyDenied()
            if let rt = runtime {
                await rt.updateNetwork(localNetwork: .denied, networkEpoch: pathSnapshot.networkEpoch)
            }
            lastError = "系统已拒绝本地网络权限，请在 iOS 设置 › AgentSwitch › 本地网络中开启"
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Internals

    private func teardownActiveRuntime() {
        bindingGen += 1
        streamTask?.cancel()
        streamTask = nil
        probeGen += 1
        probeTask?.cancel()
        probeTask = nil
        if let old = runtime {
            runtime = nil
            Task { await old.invalidate() }
        }
        presentedApproval = nil
        probedCertByJob.removeAll()
        probingCertJobId = nil
        busyJobId = nil
        lastError = nil
    }

    private func applySnapshot(_ next: EdgeRuntimeSnapshot) {
        snapshot = next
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

        let runtimeUnavailable = !next.canAcceptNewJob || next.disabledByMac || next.pairingEpoch == nil
        if let shown = presentedApproval,
           (runtimeUnavailable || next.pairingEpoch != shown.pairingEpoch || !next.pendingApprovals.contains(where: { $0.jobId == shown.jobId })) {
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
        guard let rt = runtime else { return }
        Task { await rt.updateGate(g) }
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
        let newEpoch: String? = satisfied ? freshNetworkEpoch() : nil
        probedCertByJob.removeAll()
        let cur = pathSnapshot
        let updated = EdgeNetworkPathSnapshot(
            status: cur.status,
            interfaceTypes: cur.interfaceTypes,
            isExpensive: cur.isExpensive,
            isConstrained: cur.isConstrained,
            supportsIPv4: cur.supportsIPv4,
            supportsIPv6: cur.supportsIPv6,
            networkEpoch: newEpoch,
            observedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            backhaulReady: snapshot.backhaulReady
        )
        pathSnapshot = updated
        pathBox.withLock { $0 = updated }
        if let rt = runtime {
            Task { await rt.updateNetwork(networkEpoch: newEpoch) }
        }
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
            // Fresh random epoch on EVERY NWPath transition (WiFi A -> WiFi B, drop/reconnect, restart) (#6725 ③)
            let newEpoch: String? = path.status == .satisfied
                ? "net-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
                : nil
            let snap = EdgeNetworkPathSnapshot(
                status: status,
                interfaceTypes: types,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained,
                supportsIPv4: path.supportsIPv4,
                supportsIPv6: path.supportsIPv6,
                networkEpoch: newEpoch,
                observedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                backhaulReady: .unknown
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                #if DEBUG
                if self.isDemoMode { return }
                #endif
                // Invalidate any cached certificate previews & cancel in-flight cert probe whenever network path updates (#6725 ③, #6849)
                self.probedCertByJob.removeAll()
                self.probeGen += 1
                self.probeTask?.cancel()
                self.probeTask = nil
                self.probingCertJobId = nil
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
                guard let self else { return }
                self.isDeviceUnlocked = false
                self.probeGen += 1
                self.probeTask?.cancel()
                self.probeTask = nil
                self.probingCertJobId = nil
                self.syncGate()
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
