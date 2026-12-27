import AgentSwitchKit
import SwiftUI

// MARK: - Status Mark

/// Restrained single-dot status indicator (Classic) or crisp mono glyph (Pixel) matching Mac & `RecordNoteView`.
struct SubagentStatusMark: View {
    let status: SubagentStatus
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    private var classicFill: Color {
        switch status {
        case .running: Theme.busy.opacity(0.80)
        // Neutral muted gray dot matching Mac `Look.faint` so finished sub-agents are never mistaken for running (#5984).
        case .done: Theme.inkDim.opacity(0.75)
        case .error: Theme.failed.opacity(0.75)
        }
    }

    private var pixelInk: Color {
        switch status {
        case .running: Theme.busy.opacity(0.82)
        case .done: Theme.inkDim
        case .error: Theme.failed.opacity(0.82)
        }
    }

    var body: some View {
        let _ = paletteSignature
        if look.isClassic {
            Circle()
                .fill(classicFill)
                .frame(width: 6, height: 6)
        } else {
            Text(status == .running ? "[~]" : status == .done ? "[✓]" : "[!]")
                .mono(10.5, weight: .semibold)
                .foregroundStyle(pixelInk)
        }
    }
}

// MARK: - Timeline Inline Subagent Row

/// Restrained inline sub-agent entry in the main Simple View timeline (`1.5pt` neutral left guide rail,
/// single softened status dot, zero colored pills or boxes; `#5887`).
struct SubagentTimelineRow: View {
    let summary: SubagentSummary
    let onOpen: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        Button(action: onOpen) {
            HStack(alignment: .center, spacing: 8) {
                Rectangle()
                    .fill(Theme.line.opacity(look.isClassic ? 0.9 : 1))
                    .frame(width: 1.5)
                    .padding(.vertical, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: 6) {
                        SubagentStatusMark(status: summary.status)
                        Text(summary.name)
                            .mono(12, weight: .medium)
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        if let meta = compactMeta {
                            Text("·").mono(11).foregroundStyle(Theme.inkDim)
                            Text(meta)
                                .mono(11)
                                .foregroundStyle(Theme.inkDim)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    if let detail = summary.activityLine, !detail.isEmpty, detail != summary.name {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                            .shimmer(summary.isRunning)
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.inkDim)
            }
            .padding(.vertical, 4)
            .padding(.leading, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(summary.name), \(summary.status.label)")
    }

    private var compactMeta: String? {
        var parts: [String] = []
        if summary.status != .running {
            parts.append(summary.status.label)
        }
        if let steps = summary.steps, steps > 0 {
            parts.append(steps == 1 ? "1 step" : "\(steps) steps")
        }
        if let secs = summary.durationSeconds(nowMs: Int64(Date().timeIntervalSince1970 * 1000)), secs > 0 {
            parts.append(RecordDisplay.duration(secs))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Pinned Bottom Running Subagents Strip

/// Pinned directly above the floating composer capsule whenever one or more sub-agents are running
/// so the user's running indicator is never scrolled away (`#5907`, `#5914`, `#5887`).
struct PinnedSubagentsRow: View {
    let banner: SubagentResolver.RunningBanner
    let showsTopHairline: Bool
    let onOpen: () -> Void
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    var body: some View {
        let _ = paletteSignature
        VStack(alignment: .leading, spacing: 0) {
            if showsTopHairline {
                Theme.line.opacity(0.55)
                    .frame(height: 0.5)
                    .padding(.horizontal, Theme.Space.l + 4)
            }
            Button(action: onOpen) {
                HStack(spacing: 6) {
                    SubagentStatusMark(status: .running)
                    Text(banner.title)
                        .mono(12, weight: .semibold)
                        .foregroundStyle(Theme.ink)
                        .fixedSize()
                    if !banner.namesText.isEmpty {
                        Text("·").mono(12).foregroundStyle(Theme.inkDim)
                        Text(banner.namesText)
                            .font(.footnote)
                            .foregroundStyle(Theme.secondaryInk)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    if look.isClassic {
                        HStack(spacing: 2) {
                            Text("View").mono(11, weight: .medium)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Theme.inkDim)
                    } else {
                        Text("[ VIEW ]")
                            .mono(11, weight: .medium)
                            .foregroundStyle(Theme.secondaryInk)
                    }
                }
                .padding(.vertical, 7)
                .padding(.horizontal, Theme.Space.l + 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(banner.title): \(banner.namesText)")
        }
    }
}

// MARK: - Option A Subagent Sheet

/// Option A modal bottom sheet (`#5884`, `#5887`):
/// - Single-row borderless sibling tabs with `1.5pt` active underline + instant `×`/swipe dismiss.
/// - Nested `parentId` breadcrumb trail when drilling into sub-subagents.
/// - Reuses `RecordItemRow` (with sub-agent scoped step expansion & changes) and polls live while running.
struct SubagentSheet: View {
    let harness: String
    let sessionId: String
    let initialSubagentId: String
    let scope: SubagentScope
    let subagentsModel: SessionSubagentsModel
    let liveSubagents: [TerminalSubagent]
    let verbose: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @Environment(\.paletteSignature) private var paletteSignature

    @State private var selectedId: String
    @State private var record = SubagentRecordModel()
    @State private var changesWork: ChangesRequest?
    @State private var atEnd = true

    private struct ChangesRequest: Identifiable {
        let id = UUID()
        let work: String?
    }

    private static let endId = "subagent-end"

    init(harness: String, sessionId: String, initialSubagentId: String, scope: SubagentScope = .all,
         subagentsModel: SessionSubagentsModel, liveSubagents: [TerminalSubagent] = [], verbose: Bool = false) {
        self.harness = harness
        self.sessionId = sessionId
        self.initialSubagentId = initialSubagentId
        self.scope = scope
        self.subagentsModel = subagentsModel
        self.liveSubagents = liveSubagents
        self.verbose = verbose
        _selectedId = State(initialValue: initialSubagentId)
    }

    private var allSubagents: [SubagentSummary] {
        SubagentResolver.merged(
            disk: subagentsModel.subagents,
            live: liveSubagents,
            parentSessionId: sessionId,
            nowMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    private var siblings: [SubagentSummary] {
        SubagentResolver.scopedSiblings(of: selectedId, scope: scope, in: allSubagents, rootSessionId: sessionId)
    }

    private var breadcrumbs: [SubagentSummary] {
        SubagentResolver.breadcrumbs(for: selectedId, in: allSubagents, rootSessionId: sessionId)
    }

    private var activeSummary: SubagentSummary? {
        record.subagent ?? allSubagents.first(where: { $0.id == selectedId })
    }

    private var childSubagents: [SubagentSummary] {
        SubagentResolver.children(of: selectedId, in: allSubagents)
    }

    private var canShowChanges: Bool {
        harness == "claude-code" || harness == "codex"
    }

    private var shouldPoll: Bool {
        activeSummary?.isRunning == true || allSubagents.contains(where: \.isRunning)
    }

    var body: some View {
        let _ = paletteSignature
        VStack(spacing: 0) {
            headerBar
            Theme.line.opacity(0.75).frame(height: 1)
            transcriptScroll
        }
        .background(Theme.base.ignoresSafeArea())
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .sheet(item: $changesWork) { req in
            ChangesSheet(harness: harness, session: sessionId, work: req.work, subagentId: selectedId)
        }
        .task(id: "\(harness)|\(sessionId)|\(selectedId)") {
            let seed = allSubagents.first(where: { $0.id == selectedId })
            record.follow(harness: harness, session: sessionId, subagentId: selectedId, seed: seed)
            await record.refresh(model.api)
            while !Task.isCancelled {
                let interval: Duration = shouldPoll ? .milliseconds(2500) : .seconds(12)
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                if shouldPoll {
                    await subagentsModel.refresh(model.api)
                    await record.refresh(model.api)
                }
            }
        }
    }

    // MARK: - Header (Breadcrumbs + Borderless Sibling Tabs + Subtitle)

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            if breadcrumbs.count > 1 {
                breadcrumbBar
            }
            HStack(alignment: .center, spacing: 4) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(siblings) { sibling in
                            siblingTab(sibling)
                        }
                    }
                    .padding(.leading, Theme.Space.l)
                    .padding(.trailing, 8)
                }
                Button { dismiss() } label: {
                    Group {
                        if look.isClassic {
                            Image(systemName: "xmark")
                                .font(.system(size: 13.5, weight: .semibold))
                        } else {
                            Text("[×]").mono(12, weight: .medium)
                        }
                    }
                    .foregroundStyle(Theme.secondaryInk)
                    .frame(width: 44, height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
                .accessibilityLabel("Close")
            }
            if let subtitle = subtitleLine {
                HStack(spacing: 8) {
                    Text(subtitle)
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if canShowChanges && record.loaded && !record.items.isEmpty {
                        Button { changesWork = ChangesRequest(work: nil) } label: {
                            Text(look.isClassic ? "Changes" : "[ Changes ]")
                                .mono(11, weight: .medium)
                                .foregroundStyle(Theme.secondaryInk)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.top, 2)
                .padding(.bottom, 8)
            }
        }
        .padding(.top, 10)
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, crumb in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.inkDim)
                    }
                    if index < breadcrumbs.count - 1 {
                        Button { selectedId = crumb.id } label: {
                            Text(crumb.name)
                                .mono(11)
                                .foregroundStyle(Theme.secondaryInk)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(crumb.name)
                            .mono(11, weight: .medium)
                            .foregroundStyle(Theme.inkDim)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.bottom, 4)
        }
    }

    private func siblingTab(_ sibling: SubagentSummary) -> some View {
        let active = sibling.id == selectedId
        return Button {
            guard sibling.id != selectedId else { return }
            selectedId = sibling.id
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    SubagentStatusMark(status: sibling.status)
                    Text(sibling.name)
                        .mono(12.5, weight: active ? .semibold : .regular)
                        .foregroundStyle(active ? Theme.ink : Theme.secondaryInk)
                        .lineLimit(1)
                }
                .padding(.vertical, 9)
                Rectangle()
                    .fill(active ? Theme.ink : Color.clear)
                    .frame(height: 1.5)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var subtitleLine: String? {
        guard let info = activeSummary else { return nil }
        var parts: [String] = []
        if !info.type.isEmpty && info.type.lowercased() != info.name.lowercased() {
            parts.append(info.type)
        }
        if let modelName = info.model.map(ModelName.display), !modelName.isEmpty {
            parts.append(modelName)
        }
        parts.append(info.status.label)
        if let steps = info.steps, steps > 0 {
            parts.append(steps == 1 ? "1 step" : "\(steps) steps")
        }
        if let secs = info.durationSeconds(nowMs: Int64(Date().timeIntervalSince1970 * 1000)), secs > 0 {
            parts.append(RecordDisplay.duration(secs))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Body

    private var transcriptScroll: some View {
        ScrollViewReader { scroller in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.l) {
                    if let error = record.error {
                        Text(error).font(.footnote).foregroundStyle(Theme.failed)
                    }
                    if record.more {
                        Button { Task { await record.earlier(model.api) } } label: {
                            HStack(spacing: 6) {
                                if record.loadingEarlier { BrailleSpinner(color: .secondary) }
                                Text("Earlier").mono(13, weight: .medium)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain).foregroundStyle(Theme.signal)
                        .disabled(record.loadingEarlier)
                    }
                    if !record.loaded && record.items.isEmpty {
                        BrailleSpinner(color: .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, Theme.Space.xl)
                    } else if record.notFound && record.items.isEmpty {
                        Text("Update Mac to v1.6.0+ to inspect subagent details")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkDim)
                            .padding(.top, Theme.Space.m)
                    } else if record.items.isEmpty && activeSummary?.isRunning != true {
                        Text("还没有记录。")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkDim)
                            .padding(.top, Theme.Space.m)
                    }
                    ForEach(Array(record.items.enumerated()), id: \.element.id) { index, item in
                        if index == 0 && item.kind == .user {
                            taskPromptBlock(item.text)
                        } else {
                            RecordItemRow(
                                item: item,
                                verbose: verbose,
                                running: activeSummary?.isRunning == true && item.id == record.items.last?.id && item.kind == .work,
                                changes: canShowChanges ? { changesWork = ChangesRequest(work: item.id) } : nil,
                                pictures: RecordPictureSource(harness: harness, session: sessionId, subagentId: selectedId),
                                subagents: allSubagents,
                                onOpenSubagent: { nestedId, _ in selectedId = nestedId }
                            )
                        }
                    }
                    if !childSubagents.isEmpty && !record.items.contains(where: { $0.steps.contains { $0.kind == .agent } }) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Subagents").mono(11, weight: .medium).foregroundStyle(Theme.inkDim)
                            ForEach(childSubagents) { child in
                                SubagentTimelineRow(summary: child) { selectedId = child.id }
                            }
                        }
                    }
                    if let info = activeSummary, info.isRunning {
                        liveRunningFooter(info)
                    }
                    Color.clear.frame(height: 1).id(Self.endId)
                        .onAppear { atEnd = true }
                        .onDisappear { atEnd = false }
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.m)
            }
            .onChange(of: record.items.last?.id) {
                if atEnd { withAnimation(.snappy(duration: 0.2)) { scroller.scrollTo(Self.endId, anchor: .bottom) } }
            }
            .overlay(alignment: .bottom) {
                if !atEnd && record.loaded && !record.items.isEmpty {
                    LatestButton(unseen: false) {
                        withAnimation(.snappy(duration: 0.2)) { scroller.scrollTo(Self.endId, anchor: .bottom) }
                    }
                }
            }
        }
    }

    /// Restrained `1.5pt` neutral left-rail prompt block for the sub-agent's assigned task.
    private func taskPromptBlock(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(Theme.line)
                .frame(width: 1.5)
            VStack(alignment: .leading, spacing: 4) {
                Text("Task")
                    .mono(11, weight: .medium)
                    .foregroundStyle(Theme.inkDim)
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    /// Live running status line at the bottom of the sub-agent's transcript.
    private func liveRunningFooter(_ info: SubagentSummary) -> some View {
        HStack(spacing: 7) {
            SubagentStatusMark(status: .running)
            Text(info.activityLine ?? "Working…")
                .mono(12)
                .foregroundStyle(Theme.secondaryInk)
                .lineLimit(1)
                .shimmer()
            Spacer(minLength: 4)
            if info.startedAt > 0 {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let secs = info.durationSeconds(nowMs: Int64(context.date.timeIntervalSince1970 * 1000)) ?? 0
                    Text(RecordDisplay.duration(secs))
                        .mono(11)
                        .foregroundStyle(Theme.inkDim)
                        .monospacedDigit()
                }
            }
        }
        .padding(.top, 2)
    }
}
