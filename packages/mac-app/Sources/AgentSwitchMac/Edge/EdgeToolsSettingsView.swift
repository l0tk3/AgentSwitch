import AgentSwitchMacCore
import SwiftUI

/// `Settings › Edge Tools` (docs/edge-tools-v0.md, Stage 2):
/// Local-only management for Edge Capability Providers, paired phone Edge toggles, active grant revocation,
/// and foreground approval cards for pending local PC jobs.
struct EdgeToolsSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look

    private var store: EdgeToolsStore { model.edgeTools }

    var body: some View {
        Form {
            if store.unsupported {
                Section {
                    HStack(spacing: 8) {
                        StatusDot(level: .off)
                        Text("The running daemon does not support Edge Tools routes yet.")
                            .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                    }
                } header: {
                    SectionLabel("Edge Tools")
                }
            } else {
                if let error = store.errorMessage {
                    Section {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            StatusDot(level: .error)
                            Text(error)
                                .foregroundStyle(Color.failed)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Dismiss") { store.errorMessage = nil }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                if let status = store.statusMessage {
                    Section {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            StatusDot(level: .ok)
                            Text(status)
                                .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("Dismiss") { store.statusMessage = nil }
                                .buttonStyle(.borderless)
                        }
                    }
                }

                pendingSection
                thisMacSection
                devicesSection
                providersSection
                grantsSection
            }
        }
        .settingsForm()
        .pixelSettingsRefresh(help: "Refresh", disabled: store.loading) {
            Task { await store.refreshAll(client: model.client) }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await store.refreshAll(client: model.client) }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(store.loading)
                .help("Refresh")
            }
        }
        .task {
            guard !store.isDemo else { return }
            store.watched += 1
            defer { store.watched -= 1 }
            await store.refreshAll(client: model.client)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { break }
                await store.pollWatched(client: model.client)
            }
        }
    }

    // MARK: - Pending Approvals

    private var pendingSection: some View {
        Section {
            if store.pending.isEmpty {
                HStack(spacing: 8) {
                    StatusDot(level: .ok)
                    Text("No pending local PC approvals.")
                        .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                }
            } else {
                ForEach(store.pending) { item in
                    EdgeApprovalCardView(
                        pending: item,
                        draft: store.draft(for: item.jobId),
                        busy: store.busyJobs.contains(item.jobId),
                        fixedNow: demoNow,
                        onAllowPrivateChanged: { store.setAllowApprovedPrivate($0, for: item.jobId) },
                        onGrantTtlChanged: { store.setSelectedGrantTtl($0, for: item.jobId) }
                    ) { approve, ttl, allowPrivate in
                        Task {
                            await store.submitDecision(
                                for: item,
                                approve: approve,
                                grantTtlSec: ttl,
                                allowApprovedPrivate: allowPrivate,
                                client: model.client
                            )
                        }
                    }
                    .id(item.jobId)
                }
            }
        } header: {
            SectionLabel(store.pending.isEmpty ? "Pending Approvals" : "Pending Approvals (\(store.pending.count))")
        }
    }

    // MARK: - This Mac's Edge Tools (#7191, #7393)

    private var thisMacSection: some View {
        let support = store.settingsSupport
        let checking = !store.hasLoaded && store.loading
        return Section {
            EdgeLocalAutoApproveRowView(
                localAutoApprove: store.settings.localAutoApprove,
                support: support,
                localAutoApproveSupported: store.localAutoApproveSupported,
                checking: checking,
                busy: store.busySettings,
                syncVersion: store.syncVersion
            ) { next in
                Task { await store.setLocalAutoApprove(next, client: model.client) }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Peer Nodes Allowed to Call This Mac")
                    .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .primary : Look.ink)
                Text(Self.peerNodesHelperText(
                    support: support,
                    localAutoApproveSupported: store.localAutoApproveSupported,
                    checking: checking
                ))
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(
                        support == .supported || store.peerNodes.isEmpty || (support == .unknown && checking)
                            ? (look.isClassic ? .secondary : Look.ink2)
                            : Color.waiting
                    )
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)

            if store.peerNodes.isEmpty {
                Text(
                    support == .supported
                        ? "No paired peer nodes. Paired Macs or Linux hosts appear here and stay off until enabled."
                        : "No paired peer nodes."
                )
                    .font(look.isClassic ? .callout : .system(size: 11, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
            } else if support == .supported {
                ForEach(store.peerNodes) { node in
                    EdgeDeviceRowView(
                        device: node,
                        busy: store.busyDevices.contains(node.deviceId),
                        syncVersion: store.syncVersion
                    ) { next in
                        Task { await store.setDeviceEnabled(node, enabled: next, client: model.client) }
                    }
                }
            } else {
                ForEach(store.peerNodes) { node in
                    EdgeUnavailablePeerNodeRowView(device: node, support: support, checking: checking)
                }
            }

            EdgeRemotePhoneApprovalRowView(
                remotePhoneApprovals: store.settings.remotePhoneApprovals,
                support: support,
                localAutoApproveSupported: store.localAutoApproveSupported,
                checking: checking,
                busy: store.busySettings,
                syncVersion: store.syncVersion
            ) { next in
                Task { await store.setRemotePhoneApprovals(next, client: model.client) }
            }
        } header: {
            SectionLabel("This Mac's Edge Tools")
        }
    }

    static func peerNodesHelperText(
        support: EdgeToolsStore.SettingsSupport,
        localAutoApproveSupported: Bool,
        checking: Bool
    ) -> String {
        switch support {
        case .supported:
            if localAutoApproveSupported {
                return "Paired PCs stay off by default. Turning a node on allows its requests (including LAN/private targets) on this Mac without approval prompts (Vault passwords still ask). Turning off stops active peer requests immediately."
            }
            return "Paired PCs stay off by default until enabled here. On this daemon version, peer requests may still ask for approval. Turning off revokes peer grants immediately."
        case .unknown:
            return checking
                ? "Checking daemon support for per-node Edge access…"
                : "Daemon support for per-node Edge access is not confirmed yet. Refresh to retry."
        case .unsupported:
            return "Update the local daemon to control per-node Edge access. Older daemons do not enforce per-node blocking."
        }
    }

    // MARK: - Providers

    private var providersSection: some View {
        Section {
            LabeledContent("Edge Layer") {
                HStack(spacing: 6) {
                    StatusDot(level: store.enabled ? .ok : .off)
                    Text(store.enabled ? "Enabled" : "Disabled")
                        .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                }
            }
            if store.providers.isEmpty {
                Text(store.loading && !store.hasLoaded ? "Loading providers…" : "No providers registered.")
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
            } else {
                ForEach(store.providers) { provider in
                    EdgeProviderRowView(provider: provider, fixedNow: demoNow)
                }
            }
        } header: {
            SectionLabel("Providers")
        }
    }

    // MARK: - Paired Phone Switches

    private var devicesSection: some View {
        Section {
            Text("Paired phones are allowed by default on this Mac. Enable this Mac on each phone to run mobile tools automatically while the app is open.")
                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if store.pairedPhones.isEmpty && store.legacyUnroledDevices.isEmpty {
                Text("No paired phones. Pair a phone in Settings › Pairing to use mobile Edge capabilities.")
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
            } else {
                ForEach(store.pairedPhones) { device in
                    EdgeDeviceRowView(
                        device: device,
                        busy: store.busyDevices.contains(device.deviceId),
                        syncVersion: store.syncVersion
                    ) { next in
                        Task { await store.setDeviceEnabled(device, enabled: next, client: model.client) }
                    }
                }
                ForEach(store.legacyUnroledDevices) { device in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            Text("\(device.platform) · Re-pair required (missing explicit role)")
                                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Color.waiting)
                        }
                        Spacer(minLength: 8)
                        Text("Unavailable")
                            .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                            .foregroundStyle(Look.faint)
                    }
                }
            }
        } header: {
            SectionLabel("Paired Phones")
        }
    }

    // MARK: - Active Grants

    private var activeGrants: [EdgeGrant] {
        let now = demoNow ?? Date()
        return store.grants.filter { $0.isActive(now: now) }
    }

    private var grantsSection: some View {
        let visibleGrants = activeGrants
        return Section {
            if visibleGrants.isEmpty {
                Text("No active grants.")
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
            } else {
                ForEach(visibleGrants) { grant in
                    EdgeGrantRowView(
                        grant: grant,
                        busy: store.busyGrants.contains(grant.id),
                        fixedNow: demoNow
                    ) {
                        Task { await store.revokeGrant(grant, client: model.client) }
                    }
                }
            }
        } header: {
            SectionLabel(visibleGrants.isEmpty ? "Active Grants" : "Active Grants (\(visibleGrants.count))")
        }
    }

    private var demoNow: Date? {
        #if DEBUG
        return store.demoNow
        #else
        return nil
        #endif
    }
}

