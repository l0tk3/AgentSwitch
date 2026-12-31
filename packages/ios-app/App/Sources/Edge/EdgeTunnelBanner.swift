import AgentSwitchKit
import SwiftUI

/// Persistent active-tunnel status bar with an immediate one-tap **Stop** kill-switch (Rev 5 §1.1, #8047 ②).
/// Tapping Stop immediately invokes unified `stopAllTunnels()` (closing all active & establishing tunnels, matching
/// the Lock Screen / Dynamic Island kill-switch) and never auto-reopens them.
struct EdgeTunnelBanner: View {
    let tunnels: [EdgeTunnelSummary]
    let onStopAll: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        if let primary = tunnels.first {
            HStack(spacing: 10) {
                Circle()
                    .fill(Theme.done)
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tunnels.count > 1
                         ? "Jump Tunnels Active (\(tunnels.count))"
                         : "Jump Tunnel · \(primary.egressMode.displayScope(allowedSubnet: primary.allowedSubnet))")
                        .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text("\(primary.requesterName) · \(primary.activeStreams) stream\(primary.activeStreams == 1 ? "" : "s")")
                        .font(.caption2)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button(role: .destructive) {
                    onStopAll()
                } label: {
                    Text(tunnels.count > 1 ? "全部停止" : "停止")
                        .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.failed)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)
            .overlay(alignment: .bottom) {
                Divider()
            }
        }
    }
}

/// Out-of-sheet dismissible notice banner for tunnel authorization rejections (e.g. `public_only` HTTP 400 or
/// older Mac Daemon missing `egressMode`) that outlives approval-sheet dismissal (`#8084`, `#8093`, `#8104`).
struct EdgeTunnelNoticeBanner: View {
    let message: String
    let onDismiss: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(Theme.failed)
                .frame(width: 8, height: 8)
                .padding(.top, 4)
            Text(message)
                .font(look.isClassic ? .caption : .system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button {
                onDismiss()
            } label: {
                Text("知道了")
                    .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(look.isClassic ? Theme.signal : Theme.ink)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }
}
