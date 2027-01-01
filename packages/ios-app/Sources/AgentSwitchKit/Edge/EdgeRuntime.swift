import Foundation
import os

/// Execution gate combining foreground, OS device-unlock, AppLock, and user Edge toggle (§1.3, §2.4).
/// ONLY when all four are true may the phone approve or claim a NEW job.
/// Background/lock state NEVER kills already-claimed jobs outright and marks disconnected active jobs `reconciling`.
public struct EdgeExecutionGate: Sendable, Equatable {
    public let isForeground: Bool
    public let isDeviceUnlocked: Bool
    public let isAppUnlocked: Bool
    public let edgeEnabled: Bool

    public init(isForeground: Bool, isDeviceUnlocked: Bool, isAppUnlocked: Bool, edgeEnabled: Bool) {
        self.isForeground = isForeground
        self.isDeviceUnlocked = isDeviceUnlocked
        self.isAppUnlocked = isAppUnlocked
        self.edgeEnabled = edgeEnabled
    }

    public var canAcceptNewJob: Bool {
        isForeground && isDeviceUnlocked && isAppUnlocked && edgeEnabled
    }
}

/// Snapshot emitted by `EdgeRuntime` to drive iOS UI (`EdgeCoordinator`).
public struct EdgeRuntimeSnapshot: Sendable, Equatable {
    public let backhaulReady: EdgeBackhaulState
    public let canAcceptNewJob: Bool
    public let pairingEpoch: String?
    public let connectionEpoch: String?
    public let cursor: Int
    public let pendingApprovals: [EdgePendingJob]
    public let activeJobs: [EdgeActiveJobRecord]
    public let pendingResultCount: Int
    public let disabledByMac: Bool

    public init(
        backhaulReady: EdgeBackhaulState = .offline,
        canAcceptNewJob: Bool = false,
        pairingEpoch: String? = nil,
        connectionEpoch: String? = nil,
        cursor: Int = 0,
        pendingApprovals: [EdgePendingJob] = [],
        activeJobs: [EdgeActiveJobRecord] = [],
        pendingResultCount: Int = 0,
        disabledByMac: Bool = false
    ) {
        self.backhaulReady = backhaulReady
        self.canAcceptNewJob = canAcceptNewJob
        self.pairingEpoch = pairingEpoch
        self.connectionEpoch = connectionEpoch
        self.cursor = cursor
        self.pendingApprovals = pendingApprovals
        self.activeJobs = activeJobs
        self.pendingResultCount = pendingResultCount
        self.disabledByMac = disabledByMac
    }
}

