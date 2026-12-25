import AgentSwitchKit
import SwiftUI
import UIKit

/// Telegram-style 4-slot Custom Palette Editor (`#5564`):
/// - Separate Light / Dark editing with live channel preview using exact derived `ResolvedPalette` tokens
/// - Start from Preset seed selector (copies any of the 6 curated presets)
/// - 4 intuitive slots: Accent Color (8 quick swatches + native ColorPicker + #HEX), Canvas Ground, Sidebar & Cards, My Message Tint
/// - Live WCAG AA Contrast Guard badge (`Text xx.x:1 · Accent x.x:1` + clamping notice)
/// - Reset to Preset + Cancel / Save
struct CustomPaletteSheet: View {
    @State private var editingDark: Bool
    @State private var lightDraft: CustomPalette
    @State private var darkDraft: CustomPalette
    @Environment(\.interfaceLook) private var look
    @Environment(\.dismiss) private var dismiss

    init(initialDark: Bool) {
        _editingDark = State(initialValue: initialDark)
        _lightDraft = State(initialValue: CustomPalette.load(dark: false))
        _darkDraft = State(initialValue: CustomPalette.load(dark: true))
    }

    private var draft: CustomPalette {
        editingDark ? darkDraft : lightDraft
    }

    private var resolved: ResolvedPalette {
        ResolvedPalette.derive(custom: draft, dark: editingDark, look: look)
    }

