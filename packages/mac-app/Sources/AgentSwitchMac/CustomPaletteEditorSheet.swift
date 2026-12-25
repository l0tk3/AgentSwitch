import AgentSwitchMacCore
import SwiftUI

/// Telegram-style 4-slot Custom Palette Editor (`#5564`):
/// Start from Preset + live channel preview + Accent (8 quick swatches + Hue/Brightness sliders + ColorPicker) +
/// 3 surface slots (`ground`, `chrome`, `said`) + real-time WCAG AA Contrast Guard + Reset / Cancel / Save.
struct CustomPaletteEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var appLook

    @State private var editingDark: Bool
    @State private var previewClassic: Bool
    @State private var lightDraft: CustomPalette
    @State private var darkDraft: CustomPalette
    @State private var accentHue: Double
    @State private var accentSaturation: Double
    @State private var accentBrightness: Double

    init(initialDark: Bool, initialDraft: CustomPalette? = nil, previewClassic: Bool? = nil) {
        let initialLight = (!initialDark ? initialDraft : nil)
            ?? CustomPalette.load(dark: false)
            ?? CustomPalette.seed(light: PaletteStore.loadLightID())
        let initialDarkVal = (initialDark ? initialDraft : nil)
            ?? CustomPalette.load(dark: true)
            ?? CustomPalette.seed(dark: PaletteStore.loadDarkID())
        let active = initialDark ? initialDarkVal : initialLight
        let hsb = active.accentColor.hsb

        _editingDark = State(initialValue: initialDark)
        _previewClassic = State(initialValue: previewClassic ?? InterfaceLook.current.isClassic)
        _lightDraft = State(initialValue: initialLight)
        _darkDraft = State(initialValue: initialDarkVal)
        _accentHue = State(initialValue: hsb.h)
        _accentSaturation = State(initialValue: max(0.25, hsb.s))
        _accentBrightness = State(initialValue: max(0.15, hsb.b))
    }

    private var activeDraft: CustomPalette {
        editingDark ? darkDraft : lightDraft
    }

    private func setActiveDraft(_ update: (inout CustomPalette) -> Void) {
        if editingDark {
            update(&darkDraft)
        } else {
            update(&lightDraft)
        }
    }

    private var derived: ResolvedPalette {
        PaletteResolver.derive(dark: editingDark, classic: previewClassic, custom: activeDraft)
    }

    private var basePresetLabel: String {
        if editingDark {
            return (DarkPaletteID(rawValue: activeDraft.base) ?? .midnightSlate).label
        } else {
            return (LightPaletteID(rawValue: activeDraft.base) ?? .winterFrost).label
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            HairRule(color: Look.line)
            HStack(alignment: .top, spacing: 18) {
                leftColumn
                    .frame(width: 336)
                rightColumn
                    .frame(maxWidth: .infinity)
            }
            .padding(18)
            HairRule(color: Look.line)
            footerBar
        }
        .frame(width: 780, height: 590)
        .background(Look.ground)
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("Customize Palette")
                .font(appLook.isClassic ? .headline : .system(size: 13.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Look.ink)

            Spacer()

            if appLook.isClassic {
                Picker("", selection: Binding(
                    get: { editingDark },
                    set: { next in switchMode(toDark: next) }
                )) {
                    Text("Editing: Light").tag(false)
                    Text("Editing: Dark").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                Picker("", selection: $previewClassic) {
                    Text("Classic").tag(true)
                    Text("Pixel").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            } else {
                PixelSegmentedSwitch(
                    options: [("Light", false), ("Dark", true)],
                    selection: Binding(get: { editingDark }, set: { next in switchMode(toDark: next) }),
                    segmentWidth: 68
                )
                PixelSegmentedSwitch(
                    options: [("Classic", true), ("Pixel", false)],
                    selection: $previewClassic,
                    segmentWidth: 72
                )
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(appLook.isClassic ? Look.panel : Look.raised)
    }

    // MARK: - Left Column (Live Channel Preview + WCAG AA Contrast Guard)

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("LIVE CHANNEL PREVIEW")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.faint)
                Spacer()
                Text(previewClassic ? "Classic Tokens" : "Pixel Tokens")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
            }

            liveChannelPreview

            contrastGuardCard
        }
    }

    private var liveChannelPreview: some View {
        let p = derived
        let ground = PaletteColor(p.ground).swiftUIColor
        let chrome = PaletteColor(previewClassic ? p.chrome : p.deck).swiftUIColor
        let panel = PaletteColor(p.panel).swiftUIColor
        let said = PaletteColor(p.said).swiftUIColor
        let line = PaletteColor(p.line).swiftUIColor
        let ink = PaletteColor(p.ink).swiftUIColor
        let ink2 = PaletteColor(p.ink2).swiftUIColor
        let inkDim = PaletteColor(p.inkDim).swiftUIColor
        let accent = PaletteColor(p.previewAccent).swiftUIColor
        let onFill = PaletteColor(p.onFill).swiftUIColor
        let ok = PaletteColor(p.ok).swiftUIColor
        let cardR: CGFloat = previewClassic ? Look.cardRadius : 0
        let ctrlR: CGFloat = previewClassic ? Look.controlRadius : 0

        return VStack(spacing: 0) {
            // Window chrome header
            HStack(spacing: 6) {
                Text("# AgentSwitch")
                    .font(.system(size: 11, weight: .semibold, design: previewClassic ? .default : .monospaced))
                    .foregroundStyle(ink)
                Spacer()
                Text("Topics 2")
                    .font(.system(size: 10, weight: .medium, design: previewClassic ? .default : .monospaced))
                    .foregroundStyle(accent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(ground)

            Rectangle().fill(line).frame(height: 1)

            // Sidebar + chat body
            HStack(alignment: .top, spacing: 8) {
                // Mini sidebar card
                VStack(alignment: .leading, spacing: 6) {
                    Text("CHANNELS")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(inkDim)

                    HStack(spacing: 4) {
                        Text("# dev-team")
                            .font(.system(size: 10, weight: .semibold, design: previewClassic ? .default : .monospaced))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text("3")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(onFill)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(accent))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: ctrlR, style: .continuous)
                            .fill(accent.opacity(0.14))
                    )

                    Text("# release")
                        .font(.system(size: 10, design: previewClassic ? .default : .monospaced))
                        .foregroundStyle(ink2)
                        .padding(.horizontal, 6)
                    Text("# design")
                        .font(.system(size: 10, design: previewClassic ? .default : .monospaced))
                        .foregroundStyle(ink2)
                        .padding(.horizontal, 6)

                    Spacer(minLength: 8)

                    Text("MEMBERS")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(inkDim)
                    HStack(spacing: 4) {
                        Circle().fill(ok).frame(width: 5, height: 5)
                        Text("@daemon").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(ink2)
                    }
                    HStack(spacing: 4) {
                        Circle().fill(accent).frame(width: 5, height: 5)
                        Text("@mac-agy").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(ink2)
                    }
                }
                .padding(8)
                .frame(width: 96)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .background(chrome)
                .clipShape(RoundedRectangle(cornerRadius: ctrlR, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).strokeBorder(line, lineWidth: previewClassic ? 0.5 : 1))

                // Mini chat column
                VStack(alignment: .leading, spacing: 8) {
                    // Self message bubble (`said`)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text("You").font(.system(size: 10, weight: .semibold)).foregroundStyle(ink)
                            Text("13:47").font(.system(size: 9, design: .monospaced)).foregroundStyle(inkDim)
                        }
                        Text("Testing our custom palette contrast live.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(ink)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(said)
                            .clipShape(RoundedRectangle(cornerRadius: ctrlR, style: .continuous))
                    }

                    // Agent reply card (`panel` + `@you` mention + Allow/Deny)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Text("mac-agy").font(.system(size: 10, weight: .semibold)).foregroundStyle(ink)
                            Text("13:52").font(.system(size: 9, design: .monospaced)).foregroundStyle(inkDim)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 4) {
                                Text("@you")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(onFill)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).fill(accent))
                                Text("Tokens derived automatically.")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(ink)
                                    .lineLimit(2)
                            }
                            HStack(spacing: 6) {
                                Text("Allow")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(onFill)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).fill(accent))
                                Text("Deny")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(ink)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).fill(panel))
                                    .overlay(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).strokeBorder(line, lineWidth: 1))
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(panel)
                        .clipShape(RoundedRectangle(cornerRadius: ctrlR, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).strokeBorder(line, lineWidth: previewClassic ? 0.5 : 1))
                    }

                    Spacer(minLength: 4)

                    // Mini compose bar
                    HStack(spacing: 6) {
                        Text("Message #dev-team…")
                            .font(.system(size: 10))
                            .foregroundStyle(inkDim)
                        Spacer()
                        ZStack {
                            if previewClassic {
                                Circle().fill(accent).frame(width: 18, height: 18)
                            } else {
                                Rectangle().fill(accent).frame(width: 18, height: 18)
                            }
                            Image(systemName: "arrow.up")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(onFill)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(panel)
                    .clipShape(RoundedRectangle(cornerRadius: ctrlR, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: ctrlR, style: .continuous).strokeBorder(line, lineWidth: 1))
                }
            }
            .padding(8)
            .frame(height: 296)
            .background(ground)
        }
        .clipShape(RoundedRectangle(cornerRadius: cardR, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: cardR, style: .continuous).strokeBorder(line, lineWidth: 1))
    }

    private var contrastGuardCard: some View {
        let p = derived
        let textStr = String(format: "%.1f:1", p.textContrast)
        let accentStr = String(format: "%.1f:1", p.accentContrast)
        let aaOK = p.textContrast >= 7.0 && p.accentContrast >= 4.5

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("WCAG AA Guard")
                    .font(appLook.isClassic ? .caption.weight(.semibold) : .system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.ink)
                    .fixedSize()
                Spacer(minLength: 4)
                Text("Text \(textStr) · Accent \(accentStr)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(aaOK ? Color.ok : Color.waiting)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: appLook.isClassic ? Look.controlRadius : 0, style: .continuous)
                            .fill((aaOK ? Color.ok : Color.waiting).opacity(0.14))
                    )
                    .fixedSize()
            }

            if p.accentWasClamped {
                Text("Accent lightness was adjusted to \(PaletteColor(p.previewAccent).hexString) to preserve ≥ 4.5:1 AA legibility.")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.waiting)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Derived inks, borders, hover states, and button text (\(PaletteColor(p.onFill).hexString)) update automatically.")
                    .font(.system(size: 11))
                    .foregroundStyle(Look.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Terminal ANSI colors untouched")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Look.faint)
                Spacer(minLength: 6)
                Text("onFill \(PaletteColor(p.onFill).hexString)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Look.ink2)
                    .fixedSize()
            }
        }
        .padding(11)
        .background(Look.panel)
        .clipShape(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous).strokeBorder(Look.line, lineWidth: appLook.isClassic ? 0.5 : 1))
    }

    // MARK: - Right Column (Seed Preset + Accent Controls + 3 Surface Slots)

    private var rightColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                basePresetCard
                accentControlCard
                surfaceSlotsCard
            }
        }
    }

    private var basePresetCard: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("START FROM PRESET")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.faint)
                Text("Seeds all 4 slots from a curated palette")
                    .font(.system(size: 11))
                    .foregroundStyle(Look.faint)
            }
            Spacer()
            if editingDark {
                if appLook.isClassic {
                    Picker("", selection: Binding(
                        get: { DarkPaletteID(rawValue: darkDraft.base) ?? .midnightSlate },
                        set: { id in applySeedDark(id) }
                    )) {
                        ForEach(DarkPaletteID.presets) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                } else {
                    PixelDropdownMenu(
                        options: DarkPaletteID.presets.map { ($0.label, $0) },
                        selection: Binding(
                            get: { DarkPaletteID(rawValue: darkDraft.base) ?? .midnightSlate },
                            set: { id in applySeedDark(id) }
                        ),
                        minWidth: 165
                    )
                }
            } else {
                if appLook.isClassic {
                    Picker("", selection: Binding(
                        get: { LightPaletteID(rawValue: lightDraft.base) ?? .winterFrost },
                        set: { id in applySeedLight(id) }
                    )) {
                        ForEach(LightPaletteID.presets) { Text($0.label).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 165)
                } else {
                    PixelDropdownMenu(
                        options: LightPaletteID.presets.map { ($0.label, $0) },
                        selection: Binding(
                            get: { LightPaletteID(rawValue: lightDraft.base) ?? .winterFrost },
                            set: { id in applySeedLight(id) }
                        ),
                        minWidth: 165
                    )
                }
            }
        }
        .padding(12)
        .background(Look.panel)
        .clipShape(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous).strokeBorder(Look.line, lineWidth: appLook.isClassic ? 0.5 : 1))
    }

    private var accentControlCard: some View {
        let quickSwatches = editingDark ? PaletteEditorTokens.quickAccentsDark : PaletteEditorTokens.quickAccentsLight
        let effectiveHex = PaletteColor(derived.previewAccent).hexString
        let currentAccentRGB = activeDraft.accentColor
        let accentBinding = Binding<Color>(
            get: { currentAccentRGB.swiftUIColor },
            set: { next in
                guard let rgb = PaletteColor.from(next) else { return }
                setAccent(rgb)
            }
        )

        return VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("1. ACCENT COLOR")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.faint)
                Spacer()
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: appLook.isClassic ? Look.controlRadius : 0, style: .continuous)
                        .fill(PaletteColor(derived.previewAccent).swiftUIColor)
                        .frame(width: 14, height: 14)
                        .overlay(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.controlRadius : 0, style: .continuous).strokeBorder(Look.line, lineWidth: 0.5))
                    Text(effectiveHex)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Look.ink)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Look.raised)
                .clipShape(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.controlRadius : 0, style: .continuous))
            }

            // 8 quick accent swatches + native color wheel picker
            HStack(spacing: 8) {
                ForEach(quickSwatches, id: \.hex) { swatch in
                    let picked = currentAccentRGB.hex == swatch.hex
                    Button {
                        setAccent(swatch)
                    } label: {
                        ZStack {
                            if appLook.isClassic {
                                Circle().fill(swatch.swiftUIColor).frame(width: 24, height: 24)
                            } else {
                                Rectangle().fill(swatch.swiftUIColor).frame(width: 24, height: 24)
                            }
                            if picked {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(PaletteColor(derived.onFill).swiftUIColor)
                            }
                        }
                        .overlay {
                            if appLook.isClassic {
                                Circle().strokeBorder(picked ? Look.ink : Look.line, lineWidth: picked ? 2 : 0.5)
                            } else {
                                Rectangle().strokeBorder(picked ? Look.ink : Look.line, lineWidth: picked ? 2 : 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 4)
                ColorPicker("", selection: accentBinding, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel("Custom Accent Color")
            }

            // Hue slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Hue")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Look.ink2)
                    Spacer()
                    Text("\(Int(accentHue.rounded()))°")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Look.faint)
                }
                ZStack {
                    LinearGradient(colors: PaletteEditorTokens.rainbowColors, startPoint: .leading, endPoint: .trailing)
                        .frame(height: 8)
                        .clipShape(Capsule())
                    Slider(
                        value: Binding(
                            get: { accentHue },
                            set: { h in
                                accentHue = h
                                applyAccentFromHSB()
                            }
                        ),
                        in: 0...359
                    )
                    .accessibilityLabel("Accent Hue")
                }
            }

            // Brightness slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Brightness")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Look.ink2)
                    Spacer()
                    Text("\(Int((accentBrightness * 100).rounded()))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Look.faint)
                }
                let brightLow = PaletteColor(h: accentHue, s: accentSaturation, b: 0.15).swiftUIColor
                let brightHigh = PaletteColor(h: accentHue, s: accentSaturation, b: 1.0).swiftUIColor
                ZStack {
                    LinearGradient(colors: [brightLow, brightHigh], startPoint: .leading, endPoint: .trailing)
                        .frame(height: 8)
                        .clipShape(Capsule())
                    Slider(
                        value: Binding(
                            get: { accentBrightness },
                            set: { b in
                                accentBrightness = b
                                applyAccentFromHSB()
                            }
                        ),
                        in: 0.15...1.0
                    )
                    .accessibilityLabel("Accent Brightness")
                }
            }
        }
        .padding(12)
        .background(Look.panel)
        .clipShape(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous).strokeBorder(Look.line, lineWidth: appLook.isClassic ? 0.5 : 1))
    }

    private var surfaceSlotsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("2. SURFACE SLOTS")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Look.faint)

            surfaceRow(
                title: "Canvas Ground",
                subtitle: "Main workspace canvas",
                hex: activeDraft.groundColor.hexString,
                color: Binding(
                    get: { activeDraft.groundColor.swiftUIColor },
                    set: { next in
                        guard let rgb = PaletteColor.from(next) else { return }
                        setActiveDraft { $0.ground = rgb.hexString }
                    }
                )
            )

            HairRule(color: Look.line)

            surfaceRow(
                title: "Sidebar & Cards",
                subtitle: "Sidebars, decks, and top bars",
                hex: activeDraft.chromeColor.hexString,
                color: Binding(
                    get: { activeDraft.chromeColor.swiftUIColor },
                    set: { next in
                        guard let rgb = PaletteColor.from(next) else { return }
                        setActiveDraft { $0.chrome = rgb.hexString }
                    }
                )
            )

            HairRule(color: Look.line)

            surfaceRow(
                title: "My Message Tint",
                subtitle: "Your own chat bubbles",
                hex: activeDraft.saidColor.hexString,
                color: Binding(
                    get: { activeDraft.saidColor.swiftUIColor },
                    set: { next in
                        guard let rgb = PaletteColor.from(next) else { return }
                        setActiveDraft { $0.said = rgb.hexString }
                    }
                )
            )
        }
        .padding(12)
        .background(Look.panel)
        .clipShape(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.cardRadius : 0, style: .continuous).strokeBorder(Look.line, lineWidth: appLook.isClassic ? 0.5 : 1))
    }

    private func surfaceRow(title: String, subtitle: String, hex: String, color: Binding<Color>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(appLook.isClassic ? .callout.weight(.medium) : .system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.ink)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(Look.faint)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                ColorPicker("", selection: color, supportsOpacity: false)
                    .labelsHidden()
                    .accessibilityLabel(title)
                Text(hex)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Look.ink2)
                    .frame(width: 62, alignment: .trailing)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Look.raised)
            .clipShape(RoundedRectangle(cornerRadius: appLook.isClassic ? Look.controlRadius : 0, style: .continuous))
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Reset to \(basePresetLabel)") {
                if editingDark {
                    applySeedDark(DarkPaletteID(rawValue: darkDraft.base) ?? .midnightSlate)
                } else {
                    applySeedLight(LightPaletteID(rawValue: lightDraft.base) ?? .winterFrost)
                }
            }
            .buttonStyle(SheetSecondaryButtonStyle(classic: appLook.isClassic))

            Spacer()

            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(SheetSecondaryButtonStyle(classic: appLook.isClassic))

            Button(editingDark ? "Save Dark Palette" : "Save Light Palette") {
                saveAndClose()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(SheetPrimaryButtonStyle(classic: appLook.isClassic, accent: PaletteColor(derived.previewAccent).swiftUIColor, onFill: PaletteColor(derived.onFill).swiftUIColor))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(appLook.isClassic ? Look.panel : Look.raised)
    }

    // MARK: - Actions

    private func switchMode(toDark next: Bool) {
        editingDark = next
        let hsb = activeDraft.accentColor.hsb
        accentHue = hsb.h
        accentSaturation = max(0.25, hsb.s)
        accentBrightness = max(0.15, hsb.b)
    }

    private func applySeedLight(_ id: LightPaletteID) {
        lightDraft = CustomPalette.seed(light: id)
        syncSlidersFromActiveAccent()
    }

    private func applySeedDark(_ id: DarkPaletteID) {
        darkDraft = CustomPalette.seed(dark: id)
        syncSlidersFromActiveAccent()
    }

    private func setAccent(_ rgb: PaletteColor) {
        setActiveDraft { $0.accent = rgb.hexString }
        syncSlidersFromActiveAccent()
    }

    private func applyAccentFromHSB() {
        let rgb = PaletteColor(h: accentHue, s: accentSaturation, b: accentBrightness)
        setActiveDraft { $0.accent = rgb.hexString }
    }

    private func syncSlidersFromActiveAccent() {
        let hsb = activeDraft.accentColor.hsb
        accentHue = hsb.h
        accentSaturation = max(0.25, hsb.s)
        accentBrightness = max(0.15, hsb.b)
    }

    private func saveAndClose() {
        if editingDark {
            darkDraft.save(dark: true)
            PaletteStore.setDarkID(.custom)
        } else {
            lightDraft.save(dark: false)
            PaletteStore.setLightID(.custom)
        }
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        dismiss()
    }
}

private struct SheetPrimaryButtonStyle: ButtonStyle {
    let classic: Bool
    let accent: Color
    let onFill: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(classic ? .callout.weight(.semibold) : .system(size: 12, weight: .semibold, design: .monospaced))
            .foregroundStyle(onFill)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: classic ? Look.controlRadius : 0, style: .continuous)
                    .fill(accent)
            )
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private struct SheetSecondaryButtonStyle: ButtonStyle {
    let classic: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(classic ? .callout : .system(size: 12, design: .monospaced))
            .foregroundStyle(Look.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: classic ? Look.controlRadius : 0, style: .continuous)
                    .fill(Look.panel)
            )
            .overlay(
                RoundedRectangle(cornerRadius: classic ? Look.controlRadius : 0, style: .continuous)
                    .strokeBorder(Look.line, lineWidth: 1)
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
