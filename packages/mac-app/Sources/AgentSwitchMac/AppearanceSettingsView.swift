import AgentSwitchMacCore
import SwiftUI

/// Settings › Appearance: Look (`Pixel` / `Classic`), Appearance (`System` / `Light` / `Dark`), independent Light & Dark
/// Color Palettes (6 presets + Custom editor), and the drill-in `Holiday Themes` submenu (`#5564`).
struct AppearanceSettingsView: View {
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.interfaceLook) private var look

    var body: some View {
        Group {
            switch navigation.appearanceSubpage {
            case .root:
                AppearanceRootPage()
            case .holidays:
                HolidayThemesPage()
            }
        }
        .id(navigation.appearanceSubpage)
        .toolbar {
            if look.isClassic, navigation.appearanceSubpage == .holidays {
                ToolbarItem(placement: .navigation) {
                    Button { navigation.appearanceSubpage = .root } label: {
                        Label("Appearance", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                    }
                    .help("Back to Appearance")
                }
            }
        }
    }
}

private enum CustomPaletteEditorMode: String, Identifiable {
    case light, dark
    var id: String { rawValue }
    var isDark: Bool { self == .dark }
}

private struct AppearanceRootPage: View {
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(\.interfaceLook) private var look
    @Environment(\.holidayTheme) private var holidayTheme
    @Environment(\.paletteStamp) private var paletteStamp

    @AppStorage(InterfaceLook.key) private var appearance = InterfaceLook.classic.rawValue
    @AppStorage(AppTheme.key) private var themeRaw = ""
    @AppStorage(LightPaletteID.key) private var lightPaletteRaw = LightPaletteID.default.rawValue
    @AppStorage(DarkPaletteID.key) private var darkPaletteRaw = DarkPaletteID.default.rawValue
    @AppStorage(HolidayTheme.autoKey) private var holidayAuto = true

    @State private var editorMode: CustomPaletteEditorMode?

    private var themeBinding: Binding<AppTheme> {
        Binding(
            get: { AppTheme.load(themeRaw.isEmpty ? nil : themeRaw) },
            set: { next in
                themeRaw = next.rawValue
                UserDefaults.standard.set(next.rawValue, forKey: AppTheme.key)
                NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            }
        )
    }

    private var activeLightID: LightPaletteID {
        LightPaletteID(rawValue: lightPaletteRaw) ?? .default
    }

    private var activeDarkID: DarkPaletteID {
        DarkPaletteID(rawValue: darkPaletteRaw) ?? .default
    }

    private var holidaySummaryBadge: String {
        switch (holidayTheme, holidayAuto) {
        case (.none, true): return "Off · Auto"
        case (.none, false): return "Off"
        case (let active, true): return "\(active.displayName) · Auto"
        case (let active, false): return active.displayName
        }
    }

