import AgentSwitchKit
import SwiftUI

/// `Settings › This Phone › Edge Tools` (`#6592`, `#7191` per-node sovereignty & isolated remote Mac approvals).
/// Uses `@State` synced via `.onChange` (no inline custom closures in view body).
struct EdgeSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.paletteSignature) private var paletteSignature
    @State private var showAddCredential = false
    @State private var newCredRef = ""
    @State private var newCredAccount = ""
    @State private var newCredSecret = ""
    @State private var credError: String?
    @State private var selectedActivity: EdgeJobActivityRecord?

    private static let recentActivityEmptyAnchorId = "edge-recent-activity-empty-anchor"

    private var edge: EdgeCoordinator { model.edge }

    var body: some View {
        let _ = paletteSignature
        ScrollViewReader { proxy in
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
                SectionLabel("Public & Cellular Egress")
            } footer: {
                Text("默认关闭（仅限当前 Wi-Fi 或个人热点局域网段）。开启后放行蜂窝/公网批量探测（单批最多 32 个公网目标），并可在每次前台授权时放行蜂窝或公网跳板出口；始终拦截回环、本机/热点网关 IP、定向广播、云元数据、CGNAT、Fake-IP 与配对控制口。关闭后立即撤销所有公网/蜂窝隧道并停止公网批量探测，不影响局域网隧道。")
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
                if edge.recentJobActivities.isEmpty {
                    Text("暂无调用记录。已启用的 Mac 在前台调用本机 Edge Tools 时，最近 30 条脱敏记录会显示在这里。")
                        .font(.footnote)
                        .foregroundStyle(Theme.inkDim)
                        .id(Self.recentActivityEmptyAnchorId)
                } else {
                    ForEach(edge.recentJobActivities) { record in
                        Button {
                            selectedActivity = record
                        } label: {
                            EdgeJobActivityRow(record: record)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    SectionLabel(recentActivityHeaderTitle)
                    Spacer(minLength: 8)
                    if !edge.recentJobActivities.isEmpty {
                        Button {
                            selectedActivity = nil
                            edge.clearRecentJobActivities()
                        } label: {
                            if look.isClassic {
                                Text("清空")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(Theme.signal)
                            } else {
                                Text("[ 清空 ]")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Theme.ink)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空最近调用记录")
                    }
                }
            } footer: {
                Text("仅驻留内存（最多保留最近 30 条脱敏记录，不含 URL 参数与凭据）；锁屏、退后台、切换或停用 Mac 时自动清空。")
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
            .onAppear {
                edge.reloadNodePermissions()
                edge.reloadEnrolledCredentials()
                #if DEBUG
                if selectedActivity == nil,
                   UserDefaults.standard.bool(forKey: "uiDemo"),
                   UserDefaults.standard.string(forKey: "uiDemoScreen") == "edgeactivitydetail" {
                    selectedActivity = edge.recentJobActivities.first(where: { $0.status == .blocked }) ?? edge.recentJobActivities.first
                }
                #endif
            }
            .task(id: edge.recentActivityFocusToken) {
                guard let token = edge.recentActivityFocusToken else { return }
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, edge.recentActivityFocusToken == token else { return }
                edge.consumeFocusRecentActivity(token)
                scrollToRecentActivity(proxy: proxy)
            }
            .onChange(of: edge.recentJobActivities) { _, items in
                if let current = selectedActivity {
                    if let updated = items.first(where: { $0.id == current.id }) {
                        if updated != current { selectedActivity = updated }
                    } else {
                        selectedActivity = nil
                    }
                }
            }
        }
        .navigationTitle("Edge Tools")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedActivity) { record in
            EdgeJobActivityDetailSheet(record: record)
                .followsLook()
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

    private var recentActivityHeaderTitle: String {
        let count = edge.recentJobActivities.count
        return count == 0 ? "Recent Activity" : "Recent Activity · \(count)"
    }

    private func scrollToRecentActivity(proxy: ScrollViewProxy) {
        let anchor = UnitPoint(x: 0.5, y: 0.16)
        let animate = !reduceMotion
        if let firstId = edge.recentJobActivities.first?.id {
            if animate {
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(firstId, anchor: anchor)
                }
            } else {
                proxy.scrollTo(firstId, anchor: anchor)
            }
        } else {
            if animate {
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(Self.recentActivityEmptyAnchorId, anchor: anchor)
                }
            } else {
                proxy.scrollTo(Self.recentActivityEmptyAnchorId, anchor: anchor)
            }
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

/// Persisted Layer-1 opt-in toggle for cellular / public probing & jump tunnel egress using `@State` sync (zero custom `Binding`, `#8076`, `#8485`).
private struct EdgePublicEgressToggleRow: View {
    let isEnabled: Bool
    let onToggle: (Bool) -> Void

    @Environment(\.interfaceLook) private var look
    @State private var toggleOn = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("允许通过蜂窝 / 公网执行探测与跳板隧道")
                    .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(isEnabled ? "已开启 · 放行公网探测，隧道仍需每次前台确认" : "默认关闭 · 仅限当前 Wi-Fi / 个人热点局域网段")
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

/// Strictly redacted row in `Settings › Edge Tools › Recent Activity` (Plan C, `#8394`).
private struct EdgeJobActivityRow: View {
    let record: EdgeJobActivityRecord

    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        HStack(alignment: .center, spacing: 10) {
            leadingStatusMark
            VStack(alignment: .leading, spacing: 2.5) {
                Text(record.commandSummary)
                    .mono(look.isClassic ? 12.5 : 12, weight: .semibold)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitleText)
                    .font(look.isClassic ? .footnote : .system(size: 11.5, design: .monospaced))
                    .foregroundStyle(isAlertStatus ? Theme.failed : Theme.secondaryInk)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(primaryMetricText)
                    .mono(12, weight: .semibold)
                    .monospacedDigit()
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                Text(secondaryMetricText)
                    .mono(look.isClassic ? 10.5 : 10)
                    .monospacedDigit()
                    .foregroundStyle(Theme.inkDim)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.inkDim.opacity(0.75))
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("轻点查看脱敏调用详情")
    }

    @ViewBuilder
    private var leadingStatusMark: some View {
        if look.isClassic {
            ZStack {
                if record.status == .running {
                    Circle()
                        .fill(statusColor.opacity(0.22))
                        .frame(width: 14, height: 14)
                }
                Circle()
                    .fill(statusColor)
                    .frame(width: 7.5, height: 7.5)
            }
            .frame(width: 14, height: 14)
        } else {
            Rectangle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .frame(width: 12, height: 12)
        }
    }

    private var isAlertStatus: Bool {
        record.status == .blocked || record.status == .failed
    }

    private var statusColor: Color {
        switch record.status {
        case .running: Theme.busy
        case .succeeded: Theme.done
        case .blocked, .failed: Theme.failed
        case .canceled: Theme.inkDim
        }
    }

    private var subtitleText: String {
        switch record.status {
        case .running:
            return "\(record.nodeName) · 执行中"
        case .succeeded:
            return "\(record.nodeName) · 已完成"
        case .blocked:
            if let tag = record.reasonTag {
                return "\(record.nodeName) · 拦截 · \(tag)"
            }
            return "\(record.nodeName) · 已拦截"
        case .failed:
            if let tag = record.reasonTag {
                return "\(record.nodeName) · 失败 · \(tag)"
            }
            return "\(record.nodeName) · 调用失败"
        case .canceled:
            return "\(record.nodeName) · 已取消"
        }
    }

    private var primaryMetricText: String {
        switch record.status {
        case .running:
            return "执行中"
        case .succeeded:
            return record.durationMs.map { EdgeJobFeedbackPillState.formatDuration(ms: $0) } ?? "已完成"
        case .blocked:
            return "已拦截"
        case .failed:
            return "失败"
        case .canceled:
            return "已取消"
        }
    }

    private var secondaryMetricText: String {
        let clock = EdgeJobActivityClock.format(ms: record.updatedAtMs)
        if record.status != .succeeded && record.status != .running, let ms = record.durationMs {
            return "\(EdgeJobFeedbackPillState.formatDuration(ms: ms)) · \(clock)"
        }
        return clock
    }

    private var accessibilitySummary: String {
        let statusWord: String = switch record.status {
        case .running: "执行中"
        case .succeeded: "已完成"
        case .blocked: "已拦截"
        case .failed: "调用失败"
        case .canceled: "已取消"
        }
        let reasonPart = record.reasonTag.map { "，原因 \($0)" } ?? ""
        let durPart = record.durationMs.map { "，耗时 \(EdgeJobFeedbackPillState.formatDuration(ms: $0))" } ?? ""
        let clock = EdgeJobActivityClock.format(ms: record.updatedAtMs)
        return "\(record.nodeName) 调用 \(record.commandSummary)，\(statusWord)\(reasonPart)\(durPart)，时间 \(clock)"
    }
}

/// Strictly redacted read-only detail sheet for a single in-memory Recent Activity record (Plan C, `#8394`).
private struct EdgeJobActivityDetailSheet: View {
    let record: EdgeJobActivityRecord

    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.paletteSignature) private var paletteSignature

    private var dark: Bool { scheme == .dark }

    var body: some View {
        let _ = paletteSignature
        NavigationStack {
            LookForm {
                Section {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.capabilityId)
                                .mono(14, weight: .semibold)
                                .foregroundStyle(Theme.ink)
                            Text(record.capabilityTitle)
                                .font(look.isClassic ? .footnote : .system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        Spacer(minLength: 8)
                        statusBadge
                    }
                    .padding(.vertical, 2)
                } header: {
                    SectionLabel("Capability")
                }

                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("简略命令")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                        Text(record.commandSummary)
                            .mono(13, weight: .semibold)
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                    LabeledContent("来源节点") {
                        Text(record.nodeName)
                            .mono(13, weight: .medium)
                            .foregroundStyle(Theme.ink)
                    }
                    LabeledContent("执行状态") {
                        Text(statusWord)
                            .mono(13, weight: .semibold)
                            .foregroundStyle(statusColor)
                    }
                    if let tag = record.reasonTag {
                        LabeledContent("原因分类") {
                            Text(tag)
                                .mono(13, weight: .semibold)
                                .foregroundStyle(Theme.failed)
                        }
                    }
                    if let detail = EdgeJobActivityEvent.reasonDetail(record.reasonCode) {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let ms = record.durationMs {
                        LabeledContent("执行耗时") {
                            Text(EdgeJobFeedbackPillState.formatDuration(ms: ms))
                                .mono(13, weight: .medium)
                                .monospacedDigit()
                                .foregroundStyle(Theme.ink)
                        }
                    }
                    LabeledContent("开始时间") {
                        Text(EdgeJobActivityClock.format(ms: record.startedAtMs))
                            .mono(13)
                            .monospacedDigit()
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    if record.updatedAtMs != record.startedAtMs {
                        LabeledContent("更新时间") {
                            Text(EdgeJobActivityClock.format(ms: record.updatedAtMs))
                                .mono(13)
                                .monospacedDigit()
                                .foregroundStyle(Theme.secondaryInk)
                        }
                    }
                } header: {
                    SectionLabel("Redacted Summary")
                } footer: {
                    Text("仅驻留内存，不保存 URL 参数、响应正文或凭据；退出 App、锁屏、退后台、切换或停用 Mac，或点击清空后立即销毁。")
                }
            }
            .navigationTitle("调用详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.fraction(0.72), .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if look.isClassic {
            Text(statusWord)
                .mono(11, weight: .semibold)
                .foregroundStyle(statusColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(statusColor.opacity(dark ? 0.22 : 0.14), in: Capsule())
        } else {
            Text(statusWord)
                .mono(11, weight: .semibold)
                .foregroundStyle(dark ? Color.black : Color.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(statusColor)
        }
    }

    private var statusColor: Color {
        switch record.status {
        case .running: Theme.busy
        case .succeeded: Theme.done
        case .blocked, .failed: Theme.failed
        case .canceled: Theme.inkDim
        }
    }

    private var statusWord: String {
        switch record.status {
        case .running: "执行中"
        case .succeeded: "已完成"
        case .blocked: "已拦截"
        case .failed: "调用失败"
        case .canceled: "已取消"
        }
    }
}

private enum EdgeJobActivityClock {
    static func format(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(max(0, ms)) / 1_000.0)
        return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }
}
