import AgentSwitchKit
import SwiftUI

/// Plan A floating Edge Tools activity capsule (`#8337`, `#8342`).
///
/// - Renders as a non-layout-shifting `.overlay` that avoids `EdgeTunnelBanner` / safe area.
/// - Classic look: frosted capsule with tinted status ring, soft floating shadow, and thin running shimmer bar.
/// - Pixel look: sharp `0pt` square box with `1pt` `Theme.ink` border and `DitherShadow` matching `BannerStrip`.
/// - Zero custom `Binding(get:set:)` and zero `TimelineView`; elapsed ticker runs ONLY while `.running` and visible.
struct EdgeJobFeedbackPill: View {
    let state: EdgeJobFeedbackPillState
    let onTap: () -> Void
    let onDismiss: () -> Void

    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.paletteSignature) private var paletteSignature

    @State private var pulseExpanded = false
    @State private var shimmerPhase: CGFloat = -1.0
    @State private var elapsedTenths: Int = 0

    private var dark: Bool { scheme == .dark }

    private static var isDemoSnapshot: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "uiDemo")
        #else
        return false
        #endif
    }

    var body: some View {
        let _ = paletteSignature
        Button(action: onTap) {
            pillSurface
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420)
        .gesture(
            DragGesture(minimumDistance: 12)
                .onEnded { value in
                    if value.translation.height < -20 {
                        onDismiss()
                    }
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("轻点打开 Edge Tools 设置，向上轻扫可关闭")
        .task(id: runningTaskKey) {
            guard state.kind == .running else {
                elapsedTenths = 0
                pulseExpanded = false
                shimmerPhase = -1.0
                return
            }
            updateElapsed()
            if !reduceMotion && !Self.isDemoSnapshot {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    pulseExpanded = true
                }
                withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                    shimmerPhase = 1.0
                }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled else { break }
                    updateElapsed()
                }
            }
        }
    }

    private var runningTaskKey: String {
        "\(state.kind)|\(state.startedAtMs)|\(reduceMotion)"
    }

    private func updateElapsed() {
        let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1_000.0)
        let deltaMs = max(0, nowMs - state.startedAtMs)
        elapsedTenths = Int(min(deltaMs, 3_600_000) / 100)
    }

    @ViewBuilder
    private var pillSurface: some View {
        if look.isClassic {
            classicCapsule
        } else {
            pixelBox
        }
    }

    private var accentColor: Color {
        switch state.kind {
        case .running: Theme.busy
        case .done: Theme.done
        case .blocked, .failed: Theme.failed
        }
    }

    private var classicCapsule: some View {
        HStack(spacing: 8) {
            classicLeadingIcon
            contentLine
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .background {
            Capsule()
                .fill(.regularMaterial)
                .overlay {
                    Capsule()
                        .fill(Theme.panel.opacity(dark ? 0.62 : 0.72))
                }
        }
        .overlay(alignment: .bottom) {
            if state.kind == .running {
                runningHairline
                    .padding(.horizontal, 18)
                    .padding(.bottom, 1)
            }
        }
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .strokeBorder(accentColor.opacity(dark ? 0.44 : 0.38), lineWidth: 0.8)
        }
        .shadow(
            color: Color.black.opacity(dark ? 0.48 : 0.14),
            radius: dark ? 14 : 10,
            x: 0,
            y: dark ? 6 : 4
        )
    }

    private var pixelBox: some View {
        HStack(spacing: 8) {
            Rectangle()
                .fill(accentColor)
                .frame(width: 7, height: 7)
                .opacity(state.kind == .running && pulseExpanded && !reduceMotion ? 0.45 : 1.0)
            contentLine
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .background(Theme.panel)
        .overlay(alignment: .bottom) {
            if state.kind == .running {
                runningHairline
            }
        }
        .overlay {
            Rectangle()
                .strokeBorder(Theme.ink, lineWidth: 1)
        }
        .background {
            DitherShadow().offset(x: 3, y: 3)
        }
    }

    @ViewBuilder
    private var classicLeadingIcon: some View {
        switch state.kind {
        case .running:
            ZStack {
                Circle()
                    .fill(accentColor.opacity(0.28))
                    .frame(width: 14, height: 14)
                    .scaleEffect(pulseExpanded && !reduceMotion ? 1.25 : 0.85)
                Circle()
                    .fill(accentColor)
                    .frame(width: 7.5, height: 7.5)
            }
            .frame(width: 16, height: 16)

        case .done:
            ZStack {
                Circle()
                    .fill(Theme.done)
                    .frame(width: 16, height: 16)
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
            }

        case .blocked, .failed:
            ZStack {
                Circle()
                    .fill(Theme.failed)
                    .frame(width: 16, height: 16)
                Image(systemName: "exclamationmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
    }

    private var contentLine: some View {
        HStack(spacing: 6) {
            switch state.kind {
            case .running:
                Text(state.nodeName)
                    .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                separatorDot
                Text(state.capabilityLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.busy)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                if state.batchCount > 1 {
                    countBadge
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                Text(runningElapsedText)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)

            case .done:
                Text(state.nodeName)
                    .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                separatorDot
                Text(state.capabilityLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                if state.batchCount > 1 {
                    countBadge
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                if let ms = state.durationMs {
                    Text(EdgeJobFeedbackPillState.formatDuration(ms: ms))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Theme.done)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                chevronCue
                    .fixedSize(horizontal: true, vertical: false)

            case .blocked, .failed:
                Text(state.kind == .blocked ? "已拦截" : "调用失败")
                    .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.failed)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                separatorDot
                Text(state.capabilityLabel)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                if state.batchCount > 1 {
                    countBadge
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                if let tag = state.reasonTag {
                    Text(tag)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.failed)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }
                chevronCue
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var separatorDot: some View {
        Text(look.isClassic ? "·" : "/")
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(Theme.inkDim)
    }

    @ViewBuilder
    private var countBadge: some View {
        let label = "×\(state.batchCount)"
        if look.isClassic {
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(accentColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(accentColor.opacity(dark ? 0.22 : 0.14), in: Capsule())
        } else {
            Text(label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(dark ? Color.black : Color.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(accentColor)
        }
    }

    private var chevronCue: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(Theme.inkDim)
    }

    private var runningElapsedText: String {
        if let demoMs = state.durationMs, Self.isDemoSnapshot {
            return EdgeJobFeedbackPillState.formatDuration(ms: demoMs)
        }
        if reduceMotion {
            return "执行中"
        }
        let whole = elapsedTenths / 10
        let frac = elapsedTenths % 10
        return "\(whole).\(frac)s"
    }

    private var runningHairline: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(accentColor.opacity(0.16))
                if reduceMotion || Self.isDemoSnapshot {
                    Rectangle()
                        .fill(accentColor.opacity(0.75))
                        .frame(width: w * 0.56)
                } else {
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [accentColor.opacity(0), accentColor, accentColor.opacity(0)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(36, w * 0.42))
                        .offset(x: shimmerPhase * w)
                }
            }
        }
        .frame(height: 2)
        .allowsHitTesting(false)
    }

    private var accessibilitySummary: String {
        let countPart = state.batchCount > 1 ? "，共 \(state.batchCount) 项" : ""
        switch state.kind {
        case .running:
            return "\(state.nodeName) 正在调用 Edge 工具 \(state.capabilityLabel)\(countPart)"
        case .done:
            let dur = state.durationMs.map { "，耗时 \(EdgeJobFeedbackPillState.formatDuration(ms: $0))" } ?? ""
            return "\(state.nodeName) 已完成 Edge 工具 \(state.capabilityLabel)\(countPart)\(dur)"
        case .blocked:
            let reason = state.reasonTag.map { "，原因 \($0)" } ?? ""
            return "Edge 工具 \(state.capabilityLabel) 已被拦截\(countPart)\(reason)"
        case .failed:
            let reason = state.reasonTag.map { "，原因 \($0)" } ?? ""
            return "Edge 工具 \(state.capabilityLabel) 执行失败\(countPart)\(reason)"
        }
    }
}