    var body: some View {
        let _ = paletteStamp
        Form {
            Section {
                if look.isClassic {
                    Picker("Look", selection: $appearance) {
                        ForEach(InterfaceLook.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Appearance", selection: themeBinding) {
                        ForEach(AppTheme.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Text Size") {
                        HStack(spacing: 8) {
                            Text("A").font(.system(size: 11)).foregroundStyle(.secondary)
                            Slider(
                                value: Binding(get: { Double(TextScale.shared.step) }, set: { TextScale.shared.set(Int($0.rounded())) }),
                                in: Double(TextSize.steps.lowerBound)...Double(TextSize.steps.upperBound),
                                step: 1
                            )
                            .frame(width: 170)
                            .accessibilityLabel("Text Size")
                            Text("A").font(.system(size: 17)).foregroundStyle(.secondary)
                            Text(TextSize.label(prose: Double(Look.proseBase(InterfaceLook.load(appearance))), step: TextScale.shared.step))
                                .monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                            Button("Reset") { TextScale.shared.set(0) }.disabled(TextScale.shared.step == 0)
                        }
                    }
                } else {
                    LabeledContent("Look") {
                        PixelSegmentedSwitch(
                            options: InterfaceLook.allCases.map { ($0.label, $0.rawValue) },
                            selection: $appearance,
                            segmentWidth: 90
                        )
                    }
                    LabeledContent("Appearance") {
                        PixelSegmentedSwitch(
                            options: AppTheme.allCases.map { ($0.label, $0) },
                            selection: themeBinding,
                            segmentWidth: 78
                        )
                    }
                    LabeledContent("Text Size") {
                        HStack(spacing: 8) {
                            Text("A").font(.system(size: 10, design: .monospaced)).foregroundStyle(Look.faint).fixedSize()
                            PixelTickSlider(
                                range: TextSize.steps,
                                value: Binding(get: { TextScale.shared.step }, set: { TextScale.shared.set($0) }),
                                width: 112
                            )
                            Text("A").font(.system(size: 14, design: .monospaced)).foregroundStyle(Look.ink2).fixedSize()
                            Text(TextSize.label(prose: Double(Look.proseBase(InterfaceLook.load(appearance))), step: TextScale.shared.step))
                                .font(.system(size: 11.5, design: .monospaced))
                                .monospacedDigit().foregroundStyle(Look.ink2).frame(width: 56, alignment: .trailing)
                            Button("Reset") { TextScale.shared.set(0) }.disabled(TextScale.shared.step == 0)
                        }
                        .fixedSize()
                    }
                }
            } header: {
                SectionLabel("Interface")
            }

            Section {
                lightPaletteRow
                darkPaletteRow
            } header: {
                SectionLabel("Color Palettes")
            }

            Section {
                holidayThemesRow
            } header: {
                SectionLabel("Seasonal")
            }
        }
        .settingsForm()
        .sheet(item: $editorMode) { mode in
            CustomPaletteEditorSheet(initialDark: mode.isDark)
        }
    }

    private var lightPaletteRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Light Palette")
                    .font(look.isClassic ? .body.weight(.medium) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.ink)
                Text(activeLightID.label)
                    .font(look.isClassic ? .callout : .system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
                Spacer()
                Button("Customize…") { editorMode = .light }
                    .buttonStyle(CustomizeLinkButtonStyle(classic: look.isClassic))
            }
            HStack(spacing: 8) {
                ForEach(LightPaletteID.presets, id: \.self) { id in
                    let p = PaletteResolver.preset(light: id, classic: look.isClassic)
                    PaletteSwatchTile(
                        shortLabel: id.shortLabel,
                        ground: PaletteColor(p.ground).swiftUIColor,
                        chrome: PaletteColor(p.chrome).swiftUIColor,
                        accent: PaletteColor(p.previewAccent).swiftUIColor,
                        border: PaletteColor(p.line).swiftUIColor,
                        onAccent: PaletteColor(p.onFill).swiftUIColor,
                        selected: activeLightID == id,
                        isCustom: false,
                        classic: look.isClassic
                    ) {
                        selectLight(id)
                    }
                }
                let customL = CustomPalette.load(dark: false)
                let customResolved = customL.map { PaletteResolver.derive(dark: false, classic: look.isClassic, custom: $0) }
                PaletteSwatchTile(
                    shortLabel: LightPaletteID.custom.shortLabel,
                    ground: PaletteColor(customResolved?.ground ?? 0xF5F8FC).swiftUIColor,
                    chrome: PaletteColor(customResolved?.chrome ?? 0xEBF1F8).swiftUIColor,
                    accent: PaletteColor(customResolved?.previewAccent ?? 0xC82834).swiftUIColor,
                    border: PaletteColor(customResolved?.line ?? 0xCFDCE9).swiftUIColor,
                    onAccent: PaletteColor(customResolved?.onFill ?? 0xFFFFFF).swiftUIColor,
                    selected: activeLightID == .custom,
                    isCustom: true,
                    classic: look.isClassic
                ) {
                    if customL != nil && activeLightID != .custom {
                        selectLight(.custom)
                    } else {
                        editorMode = .light
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var darkPaletteRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Dark Palette")
                    .font(look.isClassic ? .body.weight(.medium) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Look.ink)
                Text(activeDarkID.label)
                    .font(look.isClassic ? .callout : .system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Look.faint)
                Spacer()
                Button("Customize…") { editorMode = .dark }
                    .buttonStyle(CustomizeLinkButtonStyle(classic: look.isClassic))
            }
            HStack(spacing: 8) {
                ForEach(DarkPaletteID.presets, id: \.self) { id in
                    let p = PaletteResolver.preset(dark: id, classic: look.isClassic)
                    PaletteSwatchTile(
                        shortLabel: id.shortLabel,
                        ground: PaletteColor(p.ground).swiftUIColor,
                        chrome: PaletteColor(p.chrome).swiftUIColor,
                        accent: PaletteColor(p.previewAccent).swiftUIColor,
                        border: PaletteColor(p.line).swiftUIColor,
                        onAccent: PaletteColor(p.onFill).swiftUIColor,
                        selected: activeDarkID == id,
                        isCustom: false,
                        classic: look.isClassic
                    ) {
                        selectDark(id)
                    }
                }
                let customD = CustomPalette.load(dark: true)
                let customResolved = customD.map { PaletteResolver.derive(dark: true, classic: look.isClassic, custom: $0) }
                PaletteSwatchTile(
                    shortLabel: DarkPaletteID.custom.shortLabel,
                    ground: PaletteColor(customResolved?.ground ?? 0x0E1621).swiftUIColor,
                    chrome: PaletteColor(customResolved?.chrome ?? 0x17212B).swiftUIColor,
                    accent: PaletteColor(customResolved?.previewAccent ?? 0x4EA4F6).swiftUIColor,
                    border: PaletteColor(customResolved?.line ?? 0x243447).swiftUIColor,
                    onAccent: PaletteColor(customResolved?.onFill ?? 0xFFFFFF).swiftUIColor,
                    selected: activeDarkID == .custom,
                    isCustom: true,
                    classic: look.isClassic
                ) {
                    if customD != nil && activeDarkID != .custom {
                        selectDark(.custom)
                    } else {
                        editorMode = .dark
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var holidayThemesRow: some View {
        Button {
            navigation.appearanceSubpage = .holidays
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Holiday Themes")
                        .font(look.isClassic ? .body.weight(.medium) : .system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Look.ink)
                    Text("Seasonal decorations, festive palettes, and member avatar accents")
                        .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                        .foregroundStyle(Look.faint)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    if holidayTheme.isChristmas {
                        Image(systemName: "snowflake")
                            .font(.system(size: 10, weight: .semibold))
                    } else if holidayTheme.isNewYear {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    Text(holidaySummaryBadge)
                        .font(look.isClassic ? .caption.weight(.medium) : .system(size: 11, weight: .medium, design: .monospaced))
                }
                .foregroundStyle(holidayTheme.decorationsActive ? Color.signal : Look.ink2)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Group {
                        if look.isClassic {
                            Capsule().fill(holidayTheme.decorationsActive ? Color.signal.opacity(0.12) : Look.raised)
                        } else {
                            Rectangle().fill(holidayTheme.decorationsActive ? Color.signal.opacity(0.14) : Look.raised)
                        }
                    }
                )
                .overlay {
                    if !look.isClassic {
                        Rectangle().strokeBorder(holidayTheme.decorationsActive ? Color.signal.opacity(0.6) : Look.line, lineWidth: 1)
                    }
                }
                .fixedSize()

                if look.isClassic {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Look.faint)
                } else {
                    Text(">")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Look.faint)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 3)
        }
        .buttonStyle(.plain)
    }

    private func selectLight(_ id: LightPaletteID) {
        lightPaletteRaw = id.rawValue
        PaletteStore.setLightID(id)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
    }

    private func selectDark(_ id: DarkPaletteID) {
        darkPaletteRaw = id.rawValue
        PaletteStore.setDarkID(id)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
    }
}

/// Compact swatch button showing a palette's ground, chrome strip, and accent corner (or rainbow Custom badge).
private struct PaletteSwatchTile: View {
    let shortLabel: String
    let ground: Color
    let chrome: Color
    let accent: Color
    let border: Color
    let onAccent: Color
    let selected: Bool
    let isCustom: Bool
    let classic: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                ZStack {
                    if isCustom {
                        swatchFill
                            .overlay {
                                LinearGradient(
                                    colors: PaletteEditorTokens.customSwatchGradient,
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                .opacity(selected ? 0.92 : 0.78)
                            }
                            .overlay {
                                ZStack {
                                    Circle().fill(ground.opacity(0.92)).frame(width: 18, height: 18)
                                    Image(systemName: selected ? "slider.horizontal.3" : "plus")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(accent)
                                }
                            }
                    } else {
                        swatchFill
                            .overlay(alignment: .leading) {
                                Rectangle().fill(chrome).frame(width: 16)
                            }
                            .overlay(alignment: .bottomTrailing) {
                                Path { p in
                                    p.move(to: CGPoint(x: 16, y: 0))
                                    p.addLine(to: CGPoint(x: 16, y: 16))
                                    p.addLine(to: CGPoint(x: 0, y: 16))
                                    p.closeSubpath()
                                }
                                .fill(accent)
                                .frame(width: 16, height: 16)
                            }
                            .overlay {
                                if selected {
                                    ZStack {
                                        Circle().fill(accent).frame(width: 16, height: 16)
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 8.5, weight: .bold))
                                            .foregroundStyle(onAccent)
                                    }
                                }
                            }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .clipShape(swatchShape)
                .overlay(
                    swatchShape.strokeBorder(
                        selected ? Color.signal : (hovering ? Look.ink2 : border),
                        lineWidth: selected ? 2 : 1
                    )
                )

                Text(shortLabel)
                    .font(classic ? .system(size: 11, weight: selected ? .semibold : .regular)
                                  : .system(size: 10.5, weight: selected ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(selected ? Look.ink : Look.faint)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var swatchFill: some View {
        if classic {
            RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous).fill(ground)
        } else {
            Rectangle().fill(ground)
        }
    }

    private var swatchShape: AnyInsettableShape {
        if classic {
            AnyInsettableShape(RoundedRectangle(cornerRadius: Look.controlRadius, style: .continuous))
        } else {
            AnyInsettableShape(Rectangle())
        }
    }
}

private struct AnyInsettableShape: InsettableShape, @unchecked Sendable {
    private let makePath: (CGRect) -> Path
    private let makeInset: (CGFloat) -> AnyInsettableShape

    init<S: InsettableShape>(_ shape: S) {
        self.makePath = { rect in shape.path(in: rect) }
        self.makeInset = { amount in AnyInsettableShape(shape.inset(by: amount)) }
    }

    func path(in rect: CGRect) -> Path { makePath(rect) }
    func inset(by amount: CGFloat) -> AnyInsettableShape { makeInset(amount) }
}

private struct CustomizeLinkButtonStyle: ButtonStyle {
    let classic: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(classic ? .callout.weight(.medium) : .system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(Color.signal)
            .opacity(configuration.isPressed ? 0.65 : 1)
    }
}

/// Settings › Appearance › Holiday Themes: extensible seasonal schedule, active holiday list, and Decorations Only toggle.
struct HolidayThemesPage: View {
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.holidayTheme) private var holidayTheme

    @AppStorage(HolidayTheme.autoKey) private var autoEnabled = true
    @AppStorage(HolidayTheme.decorationsOnlyKey) private var decorationsOnly = false

    private var autoBinding: Binding<Bool> {
        Binding(
            get: { autoEnabled },
            set: { next in
                autoEnabled = next
                HolidaySchedule.setAutoEnabled(next)
                let changed = next ? HolidaySchedule.reconcile() : false
                NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
                if changed {
                    NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
                }
            }
        )
    }

    private var decorationsOnlyBinding: Binding<Bool> {
        Binding(
            get: { decorationsOnly },
            set: { next in
                decorationsOnly = next
                HolidaySchedule.setDecorationsOnly(next)
                NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
                NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
            }
        )
    }

    var body: some View {
        Form {
            Section {
                holidayBannerCard
            }

            Section {
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("Auto-Enable on Holidays", isOn: autoBinding)
                    Text("Automatically enables seasonal themes on their dates (Christmas Dec 25, New Year's Day Dec 31 20:00 – Jan 2) and restores your Light/Dark palette afterward. Manual switches are always respected.")
                        .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                        .foregroundStyle(Look.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            } header: {
                SectionLabel("Schedule")
            }

            Section {
                ForEach(HolidayTheme.allCases, id: \.self) { holiday in
                    let isSelected = holidayTheme == holiday
                    Button {
                        HolidaySchedule.userChose(holiday)
                        NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
                        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(holiday.displayName)
                                    .font(look.isClassic ? .body.weight(isSelected ? .semibold : .regular)
                                                         : .system(size: 12.5, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(Look.ink)
                                Text(holiday.subtitle)
                                    .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                                    .foregroundStyle(Look.faint)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            if isSelected {
                                if look.isClassic {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Color.signal)
                                } else {
                                    Text("[x]")
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Color.signal)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            } header: {
                SectionLabel("Active Holiday")
            }

            Section {
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("Decorations Only", isOn: decorationsOnlyBinding)
                    Text("Keep my Light/Dark color palette and only add seasonal decorations, sky accents, and member avatar accents.")
                        .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                        .foregroundStyle(Look.faint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            } header: {
                SectionLabel("Color Behavior")
            }
        }
        .settingsForm()
    }

    private var holidayBannerCard: some View {
        let dark = scheme == .dark
        let showNewYear = holidayTheme.isNewYear || (holidayTheme == .none && HolidaySchedule.activeHoliday() == .newYear)
        let dots = showNewYear
            ? (dark ? NewYearPalette.charmsDark : NewYearPalette.charmsLight)
            : (dark ? ChristmasPalette.bulbsDark : ChristmasPalette.bulbsLight)
        let skyTop = (showNewYear
            ? (dark ? NewYearPalette.skyTopDark : NewYearPalette.skyTopLight)
            : (dark ? ChristmasPalette.skyTopDark : ChristmasPalette.skyTopLight)
        ).opacity(dark ? 0.78 : 0.82)
        let skyMid = (showNewYear
            ? (dark ? NewYearPalette.skyMidDark : NewYearPalette.skyMidLight)
            : (dark ? ChristmasPalette.skyMidDark : ChristmasPalette.skyMidLight)
        ).opacity(dark ? 0.42 : 0.45)
        let bannerTitle = showNewYear ? "New Year's Day Edition" : "Christmas Edition"
        let bannerSubtitle = showNewYear
            ? "Aerial fireworks, champagne-gold garland, avatar starlight, and midnight gold & morning frost palettes — or use Decorations Only over your own palette."
            : "Snowfall, fairy lights, Santa hats, and festive colors — or use Winter Frost / Pine Night year-round under Color Palettes."

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ForEach(0..<10, id: \.self) { idx in
                    if showNewYear {
                        Image(systemName: idx % 2 == 0 ? "sparkle" : "circle.fill")
                            .font(.system(size: idx % 2 == 0 ? 8 : 5, weight: .semibold))
                            .foregroundStyle(dots[idx % dots.count])
                            .frame(width: 8, height: 8)
                    } else {
                        Circle()
                            .fill(dots[idx % dots.count])
                            .frame(width: 6, height: 6)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(bannerTitle)
                        .font(look.isClassic ? .headline : .system(size: 13.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Look.ink)
                    Text(bannerSubtitle)
                        .font(look.isClassic ? .caption : .system(size: 11, design: .monospaced))
                        .foregroundStyle(Look.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(holidayTheme.decorationsActive ? "Active" : (autoEnabled ? "Scheduled" : "Off"))
                    .font(look.isClassic ? .caption.weight(.semibold) : .system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(holidayTheme.decorationsActive ? Color.onSignal : Look.ink2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Group {
                            if look.isClassic {
                                Capsule().fill(holidayTheme.decorationsActive ? Color.signal : Look.raised)
                            } else {
                                Rectangle().fill(holidayTheme.decorationsActive ? Color.signal : Look.raised)
                            }
                        }
                    )
                    .fixedSize()
            }
        }
        .padding(12)
        .background(
            LinearGradient(colors: [skyTop, skyMid], startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .clipShape(
            RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: look.isClassic ? Look.controlRadius : 0, style: .continuous)
                .strokeBorder(Look.line, lineWidth: look.isClassic ? 0.5 : 1)
        )
    }
}
