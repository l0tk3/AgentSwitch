import AgentSwitchKit
import SwiftUI

/// Where 设置 can lead by value: the Mac's details, the Mac's coding sessions and one of them. The demo
/// screens open straight onto them (`-uiDemoScreen mac|sessions|transcript`).
enum SettingsRoute: Hashable {
    case mac, sessions
    case session(SessionSummary)
    /// Proxies: the Clash page, and a proxy's form (the shared browser's or a profile's).
    case clash
    case proxy(ProxyTarget)
    /// Profiles (user #888): the list, a profile's page, what it has installed.
    case profiles
    case profile(agent: String, id: String)
    case addons(agent: String, id: String)
    /// The password book (phone-passwords/brief.md): the list, an entry.
    case passwords
    case password(PasswordEntry)
    /// What this phone keeps, and clearing it (user #1032).
    case storage
    /// A room's files on the Mac of `ticket` (`RoomsStore.turn`).
    case storageRoom(StorageReport.Room, ticket: Int)
    /// When a member Claude's safeguard flagged goes back (user #2286), set on the Mac.
    case safeguardRewind
}

/// The Settings tab (app-v0 §5, docs/ui-v0.md): the Mac and its connection on top; the look (Appearance, docs/ui-v0.md
/// §8); the proxies (Clash, the browser's, each profile's; docs/clash-v0.md §9); sounds and reading; the Mac app's new
/// version; the Face ID lock; re-pairing. Rows carry no icons; no footer explains a row (docs/design-rules.md §5.2),
/// only what reports a state or a problem. Pull to refresh re-reads the
/// proxies.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var lock
    @State private var confirmForget = false
    @State private var addingMac = false
    @State private var path: [SettingsRoute] = SettingsView.initialPath
    /// What the Mac has of proxies; read again when coming back from one of their pages.
    @State private var proxies = ProxiesOverview()
    /// The rooms' settings on the Mac (lead #2291): kept with the rooms, past this page (review #2331).
    private var roomSettings: RoomSettingsHolder { model.rooms.settings }

    private static var initialPath: [SettingsRoute] {
        #if DEBUG
        return DemoData.settingsPath(UserDefaults.standard.string(forKey: "uiDemoScreen"))
        #else
        return []
        #endif
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollViewReader { reader in form(reader) }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: SettingsRoute.self) { route in destination(route) }
            .confirmationDialog("移除「\(model.profile?.name ?? "Mac")」？", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { model.forget() }
            } message: {
                Text(model.macs.servers.count > 1 ? "将切换到其他已配对的 Mac" : "之后需要重新扫码配对")
            }
            .sheet(isPresented: $addingMac) { AddMacSheet() }
            .task(id: Shown(ticket: model.rooms.turn.ticket, connected: connected)) { await loadProxies(); await loadRoomSettings() }
            .refreshable { await loadProxies(); await loadRoomSettings() }
            // Back from a proxy's page: what it changed is on its row.
            // Another Mac: none of this one's pages stay open (review #1149: Storage would clear the other's).
            // The turn, not the certificate: one paired again is a new connection, which the open pages do not have.
            .onChange(of: model.rooms.turn.ticket) {
                path = []
                proxies = ProxiesOverview()
                if let mac = model.profile?.fingerprint { roomSettings.show(mac) }
            }
            .onChange(of: path) { old, new in
                if new.isEmpty, !old.isEmpty { Task { await loadProxies() } }
            }
        }
    }

    /// The settings' list; `reader` brings a sample screen's section into view. Apart from the page's modifiers, which the
    /// compiler checked too slowly as one expression (lead #1604).
    private func form(_ reader: ScrollViewProxy) -> some View {
        LookForm {
            macs
            AppearanceSection()
            if connected {
                Section {
                    NavigationLink("Profiles", value: SettingsRoute.profiles)
                    NavigationLink("Passwords", value: SettingsRoute.passwords)
                }
            }
            if connected, !proxies.isEmpty { ProxiesSection(overview: proxies).id("proxies") }
            FeedbackSection()
            TopicsSection().id("topics")
            if connected { RoomsSettingsSection(holder: roomSettings).id("rooms") }
            Section { NavigationLink("Storage", value: SettingsRoute.storage) }
            if connected { MacAppSection() }
            Section {
                Toggle("Unlock with \(lock.biometryName)", isOn: Binding(get: { lock.enabled },
                                                                    set: { on in Task { await lock.setEnabled(on) } }))
                if let error = lock.lastError { Text(error).font(.footnote).foregroundStyle(Theme.failed) }
            } header: {
                SectionLabel("Security")
            }
            Section {
                Button("Remove This Mac", role: .destructive) { confirmForget = true }
            }
        }
        #if DEBUG
        .onAppear {
            if UserDefaults.standard.string(forKey: "uiDemoScreen") == "settingstopics" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { reader.scrollTo("topics", anchor: .center) }
            }
            if UserDefaults.standard.string(forKey: "uiDemoScreen") == "settingsrooms" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { reader.scrollTo("rooms", anchor: .center) }
            }
        }
        .onChange(of: proxies) {
            if UserDefaults.standard.string(forKey: "uiDemoScreen") == "proxies" { reader.scrollTo("proxies", anchor: .center) }
        }
        #endif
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
        case .storage: StorageView()
        case .storageRoom(let room, let ticket): RoomStorageView(room: room, ticket: ticket)
        case .safeguardRewind: SafeguardRewindPage(holder: roomSettings)
        }
    }

    private struct Shown: Hashable { let ticket: Int; let connected: Bool }

    private func loadProxies() async {
        guard let call = model.macCall else {
            #if DEBUG
            proxies = DemoData.proxies
            #endif
            return
        }
        guard connected else { return }
        let last = proxies
        if case .success(let now)? = await call.ask({ await ProxiesOverview.load($0, keeping: last) }) { proxies = now }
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

/// Appearance (docs/ui-v0.md §8, 2026-10-04): `Pixel`, the look of §7 and the default, or `Classic`, a standard app's.
/// Kept on this iPhone (the Mac keeps its own; the user: 设置各记各的) and in force at once: the root draws everything
/// again in the look chosen (Look.swift), this sheet staying open.
private struct AppearanceSection: View {
    @AppStorage(InterfaceLook.key) private var raw = InterfaceLook.classic.rawValue
    @AppStorage(AppTheme.key) private var themeRaw = AppTheme.system.rawValue
    @AppStorage(RecordTextSize.key) private var textStep = 0
    @Environment(AppModel.self) private var model
    @Environment(\.interfaceLook) private var look

    private var textSizeLabel: String {
        textStep == 0 ? "Default" : (textStep > 0 ? "+\(textStep)" : "\(textStep)")
    }

    var body: some View {
        Section {
            if look.isClassic {
                Picker("Appearance", selection: $raw) {
                    ForEach(InterfaceLook.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                // The Live Activity showing now is drawn again in the look chosen.
                .onChange(of: raw) { model.syncLive() }
                Picker("Theme", selection: $themeRaw) {
                    ForEach(AppTheme.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                // The conversation's text (2026-10-08, user: 手机上没有调整字体大小的地方).
                Stepper(value: $textStep, in: RecordTextSize.steps) {
                    LabeledContent("Text Size", value: textSizeLabel)
                }
            } else {
                PixelSegmentedSwitch(
                    options: InterfaceLook.allCases.map { ($0.label, $0.rawValue) },
                    selection: $raw
                )
                .onChange(of: raw) { model.syncLive() }
                PixelSegmentedSwitch(
                    options: AppTheme.allCases.map { ($0.label, $0.rawValue) },
                    selection: $themeRaw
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
            SectionLabel("Appearance")
        }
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
