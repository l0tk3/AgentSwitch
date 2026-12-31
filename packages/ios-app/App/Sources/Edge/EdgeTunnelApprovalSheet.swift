import AgentSwitchKit
import SwiftUI

/// Explicit foreground confirmation sheet for Edge v1b reverse jump-host TCP tunnels (Rev 5 §1.1).
///
/// - Default OFF / never auto-accepted.
/// - Shows requesting Mac name, terminal/session label, exact allowed private Wi-Fi subnet,
///   requested TTL & idle timeout, and explicit Allow / Deny actions.
/// - Uses direct `@Bindable` / `@State` wiring in `body` (Xcode 26.6 IRGen rule).
struct EdgeTunnelApprovalSheet: View {
    let request: EdgeTunnelOpenRequest
    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var lock
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature
    @Environment(\.dismiss) private var dismiss
    /// Per-request opt-in keep-screen-awake toggle — ALWAYS defaults to `false` with zero carryover across requests (#8010 §2.2, #8016 ①).
    @State private var keepScreenAwake = false

    private var edge: EdgeCoordinator { model.edge }
    private var busy: Bool { edge.busyTunnelId == request.tunnelId }
    private var allowedSubnet: String? { edge.currentAllowedTunnelSubnet }
    private var needsLocalNetAuth: Bool { edge.localNetwork.state == .undetermined }
    private var localNetDenied: Bool { edge.localNetwork.state == .denied }
    private var wifiUnavailable: Bool { allowedSubnet == nil || edge.pathSnapshot.wifi?.vpnLockdown == true }
    private var isExpired: Bool { Int64(Date().timeIntervalSince1970 * 1000) >= request.expiresAt }
    private var invalidDuration: Bool { !request.hasValidDurations }

    private var allowDisabled: Bool {
        busy || lock.locked || !edge.currentGate.canAcceptNewJob
            || edge.snapshot.disabledByMac
            || edge.snapshot.pairingEpoch != request.pairingEpoch
            || localNetDenied || wifiUnavailable || isExpired || invalidDuration
    }

    var body: some View {
        let _ = paletteSignature
        NavigationStack {
            LookForm {
                warningSection
                requesterSection
                scopeSection
                if needsLocalNetAuth || localNetDenied || wifiUnavailable || isExpired || invalidDuration {
                    guardsSection
                }
                if let err = edge.tunnelError {
                    Section {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(Theme.failed)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                actionBar
            }
            .onAppear {
                keepScreenAwake = false
            }
            .onChange(of: request.tunnelId) { _, _ in
                keepScreenAwake = false
            }
            .navigationTitle("Jump Tunnel Request")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        if look.isClassic { Text("Close") } else { Text("Close").mono(15) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
        }
        .presentationDetents([.large])
    }

    private var warningSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Theme.waiting.opacity(0.9))
                        .frame(width: 7, height: 7)
                    Text("Foreground Confirmation Required · Not Yet Active")
                        .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                }
                Text("Allowing opens a temporary in-memory TCP relay through this phone's physical Wi-Fi for the private subnet below. Locking the phone, switching networks, leaving the app, or tapping Stop closes it immediately.")
                    .font(.footnote)
                    .foregroundStyle(Theme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        }
    }

    private var requesterSection: some View {
        Section {
            detailRow("Mac", value: request.requesterName, mono: false)
            detailRow("Terminal / Session", value: request.requesterLabel, mono: true)
            detailRow("Pairing Epoch", value: request.pairingEpoch, mono: true)
        } header: {
            SectionLabel("Requester")
        }
    }

    private var scopeSection: some View {
        Section {
            detailRow(
                "Allowed Wi-Fi Subnet",
                value: allowedSubnet ?? "Unavailable (Private Wi-Fi Required)",
                mono: true,
                tone: allowedSubnet == nil ? Theme.failed : Theme.ink
            )
            detailRow("Max Duration (TTL)", value: formatDuration(request.ttlSec), mono: true)
            detailRow("Idle Timeout", value: formatDuration(request.idleTimeoutSec), mono: true)
            if let dns = request.dnsServer, !dns.isEmpty {
                detailRow("LAN DNS Server", value: dns, mono: true)
            }
            detailRow("Network Epoch", value: edge.pathSnapshot.networkEpoch ?? "Unknown", mono: true)
            Toggle("隧道活跃期间保持亮屏", isOn: $keepScreenAwake)
                .tint(look.isClassic ? Theme.signal : Theme.ink)
        } header: {
            SectionLabel("Tunnel Scope & Limits")
        } footer: {
            Text("默认不阻止息屏，仅对本次请求生效。未锁屏短暂切后台最多宽限 25 秒，锁屏或 App 上锁立即断开；可随时通过顶部横幅或灵动岛/锁屏实时活动一键停止（将同步撤销全部活跃及建立中隧道）。")
        }
    }

    private var guardsSection: some View {
        Section {
            if needsLocalNetAuth {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Local Network Permission")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.ink)
                        Text("Required on iOS before opening TCP streams to LAN hosts.")
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    Button {
                        Task { await edge.requestLocalNetworkPermission() }
                    } label: {
                        Text(edge.localNetwork.probing ? "Checking…" : "Allow")
                            .mono(13, weight: .medium)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
                    .disabled(edge.localNetwork.probing)
                }
            } else if localNetDenied {
                Text("Local Network permission is denied in iOS Settings. Enable it before opening a LAN jump tunnel.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }

            if wifiUnavailable {
                Text("An active private Wi-Fi network without VPN lockdown is required to open a LAN jump tunnel.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }

            if isExpired {
                Text("This jump tunnel request has expired and can no longer be approved.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }

            if invalidDuration {
                Text("Requested tunnel duration is outside allowed limits (TTL 60–900s, idle 30–600s).")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
            }
        } header: {
            SectionLabel("Pre-Flight Checks")
        }
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            Button(role: .destructive) {
                Task { await edge.denyTunnel(request) }
            } label: {
                Text("Deny")
                    .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 14, weight: .semibold, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.bordered)
            .tint(Theme.failed)
            .disabled(busy)

            Button {
                Task { await edge.approveTunnel(request, keepScreenAwake: keepScreenAwake) }
            } label: {
                HStack(spacing: 6) {
                    if busy { ProgressView().controlSize(.small) }
                    Text("Allow")
                        .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 14, weight: .semibold, design: .monospaced))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(look.isClassic ? Theme.signal : Theme.ink)
            .disabled(allowDisabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func detailRow(_ title: String, value: String, mono: Bool, tone: Color = Theme.secondaryInk) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Theme.inkDim)
            Spacer(minLength: 8)
            Text(value)
                .font(mono ? .system(size: 12.5, design: .monospaced) : .subheadline)
                .foregroundStyle(tone)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }

    private func formatDuration(_ sec: Int) -> String {
        let m = sec / 60
        let s = sec % 60
        if m > 0 && s == 0 { return "\(m)m (\(sec)s)" }
        if m > 0 { return "\(m)m \(s)s" }
        return "\(sec)s"
    }
}
