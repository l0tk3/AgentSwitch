import AgentSwitchKit
import SwiftUI

/// Where 设置 can lead by value: the Mac's details, the Mac's coding sessions and one of them. The demo
/// screens open straight onto them (`-uiDemoScreen mac|sessions|transcript`).
enum SettingsRoute: Hashable {
    case mac, sessions
    case session(SessionSummary)
    /// Clash Integration and a proxy's form (used by ProfilesScreen and Shared Browser).
    case clash
    case proxy(ProxyTarget)
    /// Profiles (user #888): the list, a profile's page, what it has installed.
    case profiles
    case profile(agent: String, id: String)
    case addons(agent: String, id: String)
    /// The password book (phone-passwords/brief.md): the list, an entry.
    case passwords
    case password(PasswordEntry)
    /// Rooms on Mac (Safeguard Rewind + Wait for Unsent Text) and Mac App version/updates.
    case roomsOnMac
    case macApp
    /// Phone-local rooms & topics display settings, and alerts & voice settings.
    case roomsAndTopics
    case alertsAndVoice
    /// What this phone keeps, and clearing it (user #1032).
    case storage
    /// A room's files on the Mac of `ticket` (`RoomsStore.turn`).
    case storageRoom(StorageReport.Room, ticket: Int)
    /// App version and open-source licenses.
    case about
    case licenses
    /// When a member Claude's safeguard flagged goes back (user #2286), set on the Mac.
    case safeguardRewind
    /// Dedicated Appearance page (`#5564`: Look, System/Light/Dark, Light & Dark Color Palettes, Holiday Themes).
    case appearance
    /// Extensible seasonal themes (`#5564`: Auto-Enable, Active Holiday, Decorations Only).
    case holidayThemes
    /// Edge Capability Layer Phase 1 settings & pending approvals (`#6592`).
    case edgeTools
}

/// Preserves pushed Appearance route across `Pixel` ↔ `Classic` root rebuilds (`FollowsLook.id(look.rawValue)`).
@MainActor
private enum SettingsRestore {
    static var path: [SettingsRoute]?
}

