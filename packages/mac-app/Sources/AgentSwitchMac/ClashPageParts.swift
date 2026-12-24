import AgentSwitchMacCore
import SwiftUI

// The Clash page's parts (docs/clash-v0.md §7.13): two levels and no more. A group has a heading that stands by itself
// (`Subscriptions`, `Nodes`, `Separate Proxies`, `Rules`, `Routing Check`); under it one card or several, and a card that is one
// of several says what it is in a band at its head (`Claude`, `OpenAI`, `Go Direct`). A system form before, where
// every block had the same small title and a paragraph under it (2026-11-11, user: 每个板块分级不太明显，容易混淆;
// 还有一堆这东西，没人会读). What a paragraph said is now a state's own line where the state is, or nothing.

// MARK: - the two levels

/// A group: its heading, then its cards.
struct ClashGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.interfaceLook) private var look

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if look.isClassic { Text(title).font(.system(size: 17, weight: .semibold)) }
                else { Text(title.uppercased()).font(.system(size: 13, weight: .bold, design: .monospaced)).tracking(1.6) }
            }
            .foregroundStyle(Look.ink)
            content
        }
        .padding(.top, 30)
    }
}

/// A card: rows one under another, a line between them. `title`: the band at its head, for a card that is one of
/// several in its group.
struct ClashCard<Trailing: View, Content: View>: View {
    var title: String?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder let content: Content
    @Environment(\.interfaceLook) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                HStack(spacing: 8) {
                    Text(title).mono(13, weight: .semibold).foregroundStyle(Look.ink)
                    Spacer(minLength: 8)
                    trailing
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Look.raised)
                .overlay(alignment: .bottom) { ClashLine() }
            }
            content
        }
        .grounded(Look.panel)
        .framed(Look.line)
        .lifted()
    }
}

extension ClashCard where Trailing == EmptyView {
    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.trailing = EmptyView()
        self.content = content()
    }
}

/// A collapsible card whose full header bar toggles its body open or closed, showing the current exit summary and
/// chevron at the trailing edge (#5186).
private struct ClashCollapsibleCard<Content: View>: View {
    let title: String
    let standing: String
    var standingColor: Color = Look.ink2
    @Binding var expanded: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 8) {
                    Text(title).mono(13, weight: .semibold).foregroundStyle(Look.ink)
                    Spacer(minLength: 8)
                    Text(standing).font(.system(size: 12)).foregroundStyle(standingColor).lineLimit(1).truncationMode(.tail)
                    LookGlyph(icon: expanded ? .chevronUp : .chevronDown, symbol: expanded ? "chevron.up" : "chevron.down", size: 11)
                        .foregroundStyle(Look.ink2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Look.raised)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Collapse" : "Expand")
            if expanded {
                ClashLine()
                content
            }
        }
        .grounded(Look.panel)
        .framed(Look.line)
        .lifted()
    }
}

private struct ClashLine: View {
    @Environment(\.interfaceLook) private var look

    var body: some View { Look.line.frame(height: look.isClassic ? 0.5 : 1) }
}

private extension View {
    /// A row of a card: its room, and the line under it (the last row's lies on the card's own edge).
    func clashRow() -> some View {
        font(.system(size: 13))
            .foregroundStyle(Look.ink)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .overlay(alignment: .bottom) { ClashLine() }
    }
}

/// `Updated        3m ago`: a name and what it is.
private struct ClashFact<Value: View>: View {
    let name: String
    @ViewBuilder let value: Value

    var body: some View {
        HStack(spacing: 8) {
            Text(name)
            Spacer(minLength: 8)
            value.foregroundStyle(Look.ink2)
        }
        .clashRow()
    }
}

private struct ClashButton: View {
    let word: String
    var role: BracketButtonStyle.Role = .normal
    let action: () -> Void

    init(_ word: String, role: BracketButtonStyle.Role = .normal, action: @escaping () -> Void) {
        self.word = word
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(action: action) { BracketLabel(word: word) }.buttonStyle(BracketButtonStyle(role: role))
    }
}

/// System spinner in Classic; monospaced Braille spinner in Pixel.
private struct ClashSpinner: View {
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            ProgressView().controlSize(.small)
        } else {
            BrailleSpinner().foregroundStyle(Look.ink2)
        }
    }
}

/// A state's sign: a dot (a square in the pixel look) in its colour.
private struct ClashMark: View {
    let color: Color
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Group { if look.isClassic { Circle().fill(color) } else { Rectangle().fill(color) } }.frame(width: 7, height: 7)
    }
}

/// Something that is not as it should be, in a line: amber.
private struct ClashNote: View {
    let text: String
    var color: Color = .waiting

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            ClashMark(color: color).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(text).font(.system(size: 13)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ClashField: View {
    let prompt: String
    @Binding var text: String
    var mono = false
    let submit: () -> Void

    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: mono ? .monospaced : .default))
            .foregroundStyle(Look.ink)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .grounded(Look.raised, radius: Look.controlRadius)
            .framed(Look.line, radius: Look.controlRadius)
            .onSubmit(submit)
    }
}

