import AgentSwitchMacCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// In-memory drag state for Clash service failover priority reordering (#8595).
/// Kept strictly inside `ClashProxyGroupsPane` (paired with `.ownProcess` drag representation) so external drops
/// from other apps are ignored and concurrent server refreshes reconcile cleanly.
struct ClashNodeDragState: Equatable {
    let service: ClashService
    let node: String
    var draft: [String]
    var overNode: String?
}

/// Short-lived optimistic display order held between drag drop and `PUT /clash/settings` response
/// so the grid does not flash back to the previous order for ~30ms (#8595).
struct ClashPendingOrderCommit: Equatable {
    let service: ClashService
    let nodes: [String]
    let token: UUID
}

/// Option B v2 main Proxy Groups view (v1.5.36):
/// top horizontal group strip (`Manual`, AI services, live `Selector` groups) + focused single-group inspector with
/// Automatic Failover bar, optional search (`> 8` nodes), adaptive 2–3 column node grid, drag-to-reorder failover
/// priority (#8595), and compact routing-check footer.
struct ClashProxyGroupsPane: View {
    let view: ClashView
    let delays: [ClashService: [String: Int?]]
    let allDelays: [String: Int?]
    let testing: Set<ClashService>
    let testingAll: Bool
    let checkRows: [ClashCheckRow]?
    let checking: Bool
    let actions: ClashActions
    let openSubscriptions: () -> Void
    let openDiagnostics: () -> Void
    @Binding var selectedTab: ClashGroupTab?

    @State private var search = ""
    @State private var editingPriority: Bool
    @State private var addingFor: ClashService?
    @State private var dragState: ClashNodeDragState?
    @State private var pendingCommit: ClashPendingOrderCommit?
    @State private var pendingCommitRevertTask: Task<Void, Never>?
    @Environment(\.interfaceLook) private var look

    init(
        view: ClashView,
        delays: [ClashService: [String: Int?]],
        allDelays: [String: Int?],
        testing: Set<ClashService>,
        testingAll: Bool,
        checkRows: [ClashCheckRow]?,
        checking: Bool,
        actions: ClashActions,
        openSubscriptions: @escaping () -> Void,
        openDiagnostics: @escaping () -> Void,
        selectedTab: Binding<ClashGroupTab?>,
        initialEditingPriority: Bool = false
    ) {
        self.view = view
        self.delays = delays
        self.allDelays = allDelays
        self.testing = testing
        self.testingAll = testingAll
        self.checkRows = checkRows
        self.checking = checking
        self.actions = actions
        self.openSubscriptions = openSubscriptions
        self.openDiagnostics = openDiagnostics
        self._selectedTab = selectedTab
        self._editingPriority = State(initialValue: initialEditingPriority)
    }

    private var tabs: [ClashGroupTab] { view.proxyGroupTabs }

    private var activeTab: ClashGroupTab? {
        if let selectedTab, tabs.contains(selectedTab) { return selectedTab }
        return tabs.first
    }

    /// Lookup table from node name -> (protocol type, subscription name) for concise card subtitles.
    private var nodeMeta: [String: (type: String, sub: String)] {
        let subNames = Dictionary(uniqueKeysWithValues: view.listed.map { ($0.id, $0.name) })
        var out: [String: (type: String, sub: String)] = [:]
        for n in view.table ?? [] {
            out[n.name] = (n.type.uppercased(), subNames[n.sub] ?? "")
        }
        return out
    }

    private var checkByService: [ClashService: ClashCheckRow] {
        var out: [ClashService: ClashCheckRow] = [:]
        for row in checkRows ?? [] {
            if let svc = ClashService(rawValue: row.id) { out[svc] = row }
        }
        return out
    }

