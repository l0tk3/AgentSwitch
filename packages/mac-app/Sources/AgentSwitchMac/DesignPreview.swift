#if DEBUG
import AgentSwitchMacCore
import AppKit
import SwiftTerm
import SwiftUI

/// `-designPreview <dir>` (debug builds, docs/ui-v0.md §5): loads DemoData, draws the menu panel, every settings page
/// (`-designPreviewOnly browser` only the main window's Browser page; `-designPreviewOnly window` only the main
/// window's pictures and the Live Activity's; `-designPreviewOnly rail` only the main window with its rail put away; `-designPreviewOnly item` only a terminal's own window; `-designPreviewOnly terminals` only the native Terminals page), a few states of the control-v0 pages (a folder problem, a fresh Mac) and each first-run wizard step
/// into PNG files in light and dark, the menu bar's Live Activity
/// (LivePreview) and the main window's bar over each page and through the refresh between pages (MainWindowPreview:
/// `main-*.png`, `main-refresh-*.png`), then exits. It runs before the single-instance lock and never calls `launch()`:
/// no daemon, no port, no poll. Nothing is put on screen: each view is hosted in a window that is never
/// ordered in and drawn with `cacheDisplay`.
@MainActor
enum DesignPreview {
    static let argument = "designPreview"

    static var directory: URL? {
        UserDefaults.standard.string(forKey: argument).map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
    }