// MARK: - what is still to do

/// The page's first lines: what is still to do in Clash Verge, or that nothing is.
struct ClashStatusLines: View {
    let view: ClashView
    let error: String?
    @Environment(\.clashOnNode) private var onNode

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if view.todo.isEmpty {
                ClashNote(text: ["In Use", view.tun == true ? "TUN On" : nil, view.version.map { "mihomo \($0)" }].compactMap { $0 }.joined(separator: " · "), color: .ok)
            }
            ForEach(view.todo, id: \.self) { ClashNote(text: $0) }
            if view.found, view.source != nil, !view.active {
                if onNode {
                    // The link that hands the Clash client the subscription opens on the Mac the client runs on.
                    Text("这一步在那台 Mac 上完成：在它的 Clash 页点 Install Profile…。").font(.system(size: 12)).foregroundStyle(Look.ink2)
                } else {
                    ClashButton("Install in \(view.clientDisplayName)…", role: .primary) { if let url = URL(string: view.install) { NSWorkspace.shared.open(url) } }
                }
            }
            if let error { ClashNote(text: error, color: .failed) }
        }
        .padding(.top, 22)
    }
}

// MARK: - the subscriptions

/// One subscription (docs/clash-v0.md §10): where it comes from, when it was fetched, how often it is fetched again;
/// renamed and removed from here. Its name and what it holds are in the band at its head.
struct ClashSubscriptionCard: View {
    let subscription: ClashSubscription
    let view: ClashView
    let fetching: Bool
    let actions: ClashActions
    @State private var removing = false
    @State private var renaming = false
    @State private var name = ""
    @Environment(\.interfaceLook) private var look