// MARK: - Provider Row

private struct EdgeProviderRowView: View {
    let provider: EdgeProvider
    var fixedNow: Date? = nil
    @Environment(\.interfaceLook) private var look

    private var displayProvider: EdgeProvider {
        provider.decayingStaleHeartbeat(now: fixedNow ?? Date())
    }

    var body: some View {
        let p = displayProvider
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                StatusDot(level: backhaulLevel(p))
                Text(p.name)
                    .font(look.isClassic ? .body.weight(.medium) : .system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .primary : Look.ink)
                Text("\(p.kind.label) · \(p.platform.label)")
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                Spacer(minLength: 8)
                Text(healthSummary(p))
                    .font(look.isClassic ? .caption.monospaced() : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(backhaulColor(p))
            }
            if !p.capabilities.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(p.capabilities) { cap in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            StatusDot(level: runtimeLevel(cap.runtimeAvailability.status))
                            Text(cap.id)
                                .font(look.isClassic ? .caption.monospaced() : .system(size: 11, design: .monospaced))
                                .foregroundStyle(look.isClassic ? .primary : Look.ink)
                            Text(cap.riskFloor.label)
                                .font(look.isClassic ? .caption2 : .system(size: 10, design: .monospaced))
                                .foregroundStyle(look.isClassic ? .secondary : Look.faint)
                            Spacer(minLength: 8)
                            Text(runtimeSummary(cap.runtimeAvailability))
                                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                                .foregroundStyle(runtimeColor(cap.runtimeAvailability.status))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .padding(.leading, 14)
            }
            if !sortedOrigins.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(sortedOrigins, id: \.self) { origin in
                        let status = p.availability.effectiveReachability(for: origin, now: fixedNow ?? Date())
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            StatusDot(level: reachabilityLevel(status))
                            Text(origin)
                                .font(look.isClassic ? .caption.monospaced() : .system(size: 10.5, design: .monospaced))
                                .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(status.label)
                                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                                .foregroundStyle(reachabilityColor(status))
                        }
                    }
                }
                .padding(.leading, 14)
            }
        }
        .padding(.vertical, 2)
    }

    private var sortedOrigins: [String] {
        provider.availability.targetReachable.keys.sorted()
    }

    private func reachabilityLevel(_ status: EdgeTargetReachabilityStatus) -> StatusLevel {
        switch status {
        case .reachable: return .ok
        case .unreachable: return .error
        case .unverified: return .warning
        case .notApplicable: return .off
        }
    }

    private func reachabilityColor(_ status: EdgeTargetReachabilityStatus) -> Color {
        switch status {
        case .reachable: return Color.ok
        case .unreachable: return Color.failed
        case .unverified: return Color.waiting
        case .notApplicable: return Look.faint
        }
    }

    private func backhaulLevel(_ p: EdgeProvider) -> StatusLevel {
        switch p.availability.backhaulReady {
        case .ready: return p.availability.canAcceptNewJob ? .ok : .warning
        case .unknown: return .warning
        case .offline: return .off
        }
    }

    private func backhaulColor(_ p: EdgeProvider) -> Color {
        switch p.availability.backhaulReady {
        case .ready: return p.availability.canAcceptNewJob ? Color.ok : Color.waiting
        case .unknown: return Color.waiting
        case .offline: return Look.faint
        }
    }

    private func healthSummary(_ p: EdgeProvider) -> String {
        let bh = "backhaul \(p.availability.backhaulReady.label.lowercased())"
        let jobs = p.availability.activeJobs.isEmpty ? "" : " · \(p.availability.activeJobs.count) active"
        let accept = p.availability.canAcceptNewJob ? "" : " · paused"
        return bh + accept + jobs
    }

    private func runtimeLevel(_ status: EdgeRuntimeAvailabilityStatus) -> StatusLevel {
        switch status {
        case .available: return .ok
        case .needsUserAction: return .warning
        case .unavailable: return .off
        }
    }

    private func runtimeColor(_ status: EdgeRuntimeAvailabilityStatus) -> Color {
        switch status {
        case .available: return Color.ok
        case .needsUserAction: return Color.waiting
        case .unavailable: return Look.faint
        }
    }

    private func runtimeSummary(_ avail: EdgeCapabilityAvailability) -> String {
        if let reason = avail.reason, !reason.isEmpty {
            return "\(avail.status.label) · \(reason)"
        }
        return avail.status.label
    }
}

