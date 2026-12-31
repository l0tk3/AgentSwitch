import ActivityKit
import AgentSwitchLive
import SwiftUI
import WidgetKit

/// Dedicated privacy-minimized Live Activity & Dynamic Island for active Edge v1b reverse jump tunnels (#8010 §2.3, #8016 ②).
/// Shows ONLY tunnel count, live countdown, grace status, and one-tap Stop/Stop All — ZERO Mac names, subnets, or secrets.
struct EdgeTunnelLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: EdgeTunnelActivityAttributes.self) { context in
            EdgeTunnelLockScreenCard(state: context.state)
                .activityBackgroundTint(Color(white: 0.08))
                .activitySystemActionForegroundColor(.white)
                .widgetURL(EdgeTunnelLink.focusURL)
        } dynamicIsland: { context in
            let state = context.state
            let accent: Color = state.inBackgroundGrace ? .orange : .green
            let activeTimerDate = (state.inBackgroundGrace ? state.graceEndsAt : nil) ?? state.expiresAt
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(accent)
                            .frame(width: 8, height: 8)
                        Text(state.titleText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(activeTimerDate, style: .timer)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(accent)
                        .multilineTextAlignment(.trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack(spacing: 10) {
                        Text(state.inBackgroundGrace ? "后台宽限 · 切回保持" : "仅内存运行 · 锁屏立即断开")
                            .font(.caption2)
                            .foregroundStyle(state.inBackgroundGrace ? .orange : .white.opacity(0.75))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Link(destination: EdgeTunnelLink.stopURL) {
                            Text(state.stopLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.red, in: Capsule())
                        }
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: "network")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(accent)
            } compactTrailing: {
                Text(activeTimerDate, style: .timer)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(accent)
                    .frame(maxWidth: 44)
            } minimal: {
                Image(systemName: "network")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(accent)
            }
            .widgetURL(EdgeTunnelLink.focusURL)
            .keylineTint(accent)
        }
    }
}

private struct EdgeTunnelLockScreenCard: View {
    let state: EdgeTunnelLiveState

    private var accent: Color { state.inBackgroundGrace ? .orange : .green }
    private var timerDate: Date { (state.inBackgroundGrace ? state.graceEndsAt : nil) ?? state.expiresAt }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(accent)
                        .frame(width: 8, height: 8)
                    Text(state.titleText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(state.inBackgroundGrace ? "后台宽限" : "剩余")
                        .font(.caption)
                        .foregroundStyle(state.inBackgroundGrace ? .orange : .white.opacity(0.75))
                    Text(timerDate, style: .timer)
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(accent)
                }
            }
            Spacer(minLength: 8)
            Link(destination: EdgeTunnelLink.stopURL) {
                Text(state.stopLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.red, in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
