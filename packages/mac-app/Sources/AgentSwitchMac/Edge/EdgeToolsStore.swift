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

    private(set) var enabled = true
    private(set) var providers: [EdgeProvider] = []
    private(set) var devices: [EdgeDeviceSetting] = []
    private(set) var grants: [EdgeGrant] = []
    private(set) var pending: [EdgePendingApproval] = []
    private(set) var drafts: [String: ApprovalDraft] = [:]
    private(set) var unsupported = false
    private(set) var loading = false
    private(set) var hasLoaded = false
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
    @ObservationIgnored private var refreshGen = 0
    @ObservationIgnored private var pendingGen = 0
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

    /// True only when no pending approvals remain; a late response for an earlier job never closes a newer job's panel.
    var shouldCloseApprovalPanel: Bool {
        pending.isEmpty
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
        devices.filter { $0.canToggleEdge }
    }

    var legacyUnroledDevices: [EdgeDeviceSetting] {
        devices.filter { $0.isMissingRole }
    }

    /// Full refresh of providers, devices, grants, and pending approvals.
    func refreshAll(client: DaemonClient) async {
        guard !isDemo else { return }
        refreshGen += 1
        let gen = refreshGen
        loading = true
        defer {
            if gen == refreshGen { loading = false }
        }
        do {
            async let providersCall = client.edgeProviders()
            async let devicesCall = client.edgeDevices()
            async let grantsCall = client.edgeGrants(includeRevoked: false)
            async let pendingCall = client.edgeAdminPending()
            let (provResp, devList, grantList, pendingList) = try await (providersCall, devicesCall, grantsCall, pendingCall)
            guard gen == refreshGen else { return }
            unsupported = false
            hasLoaded = true
            enabled = provResp.enabled
            providers = provResp.providers
            devices = devList
            grants = grantList
            applyPending(pendingList, notify: false)
            errorMessage = nil
            syncVersion &+= 1
        } catch DaemonError.notSupported {
            guard gen == refreshGen else { return }
            unsupported = true
            hasLoaded = true
            providers = []
            devices = []
            grants = []
            applyPending([], notify: false)
            errorMessage = nil
            syncVersion &+= 1
        } catch is CancellationError {
            return
        } catch {
            guard gen == refreshGen else { return }
            errorMessage = EdgeApprovalPolicy.explainError(error)
            syncVersion &+= 1
        }
    }

    /// Lightweight poll of `GET /edge/admin/pending` called from `AppModel.pollOnce()` and active Settings views.
    func pollPending(client: DaemonClient, notify: Bool = true) async {
        guard !isDemo, !unsupported else { return }
        pendingGen += 1
        let gen = pendingGen
        do {
            let list = try await client.edgeAdminPending()
            guard gen == pendingGen else { return }
            applyPending(list, notify: notify)
        } catch DaemonError.notSupported {
            guard gen == pendingGen else { return }
            unsupported = true
            applyPending([], notify: false)
        } catch {
            // Silent on transient poll errors so background polling never spams banners.
        }
    }

    func setDeviceEnabled(_ device: EdgeDeviceSetting, enabled next: Bool, client: DaemonClient) async {
        guard !isDemo, device.canToggleEdge else {
            syncVersion &+= 1
            return
        }
        guard !busyDevices.contains(device.deviceId) else { return }
        busyDevices.insert(device.deviceId)
        defer { busyDevices.remove(device.deviceId) }
        errorMessage = nil
        statusMessage = nil
        do {
            let updated = try await client.setEdgeDeviceEnabled(id: device.deviceId, enabled: next)
            if let idx = devices.firstIndex(where: { $0.deviceId == device.deviceId }) {
                let old = devices[idx]
                devices[idx] = EdgeDeviceSetting(
                    deviceId: old.deviceId,
                    name: old.name,
                    platform: old.platform,
                    role: old.role,
                    edgeEnabled: updated.edgeEnabled,
                    pairingEpoch: updated.pairingEpoch,
                    updatedAt: updated.updatedAt
                )
            }
            statusMessage = updated.edgeEnabled
                ? "Enabled Edge Tools for \(device.name)."
                : "Disabled Edge Tools for \(device.name)."
            syncVersion &+= 1
            // Refresh provider list so mobile provider status reflects toggle immediately.
            if let provResp = try? await client.edgeProviders() {
                enabled = provResp.enabled
                providers = provResp.providers
            }
        } catch {
            errorMessage = EdgeApprovalPolicy.explainError(error)
            syncVersion &+= 1
        }
    }

    func revokeGrant(_ grant: EdgeGrant, client: DaemonClient) async {
        guard !isDemo else { return }
        guard !busyGrants.contains(grant.id) else { return }
        busyGrants.insert(grant.id)
        defer { busyGrants.remove(grant.id) }
        errorMessage = nil
        statusMessage = nil
        do {
            try await client.revokeEdgeGrant(id: grant.id)
            grants.removeAll { $0.id == grant.id }
            statusMessage = "Revoked grant for \(grant.capabilityId)."
        } catch DaemonError.http(status: 404, _) {
            // Idempotent cleanup if grant already expired or was revoked concurrently.
            grants.removeAll { $0.id == grant.id }
        } catch {
            errorMessage = EdgeApprovalPolicy.explainError(error)
        }
        if let latest = try? await client.edgeGrants(includeRevoked: false) {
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
        // Verify the item is still the exact pending job (same jobId, paramsDigest, deadlineAt) before sending (#6675).
        guard let current = pending.first(where: { $0.jobId == item.jobId }) else {
            errorMessage = "This approval request is no longer pending."
            return
        }
        guard current.paramsDigest == item.paramsDigest, current.deadlineAt == item.deadlineAt else {
            errorMessage = "This approval request changed before submission; please review again."
            return
        }
        if approve, clock().timeIntervalSince1970 * 1000 >= current.deadlineAt {
            pending.removeAll { $0.jobId == item.jobId }
            drafts.removeValue(forKey: item.jobId)
            dismissedPopupJobs.remove(item.jobId)
            knownPendingIds.remove(item.jobId)
            errorMessage = EdgeApprovalPolicy.explainError(DaemonError.http(status: 409, message: "edge_expired"))
            return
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
        let pollGenAtStart = pendingGen

        do {
            let response = try await client.decideEdgeAdminJob(id: current.jobId, decision: payload)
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
            // Only trigger a follow-up pending refresh if no newer poll superseded while this decision was in flight.
            if pendingGen == pollGenAtStart {
                await pollPending(client: client, notify: false)
            }
            if let latestGrants = try? await client.edgeGrants(includeRevoked: false) {
                grants = latestGrants
            }
        } catch DaemonError.http(status: 409, let msg) {
            // Stale / expired / already decided: remove only this job from pending queue and resync cleanly.
            pending.removeAll { $0.jobId == current.jobId }
            drafts.removeValue(forKey: current.jobId)
            dismissedPopupJobs.remove(current.jobId)
            knownPendingIds.remove(current.jobId)
            errorMessage = EdgeApprovalPolicy.explainError(DaemonError.http(status: 409, message: msg))
            if pendingGen == pollGenAtStart {
                await pollPending(client: client, notify: false)
            }
        } catch DaemonError.http(status: 404, _) {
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
        providers: [EdgeProvider],
        devices: [EdgeDeviceSetting],
        grants: [EdgeGrant],
        pending: [EdgePendingApproval],
        now: Date? = nil
    ) {
        isDemo = true
        unsupported = false
        hasLoaded = true
        loading = false
        self.enabled = enabled
        self.providers = providers
        self.devices = devices
        self.grants = grants
        self.pending = pending
        self.demoNow = now
        self.knownPendingIds = Set(pending.map(\.jobId))
        self.dismissedPopupJobs = []
        self.errorMessage = nil
        self.statusMessage = nil
        self.syncVersion &+= 1
    }
    #endif
}
