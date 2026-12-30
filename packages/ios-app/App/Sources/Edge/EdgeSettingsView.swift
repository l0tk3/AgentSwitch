import AgentSwitchKit
import SwiftUI

/// `Settings › This Phone › Edge Tools` (§1.2, §1.3, TN3179 three-state local network controls).
/// Zero `Binding(get:set:)` in `body` (uses `@State` synced via `.onChange`).
struct EdgeSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @State private var toggleOn = false

    private var edge: EdgeCoordinator { model.edge }

    var body: some View {
        let _ = paletteSignature
        LookForm {
            Section {
                Toggle("Enable Edge Tools on This Phone", isOn: $toggleOn)
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                if edge.snapshot.disabledByMac {
                    Text("Mac side has Edge Tools disabled for this phone. Enable it in Mac Settings › Edge Tools.")
                        .font(.footnote)
                        .foregroundStyle(Theme.waiting)
                }
            } header: {
                SectionLabel("Provider")
            }

            Section {
                LabeledContent("Backhaul") {
                    Text(backhaulWord)
                        .mono(13)
                        .foregroundStyle(backhaulColor)
                }
                LabeledContent("Can Accept New Jobs") {
                    Text(edge.currentGate.canAcceptNewJob ? "Ready" : "Paused")
                        .mono(13)
                        .foregroundStyle(edge.currentGate.canAcceptNewJob ? Theme.done : Theme.inkDim)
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
                    if edge.localNetwork.state == .undetermined {
                        Button {
                            Task { await edge.requestLocalNetworkPermission() }
                        } label: {
                            Text(edge.localNetwork.probing ? "Checking…" : "Allow")
                                .mono(13, weight: .medium)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                        .disabled(edge.localNetwork.probing)
                    } else {
                        Text(edge.localNetwork.state == .granted ? "Available" : "Denied")
                            .mono(13)
                            .foregroundStyle(edge.localNetwork.state == .granted ? Theme.done : Theme.failed)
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
                    Text("No pending Edge approval requests.")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkDim)
                } else {
                    ForEach(edge.snapshot.pendingApprovals) { job in
                        Button {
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

            if let err = edge.lastError {
                Section {
                    Text(err).font(.footnote).foregroundStyle(Theme.failed)
                }
            }
        }
        .navigationTitle("Edge Tools")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { toggleOn = edge.enabled }
        .onChange(of: toggleOn) { _, next in
            if next != edge.enabled {
                edge.setEnabled(next)
                edge.syncConnection(profile: model.profile, api: model.api, endpoint: model.connection.endpoint)
            }
        }
        .onChange(of: edge.enabled) { _, next in
            if toggleOn != next { toggleOn = next }
        }
        .refreshable {
            await edge.refreshPending()
        }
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
