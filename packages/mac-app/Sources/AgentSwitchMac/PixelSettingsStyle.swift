import AgentSwitchMacCore
import AppKit
import SwiftUI

// MARK: - Settings Pixel Design System v2 Skin (Classic look remains 100% native macOS)

/// Holds the active page's trailing Refresh/Check action for the custom Pixel Settings header bar.
@MainActor
@Observable
final class SettingsPixelBar {
    struct Action {
        /// The page that put it here: only that one takes it away as it goes (review #2815: Nodes and Profiles both
        /// say Refresh, and the page left took away the one come, matched by its words).
        let owner: UUID
        let help: String
        let disabled: Bool
        let run: @MainActor () -> Void
    }
    var refreshAction: Action?
}

extension EnvironmentValues {
    @Entry var settingsPixelBar: SettingsPixelBar? = nil
}

extension View {
    /// Applies `.formStyle(.grouped)` in Classic mode and the Pixel v2 square lifted-card form skin in Pixel mode.
    func settingsForm() -> some View {
        modifier(SettingsFormStyleModifier())
    }

    /// Registers a trailing Refresh button on the Pixel Settings header bar (no-op in Classic mode, where `.toolbar` handles it).
    func pixelSettingsRefresh(help: String, disabled: Bool = false, action: @escaping @MainActor () -> Void) -> some View {
        modifier(PixelSettingsRefreshModifier(help: help, disabled: disabled, action: action))
    }
}

private struct PixelSettingsRefreshModifier: ViewModifier {
    let help: String
    let disabled: Bool
    let action: @MainActor () -> Void
    @Environment(\.settingsPixelBar) private var bar
    @Environment(\.interfaceLook) private var look
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { sync() }
            .onChange(of: disabled) { sync() }
            .onChange(of: look) { sync() }
            .onDisappear {
                if bar?.refreshAction?.owner == owner { bar?.refreshAction = nil }
            }
    }

    private func sync() {
        guard !look.isClassic else { return }
        bar?.refreshAction = .init(owner: owner, help: help, disabled: disabled, run: action)
    }
}

private struct SettingsFormStyleModifier: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content.formStyle(.grouped)
        } else {
            if #available(macOS 15.0, *) {
                content
                    .formStyle(PixelSettingsFormStyle())
                    .buttonStyle(PixelSettingsButtonStyle())
                    .toggleStyle(PixelSettingsToggleStyle())
                    .labeledContentStyle(PixelSettingsLabeledContentStyle())
            } else {
                content
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
                    .background(Look.ground)
                    .buttonStyle(PixelSettingsButtonStyle())
                    .toggleStyle(PixelSettingsToggleStyle())
                    .labeledContentStyle(PixelSettingsLabeledContentStyle())
            }
        }
    }
}

/// Square lifted-card form layout for Pixel Settings (`Look.ground` + `Look.panel` cards + `1 pt Look.line` + `lifted()`).
@available(macOS 15.0, *)
struct PixelSettingsFormStyle: FormStyle {
    func makeBody(configuration: Configuration) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Group(sections: configuration.content) { sections in
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            if !section.header.isEmpty {
                                section.header
                            }
                            VStack(alignment: .leading, spacing: 0) {
                                Group(subviews: section.content) { subviews in
                                    ForEach(Array(subviews.enumerated()), id: \.offset) { idx, subview in
                                        if idx > 0 {
                                            Rectangle().fill(Look.line).frame(height: 1)
                                        }
                                        subview
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 9)
                                    }
                                }
                            }
                            .background(Look.panel)
                            .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
                            .lifted()
                            if !section.footer.isEmpty {
                                section.footer
                                    .font(.system(size: 11))
                                    .foregroundStyle(Look.faint)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Look.ground)
    }
}

/// Crisp `[ Label ]` square-bordered button for Pixel Settings (destructive in red; prominent in solid ink).
struct PixelSettingsButtonStyle: ButtonStyle {
    var prominent = false
    var destructive = false

    func makeBody(configuration: Configuration) -> some View {
        PixelSettingsButtonBody(configuration: configuration, prominent: prominent, destructive: destructive || configuration.role == .destructive)
    }
}