/// The Settings tab (app-v0 §5, docs/ui-v0.md): the Mac and its connection on top; the look (Appearance, docs/ui-v0.md
/// §8); the proxies (Clash, the browser's, each profile's; docs/clash-v0.md §9); sounds and reading; the Mac app's new
/// version; the Face ID lock; re-pairing. Rows carry no icons; no footer explains a row (docs/design-rules.md §5.2),
/// only what reports a state or a problem. Pull to refresh re-reads the
/// proxies.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var lock
    @Environment(\.activeHoliday) private var activeHoliday
    @State private var confirmForget = false
    @State private var addingMac = false
    @State private var customPaletteTarget: CustomPaletteTarget?
    @State private var handledEdgeToolsRequest = 0
    @State private var path: [SettingsRoute] = SettingsView.initialPath
    /// Clash status on this Mac; read again when coming back from the Clash page.
    @State private var clash: ClashView?
    /// The rooms' settings on the Mac (lead #2291): kept with the rooms, past this page (review #2331).
    private var roomSettings: RoomSettingsHolder { model.rooms.settings }

    struct CustomPaletteTarget: Identifiable {
        let dark: Bool
        var id: Bool { dark }
    }

    private static var initialPath: [SettingsRoute] {
        if let restored = SettingsRestore.path {
            SettingsRestore.path = nil
            return restored
        }
        #if DEBUG
        return DemoData.settingsPath(UserDefaults.standard.string(forKey: "uiDemoScreen"))
        #else
        return []
        #endif
    }

    var body: some View {
        NavigationStack(path: $path) {
            form
            .christmasTopAtmosphere()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ChristmasToolbarBadge(active: activeHoliday.decorationsActive)
            }
            .navigationDestination(for: SettingsRoute.self) { route in destination(route) }
            .confirmationDialog("移除「\(model.profile?.name ?? "Mac")」？", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { model.forget() }
            } message: {
                Text(model.macs.servers.count > 1 ? "将切换到其他已配对的 Mac" : "之后需要重新扫码配对")
            }
            .sheet(isPresented: $addingMac) { AddMacSheet() }
            .sheet(item: $customPaletteTarget) { target in
                CustomPaletteSheet(initialDark: target.dark).followsLook()
            }
            .onChange(of: model.openEdgeToolsRequest) { _, _ in
                consumeEdgeToolsRequestIfNeeded()
            }
            .onAppear {
                consumeEdgeToolsRequestIfNeeded()
                #if DEBUG
                if customPaletteTarget == nil {
                    let screen = UserDefaults.standard.string(forKey: "uiDemoScreen")
                    if screen == "customlight" { customPaletteTarget = CustomPaletteTarget(dark: false) }
                    else if screen == "customdark" { customPaletteTarget = CustomPaletteTarget(dark: true) }
                }
                #endif
            }
            .task(id: Shown(ticket: model.rooms.turn.ticket, connected: connected)) { await loadClash(); await loadRoomSettings() }
            .refreshable { await loadClash(); await loadRoomSettings() }
            // Back from Clash: what it changed is on its row.
            // Another Mac: none of this one's pages stay open (review #1149: Storage would clear the other's).
            // The turn, not the certificate: one paired again is a new connection, which the open pages do not have.
            .onChange(of: model.rooms.turn.ticket) {
                path = []
                clash = nil
                if let mac = model.profile?.fingerprint { roomSettings.show(mac) }
            }
            .onChange(of: path) { old, new in
                if new.count < old.count, new.isEmpty { Task { await loadClash() } }
            }
        }
    }

    /// The settings' list (Batch 1C, aligned with Android): Current Mac → This Mac → Appearance → This Phone → Storage & About → Remove.
    private var form: some View {
        LookForm {
            macs
            if connected {
                Section {
                    NavigationLink("Passwords", value: SettingsRoute.passwords)
                    NavigationLink("Profiles", value: SettingsRoute.profiles)
                    if let clash {
                        NavigationLink(value: SettingsRoute.clash) {
                            LabeledContent("Clash") {
                                Text(clash.word).mono(13)
                                    .foregroundStyle(clash.todo.isEmpty ? Theme.secondaryInk : Theme.waiting)
                            }
                        }
                    }
                    if !roomSettings.unsupported, roomSettings.settings != nil || roomSettings.problem != nil {
                        NavigationLink("Rooms on Mac", value: SettingsRoute.roomsOnMac)
                    }
                    NavigationLink("Mac App", value: SettingsRoute.macApp)
                } header: {
                    SectionLabel("This Mac")
                }
            }
            AppearanceEntrySection()
            Section {
                NavigationLink("Rooms & Topics", value: SettingsRoute.roomsAndTopics)
                NavigationLink(value: SettingsRoute.alertsAndVoice) {
                    LabeledContent("Alerts & Voice") {
                        Text(model.feedback.settings.sound || model.feedback.settings.voiceMode ? "On" : "Muted")
                            .mono(13).foregroundStyle(Theme.secondaryInk)
                    }
                }
                NavigationLink(value: SettingsRoute.edgeTools) {
                    LabeledContent("Edge Tools") {
                        let pending = model.edge.pendingApprovalCount
                        let count = model.edge.enabledNodeCount(among: model.macs.servers)
                        let word = pending > 0 ? "\(pending) Pending" : (count == 0 ? "Off" : (count == 1 ? "1 Node" : "\(count) Nodes"))
                        Text(word)
                            .mono(13)
                            .foregroundStyle(pending > 0 ? Theme.waiting : Theme.secondaryInk)
                    }
                }
                Toggle("Unlock with \(lock.biometryName)", isOn: Binding(get: { lock.enabled },
                                                                    set: { on in Task { await lock.setEnabled(on) } }))
                if let error = lock.lastError { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
            } header: {
                SectionLabel("This Phone")
            }
            Section {
                NavigationLink("Storage", value: SettingsRoute.storage)
                NavigationLink("About", value: SettingsRoute.about)
            } header: {
                SectionLabel("Storage & About")
            }
            if model.profile != nil {
                Section {
                    Button("Remove This Mac", role: .destructive) { confirmForget = true }
                }
            }
        }
    }

    /// This Mac, the others paired to switch to, and adding one.
    @ViewBuilder private var macs: some View {
        if let current = model.profile {
            Section {
                NavigationLink(value: SettingsRoute.mac) { MacHeader() }
                ForEach(model.macs.servers.filter { $0.fingerprint != current.fingerprint }, id: \.fingerprint) { mac in
                    Button { model.switchTo(mac.fingerprint) } label: {
                        LabeledContent(mac.name) { Text("Switch").mono(13).foregroundStyle(.secondary) }
                    }
                    .foregroundStyle(.primary)
                }
                Button("Add Mac") { addingMac = true }
            }
        }
    }

    @ViewBuilder
    private func destination(_ route: SettingsRoute) -> some View {
        switch route {
        case .mac:
            if let profile = model.profile { MacDetailsView(profile: profile) }
        case .sessions: SessionsView()
        case .session(let session): SessionTranscriptView(session: session)
        case .clash: ClashScreen()
        case .proxy(let target): ProxyFormView(target: target)
        case .profiles: ProfilesView()
        case .profile(let agent, let id): ProfileDetailView(agent: agent, id: id)
        case .addons(let agent, let id): ProfileAddonsView(agent: agent, id: id)
        case .passwords: PasswordsView()
        case .password(let entry): PasswordDetailView(entry: entry)
        case .roomsOnMac: RoomsOnMacPage(holder: roomSettings)
        case .macApp: MacAppPage()
        case .roomsAndTopics: RoomsAndTopicsPage()
        case .alertsAndVoice: AlertsAndVoicePage()
        case .storage: StorageView()
        case .storageRoom(let room, let ticket): RoomStorageView(room: room, ticket: ticket)
        case .about: AboutView()
        case .licenses: OpenSourceLicensesView()
        case .safeguardRewind: SafeguardRewindPage(holder: roomSettings)
        case .appearance: AppearancePage(customize: { dark in customPaletteTarget = CustomPaletteTarget(dark: dark) })
        case .holidayThemes: HolidayThemesView()
        case .edgeTools: EdgeSettingsView()
        }
    }

    private struct Shown: Hashable { let ticket: Int; let connected: Bool }

    private func consumeEdgeToolsRequestIfNeeded() {
        guard model.openEdgeToolsRequest > handledEdgeToolsRequest else { return }
        handledEdgeToolsRequest = model.openEdgeToolsRequest
        if path.last != .edgeTools {
            path.append(.edgeTools)
        }
    }

    private func loadClash() async {
        guard let call = model.macCall else {
            #if DEBUG
            clash = DemoData.clash
            #endif
            return
        }
        guard connected else { return }
        if case .success(let now)? = await call.ask({ try await $0.clash() }), let now { clash = now }
    }

    private func loadRoomSettings() async {
        guard let api = model.api, let mac = model.profile?.fingerprint else {
            #if DEBUG
            if roomSettings.settings == nil { roomSettings.demo(RoomSettings(holdForDraft: true)) }
            #endif
            return
        }
        guard connected else { return }
        await roomSettings.load(mac) { try await api.roomSettings() }
    }

    private var connected: Bool {
        if case .connected = model.connection { return true }
        return false
    }
}

