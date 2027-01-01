import AgentSwitchKit
import SwiftUI

/// Explicit foreground confirmation sheet for Edge v1b reverse jump-host TCP tunnels (Rev 5 §1.1, `#8076`).
///
/// - Default OFF / never auto-accepted.
/// - Places egress scope, data-cost warning, duration, and stop instructions above requester details so long custom
///   requester names and large Dynamic Type never obscure scope or potential carrier charges (`#8081 ②`).
/// - Distinguishes confirmed cellular vs unconfirmed non-Wi-Fi paths (`#8081 ②`).
/// - Per-request toggles (`keepScreenAwake`, `allowPublicForThisTunnel`) ALWAYS default to `false` and reset on
///   `tunnelId`, master switch, or `publicEgressEpoch` changes (`#8016 ①`, `#8081 ①`).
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
    /// Per-request opt-in public egress on Wi-Fi — ALWAYS defaults to `false`, cleared whenever `tunnelId` or `publicEgressEpoch` changes (#8076, #8081 ①).
    @State private var allowPublicForThisTunnel = false
    /// Captures `publicEgressEpoch` when user opts into public egress so a master-switch OFF->ON cycle invalidates delayed taps (#8081 ①).
    @State private var publicOptInEpoch: Int?

    private var edge: EdgeCoordinator { model.edge }
    private var busy: Bool { edge.busyTunnelId == request.tunnelId }
    private var pendingMode: EdgeTunnelEgressMode { edge.pendingTunnelEgressMode(for: request.tunnelId) }
    private var pendingLanKind: EdgeTunnelLanKind { edge.pendingTunnelLanKind(for: request.tunnelId) }
    private var isHotspotLan: Bool { !isPublicOnlyRequest && pendingLanKind == .hotspot }
    private var isPublicOnlyRequest: Bool { pendingMode == .publicOnly }
    private var allowedSubnet: String? { edge.currentAllowedTunnelSubnet }
    private var vpnLockdown: Bool { edge.pathSnapshot.isVpnLockdown }
    private var vpnOnlyUpstream: Bool { edge.pathSnapshot.isVpnOnlyUpstream }
    private var hasVerifiedNonVpnUpstream: Bool { edge.pathSnapshot.hasVerifiedNonVpnUpstream }
    private var canOptIntoPublicOnLan: Bool {
        !isPublicOnlyRequest && edge.allowPublicTunnelEgress && !vpnOnlyUpstream && hasVerifiedNonVpnUpstream
    }
    private var publicOnlyBlockedByVpnUpstream: Bool { isPublicOnlyRequest && vpnOnlyUpstream }
    private var publicOnlyMissingUpstream: Bool { isPublicOnlyRequest && !vpnOnlyUpstream && !hasVerifiedNonVpnUpstream }
    private var needsLocalNetAuth: Bool { !isPublicOnlyRequest && edge.localNetwork.state == .undetermined }
    private var localNetDenied: Bool { !isPublicOnlyRequest && edge.localNetwork.state == .denied }
    private var wifiUnavailable: Bool { !isPublicOnlyRequest && (allowedSubnet == nil || vpnLockdown) }
    private var publicEgressDisabledForPublicOnly: Bool { isPublicOnlyRequest && !edge.allowPublicTunnelEgress }
    private var publicOnlyHasInvalidDns: Bool {
        isPublicOnlyRequest && !(request.dnsServer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
    private var missingNetworkEpoch: Bool { edge.pathSnapshot.networkEpoch == nil }
    private var isExpired: Bool { Int64(Date().timeIntervalSince1970 * 1000) >= request.expiresAt }
    private var invalidDuration: Bool { !request.hasValidDurations }

    private var effectiveMode: EdgeTunnelEgressMode {
        if isPublicOnlyRequest { return .publicOnly }
        if canOptIntoPublicOnLan && allowPublicForThisTunnel { return .lanAndPublic }
        return .lanOnly
    }

    private var allowDisabled: Bool {
        busy || lock.locked || !edge.currentGate.canAcceptNewJob
            || edge.snapshot.disabledByMac
            || edge.snapshot.pairingEpoch != request.pairingEpoch
            || vpnLockdown || publicOnlyBlockedByVpnUpstream || publicOnlyMissingUpstream || missingNetworkEpoch
            || localNetDenied || wifiUnavailable
            || publicEgressDisabledForPublicOnly || publicOnlyHasInvalidDns
            || isExpired || invalidDuration
    }

    private var hasGuardNotice: Bool {
        needsLocalNetAuth || localNetDenied || wifiUnavailable || vpnLockdown
            || publicOnlyBlockedByVpnUpstream || publicOnlyMissingUpstream
            || publicEgressDisabledForPublicOnly || publicOnlyHasInvalidDns
            || missingNetworkEpoch || isExpired || invalidDuration
    }

    var body: some View {
        let _ = paletteSignature
        NavigationStack {
            LookForm {
                warningSection
                scopeSection
                requesterSection
                if hasGuardNotice {
                    guardsSection
                }
                if let err = edge.tunnelError(for: request.tunnelId) {
                    Section {
                        Text(err)
                            .font(.footnote)
                            .foregroundStyle(Theme.failed)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                actionBar
            }
            .onAppear {
                resetPerRequestToggles()
            }
            .onChange(of: request.tunnelId) { _, _ in
                resetPerRequestToggles()
            }
            .onChange(of: edge.allowPublicTunnelEgress) { _, _ in
                allowPublicForThisTunnel = false
                publicOptInEpoch = nil
            }
            .onChange(of: edge.tunnelSnapshot.publicEgressEpoch) { _, _ in
                allowPublicForThisTunnel = false
                publicOptInEpoch = nil
            }
            .onChange(of: allowPublicForThisTunnel) { _, checked in
                publicOptInEpoch = checked ? edge.tunnelSnapshot.publicEgressEpoch : nil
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

    private func resetPerRequestToggles() {
        keepScreenAwake = false
        allowPublicForThisTunnel = false
        publicOptInEpoch = nil
    }

    private var warningSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill((effectiveMode.allowsPublic ? Theme.failed : Theme.waiting).opacity(0.95))
                        .frame(width: 8, height: 8)
                    Text("Foreground Confirmation Required · Not Yet Active")
                        .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if isPublicOnlyRequest {
                    Text(edge.isConfirmedCellularPath
                         ? "蜂窝移动网络 · 仅公网出口（可能消耗移动流量）"
                         : "非 Wi-Fi 网络 · 仅公网出口（未确认为 Wi-Fi，若经移动网络可能产生流量费用）")
                        .font(look.isClassic ? .footnote.weight(.semibold) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.failed)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("本次将通过手机当前非 Wi-Fi 网络仅放行公网目标（拦截全部私网 RFC1918/ULA、回环、本机 IP、云元数据与 Fake-IP）。持续最长 \(formatDuration(request.ttlSec))，空闲 \(formatDuration(request.idleTimeoutSec)) 自动断开；锁屏、切网或点停止立即关闭。")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                } else if effectiveMode == .lanAndPublic {
                    Text(isHotspotLan
                         ? "当前授权范围：个人热点局域网段 + 公网出口（公网流量经本机蜂窝发出，可能产生流量费用）"
                         : "当前授权范围：Wi-Fi 局域网段 + 公网出口（公网流量经本机发出，可能产生流量费用）")
                        .font(look.isClassic ? .footnote.weight(.semibold) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.waiting)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(isHotspotLan
                         ? "本次允许访问下方个人热点局域网段及公网目标，始终拦截热点本机网关、定向广播、跨网段私网、回环、云元数据与 Fake-IP。持续最长 \(formatDuration(request.ttlSec))，锁屏、切网、退后台、关闭个人热点或点停止立即关闭。"
                         : "本次允许访问下方 Wi-Fi 局域网段及公网目标，始终拦截跨网段私网、回环、本机 IP、云元数据与 Fake-IP。持续最长 \(formatDuration(request.ttlSec))，锁屏、切网或点停止立即关闭。")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(isHotspotLan
                         ? "当前授权范围：仅限下方个人热点局域网段（不含公网出口）。持续最长 \(formatDuration(request.ttlSec))，空闲 \(formatDuration(request.idleTimeoutSec)) 自动断开；锁屏、切网、退后台、关闭个人热点或点停止立即关闭。"
                         : "当前授权范围：仅限下方 Wi-Fi 局域网段（不含公网出口）。持续最长 \(formatDuration(request.ttlSec))，空闲 \(formatDuration(request.idleTimeoutSec)) 自动断开；锁屏、切网、退后台超宽限或点停止立即关闭。")
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var requesterSection: some View {
        Section {
            detailRow("Mac", value: request.requesterName, mono: false, maxLines: 4)
            detailRow("Terminal / Session", value: request.requesterLabel, mono: true, maxLines: 3)
            detailRow("Pairing Epoch", value: request.pairingEpoch, mono: true)
        } header: {
            SectionLabel("Requester")
        }
    }

    private var scopeSection: some View {
        Section {
            detailRow(
                "Egress Scope",
                value: effectiveMode.displayScope(allowedSubnet: isPublicOnlyRequest ? nil : allowedSubnet),
                mono: true,
                tone: effectiveMode.allowsPublic ? Theme.waiting : Theme.ink,
                maxLines: 3
            )
            if !isPublicOnlyRequest {
                detailRow(
                    isHotspotLan ? "Allowed Hotspot Subnet" : "Allowed Wi-Fi Subnet",
                    value: allowedSubnet ?? "Unavailable (Wi-Fi or Hotspot LAN Required)",
                    mono: true,
                    tone: allowedSubnet == nil ? Theme.failed : Theme.ink
                )
            }
            detailRow("Max Duration (TTL)", value: formatDuration(request.ttlSec), mono: true)
            detailRow("Idle Timeout", value: formatDuration(request.idleTimeoutSec), mono: true)
            if !isPublicOnlyRequest, let dns = request.dnsServer, !dns.isEmpty {
                detailRow("LAN DNS Server", value: dns, mono: true)
            }
            detailRow("Network Epoch", value: edge.pathSnapshot.networkEpoch ?? "Unknown", mono: true)
            if canOptIntoPublicOnLan {
                Toggle("本次同时放行公网出口", isOn: $allowPublicForThisTunnel)
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
            }
            Toggle("隧道活跃期间保持亮屏", isOn: $keepScreenAwake)
                .tint(look.isClassic ? Theme.signal : Theme.ink)
        } header: {
            SectionLabel("Tunnel Scope & Limits")
        } footer: {
            Text("默认不阻止息屏，公网/亮屏选项均仅对本次请求生效。未锁屏短暂切后台最多宽限 25 秒，锁屏或 App 上锁立即断开；可随时通过顶部横幅或灵动岛/锁屏实时活动一键停止（将同步撤销全部活跃及建立中隧道）。")
                .fixedSize(horizontal: false, vertical: true)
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
                    .fixedSize(horizontal: false, vertical: true)
            }

            if vpnLockdown {
                Text("VPN lockdown is active; jump tunnels cannot be opened while VPN lockdown blocks direct routes.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            } else if wifiUnavailable {
                Text("An active private Wi-Fi or personal hotspot LAN without VPN lockdown is required to open a LAN jump tunnel.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if publicOnlyBlockedByVpnUpstream {
                Text("当前仅检测到 VPN 独占上游，不可作为公网跳板出口，无法批准此请求。")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            } else if publicOnlyMissingUpstream {
                Text("当前未检测到可用的非 VPN 公网上游，无法批准公网跳板出口请求。")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if publicEgressDisabledForPublicOnly {
                Text("「允许通过蜂窝 / 公网执行探测与跳板隧道」已在设置中关闭，无法批准公网出口请求。")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if publicOnlyHasInvalidDns {
                Text("无局域网公网出口模式不支持自定义私网 DNS 服务器，此请求无法批准。")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if missingNetworkEpoch {
                Text("当前无有效网络路径（Network Epoch 缺失），请检查网络连接后重试。")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isExpired {
                Text("This jump tunnel request has expired and can no longer be approved.")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if invalidDuration {
                Text("Requested tunnel duration is outside allowed limits (TTL 60–900s, idle 30–600s).")
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .fixedSize(horizontal: false, vertical: true)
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
                let optInPublic = canOptIntoPublicOnLan && allowPublicForThisTunnel
                let expectedEpoch = isPublicOnlyRequest ? edge.tunnelSnapshot.publicEgressEpoch : (optInPublic ? publicOptInEpoch : nil)
                Task {
                    await edge.approveTunnel(
                        request,
                        keepScreenAwake: keepScreenAwake,
                        allowPublicEgress: optInPublic,
                        expectedPublicEgressEpoch: expectedEpoch
                    )
                }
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

    private func detailRow(_ title: String, value: String, mono: Bool, tone: Color = Theme.secondaryInk, maxLines: Int = 2) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Theme.inkDim)
            Spacer(minLength: 8)
            Text(value)
                .font(mono ? .system(size: 12.5, design: .monospaced) : .subheadline)
                .foregroundStyle(tone)
                .multilineTextAlignment(.trailing)
                .lineLimit(maxLines)
                .fixedSize(horizontal: false, vertical: true)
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