    private var activeServiceNodes: [String] {
        guard case .service(let svc) = activeTab else { return [] }
        return view.settings[svc].nodes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if tabs.isEmpty {
                emptyState
            } else if let tab = activeTab {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        headerBar(for: tab)
                        groupStrip(active: tab)
                        inspector(for: tab)
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 18)
                    .padding(.bottom, 18)
                }
                .onContinuousHover { _ in
                    // If an AppKit drag ended outside the window or via ESC, clear leftover preview immediately.
                    if dragState != nil && NSEvent.pressedMouseButtons == 0 {
                        dragState = nil
                    }
                }
                if view.running {
                    routingCheckFooter
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: selectedTab) { _, _ in
            search = ""
            editingPriority = false
            dragState = nil
            clearPendingCommit()
        }
        .onChange(of: editingPriority) { _, _ in
            dragState = nil
        }
        .onChange(of: search) { _, _ in
            dragState = nil
        }
        .onChange(of: activeServiceNodes) { _, newNodes in
            if let pending = pendingCommit, case .service(let svc) = activeTab, pending.service == svc {
                if newNodes == pending.nodes || Set(newNodes) != Set(pending.nodes) {
                    clearPendingCommit()
                }
            }
            guard let cur = dragState, case .service(let svc) = activeTab, cur.service == svc else {
                dragState = nil
                return
            }
            if !newNodes.contains(cur.node) {
                dragState = nil
            } else {
                let reconciled = ClashNodeOrder.applyReorder(live: newNodes, draft: cur.draft, movedNode: cur.node)
                dragState = ClashNodeDragState(service: svc, node: cur.node, draft: reconciled, overNode: cur.overNode)
            }
        }
        .onDisappear {
            dragState = nil
            clearPendingCommit()
        }
        .sheet(item: $addingFor) { svc in
            let current = effectiveBaseNodes(for: svc)
            let svcDelays = mergedDelays(for: svc)
            ClashAddNodesSheet(
                title: "Add Nodes to \(svc.title)",
                candidates: view.nodes.filter { !current.contains($0) },
                delays: svcDelays,
                testing: testing.contains(svc),
                testAll: { actions.test(svc, true) }
            ) { picked in
                dragState = nil
                var next = view.settings
                let merged = effectiveBaseNodes(for: svc) + picked.filter { !effectiveBaseNodes(for: svc).contains($0) }
                next[svc].nodes = merged
                if merged != view.settings[svc].nodes {
                    stagePendingCommit(service: svc, nodes: merged)
                    actions.save(next)
                }
            }
            .environment(\.interfaceLook, look)
        }
    }

    // MARK: - Header

    private func headerBar(for tab: ClashGroupTab) -> some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(look.isClassic ? "Proxy Groups" : "PROXY GROUPS")
                    .font(.system(size: look.isClassic ? 17 : 13.5, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .tracking(look.isClassic ? 0 : 1.2)
                    .foregroundStyle(Look.ink)
                Text(headerSubtitle(for: tab))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Look.ink2)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            switch tab {
            case .service(let svc):
                let count = view.settings[svc].nodes.count
                if count > 0 {
                    modeToggle(count: count)
                }
                Button { addingFor = svc } label: {
                    BracketLabel(word: "+ Add Nodes")
                }
                .buttonStyle(BracketButtonStyle())
                .disabled(view.nodes.allSatisfy { view.settings[svc].nodes.contains($0) })
                testButton(busy: testing.contains(svc), disabled: testing.contains(svc) || count == 0 || !view.running) {
                    actions.test(svc, false)
                }
            case .manual:
                testButton(busy: testingAll, disabled: testingAll || !view.running || !(view.manual?.live ?? false)) {
                    actions.testAll()
                }
            case .selector:
                testButton(busy: testingAll, disabled: testingAll || !view.running || view.source == nil) {
                    actions.testAll()
                }
            }
        }
    }

    @ViewBuilder
    private func modeToggle(count: Int) -> some View {
        if look.isClassic {
            HStack(spacing: 0) {
                modeSegment("Select Exit", active: !editingPriority) { editingPriority = false }
                modeSegment("Edit Priority (\(count))", active: editingPriority) { editingPriority = true }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(Look.raised))
            .overlay(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).strokeBorder(Look.line, lineWidth: 0.5))
        } else {
            HStack(spacing: 0) {
                modeSegment("Select Exit", active: !editingPriority) { editingPriority = false }
                modeSegment("Edit (\(count))", active: editingPriority) { editingPriority = true }
            }
            .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
        }
    }

    private func modeSegment(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: active ? .semibold : .regular, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(active ? (look.isClassic ? Look.ink : Look.ground) : Look.ink2)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Group {
                        if active {
                            if look.isClassic {
                                RoundedRectangle(cornerRadius: max(Look.controlRadius - 1, 3), style: .continuous).fill(Look.panel)
                            } else {
                                Rectangle().fill(Look.ink)
                            }
                        } else {
                            Color.clear
                        }
                    }
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func testButton(busy: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { ClashInlineSpinner() }
                BracketLabel(word: "Test Delays")
            }
        }
        .buttonStyle(BracketButtonStyle(role: .primary))
        .disabled(disabled)
    }

    private func headerSubtitle(for tab: ClashGroupTab) -> String {
        switch tab {
        case .manual:
            guard let manual = view.manual else { return "Manual" }
            if !manual.live { return "Manual · Not in core yet" }
            if manual.automatic { return "Manual · Auto → \(manual.autoNow ?? "Automatic")" }
            return "Manual · \(manual.now ?? "—")"
        case .service(let svc):
            let nodes = view.settings[svc].nodes
            if nodes.isEmpty { return "\(svc.title) · Follows Manual" }
            guard let state = view.state(svc), state.live else { return "\(svc.title) · Pending sync" }
            if state.automatic { return "\(svc.title) · Auto → \(state.autoNow ?? "Automatic")" }
            return "\(svc.title) · \(state.now ?? "—")"
        case .selector(let name):
            let now = view.selectorGroups.first { $0.name == name }?.now ?? "—"
            return "\(name) · \(now)"
        }
    }

    // MARK: - Horizontal Group Strip

    @ViewBuilder
    private func groupStrip(active: ClashGroupTab) -> some View {
        let primaryTabs = primaryStripTabs()
        let overflowSelectors = overflowSelectorGroups(excluding: primaryTabs)
        HStack(spacing: 8) {
            ForEach(primaryTabs) { tab in
                groupPill(tab: tab, selected: tab == active)
                    .frame(maxWidth: .infinity)
            }
            if !overflowSelectors.isEmpty {
                overflowSelectorMenu(groups: overflowSelectors, active: active)
            }
        }
    }

    /// Primary tabs shown directly in the horizontal strip: Manual + 4 AI services + up to 1 Selector group directly
    /// (or all selector groups directly when there is no subscription/AI services).
    private func primaryStripTabs() -> [ClashGroupTab] {
        if view.source == nil {
            return Array(tabs.prefix(5))
        }
        var primary: [ClashGroupTab] = []
        if view.manual != nil { primary.append(.manual) }
        primary.append(contentsOf: ClashService.allCases.map { .service($0) })
        if view.selectorGroups.count == 1, let only = view.selectorGroups.first {
            primary.append(.selector(only.name))
        }
        return primary
    }

    private func overflowSelectorGroups(excluding primary: [ClashGroupTab]) -> [ClashSelectorGroup] {
        let primaryNames = Set(primary.compactMap { tab -> String? in
            if case .selector(let name) = tab { return name }
            return nil
        })
        return view.selectorGroups.filter { !primaryNames.contains($0.name) }
    }

    private func groupPill(tab: ClashGroupTab, selected: Bool) -> some View {
        let info = stripInfo(for: tab)
        return Button { selectedTab = tab } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(info.title)
                        .font(.system(size: 12.5, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                        .foregroundStyle(selected ? Color.signal : Look.ink)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Group {
                        if look.isClassic { Circle().fill(info.dotColor) } else { Rectangle().fill(info.dotColor) }
                    }
                    .frame(width: 6, height: 6)
                }
                Text(info.subtitle)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(info.subtitleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                            .fill(selected ? Color.signal.opacity(0.08) : Look.panel)
                    } else {
                        Rectangle().fill(selected ? Color.signal.opacity(0.12) : Look.panel)
                    }
                }
            )
            .overlay(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                            .strokeBorder(selected ? Color.signal : Look.line, lineWidth: selected ? 1.5 : 0.5)
                    } else {
                        Rectangle().strokeBorder(selected ? Color.signal : Look.line, lineWidth: 1)
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func overflowSelectorMenu(groups: [ClashSelectorGroup], active: ClashGroupTab) -> some View {
        let activeName: String? = {
            if case .selector(let name) = active, groups.contains(where: { $0.name == name }) { return name }
            return nil
        }()
        let selected = activeName != nil
        return MenuButton(
            entries: {
                groups.map { g in
                    let label = g.now.map { "\(g.name) — \($0)" } ?? g.name
                    return MenuEntry(title: label, checked: activeName == g.name, action: { selectedTab = .selector(g.name) })
                }
            },
            help: "Other Proxy Groups"
        ) {
            HStack(spacing: 4) {
                Text(activeName ?? "Other (\(groups.count))")
                    .font(.system(size: 12, weight: selected ? .semibold : .medium, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(selected ? Color.signal : Look.ink2)
                    .lineLimit(1)
                LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 9)
                    .foregroundStyle(selected ? Color.signal : Look.ink2)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 16)
            .background(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                            .fill(selected ? Color.signal.opacity(0.08) : Look.panel)
                    } else {
                        Rectangle().fill(selected ? Color.signal.opacity(0.12) : Look.panel)
                    }
                }
            )
            .overlay(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                            .strokeBorder(selected ? Color.signal : Look.line, lineWidth: selected ? 1.5 : 0.5)
                    } else {
                        Rectangle().strokeBorder(selected ? Color.signal : Look.line, lineWidth: 1)
                    }
                }
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func stripInfo(for tab: ClashGroupTab) -> (title: String, subtitle: String, dotColor: Color, subtitleColor: Color) {
        switch tab {
        case .manual:
            guard let manual = view.manual else { return ("Manual", "—", Look.faint, Look.ink2) }
            guard manual.live else { return ("Manual", "Pending sync", Color.waiting, Look.ink2) }
            let node = manual.automatic ? (manual.autoNow ?? "Automatic") : (manual.now ?? "—")
            let delay = ClashText.delay(allDelays[node])
            let sub = delay.isEmpty ? node : "\(node) · \(delay)"
            return ("Manual", sub, Color.ok, Look.ink2)
        case .service(let svc):
            let nodes = view.settings[svc].nodes
            if nodes.isEmpty {
                return (svc.title, "Follows Manual", Look.faint.opacity(0.7), Look.ink2)
            }
            let state = view.state(svc)
            if let check = checkByService[svc], check.ok == false {
                return (svc.title, "Check mismatch", Color.failed, Color.failed)
            }
            if let state, nodes.allSatisfy({ state.missing.contains($0) }) {
                return (svc.title, "Nodes missing", Color.waiting, Color.waiting)
            }
            guard let state, state.live else {
                return (svc.title, "Not in core yet", Color.waiting, Look.ink2)
            }
            let node = state.automatic ? (state.autoNow ?? "Automatic") : (state.now ?? "—")
            let svcDelays = mergedDelays(for: svc)
            let delay = ClashText.delay(svcDelays[node])
            let sub = delay.isEmpty ? node : "\(node) · \(delay)"
            return (svc.title, sub, Color.ok, Look.ink2)
        case .selector(let name):
            guard let group = view.selectorGroups.first(where: { $0.name == name }) else {
                return (name, "—", Look.faint, Look.ink2)
            }
            let now = group.now ?? "—"
            let delay = ClashText.delay(allDelays[now])
            let sub = delay.isEmpty ? now : "\(now) · \(delay)"
            return (name, sub, Color.ok, Look.ink2)
        }
    }

    // MARK: - Single-Group Inspector

    @ViewBuilder
    private func inspector(for tab: ClashGroupTab) -> some View {
        switch tab {
        case .service(let svc):
            serviceInspector(svc)
        case .manual:
            if let manual = view.manual { manualInspector(manual) }
        case .selector(let name):
            if let group = view.selectorGroups.first(where: { $0.name == name }) { selectorInspector(group) }
        }
    }

    @ViewBuilder
    private func serviceInspector(_ svc: ClashService) -> some View {
        let nodes = view.settings[svc].nodes
        let state = view.state(svc)
        let live = state?.live ?? false
        let allGone = !nodes.isEmpty && nodes.allSatisfy { state?.missing.contains($0) ?? false }
        let svcDelays = mergedDelays(for: svc)

        if nodes.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(svc.title) follows Manual")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Look.ink)
                Text("No dedicated nodes selected yet. Add one or more nodes to isolate \(svc.title) traffic to specific regions.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                Button { addingFor = svc } label: { BracketLabel(word: "+ Add Nodes") }
                    .buttonStyle(BracketButtonStyle(role: .primary))
                    .disabled(view.nodes.isEmpty)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .grounded(Look.panel)
            .framed(Look.line)
            .lifted()
        } else {
            if allGone {
                inlineBanner("All selected nodes are missing from the current subscription — \(svc.title) traffic will be rejected until you add valid nodes.", color: .waiting)
            } else if !live {
                inlineBanner("\(svc.title) group is not active in \(view.clientDisplayName) yet. Sync your profile or enable Apply Changes at Once.", color: .waiting)
            }

            if let state, state.live {
                automaticBar(
                    isAutomatic: state.automatic,
                    activeNode: state.autoNow,
                    activeDelay: state.autoNow.flatMap { svcDelays[$0] },
                    detail: serviceDescription(svc),
                    disabled: !view.running
                ) { turnOn in
                    if turnOn {
                        actions.select(svc, nil)
                    } else if let target = state.autoNow ?? nodes.first {
                        actions.select(svc, target)
                    }
                }
            }

            if nodes.count > 8 {
                searchBar(count: nodes.count)
            }

            let isFiltered = !search.trimmingCharacters(in: .whitespaces).isEmpty
            let dragEnabled = nodes.count > 1 && !isFiltered
            let activeNodes: [String] = {
                if dragEnabled, let state = dragState, state.service == svc {
                    return state.draft
                }
                if let pending = pendingCommit, pending.service == svc {
                    return pending.nodes
                }
                return nodes
            }()

            if editingPriority && nodes.count > 1 {
                priorityHintBar(dragEnabled: dragEnabled)
            }

            let filtered = filteredList(activeNodes)
            if filtered.isEmpty {
                emptyMatches
            } else {
                nodeGrid(items: filtered) { node in
                    let idx = activeNodes.firstIndex(of: node)
                    let isChosen = live && (state?.automatic == true ? state?.autoNow == node : state?.now == node)
                    let isExplicit = live && state?.now == node && state?.automatic == false
                    let isDraggingThis = dragState?.service == svc && dragState?.node == node
                    let isDropTarget = dragState?.service == svc && dragState?.overNode == node && !isDraggingThis
                    let card = nodeCard(
                        name: node,
                        meta: metaLine(for: node, priority: editingPriority ? nil : idx.map { $0 + 1 }),
                        priorityRank: editingPriority ? idx.map { $0 + 1 } : nil,
                        delay: svcDelays[node],
                        selected: isChosen,
                        autoMatched: isChosen && !isExplicit,
                        gone: state?.missing.contains(node) ?? false,
                        canSelect: !editingPriority && live && view.running,
                        dragGrip: dragEnabled ? (editingPriority ? .wholeCard : .handleOnly({ startDrag(node, in: svc) })) : .none,
                        isDragging: isDraggingThis,
                        isDropTarget: isDropTarget,
                        reorder: editingPriority ? (
                            canUp: (idx ?? 0) > 0,
                            canDown: (idx ?? activeNodes.count) < activeNodes.count - 1,
                            up: { move(node, in: svc, by: -1) },
                            down: { move(node, in: svc, by: 1) },
                            remove: { remove(node, from: svc) }
                        ) : nil
                    ) {
                        actions.select(svc, node)
                    }
                    if dragEnabled {
                        card
                            .modifier(ClashWholeCardDragModifier(enabled: editingPriority) {
                                startDrag(node, in: svc)
                            })
                            .onDrop(
                                of: [UTType.data],
                                delegate: ClashNodeCardDropDelegate(
                                    service: svc,
                                    targetNode: node,
                                    getDragState: { dragState },
                                    setDragState: { dragState = $0 },
                                    commitDrop: { commitDragDrop(for: svc) }
                                )
                            )
                    } else {
                        card
                    }
                }
                .onDrop(
                    of: [UTType.data],
                    delegate: ClashNodeContainerDropDelegate(
                        service: svc,
                        getDragState: { dragState },
                        commitDrop: { commitDragDrop(for: svc) }
                    )
                )
            }
        }
    }

    @ViewBuilder
    private func manualInspector(_ manual: ClashManual) -> some View {
        if !manual.live {
            inlineBanner(
                view.running
                    ? "\(view.clientDisplayName) is not running AgentSwitch's Manual group yet. Refresh the AgentSwitch profile in \(view.clientDisplayName) to switch nodes here."
                    : "\(view.clientDisplayName) is not running.",
                color: .waiting
            )
        } else {
            automaticBar(
                isAutomatic: manual.automatic,
                activeNode: manual.autoNow,
                activeDelay: manual.autoNow.flatMap { allDelays[$0] },
                detail: "Automatically picks the fastest healthy node for general traffic",
                disabled: !view.running
            ) { turnOn in
                if turnOn {
                    actions.selectManual(nil)
                } else if let target = manual.autoNow ?? manual.nodes.first {
                    actions.selectManual(target)
                }
            }

            if manual.nodes.count > 8 {
                searchBar(count: manual.nodes.count)
            }

            let filtered = filteredList(manual.nodes)
            if filtered.isEmpty {
                emptyMatches
            } else {
                nodeGrid(items: filtered) { node in
                    let isChosen = manual.automatic ? manual.autoNow == node : manual.now == node
                    let isExplicit = manual.now == node && !manual.automatic
                    nodeCard(
                        name: node,
                        meta: metaLine(for: node, priority: nil),
                        delay: allDelays[node],
                        selected: isChosen,
                        autoMatched: isChosen && !isExplicit,
                        gone: false,
                        canSelect: view.running,
                        reorder: nil
                    ) {
                        actions.selectManual(node)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func selectorInspector(_ group: ClashSelectorGroup) -> some View {
        if group.members.count > 8 {
            searchBar(count: group.members.count)
        }
        let filtered = filteredList(group.members)
        if filtered.isEmpty {
            emptyMatches
        } else {
            nodeGrid(items: filtered) { member in
                nodeCard(
                    name: member,
                    meta: metaLine(for: member, priority: nil),
                    delay: allDelays[member],
                    selected: group.now == member,
                    autoMatched: false,
                    gone: false,
                    canSelect: view.running,
                    reorder: nil
                ) {
                    actions.selectGroup(group.name, member)
                }
            }
        }
    }

    // MARK: - Reusable Inspector Parts

    private func automaticBar(
        isAutomatic: Bool,
        activeNode: String?,
        activeDelay: Int??,
        detail: String,
        disabled: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Automatic Failover")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Look.ink)
                    if let activeNode, !activeNode.isEmpty {
                        let ms = ClashText.delay(activeDelay)
                        Text("· Active: \(activeNode)\(ms.isEmpty ? "" : " (\(ms))")")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                            .foregroundStyle(Look.ink2)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Look.ink2)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            // Closure form (not bound ref `set: onToggle`): Swift 6.3.3 / Xcode 26.6 crashes in IRGen emitting the @isolated(any) reabstraction thunk for `Binding(get:set:)` (#5068).
            Toggle("", isOn: Binding(get: { isAutomatic }, set: { onToggle($0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Color.ok)
                .disabled(disabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .grounded(Look.panel)
        .framed(Look.line)
        .lifted()
    }

    private func searchBar(count: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(count) Nodes")
                .font(.system(size: 11.5, weight: .medium, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(Look.ink2)
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                LookGlyph(icon: .searchInline, symbol: "magnifyingglass", size: 11)
                    .foregroundStyle(Look.faint)
                TextField("Filter nodes…", text: $search)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Look.ink)
                if !search.isEmpty {
                    Button { search = "" } label: {
                        LookGlyph(icon: .close, symbol: "xmark.circle.fill", size: 11).foregroundStyle(Look.faint)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(width: 220)
            .grounded(Look.raised, radius: Look.controlRadius)
            .framed(Look.line, radius: Look.controlRadius)
        }
    }

    private func priorityHintBar(dragEnabled: Bool) -> some View {
        HStack(spacing: 6) {
            dragGripGlyph(prominent: true)
            Text(dragEnabled
                 ? "Drag cards to reorder failover priority · #1 is tried first"
                 : "Clear filter to drag-reorder · use ↑ / ↓ buttons below")
                .font(.system(size: 11.5, design: look.isClassic ? .default : .monospaced))
                .foregroundStyle(Look.ink2)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
    }

    private func nodeGrid<ItemView: View>(items: [String], @ViewBuilder content: @escaping (String) -> ItemView) -> some View {
        let slots = ClashNodeOrder.indexedSlots(items)
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 290, maximum: 460), spacing: 10)], spacing: 10) {
            ForEach(slots) { slot in
                content(slot.name)
            }
        }
    }

    private enum DragGripMode {
        case none
        case handleOnly(() -> NSItemProvider)
        case wholeCard
    }

    @ViewBuilder
    private func dragGripGlyph(prominent: Bool) -> some View {
        if look.isClassic {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(prominent ? Look.ink2 : Look.faint)
        } else {
            Text("::")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(prominent ? Look.ink2 : Look.faint)
        }
    }

    private func priorityBadge(_ rank: Int) -> some View {
        Text("#\(rank)")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(rank == 1 ? Color.signal : Look.ink2)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous)
                            .fill(rank == 1 ? Color.signal.opacity(0.12) : Look.raised)
                    } else {
                        Rectangle().fill(rank == 1 ? Color.signal.opacity(0.15) : Look.raised)
                    }
                }
            )
            .overlay(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous)
                            .strokeBorder(rank == 1 ? Color.signal.opacity(0.45) : Look.line, lineWidth: 0.5)
                    } else {
                        Rectangle().strokeBorder(rank == 1 ? Color.signal : Look.line, lineWidth: 1)
                    }
                }
            )
            .fixedSize()
    }

    private func nodeCard(
        name: String,
        meta: String,
        priorityRank: Int? = nil,
        delay: Int??,
        selected: Bool,
        autoMatched: Bool,
        gone: Bool,
        canSelect: Bool,
        dragGrip: DragGripMode = .none,
        isDragging: Bool = false,
        isDropTarget: Bool = false,
        reorder: (canUp: Bool, canDown: Bool, up: () -> Void, down: () -> Void, remove: () -> Void)?,
        pick: @escaping () -> Void
    ) -> some View {
        let delayText = ClashText.delay(delay)
        let delayTone = ClashText.delayTone(delay)
        let strokeColor: Color = isDropTarget || isDragging ? Color.signal : (selected ? Color.signal : Look.line)
        let strokeWidth: CGFloat = (isDropTarget || isDragging || selected) ? (look.isClassic ? 1.5 : 1.5) : (look.isClassic ? 0.5 : 1)
        return HStack(spacing: 8) {
            switch dragGrip {
            case .none:
                EmptyView()
            case .handleOnly(let makeProvider):
                dragGripGlyph(prominent: false)
                    .frame(width: 18, height: 28)
                    .contentShape(Rectangle())
                    .help("Drag to reorder failover priority")
                    .onDrag(makeProvider)
            case .wholeCard:
                dragGripGlyph(prominent: true)
                    .frame(width: 16, height: 24)
                    .help("Drag to reorder failover priority")
            }

            if let priorityRank {
                priorityBadge(priorityRank)
            }

            let cardBody = HStack(spacing: 10) {
                if priorityRank == nil {
                    LookChoice(on: selected, multi: false, size: 13)
                        .foregroundStyle(selected ? Color.signal : Look.ink2)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(name)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                            .foregroundStyle(gone ? Look.faint : Look.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if gone {
                            Text("Gone").mono(10.5).foregroundStyle(Color.waiting)
                        } else if autoMatched {
                            Text("Auto").mono(10).foregroundStyle(Color.signal)
                        }
                    }
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Look.faint)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                Spacer(minLength: 6)
                if !delayText.isEmpty {
                    latencyPill(text: delayText, tone: delayTone)
                }
            }
            .contentShape(Rectangle())

            if priorityRank != nil {
                cardBody
            } else {
                Button(action: pick) {
                    cardBody
                }
                .buttonStyle(.plain)
                .disabled(!canSelect)
            }

            if let reorder {
                HStack(spacing: 4) {
                    Button(action: reorder.up) { LookGlyph(icon: .chevronUp, symbol: "chevron.up", size: 11) }
                        .disabled(!reorder.canUp).help("Move Up")
                    Button(action: reorder.down) { LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 11) }
                        .disabled(!reorder.canDown).help("Move Down")
                    Button(action: reorder.remove) { LookGlyph(icon: .close, symbol: "minus.circle", size: 11) }
                        .help("Remove")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Look.ink2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background(
            Group {
                if look.isClassic {
                    RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                        .fill(isDropTarget ? Color.signal.opacity(0.12) : (selected ? Color.signal.opacity(0.08) : Look.panel))
                } else {
                    Rectangle().fill(isDropTarget ? Color.signal.opacity(0.16) : (selected ? Color.signal.opacity(0.12) : Look.panel))
                }
            }
        )
        .overlay(
            Group {
                if look.isClassic {
                    RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                        .strokeBorder(strokeColor, lineWidth: strokeWidth)
                } else {
                    Rectangle().strokeBorder(strokeColor, lineWidth: strokeWidth)
                }
            }
        )
        .opacity(isDragging ? 0.45 : 1)
    }

    private func latencyPill(text: String, tone: ClashDelayTone) -> some View {
        let fg: Color = switch tone {
        case .good: .ok
        case .warn: .waiting
        case .bad: .failed
        case .none: Look.ink2
        }
        return Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(fg)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Group {
                    if look.isClassic {
                        RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(fg.opacity(0.12))
                    } else {
                        Rectangle().fill(fg.opacity(0.14))
                    }
                }
            )
            .fixedSize()
    }

    // MARK: - Compact Routing Check Footer Strip

    private var routingCheckFooter: some View {
        VStack(spacing: 0) {
            HairRule(color: Look.line)
            HStack(spacing: 10) {
                if let rows = checkRows, !rows.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(rows.filter { $0.ok != nil }) { row in
                                Button(action: openDiagnostics) {
                                    HStack(spacing: 4) {
                                        LookGlyph(
                                            icon: row.ok == true ? .check : .close,
                                            symbol: row.ok == true ? "checkmark" : "xmark",
                                            size: 10
                                        )
                                        Text(compactCheckSummary(row))
                                            .font(.system(size: 11.5, weight: row.ok == false ? .medium : .regular))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(row.ok == true ? Color.ok : Color.failed)
                                }
                                .buttonStyle(.plain)
                                .help(row.problem ?? row.route)
                            }
                        }
                    }
                } else {
                    Text("Verify live routing through \(view.clientDisplayName) before switching AI traffic.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Look.faint)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if checking { ClashInlineSpinner() }
                Button(action: actions.check) {
                    BracketLabel(word: checkRows == nil ? "Run Check" : "Re-Check")
                }
                .buttonStyle(BracketButtonStyle())
                .disabled(checking)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            .background(Look.raised.opacity(look.isClassic ? 0.65 : 1))
        }
    }

    private func compactCheckSummary(_ row: ClashCheckRow) -> String {
        let exitWord: String
        if row.observed.outcome == "direct" {
            exitWord = "DIRECT"
        } else if row.observed.outcome == "rejected" {
            exitWord = "REJECT"
        } else if let exit = row.observed.exit {
            let loc = exit.loc.isEmpty ? (row.observed.path.last ?? "Proxy") : exit.loc
            let ms = row.observed.ms.map { " \($0)ms" } ?? ""
            exitWord = row.ok == false && row.observed.path.first != nil ? "\(row.observed.path.first!) (\(loc))" : "\(loc)\(ms)"
        } else {
            exitWord = row.observed.path.last ?? row.route
        }
        return "\(row.title) → \(exitWord)"
    }

    // MARK: - Helpers

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("No Proxy Groups Yet")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Look.ink)
            Text("Add a Clash subscription to configure isolated proxy groups for Claude, OpenAI, Grok, and Antigravity.")
                .font(.system(size: 13))
                .foregroundStyle(Look.ink2)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(view.todo, id: \.self) { step in
                inlineBanner(step, color: .waiting)
            }
            Button(action: openSubscriptions) {
                BracketLabel(word: "Go to Subscriptions")
            }
            .buttonStyle(BracketButtonStyle(role: .primary))
        }
        .padding(24)
        .frame(maxWidth: 560, alignment: .leading)
    }

    private var emptyMatches: some View {
        Text("No matching nodes.")
            .font(.system(size: 12.5))
            .foregroundStyle(Look.ink2)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .grounded(Look.panel)
            .framed(Look.line)
    }

    private func inlineBanner(_ text: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                if look.isClassic { Circle().fill(color) } else { Rectangle().fill(color) }
            }
            .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .grounded(color.opacity(0.08), radius: Look.controlRadius)
        .framed(color.opacity(0.35), radius: Look.controlRadius)
    }

    private func mergedDelays(for svc: ClashService) -> [String: Int?] {
        allDelays.merging(delays[svc] ?? [:]) { _, svcVal in svcVal }
    }

    private func filteredList(_ items: [String]) -> [String] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? items : items.filter { $0.lowercased().contains(q) }
    }

    private func metaLine(for node: String, priority: Int?) -> String {
        var parts: [String] = []
        if let info = nodeMeta[node] {
            if !info.type.isEmpty { parts.append(info.type) }
            if !info.sub.isEmpty { parts.append(info.sub) }
        }
        if let priority { parts.append("#\(priority) Priority") }
        return parts.joined(separator: " · ")
    }

    private func serviceDescription(_ svc: ClashService) -> String {
        switch svc {
        case .claude: "Routes Anthropic API & Claude Code domains in priority order"
        case .openai: "Routes OpenAI API, Codex & ChatGPT domains in priority order"
        case .grok: "Routes xAI API & Grok CLI domains in priority order"
        case .agy: "Routes Cloud Code, Vertex AI & Google OAuth in priority order"
        }
    }

    private func clearPendingCommit() {
        pendingCommitRevertTask?.cancel()
        pendingCommitRevertTask = nil
        pendingCommit = nil
    }

    private func stagePendingCommit(service: ClashService, nodes: [String]) {
        pendingCommitRevertTask?.cancel()
        let token = UUID()
        pendingCommit = ClashPendingOrderCommit(service: service, nodes: nodes, token: token)
        pendingCommitRevertTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled, pendingCommit?.token == token else { return }
            pendingCommit = nil
            pendingCommitRevertTask = nil
        }
    }

    private func effectiveBaseNodes(for svc: ClashService) -> [String] {
        if let pending = pendingCommit, pending.service == svc {
            return pending.nodes
        }
        return view.settings[svc].nodes
    }

    private func startDrag(_ node: String, in svc: ClashService) -> NSItemProvider {
        let base = effectiveBaseNodes(for: svc)
        dragState = ClashNodeDragState(service: svc, node: node, draft: base, overNode: node)
        let provider = NSItemProvider()
        // Process-local opaque token only: never leaks text to other apps and never trusts external pasteboard strings.
        provider.registerDataRepresentation(forTypeIdentifier: UTType.data.identifier, visibility: .ownProcess) { completion in
            completion(Data(), nil)
            return nil
        }
        return provider
    }

    private func commitDragDrop(for svc: ClashService) -> Bool {
        guard let state = dragState, state.service == svc else { return false }
        dragState = nil
        let base = effectiveBaseNodes(for: svc)
        let reordered = ClashNodeOrder.applyReorder(live: base, draft: state.draft, movedNode: state.node)
        guard reordered != base else { return true }
        var next = view.settings
        next[svc].nodes = reordered
        stagePendingCommit(service: svc, nodes: reordered)
        actions.save(next)
        return true
    }

    private func move(_ node: String, in svc: ClashService, by offset: Int) {
        dragState = nil
        let base = effectiveBaseNodes(for: svc)
        let reordered = ClashNodeOrder.moveStep(base, node: node, by: offset)
        guard reordered != base else { return }
        var next = view.settings
        next[svc].nodes = reordered
        stagePendingCommit(service: svc, nodes: reordered)
        actions.save(next)
    }

    private func remove(_ node: String, from svc: ClashService) {
        dragState = nil
        let base = effectiveBaseNodes(for: svc)
        let nextNodes = base.filter { $0 != node }
        guard nextNodes != base else { return }
        var next = view.settings
        next[svc].nodes = nextNodes
        stagePendingCommit(service: svc, nodes: nextNodes)
        actions.save(next)
    }
}