    static func run(model: AppModel, into directory: URL) {
        NSApp.setActivationPolicy(.prohibited)
        model.loadDemo()
        Task {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "passwords" {
                    try await MainWindowPreview.renderPasswords(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Passwords) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "christmas" {
                    try await MainWindowPreview.renderChristmas(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Christmas) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "newyear" {
                    try await MainWindowPreview.renderNewYear(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (New Year's Day) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "palettes" {
                    try await MainWindowPreview.renderPalettes(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Palettes) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "holdterminals" {
                    // Settings › General › Terminals: Keep Terminals Running off, on, granted/denied folder states, pending.
                    let mixedFolders: [PtySpawnerService.ProtectedFolder: PtySpawnerService.FolderAccessStatus] = [
                        .desktop: .granted,
                        .downloads: .denied,
                    ]
                    let cases: [(String, Bool, Bool, [PtySpawnerService.ProtectedFolder: PtySpawnerService.FolderAccessStatus], NSAppearance.Name)] = [
                        ("off", false, false, [:], .aqua),
                        ("on", true, true, [:], .aqua),
                        ("on-folders", true, true, mixedFolders, .aqua),
                        ("on-folders-dark", true, true, mixedFolders, .darkAqua),
                        ("turned-on", false, true, [:], .aqua),
                        ("turned-off", true, false, [:], .aqua),
                    ]
                    for (name, applied, chosen, folders, appearanceName) in cases {
                        model.previewHold(applied: applied, chosen: chosen, folders: folders)
                        try await renderSettings(.terminals, model: model, appearance: NSAppearance(named: appearanceName), height: 900,
                                                 to: directory.appendingPathComponent("settings-general-hold-\(name).png"))
                    }
                    FileHandle.standardError.write(Data("design preview (Keep Terminals Running) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "bypass" {
                    model.bypassAllow.demo(true)
                    for (name, look) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                        try await renderSheet(Form { Section { BypassAllowRows() } }.settingsForm().frame(width: 640, height: 200), model: model, appearance: NSAppearance(named: look), to: directory.appendingPathComponent("settings-agents-bypass-\(name).png"))
                    }
                    FileHandle.standardError.write(Data("design preview (Bypass) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "newsession" {
                    try await MainWindowPreview.renderNewSession(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (a channel's new session) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "lights" {
                    // One settings window gone through every page, as a person does: where the window's lights and
                    // its content's top are on each (user #401: 红绿灯的位置不一致). The same on all, or it fails.
                    let navigation = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
                    let window = SettingsWindowController.makeWindow(model: model, navigation: navigation, windowClass: PreviewWindow.self, appearance: NSAppearance(named: .darkAqua))
                    var seen = Set<String>()
                    for tab in SettingsTab.allCases + SettingsTab.allCases.reversed() {
                        navigation.tab = tab
                        try await settle()
                        let close = window.standardWindowButton(.closeButton)
                        let at = close.map { $0.convert($0.bounds, to: nil) } ?? .zero
                        let line = "lights \(Int(at.minX)),\(Int(window.frame.height - at.maxY)) bar \(Int(window.frame.height - window.contentLayoutRect.maxY)) items \(window.toolbar?.items.count ?? -1)"
                        seen.insert(line.components(separatedBy: " items").first!)
                        FileHandle.standardError.write(Data("\(tab.rawValue): \(line)\n".utf8))
                    }
                    exit(seen.count == 1 ? 0 : 1)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "redaction" {
                    // docs/model-gate-v0.md: Settings › Redaction over sample words and logs.
                    RedactionDemo.current = RedactionDemo.make()
                    for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                        try await renderSettings(.redaction, model: model, appearance: NSAppearance(named: appearance), height: 1500,
                                                 to: directory.appendingPathComponent("settings-redaction\(suffix).png"))
                    }
                    // With nodes paired: the Node picker; another node chosen — its switches and words, no logs (user #89-#91).
                    model.loadDemoNodes()
                    try await renderSettings(.redaction, model: model, appearance: NSAppearance(named: .aqua), height: 1500,
                                             to: directory.appendingPathComponent("settings-redaction-nodes.png"))
                    if let peer = model.nodes.nodes.first {
                        try await renderSheet(RedactionSettingsView(node: peer.id).frame(width: 720, height: 900), model: model, appearance: NSAppearance(named: .aqua),
                                              to: directory.appendingPathComponent("settings-redaction-node.png"))
                    }
                    // Switched off: the switch alone (user #343).
                    if let d = RedactionDemo.current {
                        RedactionDemo.current = .init(state: d.state.turnedOff, logs: d.logs, rooms: d.rooms, roomWords: d.roomWords, said: nil)
                        try await renderSettings(.redaction, model: model, appearance: NSAppearance(named: .aqua), to: directory.appendingPathComponent("settings-redaction-off.png"))
                        // A room's words, in the room's own menu (Words…).
                        for (suffix, appearance) in [("", NSAppearance.Name.aqua)] {
                            let rooms = RoomsModel()
                            rooms.show(demoWords: d.roomWords + d.state.words.filter { $0.replace != nil }, said: d.said)
                            let host = NSHostingView(rootView: RoomWordsSheet(model: rooms).padding(24).background(Color(nsColor: .windowBackgroundColor)))
                            host.appearance = NSAppearance(named: appearance)
                            host.frame = NSRect(x: 0, y: 0, width: 648, height: 520)
                            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                            window.contentView = host
                            window.appearance = host.appearance
                            try await settle()
                            try write(host, to: directory.appendingPathComponent("room-words\(suffix).png"))
                            window.close()
                        }
                    }
                    FileHandle.standardError.write(Data("design preview (Redaction) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "engineversions" {
                    // camoufox-versions/brief.md: the version table over made-up rows, light and dark.
                    for (suffix, look) in [("", NSAppearance(named: .aqua)), ("-dark", NSAppearance(named: .darkAqua))] {
                        let box = BrowserIdentityModel(service: { nil }, sealer: nil)
                        box.preview(identity: nil, engine: nil, inUse: "camoufox", open: false, versions: BrowserIdentityDemo.versions)
                        try await renderSheet(EngineVersionsSheet(model: box, initial: BrowserIdentityDemo.versions.rows.first?.id), model: model, appearance: look,
                                              to: directory.appendingPathComponent("engine-versions\(suffix).png"))
                    }
                    FileHandle.standardError.write(Data("design preview (engine versions) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "browser" {
                    try await MainWindowPreview.renderBrowser(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Browser) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "browsers" {
                    try await MainWindowPreview.renderBrowsers(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (the browsers) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "files" {
                    // docs/files-v0.md: the Files column over a made-up disk, in the main window on Terminals.
                    model.loadDemoNodes()
                    try await FilesDesignPreview.render(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (files) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "nodes" {
                    // docs/mesh-v0.md: Settings › Nodes with two nodes and a phone, and the link sheet with a link read back.
                    model.loadDemoNodes()
                    let link = try PairingLink.make(PairingPayload(name: "Mac mini", port: 4713, fp: DemoData.nodeList.nodes[0].fingerprint, code: "K7QD-2M9F",
                                                                   lan: ["192.168.1.30"], tailnet: ["mac-mini.tail2c41.ts.net"], bonjour: "AgentSwitch on Mac mini", gate: nil))
                    for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                        let look = NSAppearance(named: appearance)
                        try await renderSettings(.nodes, model: model, appearance: look, to: directory.appendingPathComponent("settings-nodes\(suffix).png"))
                        try await renderSheet(PairWithLinkSheet(link: link), model: model, appearance: look, to: directory.appendingPathComponent("nodes-link\(suffix).png"))
                    }
                    try await MainWindowPreview.renderNodes(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (nodes) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "menus" {
                    // The menus across the top of the screen (AppMenus.swift, user #584), as AppKit holds them: a line an
                    // item — its title, its key, dimmed or not — for the page the main window opens on.
                    model.loadDemo()
                    try await settle()
                    func lines(_ menu: NSMenu, _ depth: Int) -> [String] {
                        menu.update()
                        return menu.items.flatMap { item -> [String] in
                            if item.isSeparatorItem { return [String(repeating: "  ", count: depth) + "—"] }
                            var mods = ""
                            let m = item.keyEquivalentModifierMask
                            if m.contains(.control) { mods += "⌃" }; if m.contains(.option) { mods += "⌥" }
                            if m.contains(.shift) { mods += "⇧" }; if m.contains(.command) { mods += "⌘" }
                            let key = item.keyEquivalent == "\t" ? "⇥" : item.keyEquivalent.uppercased()
                            let line = String(repeating: "  ", count: depth) + item.title + (key.isEmpty ? "" : "  \(mods)\(key)") + (item.isEnabled ? "" : "  (dimmed)")
                            return [line] + (item.submenu.map { lines($0, depth + 1) } ?? [])
                        }
                    }
                    let text = lines(NSApp.mainMenu ?? NSMenu(), 0).joined(separator: "\n") + "\n"
                    try text.write(to: directory.appendingPathComponent("menus.txt"), atomically: true, encoding: .utf8)
                    FileHandle.standardError.write(Data("design preview (menus) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "addons" {
                    // Settings › Add-Ons over DemoData's profiles: every profile at once, each add-on with how many have it.
                    for (name, appearance) in [("settings-addons-dark", NSAppearance(named: .darkAqua)), ("settings-addons", NSAppearance(named: .aqua))] {
                        try await renderSettings(.agents, place: .addons("claude-code"), model: model, appearance: appearance, height: 760, to: directory.appendingPathComponent("\(name).png"))
                    }
                    // The other agents (user #567): each opened on its own, dark.
                    for agent in ProfileAgent.shown where !agent.isClaude {
                        try await renderSettings(.agents, place: .addons(agent.id), model: model, appearance: NSAppearance(named: .darkAqua), height: 560, to: directory.appendingPathComponent("settings-addons-\(agent.id).png"))
                    }
                    FileHandle.standardError.write(Data("design preview (Add-Ons) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "logos" {
                    // The agents' marks in the simple view's head (user #582) and the bar's view switch (user #583).
                    let look = InterfaceLook.current.isClassic ? "classic" : "pixel"
                    let sheet = VStack(alignment: .leading, spacing: 18) {
                        HStack(spacing: 14) { ForEach(["claude-code", "codex", "opencode", "pi", "grok", "agy"], id: \.self) { AgentLogo(harness: $0, size: 38) } }
                        HStack(spacing: 14) { ForEach(["claude-code", "codex", "opencode", "pi", "grok", "agy"], id: \.self) { AgentLogo(harness: $0, size: 34, bare: true) } }
                        // The simple view's head as TerminalRecordPane draws it (user #535: no frame round the mark).
                        ForEach(["codex", "claude-code"], id: \.self) { agent in
                            HStack(alignment: .top, spacing: 12) {
                                AgentLogo(harness: agent, size: 34, bare: true).padding(.top, 4)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("demo-app").font(.system(size: 17, weight: .semibold)).foregroundStyle(Look.ink)
                                    Text(TerminalListText.agentName(agent)).mono(11.5).foregroundStyle(Look.ink2)
                                    Text("~/Projects/demo-app").font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Look.ink2)
                                }
                            }
                        }
                        HStack(spacing: 14) { ViewSwitch(simple: true) {}; ViewSwitch(simple: false) {} }
                    }.padding(24)
                    for (name, appearance) in [("logos-\(look)", NSAppearance(named: .aqua)), ("logos-\(look)-dark", NSAppearance(named: .darkAqua))] {
                        try await renderSheet(sheet, model: model, appearance: appearance, to: directory.appendingPathComponent("\(name).png"))
                    }
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "push" {
                    // Settings › General › Push Notifications over made-up phones: Phone Only, Relay being set, Relay in use, a refused address.
                    try await PushPreview.render(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "markdown" {
                    // A Markdown file as it reads (user #1764): rendered, its source, a large one.
                    try await MarkdownDocPreview.render(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "storage" {
                    // 设置 › Storage (docs/files-v0.md §17) over made-up figures: the page, and a room's files with a pick.
                    try await StoragePreview.render(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "profiles" {
                    // A profile's own proxy (docs/profiles-v0.md §4): the sheet once it was applied and checked, and
                    // one whose proxy let nothing out.
                    let dark = NSAppearance(named: .darkAqua)
                    let checked = AgentProfile(id: "abc123def0", name: "work", proxy: BrowserProxy(server: "http://proxy.example:8080", username: "me", sealed: true), exit: ProfileExit(ip: "203.0.113.9", place: "Tokyo"))
                    try await renderSheet(ProfileProxySheet(agent: .claude, profile: checked) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-proxy.png"))
                    // A Codex profile without a folder of its own, given one (user #858): every copy ticked to begin with.
                    for (suffix, look) in [("-dark", dark), ("", NSAppearance(named: .aqua))] {
                        try await renderSheet(CodexIsolateSheet(profile: AgentProfile(id: "c0dex00001", name: "team")) { _ in }, model: model, appearance: look,
                                              to: directory.appendingPathComponent("codex-isolate\(suffix).png"))
                    }
                    let down = AgentProfile(id: "abc123def0", name: "work", proxy: BrowserProxy(server: "socks5://10.0.0.2:1080"))
                    try await renderSheet(ProfileProxySheet(agent: .claude, profile: down, problem: "经这个代理连不出去（the proxy answered 502）。") { _ in }, model: model, appearance: dark,
                                          to: directory.appendingPathComponent("profile-proxy-down.png"))
                    // What a profile takes from `Default` (§3.8): the list, by kind and by item.
                    try await renderSheet(ProfileCopiesDemo(), model: model, appearance: dark, to: directory.appendingPathComponent("profile-copies.png"))
                    try await renderSheet(ProfileCopiesDemo(), model: model, appearance: NSAppearance(named: .aqua), to: directory.appendingPathComponent("profile-copies-light.png"))
                    // A new profile (§3.6): one that pays by a key, where both ways are offered and where the key is the only one.
                    try await renderSheet(ProfileNewSheet(agent: .claude, kinds: ["api", "subscription"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-key.png"))
                    try await renderSheet(ProfileNewSheet(agent: .claude, kinds: ["subscription", "api"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-account.png"))
                    try await renderSheet(ProfileNewSheet(agent: .codex, kinds: ["subscription", "api"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-codex.png"))
                    try await renderSheet(ProfileNewSheet(agent: .codex, kinds: ["api", "subscription"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-codex-key.png"))
                    // Antigravity pays by a Gemini key only: no Account / API Key choice, the three fields straight away.
                    try await renderSheet(ProfileNewSheet(agent: .agy, kinds: ["api"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-agy.png"))
                    // OpenCode's pays by a key at an address and a model that must be given (§3.6.3).
                    try await renderSheet(ProfileNewSheet(agent: .opencode, kinds: ["api"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-opencode.png"))
                    try await renderSheet(ProfileNewSheet(agent: .grok, kinds: ["subscription"]) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-new-grok.png"))
                    try await renderSheet(ProfileRenameSheet(agent: .grok, profile: AgentProfile(id: "gr0k000001", name: "work", account: "work@example.com", color: "violet")) { _ in }, model: model, appearance: dark, to: directory.appendingPathComponent("profile-rename-grok.png"))
                    FileHandle.standardError.write(Data("design preview (a profile's proxy) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "clash" {
                    try await MainWindowPreview.renderClash(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Clash) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "showcase" {
                    let look = InterfaceLook.current.isClassic ? "classic" : "pixel"
                    try await MainWindowPreview.renderShowcase(model: model, into: directory)
                    RedactionDemo.current = RedactionDemo.make()
                    try await renderSettings(.redaction, model: model, appearance: NSAppearance(named: .aqua), height: 880,
                                             activeSwitches: true,
                                             to: directory.appendingPathComponent("showcase-redaction-\(look).png"))
                    let healthy = try JSONDecoder().decode(ProfileHealth.self, from: Data(#"{"status":"healthy","checkedAt":1794630000000,"message":"Connected","windows":[{"label":"5h","usedPercent":23,"resetsAt":1794640000},{"label":"7d","usedPercent":61,"resetsAt":1794700000}]}"#.utf8))
                    let health = ["claude-code.default": healthy, "claude-code.abc123def0": healthy, "claude-code.abc123def1": healthy]
                    try await renderSettings(.agents, place: .agent("claude-code"), health: health, model: model, appearance: NSAppearance(named: .aqua), height: 1050,
                                             activeSwitches: true,
                                             to: directory.appendingPathComponent("showcase-profiles-\(look).png"))
                    FileHandle.standardError.write(Data("design preview (the README's windows) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "channelsettings" {
                    // The rooms' settings made up, nothing asked of a service (Safeguard Rewind, lead #2493).
                    model.roomSettings.demo(RoomSettings(holdForDraft: true))
                    // Each typing style for the picture only: in the arguments' domain, not written to the defaults.
                    let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
                    let nav = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
                    for style in RoomTypingStyle.allCases {
                        UserDefaults.standard.setVolatileDomain(arguments.merging([RoomTypingStyle.key: style.rawValue]) { _, new in new }, forName: UserDefaults.argumentDomain)
                        try await renderSheet(RoomSettingsView().environment(nav).frame(width: 640, height: 900), model: model, appearance: NSAppearance(named: .darkAqua), to: directory.appendingPathComponent("channel-settings-\(style.rawValue).png"))
                    }
                    UserDefaults.standard.setVolatileDomain(arguments.merging([RoomTypingStyle.key: RoomTypingStyle.hop.rawValue]) { _, new in new }, forName: UserDefaults.argumentDomain)
                    try await renderSheet(RoomSettingsView().environment(nav).frame(width: 640, height: 900), model: model, appearance: NSAppearance(named: .aqua), to: directory.appendingPathComponent("channel-settings-light.png"))
                    // With paired nodes, the node's own picked: the other way.
                    model.demoBackend?.set(nodes: true)
                    model.nodes.loadDemo(DemoData.nodeList)
                    model.roomSettings.demo(RoomSettings(safeguardRewind: .fallback, holdForDraft: false, quietMentions: true))
                    for (tail, look) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                        try await renderSettings(.channels, model: model, appearance: NSAppearance(named: look), height: 900, to: directory.appendingPathComponent("channel-settings-nodes\(tail).png"))
                    }
                    UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "topics" {
                    try await MainWindowPreview.renderTopics(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "topicsab" {
                    try await TopicsABPreview.render(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "roomchain" {
                    try await MainWindowPreview.renderChain(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "roomfold" {
                    try await MainWindowPreview.renderFolded(model: model, into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "rooms" {
                    try await MainWindowPreview.renderRooms(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Chat Room) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "rail" {
                    try await MainWindowPreview.renderRail(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (the rail put away) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "room" {
                    try await RoomPreview.run(into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "prose-select" {
                    try await ProseSelectProbe.run(into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "record-turn" {
                    try await RecordTurnProbe.run(into: directory)
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "terminals" {
                    try await TerminalsPagePreview.render(into: directory)
                    FileHandle.standardError.write(Data("design preview (the Terminals page) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "item" {
                    try await TerminalWindowPreview.render(into: directory)
                    FileHandle.standardError.write(Data("design preview (a terminal's own window) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "window" {
                    try LivePreview.render(into: directory)
                    try await MainWindowPreview.render(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (main window, Live Activity) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "desk" {
                    model.loadDemoNodes()
                    let remote = model.nodes.nodes.first?.id
                    for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                        try await renderSettings(.desk, model: model, appearance: NSAppearance(named: appearance), height: 760,
                                                 to: directory.appendingPathComponent("settings-desk-local\(suffix).png"))
                        if let remote {
                            try await renderSettings(.desk, deskNode: remote, model: model, appearance: NSAppearance(named: appearance), height: 760,
                                                     to: directory.appendingPathComponent("settings-desk-remote\(suffix).png"))
                        }
                    }
                    FileHandle.standardError.write(Data("design preview (Dispatch) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "record-work-summary" {
                    try await renderRecordWorkSummary(into: directory)
                    FileHandle.standardError.write(Data("design preview (Record Work Summary) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "edge" {
                    try await renderEdge(model: model, into: directory)
                    FileHandle.standardError.write(Data("design preview (Edge Tools) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                if UserDefaults.standard.string(forKey: "designPreviewOnly") == "agents" {
                    for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                        try await renderAgents(model: model, appearance: NSAppearance(named: appearance), suffix: suffix, into: directory)
                    }
                    FileHandle.standardError.write(Data("design preview (Agents) written to \(directory.path)\n".utf8))
                    exit(0)
                }
                for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                    let look = NSAppearance(named: appearance)
                    model.loadDemo()
                    await model.control.loadWorkDir(model.client)
                    try await renderMenu(model: model, appearance: look, to: directory.appendingPathComponent("menu\(suffix).png"))
                    model.pairingSession.reset()
                    try await renderSettings(.pairing, model: model, appearance: look, pressGenerate: false,
                                             to: directory.appendingPathComponent("settings-pairing-idle\(suffix).png"))
                    for tab in SettingsTab.allCases {
                        let file = directory.appendingPathComponent("settings-\(tab.rawValue)\(suffix).png")
                        try await renderSettings(tab, model: model, appearance: look, to: file)
                    }
                    model.errorMessage = "无法打开网页控制台：无法连接服务：127.0.0.1:4711 Could not connect to the server."
                    try await renderSettings(.nodes, model: model, appearance: look,
                                             to: directory.appendingPathComponent("settings-error\(suffix).png"))
                    model.errorMessage = nil
                    try await renderVariants(model: model, appearance: look, suffix: suffix, into: directory)
                    if tall {
                        for tab in SettingsTab.allCases {
                            let file = directory.appendingPathComponent("tall-\(tab.rawValue)\(suffix).png")
                            try await renderSettings(tab, model: model, appearance: look, height: 1500, to: file)
                        }
                    }
                }
                try LivePreview.render(into: directory)
                model.loadDemo()
                try await MainWindowPreview.render(model: model, into: directory)
                FileHandle.standardError.write(Data("design preview written to \(directory.path)\n".utf8))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("design preview failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
    }

    /// `-designPreviewOnly agents`: 设置 › Agents as this Mac was when it was drawn, on a Mac with nothing installed, and
    /// with everything there is (docs/design/concepts/agents.html `?s=today|fresh|full`).
    private static func renderAgents(model: AppModel, appearance: NSAppearance?, suffix: String, into directory: URL) async throws {
        func file(_ name: String) -> URL { directory.appendingPathComponent("\(name)\(suffix).png") }
        model.loadDemo()
        // New Sessions Use ACP (acp-build/brief.md): one on, one built in, one whose adapter is being installed, one not offered
        // yet (its protected paths unchecked over ACP), one whose install failed.
        AcpRow.demo = AcpSettings(agents: [
            "claude-code": AcpAgent(on: false, ready: false, needs: "later", version: "0.23.1"),
            "codex": AcpAgent(on: false, ready: false, needs: "install", version: nil, installing: true),
            "opencode": AcpAgent(on: false, ready: true, needs: nil, version: nil),
            "pi": AcpAgent(on: false, ready: false, needs: "install", version: nil, error: "下载失败：没有网络连接。"),
            "grok": AcpAgent(on: false, ready: true, needs: nil, version: nil),
            "agy": AcpAgent(on: true, ready: true, needs: nil, version: nil),
        ])
        defer { AcpRow.demo = nil }
        BypassAllowRows.demo = true
        defer { BypassAllowRows.demo = nil }
        model.bypassAllow.demo(true)
        try await renderSettings(.agents, model: model, appearance: appearance, height: 900, to: file("settings-agents"))
        model.loadDemoAgents(fresh: true)
        try await renderSettings(.agents, model: model, appearance: appearance, height: 900, to: file("settings-agents-fresh"))
        // One agent's page and one profile's (user #4704), over DemoData's profiles.
        model.loadDemoAgents()
        let healthy = try JSONDecoder().decode(ProfileHealth.self, from: Data(#"{"status":"healthy","checkedAt":1794630000000,"message":"Connected","windows":[{"label":"5h","usedPercent":23,"resetsAt":1794640000},{"label":"7d","usedPercent":61,"resetsAt":1794700000}]}"#.utf8))
        let health = ["pi.p100000001": healthy, "claude-code.abc123def0": healthy]
        for agent in ProfileAgent.shown {
            try await renderSettings(.agents, place: .agent(agent.id), health: health, model: model, appearance: appearance, height: 860, to: file("settings-agent-\(agent.id)"))
        }
        for (name, agent, id) in [("pi-relay", "pi", "p100000001"), ("claude-default", "claude-code", "default"), ("claude-work", "claude-code", "abc123def0"), ("claude-relay", "claude-code", "abc123def2"),
                                  ("codex-team", "codex", "c0dex00001"), ("grok-default", "grok", "default"), ("opencode-default", "opencode", "default"), ("agy-key", "agy", "a900000001")] {
            try await renderSettings(.agents, place: .profile(agent: agent, id: id), health: health, model: model, appearance: appearance, height: 700, to: file("settings-profile-\(name)"))
        }
        // Everything installed; OpenCode's folder is not on the shell's PATH, so the foot of the page says what to add.
        model.loadDemoAgents(full: true)
        let home = model.paths.userHome.path
        model.setDemoShellPath("/opt/homebrew/bin:\(home)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        try await renderSettings(.agents, model: model, appearance: appearance, height: 760, to: file("settings-agents-full"))
        try await renderSettings(.agents, place: .agent("codex"), model: model, appearance: appearance, height: 860, to: file("settings-agent-codex-full"))
        model.setDemoShellPath(DemoData.path(home: home))
        // Jobs on their rows: a beta on its way, a pinned version being checked, a download that did not match.
        model.loadDemoAgents()
        model.agentJobs = [
            "claude-code": AgentJob(agent: .claude, row: "missing:beta", source: .beta, version: "2.1.291", phase: .downloading(received: 112_400_000, total: 233_211_568)),
            "codex": AgentJob(agent: .codex, row: "missing:stable", source: .stable, version: "0.160.1", phase: .installing),
            "opencode": AgentJob(agent: .opencode, row: "missing:beta", source: .beta, version: "0.0.0-beta-19507", phase: .verifying,
                                 error: "下载的文件与官方校验值不符，已丢弃。未做任何更改。"),
            "pi": AgentJob(agent: .pi, row: "stable", source: .stable, version: "1.0.4", phase: .updating),
        ]
        // Grok's own updater at work (agents-v0 §13).
        model.agentExtraJobs = ["grok": AgentExtraJob(id: "grok", phase: .updating)]
        try await renderSettings(.agents, model: model, appearance: appearance, height: 900, to: file("settings-agents-jobs"))
        for agent in ["claude-code", "opencode"] {
            try await renderSettings(.agents, place: .agent(agent), model: model, appearance: appearance, height: 860, to: file("settings-agent-\(agent)-jobs"))
        }
        model.agentJobs = [:]
        model.agentExtraJobs = [:]
        // A fresh Mac: the checklist and the wizard's first step offer `Install` on a missing executor's row; here
        // Codex's is on its way (agents-v0 §8).
        model.loadDemo(fresh: true)
        model.agentJobs = [
            "codex": AgentJob(agent: .codex, row: "missing:stable", source: .stable, version: "0.160.1", phase: .installing),
        ]
        try await renderSettings(.environment, model: model, appearance: appearance, to: file("settings-agents-checklist"))
        try await renderWizard(.executors, model: model, appearance: appearance, to: file("settings-agents-wizard"))
        model.agentJobs = [:]
        model.loadDemo()
    }

    /// The control-v0 states: a work dir the daemon cannot use, and a fresh Mac (menu, 环境, the wizard).
    private static func renderVariants(model: AppModel, appearance: NSAppearance?, suffix: String, into directory: URL) async throws {
        func file(_ name: String) -> URL { directory.appendingPathComponent("\(name)\(suffix).png") }
        guard let backend = model.demoBackend else { return }
        let home = model.paths.userHome.path
        backend.set(workDir: "/Volumes/Archive/tasks", problem: "无法写入（权限不足）")
        await model.control.loadWorkDir(model.client)
        model.control.showDemoWorkDirProblem("无法使用主目录本身，请选择其中的子文件夹")
        try await renderSettings(.terminals, model: model, appearance: appearance, to: file("settings-general-workdir-problem"))
        model.control.showDemoWorkDirProblem(nil)
        backend.set(workDir: WorkDirSettings.fallbackDefault(home: home), problem: nil)
        await model.control.loadWorkDir(model.client)

        model.loadDemo(fresh: true)
        try await renderMenu(model: model, appearance: appearance, to: file("menu-fresh"))
        try await renderSettings(.environment, model: model, appearance: appearance, to: file("settings-environment-fresh"))
        for step in SetupStep.allCases {
            try await renderWizard(step, model: model, appearance: appearance, to: file("wizard-\(step.rawValue + 1)-\(step)"))
        }
        model.loadDemo()
    }

    /// A sheet's content as it would sit on its window, at its own size.
    static func renderSheet<Content: View>(_ view: Content, model: AppModel, appearance: NSAppearance?, to file: URL) async throws {
        let root = view
            .environment(model)
            .environment(\.interfaceLook, InterfaceLook.current)
            .environment(\.appTheme, AppTheme.current)
            .environment(\.holidayTheme, HolidaySchedule.loadActive())
            .environment(\.paletteStamp, PaletteStore.stamp())
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = PreviewWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        try await settle()
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        window.setContentSize(host.frame.size)
        try await settle()
        try write(host, to: file)
        window.close()
    }

    /// A wizard step as the sheet shows it, without the window behind.
    private static func renderWizard(_ step: SetupStep, model: AppModel, appearance: NSAppearance?, to file: URL) async throws {
        let navigation = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        navigation.wizardStep = step
        let root = SetupWizardView()
            .environment(model)
            .environment(navigation)
            .environment(\.interfaceLook, InterfaceLook.current)
            .environment(\.appTheme, AppTheme.current)
            .environment(\.holidayTheme, HolidaySchedule.loadActive())
            .environment(\.paletteStamp, PaletteStore.stamp())
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: SetupWizardView.size)
        let window = PreviewWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false   // ARC owns it; close() only stops the view's tasks
        window.appearance = appearance
        window.contentView = host
        try await settle()
        try write(host, to: file)
        window.close()
    }

    private static func renderMenu(model: AppModel, appearance: NSAppearance?, to file: URL) async throws {
        let root = MenuContentView()
            .environment(model)
            .environment(\.interfaceLook, InterfaceLook.current)
            .environment(\.appTheme, AppTheme.current)
            .environment(\.holidayTheme, HolidaySchedule.loadActive())
            .environment(\.paletteStamp, PaletteStore.stamp())
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = PreviewWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        try await settle()
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        window.setContentSize(host.frame.size)
        try await settle()
        try write(host, to: file)
    }

    /// `-designPreviewTall YES`: every page again, 1500 pt high, to see a whole page at once.
    private static var tall: Bool { UserDefaults.standard.bool(forKey: "designPreviewTall") }

    /// Off-screen `NSApp.setActivationPolicy(.prohibited)` leaves AppKit's `NSSwitch` in inactive grey even when ON;
    /// showcase captures opt into active-accent switch rendering so ON toggles read unambiguously.
    static var useActiveSwitches = false

    @ViewBuilder static func wrapSettings<V: View>(_ view: V) -> some View {
        if useActiveSwitches {
            view.toggleStyle(PreviewActiveSwitchStyle())
        } else {
            view
        }
    }

    /// One page in the settings window.
    static func renderSettings(_ tab: SettingsTab, place: AgentPlace = .list, appearanceSubpage: SettingsNavigation.AppearanceSubpage = .root, deskNode: String? = nil, health: [String: ProfileHealth] = [:], model: AppModel, appearance: NSAppearance?, pressGenerate: Bool = true,
                               height: CGFloat? = nil, activeSwitches: Bool = false, to file: URL) async throws {
        let prevSwitches = useActiveSwitches
        useActiveSwitches = activeSwitches
        defer { useActiveSwitches = prevSwitches }
        let navigation = SettingsNavigation(wizardStore: SetupWizardStore(defaults: nil))
        navigation.tab = tab
        navigation.appearanceSubpage = appearanceSubpage
        navigation.agents.go(place)
        navigation.deskNode = deskNode
        let window = SettingsWindowController.makeWindow(model: model, navigation: navigation, windowClass: PreviewWindow.self,
                                                         appearance: appearance)
        if let height { window.setContentSize(NSSize(width: SettingsWindowController.contentSize.width, height: height)) }
        if tab == .agents {
            await navigation.agents.loadProfiles(model.client(on: navigation.agents.node))
            await model.bypassAllow.load(navigation.agents.node ?? "", model.client(on: navigation.agents.node))
        }
        try await settle()
        if !health.isEmpty { navigation.agents.showDemo(health: health); try await settle() }
        if InterfaceLook.current.isClassic { try checkSidebar(window) }
        if tab == .pairing && pressGenerate && model.pairingSession.pairing == nil {
            await model.pairingSession.start(model: model)
            try await settle()
        }
        // The frame view: the title bar and the traffic lights along with the content.
        try write(window.contentView?.superview ?? window.contentView!, to: file)
        window.close()
    }

    /// Every page's row in the sidebar is one the list will select: asked of the list itself, the way a click asks.
    /// A picture cannot show this — on 2026-10-06 the first group drew as ever and took no click.
    private static func checkSidebar(_ window: NSWindow) throws {
        func outlines(_ view: NSView) -> [NSOutlineView] { (view as? NSOutlineView).map { [$0] } ?? view.subviews.flatMap(outlines) }
        guard let content = window.contentView, let sidebar = outlines(content).first, let delegate = sidebar.delegate,
              delegate.responds(to: #selector(NSOutlineViewDelegate.outlineView(_:shouldSelectItem:))) else {
            throw PreviewError("the settings sidebar could not be asked which rows it selects")
        }
        let selectable = (0..<sidebar.numberOfRows).filter { row in
            sidebar.item(atRow: row).map { delegate.outlineView?(sidebar, shouldSelectItem: $0) ?? false } ?? false
        }.count
        guard selectable == SettingsTab.allCases.count else {
            throw PreviewError("the settings sidebar selects \(selectable) of its \(SettingsTab.allCases.count) rows")
        }
    }

    /// Lets SwiftUI lay out and run the views' `.task`s (they answer from DemoTransport at once).
    static func settle() async throws {
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(150))
            NSApp.windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
        }
    }

    static func write(_ view: NSView, to file: URL) throws {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw PreviewError("no bitmap for \(file.lastPathComponent)") }
        view.cacheDisplay(in: view.bounds, to: rep)
        groundScreens(of: view, in: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw PreviewError("no PNG for \(file.lastPathComponent)") }
        try png.write(to: file)
    }

    private static func renderRecordWorkSummary(into directory: URL) async throws {
        let now: Int64 = 1_798_600_000_000
        let collapsedWork = RecordItem(
            id: "w-collapsed",
            kind: .work,
            at: now - 160_000,
            seconds: 78,
            steps: [
                RecordStep(kind: .edit, text: "launcher/dylib/config.c", added: 18, removed: 4),
                RecordStep(kind: .edit, text: "launcher/dylib/http_hook.c", added: 24, removed: 6),
                RecordStep(kind: .edit, text: "launcher/dylib/Makefile", added: 5, removed: 1),
            ]
        )
        let thinking = RecordItem(
            id: "a-thinking",
            kind: .answer,
            at: now - 100_000,
            text: """
            Initial approach requires implementing the UDP ASSOCIATE proxy via Mach-O GOT rebinding. Verification must ensure activation depends strictly on a configured, non-empty proxy setting, bypassing modification entirely if left unset.

            Memory protection requires temporary write permissions across page boundaries during symbol table patching. SOCKS5 handshake implementation must negotiate authentication variants and handle IPv4-mapped IPv6 address normalization cleanly.
            """,
            thinking: true
        )
        let expandedWork = RecordItem(
            id: "w-expanded",
            kind: .work,
            at: now - 40_000,
            seconds: 86,
            steps: [
                RecordStep(
                    kind: .todo,
                    text: #"steps: [{"status":"done","title":"Inspect Mach-O GOT and build toolchain"},{"status":"done","title":"Implement config, HTTP hook, and model override"},{"status":"in_progress","title":"Implement UDP ASSOCIATE proxy in udp_socks.c"},{"status":"pending","title":"Run loopback IPv4/IPv6 relay regression tests"}]"#
                ),
                RecordStep(kind: .write, text: "~/Projects/launcher/dylib/udp_socks.c", added: 142, removed: 0),
                RecordStep(kind: .run, text: "make test-udp", note: "Run UDP relay smoke test"),
            ]
        )
        let finalReply = RecordItem(
            id: "a-final",
            kind: .answer,
            at: now - 5_000,
            text: """
            Completed the UDP ASSOCIATE hook in `launcher/dylib/udp_socks.c` with strict proxy-setting gating and dual-stack normalization:

            - Unbound IPv4 sockets now resolve explicitly under `AF_INET` to avoid macOS IPv6-precedence family mismatches.
            - Per-slot locking copies session metadata before relay I/O, preventing deadlocks under concurrent worker threads.
            """,
            thinking: false
        )
        let items = [collapsedWork, thinking, expandedWork, finalReply]
        PaneRecord.previewOpenStep = "w-expanded/99"
        defer { PaneRecord.previewOpenStep = nil }

        let lookName = InterfaceLook.current.isClassic ? "classic" : "pixel"
        let appearances: [(String, NSAppearance.Name)] = InterfaceLook.current.isClassic
            ? [("dark", .darkAqua), ("light", .aqua)]
            : [("dark", .darkAqua)]

        for (theme, appearanceName) in appearances {
            let appearance = NSAppearance(named: appearanceName)
            let content = ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(items) { item in
                        RecordRow(
                            item: item,
                            verbose: false,
                            running: false,
                            isLatestUnrecoveredError: false,
                            retrying: false,
                            onRetry: nil,
                            source: nil,
                            own: {},
                            showFile: { _ in },
                            showChanges: {}
                        )
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 780, height: 540)
            .background(Look.ground)
            .environment(\.interfaceLook, InterfaceLook.current)

            let window = PreviewWindow(
                contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = NSHostingView(rootView: content)
            try await settle()
            if let view = window.contentView {
                try write(view, to: directory.appendingPathComponent("record-work-summary-\(lookName)-\(theme).png"))
            }
            window.close()
        }
    }

    private static func renderEdge(model: AppModel, into directory: URL) async throws {
        let now = Date(timeIntervalSince1970: 1_798_600_000)
        let nowMs = now.timeIntervalSince1970 * 1000
        let localProvider = EdgeProvider(
            providerId: "local",
            kind: .local,
            platform: .macos,
            name: "Alex's MacBook Pro",
            transport: .inproc,
            pairingEpoch: "local-epoch-01",
            availability: EdgeProviderHealth(backhaulReady: .ready, canAcceptNewJob: true),
            capabilities: [
                EdgeCapabilityManifest(id: "pc.system.info", version: "1.0.0", title: "System Info", summary: "Host hardware and OS summary", riskFloor: .observe),
                EdgeCapabilityManifest(id: "pc.net.diag", version: "1.0.0", title: "Network Diag", summary: "DNS, TCP, and TLS reachability check", riskFloor: .scopedRead, targetSpec: EdgeCapabilityTargetSpec(required: true, kind: "origin", schemes: ["https"])),
                EdgeCapabilityManifest(id: "pc.net.http", version: "1.0.0", title: "Scoped HTTP", summary: "Controlled single-hop HTTPS request", riskFloor: .scopedRead, targetSpec: EdgeCapabilityTargetSpec(required: true, kind: "origin", schemes: ["https", "http"], identityPinning: ["tls_sha256"])),
            ],
            manifestHash: "8b7d4e2a19c0f3e17492b3a6c5d8e90123456789abcdef0123456789abcdef01"
        )
        let mobileProvider = EdgeProvider(
            providerId: "device:iphone-demo-01",
            kind: .mobile,
            platform: .ios,
            name: "Alex's iPhone",
            transport: .reverseSse,
            pairingEpoch: "pe-7f31a9c0",
            availability: EdgeProviderHealth(
                backhaulReady: .ready,
                canAcceptNewJob: true,
                targetReachable: [
                    "https://status.example.com": EdgeTargetReachability(status: .reachable, networkEpoch: "wifi-home-01", checkedAt: nowMs - 45_000)
                ],
                networkEpoch: "wifi-home-01"
            ),
            capabilities: [
                EdgeCapabilityManifest(id: "mobile.net.path", version: "1.0.0", title: "Network Path", summary: "Current radio and interface summary", riskFloor: .observe),
                EdgeCapabilityManifest(id: "mobile.net.diag", version: "1.0.0", title: "Mobile Diag", summary: "On-device DNS/TCP/TLS check", riskFloor: .scopedRead, runtimeAvailability: EdgeCapabilityAvailability(status: .needsUserAction, reason: "Local Network permission needed")),
                EdgeCapabilityManifest(id: "mobile.net.http", version: "1.0.0", title: "Mobile HTTP", summary: "Controlled HTTPS from phone", riskFloor: .scopedRead),
            ],
            manifestHash: "a1c2e3f4567890abcdef1234567890abcdef1234567890abcdef1234567890ab"
        )
        let devices: [EdgeDeviceSetting] = [
            EdgeDeviceSetting(deviceId: "node-studio-01", name: "Mac Studio", platform: "macos", role: "node", fingerprint: "a1b2c3d4e5f67890abcdef1234567890", edgeEnabled: false, pairingEpoch: "pe-4a12c801", updatedAt: nowMs - 180_000),
            EdgeDeviceSetting(deviceId: "node-linux-02", name: "dev-linux", platform: "linux", role: "node", fingerprint: "9f8e7d6c5b4a3210fedcba0987654321", edgeEnabled: true, pairingEpoch: "pe-8e77f192", updatedAt: nowMs - 90_000),
            EdgeDeviceSetting(deviceId: "iphone-demo-01", name: "Alex's iPhone", platform: "ios", role: "phone", edgeEnabled: true, pairingEpoch: "pe-7f31a9c0", updatedAt: nowMs - 60_000),
            EdgeDeviceSetting(deviceId: "pixel-demo-02", name: "Pixel 9 Pro", platform: "android", role: "phone", edgeEnabled: false, pairingEpoch: "pe-9b44e2d1", updatedAt: nowMs - 300_000),
        ]
        let grants: [EdgeGrant] = [
            EdgeGrant(
                id: "grant-demo-01",
                requesterScope: "local:terminal:term-01:sess-a1",
                providerId: "local",
                pairingEpoch: "local-epoch-01",
                capabilityId: "pc.system.info",
                manifestHash: localProvider.manifestHash,
                effectiveRisk: .observe,
                actionPathScope: "/system/info",
                createdAt: nowMs - 120_000,
                expiresAt: nowMs + 1_800_000
            ),
            EdgeGrant(
                id: "grant-demo-02",
                requesterScope: "local:terminal:term-02:sess-b4",
                providerId: "device:iphone-demo-01",
                pairingEpoch: "pe-7f31a9c0",
                networkEpoch: "wifi-home-01",
                capabilityId: "mobile.net.diag",
                manifestHash: mobileProvider.manifestHash,
                effectiveRisk: .scopedRead,
                targetOrigin: "https://status.example.com",
                targetIdentity: "tls_sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
                actionPathScope: "/healthz",
                createdAt: nowMs - 60_000,
                expiresAt: nowMs + 480_000
            ),
        ]
        let pending: [EdgePendingApproval] = [
            EdgePendingApproval(
                jobId: "job-edge-demo-01",
                providerId: "local",
                capabilityId: "pc.net.http",
                effectiveRisk: .mutating,
                targetOrigin: "https://api.example.com",
                targetIdentity: "tls_sha256:4e07408562bedb8b60ce05c1decfe3ad16b72230967de01f640b7e4729b49fce",
                method: "GET",
                canonicalActionPath: "GET /v1/deployments/status",
                impactSummary: "GET https://api.example.com/v1/deployments/status via local PC",
                credentialRef: "none",
                credentialVersion: "none",
                requesterScope: "local:terminal:term-01:sess-a1",
                requesterHandle: "@claude-code",
                pairingEpoch: "local-epoch-01",
                manifestHash: localProvider.manifestHash,
                paramsDigest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
                createdAt: nowMs - 15_000,
                deadlineAt: nowMs + 105_000,
                allowApprovedPrivate: false,
                readOnlyUnverified: true
            ),
        ]
        model.edgeTools.loadDemo(
            enabled: true,
            settings: EdgeSettings(remotePhoneApprovals: false),
            settingsSupported: true,
            providers: [localProvider, mobileProvider],
            devices: devices,
            grants: grants,
            pending: pending,
            now: now
        )
        let lookName = InterfaceLook.current.isClassic ? "classic" : "pixel"
        for (suffix, appearanceName) in [("-light", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
            let appearance = NSAppearance(named: appearanceName)
            try await renderSettings(.edgeTools, model: model, appearance: appearance, height: 1620,
                                     to: directory.appendingPathComponent("settings-edge-\(lookName)\(suffix).png"))
            let panel = EdgeApprovalPanelController.makeWindow(model: model, openSettings: {}, closePanel: {},
                                                               windowClass: PreviewWindow.self, appearance: appearance)
            panel.setContentSize(NSSize(width: 580, height: 520))
            try await settle()
            if let content = panel.contentView {
                try write(content, to: directory.appendingPathComponent("approval-edge-\(lookName)\(suffix).png"))
            }
            panel.close()
        }
    }

    /// The view drawn `pixelsWide` pixels across, whatever the screen's scale (the README's pictures, user #712: drawn
    /// at the size they are shown, nothing scaled after).
    static func write(_ view: NSView, to file: URL, pixelsWide: Int) throws {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        let high = Int((bounds.height * CGFloat(pixelsWide) / bounds.width).rounded())
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: high, bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { throw PreviewError("no bitmap for \(file.lastPathComponent)") }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)
        groundScreens(of: view, in: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw PreviewError("no PNG for \(file.lastPathComponent)") }
        try png.write(to: file)
    }
}

extension DesignPreview {
    /// A terminal's screen paints its ground as its layer's colour, which `cacheDisplay` leaves out: the screen came out
    /// clear, its light words over nothing — white in a viewer (lead #2812: taken for a white pane whose words could
    /// hardly be read). Each screen's ground is put in behind the picture where the screen stands, as on screen.
    static func groundScreens(of view: NSView, in rep: NSBitmapImageRep) {
        func screens(_ v: NSView) -> [TerminalView] { (v as? TerminalView).map { [$0] } ?? v.subviews.flatMap(screens) }
        let found = screens(view).filter { !$0.isHiddenOrHasHiddenAncestor }
        guard !found.isEmpty, let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        for screen in found {
            var rect = screen.convert(screen.visibleRect, to: view)
            rect.origin.x -= view.bounds.minX
            rect.origin.y = view.isFlipped ? view.bounds.maxY - rect.maxY : rect.minY - view.bounds.minY
            screen.nativeBackgroundColor.setFill()
            rect.fill(using: .destinationOver)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Draws as the key window would (active controls, accent selection) without ever being ordered in.
final class PreviewWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

private struct PreviewActiveSwitchStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 12)
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? Color.signal : Look.ink.opacity(0.16))
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                    .padding(2)
            }
            .frame(width: 30, height: 18)
            .opacity(enabled ? 1 : 0.4)
        }
    }
}

private struct PreviewError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}
#endif
