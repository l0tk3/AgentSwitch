import AgentSwitchKit
import SwiftUI

/// `Settings › This Phone › Edge Tools` (`#6592`, `#7191` per-node sovereignty & isolated remote Mac approvals).
/// Uses `@State` synced via `.onChange` (no inline custom closures in view body).
struct EdgeSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @State private var showAddCredential = false
    @State private var newCredRef = ""
    @State private var newCredAccount = ""
    @State private var newCredSecret = ""
    @State private var credError: String?

    private var edge: EdgeCoordinator { model.edge }

    var body: some View {
        let _ = paletteSignature
        LookForm {
            Section {
                if model.macs.servers.isEmpty {
                    Text("No paired Macs yet. Pair a Mac to configure Edge Tools access.")
                        .font(.footnote)
                        .foregroundStyle(Theme.inkDim)
                } else {
                    ForEach(model.macs.servers, id: \.fingerprint) { server in
                        let isActive = server.fingerprint == model.profile?.fingerprint
                        let isEnabled = edge.isNodeEnabled(fingerprint: server.fingerprint, deviceId: server.deviceId)
                        EdgeNodeToggleRow(
                            server: server,
                            isActive: isActive,
                            isEnabled: isEnabled,
                            statusText: nodeStatusText(server: server, isActive: isActive, isEnabled: isEnabled),
                            statusColor: nodeStatusColor(isActive: isActive, isEnabled: isEnabled)
                        ) { next in
                            edge.setNodeEnabled(next, fingerprint: server.fingerprint, deviceId: server.deviceId)
                            if isActive {
                                edge.syncConnection(
                                    profile: model.profile,
                                    api: model.api,
                                    endpoint: model.connection.endpoint,
                                    allPairedPorts: Set(model.macs.servers.map(\.port))
                                )
                            }
                        }
                    }
                }
                if edge.isActiveNodeEnabled && edge.snapshot.disabledByMac {
                    Text("Mac side has Edge Tools disabled for this phone. Enable it in Mac Settings › Edge Tools.")
                        .font(.footnote)
                        .foregroundStyle(Theme.waiting)
                }
            } header: {
                SectionLabel("Share Edge Tools With Nodes")
            } footer: {
                Text("Turning a Mac on lets it run this phone's Edge Tools automatically while AgentSwitch is open. Requests using local credentials still ask before running; turning a Mac off or re-pairing stops access immediately.")
            }

            Section {
                EdgePublicEgressToggleRow(isEnabled: edge.allowPublicTunnelEgress) { next in
                    edge.setAllowPublicTunnelEgress(next)
                }
                if let notice = edge.tunnelNotice {
                    HStack(alignment: .top, spacing: 8) {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(Theme.failed)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button {
                            edge.dismissTunnelNotice()
                        } label: {
                            Text("知道了")
                                .mono(12, weight: .semibold)
                                .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                SectionLabel("Jump Tunnel Egress")
            } footer: {
                Text("默认关闭（仅限当前 Wi-Fi 局域网段）。开启后可在每次前台授权时放行蜂窝或公网出口；始终拦截回环、本机 IP、云元数据、Fake-IP 与配对控制口。关闭后立即撤销所有公网/蜂窝隧道，不影响仅局域网隧道。")
            }

            if !edge.tunnelSnapshot.activeTunnels.isEmpty {
                Section {
                    ForEach(edge.tunnelSnapshot.activeTunnels) { tunnel in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(tunnel.requesterName) · \(tunnel.egressMode.displayScope(allowedSubnet: tunnel.allowedSubnet))")
                                    .mono(13, weight: .semibold)
                                    .foregroundStyle(Theme.ink)
                                    .lineLimit(1)
                                Text("\(tunnel.requesterLabel) · \(tunnel.activeStreams) active stream\(tunnel.activeStreams == 1 ? "" : "s")")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.secondaryInk)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button(role: .destructive) {
                                Task { await edge.stopTunnel(tunnelId: tunnel.tunnelId) }
                            } label: {
                                Text("Stop")
                                    .mono(12.5, weight: .semibold)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.failed)
                        }
                    }
                } header: {
                    SectionLabel("Active Jump Tunnels")
                } footer: {
                    Text("Jump tunnels stay in memory only and close immediately when you tap Stop, lock your phone, leave the app, or change networks.")
                }
            }

            if !edge.remoteLocalApprovals.isEmpty {
                Section {
                    let macName = edge.remoteLocalNodeName ?? model.profile?.name ?? "Mac"
                    ForEach(edge.remoteLocalApprovals) { item in
                        Button {
                            edge.presentedApproval = nil
                            edge.presentedRemoteLocalApproval = item
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Mac · \(macName) · \(item.capabilityId)")
                                        .mono(13, weight: .semibold)
                                        .foregroundStyle(Theme.ink)
                                        .lineLimit(1)
                                    Text(item.targetOrigin ?? item.impactSummary)
                                        .font(.footnote)
                                        .foregroundStyle(Theme.secondaryInk)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text("Review")
                                    .mono(12.5, weight: .medium)
                                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    SectionLabel("Remote Mac Approvals")
                } footer: {
                    Text("Local PC requests forwarded by your connected Mac for remote approval.")
                }
            }

            Section {
                LabeledContent("Backhaul") {
                    Text(backhaulWord)
                        .mono(13)
                        .foregroundStyle(backhaulColor)
                }
                LabeledContent("Can Accept New Jobs") {
                    let ready = edge.snapshot.canAcceptNewJob && edge.currentGate.canAcceptNewJob
                    Text(ready ? "Ready" : "Paused")
                        .mono(13)
                        .foregroundStyle(ready ? Theme.done : Theme.inkDim)
                }
                LabeledContent("Network Path") {
                    let iface = edge.pathSnapshot.interfaceTypes.isEmpty ? "Offline" : edge.pathSnapshot.interfaceTypes.joined(separator: ", ")
                    Text(iface)
                        .mono(13)
                        .foregroundStyle(Theme.secondaryInk)
                }
                LabeledContent("Active Jobs") {
                    Text("\(edge.snapshot.activeJobs.count)")
                        .mono(13)
                        .foregroundStyle(Theme.secondaryInk)
                }
            } header: {
                SectionLabel("Health")
            }

            Section {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local Network (TN3179)")
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                        Text(localNetSubtitle)
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    if edge.localNetwork.state == .granted {
                        Text("Available")
                            .mono(13)
                            .foregroundStyle(Theme.done)
                    } else {
                        Button {
                            Task { await edge.requestLocalNetworkPermission() }
                        } label: {
                            Text(edge.localNetwork.probing ? "Checking…" : (edge.localNetwork.state == .denied ? "Recheck" : "Allow"))
                                .mono(13, weight: .medium)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(edge.localNetwork.state == .denied ? Theme.failed : (look.isClassic ? Theme.signal : Theme.ink))
                        .disabled(edge.localNetwork.probing)
                    }
                }
            } header: {
                SectionLabel("Permissions")
            }

            Section {
                ForEach(edge.capabilities) { cap in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cap.id)
                                .mono(13, weight: .medium)
                                .foregroundStyle(Theme.ink)
                            Text(cap.title)
                                .font(.footnote)
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        Spacer(minLength: 8)
                        Text(availabilityWord(cap.runtimeAvailability.status))
                            .mono(12)
                            .foregroundStyle(availabilityColor(cap.runtimeAvailability.status))
                    }
                }
            } header: {
                SectionLabel("Capabilities")
            }

            Section {
                if edge.snapshot.pendingApprovals.isEmpty {
                    Text("No manual approvals pending. Enabled Macs run non-credentialed requests automatically while AgentSwitch is open.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkDim)
                } else {
                    ForEach(edge.snapshot.pendingApprovals) { job in
                        Button {
                            edge.presentedRemoteLocalApproval = nil
                            edge.presentedApproval = job
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(job.capabilityId)
                                        .mono(13.5, weight: .semibold)
                                        .foregroundStyle(Theme.ink)
                                    Text(job.targetOrigin ?? job.resolvedImpactSummary)
                                        .font(.footnote)
                                        .foregroundStyle(Theme.secondaryInk)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text("Review")
                                    .mono(12.5, weight: .medium)
                                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                SectionLabel("Pending Approvals")
            }

            Section {
                if edge.enrolledCredentials.isEmpty {
                    Text("No device-local credentials saved. Credentials stay in iOS Keychain on this phone and are only injected after TLS verification.")
                        .font(.footnote)
                        .foregroundStyle(Theme.inkDim)
                } else {
                    ForEach(edge.enrolledCredentials) { item in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.ref)
                                    .mono(13, weight: .medium)
                                    .foregroundStyle(Theme.ink)
                                Text("Version: \(item.version)")
                                    .mono(11.5)
                                    .foregroundStyle(Theme.secondaryInk)
                            }
                            Spacer(minLength: 8)
                            Button(role: .destructive) {
                                edge.deleteLocalCredential(ref: item.ref)
                            } label: {
                                Text("Delete").mono(12)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.failed)
                        }
                    }
                }
                Button {
                    newCredRef = ""
                    newCredAccount = ""
                    newCredSecret = ""
                    credError = nil
                    showAddCredential = true
                } label: {
                    Text("Add Local Credential")
                        .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                }
            } header: {
                SectionLabel("Local Field Credentials")
            }

            if let err = edge.lastError {
                Section {
                    Text(err).font(.footnote).foregroundStyle(Theme.failed)
                }
            }
        }
        .navigationTitle("Edge Tools")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            edge.reloadNodePermissions()
            edge.reloadEnrolledCredentials()
        }
        .sheet(isPresented: $showAddCredential) {
            NavigationStack {
                LookForm {
                    Section {
                        TextField("Reference name (e.g. lan_api)", text: $newCredRef)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Username (optional, for Basic Auth)", text: $newCredAccount)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Secret / Bearer Token", text: $newCredSecret)
                    } header: {
                        SectionLabel("Device-Only Keychain")
                    } footer: {
                        Text("Stored with WhenUnlockedThisDeviceOnly; never sent to Mac.")
                    }
                    if let credError {
                        Section {
                            Text(credError).font(.footnote).foregroundStyle(Theme.failed)
                        }
                    }
                }
                .navigationTitle("Add Credential")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showAddCredential = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            do {
                                try edge.saveLocalCredential(ref: newCredRef, account: newCredAccount, value: newCredSecret)
                                showAddCredential = false
                            } catch {
                                credError = error.localizedDescription
                            }
                        }
                        .disabled(newCredRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newCredSecret.isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .refreshable {
            await edge.refreshPending()
        }
    }

    private func nodeStatusText(server: ServerProfile, isActive: Bool, isEnabled: Bool) -> String {
        guard isEnabled else { return "Off" }
        if isActive {
            if edge.snapshot.disabledByMac { return "Paused by Mac" }
            if edge.snapshot.backhaulReady == .ready { return "Active" }
            return model.connection.endpoint != nil ? "Enabled · Connecting" : "Enabled · Offline"
        }
        return "Enabled (not connected)"
    }

    private func nodeStatusColor(isActive: Bool, isEnabled: Bool) -> Color {
        guard isEnabled else { return Theme.inkDim }
        if isActive {
            if edge.snapshot.disabledByMac { return Theme.waiting }
            if edge.snapshot.backhaulReady == .ready { return Theme.done }
        }
        return Theme.secondaryInk
    }

    private var backhaulWord: String {
        switch edge.snapshot.backhaulReady {
        case .ready: "Ready"
        case .unknown: "Unknown"
        case .offline: "Offline"
        }
    }

    private var backhaulColor: Color {
        switch edge.snapshot.backhaulReady {
        case .ready: Theme.done
        case .unknown: Theme.waiting
        case .offline: Theme.inkDim
        }
    }

    private var localNetSubtitle: String {
        switch edge.localNetwork.state {
        case .granted: "Authorized for approved LAN diagnostics & HTTPS."
        case .undetermined: "Needs foreground authorization before running LAN tools."
        case .denied: "Denied in iOS Settings › AgentSwitch › Local Network."
        }
    }

    private func availabilityWord(_ status: EdgeRuntimeAvailabilityStatus) -> String {
        switch status {
        case .available: "available"
        case .needsUserAction: "needs_action"
        case .unavailable: "unavailable"
        }
    }

    private func availabilityColor(_ status: EdgeRuntimeAvailabilityStatus) -> Color {
        switch status {
        case .available: Theme.done
        case .needsUserAction: Theme.waiting
        case .unavailable: Theme.failed
        }
    }
}

/// Per-node toggle row with `@State` sync.
private struct EdgeNodeToggleRow: View {
    let server: ServerProfile
    let isActive: Bool
    let isEnabled: Bool
    let statusText: String
    let statusColor: Color
    let onToggle: (Bool) -> Void

    @Environment(\.interfaceLook) private var look
    @State private var toggleOn = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(server.name)
                        .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    if isActive {
                        Text("Current")
                            .mono(10.5, weight: .medium)
                            .foregroundStyle(look.isClassic ? Theme.signal : Theme.secondaryInk)
                    }
                }
                HStack(spacing: 6) {
                    Text(statusText)
                        .mono(12)
                        .foregroundStyle(statusColor)
                    Text("· \(String(server.fingerprint.prefix(8)))")
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $toggleOn)
                .labelsHidden()
                .tint(look.isClassic ? Theme.signal : Theme.ink)
        }
        .onAppear {
            toggleOn = isEnabled
        }
        .onChange(of: isEnabled) { _, next in
            if toggleOn != next { toggleOn = next }
        }
        .onChange(of: toggleOn) { _, next in
            if next != isEnabled { onToggle(next) }
        }
    }
}

/// Persisted Layer-1 opt-in toggle for cellular / public jump tunnel egress using `@State` sync (zero custom `Binding`, `#8076`).
private struct EdgePublicEgressToggleRow: View {
    let isEnabled: Bool
    let onToggle: (Bool) -> Void

    @Environment(\.interfaceLook) private var look
    @State private var toggleOn = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("允许跳板隧道访问公网 / 蜂窝网络")
                    .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(isEnabled ? "已开启 · 每次仍需前台确认" : "默认关闭 · 仅限当前 Wi-Fi 局域网段")
                    .mono(11.5)
                    .foregroundStyle(isEnabled ? Theme.waiting : Theme.inkDim)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $toggleOn)
                .labelsHidden()
                .tint(look.isClassic ? Theme.signal : Theme.ink)
        }
        .onAppear {
            toggleOn = isEnabled
        }
        .onChange(of: isEnabled) { _, next in
            if toggleOn != next { toggleOn = next }
        }
        .onChange(of: toggleOn) { _, next in
            if next != isEnabled { onToggle(next) }
        }
    }
}