/// Core reverse-SSE Edge provider engine (§1.1, §1.3, §2.2, #6641/#6649/#6661, #6711/#6725/#6727/#6728/#6732):
/// 1. Registers provider (`POST /edge/providers/register`) with static capabilities + TN3179 dynamic availability.
/// 2. Atomically fetches `GET /edge/jobs/pending` → persists `{ snapshot, cursor: S, pairingEpoch, jobs }` under
///    `(fullNodeFingerprint, deviceId, pairingEpoch)` with mandatory disk write (no silent `try?`) BEFORE `notice-ack` or stream.
/// 3. Strictly validates `deviceId`, `pairingEpoch`, monotonic `seq > cursor`, and `gap` recovery before advancing cursor.
/// 4. Answers authenticated `event: heartbeat` (validating `deviceId`, `pairingEpoch`, `reply.ok`) with active 45s expiry
///    and triggers buffered result retry on healthy heartbeats.
/// 5. Persists approved TTL grants (`EdgeSavedGrant`) to match & claim subsequent `queued` jobs with new `jobId`s.
/// 6. Re-verifies partition, lock gate, networkEpoch, capability availability, cancel state, and strict `leaseExpiresAt > nowMs`
///    AFTER every `await` boundary (after `/approval`, after `/progress started`, and inside pre-write check) before entering executor.
/// 7. Enforces final UTF-8 JSON result cap <= 512 KiB (`edge_withheld`), reports `.unknown` for post-write ambiguity / post-restart
///    sent jobs, and verifies `reply.ok && reply.deliveryAcked && reply.jobId == rec.jobId` before clearing local buffers.
public actor EdgeRuntime {
    private static let heartbeatStaleMs: Int64 = 45_000

    private let nodeFingerprint: String
    private let deviceId: String
    private let api: any EdgeBackhaulAPI
    private let store: any EdgePartitionStoring
    private let executor: any EdgeCapabilityExecuting
    private let autoApproveNoCredential: Bool
    private let deviceInfo: EdgeDeviceInfo?
    private let forbiddenPorts: @Sendable () -> Set<Int>
    private let pathProvider: (@Sendable () -> EdgeNetworkPathSnapshot)?
    private let targetIdentityProber: (@Sendable (_ origin: String, _ allowApprovedPrivate: Bool, _ timeoutSec: Double) async throws -> String?)?
    private let nowMs: @Sendable () -> Int64
    private let onVerifyPairingEpoch: (@Sendable (String) -> Bool)?
    private let onSnapshot: (@Sendable (EdgeRuntimeSnapshot) -> Void)?
    private let onLocalNetworkPolicyDenied: (@Sendable () -> Void)?
    private let onTunnelEvent: (@Sendable (_ eventType: String, _ payload: Data, _ pairingEpoch: String) -> Void)?
    private let onJobActivity: (@Sendable (EdgeJobActivityEvent) -> Void)?

    private var gate: EdgeExecutionGate
    private var localNetwork: EdgeLocalNetworkAvailability
    private var networkEpoch: String?

    private var partitionKey: EdgePartitionKey?
    private var registeredProviderId: String?
    private var state = EdgePartitionState()
    private var connectionEpoch: String?
    private var backhaulReady: EdgeBackhaulState = .offline
    private var lastHeartbeatAckedAtMs: Int64?
    private var disabledByMac = false
    private var reconciling = false
    private var reconcileGen = 0
    private var committedReconcileGen = 0
    private var dirtyStateNeedsPersist = false
    private var gapPendingReconcile = false
    private var inMemoryGapRequiredCursorByPartition: [EdgePartitionKey: Int] = [:]
    private let syncInvalidated = OSAllocatedUnfairLock<Bool>(initialState: false)
    private var invalidated: Bool {
        get { syncInvalidated.withLock { $0 } }
        set { syncInvalidated.withLock { $0 = newValue } }
    }
    private var sentJobIds: Set<String> = []
    private var inMemoryCanceledJobIdsByPartition: [EdgePartitionKey: Set<String>] = [:]
    private var inMemoryRejectedIntentsByPartition: [EdgePartitionKey: [String: EdgeLeaseRequestIntent]] = [:]
    private var runningTasks: [String: Task<Void, Never>] = [:]
    private var runningNetworkJobIds: Set<String> = []
    private var runningTcpBatchJobIds: Set<String> = []
    /// Strictly in-memory capability, start timestamps, and redacted command summaries for foreground UI feedback (`#8337`, `#8342`, `#8474`).
    private var jobCapabilityById: [String: String] = [:]
    private var jobStartedAtById: [String: Int64] = [:]
    private var jobCommandSummaryById: [String: String] = [:]
    private var inFlightSubmitJobIds: Set<String> = []
    /// Monotonic counter incremented whenever `gate.canAcceptNewJob` closes (lock/background/disable),
    /// ensuring an in-flight approval/claim or worker suspended across a lock→unlock / bg→fg cycle cannot resume execution (`#7422 ①`, `#7881`).
    private var gateEpoch: Int = 0
    /// Monotonic non-reusable counter incremented whenever local-network permission is denied or `networkEpoch` changes
    /// (including `A -> B -> A` bounces or `deny -> restore`), ensuring in-flight network approvals/claims cannot resume on stale authorization (`#7881`).
    private var networkRevocationEpoch: Int = 0
    /// Active running job IDs originated by automatic no-credential approval so closing the gate cancels unsent workers (`#7422 ①`).
    private var autoApprovedJobIds: Set<String> = []
    /// Token-owned per-partition `(pairingEpoch:jobId:dispatchEpoch)` attempt state (`#7393`, `#7435`, `#7436`).
    /// - `.active(token)`: pre-`/approval` probe/check owned by `token`; synchronously released on cancellation without risking late probes clobbering newer attempts.
    /// - `.committed`: `/approval` submitted or permanent probe failure (SSRF/unreachable/409/403); never recycled across heartbeats.
    /// - `.localNetDenied`: blocked solely by TN3179 denial; recovered once `localNetwork` becomes `.granted`.
    private enum AutoAttemptState: Equatable {
        case active(UUID)
        case committed
        case localNetDenied
    }

    private var autoApprovalAttempts: [String: AutoAttemptState] = [:]
    /// Short-lived TLS probe cache strictly bound to `(partitionKey, networkEpoch, jobId, dispatchEpoch, origin)` + 30s TTL —
    /// only permits same-job re-entry after an overlapping reconcile; NEVER shared across distinct jobs or expired windows (`#7422 ②`, `#7474 ③`, `#7476`).
    private var autoProbedIdentities: [AutoProbedIdentityKey: AutoProbedIdentityEntry] = [:]
    private var autoApprovingJobIds: Set<String> = []
    private var autoApproveTasks: [String: Task<Void, Never>] = [:]
    private var autoApproveTokens: [String: UUID] = [:]
    private var autoApproveAttemptKeysByJob: [String: String] = [:]
    private var autoApproveNetworkJobIds: Set<String> = []

    private struct AutoProbedIdentityKey: Hashable {
        let partitionKey: EdgePartitionKey
        let networkEpoch: String
        let jobId: String
        let dispatchEpoch: Int
        let origin: String
    }

    private struct AutoProbedIdentityEntry {
        let identity: String
        let expiresAtMs: Int64
    }

    private static let autoProbeCacheTtlMs: Int64 = 30_000

    private static func autoApproveKey(pairingEpoch: String, jobId: String, dispatchEpoch: Int) -> String {
        "\(pairingEpoch):\(jobId):\(dispatchEpoch)"
    }

    private func releaseActiveAttempt(jobId: String, token: UUID, attemptKey: String) {
        if autoApprovalAttempts[attemptKey] == .active(token) {
            autoApprovalAttempts.removeValue(forKey: attemptKey)
        }
    }

    private func cancelAllAutoApproveTasks(clearAttempted: Bool) {
        for (jobId, token) in autoApproveTokens {
            if let key = autoApproveAttemptKeysByJob[jobId] {
                releaseActiveAttempt(jobId: jobId, token: token, attemptKey: key)
            }
        }
        for task in autoApproveTasks.values { task.cancel() }
        autoApproveTasks.removeAll()
        autoApproveTokens.removeAll()
        autoApproveAttemptKeysByJob.removeAll()
        autoApprovingJobIds.removeAll()
        autoApproveNetworkJobIds.removeAll()
        if clearAttempted {
            autoApprovalAttempts.removeAll()
            autoProbedIdentities.removeAll()
        }
    }

    private func cancelAutoApproveTask(jobId: String) {
        if let token = autoApproveTokens[jobId], let key = autoApproveAttemptKeysByJob[jobId] {
            releaseActiveAttempt(jobId: jobId, token: token, attemptKey: key)
        }
        autoApproveTasks.removeValue(forKey: jobId)?.cancel()
        autoApproveTokens.removeValue(forKey: jobId)
        autoApproveAttemptKeysByJob.removeValue(forKey: jobId)
        autoApprovingJobIds.remove(jobId)
        autoApproveNetworkJobIds.remove(jobId)
    }

    private func isCanceled(_ jobId: String) -> Bool {
        if state.canceledJobIds.contains(jobId) { return true }
        guard let key = partitionKey else { return false }
        return inMemoryCanceledJobIdsByPartition[key]?.contains(jobId) ?? false
    }

    private func recordInMemoryCancel(_ jobId: String, for key: EdgePartitionKey?) {
        guard let key else { return }
        inMemoryCanceledJobIdsByPartition[key, default: []].insert(jobId)
    }

    private func recordRequiredGapCursor(_ cursor: Int, for key: EdgePartitionKey?) {
        guard let key, cursor > 0 else { return }
        let highest = max(state.requiredGapCursor, inMemoryGapRequiredCursorByPartition[key] ?? 0, cursor)
        inMemoryGapRequiredCursorByPartition[key] = highest
        if partitionKey == key && state.requiredGapCursor < highest {
            var nextState = state
            nextState.requiredGapCursor = highest
            if (try? commit(nextState)) == nil {
                state = nextState
                dirtyStateNeedsPersist = true
            }
        }
    }

    private func retireObsoletePartition(invalidateInFlightReconcile: Bool = false) {
        if invalidateInFlightReconcile {
            reconcileGen += 1
            reconciling = false
        }
        gateEpoch += 1
        networkRevocationEpoch += 1
        committedReconcileGen = 0
        partitionKey = nil
        connectionEpoch = nil
        backhaulReady = .offline
        lastHeartbeatAckedAtMs = nil
        gapPendingReconcile = true
        for t in runningTasks.values { t.cancel() }
        runningTasks.removeAll()
        runningNetworkJobIds.removeAll()
        runningTcpBatchJobIds.removeAll()
        jobCapabilityById.removeAll()
        jobStartedAtById.removeAll()
        jobCommandSummaryById.removeAll()
        autoApprovedJobIds.removeAll()
        sentJobIds.removeAll()
        cancelAllAutoApproveTasks(clearAttempted: true)
        emitSnapshot()
    }

    private func applyDisabledByMac() {
        reconcileGen += 1
        gateEpoch += 1
        disabledByMac = true
        backhaulReady = .offline
        lastHeartbeatAckedAtMs = nil
        connectionEpoch = nil
        cancelAllAutoApproveTasks(clearAttempted: false)
        for (id, task) in runningTasks where !sentJobIds.contains(id) {
            task.cancel()
        }
    }

    private static func isExplicitDisabledError(_ error: Error) -> Bool {
        guard let apiErr = error as? APIError else { return false }
        if case .unauthorized = apiErr { return true }
        if apiErr.edgeErrorCode == .edgeDisabled { return true }
        if case .http(let status, _) = apiErr, (status == 401 || status == 403) { return true }
        return false
    }

    /// Unified partition-checked `403 edge_disabled` handler across `/register`, `/pending`, `/heartbeat`, `/stream`,
    /// `/approval`, `/claim`, `/progress`, and `/result` (#6967, #6968).
    private func handleExplicitDisabled(expectedKey: EdgePartitionKey?) {
        guard !invalidated else { return }
        if let expectedKey, partitionKey != expectedKey { return }
        applyDisabledByMac()
        emitSnapshot()
    }

    private static func isValidRawGrantId(_ raw: String) -> Bool {
        !raw.isEmpty && raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }

    private var canAcceptNow: Bool {
        !invalidated && !disabledByMac && !gapPendingReconcile && gate.canAcceptNewJob
    }

    /// True ONLY when no reconcile is in flight, the latest reconcile generation committed an authoritative
    /// snapshot meeting both local cursor and any partition gap cursor, and no gap is pending (#7504 ①②, #7506, #7507).
    private var isReconcileSynced: Bool {
        !reconciling && committedReconcileGen == reconcileGen && reconcileGen > 0 && !gapPendingReconcile
    }

    public init(
        nodeFingerprint: String,
        deviceId: String,
        api: any EdgeBackhaulAPI,
        store: any EdgePartitionStoring,
        executor: any EdgeCapabilityExecuting,
        gate: EdgeExecutionGate,
        localNetwork: EdgeLocalNetworkAvailability = .undetermined,
        networkEpoch: String? = nil,
        autoApproveNoCredential: Bool = true,
        deviceInfo: EdgeDeviceInfo? = nil,
        forbiddenPorts: @escaping @Sendable () -> Set<Int> = { [4713, 4714] },
        pathProvider: (@Sendable () -> EdgeNetworkPathSnapshot)? = nil,
        targetIdentityProber: (@Sendable (_ origin: String, _ allowApprovedPrivate: Bool, _ timeoutSec: Double) async throws -> String?)? = nil,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        onVerifyPairingEpoch: (@Sendable (String) -> Bool)? = nil,
        onSnapshot: (@Sendable (EdgeRuntimeSnapshot) -> Void)? = nil,
        onLocalNetworkPolicyDenied: (@Sendable () -> Void)? = nil,
        onTunnelEvent: (@Sendable (_ eventType: String, _ payload: Data, _ pairingEpoch: String) -> Void)? = nil,
        onJobActivity: (@Sendable (EdgeJobActivityEvent) -> Void)? = nil
    ) {
        self.nodeFingerprint = nodeFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.deviceId = deviceId
        self.api = api
        self.store = store
        self.executor = executor
        self.gate = gate
        self.localNetwork = localNetwork
        self.networkEpoch = networkEpoch
        self.autoApproveNoCredential = autoApproveNoCredential
        self.deviceInfo = deviceInfo
        self.forbiddenPorts = forbiddenPorts
        self.pathProvider = pathProvider
        self.targetIdentityProber = targetIdentityProber
        self.nowMs = nowMs
        self.onVerifyPairingEpoch = onVerifyPairingEpoch
        self.onSnapshot = onSnapshot
        self.onLocalNetworkPolicyDenied = onLocalNetworkPolicyDenied
        self.onTunnelEvent = onTunnelEvent
        self.onJobActivity = onJobActivity
    }

    /// Synchronous immediate invalidation callable from any thread (e.g. `AppModel.forget()`),
    /// ensuring any suspended async reconcile/commit sees invalidation BEFORE touching disk (#7239).
    nonisolated public func invalidateNow() {
        syncInvalidated.withLock { $0 = true }
    }

    /// Permanently invalidates this runtime instance when switching Macs or disconnecting (#6728).
    public func invalidate() {
        invalidated = true
        gateEpoch += 1
        networkRevocationEpoch += 1
        gate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: false, isAppUnlocked: false, edgeEnabled: false)
        connectionEpoch = nil
        backhaulReady = .offline
        lastHeartbeatAckedAtMs = nil
        cancelAllAutoApproveTasks(clearAttempted: true)
        autoApprovedJobIds.removeAll()
        for task in runningTasks.values { task.cancel() }
        runningTasks.removeAll()
        runningNetworkJobIds.removeAll()
        runningTcpBatchJobIds.removeAll()
        jobCapabilityById.removeAll()
        jobStartedAtById.removeAll()
        jobCommandSummaryById.removeAll()
    }

    public var currentSnapshot: EdgeRuntimeSnapshot {
        let effectiveBackhaul: EdgeBackhaulState
        if invalidated {
            effectiveBackhaul = .offline
        } else if gapPendingReconcile {
            // Never advertise ready while gap recovery or failed-frame reconcile is pending (#6793 ②)
            effectiveBackhaul = .unknown
        } else if backhaulReady == .ready {
            if let lastAck = lastHeartbeatAckedAtMs, nowMs() - lastAck <= Self.heartbeatStaleMs {
                effectiveBackhaul = .ready
            } else {
                effectiveBackhaul = .unknown
            }
        } else {
            effectiveBackhaul = backhaulReady
        }
        // Hide old approval cards whenever runtime is invalidated, disabled, retired (`partitionKey == nil`),
        // or awaiting gap reconcile so stale cards cannot linger or trigger TLS probes (#7020).
        let hideApprovals = invalidated || disabledByMac || gapPendingReconcile || partitionKey == nil
        let pending: [EdgePendingJob] = hideApprovals ? [] : state.pendingJobs.values
            .filter { job in
                guard job.pairingEpoch == partitionKey?.pairingEpoch,
                      job.cancelRequestedAt == nil,
                      !isCanceled(job.jobId),
                      !state.completedJobIds.contains(job.jobId),
                      state.pendingResults[job.jobId] == nil,
                      state.inflightLeaseRequests[job.jobId] == nil,
                      !inFlightSubmitJobIds.contains(job.jobId) else { return false }
                if job.executionState == .pendingApproval {
                    // When per-node auto-approve is active (#7393, #7435), non-credentialed jobs run automatically
                    // without flashing `EdgeApprovalSheet`; credentialed jobs always surface for manual approval.
                    if autoApproveNoCredential
                        && job.resolvedCredentialRef == "none"
                        && job.resolvedCredentialVersion != "pending_device" {
                        return false
                    }
                    return true
                }
                // Queued jobs without a valid local approval or matching grant (or previously rejected on `/claim`)
                // must surface for one-time foreground confirmation/denial (#6728, #6911, #6918)
                if job.executionState == .queued {
                    let rejKey = EdgePartitionState.claimRejectedKey(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch, grantId: job.grantId)
                    if state.claimRejectedJobIds.contains(rejKey) {
                        return true
                    }
                    let hasValidSaved = state.approvedSnapshots[job.jobId].map { savedApprovalMatches($0, job: job, nowMs: nowMs()) } ?? false
                    if !hasValidSaved && matchingGrant(for: job) == nil {
                        return true
                    }
                }
                return false
            }
            .sorted { $0.createdAt < $1.createdAt }
        return EdgeRuntimeSnapshot(
            backhaulReady: effectiveBackhaul,
            canAcceptNewJob: canAcceptNow,
            pairingEpoch: partitionKey?.pairingEpoch,
            connectionEpoch: connectionEpoch,
            cursor: state.cursor,
            pendingApprovals: pending,
            activeJobs: Array(state.activeJobs.values).sorted { $0.startedAtMs < $1.startedAtMs },
            pendingResultCount: state.pendingResults.count,
            disabledByMac: disabledByMac
        )
    }

    public func updateGate(_ next: EdgeExecutionGate) async {
        guard !invalidated else { return }
        let wasAccepting = gate.canAcceptNewJob
        gate = next
        if !next.canAcceptNewJob {
            gateEpoch += 1
            cancelAllAutoApproveTasks(clearAttempted: false)
            // Immediately cancel unsent auto-approved workers on lock/background/disable; preserve already-sent evidence (#7422 ①).
            // Also immediately cancel active `mobile.net.tcp_batch` probes on lock/background to guarantee 0 leaked sockets (§2.2).
            for jobId in autoApprovedJobIds where !sentJobIds.contains(jobId) {
                runningTasks[jobId]?.cancel()
            }
            for jobId in runningTcpBatchJobIds {
                runningTasks[jobId]?.cancel()
            }
        }
        if !next.isForeground || !next.isDeviceUnlocked || !next.isAppUnlocked {
            var nextState = state
            var mutated = false
            for (id, var rec) in nextState.activeJobs where !rec.reconciling {
                rec.reconciling = true
                nextState.activeJobs[id] = rec
                mutated = true
            }
            if mutated, (try? commit(nextState)) != nil {
                // persisted reconciling state
            }
        }
        emitSnapshot()
        if wasAccepting != next.canAcceptNewJob, let key = partitionKey, let ce = connectionEpoch {
            do {
                _ = try await api.edgeHeartbeat(EdgeHeartbeatBody(
                    pairingEpoch: key.pairingEpoch,
                    connectionEpoch: ce,
                    canAcceptNewJob: canAcceptNow,
                    activeJobs: activeSummaries(),
                    networkEpoch: networkEpoch
                ))
            } catch {
                if Self.isExplicitDisabledError(error) {
                    handleExplicitDisabled(expectedKey: key)
                    return
                }
            }
        }
        // When returning to foreground/unlocked, claim any queued jobs and auto-approve eligible pending jobs (#6793 ①, #7393)
        if !wasAccepting && canAcceptNow && isReconcileSynced {
            await claimEligibleQueuedJobs()
            autoApproveEligiblePendingJobs()
        }
    }

    public func updateNetwork(localNetwork: EdgeLocalNetworkAvailability? = nil, networkEpoch: String?) async {
        guard !invalidated else { return }
        var recoveredLocalNet = false
        if let localNetwork {
            let prevLocalNet = self.localNetwork
            self.localNetwork = localNetwork
            if localNetwork == .denied {
                networkRevocationEpoch += 1
                autoProbedIdentities.removeAll()
                // Cancel unsent network jobs & in-flight network auto-probes immediately if local network permission becomes denied (#6956, #7393, #7881)
                for jobId in Array(autoApproveNetworkJobIds) {
                    cancelAutoApproveTask(jobId: jobId)
                }
                for jobId in runningNetworkJobIds where !sentJobIds.contains(jobId) {
                    runningTasks[jobId]?.cancel()
                }
                var nextState = state
                var mutated = false
                for (jobId, saved) in nextState.approvedSnapshots
                where EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: saved.snapshot.capabilityId, targetOrigin: saved.snapshot.targetOrigin) {
                    nextState.approvedSnapshots.removeValue(forKey: jobId)
                    mutated = true
                }
                if mutated {
                    if (try? commit(nextState)) == nil {
                        state = nextState
                        dirtyStateNeedsPersist = true
                    }
                }
            } else if localNetwork == .granted && prevLocalNet != .granted {
                // Recover jobs previously blocked solely by TN3179 denial once permission is granted (#7435).
                autoApprovalAttempts = autoApprovalAttempts.filter { $0.value != .localNetDenied }
                recoveredLocalNet = true
            }
        }
        let previousEpoch = self.networkEpoch
        let changed = previousEpoch != networkEpoch
        self.networkEpoch = networkEpoch
        if changed {
            networkRevocationEpoch += 1
            autoProbedIdentities.removeAll()
            // Immediately cancel any in-flight network executions & auto-probes bound to the obsolete network (#6793 ④, #7393)
            for jobId in Array(autoApproveNetworkJobIds) {
                cancelAutoApproveTask(jobId: jobId)
            }
            for jobId in runningNetworkJobIds {
                runningTasks[jobId]?.cancel()
            }
            var nextState = state
            var mutated = false
            for (jobId, saved) in nextState.approvedSnapshots
            where EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: saved.snapshot.capabilityId, targetOrigin: saved.snapshot.targetOrigin) {
                if saved.snapshot.networkEpoch != networkEpoch {
                    nextState.approvedSnapshots.removeValue(forKey: jobId)
                    mutated = true
                }
            }
            let beforeGrants = nextState.savedGrants.count
            nextState.savedGrants.removeAll {
                EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: $0.capabilityId, targetOrigin: $0.targetOrigin)
                    && $0.networkEpoch != networkEpoch
            }
            if nextState.savedGrants.count != beforeGrants { mutated = true }
            if mutated { _ = try? commit(nextState) }

            if let key = partitionKey, let ce = connectionEpoch {
                do {
                    _ = try await api.edgeHeartbeat(EdgeHeartbeatBody(
                        pairingEpoch: key.pairingEpoch,
                        connectionEpoch: ce,
                        canAcceptNewJob: canAcceptNow,
                        activeJobs: activeSummaries(),
                        networkEpoch: networkEpoch
                    ))
                } catch {
                    if Self.isExplicitDisabledError(error) {
                        handleExplicitDisabled(expectedKey: key)
                        return
                    }
                }
            }
            if canAcceptNow && isReconcileSynced && self.localNetwork != .denied,
               let liveNet = self.networkEpoch,
               !liveNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                autoApproveEligiblePendingJobs()
            }
        } else if recoveredLocalNet && canAcceptNow && isReconcileSynced {
            autoApproveEligiblePendingJobs()
        }
        emitSnapshot()
    }

    /// Step 1 + 2: Register mobile provider, atomically pull `GET /edge/jobs/pending`, load/switch partition
    /// `(fullNodeFingerprint, deviceId, pairingEpoch)`, reconcile active jobs (including post-restart `requestSent` -> `.unknown`),
    /// flush buffered results, and return durable cursor `S`.
    /// Disk load/save failures throw immediately WITHOUT overwriting state or sending `notice-ack` (#6727 ②, #6732 ②).
    @discardableResult
    public func registerAndReconcile() async throws -> Int {
        guard !invalidated else { throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated") }
        reconcileGen += 1
        let gen = reconcileGen
        reconciling = true
        defer { if reconcileGen == gen { reconciling = false } }

        let caps = EdgeMobileCapabilities.manifests(localNetwork: localNetwork)
        let regBody = EdgeRegisterBody(
            platform: "ios",
            capabilities: caps,
            canAcceptNewJob: gate.canAcceptNewJob,
            activeJobs: activeSummaries(),
            networkEpoch: networkEpoch,
            deviceInfo: deviceInfo
        )
        let provider: EdgeRegisteredProvider
        do {
            provider = try await api.edgeRegisterProvider(regBody)
            guard !invalidated, reconcileGen == gen else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "superseded by newer reconcile")
            }
        } catch {
            if Self.isExplicitDisabledError(error) {
                guard !invalidated, reconcileGen == gen else {
                    throw EdgeFailure(.edgeStaleEpoch, localDetail: "superseded by newer reconcile")
                }
                handleExplicitDisabled(expectedKey: nil)
                throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
            }
            throw error
        }

        // Verify per-node pairingEpoch binding BEFORE fetching `/pending`, persisting state, or sending `notice-ack` (#7191).
        // If the server rotated pairingEpoch, immediately fail closed, retire active state, and invalidate this runtime.
        if let verify = onVerifyPairingEpoch, !verify(provider.pairingEpoch) {
            retireObsoletePartition(invalidateInFlightReconcile: true)
            invalidated = true
            emitSnapshot()
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "pairing epoch rotated; node disabled")
        }

        // On cold start (`partitionKey == nil`), load disk state for `provider.pairingEpoch` BEFORE fetching `/pending`
        // so persisted pre-503 intents are included in `settledIntentsAtRequestStart` and cleaned on round 1 (#6880 ①).
        // If `/register` reveals a pairingEpoch rotation (P1 -> P2), IMMEDIATELY retire obsolete P1, cancel its workers,
        // and clear P1 connection/readiness BEFORE `/pending` even if `/pending` fails with 503 (#6971 ①②).
        // If a prior save failed (e.g. rejected intent write fault, #6943 ①), flush dirty in-memory state first once disk recovers.
        let provisionalKey = EdgePartitionKey(nodeFingerprint: nodeFingerprint, deviceId: deviceId, pairingEpoch: provider.pairingEpoch)
        if let oldKey = partitionKey, oldKey != provisionalKey {
            retireObsoletePartition()
        }
        if partitionKey == provisionalKey && dirtyStateNeedsPersist {
            guard !invalidated else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated before dirty save")
            }
            try store.save(state, for: provisionalKey)
            dirtyStateNeedsPersist = false
        }
        var preFetchState: EdgePartitionState
        if partitionKey == provisionalKey {
            preFetchState = state
        } else {
            preFetchState = try store.load(for: provisionalKey)
        }
        if let rejectedMap = inMemoryRejectedIntentsByPartition[provisionalKey] {
            for (jobId, rejIntent) in rejectedMap {
                if let cur = preFetchState.inflightLeaseRequests[jobId], !cur.rejectedByServer {
                    preFetchState.inflightLeaseRequests[jobId] = rejIntent
                }
            }
        }
        let settledIntentsAtRequestStart: [String: EdgeLeaseRequestIntent] = preFetchState.inflightLeaseRequests.filter { (jobId, _) in
            !inFlightSubmitJobIds.contains(jobId) && runningTasks[jobId] == nil
        }

        let pending: EdgePendingResponse
        do {
            pending = try await api.edgePendingJobs()
        } catch {
            if Self.isExplicitDisabledError(error), !invalidated, reconcileGen == gen {
                handleExplicitDisabled(expectedKey: partitionKey == provisionalKey ? provisionalKey : nil)
                throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
            }
            throw error
        }
        // Re-check invalidation & generation AFTER awaits so a retired runtime or older concurrent reconcile
        // NEVER overwrites a newer pairingEpoch or newer partition state (#6793 ②, #6837 ①)
        guard !invalidated, reconcileGen == gen else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated or superseded during reconcile")
        }
        // Register pairingEpoch and pending snapshot pairingEpoch MUST match (#6793 ②, #6997, #7248 ①).
        // Even on cold start (`partitionKey == nil`), `/register` already bound `provider.pairingEpoch`; observing a
        // different `pending.pairingEpoch` must invoke `onVerifyPairingEpoch` to reset allow-list & stop immediately.
        guard pending.pairingEpoch == provider.pairingEpoch else {
            if let verify = onVerifyPairingEpoch, !verify(pending.pairingEpoch) {
                retireObsoletePartition(invalidateInFlightReconcile: true)
                invalidated = true
                emitSnapshot()
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "pairing epoch rotated during pending reconcile")
            }
            if let active = partitionKey, active.pairingEpoch != pending.pairingEpoch {
                retireObsoletePartition(invalidateInFlightReconcile: true)
            }
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "register and pending pairingEpoch mismatch")
        }

        let key = EdgePartitionKey(nodeFingerprint: nodeFingerprint, deviceId: deviceId, pairingEpoch: pending.pairingEpoch)
        // Strict store.load: NEVER swallow read error and overwrite unreadable partition (#6732 ②)
        let baseState: EdgePartitionState
        if partitionKey == key {
            baseState = state
        } else {
            baseState = try store.load(for: key)
        }

        // Ignore any job whose pairingEpoch does not match the authoritative snapshot (#6793 ②)
        let matchingJobs = pending.jobs.filter { $0.pairingEpoch == pending.pairingEpoch }
        let effectiveRequiredGapCursor = max(baseState.requiredGapCursor, inMemoryGapRequiredCursorByPartition[key] ?? 0)
        let isAuthoritativeSnapshot = pending.cursor >= baseState.cursor
        let snapshotSatisfiesSync = isAuthoritativeSnapshot && pending.cursor >= effectiveRequiredGapCursor

        var nextState = baseState
        nextState.requiredGapCursor = snapshotSatisfiesSync ? 0 : effectiveRequiredGapCursor
        let liveById = Dictionary(uniqueKeysWithValues: matchingJobs.map { ($0.jobId, $0) })
        // Only replace `pendingJobs` when `/pending` snapshot satisfies BOTH durable cursor AND any partition gap cursor;
        // a stale or behind-gap snapshot MUST NOT wipe local state or unfreeze auto-approve (#6789 P0-3, #6793 ②, #7504 ②, #7506, #7507).
        if snapshotSatisfiesSync {
            nextState.pendingJobs = liveById
            nextState.cursor = pending.cursor
        } else if effectiveRequiredGapCursor == 0 && !gapPendingReconcile {
            for (jobId, job) in liveById {
                if nextState.pendingJobs[jobId] == nil && !nextState.completedJobIds.contains(jobId) {
                    nextState.pendingJobs[jobId] = job
                }
            }
        }
        for job in matchingJobs where job.cancelRequestedAt != nil || job.executionState == .canceled {
            nextState.canceledJobIds.insert(job.jobId)
            recordInMemoryCancel(job.jobId, for: key)
            if partitionKey == key {
                cancelAutoApproveTask(jobId: job.jobId)
                runningTasks[job.jobId]?.cancel()
            }
        }
        // Preserve in-memory cancellations & rejected intents strictly for THIS partition (never leak across pairingEpoch, #6796 ①, #6943 ①, #6944 ①)
        if let partCancels = inMemoryCanceledJobIdsByPartition[key] {
            nextState.canceledJobIds.formUnion(partCancels)
        }
        if let rejectedMap = inMemoryRejectedIntentsByPartition[key] {
            for (jobId, rejIntent) in rejectedMap {
                if let cur = nextState.inflightLeaseRequests[jobId], !cur.rejectedByServer {
                    nextState.inflightLeaseRequests[jobId] = rejIntent
                }
            }
        }
        // Prune expired local grants AND any stale/revoked local grant when a BRAND-NEW `pending_approval`
        // arrives for that scope (never pruning for pre-existing concurrent `pending_approval` cards, #6889, #6893, #6912).
        let now = nowMs()
        nextState.savedGrants.removeAll { $0.expiresAtMs <= now }
        for job in matchingJobs where job.executionState == .pendingApproval && job.cancelRequestedAt == nil && !nextState.completedJobIds.contains(job.jobId) {
            recordPendingApprovalArrival(job, into: &nextState, nowMs: now)
        }

        // Detect orphaned post-restart active jobs with no live worker (#6728 ③, #6735 B4, #6789 P0-2, #6837 ①)
        var orphanedUnknowns: [EdgeActiveJobRecord] = []
        var orphanedInterrupted: [EdgeActiveJobRecord] = []
        for (jobId, activeRec) in nextState.activeJobs where runningTasks[jobId] == nil {
            if let serverJob = liveById[jobId], !serverJob.executionState.isTerminal {
                if nextState.pendingResults[jobId] == nil {
                    let isMutating = serverJob.resolvedRisk == .mutating
                        || (serverJob.method != nil && serverJob.method != "GET" && serverJob.method != "HEAD")
                    if activeRec.mayHaveSideEffect || isMutating {
                        orphanedUnknowns.append(activeRec)
                    } else {
                        orphanedInterrupted.append(activeRec)
                    }
                    nextState.activeJobs.removeValue(forKey: jobId)
                }
            } else if isAuthoritativeSnapshot {
                nextState.activeJobs.removeValue(forKey: jobId)
            }
        }

        // Reconcile persisted pre-submit `/approval` & `/claim` intents where lease was issued on server
        // but reply was lost or local active save failed before execution started (#6793 ③, #6802, #6803, #6820, #6833).
        // Uses ONLY fixed server fields (`providerId`, `pairingEpoch`, `jobId`, `dispatchEpoch`, `execLeaseIssued`, `executionState`)
        // so Daemon restarts dropping optional `paramsDigest`/`risk`/`method` still reconcile cleanly!
        // Atomically transitions intent -> `pendingResults` in the SAME `store.save`; NEVER deletes an unissued intent on a stale snapshot!
        for (jobId, intent) in nextState.inflightLeaseRequests {
            if inFlightSubmitJobIds.contains(jobId) || runningTasks[jobId] != nil || nextState.activeJobs[jobId] != nil {
                continue
            }
            if nextState.pendingResults[jobId] != nil || nextState.completedJobIds.contains(jobId) {
                nextState.inflightLeaseRequests.removeValue(forKey: jobId)
                continue
            }
            guard let serverJob = liveById[jobId] else {
                if isAuthoritativeSnapshot, settledIntentsAtRequestStart[jobId] == intent {
                    nextState.inflightLeaseRequests.removeValue(forKey: jobId)
                }
                continue
            }
            if serverJob.executionState.isTerminal {
                nextState.inflightLeaseRequests.removeValue(forKey: jobId)
                continue
            }
            let leaseWasIssued = serverJob.providerId == intent.providerId
                && serverJob.pairingEpoch == intent.pairingEpoch
                && serverJob.dispatchEpoch == intent.expectedDispatchEpoch
                && serverJob.execLeaseIssued
                && (serverJob.executionState == .accepted || serverJob.executionState == .running || serverJob.executionState == .reconciling)
            if leaseWasIssued {
                // Lease was issued on Daemon before client crashed/lost reply, and execution never started -> atomically buffer `.interrupted` (never re-execute!)
                nextState.pendingResults[jobId] = EdgePendingResultRecord(
                    jobId: jobId,
                    dispatchEpoch: intent.expectedDispatchEpoch,
                    state: .interrupted,
                    result: nil,
                    errorCode: .edgeInternalError,
                    targetReachable: nil,
                    recordedAtMs: now
                )
                nextState.pendingJobs.removeValue(forKey: jobId)
                nextState.approvedSnapshots.removeValue(forKey: jobId)
                nextState.inflightLeaseRequests.removeValue(forKey: jobId)
            } else if isAuthoritativeSnapshot && !serverJob.execLeaseIssued && settledIntentsAtRequestStart[jobId] == intent {
                // Authoritative snapshot started AFTER this intent had settled confirms Daemon did NOT issue a lease: safe to clear and allow retry (#6853).
                // If a `/claim` was explicitly rejected by Daemon (409/403/410) with no lease issued, prune the revoked grant and stop auto-claim looping (#6918).
                nextState.inflightLeaseRequests.removeValue(forKey: jobId)
                if intent.kind == "claim" && intent.rejectedByServer && serverJob.executionState == .queued {
                    let effectiveGrantId = serverJob.grantId ?? intent.grantId
                    if let deadGrantId = effectiveGrantId, !deadGrantId.isEmpty {
                        nextState.savedGrants.removeAll { $0.grantId == deadGrantId }
                    }
                    nextState.approvedSnapshots.removeValue(forKey: jobId)
                    let rejKey = EdgePartitionState.claimRejectedKey(jobId: jobId, dispatchEpoch: serverJob.dispatchEpoch, grantId: serverJob.grantId)
                    nextState.claimRejectedJobIds.insert(rejKey)
                }
            }
        }

        // Convert orphaned post-write jobs into buffered `.unknown`, and pre-write orphaned jobs into `.interrupted` (never re-execute!)
        for rec in orphanedUnknowns {
            nextState.pendingResults[rec.jobId] = EdgePendingResultRecord(
                jobId: rec.jobId,
                dispatchEpoch: rec.dispatchEpoch,
                state: .unknown,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil,
                recordedAtMs: now
            )
            nextState.pendingJobs.removeValue(forKey: rec.jobId)
        }
        for rec in orphanedInterrupted {
            nextState.pendingResults[rec.jobId] = EdgePendingResultRecord(
                jobId: rec.jobId,
                dispatchEpoch: rec.dispatchEpoch,
                state: .interrupted,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil,
                recordedAtMs: now
            )
            nextState.pendingJobs.removeValue(forKey: rec.jobId)
        }

        // Re-check invalidation & generation immediately before touching disk (#6793 ②, #6837 ①, #7239)
        guard !invalidated, reconcileGen == gen else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated or superseded before save")
        }

        // Mandatory atomic disk commit BEFORE updating in-memory state, clearing gap flag, or sending any notice-ack (#6727 ②)
        let switchingPartition = (partitionKey != nil && partitionKey != key)
        try store.save(nextState, for: key)
        if var rejectedMap = inMemoryRejectedIntentsByPartition[key] {
            for jobId in Array(rejectedMap.keys) where nextState.inflightLeaseRequests[jobId] == nil {
                rejectedMap.removeValue(forKey: jobId)
            }
            if rejectedMap.isEmpty {
                inMemoryRejectedIntentsByPartition.removeValue(forKey: key)
            } else {
                inMemoryRejectedIntentsByPartition[key] = rejectedMap
            }
        }
        if switchingPartition {
            // PairingEpoch rotated (P1 -> P2): cancel all old-partition workers & auto-probes so P1 never leaks into P2 (#6888 ①, #7393)
            for t in runningTasks.values { t.cancel() }
            runningTasks.removeAll()
            runningNetworkJobIds.removeAll()
            runningTcpBatchJobIds.removeAll()
            autoApprovedJobIds.removeAll()
            sentJobIds.removeAll()
            cancelAllAutoApproveTasks(clearAttempted: true)
        }
        partitionKey = key
        registeredProviderId = provider.providerId
        state = nextState
        disabledByMac = false
        dirtyStateNeedsPersist = false

        // Stale or behind-gap snapshot: preserve pending state and partition gap cursor, keep sync frozen, do NOT auto-approve (#7504 ②, #7506, #7507).
        guard snapshotSatisfiesSync else {
            if effectiveRequiredGapCursor > 0 {
                gapPendingReconcile = true
            }
            emitSnapshot()
            return state.cursor
        }

        inMemoryGapRequiredCursorByPartition.removeValue(forKey: key)
        gapPendingReconcile = false
        committedReconcileGen = gen

        // Notice-ack ONLY AFTER disk commit succeeded and ONLY for jobs matching snapshot pairingEpoch (receipt only, never grants execution)
        for job in matchingJobs where job.executionState == .pendingApproval && job.deliveryState == .pending && job.cancelRequestedAt == nil && !isCanceled(job.jobId) {
            guard !invalidated, partitionKey == key, !disabledByMac else { break }
            do {
                _ = try await api.edgeNoticeAck(jobId: job.jobId)
            } catch {
                if Self.isExplicitDisabledError(error) {
                    handleExplicitDisabled(expectedKey: key)
                    break
                }
            }
        }

        // Flush buffered terminal results (including newly created post-restart `.unknown` / `.interrupted` reports)
        await flushPendingResults()
        guard !invalidated, partitionKey == key, !disabledByMac, reconcileGen == gen else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition retired during flush")
        }

        // If gate allows, claim queued jobs matching an existing local approval OR valid persisted grant (#6732 ①),
        // then clear `reconciling` and auto-approve eligible no-credential pending jobs (#7393, #7422 ②).
        if gate.canAcceptNewJob {
            await claimEligibleQueuedJobs()
        }
        guard !invalidated, partitionKey == key, !disabledByMac, reconcileGen == gen else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition retired during claim")
        }
        if reconcileGen == gen {
            reconciling = false
        }
        if canAcceptNow && isReconcileSynced {
            autoApproveEligiblePendingJobs()
        }

        emitSnapshot()
        return state.cursor
    }

    private func isAutoApproveEligible(_ job: EdgePendingJob, key: EdgePartitionKey) -> Bool {
        guard autoApproveNoCredential, canAcceptNow, isReconcileSynced else { return false }
        guard job.executionState == .pendingApproval,
              job.cancelRequestedAt == nil,
              job.pairingEpoch == key.pairingEpoch,
              !state.completedJobIds.contains(job.jobId),
              !isCanceled(job.jobId),
              state.activeJobs[job.jobId] == nil,
              state.pendingResults[job.jobId] == nil,
              state.inflightLeaseRequests[job.jobId] == nil,
              !inFlightSubmitJobIds.contains(job.jobId),
              runningTasks[job.jobId] == nil,
              !autoApprovingJobIds.contains(job.jobId),
              autoApproveTasks[job.jobId] == nil else {
            return false
        }
        if job.deadlineAt > 0 && nowMs() >= job.deadlineAt {
            return false
        }
        // HARD SECURITY RULE (#7393): credentialed requests MUST NEVER auto-approve.
        guard job.resolvedCredentialRef == "none",
              job.resolvedCredentialVersion != "pending_device" else {
            return false
        }
        if EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: job.targetOrigin) {
            guard localNetwork != .denied,
                  let net = networkEpoch,
                  !net.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
        }
        let attemptKey = Self.autoApproveKey(pairingEpoch: key.pairingEpoch, jobId: job.jobId, dispatchEpoch: job.dispatchEpoch)
        return autoApprovalAttempts[attemptKey] == nil
    }

    private func autoApproveEligiblePendingJobs() {
        guard autoApproveNoCredential, canAcceptNow, isReconcileSynced, let key = partitionKey else { return }
        let candidates = state.pendingJobs.values
            .filter { isAutoApproveEligible($0, key: key) }
            .sorted { $0.createdAt < $1.createdAt }
        for job in candidates {
            guard canAcceptNow, isReconcileSynced, partitionKey == key else { return }
            let attemptKey = Self.autoApproveKey(pairingEpoch: key.pairingEpoch, jobId: job.jobId, dispatchEpoch: job.dispatchEpoch)
            let token = UUID()
            let expectedNet = networkEpoch
            let expectedNetRevEpoch = networkRevocationEpoch
            let expectedGateEpoch = gateEpoch
            let expectedReconcileGen = reconcileGen
            // Reserve attempt with `token` synchronously BEFORE spawning so concurrent triggers never double-submit,
            // and cancellation releases ONLY `.active(token)` without allowing late probes to clobber newer attempts (#7393, #7436).
            autoApprovalAttempts[attemptKey] = .active(token)
            autoApprovingJobIds.insert(job.jobId)
            autoApproveTokens[job.jobId] = token
            autoApproveAttemptKeysByJob[job.jobId] = attemptKey
            if EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: job.targetOrigin) {
                autoApproveNetworkJobIds.insert(job.jobId)
            }
            let jobId = job.jobId
            let task = Task { [weak self] in
                guard let self else { return }
                let shouldResweep = await self.runAutoApprove(
                    job: job,
                    expectedKey: key,
                    expectedNetworkEpoch: expectedNet,
                    expectedNetworkRevocationEpoch: expectedNetRevEpoch,
                    expectedGateEpoch: expectedGateEpoch,
                    expectedReconcileGen: expectedReconcileGen,
                    attemptKey: attemptKey,
                    token: token
                )
                await self.finishAutoApprove(jobId: jobId, token: token, resweepAfterReconcile: shouldResweep)
            }
            autoApproveTasks[job.jobId] = task
        }
    }

    private func finishAutoApprove(jobId: String, token: UUID, resweepAfterReconcile: Bool) {
        guard autoApproveTokens[jobId] == token else { return }
        autoApproveTokens.removeValue(forKey: jobId)
        autoApproveAttemptKeysByJob.removeValue(forKey: jobId)
        autoApproveTasks.removeValue(forKey: jobId)
        autoApprovingJobIds.remove(jobId)
        autoApproveNetworkJobIds.remove(jobId)
        // If this uncommitted probe was superseded by a newer committed reconcile that ALREADY finished, resweep once (#7474 ②, #7476, #7504 ①).
        if resweepAfterReconcile && canAcceptNow && isReconcileSynced {
            autoApproveEligiblePendingJobs()
        }
    }

    private func probeTargetIdentity(origin: String, allowApprovedPrivate: Bool, timeoutSec: Double) async throws -> String? {
        if let prober = targetIdentityProber {
            return try await prober(origin, allowApprovedPrivate, timeoutSec)
        }
        let snap = pathProvider?()
        let policy = EdgeSSRFPolicy(
            forbiddenPorts: forbiddenPorts,
            allowApprovedPrivate: allowApprovedPrivate,
            allowHttp: false
        )
        let diag = try await EdgeFieldClient().diagnose(
            origin: origin,
            policy: policy,
            wifi: snap?.wifi,
            hotspot: snap?.hotspot,
            enforceExplicitLanPresence: snap != nil,
            vpnLockdown: snap?.isVpnLockdown ?? false,
            isVpnOnlyUpstream: snap?.isVpnOnlyUpstream ?? false,
            hasVerifiedNonVpnUpstream: snap?.hasVerifiedNonVpnUpstream ?? true,
            timeoutSec: timeoutSec
        )
        return diag.tlsIdentity
    }

    private func runAutoApprove(
        job: EdgePendingJob,
        expectedKey: EdgePartitionKey,
        expectedNetworkEpoch: String?,
        expectedNetworkRevocationEpoch: Int,
        expectedGateEpoch: Int,
        expectedReconcileGen: Int,
        attemptKey: String,
        token: UUID
    ) async -> Bool {
        func recycleOwnedPreemption() {
            // ONLY release if this exact `token` still owns `.active(token)` — a late retired probe NEVER deletes a newer attempt (#7436).
            if autoApprovalAttempts[attemptKey] == .active(token) {
                autoApprovalAttempts.removeValue(forKey: attemptKey)
            }
        }

        func commitOwnedAttempt() {
            if autoApprovalAttempts[attemptKey] == .active(token) {
                autoApprovalAttempts[attemptKey] = .committed
            }
        }

        let needsNetwork = EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: job.targetOrigin)

        // Pre-probe entry guard: if preempted before starting (lock/background/network switch/reconcile/cancel),
        // release owned reservation so unlocking/reconnecting does not orphan the job (#7435, #7436, #7504 ①, #7864, #7881).
        guard !Task.isCancelled,
              canAcceptNow,
              isReconcileSynced,
              reconcileGen == expectedReconcileGen,
              gateEpoch == expectedGateEpoch,
              autoApproveTokens[job.jobId] == token,
              partitionKey == expectedKey,
              !isCanceled(job.jobId),
              (!needsNetwork || (networkEpoch == expectedNetworkEpoch && networkRevocationEpoch == expectedNetworkRevocationEpoch)) else {
            let needsResweep = !Task.isCancelled && canAcceptNow && isReconcileSynced
                && reconcileGen != expectedReconcileGen
                && gateEpoch == expectedGateEpoch
                && autoApproveTokens[job.jobId] == token
                && partitionKey == expectedKey
                && (!needsNetwork || (networkEpoch == expectedNetworkEpoch && networkRevocationEpoch == expectedNetworkRevocationEpoch))
                && !isCanceled(job.jobId)
            recycleOwnedPreemption()
            return needsResweep
        }

        var resolvedIdentity = job.targetIdentity
        if let origin = job.targetOrigin,
           origin.lowercased().hasPrefix("https://"),
           resolvedIdentity?.lowercased().hasPrefix("tls_sha256:") != true {
            let cacheKey: AutoProbedIdentityKey? = expectedNetworkEpoch.map {
                AutoProbedIdentityKey(
                    partitionKey: expectedKey,
                    networkEpoch: $0,
                    jobId: job.jobId,
                    dispatchEpoch: job.dispatchEpoch,
                    origin: origin
                )
            }
            if let cacheKey, let cached = autoProbedIdentities[cacheKey], nowMs() < cached.expiresAtMs {
                resolvedIdentity = cached.identity
            } else {
                if let cacheKey {
                    autoProbedIdentities.removeValue(forKey: cacheKey)
                }
                // Exact remaining deadline budget — NEVER inflate `< 1s` to `1s`, and abort if already expired (#7422 ③).
                let remSec: Double
                if job.deadlineAt > 0 {
                    let remMs = job.deadlineAt - nowMs()
                    guard remMs > 0 else {
                        commitOwnedAttempt()
                        return false
                    }
                    remSec = min(10.0, Double(remMs) / 1000.0)
                } else {
                    remSec = 10.0
                }
                do {
                    resolvedIdentity = try await probeTargetIdentity(
                        origin: origin,
                        allowApprovedPrivate: true,
                        timeoutSec: remSec
                    )
                } catch is CancellationError {
                    recycleOwnedPreemption()
                    return false
                } catch let err as EdgeFailure where err.localNetworkPolicyDenied {
                    // Only mark current network denied if probe still matches live non-cancelled token, networkEpoch, revocation epoch, partition, and gate (#7423 ①, #7881).
                    if !Task.isCancelled,
                       canAcceptNow,
                       gateEpoch == expectedGateEpoch,
                       autoApproveTokens[job.jobId] == token,
                       partitionKey == expectedKey,
                       networkEpoch == expectedNetworkEpoch,
                       networkRevocationEpoch == expectedNetworkRevocationEpoch {
                        if autoApprovalAttempts[attemptKey] == .active(token) {
                            autoApprovalAttempts[attemptKey] = .localNetDenied
                        }
                        networkRevocationEpoch += 1
                        localNetwork = .denied
                        onLocalNetworkPolicyDenied?()
                        emitSnapshot()
                    } else {
                        recycleOwnedPreemption()
                    }
                    return false
                } catch {
                    // If preempted during probe (e.g. non-cancellable stub after network switch/lock/reconcile/cancel), release owned reservation
                    // and NEVER auto-deny. Otherwise commit and immediately fast-fail the pending job on Daemon with its fixed wire errorCode (#7436, #7589).
                    if Task.isCancelled || !canAcceptNow || gateEpoch != expectedGateEpoch
                        || autoApproveTokens[job.jobId] != token || networkEpoch != expectedNetworkEpoch
                        || networkRevocationEpoch != expectedNetworkRevocationEpoch
                        || partitionKey != expectedKey || isCanceled(job.jobId)
                        || !isReconcileSynced || reconcileGen != expectedReconcileGen {
                        let needsResweep = !Task.isCancelled && canAcceptNow && isReconcileSynced
                            && reconcileGen != expectedReconcileGen
                            && gateEpoch == expectedGateEpoch
                            && autoApproveTokens[job.jobId] == token
                            && partitionKey == expectedKey
                            && networkEpoch == expectedNetworkEpoch
                            && networkRevocationEpoch == expectedNetworkRevocationEpoch
                            && !isCanceled(job.jobId)
                        recycleOwnedPreemption()
                        return needsResweep
                    }
                    commitOwnedAttempt()
                    let wireCode: String
                    if let edgeErr = error as? EdgeFailure {
                        wireCode = edgeErr.code.rawValue
                    } else {
                        wireCode = EdgeErrorCode.edgeDenied.rawValue
                    }
                    await reportPermanentAutoPreProbeFailure(
                        job: job,
                        expectedKey: expectedKey,
                        expectedNetworkEpoch: expectedNetworkEpoch,
                        expectedGateEpoch: expectedGateEpoch,
                        expectedReconcileGen: expectedReconcileGen,
                        token: token,
                        wireErrorCode: wireCode
                    )
                    return false
                }

                // Cache verified TLS identity strictly for this `(partitionKey, networkEpoch, jobId, dispatchEpoch, origin)`
                // with short TTL so ONLY same-job re-entry after an overlapping reconcile reuses it (#7422 ②, #7474 ③, #7476).
                if !Task.isCancelled,
                   !invalidated,
                   !disabledByMac,
                   gateEpoch == expectedGateEpoch,
                   autoApproveTokens[job.jobId] == token,
                   partitionKey == expectedKey,
                   networkEpoch == expectedNetworkEpoch,
                   networkRevocationEpoch == expectedNetworkRevocationEpoch,
                   !isCanceled(job.jobId),
                   localNetwork != .denied,
                   let cacheKey,
                   let id = resolvedIdentity, id.lowercased().hasPrefix("tls_sha256:") {
                    let ttlExp = nowMs() + Self.autoProbeCacheTtlMs
                    let boundedExp = job.deadlineAt > 0 ? min(ttlExp, job.deadlineAt) : ttlExp
                    if boundedExp > nowMs() {
                        autoProbedIdentities[cacheKey] = AutoProbedIdentityEntry(identity: id, expiresAtMs: boundedExp)
                    }
                }
            }

            // If preempted before `/approval` (reconcile/lock/background/network switch/cancel), release owned reservation (#7422 ②, #7423 ②, #7435, #7436, #7474 ②, #7504 ①, #7881).
            if Task.isCancelled || !canAcceptNow || !isReconcileSynced || reconcileGen != expectedReconcileGen
                || gateEpoch != expectedGateEpoch || autoApproveTokens[job.jobId] != token
                || networkEpoch != expectedNetworkEpoch || networkRevocationEpoch != expectedNetworkRevocationEpoch {
                let needsResweep = !Task.isCancelled && canAcceptNow && isReconcileSynced
                    && reconcileGen != expectedReconcileGen
                    && gateEpoch == expectedGateEpoch
                    && autoApproveTokens[job.jobId] == token
                    && partitionKey == expectedKey
                    && networkEpoch == expectedNetworkEpoch
                    && networkRevocationEpoch == expectedNetworkRevocationEpoch
                    && !isCanceled(job.jobId)
                recycleOwnedPreemption()
                return needsResweep
            }

            // Re-verify ALL job preconditions AFTER async TLS probe before calling `/approval` (#7393, #7422 ①②).
            guard localNetwork != .denied,
                  !isCanceled(job.jobId),
                  let liveJob = state.pendingJobs[job.jobId],
                  liveJob.executionState == .pendingApproval,
                  liveJob.pairingEpoch == expectedKey.pairingEpoch,
                  liveJob.dispatchEpoch == job.dispatchEpoch,
                  liveJob.cancelRequestedAt == nil,
                  liveJob.resolvedCredentialRef == "none",
                  liveJob.resolvedCredentialVersion != "pending_device",
                  (liveJob.deadlineAt <= 0 || nowMs() < liveJob.deadlineAt) else {
                commitOwnedAttempt()
                return false
            }
            guard let id = resolvedIdentity, id.lowercased().hasPrefix("tls_sha256:") else {
                commitOwnedAttempt()
                await reportPermanentAutoPreProbeFailure(
                    job: liveJob,
                    expectedKey: expectedKey,
                    expectedNetworkEpoch: expectedNetworkEpoch,
                    expectedGateEpoch: expectedGateEpoch,
                    expectedReconcileGen: expectedReconcileGen,
                    token: token,
                    wireErrorCode: EdgeErrorCode.edgeDenied.rawValue
                )
                return false
            }
        }

        if Task.isCancelled || !canAcceptNow || !isReconcileSynced || reconcileGen != expectedReconcileGen
            || gateEpoch != expectedGateEpoch || autoApproveTokens[job.jobId] != token
            || (needsNetwork && (networkEpoch != expectedNetworkEpoch || networkRevocationEpoch != expectedNetworkRevocationEpoch)) {
            let needsResweep = !Task.isCancelled && canAcceptNow && isReconcileSynced
                && reconcileGen != expectedReconcileGen
                && gateEpoch == expectedGateEpoch
                && autoApproveTokens[job.jobId] == token
                && partitionKey == expectedKey
                && (!needsNetwork || (networkEpoch == expectedNetworkEpoch && networkRevocationEpoch == expectedNetworkRevocationEpoch))
                && !isCanceled(job.jobId)
            recycleOwnedPreemption()
            return needsResweep
        }

        guard partitionKey == expectedKey,
              !isCanceled(job.jobId),
              (!needsNetwork || (localNetwork != .denied && !(networkEpoch?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))),
              let liveJob = state.pendingJobs[job.jobId],
              liveJob.executionState == .pendingApproval,
              liveJob.pairingEpoch == expectedKey.pairingEpoch,
              liveJob.dispatchEpoch == job.dispatchEpoch,
              liveJob.cancelRequestedAt == nil,
              liveJob.resolvedCredentialRef == "none",
              liveJob.resolvedCredentialVersion != "pending_device",
              (liveJob.deadlineAt <= 0 || nowMs() < liveJob.deadlineAt) else {
            commitOwnedAttempt()
            return false
        }

        do {
            // `autoAttemptToCommit` transitions `.active(token)` -> `.committed` ONLY AFTER `commit(preSubmitState)` succeeds
            // and immediately BEFORE `POST /approval` (#7474 ①). If disk write fails before any POST, `.active(token)` is released cleanly.
            _ = try await approve(
                jobId: job.jobId,
                grantTtlSec: nil,
                targetIdentity: resolvedIdentity,
                credentialVersion: nil,
                allowApprovedPrivate: true,
                expectedGateEpoch: expectedGateEpoch,
                expectedNetworkRevocationEpoch: needsNetwork ? expectedNetworkRevocationEpoch : nil,
                isAutoApproved: true,
                autoAttemptToCommit: (key: attemptKey, token: token)
            )
        } catch {
            // If `approve()` threw BEFORE `commit(preSubmitState)` succeeded (0 POSTs sent), release `.active(token)` so recovery works after disk fault (#7474 ①).
            // Once committed before POST, `.committed` stays set (never replays `/approval`).
            recycleOwnedPreemption()
        }
        return false
    }

    /// Best-effort immediate termination of a no-credential `https://` job whose pre-probe permanently failed (#7589).
    /// Sends `POST /edge/jobs/:id/approval` with `decision: "deny"` and a fixed wire `errorCode` so `edge_invoke` fails fast
    /// instead of waiting for lease/job timeout. Never retries on error and strictly guards against preemption/partition switches.
    private func reportPermanentAutoPreProbeFailure(
        job: EdgePendingJob,
        expectedKey: EdgePartitionKey,
        expectedNetworkEpoch: String?,
        expectedGateEpoch: Int,
        expectedReconcileGen: Int,
        token: UUID,
        wireErrorCode: String
    ) async {
        guard !Task.isCancelled,
              canAcceptNow,
              isReconcileSynced,
              reconcileGen == expectedReconcileGen,
              gateEpoch == expectedGateEpoch,
              autoApproveTokens[job.jobId] == token,
              partitionKey == expectedKey,
              networkEpoch == expectedNetworkEpoch,
              localNetwork != .denied,
              !isCanceled(job.jobId),
              !state.completedJobIds.contains(job.jobId),
              state.activeJobs[job.jobId] == nil,
              state.pendingResults[job.jobId] == nil,
              state.inflightLeaseRequests[job.jobId] == nil,
              !inFlightSubmitJobIds.contains(job.jobId),
              runningTasks[job.jobId] == nil,
              let liveJob = state.pendingJobs[job.jobId],
              liveJob.executionState == .pendingApproval,
              liveJob.pairingEpoch == expectedKey.pairingEpoch,
              liveJob.dispatchEpoch == job.dispatchEpoch,
              liveJob.cancelRequestedAt == nil,
              liveJob.resolvedCredentialRef == "none",
              liveJob.resolvedCredentialVersion != "pending_device" else {
            return
        }

        inFlightSubmitJobIds.insert(job.jobId)
        defer { inFlightSubmitJobIds.remove(job.jobId) }

        var shouldClearLocal = false
        do {
            let reply = try await api.edgeSubmitApproval(
                jobId: job.jobId,
                body: EdgeApprovalBody(decision: "deny", errorCode: wireErrorCode)
            )
            // Validate deny reply envelope before clearing local pending job (#7630, #7631).
            shouldClearLocal = reply.ok
                && reply.jobId == job.jobId
                && reply.dispatchEpoch == job.dispatchEpoch
                && reply.lease == nil
                && (reply.executionState == .failed || reply.executionState == .denied)
        } catch {
            guard !invalidated, partitionKey == expectedKey else { return }
            if Self.isExplicitDisabledError(error) {
                handleExplicitDisabled(expectedKey: expectedKey)
                return
            }
            if case APIError.http(let status, _) = error, status == 409 {
                shouldClearLocal = true
            }
        }

        guard shouldClearLocal, !invalidated, partitionKey == expectedKey else { return }
        var nextState = state
        // Late 200/409 deny cleanup MUST verify partition, pendingApproval state, pairingEpoch, dispatchEpoch,
        // and no active/in-flight lease so a delayed response never clears a newer card (#7594).
        guard let current = nextState.pendingJobs[job.jobId],
              current.executionState == .pendingApproval,
              current.pairingEpoch == expectedKey.pairingEpoch,
              current.dispatchEpoch == job.dispatchEpoch,
              nextState.activeJobs[job.jobId] == nil,
              nextState.inflightLeaseRequests[job.jobId] == nil,
              runningTasks[job.jobId] == nil else {
            return
        }
        nextState.pendingJobs.removeValue(forKey: job.jobId)
        nextState.approvedSnapshots.removeValue(forKey: job.jobId)
        if (try? commit(nextState)) == nil {
            state = nextState
            dirtyStateNeedsPersist = true
        }
        emitSnapshot()
        let code = EdgeErrorCode(rawValue: wireErrorCode)
        // Unverified pre-probe rejections always fall back to the fixed allowlisted short capability label (#8477 ①).
        onJobActivity?(EdgeJobActivityEvent(
            jobId: job.jobId,
            capabilityId: current.capabilityId,
            phase: EdgeJobActivityEvent.classifyError(code),
            durationMs: nil,
            reasonCode: code,
            timestampMs: nowMs(),
            isPreProbeRejection: true,
            commandSummary: EdgeJobActivityEvent.defaultCommandSummary(for: current.capabilityId)
        ))
    }

    private func claimEligibleQueuedJobs() async {
        guard canAcceptNow else { return }
        let candidates = state.pendingJobs.values
            .filter { $0.executionState == .queued && $0.cancelRequestedAt == nil }
            .sorted { $0.createdAt < $1.createdAt }
        for job in candidates {
            guard canAcceptNow else { return }
            let rejKey = EdgePartitionState.claimRejectedKey(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch, grantId: job.grantId)
            if runningTasks[job.jobId] == nil
                && !state.completedJobIds.contains(job.jobId)
                && !state.claimRejectedJobIds.contains(rejKey)
                && !isCanceled(job.jobId)
                && state.pendingResults[job.jobId] == nil
                && state.inflightLeaseRequests[job.jobId] == nil
                && !inFlightSubmitJobIds.contains(job.jobId) {
                if (try? ensureLocalApprovalForQueued(job: job)) != nil {
                    _ = try? await claimAndRunQueued(job: job)
                }
            }
        }
    }

    /// Runs the reverse-SSE stream loop starting strictly from `after = S` until cancelled or disconnected.
    public func runStreamOnce() async throws {
        let cursor = try await registerAndReconcile()
        guard !invalidated, !disabledByMac, let streamKey = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime retired before opening stream")
        }
        let chunks: AsyncThrowingStream<Data, Error>
        do {
            (_, chunks) = try await api.edgeStream(after: cursor)
        } catch {
            if Self.isExplicitDisabledError(error) {
                handleExplicitDisabled(expectedKey: streamKey)
                throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
            }
            throw error
        }
        var parser = SSEParser()
        do {
            for try await chunk in chunks {
                let events = parser.feed(chunk)
                for ev in events {
                    await handleSSEMessage(ev)
                    if invalidated {
                        throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated")
                    }
                    if disabledByMac {
                        throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled by Mac event")
                    }
                }
            }
        } catch {
            markDisconnected()
            throw error
        }
        markDisconnected()
    }

    /// Process a single completely parsed SSE message.
    public func handleSSEMessage(_ message: SSEMessage) async {
        guard !invalidated else { return }
        let data = Data(message.data.utf8)
        switch message.event {
        case "heartbeat":
            guard let hb = try? JSONDecoder().decode(EdgeHeartbeatEvent.self, from: data) else { return }
            guard let key = partitionKey,
                  hb.deviceId == deviceId,
                  hb.pairingEpoch == key.pairingEpoch else {
                // Reject heartbeat targeting another device or stale pairingEpoch (#6727 ④)
                return
            }
            let expectedConn = hb.connectionEpoch
            connectionEpoch = expectedConn
            do {
                let reply = try await api.edgeHeartbeat(EdgeHeartbeatBody(
                    pairingEpoch: hb.pairingEpoch,
                    connectionEpoch: expectedConn,
                    canAcceptNewJob: canAcceptNow,
                    activeJobs: activeSummaries(),
                    networkEpoch: networkEpoch
                ))
                guard !invalidated, partitionKey == key, connectionEpoch == expectedConn, !disabledByMac else { return }
                if reply.ok {
                    let hasUnresolvedIntents = state.inflightLeaseRequests.keys.contains { !inFlightSubmitJobIds.contains($0) }
                    if gapPendingReconcile || (!isReconcileSynced && !reconciling) || (hasUnresolvedIntents && !reconciling) {
                        // Repair gap, retry failed/stale sync, OR reconcile lost-lease intents BEFORE advertising ready (#6793 ②, #6833, #7504)
                        _ = try? await registerAndReconcile()
                    }
                    guard !invalidated, partitionKey == key, connectionEpoch == expectedConn, !disabledByMac else { return }
                    if !gapPendingReconcile {
                        backhaulReady = .ready
                        lastHeartbeatAckedAtMs = nowMs()
                        // Healthy heartbeats retry buffered terminal results after transient 503 (#6732 ②)
                        if !state.pendingResults.isEmpty {
                            await flushPendingResults()
                        }
                        if canAcceptNow && isReconcileSynced {
                            await claimEligibleQueuedJobs()
                            autoApproveEligiblePendingJobs()
                        }
                    } else {
                        backhaulReady = .unknown
                        lastHeartbeatAckedAtMs = nil
                    }
                } else {
                    backhaulReady = .unknown
                    lastHeartbeatAckedAtMs = nil
                }
            } catch {
                guard !invalidated, partitionKey == key else { return }
                if Self.isExplicitDisabledError(error) {
                    handleExplicitDisabled(expectedKey: key)
                    return
                }
                backhaulReady = .unknown
                lastHeartbeatAckedAtMs = nil
            }
            emitSnapshot()

        case "gap":
            guard let gap = try? JSONDecoder().decode(EdgeGapEvent.self, from: data) else { return }
            guard let key = partitionKey, gap.pairingEpoch == key.pairingEpoch else { return }
            backhaulReady = .unknown
            lastHeartbeatAckedAtMs = nil
            // Stop consuming sequenced SSE events and persist highest required gap cursor for this partition (#6728 ②, #6732 ②, #7504 ②, #7506, #7507)
            gapPendingReconcile = true
            recordRequiredGapCursor(gap.cursor, for: key)
            emitSnapshot()
            _ = try? await registerAndReconcile()

        case "tunnel_open_requested", "tunnel_closed", "tunnel_canceled", "tunnel_expired":
            // Strictly in-memory reverse jump-host tunnel events (Edge v1b): NEVER persisted to EdgePartitionStore!
            guard !invalidated, !disabledByMac, !gapPendingReconcile, let key = partitionKey else { return }
            if let env = try? JSONDecoder().decode(EdgeEventEnvelope.self, from: data) {
                // Sequenced envelope: NEVER fall through to unsequenced forwarding on replay (`seq <= cursor`) or mismatch (#7939 I2)
                guard env.deviceId == deviceId,
                      env.pairingEpoch == key.pairingEpoch,
                      env.seq > state.cursor else {
                    return
                }
                await applySequencedEvent(env)
                return
            }
            // Direct unsequenced SSE tunnel event: strictly require matching non-empty `pairingEpoch` and reject any `seq` field (#7939 I2)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if obj["seq"] != nil { return }
                if let evDev = obj["deviceId"] as? String, evDev != deviceId { return }
                guard let evPair = obj["pairingEpoch"] as? String,
                      !evPair.isEmpty,
                      evPair == key.pairingEpoch else {
                    return
                }
                onTunnelEvent?(message.event, data, key.pairingEpoch)
            }

        default:
            // All sequenced events (including `device_disabled`/`provider_disabled`/`revoked`) MUST pass full envelope
            // deviceId, pairingEpoch, and `seq > cursor` validation (#6728 ②, #6971 ③).
            guard !gapPendingReconcile else {
                // Gap reconciliation has not succeeded yet: refuse to advance cursor or accept events (#6732 ②)
                return
            }
            guard let env = try? JSONDecoder().decode(EdgeEventEnvelope.self, from: data) else { return }
            guard let key = partitionKey,
                  env.deviceId == deviceId,
                  env.pairingEpoch == key.pairingEpoch else {
                // Reject events belonging to another device or pairingEpoch (#6728 ②)
                return
            }
            // Reject stale/replayed event sequences <= durable cursor (#6728 ②)
            guard env.seq > state.cursor else { return }
            await applySequencedEvent(env)
        }
    }

    private func applySequencedEvent(_ env: EdgeEventEnvelope) async {
        switch env.eventType {
        case "job_pending_approval", "job_queued":
            if let job = decodePendingJob(from: env.payload) {
                guard job.pairingEpoch == partitionKey?.pairingEpoch else { return }
                var nextState = state
                nextState.pendingJobs[job.jobId] = job
                if job.executionState == .pendingApproval && job.cancelRequestedAt == nil && !nextState.completedJobIds.contains(job.jobId) {
                    // Only a BRAND-NEW `pending_approval` proves a prior grant was revoked; pre-existing cards preserve valid grants (#6889, #6893, #6912)
                    recordPendingApprovalArrival(job, into: &nextState, nowMs: nowMs())
                }
                if job.cancelRequestedAt != nil {
                    nextState.canceledJobIds.insert(job.jobId)
                    recordInMemoryCancel(job.jobId, for: partitionKey)
                }
                nextState.cursor = env.seq
                // Atomic disk write MUST succeed BEFORE advancing cursor or sending notice-ack (#6727 ②, #6732 ②, #6796 ①)
                do {
                    try commit(nextState)
                } catch {
                    gapPendingReconcile = true
                    recordRequiredGapCursor(env.seq, for: partitionKey)
                    return
                }
                if job.executionState == .pendingApproval && job.cancelRequestedAt == nil && !isCanceled(job.jobId) {
                    let ackKey = partitionKey
                    do {
                        _ = try await api.edgeNoticeAck(jobId: job.jobId)
                    } catch {
                        if Self.isExplicitDisabledError(error) {
                            handleExplicitDisabled(expectedKey: ackKey)
                        }
                    }
                    if canAcceptNow && isReconcileSynced && partitionKey == ackKey {
                        autoApproveEligiblePendingJobs()
                    }
                } else if job.executionState == .queued, canAcceptNow, isReconcileSynced,
                          runningTasks[job.jobId] == nil,
                          !state.completedJobIds.contains(job.jobId),
                          !state.claimRejectedJobIds.contains(EdgePartitionState.claimRejectedKey(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch, grantId: job.grantId)),
                          !isCanceled(job.jobId) {
                    if (try? ensureLocalApprovalForQueued(job: job)) != nil {
                        _ = try? await claimAndRunQueued(job: job)
                    }
                }
            } else {
                gapPendingReconcile = true
                recordRequiredGapCursor(env.seq, for: partitionKey)
                _ = try? await registerAndReconcile()
            }

        case "job_cancel_requested", "job_canceled", "job_expired", "job_terminal":
            if let jobId = env.jobId {
                cancelAutoApproveTask(jobId: jobId)
                let isCancelEvent = env.eventType == "job_cancel_requested" || env.eventType == "job_canceled"
                // Record cancellation in memory & cancel in-flight task BEFORE disk write so disk fault NEVER allows execution (#6796 ①)
                if isCancelEvent {
                    recordInMemoryCancel(jobId, for: partitionKey)
                    runningTasks[jobId]?.cancel()
                }
                var nextState = state
                nextState.pendingJobs.removeValue(forKey: jobId)
                if isCancelEvent {
                    nextState.canceledJobIds.insert(jobId)
                }
                nextState.cursor = env.seq
                do {
                    try commit(nextState)
                } catch {
                    // Freeze sequenced stream until full reconcile succeeds so later seq cannot skip past this event (#6796 ①)
                    gapPendingReconcile = true
                    recordRequiredGapCursor(env.seq, for: partitionKey)
                    return
                }
            }

        case "tunnel_open_requested", "tunnel_closed", "tunnel_canceled", "tunnel_expired":
            var nextState = state
            nextState.cursor = env.seq
            _ = try? commit(nextState)
            if let payloadData = try? JSONEncoder().encode(env.payload),
               let curPair = partitionKey?.pairingEpoch {
                onTunnelEvent?(env.eventType, payloadData, curPair)
            }

        case "device_disabled", "provider_disabled", "revoked", "device_revoked":
            var nextState = state
            nextState.cursor = env.seq
            _ = try? commit(nextState)
            applyDisabledByMac()

        default:
            var nextState = state
            nextState.cursor = env.seq
            _ = try? commit(nextState)
        }
        emitSnapshot()
    }

    /// Foreground user approval for a pending job (§1.1 #3, §2.2, #6641/#6649/#6661, #6727/#6728/#6732).
    @discardableResult
    public func approve(
        jobId: String,
        grantTtlSec: Int? = nil,
        targetIdentity: String? = nil,
        credentialVersion: String? = nil,
        allowApprovedPrivate: Bool = false
    ) async throws -> EdgeApprovalReply {
        try await approve(
            jobId: jobId,
            grantTtlSec: grantTtlSec,
            targetIdentity: targetIdentity,
            credentialVersion: credentialVersion,
            allowApprovedPrivate: allowApprovedPrivate,
            expectedGateEpoch: nil,
            expectedNetworkRevocationEpoch: nil,
            isAutoApproved: false,
            autoAttemptToCommit: nil
        )
    }

    @discardableResult
    private func approve(
        jobId: String,
        grantTtlSec: Int?,
        targetIdentity: String?,
        credentialVersion: String?,
        allowApprovedPrivate: Bool,
        expectedGateEpoch: Int?,
        expectedNetworkRevocationEpoch: Int?,
        isAutoApproved: Bool,
        autoAttemptToCommit: (key: String, token: UUID)?
    ) async throws -> EdgeApprovalReply {
        guard canAcceptNow else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground, unlocked, and synchronized state required for approval")
        }
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active edge partition")
        }
        guard let job = state.pendingJobs[jobId] else {
            throw EdgeFailure(.edgeNotFound, localDetail: "pending job not found")
        }
        // Refuse re-entry while an unresolved `/approval` or `/claim` intent exists for this job (#6833, #6820 ①)
        guard state.inflightLeaseRequests[jobId] == nil && !inFlightSubmitJobIds.contains(jobId) else {
            throw EdgeFailure(.edgeConflict, localDetail: "lease request already pending reconciliation")
        }
        guard job.pairingEpoch == key.pairingEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "job pairingEpoch mismatch")
        }
        guard job.cancelRequestedAt == nil, !isCanceled(job.jobId) else {
            throw EdgeFailure(.edgeExpired, localDetail: "job already has cancel request")
        }
        guard let paramsDigest = job.paramsDigest, !paramsDigest.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "pending job missing paramsDigest")
        }

        let resolvedTargetIdentity = targetIdentity ?? job.targetIdentity
        let needsNetwork = EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: job.targetOrigin)
        // Always bind in-flight approval (manual AND auto) to non-reusable monotonic revocation epochs BEFORE any await (#7881).
        let effectiveGateEpoch = expectedGateEpoch ?? gateEpoch
        let effectiveNetworkRevocationEpoch: Int? = needsNetwork ? (expectedNetworkRevocationEpoch ?? networkRevocationEpoch) : nil
        if needsNetwork {
            guard localNetwork != .denied else {
                throw EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied")
            }
            guard let net = networkEpoch, !net.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch required for network capability approval")
            }
        }
        if let origin = job.targetOrigin, origin.lowercased().hasPrefix("https://") {
            guard let id = resolvedTargetIdentity, id.lowercased().hasPrefix("tls_sha256:") else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "tls_sha256 targetIdentity is required before approving https targets")
            }
        }
        let resolvedCredVersion = credentialVersion ?? job.resolvedCredentialVersion
        // §1.3 strict credential & persistent grant bans for new raw L4 / DNS capabilities
        if EdgeMobileCapabilities.isRawL4NoCredentialOnly(job.capabilityId) {
            guard job.resolvedCredentialRef == "none",
                  job.resolvedCredentialVersion != "pending_device",
                  resolvedCredVersion != "pending_device" else {
                throw EdgeFailure(.edgeBadRequest, localDetail: "credentials are forbidden for \(job.capabilityId)")
            }
            if let ttl = grantTtlSec, ttl > 0 {
                throw EdgeFailure(.edgeBadRequest, localDetail: "persistent grants are forbidden for \(job.capabilityId)")
            }
        }
        if job.resolvedCredentialVersion == "pending_device" && resolvedCredVersion == "pending_device" {
            throw EdgeFailure(.edgeBadRequest, localDetail: "concrete credentialVersion required for local_device_secret")
        }

        let snapshot = EdgeApprovalSnapshot(
            requesterScope: job.requesterScope,
            pairingEpoch: job.pairingEpoch,
            networkEpoch: needsNetwork ? networkEpoch : nil,
            providerId: job.providerId,
            capabilityId: job.capabilityId,
            manifestHash: job.manifestHash,
            targetOrigin: job.targetOrigin,
            targetIdentity: resolvedTargetIdentity,
            paramsDigest: paramsDigest,
            credentialRef: job.resolvedCredentialRef,
            credentialVersion: resolvedCredVersion,
            expiresAt: job.deadlineAt
        )

        // Mandatory atomic disk write of approval snapshot + pre-submit lease intent BEFORE `/approval` or `/claim` (#6727 ②, #6732 ②, #6802, #6803)
        let isQueuedManual = job.executionState == .queued
        let saved = EdgeSavedApproval(
            jobId: job.jobId,
            paramsDigest: paramsDigest,
            snapshot: snapshot,
            approvedAtMs: nowMs(),
            allowApprovedPrivate: allowApprovedPrivate,
            grantId: isQueuedManual ? job.grantId : nil
        )
        let intent = EdgeLeaseRequestIntent(
            jobId: job.jobId,
            providerId: job.providerId,
            pairingEpoch: job.pairingEpoch,
            expectedDispatchEpoch: isQueuedManual ? job.dispatchEpoch : job.dispatchEpoch + 1,
            kind: isQueuedManual ? "claim" : "approval",
            recordedAtMs: nowMs()
        )
        // Manual foreground confirmation of a `queued` job (no matching local grant) MUST go via `/claim`, NEVER `/approval`, and NEVER creates a TTL grant (#6789 P0-3, #6911)
        if isQueuedManual {
            // Note: `claimAndRunQueued` persists & manages its own `inflightLeaseRequests[job.jobId]`
            var preClaimApproval = state
            preClaimApproval.approvedSnapshots[job.jobId] = saved
            preClaimApproval.claimRejectedJobIds.remove(EdgePartitionState.claimRejectedKey(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch, grantId: job.grantId))
            try commit(preClaimApproval)
            do {
                let claim = try await claimAndRunQueued(job: job)
                return EdgeApprovalReply(
                    ok: claim.ok,
                    jobId: claim.jobId,
                    executionState: claim.executionState,
                    dispatchEpoch: claim.lease.dispatchEpoch,
                    lease: claim.lease
                )
            } catch {
                // Keep `inflightLeaseRequests` intact until authoritative `/pending` confirms unissued (#6833, #6820)
                throw error
            }
        }

        // Mandatory atomic disk write of approval snapshot + pre-submit lease intent BEFORE `/approval` (#6727 ②, #6732 ②, #6802, #6803, #6893, #6912).
        // Freeze per-scope approval order BEFORE awaiting `/approval` so:
        // - Creating a new grant (`grantTtlSec > 0`) immediately supersedes older grants in the same scope even if `/approval` returns 503 (#6893/#6894).
        // - Approving a pre-existing concurrent `pending_approval` card ONCE (`grantTtlSec == nil`) preserves an active grant that predated it (#6912 ①).
        // - A delayed reply from an earlier approval NEVER overwrites or deletes a newer grant saved in the same scope (#6912 ②).
        let scopeKey = EdgeSavedGrant.scopeFamilyKey(for: job, networkEpoch: snapshot.networkEpoch)
        let isGrantRequest = (grantTtlSec ?? 0) > 0
        let preExistingPendingIds = Set(
            state.pendingJobs.values
                .filter { $0.executionState == .pendingApproval && $0.cancelRequestedAt == nil }
                .map(\.jobId)
        )
        var preSubmitState = state
        preSubmitState.approvedSnapshots[job.jobId] = saved
        preSubmitState.inflightLeaseRequests[job.jobId] = intent
        let approvalScopeSeq: Int?
        if isGrantRequest {
            preSubmitState.nextScopeSeq += 1
            let seq = preSubmitState.nextScopeSeq
            preSubmitState.latestScopeSeqByKey[scopeKey] = seq
            preSubmitState.savedGrants.removeAll { $0.scopeFamilyKey == scopeKey && $0.grantSeq < seq }
            approvalScopeSeq = seq
        } else {
            // One-time approval: preserve grants that already knew about this concurrent pending card (#6912 ①),
            // while still clearing any grant that was revoked before this card arrived.
            preSubmitState.savedGrants.removeAll {
                $0.scopeFamilyKey == scopeKey && !$0.preExistingPendingJobIds.contains(job.jobId)
            }
            approvalScopeSeq = nil
        }
        try commit(preSubmitState)
        // Transition auto-approve token to `.committed` ONLY AFTER intent persisted to disk and BEFORE `POST /approval` (#7474 ①).
        if let autoCommit = autoAttemptToCommit, autoApprovalAttempts[autoCommit.key] == .active(autoCommit.token) {
            autoApprovalAttempts[autoCommit.key] = .committed
        }
        emitSnapshot()

        inFlightSubmitJobIds.insert(job.jobId)
        defer { inFlightSubmitJobIds.remove(job.jobId) }

        let reply: EdgeApprovalReply
        do {
            reply = try await api.edgeSubmitApproval(
                jobId: job.jobId,
                body: EdgeApprovalBody(decision: "approve", grantTtlSec: grantTtlSec, snapshot: snapshot)
            )
        } catch {
            // If partition rotated while `/approval` was in flight, NEVER touch the new partition's state (#6944 ①)
            guard !invalidated, partitionKey == key else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched while approval was in flight")
            }
            if Self.isExplicitDisabledError(error) {
                handleExplicitDisabled(expectedKey: key)
            }
            // NEVER wipe `inflightLeaseRequests` blindly on error (even 409); only authoritative `/pending` reconciles it (#6820 ①②, #6833)
            var rollbackState = state
            rollbackState.approvedSnapshots.removeValue(forKey: job.jobId)
            _ = try? commit(rollbackState)
            emitSnapshot()
            throw error
        }

        // Re-check partition & invalidation immediately after await so P1 reply NEVER mutates or posts via P2 (#6944 ①)
        guard !invalidated, partitionKey == key else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched while approval was in flight")
        }

        // Strictly validate outer `/approval` envelope BEFORE starting execution or persisting any grant (#6791 ①②, #6820 ②)
        // On untrusted outer reply, do NOT execute and preserve `inflightLeaseRequests` until authoritative `/pending` reconciles!
        let expectedEpoch = job.dispatchEpoch + 1
        guard reply.ok,
              reply.jobId == job.jobId,
              reply.executionState == .accepted,
              reply.dispatchEpoch == expectedEpoch,
              let lease = reply.lease else {
            var rollbackState = state
            rollbackState.approvedSnapshots.removeValue(forKey: job.jobId)
            _ = try? commit(rollbackState)
            emitSnapshot()
            throw EdgeFailure(.edgeConflict, localDetail: "invalid or non-accepted approval reply envelope")
        }

        var postSubmitState = state
        postSubmitState.pendingJobs.removeValue(forKey: job.jobId)
        try commit(postSubmitState)
        emitSnapshot()

        let started = try startVerifiedExecution(
            job: job,
            saved: saved,
            lease: lease,
            expectedDispatchEpoch: expectedEpoch,
            expectedKey: key,
            expectedGateEpoch: effectiveGateEpoch,
            expectedNetworkRevocationEpoch: effectiveNetworkRevocationEpoch,
            isAutoApproved: isAutoApproved
        )

        // Persist local TTL grant ONLY AFTER valid approval reply, verified lease, execution actually started,
        // AND no newer approval or new `pending_approval` superseded this scope while `/approval` was in flight (#6773 ②, #6789 P0-3, #6791 ②, #6912 ②)
        let now = nowMs()
        let allowsPersistentGrant = !EdgeMobileCapabilities.isRawL4NoCredentialOnly(job.capabilityId)
            && (snapshot.targetOrigin == nil || snapshot.targetOrigin?.lowercased().hasPrefix("https://") == true)
        if started,
           allowsPersistentGrant,
           let mySeq = approvalScopeSeq,
           let requestedTtl = grantTtlSec, requestedTtl > 0,
           let grantId = reply.grantId, Self.isValidRawGrantId(grantId),
           let serverGrantExp = reply.grantExpiresAt, serverGrantExp > now,
           state.latestScopeSeqByKey[scopeKey] == mySeq,
           !state.savedGrants.contains(where: { $0.scopeFamilyKey == scopeKey && $0.grantSeq > mySeq }) {
            let riskMaxTtl = (job.resolvedRisk == .mutating) ? EdgeConstants.maxMutatingGrantTTLSec : EdgeConstants.maxScopedReadGrantTTLSec
            let cappedExp = min(serverGrantExp, now + Int64(min(requestedTtl, riskMaxTtl)) * 1000)
            if cappedExp > now {
                let grant = EdgeSavedGrant(
                    grantId: grantId,
                    requesterScope: snapshot.requesterScope,
                    providerId: snapshot.providerId,
                    pairingEpoch: snapshot.pairingEpoch,
                    networkEpoch: snapshot.networkEpoch,
                    capabilityId: snapshot.capabilityId,
                    manifestHash: snapshot.manifestHash,
                    effectiveRisk: job.resolvedRisk,
                    targetOrigin: snapshot.targetOrigin,
                    targetIdentity: snapshot.targetIdentity,
                    allowedMethod: job.method,
                    actionPathScope: job.resolvedActionPath,
                    paramsScopeDigest: snapshot.paramsDigest,
                    credentialRef: snapshot.credentialRef,
                    credentialVersion: snapshot.credentialVersion,
                    allowApprovedPrivate: allowApprovedPrivate,
                    expiresAtMs: cappedExp,
                    grantSeq: mySeq,
                    preExistingPendingJobIds: preExistingPendingIds
                )
                var grantState = state
                grantState.savedGrants.removeAll { $0.grantId == grantId || ($0.scopeFamilyKey == scopeKey && $0.grantSeq <= mySeq) }
                grantState.savedGrants.append(grant)
                try commit(grantState)
            }
        }
        return reply
    }

    /// Foreground user denial for a pending (or ungranted queued) job.
    public func deny(jobId: String) async throws {
        guard !invalidated, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground and unlocked state required for denial")
        }
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active edge partition")
        }
        let isQueued = state.pendingJobs[jobId]?.executionState == .queued
        if !isQueued {
            do {
                _ = try await api.edgeSubmitApproval(jobId: jobId, body: EdgeApprovalBody(decision: "deny"))
            } catch {
                if Self.isExplicitDisabledError(error) {
                    handleExplicitDisabled(expectedKey: key)
                }
                throw error
            }
            guard !invalidated, partitionKey == key else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched while denial was in flight")
            }
        }
        // Persist local suppression for queued denials so card does not re-pop (#6791 ③)
        if isQueued {
            recordInMemoryCancel(jobId, for: key)
        }
        var nextState = state
        nextState.pendingJobs.removeValue(forKey: jobId)
        nextState.approvedSnapshots.removeValue(forKey: jobId)
        if isQueued {
            nextState.canceledJobIds.insert(jobId)
        }
        try commit(nextState)
        emitSnapshot()
    }

    /// Claim a pre-approved `queued` job and execute after strict outer envelope + single-source `ExecLease` verification.
    @discardableResult
    public func claimAndRunQueued(job: EdgePendingJob) async throws -> EdgeClaimReply {
        guard canAcceptNow else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "cannot claim new job while locked, backgrounded, or reconciling gap")
        }
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active edge partition")
        }
        guard job.cancelRequestedAt == nil, !isCanceled(job.jobId) else {
            throw EdgeFailure(.edgeExpired, localDetail: "queued job already canceled")
        }
        // Refuse duplicate `/claim` while an unresolved lease intent exists for this job (#6833, #6820 ①)
        guard state.inflightLeaseRequests[job.jobId] == nil && !inFlightSubmitJobIds.contains(job.jobId) else {
            throw EdgeFailure(.edgeConflict, localDetail: "claim already pending reconciliation")
        }
        guard let saved = try ensureLocalApprovalForQueued(job: job) else {
            throw EdgeFailure(.edgeDenied, localDetail: "missing locally saved approval or matching grant")
        }
        // Enforce local grant/snapshot expiry BEFORE calling `/claim` (#6796 ②)
        guard nowMs() < min(saved.snapshot.expiresAt, job.deadlineAt) else {
            var purge = state
            purge.approvedSnapshots.removeValue(forKey: job.jobId)
            _ = try? commit(purge)
            throw EdgeFailure(.edgeExpired, localDetail: "saved approval or local grant expired before claim")
        }
        let needsNetwork = EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: saved.snapshot.targetOrigin)
        let capturedGateEpoch = gateEpoch
        let capturedNetworkRevocationEpoch: Int? = needsNetwork ? networkRevocationEpoch : nil
        let claimNetworkEpoch: String?
        if needsNetwork {
            guard localNetwork != .denied else {
                throw EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied before claim")
            }
            guard let expectedNet = saved.snapshot.networkEpoch,
                  !expectedNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let curNet = networkEpoch,
                  curNet == expectedNet else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch mismatch before claim")
            }
            claimNetworkEpoch = curNet
        } else {
            claimNetworkEpoch = nil
        }
        // Persist pre-submit `/claim` intent BEFORE hitting the wire so a lost claim reply reconciles cleanly (#6802, #6803)
        let claimIntent = EdgeLeaseRequestIntent(
            jobId: job.jobId,
            providerId: job.providerId,
            pairingEpoch: job.pairingEpoch,
            expectedDispatchEpoch: job.dispatchEpoch,
            kind: "claim",
            recordedAtMs: nowMs(),
            grantId: saved.grantId ?? job.grantId
        )
        var preClaimState = state
        preClaimState.inflightLeaseRequests[job.jobId] = claimIntent
        try commit(preClaimState)
        emitSnapshot()

        inFlightSubmitJobIds.insert(job.jobId)
        defer { inFlightSubmitJobIds.remove(job.jobId) }

        let claim: EdgeClaimReply
        do {
            claim = try await api.edgeClaimJob(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch, networkEpoch: claimNetworkEpoch)
        } catch {
            // If partition rotated while `/claim` was in flight, NEVER touch the new partition's state (#6944 ①)
            guard !invalidated, partitionKey == key else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched while claim was in flight")
            }
            if Self.isExplicitDisabledError(error) {
                handleExplicitDisabled(expectedKey: key)
            }
            // Preserve `inflightLeaseRequests` until authoritative `/pending` confirms unissued (#6820, #6833).
            // Record explicit non-transient rejection (e.g. 409 `edge_expired`/`edge_denied`/`edge_conflict`, 403, 410)
            // while preserving normal retry recovery for temporary `edge_stale_epoch` or 5xx (#6918, #6919).
            // If disk save fails transiently, retain rejection evidence in memory for this partition & mark dirty so
            // reconcile flushes to disk before reconciling and NEVER reverts to unrejected intent (#6943 ①).
            if let apiErr = error as? APIError, case .http(let status, _) = apiErr,
               (status == 409 || status == 403 || status == 410),
               apiErr.edgeErrorCode != .edgeStaleEpoch,
               var existingIntent = state.inflightLeaseRequests[job.jobId] {
                existingIntent.rejectedByServer = true
                inMemoryRejectedIntentsByPartition[key, default: [:]][job.jobId] = existingIntent
                var markRejected = state
                markRejected.inflightLeaseRequests[job.jobId] = existingIntent
                do {
                    try commit(markRejected)
                } catch {
                    state.inflightLeaseRequests[job.jobId] = existingIntent
                    dirtyStateNeedsPersist = true
                }
            }
            emitSnapshot()
            throw error
        }
        // Re-check partition & invalidation immediately after await so P1 reply NEVER mutates or posts via P2 (#6944 ①)
        guard !invalidated, partitionKey == key else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched while claim was in flight")
        }
        // Strictly validate outer `/claim` reply envelope (#6791 ①, #6820 ②, #6898/#6900); preserve intent on untrusted reply until reconcile!
        guard claim.ok,
              claim.jobId == job.jobId,
              claim.executionState == .accepted,
              claim.lease.dispatchEpoch == job.dispatchEpoch else {
            emitSnapshot()
            throw EdgeFailure(.edgeConflict, localDetail: "invalid or non-accepted claim reply envelope")
        }
        // Strict raw `grantId` equality (NEVER trim whitespace or fall back on blank strings, #6920, #6943 ②)
        if let rawJobGrant = job.grantId {
            guard Self.isValidRawGrantId(rawJobGrant),
                  let rawReplyGrant = claim.grantId,
                  Self.isValidRawGrantId(rawReplyGrant),
                  rawReplyGrant == rawJobGrant,
                  saved.grantId == rawJobGrant else {
                emitSnapshot()
                throw EdgeFailure(.edgeConflict, localDetail: "claim reply missing, invalid, or mismatched grantId")
            }
        } else if let rawReplyGrant = claim.grantId {
            guard Self.isValidRawGrantId(rawReplyGrant),
                  saved.grantId == rawReplyGrant else {
                emitSnapshot()
                throw EdgeFailure(.edgeConflict, localDetail: "claim reply invalid or mismatched grantId")
            }
        }
        // Remove claimed queued job from `pendingJobs` immediately so it never lingers (#6790)
        var postClaim = state
        postClaim.pendingJobs.removeValue(forKey: job.jobId)
        try commit(postClaim)
        emitSnapshot()
        _ = try startVerifiedExecution(
            job: job,
            saved: saved,
            lease: claim.lease,
            expectedDispatchEpoch: job.dispatchEpoch,
            expectedKey: key,
            expectedGateEpoch: capturedGateEpoch,
            expectedNetworkRevocationEpoch: capturedNetworkRevocationEpoch,
            isAutoApproved: false
        )
        return claim
    }

    // MARK: - Single-Source Verification & Post-Await Execution Re-Checks

    private func recordPendingApprovalArrival(_ job: EdgePendingJob, into nextState: inout EdgePartitionState, nowMs now: Int64) {
        let isNew = !nextState.seenPendingApprovalJobIds.contains(job.jobId)
        nextState.seenPendingApprovalJobIds.insert(job.jobId)
        guard isNew else { return }
        let scopeKey = EdgeSavedGrant.scopeFamilyKey(for: job, networkEpoch: networkEpoch)
        nextState.nextScopeSeq += 1
        nextState.latestScopeSeqByKey[scopeKey] = nextState.nextScopeSeq
        nextState.savedGrants.removeAll { grant in
            guard !grant.preExistingPendingJobIds.contains(job.jobId) else { return false }
            return grant.scopeFamilyKey == scopeKey || grant.matches(job, currentNetworkEpoch: networkEpoch, nowMs: now)
        }
    }

    private func matchingGrant(for job: EdgePendingJob) -> EdgeSavedGrant? {
        let now = nowMs()
        let matched = state.savedGrants.filter { $0.matches(job, currentNetworkEpoch: networkEpoch, nowMs: now) }
        guard !matched.isEmpty else { return nil }
        // Exact raw `grantId` binding when server surfaces `job.grantId` — NEVER trim or fall back to scope-only matching (#6898, #6900, #6943 ②)
        if let rawJobGrant = job.grantId {
            guard Self.isValidRawGrantId(rawJobGrant) else { return nil }
            let exact = matched.filter { $0.grantId == rawJobGrant }
            return exact.count == 1 ? exact[0] : nil
        }
        // Historical conflicting grants (disagreeing on `allowApprovedPrivate`, `effectiveRisk`, or `targetIdentity`) fail closed (#6889, #6903)
        let privateChoices = Set(matched.map(\.allowApprovedPrivate))
        let riskChoices = Set(matched.map(\.effectiveRisk))
        let identityChoices = Set(matched.map(\.targetIdentity))
        guard privateChoices.count == 1 && riskChoices.count == 1 && identityChoices.count == 1 else { return nil }
        return matched.last
    }

    /// Strictly verifies EVERY frozen field of a locally saved approval snapshot against `job` & active partition (#6848, #6898, #6943 ②).
    private func savedApprovalMatches(_ saved: EdgeSavedApproval, job: EdgePendingJob, nowMs now: Int64) -> Bool {
        guard saved.jobId == job.jobId else { return false }
        if let rawJobGrant = job.grantId {
            guard Self.isValidRawGrantId(rawJobGrant), saved.grantId == rawJobGrant else { return false }
        }
        guard now < min(saved.snapshot.expiresAt, job.deadlineAt) else { return false }
        if let regProvider = registeredProviderId, saved.snapshot.providerId != regProvider { return false }
        if let key = partitionKey, saved.snapshot.pairingEpoch != key.pairingEpoch { return false }
        guard saved.snapshot.providerId == job.providerId,
              saved.snapshot.pairingEpoch == job.pairingEpoch,
              saved.snapshot.requesterScope == job.requesterScope,
              saved.snapshot.capabilityId == job.capabilityId,
              saved.snapshot.manifestHash == job.manifestHash,
              saved.snapshot.targetOrigin == job.targetOrigin,
              saved.snapshot.credentialRef == job.resolvedCredentialRef else {
            return false
        }
        let credVerMatches = saved.snapshot.credentialVersion == job.resolvedCredentialVersion
            || (job.resolvedCredentialVersion == "pending_device"
                && !saved.snapshot.credentialVersion.isEmpty
                && saved.snapshot.credentialVersion != "pending_device")
        guard credVerMatches else { return false }
        guard let digest = job.paramsDigest, !digest.isEmpty,
              saved.paramsDigest == digest,
              saved.snapshot.paramsDigest == digest else {
            return false
        }
        if EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: saved.snapshot.capabilityId, targetOrigin: saved.snapshot.targetOrigin) {
            guard let expectedNet = saved.snapshot.networkEpoch,
                  !expectedNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  expectedNet == networkEpoch else {
                return false
            }
        }
        if let origin = saved.snapshot.targetOrigin, !origin.isEmpty {
            if origin.lowercased().hasPrefix("https://") {
                guard let pin = saved.snapshot.targetIdentity, pin.lowercased().hasPrefix("tls_sha256:") else {
                    return false
                }
            }
            if let jobPin = job.targetIdentity, !jobPin.isEmpty, saved.snapshot.targetIdentity != jobPin {
                return false
            }
        }
        return true
    }

    private func ensureLocalApprovalForQueued(job: EdgePendingJob) throws -> EdgeSavedApproval? {
        let now = nowMs()
        if let existing = state.approvedSnapshots[job.jobId] {
            if savedApprovalMatches(existing, job: job, nowMs: now) {
                return existing
            }
            // Purge expired or field-mismatched materialized approval so it can NEVER trigger `/claim` or execution (#6796 ②, #6848)
            var purge = state
            purge.approvedSnapshots.removeValue(forKey: job.jobId)
            try commit(purge)
        }
        guard let grant = matchingGrant(for: job),
              let materialized = grant.materializeApproval(for: job, nowMs: now),
              savedApprovalMatches(materialized, job: job, nowMs: now) else {
            return nil
        }
        var nextState = state
        nextState.approvedSnapshots[job.jobId] = materialized
        try commit(nextState)
        return materialized
    }

    /// Re-verifies ALL runtime execution preconditions right after any `await` boundary (#6727 ①, #6732 ③, #6796 ①②, #6848, #6944 ②, #7422 ①, #7881).
    private func verifyRuntimePreconditions(
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        expectedGateEpoch: Int? = nil,
        expectedNetworkRevocationEpoch: Int? = nil
    ) throws {
        guard !invalidated else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated")
        }
        guard !disabledByMac else {
            throw EdgeFailure(.edgeDisabled, localDetail: "edge disabled by Mac")
        }
        guard !gapPendingReconcile else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "gap reconcile pending")
        }
        guard gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "app locked or backgrounded before execution")
        }
        if let expectedGateEpoch, gateEpoch != expectedGateEpoch {
            throw EdgeFailure(.approvalUnavailable, localDetail: "gate closed while job authorization was in flight")
        }
        guard let key = partitionKey, key.pairingEpoch == lease.pairingEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition pairingEpoch diverged")
        }
        guard state.approvedSnapshots[job.jobId] == saved else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "local approval snapshot was revoked while in flight")
        }
        guard savedApprovalMatches(saved, job: job, nowMs: nowMs()) else {
            throw EdgeFailure(.edgeConflict, localDetail: "saved approval snapshot no longer matches job")
        }
        let effectiveDeadline = min(saved.snapshot.expiresAt, job.deadlineAt, lease.leaseExpiresAt)
        guard nowMs() < effectiveDeadline else {
            throw EdgeFailure(.edgeExpired, localDetail: "local approval or exec lease expired")
        }
        if job.cancelRequestedAt != nil || isCanceled(job.jobId) {
            throw EdgeFailure(.edgeExpired, localDetail: "job canceled before execution")
        }
        if EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: saved.snapshot.capabilityId, targetOrigin: saved.snapshot.targetOrigin) {
            // Network capabilities (including originless dns / tcp_batch) require non-denied local network,
            // unchanged non-reusable network revocation epoch, unchanged exact networkEpoch, AND matching server-echoed `lease.networkEpoch` (#6727 ①, #6732 ③, #6737, #6744, #7864, #7881)
            guard localNetwork != .denied else {
                throw EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied before execution")
            }
            if let expectedNetworkRevocationEpoch, networkRevocationEpoch != expectedNetworkRevocationEpoch {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "network or local network permission revoked while job was in flight")
            }
            guard let expectedNet = saved.snapshot.networkEpoch,
                  !expectedNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let curNet = networkEpoch,
                  curNet == expectedNet else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch changed before execution")
            }
            guard let leaseNet = lease.networkEpoch,
                  !leaseNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  leaseNet == expectedNet else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "lease missing or mismatched networkEpoch")
            }
        }
    }

    /// Single-source verification (`SHA-256(UTF8(lease.canonicalParamsJson)) == saved.paramsDigest`) and isolated execution.
    /// Returns `true` ONLY when verification succeeded and the execution task actually launched (#6791 ②).
    @discardableResult
    private func startVerifiedExecution(
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        expectedDispatchEpoch: Int,
        expectedKey: EdgePartitionKey,
        expectedGateEpoch: Int? = nil,
        expectedNetworkRevocationEpoch: Int? = nil,
        isAutoApproved: Bool = false
    ) throws -> Bool {
        guard !invalidated, let key = partitionKey, key == expectedKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched or no active partition")
        }
        guard !state.completedJobIds.contains(job.jobId), runningTasks[job.jobId] == nil else {
            return false
        }

        // Intercept cancel-after-lease BEFORE executing anything (#6677, #6791 ②)
        if job.cancelRequestedAt != nil || isCanceled(job.jobId) {
            Task { [weak self] in
                await self?.recordAndSubmitTerminal(
                    jobId: job.jobId,
                    dispatchEpoch: lease.dispatchEpoch,
                    expectedKey: key,
                    state: .canceled,
                    result: nil,
                    errorCode: nil,
                    targetReachable: nil
                )
            }
            return false
        }

        // Re-check all runtime preconditions AFTER `/approval` or `/claim` await returned (#6727 ①, #6732 ③, #7422 ①, #7881)
        do {
            try verifyRuntimePreconditions(
                job: job,
                saved: saved,
                lease: lease,
                expectedGateEpoch: expectedGateEpoch,
                expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
            )
        } catch let err as EdgeFailure {
            let termState: EdgeExecutionState = (err.code == .edgeExpired && isCanceled(job.jobId)) ? .canceled : .failed
            Task { [weak self] in
                await self?.recordAndSubmitTerminal(
                    jobId: job.jobId,
                    dispatchEpoch: lease.dispatchEpoch,
                    expectedKey: key,
                    state: termState,
                    result: nil,
                    errorCode: termState == .canceled ? nil : err.code,
                    targetReachable: nil
                )
            }
            throw err
        }

        // Verify lease & parse ONLY `canonicalParamsJson` BEFORE starting execution (#6641/#6649/#6661/#6737/#7864)
        let verifiedParams: [String: EdgeJSONValue]
        do {
            let needsNet = EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: saved.snapshot.capabilityId, targetOrigin: saved.snapshot.targetOrigin)
            let expectedLeaseNet = needsNet ? saved.snapshot.networkEpoch : nil
            verifiedParams = try lease.verifyAndParseParams(
                expectedJobId: job.jobId,
                expectedPairingEpoch: key.pairingEpoch,
                expectedNetworkEpoch: expectedLeaseNet,
                expectedDispatchEpoch: expectedDispatchEpoch,
                savedParamsDigest: saved.paramsDigest,
                nowMs: nowMs()
            )
        } catch let err as EdgeFailure {
            Task { [weak self] in
                await self?.recordAndSubmitTerminal(
                    jobId: job.jobId,
                    dispatchEpoch: lease.dispatchEpoch,
                    expectedKey: key,
                    state: .failed,
                    result: nil,
                    errorCode: err.code,
                    targetReachable: nil
                )
            }
            throw err
        }

        // Mandatory disk commit of active job BEFORE launching task (#6727 ②)
        let activeRec = EdgeActiveJobRecord(
            jobId: job.jobId,
            dispatchEpoch: lease.dispatchEpoch,
            lastStep: .started,
            resumable: false,
            reconciling: false,
            startedAtMs: nowMs()
        )
        var nextState = state
        nextState.activeJobs[job.jobId] = activeRec
        nextState.inflightLeaseRequests.removeValue(forKey: job.jobId)
        try commit(nextState)
        emitSnapshot()

        // §1.3: hard-reject any credentialed execution on raw L4 / DNS capabilities
        if EdgeMobileCapabilities.isRawL4NoCredentialOnly(job.capabilityId),
           job.resolvedCredentialRef != "none" || saved.snapshot.credentialRef != "none" {
            throw EdgeFailure(.edgeDenied, localDetail: "credentials are forbidden for \(job.capabilityId)")
        }

        // Emit `.started` strictly AFTER §1.3 pre-task throw guards so synchronous rejections never leave an orphan running pill (#8367 ③).
        let cmdSummary = EdgeJobActivityEvent.buildCommandSummary(
            capabilityId: job.capabilityId,
            targetOrigin: saved.snapshot.targetOrigin ?? job.targetOrigin,
            method: job.method,
            canonicalActionPath: job.canonicalActionPath,
            params: verifiedParams
        )
        jobCapabilityById[job.jobId] = job.capabilityId
        jobStartedAtById[job.jobId] = activeRec.startedAtMs
        jobCommandSummaryById[job.jobId] = cmdSummary
        onJobActivity?(EdgeJobActivityEvent(
            jobId: job.jobId,
            capabilityId: job.capabilityId,
            phase: .started,
            durationMs: nil,
            reasonCode: nil,
            timestampMs: activeRec.startedAtMs,
            commandSummary: cmdSummary
        ))

        if EdgeMobileCapabilities.requiresNetworkBinding(capabilityId: job.capabilityId, targetOrigin: saved.snapshot.targetOrigin) {
            runningNetworkJobIds.insert(job.jobId)
        }
        if EdgeMobileCapabilities.isRawL4NoCredentialOnly(job.capabilityId) {
            runningTcpBatchJobIds.insert(job.jobId)
        }
        if isAutoApproved {
            autoApprovedJobIds.insert(job.jobId)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runVerifiedJob(
                job: job,
                saved: saved,
                lease: lease,
                verifiedParams: verifiedParams,
                expectedKey: key,
                expectedGateEpoch: expectedGateEpoch,
                expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
            )
        }
        runningTasks[job.jobId] = task
        return true
    }

    private func runVerifiedJob(
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        verifiedParams: [String: EdgeJSONValue],
        expectedKey: EdgePartitionKey,
        expectedGateEpoch: Int? = nil,
        expectedNetworkRevocationEpoch: Int? = nil
    ) async {
        let dispatchEpoch = lease.dispatchEpoch
        defer {
            if partitionKey == expectedKey {
                runningTasks.removeValue(forKey: job.jobId)
                runningNetworkJobIds.remove(job.jobId)
                runningTcpBatchJobIds.remove(job.jobId)
                autoApprovedJobIds.remove(job.jobId)
                sentJobIds.remove(job.jobId)
                emitSnapshot()
            }
        }

        guard partitionKey == expectedKey else { return }
        do {
            try await sendProgress(jobId: job.jobId, dispatchEpoch: dispatchEpoch, expectedKey: expectedKey, step: .started)
            // Re-check ALL runtime preconditions AFTER `await edgeReportProgress(.started)` and IMMEDIATELY before executor! (#6727 ①, #6732 ③, #6796 ①②, #6967, #7422 ①)
            guard !Task.isCancelled, partitionKey == expectedKey else {
                if partitionKey == expectedKey {
                    await recordAndSubmitTerminal(
                        jobId: job.jobId,
                        dispatchEpoch: dispatchEpoch,
                        expectedKey: expectedKey,
                        state: .canceled,
                        result: nil,
                        errorCode: nil,
                        targetReachable: nil
                    )
                }
                return
            }
            try verifyRuntimePreconditions(
                job: job,
                saved: saved,
                lease: lease,
                expectedGateEpoch: expectedGateEpoch,
                expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
            )
        } catch let err as EdgeFailure {
            guard partitionKey == expectedKey else { return }
            let isCancel = isCanceled(job.jobId)
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: isCancel ? .canceled : .failed,
                result: nil,
                errorCode: isCancel ? nil : err.code,
                targetReachable: nil
            )
            return
        } catch {
            guard partitionKey == expectedKey else { return }
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: .failed,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil
            )
            return
        }

        // Exact remaining timeout across local grant/snapshot, job deadline, and lease — NEVER inflate `< 1s` to `1s`! (#6727 ①, #6796 ②)
        let effectiveDeadline = min(saved.snapshot.expiresAt, job.deadlineAt, lease.leaseExpiresAt)
        let remainingMs = effectiveDeadline - nowMs()
        guard remainingMs > 0 else {
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: .failed,
                result: nil,
                errorCode: .edgeExpired,
                targetReachable: nil
            )
            return
        }

        let ctx = EdgeExecutionContext(
            jobId: job.jobId,
            capabilityId: job.capabilityId,
            targetOrigin: saved.snapshot.targetOrigin,
            targetIdentity: saved.snapshot.targetIdentity,
            credentialRef: saved.snapshot.credentialRef,
            credentialVersion: saved.snapshot.credentialVersion,
            allowApprovedPrivate: saved.allowApprovedPrivate,
            params: verifiedParams,
            timeoutSec: min(30.0, Double(remainingMs) / 1000.0),
            networkEpoch: saved.snapshot.networkEpoch,
            preWriteCheck: { [weak self] in
                guard let self else { throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime released") }
                try await self.verifyRuntimePreconditions(
                    job: job,
                    saved: saved,
                    lease: lease,
                    expectedGateEpoch: expectedGateEpoch,
                    expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
                )
            },
            onBeforeSend: { [weak self] in
                guard let self else { throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime released") }
                try await self.markRequestSentSynchronously(
                    job: job,
                    saved: saved,
                    lease: lease,
                    expectedKey: expectedKey,
                    expectedGateEpoch: expectedGateEpoch,
                    expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
                )
            }
        )

        do {
            let output = try await executor.execute(ctx) { [weak self] step in
                if step == .requestSent { return } // Already persisted synchronously via `onBeforeSend`
                Task { [weak self] in
                    await self?.reportStep(jobId: job.jobId, dispatchEpoch: dispatchEpoch, expectedKey: expectedKey, step: step)
                }
            }
            guard partitionKey == expectedKey else { return }
            if output.localNetworkPolicyDenied,
               (saved.snapshot.networkEpoch == nil || saved.snapshot.networkEpoch == networkEpoch),
               (expectedNetworkRevocationEpoch == nil || networkRevocationEpoch == expectedNetworkRevocationEpoch) {
                networkRevocationEpoch += 1
                localNetwork = .denied
                onLocalNetworkPolicyDenied?()
            }
            await reportStep(jobId: job.jobId, dispatchEpoch: dispatchEpoch, expectedKey: expectedKey, step: .uploading)
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: .succeeded,
                result: output.result,
                errorCode: nil,
                targetReachable: output.targetReachable
            )
        } catch is CancellationError {
            guard partitionKey == expectedKey else { return }
            let mayHaveSideEffect = sentJobIds.contains(job.jobId) || (state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false)
            let isMutating = job.resolvedRisk == .mutating || (job.method != nil && job.method != "GET" && job.method != "HEAD")
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: (mayHaveSideEffect && isMutating) ? .unknown : .canceled,
                result: nil,
                errorCode: nil,
                targetReachable: nil
            )
        } catch let err as EdgeFailure {
            guard partitionKey == expectedKey else { return }
            if err.localNetworkPolicyDenied,
               (expectedNetworkRevocationEpoch == nil || networkRevocationEpoch == expectedNetworkRevocationEpoch) {
                networkRevocationEpoch += 1
                localNetwork = .denied
                onLocalNetworkPolicyDenied?()
            }
            let mayHaveSideEffect = err.requestSent || err.responseReceived || sentJobIds.contains(job.jobId) || (state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false)
            let isMutating = job.resolvedRisk == .mutating || (job.method != nil && job.method != "GET" && job.method != "HEAD")
            let termState: EdgeExecutionState = (err.code == .edgeWithheld || (mayHaveSideEffect && isMutating)) ? .unknown : .failed
            let reachReport: EdgeTargetReachableReport?
            if err.targetUnreachable,
               let origin = saved.snapshot.targetOrigin, !origin.isEmpty,
               networkEpoch != nil {
                reachReport = EdgeTargetReachableReport(origin: origin, status: "unreachable", networkEpoch: saved.snapshot.networkEpoch)
            } else {
                reachReport = nil
            }
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: termState,
                result: nil,
                errorCode: err.code,
                targetReachable: reachReport
            )
        } catch {
            guard partitionKey == expectedKey else { return }
            let mayHaveSideEffect = sentJobIds.contains(job.jobId) || (state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false)
            let isMutating = job.resolvedRisk == .mutating || (job.method != nil && job.method != "GET" && job.method != "HEAD")
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                expectedKey: expectedKey,
                state: (mayHaveSideEffect && isMutating) ? .unknown : .failed,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil
            )
        }
    }

    /// Synchronously persists `lastStep = .requestSent` to disk IMMEDIATELY before the first HTTP byte is written,
    /// re-verifying all runtime preconditions (disable/permission/network/cancel/partition/deadline) AFTER the progress await
    /// so zero bytes are ever written if state changed while reporting `.requestSent` (#6789 P0-2, #6888 ①, #6956).
    private func markRequestSentSynchronously(
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        expectedKey: EdgePartitionKey,
        expectedGateEpoch: Int? = nil,
        expectedNetworkRevocationEpoch: Int? = nil
    ) async throws {
        let jobId = job.jobId
        let dispatchEpoch = lease.dispatchEpoch
        guard !invalidated, partitionKey == expectedKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched before send")
        }
        try verifyRuntimePreconditions(
            job: job,
            saved: saved,
            lease: lease,
            expectedGateEpoch: expectedGateEpoch,
            expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
        )
        guard let initialRec = state.activeJobs[jobId], initialRec.dispatchEpoch == dispatchEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "active job missing before send")
        }
        try await sendProgress(jobId: jobId, dispatchEpoch: dispatchEpoch, expectedKey: expectedKey, step: .requestSent)
        try Task.checkCancellation()
        guard !invalidated, partitionKey == expectedKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched before send")
        }
        try verifyRuntimePreconditions(
            job: job,
            saved: saved,
            lease: lease,
            expectedGateEpoch: expectedGateEpoch,
            expectedNetworkRevocationEpoch: expectedNetworkRevocationEpoch
        )
        guard var rec = state.activeJobs[jobId], rec.dispatchEpoch == dispatchEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "active job missing before send")
        }
        rec.lastStep = .requestSent
        var nextState = state
        nextState.activeJobs[jobId] = rec
        try commit(nextState)
        sentJobIds.insert(jobId)
    }

    /// Unified `/progress` response handler (#6967):
    /// - Re-checks partition ownership before mutating any state.
    /// - `403` / `edge_disabled`: disables runtime, cancels unsent running tasks, and throws `.edgeDisabled`.
    /// - `409` / `404` / `410` (e.g. `edge_stale_epoch` / `edge_conflict` / `edge_expired`): stops this job if unsent,
    ///   triggers reconciliation on `edge_stale_epoch`, and throws.
    /// - Transient transport / 5xx errors: ignored per protocol so in-flight execution continues.
    private func sendProgress(
        jobId: String,
        dispatchEpoch: Int,
        expectedKey: EdgePartitionKey,
        step: EdgeProgressStep
    ) async throws {
        guard !invalidated, partitionKey == expectedKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched before progress")
        }
        do {
            _ = try await api.edgeReportProgress(jobId: jobId, dispatchEpoch: dispatchEpoch, step: step)
        } catch let err as APIError {
            guard !invalidated, partitionKey == expectedKey else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition switched during progress")
            }
            let code = err.edgeErrorCode
            if Self.isExplicitDisabledError(err) {
                handleExplicitDisabled(expectedKey: expectedKey)
                throw EdgeFailure(.edgeDisabled, localDetail: "progress rejected: edge disabled")
            }
            if case .http(let status, _) = err, (status == 409 || status == 404 || status == 410) {
                let failCode = code ?? .edgeStaleEpoch
                if !sentJobIds.contains(jobId) {
                    runningTasks[jobId]?.cancel()
                }
                if failCode == .edgeStaleEpoch {
                    gapPendingReconcile = true
                    emitSnapshot()
                    Task { [weak self] in _ = try? await self?.registerAndReconcile() }
                }
                throw EdgeFailure(failCode, localDetail: "progress rejected: \(failCode.rawValue)")
            }
            // Transient transport / 5xx errors: continue execution per protocol
        } catch {
            // Transient error: continue execution per protocol
        }
    }

    private func reportStep(jobId: String, dispatchEpoch: Int, expectedKey: EdgePartitionKey, step: EdgeProgressStep) async {
        // Guard against partition switch, late step tasks after terminal result, and non-monotonic downgrade of `requestSent` (#6790, #6888 ①③)
        guard !invalidated,
              partitionKey == expectedKey,
              var rec = state.activeJobs[jobId],
              rec.dispatchEpoch == dispatchEpoch,
              !state.completedJobIds.contains(jobId),
              state.pendingResults[jobId] == nil else {
            return
        }
        let isPreSendStep: Bool = switch step {
        case .started, .executing, .dnsResolved, .tcpConnected, .tlsVerified, .reconciling: true
        case .requestSent, .responseReceived, .redacting, .uploading: false
        }
        if (rec.mayHaveSideEffect || sentJobIds.contains(jobId)) && isPreSendStep {
            return
        }
        rec.lastStep = step
        var nextState = state
        nextState.activeJobs[jobId] = rec
        _ = try? commit(nextState)
        _ = try? await sendProgress(jobId: jobId, dispatchEpoch: dispatchEpoch, expectedKey: expectedKey, step: step)
    }

    private func recordAndSubmitTerminal(
        jobId: String,
        dispatchEpoch: Int,
        expectedKey: EdgePartitionKey,
        state terminalState: EdgeExecutionState,
        result: [String: EdgeJSONValue]?,
        errorCode: EdgeErrorCode?,
        targetReachable: EdgeTargetReachableReport?
    ) async {
        // Strictly bind result recording and delivery to the job's original partition; NEVER leak P1 into P2 (#6888 ①)
        guard !invalidated, partitionKey == expectedKey else { return }
        var finalState = terminalState
        var finalResult = result
        var finalErrorCode = errorCode

        // Enforce final UTF-8 JSON byte limit <= 512 KiB BEFORE buffering or uploading (#6711)
        if finalState == .succeeded, let res = finalResult {
            let encodedBytes = EdgeCanonical.json(res).utf8.count
            if encodedBytes > EdgeConstants.maxResultBytes {
                finalState = .unknown
                finalResult = nil
                finalErrorCode = .edgeWithheld
            }
        }

        let recordedAt = nowMs()
        let pendingJobForActivity = state.pendingJobs[jobId]
        let activityCapabilityId = jobCapabilityById.removeValue(forKey: jobId)
            ?? pendingJobForActivity?.capabilityId
        let activityStartedAt = jobStartedAtById.removeValue(forKey: jobId)
            ?? state.activeJobs[jobId]?.startedAtMs
        let activityCommandSummary = jobCommandSummaryById.removeValue(forKey: jobId)
            ?? activityCapabilityId.map { EdgeJobActivityEvent.defaultCommandSummary(for: $0) }

        let record = EdgePendingResultRecord(
            jobId: jobId,
            dispatchEpoch: dispatchEpoch,
            state: finalState,
            result: finalResult,
            errorCode: finalErrorCode,
            targetReachable: targetReachable,
            recordedAtMs: recordedAt
        )
        var nextState = state
        nextState.activeJobs.removeValue(forKey: jobId)
        nextState.pendingJobs.removeValue(forKey: jobId)
        nextState.inflightLeaseRequests.removeValue(forKey: jobId)
        nextState.pendingResults[jobId] = record
        // Persist buffered result before attempting upload; if disk fails, mark dirty so next retry persists it once storage recovers (#6837 ②)
        if (try? commit(nextState)) == nil {
            state = nextState
            dirtyStateNeedsPersist = true
        }
        emitSnapshot()
        if let capId = activityCapabilityId {
            let phase: EdgeJobActivityEvent.Phase
            switch finalState {
            case .succeeded: phase = .succeeded
            case .canceled: phase = .canceled
            default: phase = EdgeJobActivityEvent.classifyError(finalErrorCode)
            }
            let elapsed = activityStartedAt.map { max(0, recordedAt - $0) }
            onJobActivity?(EdgeJobActivityEvent(
                jobId: jobId,
                capabilityId: capId,
                phase: phase,
                durationMs: elapsed,
                reasonCode: finalState == .succeeded || finalState == .canceled ? nil : finalErrorCode,
                timestampMs: recordedAt,
                commandSummary: activityCommandSummary
            ))
        }
        await flushPendingResults()
    }

    /// Idempotently flushes locally buffered terminal results until Daemon replies `ok && deliveryAcked && jobId == rec.jobId` (#6727 ③).
    public func flushPendingResults() async {
        guard !invalidated, let expectedKey = partitionKey else { return }
        // If an earlier outbox write failed when storage was transiently unavailable, persist it BEFORE retrying upload (#6837 ②)
        if dirtyStateNeedsPersist {
            _ = try? commit(state)
        }
        let buffered = Array(state.pendingResults.values)
        for rec in buffered {
            guard !invalidated, partitionKey == expectedKey else { return }
            do {
                let reply = try await api.edgeSubmitResult(
                    jobId: rec.jobId,
                    body: EdgeResultBody(
                        dispatchEpoch: rec.dispatchEpoch,
                        state: rec.state,
                        result: rec.result,
                        errorCode: rec.errorCode,
                        targetReachable: rec.targetReachable
                    )
                )
                // Strict ACK validation: ok, deliveryAcked, exact jobId, same partition, and unchanged local record (#6727 ③)
                if reply.ok,
                   reply.deliveryAcked,
                   reply.jobId == rec.jobId,
                   partitionKey == expectedKey,
                   state.pendingResults[rec.jobId] == rec {
                    var nextState = state
                    nextState.pendingResults.removeValue(forKey: rec.jobId)
                    nextState.approvedSnapshots.removeValue(forKey: rec.jobId)
                    nextState.completedJobIds.insert(rec.jobId)
                    try commit(nextState)
                }
            } catch let err as APIError where err.edgeErrorCode == .edgeStaleEpoch
                || err.edgeErrorCode == .edgeNotFound
                || err.edgeErrorCode == .edgeConflict {
                // Reconcile against authoritative `/pending` before clearing outbox on 404/409 (#6789 P0-3, #6984, #6997)
                do {
                    let pending = try await api.edgePendingJobs()
                    guard !invalidated, partitionKey == expectedKey else { return }
                    if pending.pairingEpoch != expectedKey.pairingEpoch {
                        if let verify = onVerifyPairingEpoch, !verify(pending.pairingEpoch) {
                            retireObsoletePartition(invalidateInFlightReconcile: true)
                            invalidated = true
                            emitSnapshot()
                            return
                        }
                        retireObsoletePartition(invalidateInFlightReconcile: true)
                        return
                    }
                    let serverJob = pending.jobs.first { $0.jobId == rec.jobId }
                    let safeToClear = serverJob == nil
                        || serverJob?.executionState.isTerminal == true
                        || serverJob?.dispatchEpoch != rec.dispatchEpoch
                    if safeToClear, partitionKey == expectedKey, state.pendingResults[rec.jobId] == rec {
                        var nextState = state
                        nextState.pendingResults.removeValue(forKey: rec.jobId)
                        nextState.approvedSnapshots.removeValue(forKey: rec.jobId)
                        nextState.completedJobIds.insert(rec.jobId)
                        _ = try? commit(nextState)
                    }
                } catch {
                    if Self.isExplicitDisabledError(error) {
                        handleExplicitDisabled(expectedKey: expectedKey)
                        return
                    }
                }
            } catch {
                if Self.isExplicitDisabledError(error) {
                    handleExplicitDisabled(expectedKey: expectedKey)
                }
                // Keep buffered for next heartbeat / reconnect reconcile
            }
        }
        emitSnapshot()
    }

    /// Wait for any in-flight auto-approve and execution tasks (used in deterministic tests).
    public func waitForAllRunningJobs() async {
        while !autoApproveTasks.isEmpty || !runningTasks.isEmpty {
            let autoTasks = Array(autoApproveTasks.values)
            for t in autoTasks { await t.value }
            let runTasks = Array(runningTasks.values)
            for t in runTasks { await t.value }
        }
    }

    private func markDisconnected() {
        connectionEpoch = nil
        backhaulReady = .offline
        lastHeartbeatAckedAtMs = nil
        var nextState = state
        var mutated = false
        for (id, var rec) in nextState.activeJobs where !rec.reconciling {
            rec.reconciling = true
            nextState.activeJobs[id] = rec
            mutated = true
        }
        if mutated { _ = try? commit(nextState) }
        emitSnapshot()
    }

    private func activeSummaries() -> [EdgeActiveJobSummary] {
        state.activeJobs.values.map { EdgeActiveJobSummary(jobId: $0.jobId, resumable: $0.resumable) }
    }

    private func commit(_ next: EdgePartitionState) throws {
        guard !invalidated else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated")
        }
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active edge partition")
        }
        try store.save(next, for: key)
        state = next
        dirtyStateNeedsPersist = false
    }

    private func emitSnapshot() {
        guard !invalidated else { return }
        onSnapshot?(currentSnapshot)
    }

    private func decodePendingJob(from payload: [String: EdgeJSONValue]) -> EdgePendingJob? {
        guard let data = try? JSONEncoder().encode(EdgeJSONValue.object(payload)) else { return nil }
        return try? JSONDecoder().decode(EdgePendingJob.self, from: data)
    }
}