/// Compact `Settings › Appearance` entry row showing the current Look + active palette swatch; drills into `AppearancePage`.
private struct AppearanceEntrySection: View {
    @AppStorage(LightPalettePreset.key) private var lightPaletteRaw = LightPalettePreset.default.rawValue
    @AppStorage(DarkPalettePreset.key) private var darkPaletteRaw = DarkPalettePreset.default.rawValue
    @Environment(\.interfaceLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.holidayDecorationsOnly) private var decorationsOnly
    @Environment(\.paletteSignature) private var paletteSignature

    private var summary: String {
        let paletteName: String = if activeHoliday != .none, !decorationsOnly {
            activeHoliday.displayName
        } else if scheme == .dark {
            DarkPalettePreset.load(darkPaletteRaw).label
        } else {
            LightPalettePreset.load(lightPaletteRaw).label
        }
        return "\(look.label) · \(paletteName)"
    }

    var body: some View {
        let _ = paletteSignature
        let active = ResolvedPalette.current(dark: scheme == .dark, look: look)
        let corner: CGFloat = look.isClassic ? 6 : 0
        Section {
            NavigationLink(value: SettingsRoute.appearance) {
                HStack(spacing: 10) {
                    Text("Appearance")
                        .foregroundStyle(Theme.ink)
                    Spacer(minLength: 8)
                    Text(summary)
                        .mono(13)
                        .foregroundStyle(Theme.secondaryInk)
                        .lineLimit(1)
                    ZStack {
                        Color(rgb: active.ground)
                        DiagonalCornerTriangle().fill(Color(rgb: active.signal))
                    }
                    .frame(width: 22, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                }
            }
        } header: {
            SectionLabel("Appearance")
        }
    }
}

/// Dedicated Appearance page (`Settings › Appearance`, `#5564`):
/// Look (`Pixel` | `Classic`), Appearance (`System` | `Light` | `Dark`), Text Size,
/// independent Light & Dark Color Palettes (6 curated + Custom), and Holiday Themes drill-in.
private struct AppearancePage: View {
    let customize: (Bool) -> Void
    @AppStorage(InterfaceLook.key) private var raw = InterfaceLook.classic.rawValue
    @AppStorage(AppTheme.key) private var themeRaw = AppTheme.system.rawValue
    @AppStorage(RecordTextSize.key) private var textStep = 0
    @AppStorage(LightPalettePreset.key) private var lightPaletteRaw = LightPalettePreset.default.rawValue
    @AppStorage(DarkPalettePreset.key) private var darkPaletteRaw = DarkPalettePreset.default.rawValue
    @AppStorage(CustomPalette.lightKey) private var customLightRaw = ""
    @AppStorage(CustomPalette.darkKey) private var customDarkRaw = ""
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look
    @Environment(\.activeHoliday) private var activeHoliday
    @Environment(\.holidayDecorationsOnly) private var decorationsOnly
    @Environment(\.paletteSignature) private var paletteSignature