    private var seedLabel: String {
        if editingDark {
            let preset = DarkPalettePreset.load(draft.base)
            return preset == .custom ? DarkPalettePreset.midnightSlate.label : preset.label
        } else {
            let preset = LightPalettePreset.load(draft.base)
            return preset == .custom ? LightPalettePreset.winterFrost.label : preset.label
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    modeSwitcher
                    livePreviewCard
                    seedSection
                    accentSection
                    surfacesSection
                    contrastGuardCard
                    resetButton
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.m)
            }
            .background { Theme.base.ignoresSafeArea() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(editingDark ? "Custom Dark Palette" : "Custom Light Palette")
                        .font(.headline)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        if look.isClassic { Text("Cancel") } else { Text("Cancel").mono(15) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { commit() } label: {
                        if look.isClassic { Text("Save").fontWeight(.semibold) } else { Text("Save").mono(15, weight: .medium) }
                    }
                    .tint(look.isClassic ? Theme.signal : Theme.ink)
                }
            }
        }
    }

    private var modeSwitcher: some View {
        Group {
            if look.isClassic {
                Picker("Mode", selection: $editingDark) {
                    Text("Light Palette").tag(false)
                    Text("Dark Palette").tag(true)
                }
                .pickerStyle(.segmented)
            } else {
                PixelSegmentedSwitch(
                    options: [("Light Palette", false), ("Dark Palette", true)],
                    selection: $editingDark
                )
            }
        }
    }

    /// 1:1 live preview painted directly with `resolved` tokens (`ground`, `chrome`, `panel`, `said`, `line`, `ink`, `signal`, `fill`, `onFill`).
    private var livePreviewCard: some View {
        let p = resolved
        let radius: CGFloat = look.isClassic ? 14 : 0
        let bubbleRadius: CGFloat = look.isClassic ? 12 : 0
        let controlRadius: CGFloat = look.isClassic ? 8 : 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("# AgentSwitch 开发组")
                    .font(look.isClassic ? .subheadline.weight(.semibold) : .system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(rgb: p.ink))
                Spacer()
                Text(editingDark ? "Live Preview · Dark" : "Live Preview · Light")
                    .font(.system(size: 11, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(Color(rgb: p.signal))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(rgb: p.chrome))

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    Text("YOU")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color(rgb: p.signal.bestOnFill))
                        .frame(width: 26, height: 26)
                        .background(Color(rgb: p.signal), in: RoundedRectangle(cornerRadius: look.isClassic ? 13 : 0, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text("You").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(rgb: p.ink))
                            Text("13:47").font(.system(size: 11)).foregroundStyle(Color(rgb: p.inkDim))
                        }
                        Text("Customizing ground, cards & accent in real time.")
                            .font(.system(size: 13))
                            .foregroundStyle(Color(rgb: p.ink))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(rgb: p.said), in: RoundedRectangle(cornerRadius: bubbleRadius, style: .continuous))
                    }
                }

                HStack(alignment: .top, spacing: 8) {
                    Circle()
                        .fill(Color(rgb: p.done))
                        .frame(width: 8, height: 8)
                        .padding(.top, 9)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text("ui-agy").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color(rgb: p.ink))
                            Text("13:52").font(.system(size: 11)).foregroundStyle(Color(rgb: p.inkDim))
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text("@you")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color(rgb: p.signal.bestOnFill))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color(rgb: p.signal), in: RoundedRectangle(cornerRadius: look.isClassic ? 5 : 0, style: .continuous))
                                Text("Derived tokens auto-protect contrast.")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(Color(rgb: p.ink))
                                    .lineLimit(2)
                            }
                            HStack(spacing: 8) {
                                Text(look.isClassic ? "Allow" : "[ Allow ]")
                                    .font(.system(size: 12, weight: .semibold, design: look.isClassic ? .default : .monospaced))
                                    .foregroundStyle(Color(rgb: p.onFill))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color(rgb: p.fill), in: RoundedRectangle(cornerRadius: controlRadius, style: .continuous))
                                Text(look.isClassic ? "Deny" : "[ Deny ]")
                                    .font(.system(size: 12, weight: .medium, design: look.isClassic ? .default : .monospaced))
                                    .foregroundStyle(Color(rgb: p.ink))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color(rgb: p.raised), in: RoundedRectangle(cornerRadius: controlRadius, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: controlRadius, style: .continuous).strokeBorder(Color(rgb: p.line), lineWidth: look.isClassic ? 0 : 1))
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(rgb: p.panel), in: RoundedRectangle(cornerRadius: bubbleRadius, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: bubbleRadius, style: .continuous).strokeBorder(Color(rgb: p.line), lineWidth: 1))
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .background(Color(rgb: p.ground), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color(rgb: p.line), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .environment(\.colorScheme, editingDark ? .dark : .light)
    }

    private var seedSection: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Start from Preset")
                    .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                Text("Copy any curated preset as your starting point")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryInk)
            }
            Spacer(minLength: 8)
            Menu {
                if editingDark {
                    ForEach(DarkPalettePreset.curatedCases) { preset in
                        Button(preset.label) {
                            darkDraft = CustomPalette.seed(dark: preset)
                        }
                    }
                } else {
                    ForEach(LightPalettePreset.curatedCases) { preset in
                        Button(preset.label) {
                            lightDraft = CustomPalette.seed(light: preset)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(seedLabel)
                        .mono(13, weight: .medium)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(Theme.signal)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .grounded(Theme.raised, radius: Theme.Radius.control)
                .framed(Theme.line, radius: Theme.Radius.control)
            }
        }
        .card()
    }

    private var accentSection: some View {
        let swatches = editingDark ? CustomPalette.darkAccentSwatches : CustomPalette.lightAccentSwatches
        let activeHex = draft.accentRGB?.hexString ?? draft.accent
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionLabel("Accent Color")
                Spacer()
                Text(activeHex)
                    .code(12, weight: .medium)
                    .foregroundStyle(Theme.secondaryInk)
            }
            HStack(spacing: 10) {
                ForEach(swatches, id: \.hex) { swatch in
                    let picked = activeHex.caseInsensitiveCompare(swatch.hexString) == .orderedSame
                    Button {
                        setSlot(\.accent, to: swatch)
                    } label: {
                        ZStack {
                            if look.isClassic {
                                Circle().fill(Color(rgb: swatch))
                                if picked {
                                    Circle().strokeBorder(Theme.ink, lineWidth: 2).padding(-3)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(Color(rgb: swatch.bestOnFill))
                                }
                            } else {
                                Rectangle().fill(Color(rgb: swatch))
                                if picked {
                                    Rectangle().strokeBorder(Theme.ink, lineWidth: 2).padding(-2)
                                    Text("✓").font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Color(rgb: swatch.bestOnFill))
                                }
                            }
                        }
                        .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Accent \(swatch.hexString)")
                }
                Spacer(minLength: 4)
                ColorPicker("", selection: colorBinding(for: \.accent), supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("Custom Accent Color")
            }
        }
        .card()
    }

    private var surfacesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel("Surfaces · Based on \(seedLabel)")
            surfaceRow(title: "Canvas Ground", subtitle: "Main page background", keyPath: \.ground)
            HairRule()
            surfaceRow(title: "Sidebar & Cards", subtitle: "Chrome, sheets & elevated surfaces", keyPath: \.chrome)
            HairRule()
            surfaceRow(title: "My Message Tint", subtitle: "Your chat message bubble", keyPath: \.said)
        }
        .card()
    }

    private func surfaceRow(title: String, subtitle: String, keyPath: WritableKeyPath<CustomPalette, String>) -> some View {
        let hex = draft[keyPath: keyPath]
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(look.isClassic ? .subheadline.weight(.medium) : .system(size: 13.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryInk)
            }
            Spacer(minLength: 8)
            Text(hex)
                .code(11.5)
                .foregroundStyle(Theme.secondaryInk)
            ColorPicker("", selection: colorBinding(for: keyPath), supportsOpacity: false)
                .labelsHidden()
                .accessibilityLabel(title)
        }
    }

    private var contrastGuardCard: some View {
        let p = resolved
        let textRatio = String(format: "%.1f:1", p.textContrast)
        let accentRatio = String(format: "%.1f:1", p.accentContrast)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: p.accentClamped ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.accentClamped ? Theme.waiting : Theme.done)
                Text(p.accentClamped ? "Adjusted for WCAG AA" : "WCAG AA Protected")
                    .font(look.isClassic ? .footnote.weight(.semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("Text \(textRatio) · Accent \(accentRatio)")
                    .code(11)
                    .foregroundStyle(Theme.secondaryInk)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if p.accentClamped {
                HStack(spacing: 6) {
                    Text("Effective accent clamped to \(p.signal.hexString) to maintain ≥4.5:1 contrast.")
                        .font(.caption)
                        .foregroundStyle(Theme.waiting)
                    Spacer(minLength: 0)
                    RoundedRectangle(cornerRadius: look.isClassic ? 4 : 0)
                        .fill(Color(rgb: p.signal))
                        .frame(width: 14, height: 14)
                        .overlay(RoundedRectangle(cornerRadius: look.isClassic ? 4 : 0).strokeBorder(Theme.line, lineWidth: 0.75))
                }
            }
            Text("Borders, ink levels & shadows derive automatically. Raw Terminal ANSI colors stay untouched.")
                .font(.caption)
                .foregroundStyle(Theme.secondaryInk)
        }
        .card()
    }

    private var resetButton: some View {
        Button("Reset to \(seedLabel)") {
            if editingDark {
                darkDraft = CustomPalette.seed(dark: DarkPalettePreset.load(darkDraft.base))
            } else {
                lightDraft = CustomPalette.seed(light: LightPalettePreset.load(lightDraft.base))
            }
        }
        .buttonStyle(SquareButtonStyle(destructive: true))
    }

    private func setSlot(_ keyPath: WritableKeyPath<CustomPalette, String>, to rgb: RGBColor) {
        if editingDark {
            darkDraft[keyPath: keyPath] = rgb.hexString
        } else {
            lightDraft[keyPath: keyPath] = rgb.hexString
        }
    }

    private func colorBinding(for keyPath: WritableKeyPath<CustomPalette, String>) -> Binding<Color> {
        Binding(
            get: {
                let rgb = RGBColor(hexString: draft[keyPath: keyPath]) ?? RGBColor(hex: editingDark ? 0x4EA4F6 : 0x1D6CE0)
                return Color(rgb: rgb)
            },
            set: { next in
                let rgb = Self.rgb(from: next)
                setSlot(keyPath, to: rgb)
            }
        )
    }

    private static func rgb(from color: Color) -> RGBColor {
        let ui = UIColor(color)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if ui.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return RGBColor(r: Double(r), g: Double(g), b: Double(b))
        }
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB),
           let converted = ui.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil),
           let comps = converted.components, comps.count >= 3 {
            return RGBColor(r: Double(comps[0]), g: Double(comps[1]), b: Double(comps[2]))
        }
        return RGBColor(hex: 0x007AFF)
    }

    private func commit() {
        CustomPalette.save(lightDraft, dark: false)
        CustomPalette.save(darkDraft, dark: true)
        if editingDark {
            UserDefaults.standard.set(DarkPalettePreset.custom.rawValue, forKey: DarkPalettePreset.key)
        } else {
            UserDefaults.standard.set(LightPalettePreset.custom.rawValue, forKey: LightPalettePreset.key)
        }
        dismiss()
    }
}