private struct PixelSettingsButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let prominent: Bool
    let destructive: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let lit = enabled && (hovering || configuration.isPressed)
        HStack(spacing: 0) {
            Text("[ ")
            configuration.label
            Text(" ]")
        }
        .font(.system(size: 11, design: .monospaced))
        .lineLimit(1)
        .fixedSize()
        .foregroundStyle(foreground(lit))
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(background(lit))
        .overlay(Rectangle().strokeBorder(border(lit), lineWidth: 1))
        .opacity(enabled ? 1 : 0.4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private func foreground(_ lit: Bool) -> Color {
        if prominent { return lit ? .black : Look.ground }
        if destructive { return lit ? .black : Color.failed }
        return lit ? Look.ground : Look.ink
    }

    private func background(_ lit: Bool) -> Color {
        if prominent { return lit ? Color.signal : Look.ink }
        if destructive { return lit ? Color.failed : Look.ground }
        return lit ? Look.ink : Look.ground
    }

    private func border(_ lit: Bool) -> Color {
        if prominent { return lit ? Color.signal : Look.ink }
        if destructive { return lit ? Color.failed : Look.line }
        return lit ? Look.ink : Look.line
    }
}

/// Crisp square track + square thumb toggle for Pixel Settings (replaces round pill toggles).
struct PixelSettingsToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Look.ink)
            Spacer(minLength: 12)
            Button {
                configuration.isOn.toggle()
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Rectangle()
                        .fill(configuration.isOn ? Color.signal.opacity(0.24) : Look.ground)
                        .overlay(Rectangle().strokeBorder(configuration.isOn ? Color.signal : Look.line, lineWidth: 1))
                    Rectangle()
                        .fill(configuration.isOn ? Color.signal : Look.ink2)
                        .frame(width: 12, height: 12)
                        .padding(3)
                }
                .frame(width: 34, height: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(enabled ? 1 : 0.4)
        }
    }
}

/// The switch alone, at the end of a row that has its words in two lines: the look's own.
struct SettingsSwitchStyle: ToggleStyle {
    @Environment(\.interfaceLook) private var look

    func makeBody(configuration: Configuration) -> some View {
        if look.isClassic {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch).controlSize(.small)
        } else {
            Toggle(isOn: configuration.$isOn) { EmptyView() }.toggleStyle(PixelSettingsToggleStyle())
        }
    }
}

extension ToggleStyle where Self == SettingsSwitchStyle {
    static var settingsSwitch: SettingsSwitchStyle { SettingsSwitchStyle() }
}

/// Monospaced two-column row styling for `LabeledContent` inside Pixel Settings.
struct PixelSettingsLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Look.ink)
                .layoutPriority(2)
            Spacer(minLength: 12)
            configuration.content
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Look.ink2)
                .layoutPriority(1)
        }
    }
}

/// Fixed equal-width zero-jump segmented switch for Pixel Settings (`Appearance`, `Pages`).
struct PixelSegmentedSwitch<Selection: Hashable>: View {
    let options: [(title: String, value: Selection)]
    @Binding var selection: Selection
    var segmentWidth: CGFloat = 90

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, option in
                if idx > 0 {
                    Rectangle().fill(Look.line).frame(width: 1, height: 22)
                }
                let on = selection == option.value
                Button {
                    if !on { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(on ? Look.ground : Look.ink2)
                        .frame(width: segmentWidth, height: 22)
                        .background(on ? Look.ink : Look.ground)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .clipped()
        .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
        .fixedSize()
    }
}

/// Pixel-stepped rectangular tick slider for `Text Size` in Pixel Settings. Dragged, or ← → (↓ ↑) while it has the
/// focus, the thumb lit then; to VoiceOver a slider like any (review #2818: it took a drag only).
struct PixelTickSlider: View {
    let range: ClosedRange<Int>
    @Binding var value: Int
    var width: CGFloat = 112
    var label = "Text Size"
    @FocusState private var focused: Bool

    private var steps: Int { max(1, range.upperBound - range.lowerBound) }

