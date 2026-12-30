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
    private let onLocalNetworkPolicyDenied: (@Sendable () -> Void)?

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
    private var dirtyStateNeedsPersist = false
    private var gapPendingReconcile = false
    private var invalidated = false
    private var sentJobIds: Set<String> = []
    private var inMemoryCanceledJobIds: Set<String> = []
    private var runningTasks: [String: Task<Void, Never>] = [:]
    private var runningNetworkJobIds: Set<String> = []
    private var inFlightSubmitJobIds: Set<String> = []

    private func isCanceled(_ jobId: String) -> Bool {
        state.canceledJobIds.contains(jobId) || inMemoryCanceledJobIds.contains(jobId)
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
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        onSnapshot: (@Sendable (EdgeRuntimeSnapshot) -> Void)? = nil,
        onLocalNetworkPolicyDenied: (@Sendable () -> Void)? = nil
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
        self.onLocalNetworkPolicyDenied = onLocalNetworkPolicyDenied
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
        if gapPendingReconcile {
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
        let pending = state.pendingJobs.values
            .filter { job in
                guard job.cancelRequestedAt == nil,
                      !isCanceled(job.jobId),
                      !state.completedJobIds.contains(job.jobId),
                      state.pendingResults[job.jobId] == nil,
                      state.inflightLeaseRequests[job.jobId] == nil,
                      !inFlightSubmitJobIds.contains(job.jobId) else { return false }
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
            canAcceptNewJob: !invalidated && !gapPendingReconcile && gate.canAcceptNewJob,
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
        // When returning to foreground/unlocked, claim any queued jobs that arrived while locked (#6793 ①)
        if !wasAccepting && next.canAcceptNewJob && !gapPendingReconcile && !reconciling {
            await claimEligibleQueuedJobs()
        }
    }

    public func updateNetwork(localNetwork: EdgeLocalNetworkAvailability? = nil, networkEpoch: String?) async {
        guard !invalidated else { return }
        if let localNetwork { self.localNetwork = localNetwork }
        let changed = self.networkEpoch != networkEpoch
        self.networkEpoch = networkEpoch
        if changed {
            // Immediately cancel any in-flight network executions bound to the obsolete network (#6793 ④)
            for jobId in runningNetworkJobIds {
                runningTasks[jobId]?.cancel()
            }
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
            networkEpoch: networkEpoch
        )
        let provider: EdgeRegisteredProvider
        do {
            provider = try await api.edgeRegisterProvider(regBody)
            guard !invalidated, reconcileGen == gen else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "superseded by newer reconcile")
            }
            disabledByMac = false
        } catch let err as APIError where err.edgeErrorCode == .edgeDisabled || err == .http(status: 403, message: "edge_disabled") {
            guard !invalidated, reconcileGen == gen else {
                throw EdgeFailure(.edgeStaleEpoch, localDetail: "superseded by newer reconcile")
            }
            disabledByMac = true
            backhaulReady = .offline
            lastHeartbeatAckedAtMs = nil
            emitSnapshot()
            throw EdgeFailure(.edgeDisabled, localDetail: "Edge disabled on Mac")
        }

        // Freeze already-settled (not currently in-flight) intents BEFORE fetching `/pending` so any approval/claim
        // started during `/pending` or in-flight when `/pending` began is NEVER cleared by an earlier snapshot (#6853).
        let settledIntentsAtRequestStart: [String: EdgeLeaseRequestIntent] = state.inflightLeaseRequests.filter { (jobId, _) in
            !inFlightSubmitJobIds.contains(jobId) && runningTasks[jobId] == nil
        }

        let pending = try await api.edgePendingJobs()
        // Re-check invalidation & generation AFTER awaits so a retired runtime or older concurrent reconcile
        // NEVER overwrites a newer pairingEpoch or newer partition state (#6793 ②, #6837 ①)
        guard !invalidated, reconcileGen == gen else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated or superseded during reconcile")
        }
        // Register pairingEpoch and pending snapshot pairingEpoch MUST match (#6793 ②)
        guard pending.pairingEpoch == provider.pairingEpoch else {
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

        var nextState = baseState
        let liveById = Dictionary(uniqueKeysWithValues: matchingJobs.map { ($0.jobId, $0) })
        // Only replace `pendingJobs` when `/pending` snapshot cursor is >= durable cursor;
        // a stale snapshot MUST NOT wipe higher-cursor SSE jobs (#6789 P0-3, #6793 ②).
        if pending.cursor >= baseState.cursor {
            nextState.pendingJobs = liveById
            nextState.cursor = pending.cursor
        } else {
            for (jobId, job) in liveById {
                if nextState.pendingJobs[jobId] == nil && !nextState.completedJobIds.contains(jobId) {
                    nextState.pendingJobs[jobId] = job
                }
            }
        }
        for job in matchingJobs where job.cancelRequestedAt != nil || job.executionState == .canceled {
            nextState.canceledJobIds.insert(job.jobId)
            inMemoryCanceledJobIds.insert(job.jobId)
            runningTasks[job.jobId]?.cancel()
        }
        // Preserve any in-memory cancellations that failed to persist during an earlier disk fault (#6796 ①)
        nextState.canceledJobIds.formUnion(inMemoryCanceledJobIds)
        // Prune expired local grants
        let now = nowMs()
        nextState.savedGrants.removeAll { $0.expiresAtMs <= now }

        // Detect orphaned post-restart active jobs with no live worker (#6728 ③, #6735 B4, #6789 P0-2, #6837 ①)
        let isAuthoritativeSnapshot = pending.cursor >= baseState.cursor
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
                // Authoritative snapshot started AFTER this intent had settled confirms Daemon did NOT issue a lease: safe to clear and allow retry (#6853)
                nextState.inflightLeaseRequests.removeValue(forKey: jobId)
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

        // Re-check invalidation & generation immediately before touching disk (#6793 ②, #6837 ①)
        guard !invalidated, reconcileGen == gen else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime invalidated or superseded before save")
        }

        // Mandatory atomic disk commit BEFORE updating in-memory state, clearing gap flag, or sending any notice-ack (#6727 ②)
        try store.save(nextState, for: key)
        partitionKey = key
        registeredProviderId = provider.providerId
        state = nextState
        dirtyStateNeedsPersist = false
        gapPendingReconcile = false

        // Notice-ack ONLY AFTER disk commit succeeded and ONLY for jobs matching snapshot pairingEpoch (receipt only, never grants execution)
        for job in matchingJobs where job.executionState == .pendingApproval && job.deliveryState == .pending && job.cancelRequestedAt == nil && !isCanceled(job.jobId) {
            _ = try? await api.edgeNoticeAck(jobId: job.jobId)
        }

        // Flush buffered terminal results (including newly created post-restart `.unknown` / `.interrupted` reports)
        await flushPendingResults()

        // If gate allows, claim queued jobs matching an existing local approval OR valid persisted grant (#6732 ①)
        if gate.canAcceptNewJob {
            await claimEligibleQueuedJobs()
        }

        emitSnapshot()
        return state.cursor
    }

    private func claimEligibleQueuedJobs() async {
        guard !invalidated, !gapPendingReconcile, gate.canAcceptNewJob else { return }
        let candidates = state.pendingJobs.values
            .filter { $0.executionState == .queued && $0.cancelRequestedAt == nil }
            .sorted { $0.createdAt < $1.createdAt }
        for job in candidates {
            guard !invalidated, !gapPendingReconcile, gate.canAcceptNewJob else { return }
            if runningTasks[job.jobId] == nil
                && !state.completedJobIds.contains(job.jobId)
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
                    let hasUnresolvedIntents = state.inflightLeaseRequests.keys.contains { !inFlightSubmitJobIds.contains($0) }
                    if gapPendingReconcile || (hasUnresolvedIntents && !reconciling) {
                        // Repair gap OR reconcile lost-lease intents BEFORE advertising ready / claiming queued jobs (#6793 ②, #6833)
                        _ = try? await registerAndReconcile()
                    }
                    if !gapPendingReconcile {
                        backhaulReady = .ready
                        lastHeartbeatAckedAtMs = nowMs()
                        // Healthy heartbeats retry buffered terminal results after transient 503 (#6732 ②)
                        if !state.pendingResults.isEmpty {
                            await flushPendingResults()
                        }
                        if gate.canAcceptNewJob && !reconciling {
                            await claimEligibleQueuedJobs()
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

        case "device_disabled", "provider_disabled", "revoked", "device_revoked":
            disabledByMac = true
            backhaulReady = .offline
            lastHeartbeatAckedAtMs = nil
            connectionEpoch = nil
            emitSnapshot()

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
                if job.cancelRequestedAt != nil {
                    nextState.canceledJobIds.insert(job.jobId)
                    inMemoryCanceledJobIds.insert(job.jobId)
                }
                nextState.cursor = env.seq
                // Atomic disk write MUST succeed BEFORE advancing cursor or sending notice-ack (#6727 ②, #6732 ②, #6796 ①)
                do {
                    try commit(nextState)
                } catch {
                    gapPendingReconcile = true
                    return
                }
                if job.executionState == .pendingApproval && job.cancelRequestedAt == nil && !isCanceled(job.jobId) {
                    _ = try? await api.edgeNoticeAck(jobId: job.jobId)
                } else if job.executionState == .queued, gate.canAcceptNewJob, !reconciling,
                          runningTasks[job.jobId] == nil,
                          !state.completedJobIds.contains(job.jobId),
                          !isCanceled(job.jobId) {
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
                let isCancelEvent = env.eventType == "job_cancel_requested" || env.eventType == "job_canceled"
                // Record cancellation in memory & cancel in-flight task BEFORE disk write so disk fault NEVER allows execution (#6796 ①)
                if isCancelEvent {
                    inMemoryCanceledJobIds.insert(jobId)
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
                    return
                }
            }

        case "device_disabled", "provider_disabled", "revoked", "device_revoked":
            var nextState = state
            nextState.cursor = env.seq
            _ = try? commit(nextState)
            disabledByMac = true
            backhaulReady = .offline
            lastHeartbeatAckedAtMs = nil
            connectionEpoch = nil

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

        // Mandatory atomic disk write of approval snapshot + pre-submit lease intent BEFORE `/approval` or `/claim` (#6727 ②, #6732 ②, #6802, #6803)
        let saved = EdgeSavedApproval(
            jobId: job.jobId,
            paramsDigest: paramsDigest,
            snapshot: snapshot,
            approvedAtMs: nowMs(),
            allowApprovedPrivate: allowApprovedPrivate
        )
        let isQueuedManual = job.executionState == .queued
        let intent = EdgeLeaseRequestIntent(
            jobId: job.jobId,
            providerId: job.providerId,
            pairingEpoch: job.pairingEpoch,
            expectedDispatchEpoch: isQueuedManual ? job.dispatchEpoch : job.dispatchEpoch + 1,
            kind: isQueuedManual ? "claim" : "approval",
            recordedAtMs: nowMs()
        )
        // Manual foreground confirmation of a `queued` job (no matching local grant) MUST go via `/claim`, NEVER `/approval` (#6789 P0-3)
        if isQueuedManual {
            // Note: `claimAndRunQueued` persists & manages its own `inflightLeaseRequests[job.jobId]`
            var preClaimApproval = state
            preClaimApproval.approvedSnapshots[job.jobId] = saved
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

        // Mandatory atomic disk write of approval snapshot + pre-submit lease intent BEFORE `/approval` (#6727 ②, #6732 ②, #6802, #6803)
        var preSubmitState = state
        preSubmitState.approvedSnapshots[job.jobId] = saved
        preSubmitState.inflightLeaseRequests[job.jobId] = intent
        try commit(preSubmitState)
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
            // NEVER wipe `inflightLeaseRequests` blindly on error (even 409); only authoritative `/pending` reconciles it (#6820 ①②, #6833)
            var rollbackState = state
            rollbackState.approvedSnapshots.removeValue(forKey: job.jobId)
            _ = try? commit(rollbackState)
            emitSnapshot()
            throw error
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

        let started = try startVerifiedExecution(job: job, saved: saved, lease: lease, expectedDispatchEpoch: expectedEpoch)

        // Persist local TTL grant ONLY AFTER valid approval reply, verified lease, AND execution actually started
        // (never if SSE cancel arrived mid-approval), NEVER for plaintext `http://`, capped to user/risk max TTL (#6773 ②, #6789 P0-3, #6791 ②)
        let now = nowMs()
        let allowsPersistentGrant = snapshot.targetOrigin == nil || snapshot.targetOrigin?.lowercased().hasPrefix("https://") == true
        if started,
           allowsPersistentGrant,
           let requestedTtl = grantTtlSec, requestedTtl > 0,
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

    /// Foreground user denial for a pending (or ungranted queued) job.
    public func deny(jobId: String) async throws {
        guard !invalidated, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "foreground and unlocked state required for denial")
        }
        let isQueued = state.pendingJobs[jobId]?.executionState == .queued
        if !isQueued {
            _ = try await api.edgeSubmitApproval(jobId: jobId, body: EdgeApprovalBody(decision: "deny"))
        }
        // Persist local suppression for queued denials so card does not re-pop (#6791 ③)
        if isQueued {
            inMemoryCanceledJobIds.insert(jobId)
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
        guard !invalidated, gate.canAcceptNewJob else {
            throw EdgeFailure(.approvalUnavailable, localDetail: "cannot claim new job while locked or backgrounded")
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
        // Persist pre-submit `/claim` intent BEFORE hitting the wire so a lost claim reply reconciles cleanly (#6802, #6803)
        let claimIntent = EdgeLeaseRequestIntent(
            jobId: job.jobId,
            providerId: job.providerId,
            pairingEpoch: job.pairingEpoch,
            expectedDispatchEpoch: job.dispatchEpoch,
            kind: "claim",
            recordedAtMs: nowMs()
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
            // Preserve `inflightLeaseRequests` until authoritative `/pending` confirms unissued (#6820, #6833)
            emitSnapshot()
            throw error
        }
        // Strictly validate outer `/claim` reply envelope (#6791 ①, #6820 ②); preserve intent on untrusted reply until reconcile!
        guard claim.ok,
              claim.jobId == job.jobId,
              claim.executionState == .accepted,
              claim.lease.dispatchEpoch == job.dispatchEpoch else {
            emitSnapshot()
            throw EdgeFailure(.edgeConflict, localDetail: "invalid or non-accepted claim reply envelope")
        }
        // Remove claimed queued job from `pendingJobs` immediately so it never lingers (#6790)
        var postClaim = state
        postClaim.pendingJobs.removeValue(forKey: job.jobId)
        try commit(postClaim)
        emitSnapshot()
        _ = try startVerifiedExecution(job: job, saved: saved, lease: claim.lease, expectedDispatchEpoch: job.dispatchEpoch)
        return claim
    }

    // MARK: - Single-Source Verification & Post-Await Execution Re-Checks

    private func matchingGrant(for job: EdgePendingJob) -> EdgeSavedGrant? {
        let now = nowMs()
        return state.savedGrants.first { $0.matches(job, currentNetworkEpoch: networkEpoch, nowMs: now) }
    }

    /// Strictly verifies EVERY frozen field of a locally saved approval snapshot against `job` & active partition (#6848).
    private func savedApprovalMatches(_ saved: EdgeSavedApproval, job: EdgePendingJob, nowMs now: Int64) -> Bool {
        guard saved.jobId == job.jobId else { return false }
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
        if let origin = saved.snapshot.targetOrigin, !origin.isEmpty {
            guard let expectedNet = saved.snapshot.networkEpoch,
                  !expectedNet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  expectedNet == networkEpoch else {
                return false
            }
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

    /// Re-verifies ALL runtime execution preconditions right after any `await` boundary (#6727 ①, #6732 ③, #6796 ①②, #6848).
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
    /// Returns `true` ONLY when verification succeeded and the execution task actually launched (#6791 ②).
    @discardableResult
    private func startVerifiedExecution(job: EdgePendingJob, saved: EdgeSavedApproval, lease: EdgeExecLease, expectedDispatchEpoch: Int) throws -> Bool {
        guard let key = partitionKey else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "no active partition")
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
                    state: .canceled,
                    result: nil,
                    errorCode: nil,
                    targetReachable: nil
                )
            }
            return false
        }

        // Re-check all runtime preconditions AFTER `/approval` or `/claim` await returned (#6727 ①, #6732 ③)
        do {
            try verifyRuntimePreconditions(job: job, saved: saved, lease: lease)
        } catch let err as EdgeFailure {
            let termState: EdgeExecutionState = (err.code == .edgeExpired && isCanceled(job.jobId)) ? .canceled : .failed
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
        nextState.inflightLeaseRequests.removeValue(forKey: job.jobId)
        try commit(nextState)
        emitSnapshot()

        if saved.snapshot.targetOrigin != nil {
            runningNetworkJobIds.insert(job.jobId)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runVerifiedJob(job: job, saved: saved, lease: lease, verifiedParams: verifiedParams)
        }
        runningTasks[job.jobId] = task
        return true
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
            runningNetworkJobIds.remove(job.jobId)
            sentJobIds.remove(job.jobId)
            emitSnapshot()
        }

        _ = try? await api.edgeReportProgress(jobId: job.jobId, dispatchEpoch: dispatchEpoch, step: .started)

        // Re-check ALL runtime preconditions AFTER `await edgeReportProgress(.started)` and IMMEDIATELY before executor! (#6727 ①, #6732 ③, #6796 ①②)
        do {
            try verifyRuntimePreconditions(job: job, saved: saved, lease: lease)
        } catch let err as EdgeFailure {
            let isCancel = isCanceled(job.jobId)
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

        // Exact remaining timeout across local grant/snapshot, job deadline, and lease — NEVER inflate `< 1s` to `1s`! (#6727 ①, #6796 ②)
        let effectiveDeadline = min(saved.snapshot.expiresAt, job.deadlineAt, lease.leaseExpiresAt)
        let remainingMs = effectiveDeadline - nowMs()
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
            },
            onBeforeSend: { [weak self] in
                guard let self else { throw EdgeFailure(.edgeStaleEpoch, localDetail: "runtime released") }
                try await self.markRequestSentSynchronously(jobId: job.jobId, dispatchEpoch: dispatchEpoch)
            }
        )

        do {
            let output = try await executor.execute(ctx) { [weak self] step in
                if step == .requestSent { return } // Already persisted synchronously via `onBeforeSend`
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
            let mayHaveSideEffect = sentJobIds.contains(job.jobId) || (state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false)
            let isMutating = job.resolvedRisk == .mutating || (job.method != nil && job.method != "GET" && job.method != "HEAD")
            await recordAndSubmitTerminal(
                jobId: job.jobId,
                dispatchEpoch: dispatchEpoch,
                state: (mayHaveSideEffect && isMutating) ? .unknown : .canceled,
                result: nil,
                errorCode: nil,
                targetReachable: nil
            )
        } catch let err as EdgeFailure {
            if err.localNetworkPolicyDenied {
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
                state: termState,
                result: nil,
                errorCode: err.code,
                targetReachable: reachReport
            )
        } catch {
            let mayHaveSideEffect = sentJobIds.contains(job.jobId) || (state.activeJobs[job.jobId]?.mayHaveSideEffect ?? false)
            let isMutating = job.resolvedRisk == .mutating || (job.method != nil && job.method != "GET" && job.method != "HEAD")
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

    /// Synchronously persists `lastStep = .requestSent` to disk BEFORE the first HTTP byte is written (#6789 P0-2).
    private func markRequestSentSynchronously(jobId: String, dispatchEpoch: Int) async throws {
        guard var rec = state.activeJobs[jobId], rec.dispatchEpoch == dispatchEpoch else {
            throw EdgeFailure(.edgeStaleEpoch, localDetail: "active job missing before send")
        }
        rec.lastStep = .requestSent
        var nextState = state
        nextState.activeJobs[jobId] = rec
        try commit(nextState)
        sentJobIds.insert(jobId)
        _ = try? await api.edgeReportProgress(jobId: jobId, dispatchEpoch: dispatchEpoch, step: .requestSent)
    }

    private func reportStep(jobId: String, dispatchEpoch: Int, step: EdgeProgressStep) async {
        // Guard against late unstructured step tasks posting `/progress` after terminal result (#6790)
        guard var rec = state.activeJobs[jobId],
              rec.dispatchEpoch == dispatchEpoch,
              !state.completedJobIds.contains(jobId),
              state.pendingResults[jobId] == nil else {
            return
        }
        rec.lastStep = step
        var nextState = state
        nextState.activeJobs[jobId] = rec
        _ = try? commit(nextState)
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
        nextState.pendingJobs.removeValue(forKey: jobId)
        nextState.inflightLeaseRequests.removeValue(forKey: jobId)
        nextState.pendingResults[jobId] = record
        // Persist buffered result before attempting upload; if disk fails, mark dirty so next retry persists it once storage recovers (#6837 ②)
        if (try? commit(nextState)) == nil {
            state = nextState
            dirtyStateNeedsPersist = true
        }
        emitSnapshot()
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
                // Reconcile against authoritative `/pending` before clearing outbox on 404/409 (#6789 P0-3)
                if let pending = try? await api.edgePendingJobs(),
                   pending.pairingEpoch == expectedKey.pairingEpoch {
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
