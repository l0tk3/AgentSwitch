import AgentSwitchKit
import SwiftUI

/// Subtle full-screen tap-to-collapse backdrop mounted ONLY while the Plan A Edge card is expanded (`#8474`).
struct EdgeJobFeedbackBackdrop: View {
    let onTap: () -> Void

    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }

    var body: some View {
        let opacity: Double = look.isClassic ? (dark ? 0.26 : 0.09) : (dark ? 0.36 : 0.14)
        Color.black.opacity(opacity)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("收起 Edge 调用卡片")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
    }
}

/// Plan A floating Edge Tools activity capsule & in-place expanded compact card (`#8337`, `#8342`, `#8474`).
///
/// - Renders as a non-layout-shifting `.overlay` that avoids `EdgeTunnelBanner` / safe area.
/// - Tapping the collapsed pill expands a compact in-place card (pausing auto-dismiss) displaying strictly redacted
///   brief command summaries for the current burst without interrupting Simple Mode or Chat Rooms.
/// - Classic look: frosted capsule / rounded card with tinted border, soft floating shadow, and thin running shimmer bar.
/// - Pixel look: sharp `0pt` square box with `1pt` `Theme.ink` border and `DitherShadow` matching `BannerStrip`.
/// - Zero custom `Binding(get:set:)` and zero `TimelineView`; elapsed ticker runs ONLY while `.running` and visible.
struct EdgeJobFeedbackPill: View {
    let state: EdgeJobFeedbackPillState
    let onToggleExpand: () -> Void
    let onOpenAllRecords: () -> Void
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
        Group {
            if state.isExpanded {
                expandedCard
            } else {
                collapsedPill
            }
        }
        .frame(maxWidth: 420)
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

    private var collapsedPill: some View {
        Button(action: onToggleExpand) {
            pillSurface
        }
        .buttonStyle(.plain)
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
        .accessibilityHint("轻点展开简略调用命令，向上轻扫可关闭")
    }

    private var expandedCard: some View {
        Group {
            if look.isClassic {
                expandedCardContent
                    .background {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(.regularMaterial)
                            .overlay {
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .fill(Theme.panel.opacity(dark ? 0.72 : 0.84))
                            }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(accentColor.opacity(dark ? 0.44 : 0.34), lineWidth: 0.8)
                    }
                    .shadow(
                        color: Color.black.opacity(dark ? 0.52 : 0.18),
                        radius: dark ? 18 : 14,
                        x: 0,
                        y: dark ? 8 : 6
                    )
            } else {
                expandedCardContent
                    .background(Theme.panel)
                    .overlay {
                        Rectangle()
                            .strokeBorder(Theme.ink, lineWidth: 1)
                    }
                    .background {
                        DitherShadow().offset(x: 4, y: 4)
                    }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var swipeUpToDismissGesture: some Gesture {
        DragGesture(minimumDistance: 16)
            .onEnded { value in
                if value.translation.height < -24 && abs(value.translation.height) > abs(value.translation.width) {
                    onDismiss()
                }
            }
    }

    private var expandedCardContent: some View {
        let rows = displayItems
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggleExpand) {
                HStack(spacing: 8) {
                    if look.isClassic {
                        classicLeadingIcon
                    } else {
                        Rectangle()
                            .fill(accentColor)
                            .frame(width: 7, height: 7)
                            .opacity(state.kind == .running && pulseExpanded && !reduceMotion ? 0.45 : 1.0)
                    }
                    Text(expandedHeaderTitle)
                        .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(state.kind == .blocked || state.kind == .failed ? Theme.failed : Theme.ink)
                        .lineLimit(1)
                    if state.batchCount > 1 {
                        countBadge
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                    Spacer(minLength: 6)
                    if let headerMetric = expandedHeaderMetric {
                        Text(headerMetric)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(expandedHeaderMetricColor)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                    }
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.inkDim)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, look.isClassic ? 14 : 12)
                .padding(.vertical, look.isClassic ? 11 : 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(accessibilitySummary)，已展开")
            .accessibilityHint("轻点收起卡片，向上轻扫可关闭")
            .simultaneousGesture(swipeUpToDismissGesture)

            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Theme.line.opacity(dark ? 0.55 : 0.45))
                    .frame(height: 0.75)
                if state.kind == .running {
                    runningHairline
                }
            }

            if rows.count > 5 {
                // Keep 6+ row ScrollView free of swipe-up dismiss gesture so vertical scrolling never conflicts (#8508).
                ScrollView(.vertical, showsIndicators: true) {
                    expandedItemRowsStack(rows)
                }
                .frame(maxHeight: 224)
            } else {
                expandedItemRowsStack(rows)
                    .simultaneousGesture(swipeUpToDismissGesture)
            }

            Rectangle()
                .fill(Theme.line.opacity(dark ? 0.55 : 0.45))
                .frame(height: 0.75)

            HStack(spacing: 8) {
                Text(expandedFooterHint(shownCount: rows.count))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.inkDim)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: onOpenAllRecords) {
                    if look.isClassic {
                        HStack(spacing: 3) {
                            Text("全部记录")
                                .font(.system(size: 12, weight: .semibold))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                        }
                        .foregroundStyle(Theme.signal)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    } else {
                        Text("[ 全部记录 › ]")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.ink)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("查看全部 Edge 调用记录")
            }
            .padding(.horizontal, look.isClassic ? 14 : 12)
            .padding(.vertical, look.isClassic ? 8 : 7)
            .contentShape(Rectangle())
            .simultaneousGesture(swipeUpToDismissGesture)
        }
    }