    private func step(_ by: Int) {
        let next = min(max(value + by, range.lowerBound), range.upperBound)
        if next != value { value = next }
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let thumbW: CGFloat = 8
            let trackW = max(1, w - thumbW)
            let frac = CGFloat(value - range.lowerBound) / CGFloat(steps)
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Look.line)
                    .frame(height: 2)
                    .padding(.horizontal, thumbW / 2)
                ForEach(0...steps, id: \.self) { i in
                    let x = thumbW / 2 + trackW * CGFloat(i) / CGFloat(steps)
                    Rectangle()
                        .fill(Look.faint)
                        .frame(width: 1, height: 10)
                        .offset(x: x - 0.5)
                }
                Rectangle()
                    .fill(focused ? Color.signal : Look.ink)
                    .frame(width: thumbW, height: 16)
                    .offset(x: trackW * frac)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let clamped = min(max(drag.location.x - thumbW / 2, 0), trackW)
                        let step = Int((clamped / trackW * CGFloat(steps)).rounded())
                        let next = min(max(range.lowerBound + step, range.lowerBound), range.upperBound)
                        if next != value { value = next }
                    }
            )
        }
        .frame(width: width, height: 18)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .downArrow]) { _ in step(-1); return .handled }
        .onKeyPress(keys: [.rightArrow, .upArrow]) { _ in step(1); return .handled }
        .accessibilityRepresentation {
            Slider(value: Binding(get: { Double(value) }, set: { step(Int($0.rounded()) - value) }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1) { Text(label) }
        }
    }
}

/// Underlined monochrome link for Pixel Settings (replaces macOS system blue Link).
struct PixelSettingsLink: View {
    let title: String
    let destination: URL
    @State private var hovering = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Link(title, destination: destination)
        } else {
            Button {
                NSWorkspace.shared.open(destination)
            } label: {
                Text(title)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(hovering ? Color.signal : Look.ink2)
                    .underline(true, color: hovering ? Color.signal : Look.faint)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
        }
    }
}

/// Sharp square bordered dropdown menu for Pixel Settings (replaces native rounded `Picker` popup).
struct PixelDropdownMenu<Selection: Hashable>: View {
    let options: [(title: String, value: Selection)]
    @Binding var selection: Selection
    var minWidth: CGFloat = 140
    @Environment(\.isEnabled) private var enabled

    private var currentTitle: String {
        options.first(where: { $0.value == selection })?.title ?? ""
    }

    var body: some View {
        ZStack {
            Menu {
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    Button {
                        selection = option.value
                    } label: {
                        if selection == option.value {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
                .menuItemStyle()
            } label: {
                Text("")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel(currentTitle)

            HStack(spacing: 8) {
                Text(currentTitle)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Look.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                PixelIconView(icon: .chevronDown, color: Look.ink2)
            }
            .padding(.horizontal, 8)
            .frame(minWidth: minWidth, minHeight: 24, maxHeight: 24)
            .background(Look.ground)
            .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
            .allowsHitTesting(false)
        }
        .frame(minWidth: minWidth, minHeight: 24, maxHeight: 24)
        .fixedSize(horizontal: true, vertical: false)
        .opacity(enabled ? 1 : 0.45)
    }
}

/// Sharp `<x>` / `< >` radio choice list for Pixel Settings (replaces native `.pickerStyle(.radioGroup)`).
struct PixelRadioGroup<Selection: Hashable>: View {
    let options: [(title: String, value: Selection)]
    @Binding var selection: Selection
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = selection == option.value
                Button {
                    if !on { selection = option.value }
                } label: {
                    HStack(spacing: 8) {
                        // Said by the trait below, not read out as `< x >` (review #2818).
                        LookChoice(on: on).accessibilityHidden(true)
                        Text(option.title)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(on ? Look.ink : Look.ink2)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .opacity(enabled ? 1 : 0.45)
    }
}

/// Sharp square `[ - ]  N  [ + ]` stepper for Pixel Settings (replaces native rounded `Stepper`).
struct PixelStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 6) {
            stepButton(icon: .minus, name: "Decrease", disabled: value <= range.lowerBound) {
                value = max(range.lowerBound, value - 1)
            }
            Text("\(value)")
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Look.ink)
                .frame(minWidth: 24, alignment: .center)
            stepButton(icon: .plus, name: "Increase", disabled: value >= range.upperBound) {
                value = min(range.upperBound, value + 1)
            }
        }
        .opacity(enabled ? 1 : 0.45)
    }

    /// Its only content an icon, hidden from VoiceOver: named here (review #2818).
    private func stepButton(icon: PixelIcon, name: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            PixelIconView(icon: icon, color: disabled ? Look.faint : Look.ink)
                .frame(width: 22, height: 22)
                .background(Look.ground)
                .overlay(Rectangle().strokeBorder(Look.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(name)
        .help(name)
    }
}
