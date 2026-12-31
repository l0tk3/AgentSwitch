import AgentSwitchKit
import SwiftUI

/// Persistent active-tunnel status bar with an immediate one-tap **Stop** kill-switch (Rev 5 §1.1).
/// Tapping Stop immediately closes the tunnel and never auto-reopens it.
struct EdgeTunnelBanner: View {
    let tunnels: [EdgeTunnelSummary]
    let onStop: (String) -> Void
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
                         ? "LAN Jump Tunnels Active (\(tunnels.count))"
                         : "LAN Jump Tunnel · \(primary.allowedSubnet)")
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
                    for t in tunnels {
                        onStop(t.tunnelId)
                    }
                } label: {
                    Text(tunnels.count > 1 ? "Stop All" : "Stop")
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
