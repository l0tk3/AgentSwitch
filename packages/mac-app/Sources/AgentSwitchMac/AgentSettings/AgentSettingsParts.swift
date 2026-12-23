import AgentSwitchMacCore
import SwiftUI

/// Node switcher in a settings header/toolbar, shown when paired nodes exist or a remote node is selected.
struct SettingsNodePicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Binding var node: String?

    var body: some View {
        let choice = Binding(get: { node ?? "" }, set: { node = $0.isEmpty ? nil : $0 })
        let listed = model.nodes.nodes.map { ($0.name + ($0.state == .online ? "" : " · Offline"), $0.id) }
        let extra = node.flatMap { id in listed.contains(where: { $0.1 == id }) ? nil : (id, id) }
        let options = [("This Mac", "")] + listed + (extra.map { [$0] } ?? [])
        if options.count > 1 || node != nil {
            if look.isClassic {
                Picker("Node", selection: choice) { ForEach(options, id: \.1) { Text($0.0).tag($0.1) } }.pickerStyle(.menu).fixedSize().help("Node")
            } else {
                PixelDropdownMenu(options: options.map { (title: $0.0, value: $0.1) }, selection: choice, minWidth: 130).help("Node")
            }
        }
    }
}

/// The node whose agents are shown: a menu in the header, there when there is another node to pick.
struct AgentsNodePicker: View {
    let state: AgentSettingsState

    var body: some View {
        SettingsNodePicker(node: Binding(get: { state.node }, set: { state.pick($0) }))
    }
}

/// The `›` of a row that opens a page.
struct SettingsChevron: View {
    @Environment(\.interfaceLook) private var look
    var body: some View {
        LookGlyph(icon: .chevronRight, symbol: "chevron.right", size: 12)
            .foregroundStyle(look.isClassic ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Look.faint))
            .accessibilityHidden(true)
    }
}

/// A row's two lines: what it is, and under it what it is set to.
struct SettingsTwoLines: View {
    let title: String
    let detail: String?
    init(_ title: String, _ detail: String?) { self.title = title; self.detail = detail }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).mono12().fixedSize(horizontal: false, vertical: true)
            if let detail { Text(detail).settingsDetail().fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// A row with something to do at its end.
struct SettingsActionRow<Trailing: View>: View {
    let title: String
    let detail: String?
    let trailing: Trailing
    init(_ title: String, _ detail: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.detail = detail
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            SettingsTwoLines(title, detail)
            Spacer(minLength: 12)
            // The buttons alone are small: on the whole row the system's font shrinks with it.
            HStack(spacing: 10) { trailing }.controlSize(.small)
        }
        .padding(.vertical, 1)
    }
}

/// A field of a form laid out by hand: its name in a column, the field beside it.
struct SettingsField<Content: View>: View {
    let name: String
    let content: Content
    init(_ name: String, @ViewBuilder content: () -> Content) { self.name = name; self.content = content() }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name).mono12().frame(width: 92, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A menu that looks like the buttons beside it: bordered, with an arrow.
struct SettingsMenu<Content: View>: View {
    let title: String
    let content: Content
    @Environment(\.interfaceLook) private var look
    @Environment(\.isEnabled) private var enabled
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        if look.isClassic {
            Menu(title) { content.menuItemStyle() }.fixedSize()
        } else {
            // A menu draws its own label: ours lies over it and lets the clicks through, as PixelDropdownMenu's does.
            HStack(spacing: 8) {
                Text(title).font(.system(size: 11, design: .monospaced)).foregroundStyle(Look.ink)
                PixelIconView(icon: .chevronDown, color: Look.ink2)
            }
            .padding(.horizontal, 8).frame(height: 22)
            .background(Look.ground)
            .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
            .allowsHitTesting(false).accessibilityHidden(true)
            .background {
                Menu { content.menuItemStyle() } label: { Text("").frame(maxWidth: .infinity, maxHeight: .infinity) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).accessibilityLabel(title)
            }
            .fixedSize()
            .opacity(enabled ? 1 : 0.4)
        }
    }
}

extension View {
    /// Of what a menu holds: its items plain. The pixel look's own buttons (`[ Save ]`) and switches, taken over from the
    /// page, would leave a button its first piece alone, `[`, and take a choice apart into several items.
    func menuItemStyle() -> some View { buttonStyle(.automatic).toggleStyle(.automatic).labelStyle(.automatic) }
}

/// A choice between a few words, each as wide as it is long.
struct SettingsSegments<Value: Hashable>: View {
    let name: String
    let options: [(title: String, value: Value)]
    @Binding var selection: Value
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Picker(name, selection: $selection) { ForEach(options, id: \.value) { Text($0.title).tag($0.value) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
        } else {
            PixelSegmentedSwitch(options: options, selection: $selection, segmentWidth: CGFloat(options.map(\.title.count).max() ?? 8) * 7 + 20)
                .accessibilityElement(children: .contain).accessibilityLabel(name)
        }
    }
}

/// What went wrong, in a row of its own.
struct SettingsProblem: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { SaidText(text).font(.callout).foregroundStyle(Color.failed).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
}

/// A reason from the service, another node or the system: in English, the words it came with in the tooltip.
struct SaidText: View {
    let said: SettingsSaid
    init(_ raw: String) { said = SettingsSaid(raw) }
    init(_ said: SettingsSaid) { self.said = said }
    var body: some View { Text(said.text).help(said.original ?? "") }
}

/// A health check's word, coloured.
struct ProfileHealthWord: View {
    let health: ProfileHealth
    var body: some View { Text(health.title).mono(12).foregroundStyle(Self.color(health)) }
    static func color(_ health: ProfileHealth) -> Color {
        switch health.status {
        case "healthy": .ok
        case "unhealthy": .failed
        case "warning": .waiting
        default: .secondary
        }
    }
}

extension View {
    /// A field in a settings card: the system's rounded one, or a square one.
    func settingsFieldBox() -> some View { modifier(SettingsFieldBox()) }
}

private struct SettingsFieldBox: ViewModifier {
    @Environment(\.interfaceLook) private var look
    func body(content: Content) -> some View {
        if look.isClassic {
            content.labelsHidden().textFieldStyle(.roundedBorder)
        } else {
            content.labelsHidden().textFieldStyle(.plain).font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink)
                .padding(.horizontal, 8).frame(height: 24)
                .background(Look.ground)
                .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
        }
    }
}

private struct SettingsText: ViewModifier {
    let detail: Bool
    @Environment(\.interfaceLook) private var look
    func body(content: Content) -> some View {
        switch (look.isClassic, detail) {
        case (true, false): content
        case (true, true): content.font(.callout).foregroundStyle(.secondary)
        case (false, false): content.font(.system(size: 12, design: .monospaced)).foregroundStyle(Look.ink)
        case (false, true): content.font(.system(size: 11, design: .monospaced)).foregroundStyle(Look.ink2)
        }
    }
}

extension View {
    /// A row's name: monospaced in the pixel look.
    func mono12() -> some View { modifier(SettingsText(detail: false)) }
    /// The line under it.
    func settingsDetail() -> some View { modifier(SettingsText(detail: true)) }
}