    private var textSizeLabel: String {
        textStep == 0 ? "Default" : (textStep > 0 ? "+\(textStep)" : "\(textStep)")
    }

    private var lookSelection: Binding<String> {
        Binding(
            get: { raw },
            set: { next in
                guard next != raw else { return }
                SettingsRestore.path = [.appearance]
                raw = next
                model.syncLive()
            }
        )
    }

    private var themeSelection: Binding<String> {
        Binding(
            get: { AppTheme.load(themeRaw).rawValue },
            set: { next in themeRaw = AppTheme.load(next).rawValue }
        )
    }

    private var holidaySummary: String {
        guard activeHoliday != .none else { return "Off" }
        return decorationsOnly ? "\(activeHoliday.displayName) · Decor" : activeHoliday.displayName
    }

    var body: some View {
        let _ = paletteSignature
        let lightPreset = LightPalettePreset.load(lightPaletteRaw)
        let darkPreset = DarkPalettePreset.load(darkPaletteRaw)
        LookForm {
            Section {
                if look.isClassic {
                    Picker("Look", selection: lookSelection) {
                        ForEach(InterfaceLook.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Appearance", selection: themeSelection) {
                        ForEach(AppTheme.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    Stepper(value: $textStep, in: RecordTextSize.steps) {
                        LabeledContent("Text Size", value: textSizeLabel)
                    }
                } else {
                    PixelSegmentedSwitch(
                        options: InterfaceLook.allCases.map { ($0.label, $0.rawValue) },
                        selection: lookSelection
                    )
                    PixelSegmentedSwitch(
                        options: AppTheme.allCases.map { ($0.label, $0.rawValue) },
                        selection: themeSelection
                    )
                    HStack(spacing: 12) {
                        Text("Text Size").mono(14).foregroundStyle(Theme.ink)
                        Spacer(minLength: 8)
                        PixelStepperControl(
                            label: "Text Size",
                            valueText: textSizeLabel,
                            canDecrement: textStep > RecordTextSize.steps.lowerBound,
                            canIncrement: textStep < RecordTextSize.steps.upperBound,
                            onDecrement: { textStep = max(RecordTextSize.steps.lowerBound, textStep - 1) },
                            onIncrement: { textStep = min(RecordTextSize.steps.upperBound, textStep + 1) }
                        )
                    }
                }
            } header: {
                SectionLabel("Interface")
            }

            Section {
                lightPaletteRow(selected: lightPreset)
                darkPaletteRow(selected: darkPreset)
            } header: {
                SectionLabel("Color Palettes")
            } footer: {
                Text("Light and Dark palettes apply independently; under System, daytime uses Light Palette and nighttime uses Dark Palette.")
            }

            Section {
                NavigationLink(value: SettingsRoute.holidayThemes) {
                    LabeledContent("Holiday Themes") {
                        Text(holidaySummary)
                            .mono(13)
                            .foregroundStyle(activeHoliday == .none ? Theme.secondaryInk : Theme.signal)
                    }
                }
            } header: {
                SectionLabel("Seasonal")
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func lightPaletteRow(selected: LightPalettePreset) -> some View {
        let customPreview = CustomPalette.decodeJSON(customLightRaw) ?? CustomPalette.seed(light: .winterFrost)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Light Palette")
                        .font(look.isClassic ? .body : .system(size: 14, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                    Text(selected.label)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryInk)
                }
                Spacer()
                Button("Customize…") { customize(false) }
                    .font(look.isClassic ? .subheadline : .system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.signal)
                    .buttonStyle(.plain)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LightPalettePreset.curatedCases) { preset in
                        let resolved = ResolvedPalette.preset(light: preset, look: look)
                        PaletteSwatchChip(
                            label: preset.shortLabel,
                            ground: resolved.ground,
                            accent: resolved.signal,
                            selected: selected == preset,
                            isCustom: false
                        ) {
                            lightPaletteRaw = preset.rawValue
                        }
                    }
                    let derived = ResolvedPalette.derive(custom: customPreview, dark: false, look: look)
                    PaletteSwatchChip(
                        label: "Custom",
                        ground: derived.ground,
                        accent: derived.signal,
                        selected: selected == .custom,
                        isCustom: true
                    ) {
                        customize(false)
                    }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 2)
            }
        }
        .padding(.vertical, 2)
    }

    private func darkPaletteRow(selected: DarkPalettePreset) -> some View {
        let customPreview = CustomPalette.decodeJSON(customDarkRaw) ?? CustomPalette.seed(dark: .midnightSlate)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Dark Palette")
                        .font(look.isClassic ? .body : .system(size: 14, design: .monospaced))
                        .foregroundStyle(Theme.ink)
                    Text(selected.label)
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryInk)
                }
                Spacer()
                Button("Customize…") { customize(true) }
                    .font(look.isClassic ? .subheadline : .system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.signal)
                    .buttonStyle(.plain)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(DarkPalettePreset.curatedCases) { preset in
                        let resolved = ResolvedPalette.preset(dark: preset, look: look)
                        PaletteSwatchChip(
                            label: preset.shortLabel,
                            ground: resolved.ground,
                            accent: resolved.signal,
                            selected: selected == preset,
                            isCustom: false
                        ) {
                            darkPaletteRaw = preset.rawValue
                        }
                    }
                    let derived = ResolvedPalette.derive(custom: customPreview, dark: true, look: look)
                    PaletteSwatchChip(
                        label: "Custom",
                        ground: derived.ground,
                        accent: derived.signal,
                        selected: selected == .custom,
                        isCustom: true
                    ) {
                        customize(true)
                    }
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Compact 2-tone diagonal palette swatch chip (matching `04-settings-appearance-holiday.png`) for Light & Dark pickers.
private struct PaletteSwatchChip: View {
    let label: String
    let ground: RGBColor
    let accent: RGBColor
    let selected: Bool
    let isCustom: Bool
    let tap: () -> Void
    @Environment(\.interfaceLook) private var look

    var body: some View {
        let corner: CGFloat = look.isClassic ? 10 : 0
        Button(action: tap) {
            VStack(spacing: 4) {
                ZStack {
                    if isCustom {
                        AngularGradient(
                            colors: [.red, .orange, .yellow, .green, .blue, .purple, .pink, .red],
                            center: .center
                        )
                        .opacity(0.85)
                        Image(systemName: selected ? "checkmark" : "plus")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: look.isClassic ? 11 : 0))
                    } else {
                        Color(rgb: ground)
                        DiagonalCornerTriangle()
                            .fill(Color(rgb: accent))
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color(rgb: accent.bestOnFill))
                                .frame(width: 20, height: 20)
                                .background(Color(rgb: accent), in: RoundedRectangle(cornerRadius: look.isClassic ? 10 : 0))
                        }
                    }
                }
                .frame(width: 44, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(selected ? Theme.signal : Theme.line, lineWidth: selected ? 2 : 1)
                )
                Text(label)
                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular, design: look.isClassic ? .default : .monospaced))
                    .foregroundStyle(selected ? Theme.signal : Theme.secondaryInk)
                    .lineLimit(1)
            }
            .frame(width: 50)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) palette")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DiagonalCornerTriangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.28))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.35, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Where the rooms' topics are found (user #833: 同时开放到设置里): the Topics entry over the rooms list, the 话题
