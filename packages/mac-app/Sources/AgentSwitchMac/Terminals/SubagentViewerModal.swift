import AgentSwitchMacCore
import AppKit
import SwiftUI

// Subagent drill-down entries & Option A centered modal viewer (`#5887`).
// Strictly restrained visual language: 1.5pt neutral left rails, single status dots,
// borderless underlined sibling tabs, zero colored pill boxes, Classic & Pixel dual-theme.

// MARK: - Status Indicator

struct SubagentStatusDot: View {
    let status: SubagentStatus
    @Environment(\.interfaceLook) private var look

    private var color: Color {
        switch status {
        case .running: Color.signal.opacity(0.85)
        case .done: Look.faint
        case .error: Color.failed.opacity(0.75)
        }
    }

    var body: some View {
        if look.isClassic {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
        } else {
            Rectangle()
                .fill(color)
                .frame(width: 5, height: 5)
        }
    }
}

// MARK: - Timeline Inline Entry Row

/// Restrained inline subagent row rendered in a work run (both collapsed & expanded) and for nested child subagents.
/// Uses a 1.5pt neutral left rail + single status dot + neutral typography + right-aligned meta & chevron.
struct SubagentInlineRow: View {
    let title: String
    let role: String?
    let status: SubagentStatus
    let preview: String?
    let meta: String?
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    init(summary: SubagentSummary, fallbackNote: String? = nil, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000), action: @escaping () -> Void) {
        self.title = summary.displayName
        let note = fallbackNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let note, !note.isEmpty, note.caseInsensitiveCompare(summary.displayName) != .orderedSame {
            self.role = note
        } else {
            self.role = summary.roleLabel
        }
        self.status = summary.status
        self.preview = summary.previewLine
        self.meta = Self.formatMeta(steps: summary.steps, seconds: summary.durationSeconds(nowMs: nowMs))
        self.action = action
    }

    init(step: RecordStep, action: @escaping () -> Void) {
        let primary = step.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let secondary = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = (primary?.isEmpty == false ? primary : nil) ?? (secondary.isEmpty ? "Subagent" : secondary)
        self.role = nil
        self.status = step.failed ? .error : .done
        self.preview = (primary?.isEmpty == false && !secondary.isEmpty && primary != secondary) ? secondary : nil
        self.meta = nil
        self.action = action
    }

    private static func formatMeta(steps: Int?, seconds: Int?) -> String? {
        var parts: [String] = []
        if let steps, steps > 0 {
            parts.append(steps == 1 ? "1 step" : "\(steps) steps")
        }
        if let seconds, seconds > 0 {
            parts.append(RecordDisplay.duration(seconds))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Rectangle()
                    .fill(hovering ? Look.ink2.opacity(0.6) : Look.line)
                    .frame(width: 1.5)
                    .padding(.vertical, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 6) {
                        SubagentStatusDot(status: status)
                        Text(title)
                            .font(look.isClassic ? .system(size: 13, weight: .semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Look.ink.opacity(0.92))
                            .lineLimit(1)
                        if let role, !role.isEmpty {
                            Text("·")
                                .font(.system(size: Look.size(12, look)))
                                .foregroundStyle(Look.faint)
                            Text(role)
                                .font(look.isClassic ? .system(size: 12.5) : .system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Look.ink2)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        if let meta, !meta.isEmpty {
                            Text(meta)
                                .mono(Look.size(11, look))
                                .foregroundStyle(Look.faint)
                                .monospacedDigit()
                                .lineLimit(1)
                                .fixedSize()
                        }
                        LookGlyph(glyph: ">", symbol: "chevron.right", size: 9.5)
                            .foregroundStyle(hovering ? Look.ink2 : Look.faint)
                    }
                    if let preview, !preview.isEmpty {
                        Text(preview)
                            .font(look.isClassic ? .system(size: 12) : .system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Look.ink2)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, 4)
            }
            .padding(.trailing, 8)
            .padding(.leading, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                    .fill(hovering ? Look.code.opacity(0.55) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

// MARK: - Pinned Running Bar (Above Composer)

/// Single-line pinned status bar fixed right above the floating composer whenever >= 1 subagent is running.
/// Lives outside the ScrollView so incoming main-agent output never scrolls it out of sight.
struct SubagentRunningBar: View {
    let subagents: [SubagentSummary]
    let onOpen: (String) -> Void
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    private var countLabel: String {
        subagents.count == 1 ? "1 subagent running" : "\(subagents.count) subagents running"
    }

    private var namesLabel: String {
        subagents.map(\.displayName).joined(separator: ", ")
    }

    var body: some View {
        if let first = subagents.first {
            Button { onOpen(first.id) } label: {
                HStack(alignment: .center, spacing: 7) {
                    SubagentStatusDot(status: .running)
                    Text(look.isClassic ? countLabel : countLabel.uppercased())
                        .font(look.isClassic ? .system(size: 12.5, weight: .semibold) : .system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Look.ink.opacity(0.9))
                        .lineLimit(1)
                        .fixedSize()
                    if !namesLabel.isEmpty {
                        Text("·")
                            .font(.system(size: Look.size(12, look)))
                            .foregroundStyle(Look.faint)
                        Text(namesLabel)
                            .font(look.isClassic ? .system(size: 12) : .system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Look.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        Text(look.isClassic ? "View" : "[VIEW]")
                            .mono(Look.size(11.5, look), weight: .medium)
                            .foregroundStyle(hovering ? Look.ink : Look.ink2)
                        if look.isClassic {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(hovering ? Look.ink : Look.faint)
                        }
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                        .fill(hovering ? Look.code.opacity(0.55) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }
}

// MARK: - Modal State & Live Polling

@MainActor
@Observable
final class SubagentViewerState {
    private(set) var currentSubId: String = ""
    private(set) var summary: SubagentSummary?
    private(set) var items: [RecordItem] = []
    private(set) var more = false
    private(set) var cursor: Int64 = 0
    private(set) var loading = false
    private(set) var loadingEarlier = false
    private(set) var error: String?

    @ObservationIgnored private var etag: String?
    @ObservationIgnored private var fetchGen = 0
    /// Monotonic timeline generation incremented on full tail replacement, subagent switch, and stop
    /// so stale `loadEarlier()` responses cannot splice removed items back (`#8141`, `#8154`).
    @ObservationIgnored private var pageEpoch = 0
    @ObservationIgnored private var earlierToken = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var earlierTask: Task<Void, Never>?
    @ObservationIgnored var pollInterval: Duration = .milliseconds(1500)

    private func invalidateEarlier() {
        pageEpoch &+= 1
        earlierToken &+= 1
        earlierTask?.cancel()
        earlierTask = nil
        loadingEarlier = false
    }

    /// Switches to `subId`, resetting prior state safely against stale cross-sibling responses,
    /// and starts 304 ETag polling while the subagent is still running.
    func select(
        _ subId: String,
        harness: String,
        sessionId: String,
        client: @escaping () -> DaemonClient,
        stagedRecords: [String: SubagentRecordResponse] = [:],
        fallbackSummary: SubagentSummary? = nil,
        active: Bool = true
    ) {
        pollTask?.cancel()
        pollTask = nil
        invalidateEarlier()
        fetchGen += 1
        let gen = fetchGen

        currentSubId = subId
        etag = nil
        error = nil
        more = false
        cursor = 0

        if let staged = stagedRecords[subId] {
            summary = staged.subagent
            items = staged.items
            more = staged.more
            cursor = staged.cursor
            loading = false
            return
        }

        summary = fallbackSummary
        items = []
        loading = true

        guard active, !sessionId.isEmpty, !harness.isEmpty else {
            loading = false
            return
        }

        let interval = pollInterval
        pollTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.fetchLatest(subId: subId, harness: harness, sessionId: sessionId, gen: gen, client: client)
                guard !Task.isCancelled, gen == self.fetchGen, subId == self.currentSubId else { return }
                let status = self.summary?.status ?? fallbackSummary?.status
                guard status == .running else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// Loads an earlier page before `cursor` for the active subagent.
    func loadEarlier(harness: String, sessionId: String, client: @escaping () -> DaemonClient) {
        guard more, !loadingEarlier, !currentSubId.isEmpty, !sessionId.isEmpty else { return }
        let subId = currentSubId
        let gen = fetchGen
        let epoch = pageEpoch
        let before = cursor
        earlierToken &+= 1
        let token = earlierToken
        loadingEarlier = true
        earlierTask?.cancel()
        earlierTask = Task { [weak self] in
            defer {
                if let self, self.earlierToken == token {
                    self.loadingEarlier = false
                    self.earlierTask = nil
                }
            }
            do {
                guard let answer = try await client().subagentRecord(harness: harness, id: sessionId, subId: subId, limit: 80, before: before, unless: nil) else { return }
                guard let self,
                      !Task.isCancelled,
                      gen == self.fetchGen,
                      epoch == self.pageEpoch,
                      subId == self.currentSubId,
                      before == self.cursor,
                      self.more else { return }
                let page = answer.value
                let known = Set(self.items.map(\.id))
                self.items = page.items.filter { !known.contains($0.id) } + self.items
                self.cursor = page.cursor
                self.more = page.more
            } catch {
                // Keep existing items intact on pagination error.
            }
        }
    }

    func stop() {
        fetchGen += 1
        pollTask?.cancel()
        pollTask = nil
        invalidateEarlier()
    }

    private func fetchLatest(subId: String, harness: String, sessionId: String, gen: Int, client: @escaping () -> DaemonClient) async {
        do {
            let currentEtag = etag
            let answer = try await client().subagentRecord(harness: harness, id: sessionId, subId: subId, limit: 60, before: nil, unless: currentEtag)
            guard !Task.isCancelled, gen == fetchGen, subId == currentSubId else { return }
            loading = false
            error = nil
            guard let answer else { return } // 304 Not Modified
            etag = answer.version
            let page = answer.value
            summary = page.subagent
            let prevItems = items
            let (merged, replaced) = SessionRecord.merged(held: items, page: page.items)
            let itemsChanged = items != merged
            if itemsChanged { items = merged }
            if replaced {
                let paginationChanged = itemsChanged || cursor != page.cursor || more != page.more
                // In-place update on the same tail window while the first `loadEarlier()` is in flight
                // is not a timeline replacement (#8168, #8178).
                let sameTailWindow = prevItems.first?.offset != nil
                    && prevItems.first?.offset == page.items.first?.offset
                    && prevItems.first?.id == page.items.first?.id
                    && prevItems.first?.at == page.items.first?.at
                    && prevItems.first?.kind == page.items.first?.kind
                    && page.items.count >= prevItems.count
                    && cursor == page.cursor
                    && more == page.more
                cursor = page.cursor
                more = page.more
                if paginationChanged && !sameTailWindow {
                    invalidateEarlier()
                }
            }
        } catch {
            guard !Task.isCancelled, gen == fetchGen, subId == currentSubId else { return }
            loading = false
            if items.isEmpty {
                self.error = (error as? DaemonError)?.reason ?? error.localizedDescription
            }
        }
    }
}

// MARK: - Option A Centered Modal Viewer

/// Centered floating Option A modal overlay for inspecting subagent transcripts without losing main-session scroll state.
struct SubagentViewerModal: View {
    let initialSubId: String
    let scope: SubagentModalScope
    let harness: String
    let sessionId: String
    let subagents: [SubagentSummary]
    let parentRequests: [TerminalRequest]
    let client: () -> DaemonClient
    let stagedRecords: [String: SubagentRecordResponse]
    let onSelectSubagent: (String) -> Void
    let onShowFile: (RecordFile) -> Void
    let onClose: () -> Void

    @State private var viewer = SubagentViewerState()
    @State private var changes: TerminalRecordPane.ChangesRequest?
    @Environment(\.interfaceLook) private var look
    @Environment(\.onScreen) private var onScreen

    private var activeId: String {
        viewer.currentSubId.isEmpty ? initialSubId : viewer.currentSubId
    }

    private var mergedSubagents: [SubagentSummary] {
        guard let live = viewer.summary else { return subagents }
        if let idx = subagents.firstIndex(where: { $0.id == live.id }) {
            var copy = subagents
            let existing = subagents[idx]
            copy[idx] = SubagentSummary(
                id: live.id,
                parentId: live.parentId.isEmpty ? existing.parentId : live.parentId,
                name: live.name.isEmpty ? existing.name : live.name,
                type: live.type.isEmpty ? existing.type : live.type,
                status: live.status,
                startedAt: live.startedAt > 0 ? live.startedAt : existing.startedAt,
                updatedAt: max(live.updatedAt, existing.updatedAt),
                steps: live.steps ?? existing.steps,
                summary: live.summary ?? existing.summary,
                model: live.model ?? existing.model,
                activity: live.activity ?? existing.activity,
                batchId: live.batchId ?? existing.batchId
            )
            return copy
        }
        return subagents + [live]
    }

    private var activeSummary: SubagentSummary? {
        viewer.summary ?? mergedSubagents.first(where: { $0.id == activeId })
    }

    private var siblings: [SubagentSummary] {
        let list = SubagentTree.scopedSiblings(of: activeId, in: mergedSubagents, scope: scope, rootSessionId: sessionId)
        if !list.isEmpty { return list }
        return activeSummary.map { [$0] } ?? []
    }

    private var breadcrumbs: [SubagentSummary] {
        SubagentTree.breadcrumbs(to: activeId, in: mergedSubagents, rootSessionId: sessionId)
    }

    private var directChildren: [SubagentSummary] {
        SubagentTree.children(of: activeId, in: mergedSubagents)
    }

    var body: some View {
        ZStack {
            Color.black.opacity(look.isClassic ? 0.14 : 0.45)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            modalCard
                .padding(28)
        }
        .onAppear { load(initialSubId) }
        .onChange(of: initialSubId) { _, next in
            if next != viewer.currentSubId { load(next) }
        }
        .onChange(of: onScreen) { _, visible in
            if visible { load(activeId) } else { viewer.stop() }
        }
        .onDisappear { viewer.stop() }
        .sheet(item: $changes) { request in
            RecordChangesSheet(request: request, client: client)
        }
    }

    private func load(_ subId: String) {
        let fallback = subagents.first(where: { $0.id == subId })
        viewer.select(
            subId,
            harness: harness,
            sessionId: sessionId,
            client: client,
            stagedRecords: stagedRecords,
            fallbackSummary: fallback,
            active: onScreen
        )
    }

    private func switchTo(_ subId: String) {
        guard subId != activeId else { return }
        onSelectSubagent(subId)
        load(subId)
    }

    // MARK: - Modal Card

    private var modalCard: some View {
        let radius: CGFloat = look.isClassic ? Look.panelRadius : 0
        return VStack(alignment: .leading, spacing: 0) {
            if breadcrumbs.count > 1 {
                breadcrumbBar
                HairRule(color: Look.line.opacity(0.65))
            }
            topSwitcherBar
            HairRule(color: Look.line)
            if !parentRequests.isEmpty {
                parentNeedsYouBanner
                HairRule(color: Look.line)
            }
            transcriptBody
        }
        .frame(maxWidth: 740, maxHeight: 580, alignment: .topLeading)
        .grounded(Look.panel, radius: radius)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .framed(Look.line, radius: radius)
        .lifted()
        .shadow(color: Color.black.opacity(look.isClassic ? 0.12 : 0), radius: 22, y: 8)
    }

    // MARK: - Nested Breadcrumbs (`parentId` chain)

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(breadcrumbs.enumerated()), id: \.element.id) { index, crumb in
                    let isLast = index == breadcrumbs.count - 1
                    if index > 0 {
                        Text("/")
                            .mono(Look.size(10.5, look))
                            .foregroundStyle(Look.faint)
                    }
                    if isLast {
                        Text(crumb.displayName)
                            .mono(Look.size(11, look), weight: .semibold)
                            .foregroundStyle(Look.ink)
                            .lineLimit(1)
                    } else {
                        Button { switchTo(crumb.id) } label: {
                            HStack(spacing: 4) {
                                if index == 0 {
                                    LookGlyph(glyph: "<-", symbol: "arrow.left", size: 9.5)
                                        .foregroundStyle(Look.faint)
                                }
                                Text(crumb.displayName)
                                    .mono(Look.size(11, look))
                                    .foregroundStyle(Look.ink2)
                                    .lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 7)
        }
    }

    // MARK: - Frameless Top Sibling Switcher + Esc/×

    private var topSwitcherBar: some View {
        HStack(alignment: .center, spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 18) {
                    ForEach(siblings) { sib in
                        let selected = sib.id == activeId
                        Button { switchTo(sib.id) } label: {
                            VStack(alignment: .center, spacing: 0) {
                                HStack(spacing: 6) {
                                    SubagentStatusDot(status: sib.status)
                                    Text(sib.displayName)
                                        .font(look.isClassic ? .system(size: 13, weight: selected ? .semibold : .regular) : .system(size: 12, weight: selected ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(selected ? Look.ink : Look.ink2)
                                        .lineLimit(1)
                                }
                                .padding(.vertical, 12)
                                Rectangle()
                                    .fill(selected ? Look.ink : Color.clear)
                                    .frame(height: 1.5)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Spacer(minLength: 8)
            Button(action: onClose) {
                HStack(spacing: 8) {
                    Text(look.isClassic ? "Esc" : "[ESC]")
                        .mono(Look.size(11, look))
                        .foregroundStyle(Look.faint)
                    LookGlyph(glyph: "×", symbol: "xmark", size: 12)
                        .foregroundStyle(Look.ink2)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close (Esc)")
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
    }

    // MARK: - Main Session Needs-You Notice

    private var parentNeedsYouBanner: some View {
        HStack(spacing: 8) {
            if look.isClassic {
                Circle()
                    .fill(Color.waiting.opacity(0.8))
                    .frame(width: 6, height: 6)
            } else {
                Text("[!]")
                    .mono(11, weight: .semibold)
                    .foregroundStyle(Color.waiting.opacity(0.85))
            }
            Text("Main session needs your input")
                .font(look.isClassic ? .system(size: 12, weight: .medium) : .system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(Look.ink.opacity(0.9))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(action: onClose) {
                HStack(spacing: 4) {
                    Text(look.isClassic ? "Return" : "[RETURN]")
                        .mono(Look.size(11, look), weight: .medium)
                    if look.isClassic {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                }
                .foregroundStyle(Color.waiting)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    // MARK: - Transcript Body

    private var transcriptBody: some View {
        let source = RecordSource(harness: harness, session: sessionId, subagentId: activeId, client: client)
        let latestErrorId = RecordNoteDisplay.latestUnrecoveredErrorId(in: viewer.items)
        let referencedChildIds = Set(
            viewer.items.flatMap(\.steps).compactMap { step -> String? in
                guard step.kind == .agent else { return nil }
                return SubagentTree.match(step: step, in: mergedSubagents)?.id
            }
        )
        let extraChildren = directChildren.filter { !referencedChildIds.contains($0.id) }

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let sub = activeSummary {
                    metaHeader(sub)
                }
                if viewer.more {
                    Button { viewer.loadEarlier(harness: harness, sessionId: sessionId, client: client) } label: {
                        HStack(spacing: 6) {
                            if viewer.loadingEarlier { BrailleSpinner() }
                            Text("Earlier").mono(Look.size(11.5, look), weight: .medium)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.signal)
                }
                if viewer.loading, viewer.items.isEmpty {
                    BrailleSpinner()
                        .foregroundStyle(Look.ink2)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                } else if let err = viewer.error, viewer.items.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(err)
                            .font(.system(size: Look.size(12.5, look)))
                            .foregroundStyle(Color.failed.opacity(0.85))
                        Button { load(activeId) } label: {
                            Text(look.isClassic ? "Retry" : "[RETRY]")
                                .mono(Look.size(11.5, look), weight: .medium)
                                .foregroundStyle(Look.ink2)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 8)
                } else if viewer.items.isEmpty {
                    emptyTranscript
                } else {
                    ForEach(Array(viewer.items.enumerated()), id: \.element.id) { index, item in
                        if index == 0, !viewer.more, item.kind == .user, !item.text.isEmpty {
                            taskPromptBlock(item.text)
                        } else {
                            RecordRow(
                                item: item,
                                verbose: false,
                                running: activeSummary?.status == .running && item.id == viewer.items.last?.id && item.kind == .work,
                                isLatestUnrecoveredError: item.id == latestErrorId,
                                retrying: false,
                                onRetry: nil,
                                source: source,
                                subagents: mergedSubagents,
                                onOpenSubagent: { subId, _ in switchTo(subId) },
                                own: {},
                                showFile: onShowFile
                            ) {
                                changes = TerminalRecordPane.ChangesRequest(harness: harness, session: sessionId, subagentId: activeId, work: item.id)
                            }
                        }
                    }
                }
                if !extraChildren.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(extraChildren) { child in
                            SubagentInlineRow(summary: child) { switchTo(child.id) }
                        }
                    }
                }
                if let sub = activeSummary, sub.status == .running {
                    liveFooter(sub)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(ThinScrollers())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func metaHeader(_ sub: SubagentSummary) -> some View {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var parts: [String] = []
        let agentWord = TerminalListText.agentName(harness)
        if !agentWord.isEmpty { parts.append(agentWord) }
        if let model = sub.model, !model.isEmpty { parts.append(model) }
        if let steps = sub.steps, steps > 0 { parts.append(steps == 1 ? "1 step" : "\(steps) steps") }
        if let secs = sub.durationSeconds(nowMs: nowMs), secs > 0 { parts.append(RecordDisplay.duration(secs)) }

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(sub.roleLabel ?? sub.displayName)
                .font(look.isClassic ? .system(size: 13.5, weight: .semibold) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Look.ink)
                .lineLimit(1)
            if !parts.isEmpty {
                Text("·")
                    .font(.system(size: Look.size(11.5, look)))
                    .foregroundStyle(Look.faint)
                Text(parts.joined(separator: " · "))
                    .mono(Look.size(11.5, look))
                    .foregroundStyle(Look.faint)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
    }

    private func taskPromptBlock(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(Look.line)
                .frame(width: 1.5)
                .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(look.isClassic ? "Task" : "TASK")
                    .mono(Look.size(11, look), weight: .medium)
                    .foregroundStyle(Look.faint)
                Text(text)
                    .font(.system(size: Look.size(12.5, look)))
                    .foregroundStyle(Look.ink.opacity(0.88))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyTranscript: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let summary = activeSummary?.summary, !summary.isEmpty {
                taskPromptBlock(summary)
            }
            Text(activeSummary?.status == .running ? "Waiting for subagent output…" : "No transcript recorded.")
                .font(.system(size: Look.size(12.5, look)))
                .foregroundStyle(Look.faint)
                .padding(.top, 4)
        }
    }

    private func liveFooter(_ sub: SubagentSummary) -> some View {
        let line = sub.previewLine ?? "Working…"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let secs = sub.durationSeconds(nowMs: nowMs)
        return HStack(spacing: 7) {
            SubagentStatusDot(status: .running)
            Text(line)
                .font(.system(size: Look.size(11.5, look), design: .monospaced))
                .foregroundStyle(Look.ink2)
                .lineLimit(1)
                .truncationMode(.tail)
            if let secs, secs > 0 {
                Text("·")
                    .mono(Look.size(11, look))
                    .foregroundStyle(Look.faint)
                Text(RecordDisplay.duration(secs))
                    .mono(Look.size(11, look))
                    .foregroundStyle(Look.faint)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }
}