// MARK: - Local Auto-Approve Toggle Row (zero Binding(get:set:); #7393)

private struct EdgeLocalAutoApproveRowView: View {
    let localAutoApprove: Bool
    let support: EdgeToolsStore.SettingsSupport
    let localAutoApproveSupported: Bool
    let checking: Bool
    let busy: Bool
    let syncVersion: Int
    let onToggle: @MainActor (Bool) -> Void

    @Environment(\.interfaceLook) private var look
    @State private var isOn: Bool

    init(
        localAutoApprove: Bool,
        support: EdgeToolsStore.SettingsSupport,
        localAutoApproveSupported: Bool,
        checking: Bool = false,
        busy: Bool,
        syncVersion: Int,
        onToggle: @escaping @MainActor (Bool) -> Void
    ) {
        self.localAutoApprove = localAutoApprove
        self.support = support
        self.localAutoApproveSupported = localAutoApproveSupported
        self.checking = checking
        self.busy = busy
        self.syncVersion = syncVersion
        self.onToggle = onToggle
        _isOn = State(initialValue: localAutoApprove)
    }

    private var canToggle: Bool {
        support == .supported && localAutoApproveSupported
    }

    private var helperText: String {
        if canToggle {
            return "Run local agent requests (including LAN/private targets) on this Mac without approval popups. Requests using Vault passwords still ask before running."
        }
        switch support {
        case .unknown:
            return checking
                ? "Checking daemon support…"
                : "Daemon support for local auto-approve is not confirmed yet. Refresh to retry."
        case .supported, .unsupported:
            return "Update the local daemon to configure local auto-approve."
        }
    }

