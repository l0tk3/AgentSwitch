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

/// Core reverse-SSE Edge provider engine (§1.1, §1.3, §2.2, #6641/#6649/#6661):
/// 1. Registers provider (`POST /edge/providers/register`) with static capabilities + TN3179 dynamic availability.
/// 2. Atomically fetches `GET /edge/jobs/pending` → persists `{ snapshot, cursor: S, pairingEpoch, jobs }` under
///    `(fullNodeFingerprint, deviceId, pairingEpoch)` BEFORE opening `GET /edge/stream?after=S`.
/// 3. Never uses `SSEParser.lastId` as durable receipt; advances persisted `cursor` ONLY AFTER full parse & atomic disk write.
/// 4. Answers authenticated `event: heartbeat` via `POST /edge/heartbeat` bound to `(pairingEpoch, connectionEpoch)`.
/// 5. On `event: gap`, triggers full `GET /edge/jobs/pending` reconcile before starting any job.
/// 6. Strictly separates `notice-ack` (receipt only) from foreground `approval` (complete frozen snapshot → `ExecLease`).
/// 7. Verifies `ExecLease` single-source (`SHA-256(UTF8(canonicalParamsJson)) == savedApproval.paramsDigest`) and parses ONLY `canonicalParamsJson`.
/// 8. Buffers terminal results and retries `POST /edge/jobs/:id/result` idempotently until `deliveryAcked: true`.
public actor EdgeRuntime {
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
    private var disabledByMac = false
    private var reconciling = false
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

    public var currentSnapshot: EdgeRuntimeSnapshot {
        let pending = state.pendingJobs.values
            .filter { $0.executionState == .pendingApproval && $0.cancelRequestedAt == nil }
            .sorted { $0.createdAt < $1.createdAt }
        return EdgeRuntimeSnapshot(
            backhaulReady: backhaulReady,
            canAcceptNewJob: gate.canAcceptNewJob,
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
        let wasAccepting = gate.canAcceptNewJob
        gate = next
        if !next.isForeground || !next.isDeviceUnlocked || !next.isAppUnlocked {
            // Mark in-flight active jobs as reconciling on lock/background rather than prematurely `interrupted` (§1.3)
            var mutated = false
            for (id, var rec) in state.activeJobs where !rec.reconciling {
                rec.reconciling = true
                state.activeJobs[id] = rec
                mutated = true
            }
            if mutated { persist() }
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
        if let localNetwork { self.localNetwork = localNetwork }
        let changed = self.networkEpoch != networkEpoch
        self.networkEpoch = networkEpoch
        if changed {
            // Network change invalidates stale network-bound local approval snapshots (§2.2)
            for (jobId, saved) in state.approvedSnapshots where saved.snapshot.targetOrigin != nil {
                if saved.snapshot.networkEpoch != networkEpoch {
                    state.approvedSnapshots.removeValue(forKey: jobId)
                }
            }
            persist()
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
    /// `(fullNodeFingerprint, deviceId, pairingEpoch)`, reconcile active jobs, flush buffered results, and return cursor `S`.
    @discardableResult
    public func registerAndReconcile() async throws -> Int {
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
            emitSnapshot()
            throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
        }

        let pending = try await api.edgePendingJobs()
        let key = EdgePartitionKey(nodeFingerprint: nodeFingerprint, deviceId: deviceId, pairingEpoch: pending.pairingEpoch)
        if partitionKey != key {
            partitionKey = key
            state = (try? store.load(for: key)) ?? EdgePartitionState()
        }

        // Apply atomic snapshot & advance persisted cursor only after loading partition
        let liveIds = Set(pending.jobs.map(\.jobId))
        state.pendingJobs = Dictionary(uniqueKeysWithValues: pending.jobs.map { ($0.jobId, $0) })
        for job in pending.jobs where job.cancelRequestedAt != nil || job.executionState == .canceled {
            state.canceledJobIds.insert(job.jobId)
            runningTasks[job.jobId]?.cancel()
        }
        if pending.cursor > state.cursor {
            state.cursor = pending.cursor
        }
        // Drop local active jobs that server no longer tracks as active (already terminal/expired on server)
        for jobId in Array(state.activeJobs.keys) where !liveIds.contains(jobId) && runningTasks[jobId] == nil {
            state.activeJobs.removeValue(forKey: jobId)
        }
        persist()

        // Send notice-ack for newly received pending_approval notices (receipt ONLY, never grants execution)
        for job in pending.jobs where job.executionState == .pendingApproval && job.deliveryState == .pending {
            _ = try? await api.edgeNoticeAck(jobId: job.jobId)
        }

        // Flush any locally buffered terminal results idempotently until deliveryAcked == true
        await flushPendingResults()

        // If gate allows, auto-claim any queued jobs that already have a valid local approval snapshot
        if gate.canAcceptNewJob {
            for job in pending.jobs where job.executionState == .queued && job.cancelRequestedAt == nil {
                if state.approvedSnapshots[job.jobId] != nil && runningTasks[job.jobId] == nil && !state.completedJobIds.contains(job.jobId) {
                    _ = try? await claimAndRunQueued(job: job)
                }
            }
        }

        _ = provider // registered & bound
        emitSnapshot()
        return state.cursor
    }

    /// Runs the reverse-SSE stream loop starting strictly from `after = S` until cancelled or disconnected.
    public func runStreamOnce() async throws {
        let cursor = try await registerAndReconcile()
        let (_, chunks) = try await api.edgeStream(after: cursor)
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

    /// Process a single completely parsed SSE message (also directly testable in unit tests).
    public func handleSSEMessage(_ message: SSEMessage) async {
        let data = Data(message.data.utf8)
        switch message.event {
        case "heartbeat":
            guard let hb = try? JSONDecoder().decode(EdgeHeartbeatEvent.self, from: data) else { return }
            guard let key = partitionKey, hb.pairingEpoch == key.pairingEpoch else { return }
            connectionEpoch = hb.connectionEpoch
            do {
                _ = try await api.edgeHeartbeat(EdgeHeartbeatBody(
                    pairingEpoch: hb.pairingEpoch,
                    connectionEpoch: hb.connectionEpoch,
                    canAcceptNewJob: gate.canAcceptNewJob,
                    activeJobs: activeSummaries(),
                    networkEpoch: networkEpoch
                ))
                backhaulReady = .ready
            } catch {
                backhaulReady = .unknown
            }
            emitSnapshot()

        case "gap":
            guard let gap = try? JSONDecoder().decode(EdgeGapEvent.self, from: data) else { return }
            _ = gap
            backhaulReady = .unknown
            emitSnapshot()
            // Full reconcile BEFORE starting any job (§1.1 #1)
            _ = try? await registerAndReconcile()

        default:
            guard let env = try? JSONDecoder().decode(EdgeEventEnvelope.self, from: data) else { return }
            guard let key = partitionKey, env.pairingEpoch == key.pairingEpoch else { return }
            await applySequencedEvent(env)
        }
    }

    private func applySequencedEvent(_ env: EdgeEventEnvelope) async {
        switch env.eventType {
        case "job_pending_approval", "job_queued":
            // Re-fetch sanitized pending job metadata or decode from payload, persist FIRST, THEN advance cursor!
            if let job = decodePendingJob(from: env.payload) {
                state.pendingJobs[job.jobId] = job
                if env.seq > state.cursor { state.cursor = env.seq }
                persist()
                if job.executionState == .pendingApproval {
                    _ = try? await api.edgeNoticeAck(jobId: job.jobId)
                } else if job.executionState == .queued, gate.canAcceptNewJob, !reconciling,
                          state.approvedSnapshots[job.jobId] != nil,
                          runningTasks[job.jobId] == nil,
                          !state.completedJobIds.contains(job.jobId) {
                    _ = try? await claimAndRunQueued(job: job)
                }
            } else {
                // Incomplete payload: advance cursor only after full reconcile persists state
                _ = try? await registerAndReconcile()
            }

        case "job_cancel_requested", "job_canceled", "job_expired", "job_terminal":
            if let jobId = env.jobId {
                state.pendingJobs.removeValue(forKey: jobId)
                if env.eventType == "job_cancel_requested" || env.eventType == "job_canceled" {
                    state.canceledJobIds.insert(jobId)
                    runningTasks[jobId]?.cancel()
                }
                if env.seq > state.cursor { state.cursor = env.seq }
                persist()
            }

        default:
            if env.seq > state.cursor {
                state.cursor = env.seq
                persist()
            }
        }
        emitSnapshot()
    }

    /// Foreground user approval for a pending job (§1.1 #3, §2.2, #6641/#6649/#6661).
    /// Requires `gate.canAcceptNewJob == true` (foreground + device unlocked + AppLock unlocked + edgeEnabled).
    @discardableResult
    public func approve(
        jobId: String,
        grantTtlSec: Int? = nil,
        targetIdentity: String? = nil,
        credentialVersion: String? = nil,
        allowApprovedPrivate: Bool = false
    ) async throws -> EdgeApprovalReply {
        guard gate.canAcceptNewJob else {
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

        // Persist locally BEFORE submitting approval so ExecLease verification compares against saved digest
        let saved = EdgeSavedApproval(
            jobId: job.jobId,
            paramsDigest: paramsDigest,
            snapshot: snapshot,
            approvedAtMs: nowMs(),
            allowApprovedPrivate: allowApprovedPrivate
        )
        state.approvedSnapshots[job.jobId] = saved
        persist()

        let reply = try await api.edgeSubmitApproval(
            jobId: job.jobId,
            body: EdgeApprovalBody(decision: "approve", grantTtlSec: grantTtlSec, snapshot: snapshot)
        )
        state.pendingJobs.removeValue(forKey: job.jobId)
        persist()
        emitSnapshot()

        if let lease = reply.lease {
            // Daemon /approval increments dispatchEpoch by +1 and matches top-level reply.dispatchEpoch (#6673)
            let expectedEpoch = job.dispatchEpoch + 1
            guard reply.dispatchEpoch == expectedEpoch else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "approval reply dispatchEpoch mismatch")
            }
            try startVerifiedExecution(job: job, saved: saved, lease: lease, expectedDispatchEpoch: expectedEpoch)
        }
        return reply
    }

    /// Foreground user denial for a pending job.
    public func deny(jobId: String) async throws {
        guard gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground and unlocked state required for denial")
        }
        _ = try await api.edgeSubmitApproval(jobId: jobId, body: EdgeApprovalBody(decision: "deny"))
        state.pendingJobs.removeValue(forKey: jobId)
        state.approvedSnapshots.removeValue(forKey: jobId)
        persist()
        emitSnapshot()
    }

    /// Claim a pre-approved `queued` job and execute after single-source `ExecLease` verification.
    public func claimAndRunQueued(job: EdgePendingJob) async throws -> EdgeClaimReply {
        guard gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "cannot claim new job while locked or backgrounded")
        }
        guard job.cancelRequestedAt == nil, !state.canceledJobIds.contains(job.jobId) else {
            throw EdgeFailure(.edgeExpired, localDetail: "queued job already canceled")
        }
        guard let saved = state.approvedSnapshots[job.jobId] else {
            throw EdgeFailure(.edgeDenied, localDetail: "missing locally saved approval snapshot")
        }
        let claim = try await api.edgeClaimJob(jobId: job.jobId, dispatchEpoch: job.dispatchEpoch)
        // Daemon /claim keeps the queued job's exact dispatchEpoch (#6673)
        try startVerifiedExecution(job: job, saved: saved, lease: claim.lease, expectedDispatchEpoch: job.dispatchEpoch)
        return claim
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

        // Verify lease & parse ONLY `canonicalParamsJson` BEFORE starting execution (#6641/#6649/#6661)
        let verifiedParams: [String: EdgeJSONValue]
        do {
            verifiedParams = try lease.verifyAndParseParams(
                expectedJobId: job.jobId,
                expectedPairingEpoch: key.pairingEpoch,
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

        let activeRec = EdgeActiveJobRecord(
            jobId: job.jobId,
            dispatchEpoch: lease.dispatchEpoch,
            lastStep: .started,
            resumable: false,
            reconciling: false,
            startedAtMs: nowMs()
        )
        state.activeJobs[job.jobId] = activeRec
        persist()
        emitSnapshot()

        let ctx = EdgeExecutionContext(
            jobId: job.jobId,
            capabilityId: job.capabilityId,
            targetOrigin: saved.snapshot.targetOrigin,
            targetIdentity: saved.snapshot.targetIdentity,
            credentialRef: saved.snapshot.credentialRef,
            credentialVersion: saved.snapshot.credentialVersion,
            allowApprovedPrivate: saved.allowApprovedPrivate,
            params: verifiedParams,
            timeoutSec: max(1, min(30, Double(lease.leaseExpiresAt - nowMs()) / 1000.0)),
            networkEpoch: saved.snapshot.networkEpoch
        )

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runVerifiedJob(ctx: ctx, dispatchEpoch: lease.dispatchEpoch)
        }
        runningTasks[job.jobId] = task
    }

    private func runVerifiedJob(ctx: EdgeExecutionContext, dispatchEpoch: Int) async {
        defer {
            runningTasks.removeValue(forKey: ctx.jobId)
            emitSnapshot()
        }

        _ = try? await api.edgeReportProgress(jobId: ctx.jobId, dispatchEpoch: dispatchEpoch, step: .started)

        do {
            let output = try await executor.execute(ctx) { [weak self] step in
                Task { [weak self] in
                    await self?.reportStep(jobId: ctx.jobId, dispatchEpoch: dispatchEpoch, step: step)
                }
            }
            await reportStep(jobId: ctx.jobId, dispatchEpoch: dispatchEpoch, step: .uploading)
            await recordAndSubmitTerminal(
                jobId: ctx.jobId,
                dispatchEpoch: dispatchEpoch,
                state: .succeeded,
                result: output.result,
                errorCode: nil,
                targetReachable: output.targetReachable
            )
        } catch is CancellationError {
            await recordAndSubmitTerminal(
                jobId: ctx.jobId,
                dispatchEpoch: dispatchEpoch,
                state: .canceled,
                result: nil,
                errorCode: nil,
                targetReachable: nil
            )
        } catch let err as EdgeFailure {
            await recordAndSubmitTerminal(
                jobId: ctx.jobId,
                dispatchEpoch: dispatchEpoch,
                state: err.code == .edgeWithheld ? .unknown : .failed,
                result: nil,
                errorCode: err.code,
                targetReachable: nil
            )
        } catch {
            await recordAndSubmitTerminal(
                jobId: ctx.jobId,
                dispatchEpoch: dispatchEpoch,
                state: .failed,
                result: nil,
                errorCode: .edgeInternalError,
                targetReachable: nil
            )
        }
    }

    private func reportStep(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async {
        if var rec = state.activeJobs[jobId] {
            rec.lastStep = step
            state.activeJobs[jobId] = rec
            persist()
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
        state.activeJobs.removeValue(forKey: jobId)
        let record = EdgePendingResultRecord(
            jobId: jobId,
            dispatchEpoch: dispatchEpoch,
            state: terminalState,
            result: result,
            errorCode: errorCode,
            targetReachable: targetReachable,
            recordedAtMs: nowMs()
        )
        state.pendingResults[jobId] = record
        persist()
        emitSnapshot()
        await flushPendingResults()
    }

    /// Idempotently flushes locally buffered terminal results until Daemon replies `deliveryAcked: true`.
    public func flushPendingResults() async {
        let buffered = Array(state.pendingResults.values)
        for rec in buffered {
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
                if reply.deliveryAcked {
                    state.pendingResults.removeValue(forKey: rec.jobId)
                    state.approvedSnapshots.removeValue(forKey: rec.jobId)
                    state.completedJobIds.insert(rec.jobId)
                    persist()
                }
            } catch let err as APIError where err.edgeErrorCode == .edgeStaleEpoch || err.edgeErrorCode == .edgeNotFound {
                // Job no longer valid on this epoch; drop local pending result to prevent infinite retry
                state.pendingResults.removeValue(forKey: rec.jobId)
                state.approvedSnapshots.removeValue(forKey: rec.jobId)
                persist()
            } catch {
                // Keep buffered for next reconnect reconcile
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
        var mutated = false
        for (id, var rec) in state.activeJobs where !rec.reconciling {
            rec.reconciling = true
            state.activeJobs[id] = rec
            mutated = true
        }
        if mutated { persist() }
        emitSnapshot()
    }

    private func activeSummaries() -> [EdgeActiveJobSummary] {
        state.activeJobs.values.map { EdgeActiveJobSummary(jobId: $0.jobId, resumable: $0.resumable) }
    }

    private func persist() {
        guard let key = partitionKey else { return }
        try? store.save(state, for: key)
    }

    private func emitSnapshot() {
        onSnapshot?(currentSnapshot)
    }

    private func decodePendingJob(from payload: [String: EdgeJSONValue]) -> EdgePendingJob? {
        guard let data = try? JSONEncoder().encode(EdgeJSONValue.object(payload)) else { return nil }
        return try? JSONDecoder().decode(EdgePendingJob.self, from: data)
    }
}
