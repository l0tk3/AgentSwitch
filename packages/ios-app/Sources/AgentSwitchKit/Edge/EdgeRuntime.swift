import Foundation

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
    private let nowMs: @Sendable () -> Int64
    private let onSnapshot: (@Sendable (EdgeRuntimeSnapshot) -> Void)?

    private var gate: EdgeExecutionGate
    private var localNetwork: EdgeLocalNetworkAvailability
    private var networkEpoch: String?

    private var partitionKey: EdgePartitionKey?
    private var state = EdgePartitionState()
    private var connectionEpoch: String?
    private var backhaulReady: EdgeBackhaulState = .offline
    private var lastHeartbeatAckedAtMs: Int64?
    private var disabledByMac = false
    private var reconciling = false
    private var gapPendingReconcile = false
    private var invalidated = false
    private var runningTasks: [String: Task<Void, Never>] = [:]

    public init(
        nodeFingerprint: String,
        deviceId: String,
        api: any EdgeBackhaulAPI,
        store: any EdgePartitionStoring,
        executor: any EdgeCapabilityExecuting,
        gate: EdgeExecutionGate,
        localNetwork: EdgeLocalNetworkAvailability = .undetermined,
        networkEpoch: String? = nil,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        onSnapshot: (@Sendable (EdgeRuntimeSnapshot) -> Void)? = nil
    ) {
        self.nodeFingerprint = nodeFingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.deviceId = deviceId
        self.api = api
        self.store = store
        self.executor = executor
        self.gate = gate
        self.localNetwork = localNetwork
        self.networkEpoch = networkEpoch
        self.nowMs = nowMs
        self.onSnapshot = onSnapshot
    }

    /// Permanently invalidates this runtime instance when switching Macs or disconnecting (#6728).
    public func invalidate() {
        invalidated = true
        gate = EdgeExecutionGate(isForeground: false, isDeviceUnlocked: false, isAppUnlocked: false, edgeEnabled: false)
        connectionEpoch = nil
        backhaulReady = .offline
        lastHeartbeatAckedAtMs = nil
        for task in runningTasks.values { task.cancel() }
        runningTasks.removeAll()
    }

    public var currentSnapshot: EdgeRuntimeSnapshot {
        let effectiveBackhaul: EdgeBackhaulState
        if backhaulReady == .ready {
            if let lastAck = lastHeartbeatAckedAtMs, nowMs() - lastAck <= Self.heartbeatStaleMs {
                effectiveBackhaul = .ready
            } else {
                effectiveBackhaul = .unknown
            }
        } else {
            effectiveBackhaul = backhaulReady
        }
        let pending = state.pendingJobs.values
            .filter { job in
                guard job.cancelRequestedAt == nil, !state.canceledJobIds.contains(job.jobId) else { return false }
                if job.executionState == .pendingApproval { return true }
                // Queued jobs without a matching local grant/approval must surface for explicit re-approval (#6728)
                if job.executionState == .queued,
                   state.approvedSnapshots[job.jobId] == nil,
                   matchingGrant(for: job) == nil {
                    return true
                }
                return false
            }
            .sorted { $0.createdAt < $1.createdAt }
        return EdgeRuntimeSnapshot(
            backhaulReady: effectiveBackhaul,
            canAcceptNewJob: !invalidated && gate.canAcceptNewJob,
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
        if wasAccepting != next.canAcceptNewJob, let pe = partitionKey?.pairingEpoch, let ce = connectionEpoch {
            _ = try? await api.edgeHeartbeat(EdgeHeartbeatBody(
                pairingEpoch: pe,
                connectionEpoch: ce,
                canAcceptNewJob: gate.canAcceptNewJob,
                activeJobs: activeSummaries(),
                networkEpoch: networkEpoch
            ))
        }
    }

    public func updateNetwork(localNetwork: EdgeLocalNetworkAvailability? = nil, networkEpoch: String?) async {
        guard !invalidated else { return }
        if let localNetwork { self.localNetwork = localNetwork }
        let changed = self.networkEpoch != networkEpoch
        self.networkEpoch = networkEpoch
        if changed {
            var nextState = state
            var mutated = false
            for (jobId, saved) in nextState.approvedSnapshots where saved.snapshot.targetOrigin != nil {
                if saved.snapshot.networkEpoch != networkEpoch {
                    nextState.approvedSnapshots.removeValue(forKey: jobId)
                    mutated = true
                }
            }
            let beforeGrants = nextState.savedGrants.count
            nextState.savedGrants.removeAll { $0.targetOrigin != nil && $0.networkEpoch != networkEpoch }
            if nextState.savedGrants.count != beforeGrants { mutated = true }
            if mutated { _ = try? commit(nextState) }

            if let pe = partitionKey?.pairingEpoch, let ce = connectionEpoch {
                _ = try? await api.edgeHeartbeat(EdgeHeartbeatBody(
                    pairingEpoch: pe,
                    connectionEpoch: ce,
                    canAcceptNewJob: gate.canAcceptNewJob,
                    activeJobs: activeSummaries(),
                    networkEpoch: networkEpoch
                ))
            }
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
        reconciling = true
        defer { reconciling = false }

        let caps = EdgeMobileCapabilities.manifests(localNetwork: localNetwork)
        let regBody = EdgeRegisterBody(
            platform: "ios",
            capabilities: caps,
            canAcceptNewJob: gate.canAcceptNewJob,
            activeJobs: activeSummaries(),
            networkEpoch: networkEpoch
        )
        let provider: EdgeRegisteredProvider
        do {
            provider = try await api.edgeRegisterProvider(regBody)
            disabledByMac = false
        } catch let err as APIError where err.edgeErrorCode == .edgeDisabled || err == .http(status: 403, message: "edge_disabled") {
            disabledByMac = true
            backhaulReady = .offline
            lastHeartbeatAckedAtMs = nil
            emitSnapshot()
            throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
        }

        let pending = try await api.edgePendingJobs()
        let key = EdgePartitionKey(nodeFingerprint: nodeFingerprint, deviceId: deviceId, pairingEpoch: pending.pairingEpoch)
        // Strict store.load: NEVER swallow read error and overwrite unreadable partition (#6732 ②)
        let baseState: EdgePartitionState
        if partitionKey == key {
            baseState = state
        } else {
            baseState = try store.load(for: key)
        }

        var nextState = baseState
        let liveById = Dictionary(uniqueKeysWithValues: pending.jobs.map { ($0.jobId, $0) })
        nextState.pendingJobs = liveById
        for job in pending.jobs where job.cancelRequestedAt != nil || job.executionState == .canceled {
            nextState.canceledJobIds.insert(job.jobId)
            runningTasks[job.jobId]?.cancel()
        }
        if pending.cursor > nextState.cursor {
            nextState.cursor = pending.cursor
        }
        // Prune expired local grants
        let now = nowMs()
        nextState.savedGrants.removeAll { $0.expiresAtMs <= now }

        // Detect orphaned post-restart active jobs with no live worker (#6728 ③, #6735 B4)
        var orphanedUnknowns: [EdgeActiveJobRecord] = []
        var orphanedInterrupted: [EdgeActiveJobRecord] = []
        for (jobId, activeRec) in nextState.activeJobs where runningTasks[jobId] == nil {
            if let serverJob = liveById[jobId], !serverJob.executionState.isTerminal {
                if nextState.pendingResults[jobId] == nil {
                    if activeRec.mayHaveSideEffect {
                        orphanedUnknowns.append(activeRec)
                    } else {
                        orphanedInterrupted.append(activeRec)
                    }
                    nextState.activeJobs.removeValue(forKey: jobId)
                }
            } else {
                nextState.activeJobs.removeValue(forKey: jobId)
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
        }

        // Mandatory atomic disk commit BEFORE updating in-memory state, clearing gap flag, or sending any notice-ack (#6727 ②)
        try store.save(nextState, for: key)
        partitionKey = key
        state = nextState
        gapPendingReconcile = false

        // Notice-ack ONLY AFTER disk commit succeeded (receipt only, never grants execution)
        for job in pending.jobs where job.executionState == .pendingApproval && job.deliveryState == .pending && job.cancelRequestedAt == nil {
            _ = try? await api.edgeNoticeAck(jobId: job.jobId)
        }

        // Flush buffered terminal results (including newly created post-restart `.unknown` reports)
        await flushPendingResults()

        // If gate allows, claim queued jobs matching an existing local approval OR valid persisted grant (#6732 ①)
        if gate.canAcceptNewJob {
            for job in pending.jobs where job.executionState == .queued && job.cancelRequestedAt == nil {
                if runningTasks[job.jobId] == nil && !state.completedJobIds.contains(job.jobId) && !state.canceledJobIds.contains(job.jobId) {
                    if try ensureLocalApprovalForQueued(job: job) != nil {
                        _ = try? await claimAndRunQueued(job: job)
                    }
                }
            }
        }

        _ = provider
        emitSnapshot()
        return state.cursor
    }

    /// Runs the reverse-SSE stream loop starting strictly from `after = S` until cancelled or disconnected.
    public func runStreamOnce() async throws {
        let cursor = try await registerAndReconcile()
        let chunks: AsyncThrowingStream<Data, Error>
        do {
            (_, chunks) = try await api.edgeStream(after: cursor)
        } catch let err as APIError where err.edgeErrorCode == .edgeDisabled {
            disabledByMac = true
            backhaulReady = .offline
            lastHeartbeatAckedAtMs = nil
            emitSnapshot()
            throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
        }
        var parser = SSEParser()
        do {
            for try await chunk in chunks {
                let events = parser.feed(chunk)
                for ev in events {
                    await handleSSEMessage(ev)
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
            connectionEpoch = hb.connectionEpoch
            do {
                let reply = try await api.edgeHeartbeat(EdgeHeartbeatBody(
                    pairingEpoch: hb.pairingEpoch,
                    connectionEpoch: hb.connectionEpoch,
                    canAcceptNewJob: gate.canAcceptNewJob,
                    activeJobs: activeSummaries(),
                    networkEpoch: networkEpoch
                ))
                if reply.ok {
                    backhaulReady = .ready
                    lastHeartbeatAckedAtMs = nowMs()
                    // Healthy heartbeats retry buffered terminal results after transient 503 (#6732 ②)
                    if !state.pendingResults.isEmpty {
                        await flushPendingResults()
                    }
                } else {
                    backhaulReady = .unknown
                    lastHeartbeatAckedAtMs = nil
                }
            } catch {
                backhaulReady = .unknown
                lastHeartbeatAckedAtMs = nil
            }
            emitSnapshot()

        case "gap":
            guard let gap = try? JSONDecoder().decode(EdgeGapEvent.self, from: data) else { return }
            guard let key = partitionKey, gap.pairingEpoch == key.pairingEpoch else { return }
            backhaulReady = .unknown
            lastHeartbeatAckedAtMs = nil
            // Stop consuming sequenced SSE events until full reconcile succeeds (#6728 ②, #6732 ②)
            gapPendingReconcile = true
            emitSnapshot()
            _ = try? await registerAndReconcile()

        default:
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
                if job.cancelRequestedAt != nil { nextState.canceledJobIds.insert(job.jobId) }
                nextState.cursor = env.seq
                // Atomic disk write MUST succeed BEFORE advancing cursor or sending notice-ack (#6727 ②, #6732 ②)
                do {
                    try commit(nextState)
                } catch {
                    return
                }
                if job.executionState == .pendingApproval && job.cancelRequestedAt == nil && !state.canceledJobIds.contains(job.jobId) {
                    _ = try? await api.edgeNoticeAck(jobId: job.jobId)
                } else if job.executionState == .queued, gate.canAcceptNewJob, !reconciling,
                          runningTasks[job.jobId] == nil,
                          !state.completedJobIds.contains(job.jobId),
                          !state.canceledJobIds.contains(job.jobId) {
                    if (try? ensureLocalApprovalForQueued(job: job)) != nil {
                        _ = try? await claimAndRunQueued(job: job)
                    }
                }
            } else {
                gapPendingReconcile = true
                _ = try? await registerAndReconcile()
            }

        case "job_cancel_requested", "job_canceled", "job_expired", "job_terminal":
            if let jobId = env.jobId {
                var nextState = state
                nextState.pendingJobs.removeValue(forKey: jobId)
                if env.eventType == "job_cancel_requested" || env.eventType == "job_canceled" {
                    nextState.canceledJobIds.insert(jobId)
                }
                nextState.cursor = env.seq
                do {
                    try commit(nextState)
                } catch {
                    return
                }
                if env.eventType == "job_cancel_requested" || env.eventType == "job_canceled" {
                    runningTasks[jobId]?.cancel()
                }
            }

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
        guard !invalidated, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground and unlocked state required for approval")
        }
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active edge partition")
        }
        guard let job = state.pendingJobs[jobId] else {
            throw EdgeFailure(.edgeNotFound, localDetail: "pending job not found")
        }
        guard job.pairingEpoch == key.pairingEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "job pairingEpoch mismatch")
        }
        guard job.cancelRequestedAt == nil, !state.canceledJobIds.contains(job.jobId) else {
            throw EdgeFailure(.edgeExpired, localDetail: "job already has cancel request")
        }
        guard let paramsDigest = job.paramsDigest, !paramsDigest.isEmpty else {
            throw EdgeFailure(.edgeBadRequest, localDetail: "pending job missing paramsDigest")
        }

        let resolvedTargetIdentity = targetIdentity ?? job.targetIdentity
        if let origin = job.targetOrigin {
            guard localNetwork != .denied else {
                throw EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied")
            }
            guard let net = networkEpoch, !net.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "networkEpoch required for network capability approval")
            }
            if origin.lowercased().hasPrefix("https://") {
                guard let id = resolvedTargetIdentity, id.lowercased().hasPrefix("tls_sha256:") else {
                    throw EdgeFailure(.edgeBadRequest, localDetail: "tls_sha256 targetIdentity is required before approving https targets")
                }
            }
        }
        let resolvedCredVersion = credentialVersion ?? job.resolvedCredentialVersion
        if job.resolvedCredentialVersion == "pending_device" && resolvedCredVersion == "pending_device" {
            throw EdgeFailure(.edgeBadRequest, localDetail: "concrete credentialVersion required for local_device_secret")
        }

        let snapshot = EdgeApprovalSnapshot(
            requesterScope: job.requesterScope,
            pairingEpoch: job.pairingEpoch,
            networkEpoch: job.targetOrigin != nil ? networkEpoch : nil,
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

        // Mandatory atomic disk write BEFORE submitting /approval (#6727 ②, #6732 ②)
        let saved = EdgeSavedApproval(
            jobId: job.jobId,
            paramsDigest: paramsDigest,
            snapshot: snapshot,
            approvedAtMs: nowMs(),
            allowApprovedPrivate: allowApprovedPrivate
        )
        var preSubmitState = state
        preSubmitState.approvedSnapshots[job.jobId] = saved
        try commit(preSubmitState)

        let reply: EdgeApprovalReply
        do {
            reply = try await api.edgeSubmitApproval(
                jobId: job.jobId,
                body: EdgeApprovalBody(decision: "approve", grantTtlSec: grantTtlSec, snapshot: snapshot)
            )
        } catch {
            var rollbackState = state
            rollbackState.approvedSnapshots.removeValue(forKey: job.jobId)
            _ = try? commit(rollbackState)
            throw error
        }

        guard reply.ok else {
            var rollbackState = state
            rollbackState.approvedSnapshots.removeValue(forKey: job.jobId)
            _ = try? commit(rollbackState)
            throw EdgeFailure(.edgeDenied, localDetail: "approval reply not ok")
        }

        var postSubmitState = state
        postSubmitState.pendingJobs.removeValue(forKey: job.jobId)
        try commit(postSubmitState)
        emitSnapshot()

        if let lease = reply.lease {
            let expectedEpoch = job.dispatchEpoch + 1
            guard reply.dispatchEpoch == expectedEpoch else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "approval reply dispatchEpoch mismatch")
            }
            try startVerifiedExecution(job: job, saved: saved, lease: lease, expectedDispatchEpoch: expectedEpoch)
        }

        // Persist local TTL grant ONLY AFTER valid approval reply & lease verification succeeded,
        // ONLY when user requested a TTL grant, and capped to user/risk max TTL (#6773 ②)
        let now = nowMs()
        if let requestedTtl = grantTtlSec, requestedTtl > 0,
           let grantId = reply.grantId, !grantId.isEmpty,
           let serverGrantExp = reply.grantExpiresAt, serverGrantExp > now {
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
                    expiresAtMs: cappedExp
                )
                var grantState = state
                grantState.savedGrants.removeAll { $0.grantId == grantId }
                grantState.savedGrants.append(grant)
                try commit(grantState)
            }
        }
        return reply
    }

    /// Foreground user denial for a pending job.
    public func deny(jobId: String) async throws {
        guard !invalidated, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground and unlocked state required for denial")
        }
        _ = try await api.edgeSubmitApproval(jobId: jobId, body: EdgeApprovalBody(decision: "deny"))
        var nextState = state
        nextState.pendingJobs.removeValue(forKey: jobId)
        nextState.approvedSnapshots.removeValue(forKey: jobId)
        try commit(nextState)
        emitSnapshot()
    }

    /// Claim a pre-approved `queued` job and execute after single-source `ExecLease` verification.
    @discardableResult
    public func claimAndRunQueued(job: EdgePendingJob) async throws -> EdgeClaimReply {
        guard !invalidated, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "cannot claim new job while locked or backgrounded")
        }
        guard job.cancelRequestedAt == nil, !state.canceledJobIds.contains(job.jobId) else {
            throw EdgeFailure(.edgeExpired, localDetail: "queued job already canceled")
        }
        guard let saved = try ensureLocalApprovalForQueued(job: job) else {
            throw EdgeFailure(.edgeDenied, localDetail: "missing locally saved approval or matching grant")
        }
        let claimNetworkEpoch: String?
        if let origin = saved.snapshot.targetOrigin, !origin.isEmpty {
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
        let claim = try await api.edgeClaimJob(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch, networkEpoch: claimNetworkEpoch)
        try startVerifiedExecution(job: job, saved: saved, lease: claim.lease, expectedDispatchEpoch: job.dispatchEpoch)
        return claim
    }

    // MARK: - Single-Source Verification & Post-Await Execution Re-Checks

    private func matchingGrant(for job: EdgePendingJob) -> EdgeSavedGrant? {
        let now = nowMs()
        return state.savedGrants.first { $0.matches(job, currentNetworkEpoch: networkEpoch, nowMs: now) }
    }

    private func ensureLocalApprovalForQueued(job: EdgePendingJob) throws -> EdgeSavedApproval? {
        if let existing = state.approvedSnapshots[job.jobId] {
            return existing
        }
        guard let grant = matchingGrant(for: job),
              let materialized = grant.materializeApproval(for: job, nowMs: nowMs()) else {
            return nil
        }
        var nextState = state
        nextState.approvedSnapshots[job.jobId] = materialized
        try commit(nextState)
        return materialized
    }

    /// Re-verifies ALL runtime execution preconditions right after any `await` boundary (#6727 ①, #6732 ③).
    private func verifyRuntimePreconditions(job: EdgePendingJob, saved: EdgeSavedApproval, lease: EdgeExecLease) throws {
        guard !invalidated else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated")
        }
        guard !gapPendingReconcile else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "gap reconcile pending")
        }
        guard gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "app locked or backgrounded before execution")
        }
        guard let key = partitionKey, key.pairingEpoch == lease.pairingEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "partition pairingEpoch diverged")
        }
        guard nowMs() < lease.leaseExpiresAt else {
            throw EdgeFailure(.edgeExpired, localDetail: "exec lease expired")
        }
        if job.cancelRequestedAt != nil || state.canceledJobIds.contains(job.jobId) {
            throw EdgeFailure(.edgeExpired, localDetail: "job canceled before execution")
        }
        if let expectedOrigin = saved.snapshot.targetOrigin, !expectedOrigin.isEmpty {
            // Network capabilities require non-denied local network, unchanged exact networkEpoch,
            // AND matching server-echoed `lease.networkEpoch` (#6727 ①, #6732 ③, #6737, #6744)
            guard localNetwork != .denied else {
                throw EdgeFailure(.edgeCapabilityUnavailable, localDetail: "local network permission denied before execution")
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
    private func startVerifiedExecution(job: EdgePendingJob, saved: EdgeSavedApproval, lease: EdgeExecLease, expectedDispatchEpoch: Int) throws {
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active partition")
        }
        guard !state.completedJobIds.contains(job.jobId), runningTasks[job.jobId] == nil else {
            return
        }

        // Intercept cancel-after-lease BEFORE executing anything (#6677)
        if job.cancelRequestedAt != nil || state.canceledJobIds.contains(job.jobId) {
            Task { [weak self] in
                await self?.recordAndSubmitTerminal(
                    jobId: job.jobId,
                    dispatchEpoch: lease.dispatchEpoch,
                    state: .canceled,
                    result: nil,
                    errorCode: nil,
                    targetReachable: nil
                )
            }
            return
        }

        // Re-check all runtime preconditions AFTER `/approval` or `/claim` await returned (#6727 ①, #6732 ③)
        do {
            try verifyRuntimePreconditions(job: job, saved: saved, lease: lease)
        } catch let err as EdgeFailure {
            let termState: EdgeExecutionState = (err.code == .edgeExpired && state.canceledJobIds.contains(job.jobId)) ? .canceled : .failed
            Task { [weak self] in
                await self?.recordAndSubmitTerminal(
                    jobId: job.jobId,
                    dispatchEpoch: lease.dispatchEpoch,
                    state: termState,
                    result: nil,
                    errorCode: termState == .canceled ? nil : err.code,
                    targetReachable: nil
                )
            }
            throw err
        }

        // Verify lease & parse ONLY `canonicalParamsJson` BEFORE starting execution (#6641/#6649/#6661/#6737)
        let verifiedParams: [String: EdgeJSONValue]
        do {
            let expectedLeaseNet = (saved.snapshot.targetOrigin?.isEmpty == false) ? saved.snapshot.networkEpoch : nil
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
        try commit(nextState)
        emitSnapshot()

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runVerifiedJob(job: job, saved: saved, lease: lease, verifiedParams: verifiedParams)
        }
        runningTasks[job.jobId] = task
    }

    private func runVerifiedJob(
        job: EdgePendingJob,
        saved: EdgeSavedApproval,
        lease: EdgeExecLease,
        verifiedParams: [String: EdgeJSONValue]
    ) async {
        let dispatchEpoch = lease.dispatchEpoch
        defer {
            runningTasks.removeValue(forKey: job.jobId)
            emitSnapshot()
        }

        _ = try? await api.edgeReportProgress(jobId: job.jobId, dispatchEpoch: dispatchEpoch, step: .started)

        // Re-check ALL runtime preconditions AFTER `await edgeReportProgress(.started)` and IMMEDIATELY before executor! (#6727 ①, #6732 ③)
        do {
            try verifyRuntimePreconditions(job: job, saved: saved, lease: lease)
        } catch let err as EdgeFailure {
            let isCancel = state.canceledJobIds.contains(job.jobId)
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                state: isCancel ? .canceled : .failed,
                result: nil,
                errorCode: isCancel ? nil : err.code,
                targetReachable: nil
            )
            return
        } catch {
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                state: .failed,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil
            )
            return
        }

        // Exact remaining lease timeout — NEVER inflate `< 1s` to `1s`! (#6727 ①)
        let remainingMs = lease.leaseExpiresAt - nowMs()
        guard remainingMs > 0 else {
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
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
                try await self.verifyRuntimePreconditions(job: job, saved: saved, lease: lease)
            }
        )

        do {
            let output = try await executor.execute(ctx) { [weak self] step in
                Task { [weak self] in
                    await self?.reportStep(jobId: job.jobId, dispatchEpoch: dispatchEpoch, step: step)
                }
            }
            await reportStep(jobId: job.jobId, dispatchEpoch: dispatchEpoch, step: .uploading)
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                state: .succeeded,
                result: output.result,
                errorCode: nil,
                targetReachable: output.targetReachable
            )
        } catch is CancellationError {
            let mayHaveSideEffect = state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false
            let isMutating = job.resolvedRisk == .mutating
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                state: (mayHaveSideEffect && isMutating) ? .unknown : .canceled,
                result: nil,
                errorCode: nil,
                targetReachable: nil
            )
        } catch let err as EdgeFailure {
            let mayHaveSideEffect = err.responseReceived || (state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false)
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
                state: termState,
                result: nil,
                errorCode: err.code,
                targetReachable: reachReport
            )
        } catch {
            let mayHaveSideEffect = state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false
            let isMutating = job.resolvedRisk == .mutating
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                state: (mayHaveSideEffect && isMutating) ? .unknown : .failed,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil
            )
        }
    }

    private func reportStep(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async {
        if var rec = state.activeJobs[jobId] {
            rec.lastStep = step
            var nextState = state
            nextState.activeJobs[jobId] = rec
            _ = try? commit(nextState)
        }
        _ = try? await api.edgeReportProgress(jobId: jobId, dispatchEpoch: dispatchEpoch, step: step)
    }

    private func recordAndSubmitTerminal(
        jobId: String,
        dispatchEpoch: Int,
        state terminalState: EdgeExecutionState,
        result: [String: EdgeJSONValue]?,
        errorCode: EdgeErrorCode?,
        targetReachable: EdgeTargetReachableReport?
    ) async {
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

        let record = EdgePendingResultRecord(
            jobId: jobId,
            dispatchEpoch: dispatchEpoch,
            state: finalState,
            result: finalResult,
            errorCode: finalErrorCode,
            targetReachable: targetReachable,
            recordedAtMs: nowMs()
        )
        var nextState = state
        nextState.activeJobs.removeValue(forKey: jobId)
        nextState.pendingResults[jobId] = record
        // Persist buffered result before attempting upload; if disk fails, keep in-memory state cleanly updated
        if (try? commit(nextState)) == nil {
            state = nextState
        }
        emitSnapshot()
        await flushPendingResults()
    }

    /// Idempotently flushes locally buffered terminal results until Daemon replies `ok && deliveryAcked && jobId == rec.jobId` (#6727 ③).
    public func flushPendingResults() async {
        guard !invalidated, let expectedKey = partitionKey else { return }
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
                if partitionKey == expectedKey, state.pendingResults[rec.jobId] == rec {
                    var nextState = state
                    nextState.pendingResults.removeValue(forKey: rec.jobId)
                    nextState.approvedSnapshots.removeValue(forKey: rec.jobId)
                    _ = try? commit(nextState)
                }
            } catch {
                // Keep buffered for next heartbeat / reconnect reconcile
            }
        }
        emitSnapshot()
    }

    /// Wait for any in-flight execution tasks (used in deterministic tests).
    public func waitForAllRunningJobs() async {
        let tasks = Array(runningTasks.values)
        for t in tasks { await t.value }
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
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active edge partition")
        }
        try store.save(next, for: key)
        state = next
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