    private var unavailableBadge: String {
        support == .unknown ? (checking ? "Checking…" : "Unconfirmed") : "Unavailable"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Auto-Approve Local Requests")
                    .font(look.isClassic ? .body : .system(size: 12, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .primary : Look.ink)
                Text(helperText)
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if canToggle {
                if !isOn {
                    Text("Off")
                        .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Look.faint)
                        .padding(.top, 2)
                }
                if look.isClassic {
                    Toggle("Auto-Approve Local Requests", isOn: $isOn)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(busy)
                } else {
                    Toggle("", isOn: $isOn)
                        .labelsHidden()
                        .accessibilityLabel("Auto-Approve Local Requests")
                        .fixedSize()
                        .disabled(busy)
                }
            } else {
                Text(unavailableBadge)
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
        .onChange(of: isOn) { _, next in
            guard canToggle, next != localAutoApprove else { return }
            onToggle(next)
        }
        .onChange(of: localAutoApprove) { _, server in
            if isOn != server { isOn = server }
        }
        .onChange(of: localAutoApproveSupported) { _, supported in
            if supported, isOn != localAutoApprove { isOn = localAutoApprove }
        }
        .onChange(of: syncVersion) { _, _ in
            if isOn != localAutoApprove { isOn = localAutoApprove }
        }
    }
}

// MARK: - Remote Phone Approval Toggle Row (zero Binding(get:set:))

private struct EdgeRemotePhoneApprovalRowView: View {
    let remotePhoneApprovals: Bool
    let support: EdgeToolsStore.SettingsSupport
    let localAutoApproveSupported: Bool
    let checking: Bool
    let busy: Bool
    let syncVersion: Int
    let onToggle: @MainActor (Bool) -> Void

    @Environment(\.interfaceLook) private var look
    @State private var isOn: Bool