    private func expandedItemRowsStack(_ rows: [EdgeJobFeedbackItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 {
                    Rectangle()
                        .fill(Theme.line.opacity(dark ? 0.35 : 0.3))
                        .frame(height: 0.5)
                        .padding(.leading, look.isClassic ? 30 : 26)
                }
                expandedItemRow(item)
            }
        }
    }

    private func expandedItemRow(_ item: EdgeJobFeedbackItem) -> some View {
        let color = itemStatusColor(item.status)
        return HStack(alignment: .center, spacing: 8) {
            if look.isClassic {
                ZStack {
                    if item.status == .running {
                        Circle()
                            .fill(color.opacity(0.24))
                            .frame(width: 11, height: 11)
                    }
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                }
                .frame(width: 11, height: 11)
            } else {
                Rectangle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
                    .frame(width: 10, height: 10)
            }

            Text(item.commandSummary)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(item.status == .blocked || item.status == .failed ? Theme.failed : Theme.ink)
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Text(itemMetricText(item))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .padding(.horizontal, look.isClassic ? 14 : 12)
        .padding(.vertical, look.isClassic ? 8.5 : 7.5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.commandSummary)，\(itemMetricText(item))")
    }

    private var displayItems: [EdgeJobFeedbackItem] {
        if !state.items.isEmpty {
            return state.items
        }
        let fallbackStatus: EdgeJobFeedbackItem.Status = switch state.kind {
        case .running: .running
        case .done: .succeeded
        case .blocked: .blocked
        case .failed: .failed
        }
        return [
            EdgeJobFeedbackItem(
                id: 0,
                capabilityId: state.capabilityId,
                capabilityLabel: state.capabilityLabel,
                commandSummary: state.commandSummary,
                status: fallbackStatus,
                durationMs: state.durationMs,
                reasonTag: state.reasonTag
            ),
        ]
    }

    private var expandedHeaderTitle: String {
        switch state.kind {
        case .running:
            return "\(state.nodeName) · 执行中"
        case .done:
            return "\(state.nodeName) · Edge 调用"
        case .blocked:
            return "已拦截 · \(state.nodeName)"
        case .failed:
            return "调用失败 · \(state.nodeName)"
        }
    }

    private var expandedHeaderMetric: String? {
        switch state.kind {
        case .running:
            return runningElapsedText
        case .done:
            return state.durationMs.map { EdgeJobFeedbackPillState.formatDuration(ms: $0) }
        case .blocked, .failed:
            return state.reasonTag
        }
    }

    private var expandedHeaderMetricColor: Color {
        switch state.kind {
        case .running: Theme.secondaryInk
        case .done: Theme.done
        case .blocked, .failed: Theme.failed
        }
    }

    private func expandedFooterHint(shownCount: Int) -> String {
        if state.batchCount > shownCount {
            return "最近 \(shownCount)/\(state.batchCount) 项 · 仅内存"
        }
        return "仅内存脱敏 · 上滑关闭"
    }

    private func itemStatusColor(_ status: EdgeJobFeedbackItem.Status) -> Color {
        switch status {
        case .running: Theme.busy
        case .succeeded: Theme.done
        case .blocked, .failed: Theme.failed
        case .canceled: Theme.inkDim
        }
    }

    private func itemMetricText(_ item: EdgeJobFeedbackItem) -> String {
        switch item.status {
        case .running:
            return "执行中"
        case .succeeded:
            return item.durationMs.map { EdgeJobFeedbackPillState.formatDuration(ms: $0) } ?? "已完成"
        case .blocked:
            return item.reasonTag ?? "已拦截"
        case .failed:
            return item.reasonTag ?? "失败"
        case .canceled:
            return "已取消"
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
                expandCue
                    .fixedSize(horizontal: true, vertical: false)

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
                expandCue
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
                expandCue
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

    private var expandCue: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 9, weight: .semibold))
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
            return "\(state.nodeName) 正在调用 Edge 工具 \(state.commandSummary)\(countPart)"
        case .done:
            let dur = state.durationMs.map { "，耗时 \(EdgeJobFeedbackPillState.formatDuration(ms: $0))" } ?? ""
            return "\(state.nodeName) 已完成 Edge 工具 \(state.commandSummary)\(countPart)\(dur)"
        case .blocked:
            let reason = state.reasonTag.map { "，原因 \($0)" } ?? ""
            return "Edge 工具 \(state.commandSummary) 已被拦截\(countPart)\(reason)"
        case .failed:
            let reason = state.reasonTag.map { "，原因 \($0)" } ?? ""
            return "Edge 工具 \(state.commandSummary) 执行失败\(countPart)\(reason)"
        }
    }
}