/// Conditionally enables whole-card `.onDrag` in `Edit Priority` mode without affecting `Select Exit` clicks.
private struct ClashWholeCardDragModifier: ViewModifier {
    let enabled: Bool
    let makeProvider: () -> NSItemProvider

    func body(content: Content) -> some View {
        if enabled {
            content.onDrag(makeProvider)
        } else {
            content
        }
    }
}

/// Live grid drop delegate for a single service node card: previews moves smoothly on hover and commits once on drop.
@MainActor
private struct ClashNodeCardDropDelegate: DropDelegate {
    let service: ClashService
    let targetNode: String
    let getDragState: () -> ClashNodeDragState?
    let setDragState: (ClashNodeDragState?) -> Void
    let commitDrop: () -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        guard let state = getDragState(), state.service == service else { return false }
        return true
    }

    func dropEntered(info: DropInfo) {
        guard var state = getDragState(), state.service == service else { return }
        state.overNode = targetNode
        if state.node != targetNode {
            let nextDraft = ClashNodeOrder.previewMove(state.draft, dragging: state.node, onto: targetNode)
            if nextDraft != state.draft {
                withAnimation(.easeInOut(duration: 0.16)) {
                    state.draft = nextDraft
                    setDragState(state)
                }
                return
            }
        }
        setDragState(state)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let state = getDragState(), state.service == service else { return DropProposal(operation: .forbidden) }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        commitDrop()
    }
}

/// Grid-container fallback drop delegate so dropping in the spacing between cards commits the previewed order cleanly.
@MainActor
private struct ClashNodeContainerDropDelegate: DropDelegate {
    let service: ClashService
    let getDragState: () -> ClashNodeDragState?
    let commitDrop: () -> Bool

    func validateDrop(info: DropInfo) -> Bool {
        guard let state = getDragState(), state.service == service else { return false }
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard let state = getDragState(), state.service == service else { return DropProposal(operation: .forbidden) }
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        commitDrop()
    }
}

/// Shared inline spinner for Classic (ProgressView) and Pixel (BrailleSpinner).
struct ClashInlineSpinner: View {
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            ProgressView().controlSize(.small)
        } else {
            BrailleSpinner().foregroundStyle(Look.ink2)
        }
    }
}