    init(
        remotePhoneApprovals: Bool,
        support: EdgeToolsStore.SettingsSupport,
        localAutoApproveSupported: Bool = true,
        checking: Bool = false,
        busy: Bool,
        syncVersion: Int,
        onToggle: @escaping @MainActor (Bool) -> Void
    ) {
        self.remotePhoneApprovals = remotePhoneApprovals
        self.support = support
        self.localAutoApproveSupported = localAutoApproveSupported
        self.checking = checking
        self.busy = busy
        self.syncVersion = syncVersion
        self.onToggle = onToggle
        _isOn = State(initialValue: remotePhoneApprovals)
    }

    private var helperText: String {
        switch support {
        case .supported:
            if localAutoApproveSupported {
                return "Optional: let paired phones approve Vault requests or manual requests when local auto-approve is off."
            }
            return "Optional: let paired phones approve or deny this Mac's local requests remotely. Off by default."
        case .unknown:
            return checking
                ? "Checking daemon support…"
                : "Daemon support for remote phone approvals is not confirmed yet. Refresh to retry."
        case .unsupported:
            return "Update the local daemon to configure remote phone approvals."
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Allow Paired Phones to Approve Local Requests")
                    .font(look.isClassic ? .body : .system(size: 12, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .primary : Look.ink)
                Text(helperText)
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if support == .supported {
                if !isOn {
                    Text("Off")
                        .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Look.faint)
                        .padding(.top, 2)
                }
                if look.isClassic {
                    Toggle("Allow Paired Phones to Approve Local Requests", isOn: $isOn)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(busy)
                } else {
                    Toggle("", isOn: $isOn)
                        .labelsHidden()
                        .accessibilityLabel("Allow Paired Phones to Approve Local Requests")
                        .fixedSize()
                        .disabled(busy)
                }
            } else {
                Text(support == .unknown ? (checking ? "Checking…" : "Unconfirmed") : "Unavailable")
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
                    .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
        .onChange(of: isOn) { _, next in
            guard support == .supported, next != remotePhoneApprovals else { return }
            onToggle(next)
        }
        .onChange(of: remotePhoneApprovals) { _, server in
            if isOn != server { isOn = server }
        }
        .onChange(of: syncVersion) { _, _ in
            if isOn != remotePhoneApprovals { isOn = remotePhoneApprovals }
        }
    }
}

/// Non-interactive peer node row shown when daemon support is `.unknown` or `.unsupported` (`#7235`, `#7238`):
/// distinguishes unconfirmed vs unsupported older daemon and never labels an uncontrolled node as `Off`.
private struct EdgeUnavailablePeerNodeRowView: View {
    let device: EdgeDeviceSetting
    let support: EdgeToolsStore.SettingsSupport
    let checking: Bool
    @Environment(\.interfaceLook) private var look

    private var metadataLine: String {
        var parts = [device.platform]
        if let fp = device.shortFingerprint {
            parts.append("fp \(fp)")
        }
        parts.append("epoch \(device.pairingEpoch.prefix(8))")
        return parts.joined(separator: " · ")
    }

    private var detailText: String {
        switch support {
        case .unknown:
            return checking ? metadataLine : "\(metadataLine) · Support not confirmed"
        case .unsupported:
            return "\(metadataLine) · Daemon update required"
        case .supported:
            return metadataLine
        }
    }

    private var trailingBadge: String {
        switch support {
        case .unknown:
            return checking ? "Checking…" : "Unconfirmed"
        case .unsupported:
            return "Unavailable"
        case .supported:
            return ""
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(look.isClassic ? .body : .system(size: 12, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .primary : Look.ink)
                Text(detailText)
                    .font(look.isClassic ? .caption.monospaced() : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(checking ? (look.isClassic ? .secondary : Look.faint) : Color.waiting)
            }
            Spacer(minLength: 12)
            Text(trailingBadge)
                .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                .foregroundStyle(Look.faint)
        }
    }
}

// MARK: - Paired Device Toggle Row (phones & peer nodes; zero Binding(get:set:))

private struct EdgeDeviceRowView: View {
    let device: EdgeDeviceSetting
    let busy: Bool
    let syncVersion: Int
    let onToggle: @MainActor (Bool) -> Void

    @Environment(\.interfaceLook) private var look
    @State private var isOn: Bool

    init(device: EdgeDeviceSetting, busy: Bool, syncVersion: Int, onToggle: @escaping @MainActor (Bool) -> Void) {
        self.device = device
        self.busy = busy
        self.syncVersion = syncVersion
        self.onToggle = onToggle
        _isOn = State(initialValue: device.edgeEnabled)
    }

    private var metadataLine: String {
        var parts = [device.platform]
        if let fp = device.shortFingerprint {
            parts.append("fp \(fp)")
        }
        parts.append("epoch \(device.pairingEpoch.prefix(8))")
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                    .font(look.isClassic ? .body : .system(size: 12, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .primary : Look.ink)
                Text(metadataLine)
                    .font(look.isClassic ? .caption.monospaced() : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .secondary : Look.faint)
            }
            Spacer(minLength: 12)
            if !isOn {
                Text(device.isPhone ? "Paused" : "Off")
                    .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
            }
            if look.isClassic {
                Toggle(device.name, isOn: $isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(busy)
            } else {
                Toggle("", isOn: $isOn)
                    .labelsHidden()
                    .accessibilityLabel(device.name)
                    .fixedSize()
                    .disabled(busy)
            }
        }
        .onChange(of: isOn) { _, next in
            guard next != device.edgeEnabled else { return }
            onToggle(next)
        }
        .onChange(of: device.edgeEnabled) { _, server in
            if isOn != server { isOn = server }
        }
        .onChange(of: syncVersion) { _, _ in
            if isOn != device.edgeEnabled { isOn = device.edgeEnabled }
        }
    }
}

// MARK: - Active Grant Row

private struct EdgeGrantRowView: View {
    let grant: EdgeGrant
    let busy: Bool
    var fixedNow: Date? = nil
    let onRevoke: @MainActor () -> Void

    @Environment(\.interfaceLook) private var look

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusDot(level: riskLevel)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(grant.capabilityId)
                        .font(look.isClassic ? .body.monospaced() : .system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(look.isClassic ? .primary : Look.ink)
                    Text("· \(grant.effectiveRisk.label)")
                        .font(look.isClassic ? .caption : .system(size: 10.5, design: .monospaced))
                        .foregroundStyle(riskColor)
                    Text("· \(grant.providerId)")
                        .font(look.isClassic ? .caption.monospaced() : .system(size: 10.5, design: .monospaced))
                        .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(scopeLine)
                    .font(look.isClassic ? .caption.monospaced() : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(look.isClassic ? .secondary : Look.ink2)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Text(expiryLine)
                    .font(look.isClassic ? .caption.monospacedDigit() : .system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
            }
            Spacer(minLength: 8)
            if look.isClassic {
                Button("Revoke", role: .destructive, action: onRevoke)
                    .disabled(busy)
            } else {
                Button("Revoke", action: onRevoke)
                    .buttonStyle(PixelSettingsButtonStyle(destructive: true))
                    .disabled(busy)
            }
        }
        .padding(.vertical, 2)
    }

    private var scopeLine: String {
        var parts: [String] = []
        if let origin = grant.targetOrigin, !origin.isEmpty {
            parts.append(origin)
        }
        if let path = grant.actionPathScope, !path.isEmpty {
            parts.append(path)
        }
        parts.append(grant.requesterScope)
        return parts.joined(separator: " · ")
    }

    private var expiryLine: String {
        let now = fixedNow ?? Date()
        let remaining = EdgeApprovalPolicy.remainingText(deadlineAtMs: grant.expiresAt, now: now)
        let date = Date(timeIntervalSince1970: grant.expiresAt / 1000.0)
        return "Expires \(date.formatted(date: .abbreviated, time: .shortened)) (\(remaining))"
    }

    private var riskLevel: StatusLevel {
        switch grant.effectiveRisk {
        case .observe: return .ok
        case .scopedRead: return .warning
        case .mutating: return .error
        }
    }

    private var riskColor: Color {
        switch grant.effectiveRisk {
        case .observe: return Color.ok
        case .scopedRead: return Color.waiting
        case .mutating: return Color.failed
        }
    }
}