/// button on a room's bar, or both. Kept on this phone.
private struct TopicsSection: View {
    @AppStorage(RoomTopicEntry.key) private var entry = RoomTopicEntry.both.rawValue
    @AppStorage(RoomHeaderStyle.key) private var header = RoomHeaderStyle.compact.rawValue

    var body: some View {
        Section {
            Picker("Find Topics In", selection: $entry) {
                ForEach(RoomTopicEntry.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            Picker("Channel Header", selection: $header) {
                ForEach(RoomHeaderStyle.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
        } header: {
            SectionLabel("Topics")
        } footer: {
            Text("Topics 入口：群列表最上面，一页看完所有群里你关注的话题，能直接回复\n群顶部按钮：群的顶栏「话题」，列出这个群的全部话题")
        }
    }
}

/// The paired Mac on top of 设置: its name and how it is reached right now, in the connection line's words.
private struct MacHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            // The app's mark, with depth (an identity mark of 20 pt and up): lit while connected, dithered while not.
            PixelMarkView(state: model.connection.endpoint == nil ? .off : .idle, pixel: 3)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.profile?.name ?? "Mac").font(.headline)
                HStack(spacing: 6) {
                    PixelSprite(rows: PixelArt.square, pixel: 2, color: color)
                    Text(model.connectionPhase.text).mono(12).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, Theme.Space.xs)
    }

    private var color: Color {
        switch model.connectionPhase {
        case .connected: return Theme.done
        case .slow: return Theme.waiting
        case .updating, .waitingForNetwork, .connecting: return .secondary
        case .lost: return Theme.waiting
        case .unpaired, .certificateChanged: return Theme.failed
        }
    }
}

/// 提示与朗读 (assistant-v0 §3, §4): sounds, haptics, sounding with the silent switch on, reading replies aloud, the
/// reading voice, and the Live Activity on the lock screen and in the Dynamic Island.
private struct FeedbackSection: View {
    @Environment(AppModel.self) private var model
    @State private var liveOn = true

