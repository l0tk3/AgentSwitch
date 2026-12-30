import AgentSwitchMacCore
import Foundation
import Observation

/// Holds local-only Edge Capability Layer state for this Mac (`Settings › Edge Tools` + foreground approval card).
/// All network calls strictly target the local loopback daemon (`client.isRemote == false`).
@MainActor
@Observable
final class EdgeToolsStore {
    /// Per-job approval card draft state, strictly keyed by `jobId` so opting into `allowApprovedPrivate`
    /// or a `Grant TTL` on one request can never carry over to a replacement job (`#6675`).
    struct ApprovalDraft: Equatable, Sendable {
        var allowApprovedPrivate: Bool = false
        var selectedGrantTtl: Int? = nil
    }

    /// Backoff before re-probing a previously 404 daemon during background polling (`#6714`).
    static let unsupportedRecheckInterval: TimeInterval = 30

    /// Tri-state confirmation of `#7191` daemon support (`GET /edge/settings` + per-node enforcement; `#7235`, `#7238`).
    /// Starts `.unknown` (fail-closed) until `GET /edge/settings` explicitly returns `200` (`.supported`) or `404` (`.unsupported`).
    enum SettingsSupport: Equatable, Sendable {
        case unknown
        case supported
        case unsupported
    }

    private(set) var enabled = true
    private(set) var settings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false, localAutoApproveSupported: false)
    private(set) var settingsSupport: SettingsSupport = .unknown
    /// True ONLY after `GET /edge/settings` returns `200` on the current daemon generation (`#7235`, `#7236`, `#7238`).
    var settingsSupported: Bool { settingsSupport == .supported }
    /// True ONLY after `GET /edge/settings` explicitly includes `localAutoApprove` (`v1.8.3+`, `#7393`).
    private(set) var localAutoApproveSupported = false
    private(set) var providers: [EdgeProvider] = []
    private(set) var devices: [EdgeDeviceSetting] = []
    private(set) var grants: [EdgeGrant] = []
    private(set) var pending: [EdgePendingApproval] = []
    private(set) var drafts: [String: ApprovalDraft] = [:]
    private(set) var unsupported = false
    private(set) var loading = false
    private(set) var hasLoaded = false
    private(set) var busySettings = false
    private(set) var busyDevices: Set<String> = []
    private(set) var busyGrants: Set<String> = []
    private(set) var busyJobs: Set<String> = []
    /// Incremented whenever server state settles (including failed toggles) so row switches resync cleanly without `Binding(`.
    private(set) var syncVersion = 0
    var errorMessage: String?
    var statusMessage: String?

    /// Jobs the user closed from the floating foreground popup without deciding; they remain visible in Settings › Edge Tools.
    private(set) var dismissedPopupJobs: Set<String> = []
    /// Number of visible Settings › Edge Tools views polling this store.
    var watched = 0
    /// Fired when a previously unseen pending local PC approval arrives.
    @ObservationIgnored var onPendingArrived: (() -> Void)?

    @ObservationIgnored private var knownPendingIds: Set<String> = []
    /// Incremented ONLY on daemon reset/restart (`resetUnsupported`) so late pre-restart writes/reads are dropped
    /// without letting routine polling invalidate a legitimate in-flight write (`#7237`, `#7238`).
    @ObservationIgnored private var daemonGeneration = 0
    /// Per-resource monotonic generation counters prevent stale reads from overwriting newer reads or writes (`#6714`, `#7191`).
    @ObservationIgnored private var settingsGen = 0
    @ObservationIgnored private var providersGen = 0
    @ObservationIgnored private var devicesGen = 0
    @ObservationIgnored private var grantsGen = 0
    @ObservationIgnored private var pendingGen = 0
    @ObservationIgnored private var loadingGen = 0
    @ObservationIgnored private var unsupportedAt: Date?
    @ObservationIgnored var clock: () -> Date = Date.init
    /// Demo preview mode: prevents live polling from overwriting synthetic data.
    @ObservationIgnored private(set) var isDemo = false
    #if DEBUG
    /// Optional fixed clock used in `-designPreview` so deadlines render deterministically.
    @ObservationIgnored var demoNow: Date?
    #endif

    /// Pending approvals eligible to appear in the floating foreground popup.
    var popupPending: [EdgePendingApproval] {
        pending.filter { !dismissedPopupJobs.contains($0.jobId) }
    }

    /// True only when no non-deferred popup approvals remain; a deferred (`Later`) job stays in Settings
    /// without blocking the popup from closing once newly arrived jobs are decided (`#6716`, `#6718`).
    var shouldCloseApprovalPanel: Bool {
        popupPending.isEmpty
    }

    func draft(for jobId: String) -> ApprovalDraft {
        drafts[jobId] ?? ApprovalDraft()
    }

    func setAllowApprovedPrivate(_ allow: Bool, for jobId: String) {
        guard pending.contains(where: { $0.jobId == jobId }) else { return }
        var d = drafts[jobId] ?? ApprovalDraft()
        d.allowApprovedPrivate = allow
        drafts[jobId] = d
    }

    func setSelectedGrantTtl(_ ttl: Int?, for jobId: String) {
        guard pending.contains(where: { $0.jobId == jobId }) else { return }
        var d = drafts[jobId] ?? ApprovalDraft()
        d.selectedGrantTtl = ttl
        drafts[jobId] = d
    }

    var pairedPhones: [EdgeDeviceSetting] {
        devices.filter { $0.isPhone }
    }

    var peerNodes: [EdgeDeviceSetting] {
        devices.filter { $0.isPeerNode }
    }

    var legacyUnroledDevices: [EdgeDeviceSetting] {
        devices.filter { $0.isMissingRole }
    }

    /// Clears `unsupported` immediately after a daemon restart/upgrade and invalidates any in-flight pre-restart
    /// reads AND writes via `daemonGeneration` so a late response from the previous daemon cannot corrupt current
    /// state (`#6760`, `#7191`, `#7235`, `#7237`, `#7238`). Resets `settingsSupport` to `.unknown` (fail-closed)
    /// until a post-restart `GET /edge/settings` returns `200`.
    func resetUnsupported() {
        daemonGeneration += 1
        settingsGen += 1
        providersGen += 1
        devicesGen += 1
        grantsGen += 1
        pendingGen += 1
        unsupported = false
        unsupportedAt = nil
        settingsSupport = .unknown
        localAutoApproveSupported = false
        settings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false, localAutoApproveSupported: false)
        busySettings = false
        busyDevices.removeAll()
        busyGrants.removeAll()
        busyJobs.removeAll()
        errorMessage = nil
        statusMessage = nil
    }

    /// Full refresh of settings, providers, devices, grants, and pending approvals using per-resource generation guards.
    /// Commits each succeeded resource independently so a transient failure on one route (e.g. `/edge/grants` 503)
    /// never discards fresh updates from another, and HTTP 404 on `/edge/settings` (older Daemon < `07b11db8`)
    /// marks `settingsSupport = .unsupported` without failing the rest of Edge Tools (`#6761`, `#7191`, `#7235`, `#7238`).
    func refreshAll(client: DaemonClient, silent: Bool = false, notifyPending: Bool = false) async {
        guard !isDemo else { return }
        let myDaemonGen = daemonGeneration
        settingsGen += 1; let sGen = settingsGen
        providersGen += 1; let prGen = providersGen
        devicesGen += 1; let dGen = devicesGen
        grantsGen += 1; let gGen = grantsGen
        pendingGen += 1; let pGen = pendingGen

        var myLoadGen: Int?
        if !silent {
            loadingGen += 1
            myLoadGen = loadingGen
            loading = true
        }
        defer {
            if let myLoadGen, myLoadGen == loadingGen { loading = false }
        }

        async let settingsRes: Result<EdgeSettings, Error> = {
            do { return .success(try await client.getEdgeSettings()) } catch { return .failure(error) }
        }()
        async let providersRes: Result<EdgeProvidersResponse, Error> = {
            do { return .success(try await client.edgeProviders()) } catch { return .failure(error) }
        }()
        async let devicesRes: Result<[EdgeDeviceSetting], Error> = {
            do { return .success(try await client.edgeDevices()) } catch { return .failure(error) }
        }()
        async let grantsRes: Result<[EdgeGrant], Error> = {
            do { return .success(try await client.edgeGrants(includeRevoked: false)) } catch { return .failure(error) }
        }()
        async let pendingRes: Result<[EdgePendingApproval], Error> = {
            do { return .success(try await client.edgeAdminPending()) } catch { return .failure(error) }
        }()

        let (st, pr, dv, gr, pd) = await (settingsRes, providersRes, devicesRes, grantsRes, pendingRes)
        guard myDaemonGen == daemonGeneration else { return }

        var anySuccess = false
        var allNotSupported = true
        var firstError: Error?

        switch st {
        case .success(let nextSettings):
            anySuccess = true
            allNotSupported = false
            if sGen == settingsGen {
                settings = nextSettings
                settingsSupport = .supported
                localAutoApproveSupported = nextSettings.localAutoApproveSupported
                syncVersion &+= 1
            }
        case .failure(let err):
            if Self.isNotFoundOrUnsupported(err) {
                // Older daemon (< 07b11db8): mark `.unsupported` so remote phone approval & peer-node controls
                // degrade cleanly without claiming nodes are blocked (`#7191`, `#7235`). Do not show an error banner.
                if sGen == settingsGen {
                    settings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false, localAutoApproveSupported: false)
                    settingsSupport = .unsupported
                    localAutoApproveSupported = false
                    syncVersion &+= 1
                }
            } else {
                allNotSupported = false
                if !(err is CancellationError) { firstError = firstError ?? err }
            }
        }

        switch pr {
        case .success(let provResp):
            anySuccess = true
            allNotSupported = false
            if prGen == providersGen {
                enabled = provResp.enabled
                providers = provResp.providers
            }
        case .failure(let err):
            if case DaemonError.notSupported = err {
                // keep allNotSupported
            } else {
                allNotSupported = false
                if !(err is CancellationError) {
                    firstError = firstError ?? err
                    // Decay stale cached `reverse_sse` readiness (>45s since last heartbeat) when provider poll fails (#6761).
                    if prGen == providersGen {
                        let now = clock()
                        providers = providers.map { $0.decayingStaleHeartbeat(now: now) }
                    }
                }
            }
        }

        switch dv {
        case .success(let devList):
            anySuccess = true
            allNotSupported = false
            if dGen == devicesGen {
                devices = devList
                syncVersion &+= 1
            }
        case .failure(let err):
            if case DaemonError.notSupported = err {
            } else {
                allNotSupported = false
                if !(err is CancellationError) { firstError = firstError ?? err }
            }
        }

        switch gr {
        case .success(let grantList):
            anySuccess = true
            allNotSupported = false
            if gGen == grantsGen {
                grants = grantList
            }
        case .failure(let err):
            if case DaemonError.notSupported = err {
            } else {
                allNotSupported = false
                if !(err is CancellationError) { firstError = firstError ?? err }
            }
        }

        switch pd {
        case .success(let pendingList):
            anySuccess = true
            allNotSupported = false
            if pGen == pendingGen {
                applyPending(pendingList, notify: notifyPending)
            }
        case .failure(let err):
            if case DaemonError.notSupported = err {
            } else {
                allNotSupported = false
                if !(err is CancellationError) { firstError = firstError ?? err }
            }
        }

        if anySuccess {
            unsupported = false
            unsupportedAt = nil
            hasLoaded = true
            if !silent {
                errorMessage = firstError.map(EdgeApprovalPolicy.explainError)
            }
        } else if allNotSupported {
            if sGen == settingsGen, prGen == providersGen, dGen == devicesGen, gGen == grantsGen, pGen == pendingGen {
                unsupported = true
                unsupportedAt = clock()
                hasLoaded = true
                settings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false, localAutoApproveSupported: false)
                settingsSupport = .unsupported
                localAutoApproveSupported = false
                providers = []
                devices = []
                grants = []
                applyPending([], notify: false)
                if !silent { errorMessage = nil }
                syncVersion &+= 1
            }
        } else if let firstError, !silent, prGen == providersGen {
            errorMessage = EdgeApprovalPolicy.explainError(firstError)
            syncVersion &+= 1
        }
    }

    private static func isNotFoundOrUnsupported(_ error: Error) -> Bool {
        switch error {
        case DaemonError.notSupported:
            return true
        case DaemonError.http(status: 404, _):
            return true
        default:
            return false
        }
    }

    /// Periodic 3-second refresh while `Settings › Edge Tools` is visible: updates providers (networkEpoch /
    /// targetReachable), devices, grants, and pending approvals without spinner flicker (`#6713`).
    func pollWatched(client: DaemonClient) async {
        guard !isDemo else { return }
        if unsupported, !shouldRecheckUnsupported() { return }
        await refreshAll(client: client, silent: true, notifyPending: true)
    }

    /// Lightweight poll of `GET /edge/admin/pending` called from `AppModel.pollOnce()`.
    /// Re-probes after backoff if an older daemon previously returned 404 (`#6714`).
    func pollPending(client: DaemonClient, notify: Bool = true) async {
        guard !isDemo else { return }
        if unsupported, !shouldRecheckUnsupported() { return }
        pendingGen += 1
        let gen = pendingGen
        do {
            let list = try await client.edgeAdminPending()
            guard gen == pendingGen else { return }
            unsupported = false
            unsupportedAt = nil
            applyPending(list, notify: notify)
        } catch DaemonError.notSupported {
            guard gen == pendingGen else { return }
            unsupported = true
            unsupportedAt = clock()
            applyPending([], notify: false)
        } catch {
            // Silent on transient poll errors so background polling never spams banners.
        }
    }

    private func shouldRecheckUnsupported() -> Bool {
        guard let at = unsupportedAt else { return true }
        return abs(clock().timeIntervalSince(at)) >= Self.unsupportedRecheckInterval
    }

    func setLocalAutoApprove(_ next: Bool, client: DaemonClient) async {
        guard !isDemo, settingsSupported, localAutoApproveSupported else {
            syncVersion &+= 1
            return
        }
        guard !busySettings else {
            syncVersion &+= 1
            return
        }
        let myDaemonGen = daemonGeneration
        busySettings = true
        defer {
            if myDaemonGen == daemonGeneration { busySettings = false }
        }
        errorMessage = nil
        statusMessage = nil
        // Invalidate any in-flight `/edge/settings` reads so stale snapshots cannot undo this toggle (`#7393`).
        settingsGen += 1
        do {
            let updated = try await client.setEdgeSettings(localAutoApprove: next)
            guard myDaemonGen == daemonGeneration else { return }
            settingsGen += 1
            settings = updated
            settingsSupport = .supported
            localAutoApproveSupported = updated.localAutoApproveSupported
            statusMessage = updated.localAutoApprove
                ? "Local Edge requests on this Mac now run automatically (Vault requests still ask)."
                : "Local Edge requests on this Mac now ask for approval before running."
            syncVersion &+= 1
        } catch {
            guard myDaemonGen == daemonGeneration else { return }
            if Self.isNotFoundOrUnsupported(error) {
                settingsGen += 1
                settings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false, localAutoApproveSupported: false)
                settingsSupport = .unsupported
                localAutoApproveSupported = false
                errorMessage = "The running daemon does not support local auto-approve settings yet."
            } else {
                errorMessage = EdgeApprovalPolicy.explainError(error)
            }
            syncVersion &+= 1
        }
    }

    func setRemotePhoneApprovals(_ next: Bool, client: DaemonClient) async {
        guard !isDemo, settingsSupported else {
            syncVersion &+= 1
            return
        }
        guard !busySettings else {
            syncVersion &+= 1
            return
        }
        let myDaemonGen = daemonGeneration
        busySettings = true
        defer {
            if myDaemonGen == daemonGeneration { busySettings = false }
        }
        errorMessage = nil
        statusMessage = nil
        // Invalidate any in-flight `/edge/settings` reads so stale snapshots cannot undo this toggle (`#7191`).
        settingsGen += 1
        do {
            let updated = try await client.setEdgeSettings(remotePhoneApprovals: next)
            // Ignore late responses from a previous daemon instance after `resetUnsupported()` (`#7237`, `#7238`).
            guard myDaemonGen == daemonGeneration else { return }
            settingsGen += 1
            settings = updated
            settingsSupport = .supported
            localAutoApproveSupported = updated.localAutoApproveSupported
            statusMessage = updated.remotePhoneApprovals
                ? "Paired phones can now approve this Mac's local Edge requests."
                : "Disabled remote phone approvals for this Mac's local Edge requests."
            syncVersion &+= 1
        } catch {
            guard myDaemonGen == daemonGeneration else { return }
            if Self.isNotFoundOrUnsupported(error) {
                settingsGen += 1
                settings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false, localAutoApproveSupported: false)
                settingsSupport = .unsupported
                localAutoApproveSupported = false
                errorMessage = "The running daemon does not support remote phone approval settings yet."
            } else {
                errorMessage = EdgeApprovalPolicy.explainError(error)
            }
            syncVersion &+= 1
        }
    }

    func setDeviceEnabled(_ device: EdgeDeviceSetting, enabled next: Bool, client: DaemonClient) async {
        guard !isDemo, device.canToggleEdge else {
            syncVersion &+= 1
            return
        }
        // Older or unconfirmed daemons (< 07b11db8 or 503 before first 200) do not guarantee peer-node enforcement
        // or PATCH on `role == "node"` (`#7235`, `#7238`). Keep paired phones operable while blocking peer-node PATCH.
        if device.isPeerNode, !settingsSupported {
            errorMessage = settingsSupport == .unknown
                ? "Daemon support for peer node Edge controls has not been confirmed yet."
                : "Update the local daemon to control peer node Edge access."
            syncVersion &+= 1
            return
        }
        // Verify this row still matches the live device's role, fingerprint, and pairingEpoch so a stale UI callback
        // after re-pairing / epoch rotation cannot PATCH the wrong device epoch (`#7237`).
        guard let live = devices.first(where: { $0.deviceId == device.deviceId }),
              live.role == device.role,
              live.fingerprint == device.fingerprint,
              live.pairingEpoch == device.pairingEpoch else {
            syncVersion &+= 1
            return
        }
        guard !busyDevices.contains(device.deviceId) else {
            syncVersion &+= 1
            return
        }
        let myDaemonGen = daemonGeneration
        busyDevices.insert(device.deviceId)
        defer {
            if myDaemonGen == daemonGeneration { busyDevices.remove(device.deviceId) }
        }
        errorMessage = nil
        statusMessage = nil
        // Invalidate any in-flight device list reads so stale snapshots cannot undo this toggle (`#6714`).
        devicesGen += 1
        do {
            let updated = try await client.setEdgeDeviceEnabled(id: device.deviceId, enabled: next)
            // Drop responses from a pre-restart daemon instance (`#7237`, `#7238`).
            guard myDaemonGen == daemonGeneration else { return }
            devicesGen += 1
            if let idx = devices.firstIndex(where: { $0.deviceId == device.deviceId }),
               devices[idx].role == device.role,
               devices[idx].fingerprint == device.fingerprint,
               devices[idx].pairingEpoch == device.pairingEpoch,
               updated.deviceId == device.deviceId,
               updated.pairingEpoch == device.pairingEpoch {
                let old = devices[idx]
                devices[idx] = EdgeDeviceSetting(
                    deviceId: old.deviceId,
                    name: old.name,
                    platform: old.platform,
                    role: old.role,
                    fingerprint: old.fingerprint,
                    edgeEnabled: updated.edgeEnabled,
                    pairingEpoch: updated.pairingEpoch,
                    updatedAt: updated.updatedAt
                )
            } else {
                // Device identity or pairing epoch rotated mid-flight: re-read authoritative device list and exit without
                // claiming the stale write applied (`#7237`).
                let dGen = devicesGen
                if let fresh = try? await client.edgeDevices(), myDaemonGen == daemonGeneration, dGen == devicesGen {
                    devices = fresh
                }
                if myDaemonGen == daemonGeneration { syncVersion &+= 1 }
                return
            }
            guard myDaemonGen == daemonGeneration else { return }
            if device.isPeerNode {
                statusMessage = updated.edgeEnabled
                    ? "Allowed \(device.name) to call this Mac's Edge Tools."
                    : "Blocked \(device.name) from calling this Mac's Edge Tools."
            } else {
                statusMessage = updated.edgeEnabled
                    ? "Allowed Edge Tools for \(device.name)."
                    : "Paused Edge Tools for \(device.name)."
            }
            syncVersion &+= 1
            // Refresh providers, grants, and (on disable) pending approvals so cancelled jobs/grants reflect immediately (`#7236`).
            providersGen += 1
            let prGen = providersGen
            if let provResp = try? await client.edgeProviders(), myDaemonGen == daemonGeneration, prGen == providersGen {
                enabled = provResp.enabled
                providers = provResp.providers
            }
            grantsGen += 1
            let gGen = grantsGen
            if let latestGrants = try? await client.edgeGrants(includeRevoked: false), myDaemonGen == daemonGeneration, gGen == grantsGen {
                grants = latestGrants
            }
            if !updated.edgeEnabled, myDaemonGen == daemonGeneration {
                // Use `notify: true` so an unrelated brand-new pending approval first seen here is never swallowed
                // into `knownPendingIds` without alerting the owner (`knownPendingIds` deduplicates older jobs; `#7256`).
                await pollPending(client: client, notify: true)
            }
        } catch {
            guard myDaemonGen == daemonGeneration else { return }
            errorMessage = EdgeApprovalPolicy.explainError(error)
            syncVersion &+= 1
        }
    }

    func revokeGrant(_ grant: EdgeGrant, client: DaemonClient) async {
        guard !isDemo else { return }
        guard !busyGrants.contains(grant.id) else { return }
        let myDaemonGen = daemonGeneration
        busyGrants.insert(grant.id)
        defer {
            if myDaemonGen == daemonGeneration { busyGrants.remove(grant.id) }
        }
        errorMessage = nil
        statusMessage = nil
        // Invalidate any in-flight grant reads so stale snapshots cannot resurrect this grant (`#6714`).
        grantsGen += 1
        do {
            try await client.revokeEdgeGrant(id: grant.id)
            guard myDaemonGen == daemonGeneration else { return }
            grantsGen += 1
            grants.removeAll { $0.id == grant.id }
            statusMessage = "Revoked grant for \(grant.capabilityId)."
        } catch DaemonError.http(status: 404, _) {
            guard myDaemonGen == daemonGeneration else { return }
            // Idempotent cleanup if grant already expired or was revoked concurrently.
            grantsGen += 1
            grants.removeAll { $0.id == grant.id }
        } catch {
            guard myDaemonGen == daemonGeneration else { return }
            errorMessage = EdgeApprovalPolicy.explainError(error)
        }
        guard myDaemonGen == daemonGeneration else { return }
        grantsGen += 1
        let gGen = grantsGen
        if let latest = try? await client.edgeGrants(includeRevoked: false), myDaemonGen == daemonGeneration, gGen == grantsGen {
            grants = latest
        }
    }

    func submitDecision(
        for item: EdgePendingApproval,
        approve: Bool,
        grantTtlSec: Int? = nil,
        allowApprovedPrivate: Bool = false,
        client: DaemonClient
    ) async {
        guard !isDemo else { return }
        guard !busyJobs.contains(item.jobId) else { return }
        // Verify the item still matches the live pending snapshot across ALL frozen fields before sending (#6675, #6716).
        guard let current = pending.first(where: { $0.jobId == item.jobId }) else {
            errorMessage = "This approval request is no longer pending."
            return
        }
        guard current == item else {
            errorMessage = "This approval request changed before submission; please review again."
            return
        }
        // Verify caller's approval options still match the live single-source draft so a stale window callback
        // cannot re-enable `allowApprovedPrivate` or a TTL after the user unchecked it (#6714).
        if approve {
            let liveDraft = draft(for: current.jobId)
            guard allowApprovedPrivate == liveDraft.allowApprovedPrivate,
                  grantTtlSec == liveDraft.selectedGrantTtl else {
                errorMessage = "Approval options changed before submission; please review again."
                return
            }
            if clock().timeIntervalSince1970 * 1000 >= current.deadlineAt {
                pendingGen += 1
                pending.removeAll { $0.jobId == item.jobId }
                drafts.removeValue(forKey: item.jobId)
                dismissedPopupJobs.remove(item.jobId)
                knownPendingIds.remove(item.jobId)
                errorMessage = EdgeApprovalPolicy.explainError(DaemonError.http(status: 409, message: "edge_expired"))
                return
            }
        }

        busyJobs.insert(item.jobId)
        defer { busyJobs.remove(item.jobId) }
        errorMessage = nil
        statusMessage = nil

        let payload = EdgeApprovalPolicy.buildDecision(
            for: current,
            approve: approve,
            grantTtlSec: grantTtlSec,
            allowApprovedPrivate: allowApprovedPrivate
        )

        do {
            let response = try await client.decideEdgeAdminJob(id: current.jobId, decision: payload)
            // Invalidate any in-flight pending polls that started before this decision landed so they cannot resurrect it (#6714).
            pendingGen += 1
            pending.removeAll { $0.jobId == current.jobId }
            drafts.removeValue(forKey: current.jobId)
            dismissedPopupJobs.remove(current.jobId)
            knownPendingIds.remove(current.jobId)
            if approve {
                let grantNote = response.grant != nil ? " (grant created)" : ""
                statusMessage = "Approved \(current.capabilityId)\(grantNote) · \(response.job.executionState)."
            } else {
                statusMessage = "Denied \(current.capabilityId)."
            }
            // Fetch fresh post-decision queue with `notify: true` so a brand-new sibling job B first seen here
            // still triggers foreground notification (`knownPendingIds` / `dismissedPopupJobs` deduplicate older jobs; `#6760`).
            await pollPending(client: client, notify: true)
            grantsGen += 1
            let gGen = grantsGen
            if let latestGrants = try? await client.edgeGrants(includeRevoked: false), gGen == grantsGen {
                grants = latestGrants
            }
        } catch DaemonError.http(status: 409, let msg) {
            pendingGen += 1
            pending.removeAll { $0.jobId == current.jobId }
            drafts.removeValue(forKey: current.jobId)
            dismissedPopupJobs.remove(current.jobId)
            knownPendingIds.remove(current.jobId)
            errorMessage = EdgeApprovalPolicy.explainError(DaemonError.http(status: 409, message: msg))
            await pollPending(client: client, notify: true)
        } catch DaemonError.http(status: 404, _) {
            pendingGen += 1
            pending.removeAll { $0.jobId == current.jobId }
            drafts.removeValue(forKey: current.jobId)
            dismissedPopupJobs.remove(current.jobId)
            knownPendingIds.remove(current.jobId)
            errorMessage = EdgeApprovalPolicy.explainError(DaemonError.http(status: 404, message: "edge_not_found"))
        } catch {
            errorMessage = EdgeApprovalPolicy.explainError(error)
        }
    }

    /// Defers the foreground approval popup without denying any pending jobs.
    func dismissPopup(for jobIds: [String]) {
        for id in jobIds { dismissedPopupJobs.insert(id) }
    }

    /// Clears dismissed state so the user can reopen all pending approvals in the foreground popup.
    func reopenPopup() {
        dismissedPopupJobs.removeAll()
    }

    private func applyPending(_ next: [EdgePendingApproval], notify: Bool) {
        let nextIds = Set(next.map(\.jobId))
        dismissedPopupJobs = dismissedPopupJobs.intersection(nextIds)
        drafts = drafts.filter { nextIds.contains($0.key) }
        let brandNew = nextIds.subtracting(knownPendingIds).subtracting(dismissedPopupJobs)
        knownPendingIds = nextIds
        pending = next
        if notify, !brandNew.isEmpty {
            onPendingArrived?()
        }
    }

    #if DEBUG
    func loadDemo(
        enabled: Bool = true,
        settings: EdgeSettings = EdgeSettings(localAutoApprove: true, remotePhoneApprovals: false),
        settingsSupported: Bool = true,
        localAutoApproveSupported: Bool? = nil,
        providers: [EdgeProvider],
        devices: [EdgeDeviceSetting],
        grants: [EdgeGrant],
        pending: [EdgePendingApproval],
        now: Date? = nil
    ) {
        isDemo = true
        unsupported = false
        unsupportedAt = nil
        hasLoaded = true
        loading = false
        self.enabled = enabled
        self.settings = settings
        self.settingsSupport = settingsSupported ? .supported : .unsupported
        self.localAutoApproveSupported = localAutoApproveSupported ?? (settingsSupported && settings.localAutoApproveSupported)
        self.providers = providers
        self.devices = devices
        self.grants = grants
        self.pending = pending
        self.demoNow = now
        self.knownPendingIds = Set(pending.map(\.jobId))
        self.dismissedPopupJobs = []
        self.drafts = [:]
        self.errorMessage = nil
        self.statusMessage = nil
        self.syncVersion &+= 1
    }
    #endif
}