    var body: some View {
        ClashCard(title: subscription.name) {
            Text(([ClashText.nodes(subscription.nodes)] + [subscription.traffic.map { ClashText.traffic($0) }].compactMap { $0 }).joined(separator: " · "))
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(Look.ink2).lineLimit(1)
        } content: {
            ClashFact(name: "From") { Text(subscription.origin).lineLimit(1) }
            HStack(spacing: 10) {
                Text("Updated")
                Spacer(minLength: 8)
                if fetching { ClashSpinner() }
                Text(TimeText.moment(Date(timeIntervalSince1970: subscription.updatedAt / 1000))).foregroundStyle(Look.ink2)
                ClashButton("Update Now") { actions.update(subscription.id) }.disabled(fetching)
            }
            .clashRow()
            if let error = subscription.error { ClashNote(text: "更新失败：\(error)，沿用旧版。").clashRow() }
            ForEach(subscription.providers.filter { $0.error != nil }, id: \.name) { set in
                ClashNote(text: "节点集 \(set.name) 没有取到：\(set.error ?? "")。").clashRow()
            }
            HStack {
                Text("Auto Update")
                Spacer(minLength: 8)
                let hoursChoice = Binding(get: { subscription.hours }, set: { actions.setHours(subscription.id, $0) })
                if look.isClassic {
                    Picker("", selection: hoursChoice) {
                        ForEach(ClashSettings.updateHours, id: \.self) { hours in Text(ClashText.interval(hours: hours)).tag(hours) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                } else {
                    PixelDropdownMenu(options: ClashSettings.updateHours.map { (title: ClashText.interval(hours: $0), value: $0) },
                                      selection: hoursChoice, minWidth: 74)
                }
            }
            .clashRow()
            HStack(spacing: 14) {
                // A service that knows of one subscription alone has no name to give it.
                if view.keepsSeveral { ClashButton("Rename…") { name = subscription.name; renaming = true } }
                Spacer()
                ClashButton("Remove…", role: .destructive) { removing = true }
            }
            .disabled(fetching)
            .clashRow()
        }
        .confirmationDialog("Remove “\(subscription.name)” from AgentSwitch?", isPresented: $removing) {
            Button("Remove", role: .destructive) { actions.remove(subscription.id) }
        } message: {
            Text(view.listed.count > 1 ? "它的节点会从 Clash 的分组里拿掉；为 Claude、OpenAI、Grok、Antigravity 选的节点里属于它的也一并去掉。"
                 : "\(view.clientDisplayName) 会继续用它上次取到的那一份，直到你在客户端里切走或删掉 AgentSwitch 订阅。")
        }
        .alert("Rename Subscription", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Rename") {
                let next = name.trimmingCharacters(in: .whitespaces)
                if !next.isEmpty, next != subscription.name { actions.rename(subscription.id, next) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// One more subscription: a link, a file, or one of Clash Verge's own. With a service that knows of one subscription
/// alone, what is given takes the place of the one there is.
struct ClashAddCard: View {
    let view: ClashView
    let fetching: Bool
    let actions: ClashActions
    @State private var link = ""

    private var first: Bool { view.source == nil }

    var body: some View {
        ClashCard(title: first ? nil : (view.keepsSeveral ? "Add Subscription" : "Replace Subscription")) {
            if fetching { ClashSpinner() }
        } content: {
            HStack(spacing: 10) {
                ClashField(prompt: "Subscription Link", text: $link, submit: use)
                ClashButton(first || view.keepsSeveral ? "Add" : "Use", role: first ? .primary : .normal, action: use).disabled(fetching || link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .clashRow()
            HStack(spacing: 14) {
                ClashButton("Choose File…", action: actions.chooseFile)
                Menu {
                    ForEach(view.profiles) { profile in Button(profile.name) { actions.importFrom(profile.uid) } }
                } label: { BracketLabel(word: "Import from Clash Verge") }
                .menuStyle(.borderlessButton)
                .tint(Look.ink)
                .fixedSize()
                .disabled(view.profiles.isEmpty)
                Spacer()
                if fetching && first { ClashSpinner() }
            }
            .disabled(fetching)
            .clashRow()
        }
    }

    private func use() {
        let text = link.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !fetching else { return }
        link = ""
        actions.useLink(text)
    }
}

/// How what is made of the subscriptions reaches Clash Verge: when it last fetched it, whether AgentSwitch loads a
/// change itself, the default group's name.
struct ClashDeliveryCard: View {
    let view: ClashView
    let actions: ClashActions

    var body: some View {
        ClashCard(title: view.clientDisplayName) {
            if let fetched = view.fetchedAt {
                ClashFact(name: "\(view.clientDisplayName) Fetched") { Text(TimeText.moment(Date(timeIntervalSince1970: fetched / 1000))) }
            }
            ClashSwitch(title: "Apply Changes at Once", detail: "订阅有改动时由 AgentSwitch 直接让内核载入，不等 Clash 客户端定时刷新", isOn: setting(\.applyNow))
            if let group = view.defaultGroup, !view.ownRules {
                ClashSwitch(title: "Rename “\(group)” to Manual", detail: nil, isOn: setting(\.renameDefault))
            }
        }
    }

    private func setting(_ path: WritableKeyPath<ClashSettings, Bool>) -> Binding<Bool> {
        Binding(get: { view.settings[keyPath: path] }, set: { value in
            var next = view.settings
            next[keyPath: path] = value
            actions.save(next)
        })
    }
}

// MARK: - for phones

/// The subscription for a phone's Clash or Stash (docs/clash-v0.md §12): whether it is offered, and the address at
/// each of this Mac's addresses a phone can reach — copied, or shown as a code the phone's camera reads.
struct ClashPhoneCard: View {
    let phone: ClashPhone
    let actions: ClashActions
    @State private var shown: ClashPhone.Link?
    @State private var renewing = false

    var body: some View {
        ClashCard(title: "Phones") {
            ClashSwitch(title: "Serve to Stash and Clash", detail: nil, isOn: Binding(get: { phone.on }, set: { actions.setPhone($0) }))
            if let problem = phone.problem { ClashNote(text: problem).clashRow() }
            ForEach(phone.links) { link in
                HStack(spacing: 8) {
                    Text(link.title)
                    Text(link.host).mono(12).foregroundStyle(Look.ink2).textSelection(.enabled)
                    Spacer(minLength: 8)
                    ClashButton("QR Code") { shown = link }
                        .popover(isPresented: Binding(get: { shown == link }, set: { if !$0 { shown = nil } }), arrowEdge: .bottom) { ClashPhoneCode(link: link) }
                    ClashButton("Copy Link") { _ = SensitiveClipboard.copy(link.url, shared: true) }
                }
                .clashRow()
            }
            if phone.on, phone.listening {
                HStack(spacing: 8) {
                    Spacer(minLength: 8)
                    ClashButton("New Link…") { renewing = true }
                }
                .clashRow()
            }
        }
        .confirmationDialog("New Link", isPresented: $renewing) {
            Button("New Link", role: .destructive) { actions.renewPhone() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("原来的链接立即失效，已导入的手机需要重新导入。") }
    }
}

/// The link as a code: `clash://install-config?url=…`, which a phone's camera opens Stash or Clash with.
private struct ClashPhoneCode: View {
    let link: ClashPhone.Link

    var body: some View {
        VStack(spacing: 10) {
            if let code = QRCodeRenderer.image(for: link.install) {
                Image(decorative: code, scale: 1).interpolation(.none).resizable().frame(width: 240, height: 240).padding(10).background(Color.white)
            }
            Text("\(link.title) · \(link.host)").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .padding(16)
    }
}

// MARK: - every node

/// Every node of every subscription in one table (docs/clash-v0.md §10): which subscription each is of, how long it
/// takes to answer, and a box that leaves it out of everything when it is cleared.
struct ClashNodesCard: View {
    let view: ClashView
    let delays: [String: Int?]
    let testing: Bool
    let actions: ClashActions
    /// The subscription shown alone; "": all of them.
    @State private var only = ""
    @State private var search = ""
    @Environment(\.interfaceLook) private var look

    private var table: [ClashNode] { view.table ?? [] }
    private var names: [String: String] { Dictionary(uniqueKeysWithValues: view.listed.map { ($0.id, $0.name) }) }
    private var several: Bool { view.listed.count > 1 }
    private var shown: [ClashNode] { ClashText.filtered(table, subscription: only.isEmpty || names[only] == nil ? nil : only, search: search) }

    var body: some View {
        ClashCard {
            HStack(spacing: 10) {
                if several {
                    if look.isClassic {
                        Picker("", selection: $only) {
                            Text("All Subscriptions").tag("")
                            ForEach(view.listed) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                    } else {
                        PixelDropdownMenu(options: [(title: "All Subscriptions", value: "")] + view.listed.map { (title: $0.name, value: $0.id) },
                                          selection: $only, minWidth: 148)
                    }
                }
                ClashField(prompt: "Search", text: $search, submit: {})
                Text(ClashText.nodeCount(shown: shown.count, off: table.filter(\.off).count)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Look.ink2).fixedSize()
                if testing { ClashSpinner() }
                ClashButton("Test All", action: actions.testAll).disabled(testing || !view.running)
            }
            .clashRow()
            if !view.ownRules, !several {
                Text("停用单个节点需要先打开 Only My Rules：订阅自带的分组里去不掉单个节点。").font(.system(size: 12)).foregroundStyle(Look.ink2).clashRow()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(shown) { node in
                        HStack(spacing: 8) {
                            Button { actions.setNodeOff(node.name, !node.off) } label: {
                                LookChoice(on: !node.off, multi: true, size: 12).foregroundStyle(node.off ? Look.ink2 : Color.signal)
                            }
                            .buttonStyle(.plain)
                            .disabled(!view.ownRules && !node.off)
                            .help(node.off ? "Use This Node" : "Leave This Node Out")
                            Text(node.name).lineLimit(1).foregroundStyle(node.off ? Look.faint : Look.ink)
                            Spacer(minLength: 8)
                            if several { Text(names[node.sub] ?? "").font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(1) }
                            Text(node.type).mono(11.5).foregroundStyle(Look.faint).frame(width: 78, alignment: .trailing)
                            let delay = ClashText.delay(delays[node.name])
                            Text(delay).monospacedDigit().foregroundStyle(delay == "Timeout" ? Color.waiting : Look.ink2).frame(width: 64, alignment: .trailing)
                        }
                        .clashRow()
                    }
                }
            }
            .frame(height: min(CGFloat(max(shown.count, 1)) * 38, 342))
            if shown.isEmpty { Text(table.isEmpty ? "No Nodes" : "No Matches").font(.system(size: 12)).foregroundStyle(Look.ink2).clashRow() }
        }
    }
}

/// A switch on a row: its name, a line about it where one is needed, the switch at the row's end.
private struct ClashSwitch<Trailing: View>: View {
    let title: String
    let detail: String?
    @Binding var isOn: Bool
    var held = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.system(size: 11.5)).foregroundStyle(Look.ink2).monospacedDigit().fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            trailing
            Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(held)
        }
        .clashRow()
    }
}

private extension ClashSwitch where Trailing == EmptyView {
    init(title: String, detail: String?, isOn: Binding<Bool>, held: Bool = false) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
        self.held = held
        self.trailing = EmptyView()
    }
}

// MARK: - a service's nodes

struct ClashServiceCard: View {
    let service: ClashService
    let view: ClashView
    let delays: [String: Int?]
    let testing: Bool
    let actions: ClashActions

    @State private var expanded: Bool
    @State private var search = ""
    @State private var adding = false
    private var nodes: [String] { view.settings[service].nodes }
    private var state: ClashServiceState? { view.state(service) }
    private var live: Bool { state?.live ?? false }
    /// Chosen for another subscription, none of them in this one: as good as none chosen.
    private var allGone: Bool { !nodes.isEmpty && nodes.allSatisfy { state?.missing.contains($0) ?? false } }

    init(service: ClashService, view: ClashView, delays: [String: Int?], testing: Bool, initiallyExpanded: Bool = true, actions: ClashActions) {
        self.service = service
        self.view = view
        self.delays = delays
        self.testing = testing
        self.actions = actions
        _expanded = State(initialValue: initiallyExpanded)
    }

    private var shownNodes: [String] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? nodes : nodes.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        ClashCollapsibleCard(title: service.title, standing: standing, standingColor: allGone ? Color.waiting : Look.ink2, expanded: $expanded) {
            if let state, state.live {
                HStack(spacing: 8) {
                    ClashRadio(chosen: state.automatic) { actions.select(service, nil) }
                    Text("Automatic")
                    Spacer()
                    Text(state.autoNow.map { "→ \($0)" } ?? "").foregroundStyle(Look.ink2).lineLimit(1)
                }
                .clashRow()
            }
            if nodes.count > 8 {
                ClashField(prompt: "Search Nodes", text: $search, submit: {}).clashRow()
            }
            if !nodes.isEmpty {
                if shownNodes.isEmpty {
                    Text("No Matches").font(.system(size: 12)).foregroundStyle(Look.ink2).clashRow()
                } else if shownNodes.count > 8 {
                    ScrollView {
                        LazyVStack(spacing: 0) { nodeRows }
                    }
                    .frame(height: 340)
                } else {
                    nodeRows
                }
            }
            if allGone { ClashNote(text: "选的节点在现在这个订阅里都没有了，此服务流量将被拒绝，请重新选择节点。").clashRow() }
            HStack(spacing: 14) {
                // Several at once (user #256: 挑选代理节点的时候应该可以多选): a list to tick, then added together.
                Button { adding = true } label: { BracketLabel(word: "Add Nodes…") }
                    .buttonStyle(.plain)
                    .disabled(view.nodes.allSatisfy { nodes.contains($0) })
                Spacer()
                if testing { ClashSpinner() }
                ClashButton("Test") { actions.test(service, false) }.disabled(testing || nodes.isEmpty || !view.running)
            }
            .clashRow()
        }
        .sheet(isPresented: $adding) {
            ClashAddNodesSheet(title: "Add Nodes to \(service.title)", candidates: view.nodes.filter { !nodes.contains($0) }, delays: delays,
                               testing: testing, testAll: { actions.test(service, true) }) { picked in change { $0.append(contentsOf: picked) } }
        }
    }

    @ViewBuilder
    private var nodeRows: some View {
        ForEach(shownNodes, id: \.self) { node in
            ClashNodeRow(node: node, gone: state?.missing.contains(node) ?? false, delay: ClashText.delay(delays[node]),
                         chosen: live ? state?.now == node : nil, first: node == nodes.first, last: node == nodes.last,
                         pick: { actions.select(service, node) }, move: { by in move(node, by: by) }, remove: { change { $0.removeAll { $0 == node } } })
                .clashRow()
        }
    }

    /// Where the card stands, at its head's end: nothing chosen, not in Clash yet, or what its group uses now.
    private var standing: String {
        if nodes.isEmpty { return "Follows the Subscription" }
        if allGone { return "Gone" }
        guard let state, state.live else { return "Not in Clash Yet" }
        return state.automatic ? (state.autoNow ?? "Automatic") : (state.now ?? "")
    }

    private func move(_ node: String, by: Int) {
        change { list in
            guard let i = list.firstIndex(of: node), list.indices.contains(i + by) else { return }
            list.swapAt(i, i + by)
        }
    }

    private func change(_ edit: (inout [String]) -> Void) {
        var next = view.settings
        edit(&next[service].nodes)
        if next != view.settings { actions.save(next) }
    }
}

/// A chosen node: where it stands (moved by its arrows), how long it took, whether the group uses it.
private struct ClashNodeRow: View {
    let node: String
    let gone: Bool
    let delay: String
    /// nil: the core does not have this service's groups, so nothing can be picked yet.
    let chosen: Bool?
    let first: Bool
    let last: Bool
    let pick: () -> Void
    let move: (Int) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let chosen { ClashRadio(chosen: chosen, action: pick) }
            Text(node).lineLimit(1)
            if gone { Text("Gone").mono(11.5).foregroundStyle(Color.waiting).help("订阅里已经没有这个节点。") }
            Spacer()
            Text(delay).monospacedDigit().foregroundStyle(delay == "Timeout" ? Color.waiting : Look.ink2)
            Group {
                Button { move(-1) } label: { LookGlyph(icon: .chevronUp, symbol: "chevron.up", size: 11) }.disabled(first).help("Move Up")
                Button { move(1) } label: { LookGlyph(icon: .chevronDown, symbol: "chevron.down", size: 11) }.disabled(last).help("Move Down")
                Button(action: remove) { LookGlyph(icon: .close, symbol: "minus.circle", size: 11) }.help("Remove")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Look.ink2)
        }
    }
}

/// Nodes ticked in a list and added together (user #256): searched by name, each with how long it took when every
/// node was tried; `Add n Nodes` adds them in the list's order.
struct ClashAddNodesSheet: View {
    let title: String
    let candidates: [String]
    let delays: [String: Int?]
    let testing: Bool
    let testAll: () -> Void
    let add: ([String]) -> Void
    @State private var picked: Set<String> = []
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    private var shown: [String] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? candidates : candidates.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            HStack(spacing: 8) {
                TextField("Search", text: $search).textFieldStyle(.roundedBorder)
                Button("Test All Nodes", action: testAll).disabled(testing)
                if testing { ClashSpinner() }
            }
            HStack {
                Button(shown.allSatisfy { picked.contains($0) } && !shown.isEmpty ? "Deselect All" : "Select All") {
                    if shown.allSatisfy({ picked.contains($0) }) { picked.subtract(shown) } else { picked.formUnion(shown) }
                }
                .buttonStyle(.link).disabled(shown.isEmpty)
                Spacer()
                Text("\(picked.count) of \(candidates.count) selected").font(.system(size: 12)).foregroundStyle(Look.ink2)
            }
            List(shown, id: \.self) { node in
                Toggle(isOn: Binding(get: { picked.contains(node) }, set: { if $0 { picked.insert(node) } else { picked.remove(node) } })) {
                    HStack {
                        Text(node).lineLimit(1)
                        Spacer()
                        let delay = ClashText.delay(delays[node])
                        Text(delay).monospacedDigit().foregroundStyle(delay == "Timeout" ? Color.waiting : Look.ink2)
                    }
                }
                .toggleStyle(.checkbox)
            }
            .frame(minHeight: 260)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(picked.count == 1 ? "Add 1 Node" : "Add \(picked.count) Nodes") {
                    add(candidates.filter { picked.contains($0) })
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(picked.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460, height: 520)
    }
}

// MARK: - AgentSwitch's own Manual group

/// With only AgentSwitch's rules, everything else goes by its `Manual` group (user #300: manual分组也应该可以让我选择
/// 节点): its automatic choice and every node, one picked as in Clash Verge's own list — at once, no file changed.
struct ClashManualCard: View {
    let manual: ClashManual
    let running: Bool
    let delays: [String: Int?]
    let testing: Bool
    let actions: ClashActions
    @State private var expanded: Bool
    @State private var search = ""

    init(manual: ClashManual, running: Bool, delays: [String: Int?], testing: Bool, initiallyExpanded: Bool = true, actions: ClashActions) {
        self.manual = manual
        self.running = running
        self.delays = delays
        self.testing = testing
        self.actions = actions
        _expanded = State(initialValue: initiallyExpanded)
    }

    private var shown: [String] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? manual.nodes : manual.nodes.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        ClashCollapsibleCard(title: "Manual", standing: standing, expanded: $expanded) {
            if !manual.live {
                ClashNote(text: running ? "Clash 客户端还没用上 AgentSwitch 的 Manual 分组：在客户端里更新一次 AgentSwitch 订阅后就能在这里选。" : "Clash 客户端没有在运行。").clashRow()
            } else {
                Button { actions.selectManual(nil) } label: {
                    HStack(spacing: 8) {
                        LookChoice(on: manual.automatic, multi: false, size: 12)
                            .foregroundStyle(manual.automatic ? Color.signal : Look.ink2)
                        Text("Automatic")
                        Spacer(minLength: 8)
                        Text(manual.autoNow.map { "→ \($0)" } ?? "").foregroundStyle(Look.ink2).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clashRow()
                if manual.nodes.count > 8 {
                    ClashField(prompt: "Search Nodes", text: $search, submit: {}).clashRow()
                }
                if shown.isEmpty {
                    Text("No Matches").font(.system(size: 12)).foregroundStyle(Look.ink2).clashRow()
                } else if shown.count > 8 {
                    ScrollView {
                        LazyVStack(spacing: 0) { rows }
                    }
                    .frame(height: 340)
                } else {
                    rows
                }
                HStack(spacing: 14) {
                    ClashButton("Test All Nodes") { actions.testAll() }.disabled(testing)
                    Spacer()
                    if testing { ClashSpinner() }
                }
                .clashRow()
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        ForEach(Array(shown.enumerated()), id: \.offset) { _, node in
            Button { actions.selectManual(node) } label: {
                HStack(spacing: 8) {
                    LookChoice(on: manual.now == node, multi: false, size: 12)
                        .foregroundStyle(manual.now == node ? Color.signal : Look.ink2)
                    Text(node).lineLimit(1)
                    Spacer(minLength: 8)
                    let delay = ClashText.delay(delays[node])
                    Text(delay).monospacedDigit().foregroundStyle(delay == "Timeout" ? Color.waiting : Look.ink2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clashRow()
        }
    }

    /// At the head's end: what it uses now.
    private var standing: String {
        guard manual.live else { return running ? "Not in Clash Yet" : "" }
        return manual.automatic ? (manual.autoNow ?? "Automatic") : (manual.now ?? "")
    }
}

/// Any live `Selector` group from the running core outside the per-service groups and AgentSwitch's `Manual`:
/// subscription `Manual` when `Only My Rules` is off, or any custom manual group (#5045).
struct ClashSelectorGroupCard: View {
    let group: ClashSelectorGroup
    let delays: [String: Int?]
    let testing: Bool
    let canTest: Bool
    let actions: ClashActions
    @State private var expanded: Bool
    @State private var search = ""

    init(group: ClashSelectorGroup, delays: [String: Int?], testing: Bool, canTest: Bool, initiallyExpanded: Bool = true, actions: ClashActions) {
        self.group = group
        self.delays = delays
        self.testing = testing
        self.canTest = canTest
        self.actions = actions
        _expanded = State(initialValue: initiallyExpanded)
    }

    private var shown: [String] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? group.members : group.members.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        ClashCollapsibleCard(title: group.name, standing: group.now ?? "", expanded: $expanded) {
            if group.members.count > 8 {
                ClashField(prompt: "Search Nodes", text: $search, submit: {}).clashRow()
            }
            if shown.isEmpty {
                Text("No Matches").font(.system(size: 12)).foregroundStyle(Look.ink2).clashRow()
            } else if shown.count > 8 {
                ScrollView {
                    LazyVStack(spacing: 0) { rows }
                }
                .frame(height: 340)
            } else {
                rows
            }
            if canTest {
                HStack(spacing: 14) {
                    ClashButton("Test All Nodes") { actions.testAll() }.disabled(testing)
                    Spacer()
                    if testing { ClashSpinner() }
                }
                .clashRow()
            }
        }
    }

    @ViewBuilder
    private var rows: some View {
        ForEach(Array(shown.enumerated()), id: \.offset) { _, member in
            Button { actions.selectGroup(group.name, member) } label: {
                HStack(spacing: 8) {
                    LookChoice(on: group.now == member, multi: false, size: 12)
                        .foregroundStyle(group.now == member ? Color.signal : Look.ink2)
                    Text(member).lineLimit(1)
                    Spacer(minLength: 8)
                    let delay = ClashText.delay(delays[member])
                    Text(delay).monospacedDigit().foregroundStyle(delay == "Timeout" ? Color.waiting : Look.ink2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clashRow()
        }
    }
}

private struct ClashRadio: View {
    let chosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            LookChoice(on: chosen, multi: false, size: 12).foregroundStyle(chosen ? Color.signal : Look.ink2)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - the rules

struct ClashRulesCard: View {
    let view: ClashView
    let actions: ClashActions

    var body: some View {
        ClashCard {
            // With several subscriptions the groups and rules are AgentSwitch's alone (§10): on, and not to be turned off.
            if view.together == true {
                ClashSwitch(title: "Only My Rules", detail: "有多份订阅时，分组和规则都由 AgentSwitch 生成", isOn: .constant(true), held: true)
            } else {
                ClashSwitch(title: "Only My Rules", detail: view.settings.ownRules ? "订阅的分组和规则都不用了，只留它的节点" : "订阅自己的分组和规则排在这些后面", isOn: setting(\.ownRules))
            }
            ForEach(ClashTemplate.allCases, id: \.self) { template in
                // The domestic template is on while only these rules are: without it everything at home goes by Manual.
                let held = template == .domestic && view.ownRules
                ClashSwitch(title: template.title, detail: detail(template), isOn: Binding(get: { held || view.settings.templates[template].on }, set: { on in
                    var next = view.settings
                    next.templates[template].on = on
                    actions.save(next)
                }), held: held) { ClashButton("Edit…") { actions.edit(template) } }
            }
            ClashSwitch(title: "DNS", detail: view.dns.custom ? "Edited" : "Template", isOn: setting(\.dns.on)) { ClashButton("Edit…", action: actions.editDNS) }
            if view.dns.on, view.dns.overridden {
                ClashNote(text: "\(view.clientDisplayName) 自己的“DNS 覆写”开着：内核用的是它那一份，这里的 DNS 不起作用。").clashRow()
            }
        }
    }

    private func setting(_ path: WritableKeyPath<ClashSettings, Bool>) -> Binding<Bool> {
        Binding(get: { view.settings[keyPath: path] }, set: { on in
            var next = view.settings
            next[keyPath: path] = on
            actions.save(next)
        })
    }

    private func detail(_ template: ClashTemplate) -> String? {
        guard let state = view.state(template) else { return nil }
        return ClashText.rules(state.count) + (state.custom ? " · Edited" : "")
    }
}

struct ClashDirectCard: View {
    let view: ClashView
    let actions: ClashActions
    @State private var address = ""

    var body: some View {
        ClashCard(title: "Go Direct") {
            ForEach(view.settings.direct, id: \.self) { item in
                HStack {
                    Text(item).code(12.5)
                    Spacer()
                    Button { change { $0.removeAll { $0 == item } } } label: { LookGlyph(icon: .close, symbol: "minus.circle", size: 11) }.buttonStyle(.plain).foregroundStyle(Look.ink2).help("Remove")
                }
                .clashRow()
            }
            HStack(spacing: 10) {
                ClashField(prompt: "IP or Host", text: $address, mono: true, submit: add)
                ClashButton("Add", action: add).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .clashRow()
        }
    }

    private func add() {
        let item = address.trimmingCharacters(in: .whitespaces)
        guard !item.isEmpty else { return }
        address = ""
        change { if !$0.contains(item) { $0.append(item) } }
    }

    private func change(_ edit: (inout [String]) -> Void) {
        var next = view.settings
        edit(&next.direct)
        if next != view.settings { actions.save(next) }
    }
}

// MARK: - the routing check

/// Whether each kind of traffic goes where its rule sends it, seen on the running core (docs/clash-v0.md §7.9).
struct ClashCheckCard: View {
    let rows: [ClashCheckRow]?
    let checking: Bool
    let actions: ClashActions

    var body: some View {
        ClashCard {
            ForEach(rows ?? []) { row in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    LookGlyph(icon: row.ok == true ? .check : row.ok == false ? .close : .clock,
                              symbol: row.ok == true ? "checkmark.circle" : row.ok == false ? "xmark.circle" : "circle.dotted", size: 12)
                        .foregroundStyle(row.ok == true ? Color.ok : row.ok == false ? Color.failed : Look.faint)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.title)
                            Text(row.host).foregroundStyle(Look.ink2)
                            Spacer()
                            if let seen = row.seen { Text(seen).monospacedDigit().foregroundStyle(Look.ink2) }
                        }
                        Text(row.route).font(.system(size: 12)).foregroundStyle(Look.ink2).lineLimit(2)
                        if let problem = row.problem { Text(problem).font(.system(size: 12)).foregroundStyle(Color.failed) }
                    }
                }
                .clashRow()
            }
            HStack(spacing: 10) {
                ClashButton(rows == nil ? "Check Routing" : "Check Again", action: actions.check).disabled(checking)
                if checking { ClashSpinner() }
                Spacer()
            }
            .clashRow()
        }
    }
}

// MARK: - Controller Connection (v1.5.36 Diagnostics)

/// Shows detected Mihomo/Clash controller info and allows configuring a custom loopback HTTP controller override
/// (`PUT /clash/controller`, v1.5.36). Never exposes any secret.
struct ClashControllerCard: View {
    let view: ClashView
    let saving: Bool
    let error: String?
    let onSave: (String?, String??) async -> Bool

    @State private var addressInput = ""
    @State private var secretInput = ""
    @State private var clearSecret = false
    @State private var localValidationError: String?
    @State private var seeded = false
    @Environment(\.interfaceLook) private var look

    private var info: ClashControllerInfo? { view.controller }

    var body: some View {
        ClashCard(title: "Controller Connection") {
            HStack(spacing: 6) {
                ClashMark(color: view.running ? .ok : .failed)
                Text(view.running ? "Connected" : "Not Running")
                    .font(.system(size: 12))
                    .foregroundStyle(view.running ? Color.ok : Color.failed)
            }
        } content: {
            ClashFact(name: "Client") {
                Text([view.clientDisplayName, view.version].compactMap { $0 }.joined(separator: " · "))
                    .monospacedDigit()
            }
            ClashFact(name: "Discovery") {
                Text(info?.custom == true ? "Custom Override" : "Auto-Detected")
            }
            ClashFact(name: "Address") {
                Text(info?.address ?? "—")
                    .font(.system(size: 12.5, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if info == nil {
                ClashNote(text: "Custom controller override requires Daemon v1.5.36 or newer.", color: Look.ink2).clashRow()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Custom Loopback HTTP Controller")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Look.ink)
                Text("Leave empty or click Reset to Auto for automatic discovery (Clash Verge, Mihomo Party, FlClash, ClashX Meta). Non-loopback hosts and Unix sockets are rejected.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Look.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                ClashField(prompt: "http://127.0.0.1:9090", text: $addressInput, mono: true, submit: save)
                    .disabled(saving)
                    .onChange(of: addressInput) { _, _ in localValidationError = nil }
                HStack(spacing: 8) {
                    SecureField(info?.hasSecret == true ? "Secret saved (leave blank to keep)" : "Secret (optional)", text: $secretInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(Look.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .grounded(Look.raised, radius: Look.controlRadius)
                        .framed(Look.line, radius: Look.controlRadius)
                        .disabled(saving || clearSecret)
                        .onSubmit(save)
                    if info?.hasSecret == true {
                        Toggle("Clear Secret", isOn: $clearSecret)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                            .foregroundStyle(Look.ink2)
                            .fixedSize()
                            .disabled(saving)
                    }
                }
                if let msg = localValidationError ?? error {
                    ClashNote(text: msg, color: .failed)
                }
                HStack(spacing: 10) {
                    ClashButton("Save & Probe", role: .primary, action: save)
                        .disabled(saving || addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    ClashButton("Reset to Auto", action: resetToAuto)
                        .disabled(saving || (info?.custom != true && addressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                    if saving { ClashSpinner() }
                    Spacer()
                }
            }
            .clashRow()
        }
        .onAppear { seedIfNeeded() }
        .onChange(of: view.controller) { _, next in
            if let next, next.custom, let addr = next.address, !seeded {
                addressInput = addr
                seeded = true
            }
            if next?.hasSecret == false { clearSecret = false }
        }
    }

    private func seedIfNeeded() {
        guard !seeded else { return }
        seeded = true
        if info?.custom == true, let addr = info?.address {
            addressInput = addr
        }
    }

    private func save() {
        guard !saving else { return }
        let trimmed = addressInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let invalid = ClashText.validateLoopbackAddress(trimmed) {
            localValidationError = invalid
            return
        }
        localValidationError = nil
        let secretParam: String??
        if clearSecret {
            secretParam = .some(nil)
        } else if !secretInput.isEmpty {
            secretParam = .some(secretInput)
        } else {
            secretParam = nil // omit key to preserve saved secret
        }
        Task {
            if await onSave(trimmed, secretParam) {
                secretInput = ""
                clearSecret = false
            }
        }
    }

    private func resetToAuto() {
        guard !saving else { return }
        localValidationError = nil
        Task {
            if await onSave(nil, .some(nil)) {
                addressInput = ""
                secretInput = ""
                clearSecret = false
            }
        }
    }
}