    var body: some View {
        @Bindable var settings = model.feedback.settings
        Section {
            Toggle("Sound", isOn: $settings.sound)
            Toggle("Haptics", isOn: $settings.haptics)
            Toggle("Sound in Silent Mode", isOn: $settings.audibleInSilent).disabled(!settings.sound)
            Toggle("Read Aloud", isOn: $settings.voiceMode)
            NavigationLink("Voice") { SpeechVoiceView() }
            Toggle("Live Activity", isOn: Binding(get: { liveOn }, set: { on in
                liveOn = on
                model.live.enabled = on
                if on { model.syncLive() }
                // The current Mac told whether it may start the card (review #1613).
                model.registerPush()
            }))
            if liveOn && !model.live.allowed {
                Text("已在系统设置中关闭：设置 › AgentSwitch › 实时活动").font(.footnote).foregroundStyle(Theme.waiting)
            }
        } header: {
            SectionLabel("Alerts & Voice")
        }
        .onAppear { liveOn = model.live.enabled }
    }
}

// MARK: - settings subpages (Batch 1C)

private struct RoomsOnMacPage: View {
    let holder: RoomSettingsHolder

    var body: some View {
        LookForm {
            RoomsSettingsSection(holder: holder)
        }
        .navigationTitle("Rooms on Mac")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MacAppPage: View {
    @State private var changelog: ReleaseChangelog?

    var body: some View {
        LookForm {
            MacAppSection { changelog = $0 }
        }
        .navigationTitle("Mac App")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $changelog) { item in
            ReleaseChangelogSheet(
                version: item.version,
                notes: item.notes,
                publishedDate: item.publishedDate,
                releaseURL: item.releaseURL
            )
            .followsLook()
        }
    }
}

private struct RoomsAndTopicsPage: View {
    var body: some View {
        LookForm {
            TopicsSection()
        }
        .navigationTitle("Rooms & Topics")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AlertsAndVoicePage: View {
    var body: some View {
        LookForm {
            FeedbackSection()
        }
        .navigationTitle("Alerts & Voice")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AboutView: View {
    private var versionString: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    var body: some View {
        LookForm {
            Section {
                LabeledContent("Version") {
                    Text(versionString).mono(13).foregroundStyle(Theme.secondaryInk)
                }
                NavigationLink("Open Source Licenses", value: SettingsRoute.licenses)
            } header: {
                SectionLabel("About")
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct OpenSourceLicensesView: View {
    private static let swiftTermLicense = """
    MIT License

    Copyright (c) 2019-2025 Miguel de Icaza

    Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

    The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
    """

    var body: some View {
        LookForm {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("SwiftTerm 1.18.0").font(.headline)
                    Text(Self.swiftTermLicense)
                        .font(.footnote)
                        .foregroundStyle(Theme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            } header: {
                SectionLabel("MIT License")
            }
        }
        .navigationTitle("Open Source Licenses")
        .navigationBarTitleDisplayMode(.inline)
    }
}
