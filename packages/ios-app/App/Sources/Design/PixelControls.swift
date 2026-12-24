import AgentSwitchKit
import AgentSwitchLive
import AgentSwitchLiveUI
import SwiftUI

// MARK: - Pixel Design System v2 Mobile Controls (Classic look stays 100% native iOS)

/// Square track + square sliding thumb toggle for Pixel mode (replaces native rounded pill `Toggle`).
struct PixelToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(Theme.ink)
            Spacer(minLength: 12)
            Button {
                configuration.isOn.toggle()
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Rectangle()
                        .fill(configuration.isOn ? Theme.signal.opacity(0.24) : Theme.base)
                        .overlay(Rectangle().strokeBorder(configuration.isOn ? Theme.signal : Theme.line, lineWidth: 1))
                    Rectangle()
                        .fill(configuration.isOn ? Theme.signal : Theme.secondaryInk)
                        .frame(width: 14, height: 14)
                        .padding(3)
                }
                .frame(width: 38, height: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(configuration.isOn ? "开" : "关")
            .opacity(enabled ? 1 : 0.45)
        }
    }
}

/// Applies `PixelToggleStyle` in Pixel mode and leaves Classic toggles 100% native iOS.
struct LookToggleModifier: ViewModifier {
    @Environment(\.interfaceLook) private var look

    func body(content: Content) -> some View {
        if look.isClassic {
            content
        } else {
            content.toggleStyle(PixelToggleStyle())
        }
    }
}

/// Fixed equal-width zero-jump segmented switch for Pixel mode (replaces native rounded `.pickerStyle(.segmented)`).
struct PixelSegmentedSwitch<Selection: Hashable>: View {
    let options: [(title: String, value: Selection)]
    @Binding var selection: Selection
    var compact = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let tight = options.count >= 4
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, option in
                if idx > 0 {
                    Rectangle().fill(Theme.line).frame(width: 1)
                }
                let on = selection == option.value
                Button {
                    if !on { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: tight ? 11.5 : (compact ? 12.5 : 13), weight: .regular, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(tight ? 0.8 : 1)
                        .foregroundStyle(on ? Theme.base : Theme.secondaryInk)
                        .frame(maxWidth: .infinity, minHeight: compact ? 28 : 32)
                        .padding(.horizontal, tight ? 4 : (compact ? 8 : 10))
                        .background(on ? Theme.ink : Theme.base)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .clipped()
        .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
        .opacity(enabled ? 1 : 0.45)
    }
}

/// Crisp square `[ - ]  value  [ + ]` stepper for Pixel mode (replaces native rounded `Stepper`).
struct PixelStepperControl: View {
    let label: String
    let valueText: String
    let canDecrement: Bool
    let canIncrement: Bool
    let onDecrement: () -> Void
    let onIncrement: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(valueText)
                .font(.system(size: 13, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Theme.secondaryInk)
            stepButton(icon: .minus, label: "减小\(label)", disabled: !canDecrement, action: onDecrement)
            stepButton(icon: .plus, label: "增大\(label)", disabled: !canIncrement, action: onIncrement)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: if canIncrement { onIncrement() }
            case .decrement: if canDecrement { onDecrement() }
            @unknown default: break
            }
        }
    }

    private func stepButton(icon: PixelIcon, label: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            PixelIconView(icon: icon, tier: .inline, color: disabled ? Theme.inkDim : Theme.ink)
                .frame(width: 28, height: 28)
                .background(Theme.base)
                .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

/// Flat square indicator in Pixel mode (`0 pt` radius); `Circle()` in Classic mode.
struct PixelDot: View {
    var color: Color
    var size: CGFloat = 6
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Circle().fill(color).frame(width: size, height: size)
        } else {
            Rectangle().fill(color).frame(width: size, height: size)
        }
    }
}

/// Sharp square badge in Pixel mode; `Capsule()` pill in Classic mode.
struct PixelBadge: View {
    let text: String
    var fill: Color = Theme.signal
    var foreground: Color = .white
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(foreground)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(Capsule().fill(fill))
        } else {
            Text(text)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(foreground)
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(Rectangle().fill(fill))
        }
    }
}

/// `BrailleSpinner` in Pixel mode; native `ProgressView()` in Classic mode (keeping the caller's original size).
struct PixelSpinner: View {
    var color: Color = Theme.busy
    var classicSmall: Bool = false
    @Environment(\.interfaceLook) private var look

    var body: some View {
        if look.isClassic {
            if classicSmall {
                ProgressView().controlSize(.small)
            } else {
                ProgressView()
            }
        } else {
            BrailleSpinner(color: color)
        }
    }
}
