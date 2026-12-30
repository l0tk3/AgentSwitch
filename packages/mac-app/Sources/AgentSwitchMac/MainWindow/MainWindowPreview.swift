#if DEBUG
import AgentSwitchMacCore
import AppKit
import SwiftUI

/// The main window for `-designPreview <dir>` (DesignPreview.swift; debug builds only): the bar over each page, drawn
/// off screen from made-up work — no service, no sign-in, no web view (a plain stand-in takes the terminal page's place).
/// Run the debug binary with only that argument, e.g.
///
///     swift build && .build/debug/AgentSwitchMac -designPreview /tmp/agentswitch-preview
///
/// and it writes, light and dark (`-dark`), beside the menu and settings pictures:
/// - `main-dispatch`: the Dispatch page (the 调度台 room), Terminals waiting for you;
/// - `main-terminals`: the Terminals bar (list, title, `+`, all the terminals' mark); the page itself is always dark;
/// - `main-terminals-fullscreen`: the same full screen — the system's traffic lights gone, the bar's own in their place;
/// - `main-refresh-2`, `-6`, `-10` (dark): steps of a change from Dispatch to Terminals held still (as the demo's
///   `?freeze=`): the bar already on Terminals, the page drawn in down to the scan line, black below it;
/// - `main-refresh-dispatch-2`, `-6`, `-10` (light): the same back to Dispatch, the scan line in ink on the paper;
///   (the refresh's pictures in the pixel look alone: the classic look changes pages at once);
/// - `main-browser`: the Browser page (always dark) from a made-up browser (BrowserDemo.swift, the tabs of
///   `docs/design/implemented/browser.html`): Codex's pull request on screen, its last click boxed, `[ Take Over ]`;
/// - `main-browser-held`: the same tab taken over by this Mac (`You · Taken Over from Codex`, `[ Hand Back ]`), the
///   take-over notice in the footer;
/// - `main-browser-waiting`: the task's login waiting for a code (`[ Take Over ]` filled);
/// - `main-browser-file`: one of your tabs, a file of the Mac's (no hold, no lock);
/// - `main-browser-zoom`: your dev server's page zoomed to 125 % (2026-10-03): the status bar's `−` `125%` `+`, the
///   page laid out for the browser area ÷ 1.25 and drawn across it; in the other pictures the zoom is at the bar's far
///   right at 100 %, dim on a tab this Mac does not size (Codex's before `[ Take Over ]`);
/// - `main-browser-new`: the new tab box (recent addresses, the Mac's local servers);
/// - `main-browser-empty`: no tabs yet;
/// - `main-refresh-browser-6`: a step of the change from Dispatch to Browser;
/// - `main-rail-hidden`, `main-rail-hidden-dispatch`: the rail put away (docs/dispatch-v0.md §1 图标栏可以收起,
///   2026-10-04) on Terminals and on Dispatch — the bars on the window's edge: Dispatch at work, Terminals waiting for
///   you, Browser with nothing going on (no bar);
/// - `main-rail-quiet`: the same with nothing going on anywhere: the one bar of the page on screen;
/// - `main-bare`: the rail put away and the page's list closed: no line anywhere — the bar, the terminal and the status
///   bar one surface;
/// - `main-rail-out`: the pointer on the edge, the rail out over the page.
/// `-designPreviewOnly browser` draws only the Browser pictures.
@MainActor
enum MainWindowPreview {
    static let size = NSSize(width: 1280, height: 820)

    static func render(model: AppModel, into directory: URL) async throws {
        try await renderBrowser(model: model, into: directory)
        for (suffix, name) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
            let look = NSAppearance(named: name)
            func file(_ base: String) -> URL { directory.appendingPathComponent("\(base)\(suffix).png") }
            try await shot(model: model, page: .dispatch, system: look, to: file("main-dispatch"))
            try await shot(model: model, page: .terminals, system: look, to: file("main-terminals"))
        }
        try await shot(model: model, page: .terminals, system: NSAppearance(named: .darkAqua), fullScreen: true,
                       to: directory.appendingPathComponent("main-terminals-fullscreen.png"))
        try await refresh(model: model, to: .terminals, system: NSAppearance(named: .darkAqua), name: "main-refresh", into: directory)
        try await refresh(model: model, to: .dispatch, system: NSAppearance(named: .aqua), name: "main-refresh-dispatch", into: directory)
        try await renderRail(model: model, into: directory)
    }

    /// The rail put away, and out again under the pointer.
    /// `main-clash`, `main-clash-full`: the Clash page (docs/clash-v0.md §7) from a made-up Clash Verge — what is still
    /// to do at its top, each service's nodes with what its group uses, the rule templates, the subscription at its
    /// foot. `main-clash-rules`: a template's rules being edited (§7.7).
    static func renderClash(model: AppModel, into directory: URL) async throws {
        try await shot(model: model, page: .clash, system: NSAppearance(named: .darkAqua), to: directory.appendingPathComponent("main-clash.png"))
        // A template's rules being edited, the service's word on a line that is not a rule under them.
        let rules = ["DOMAIN-SUFFIX,doubleclick.net", "DOMAIN-KEYWORD,adservice", "DOMAIN-SUFFIX,appsflyer.com", "DOMAIN-KEYWORD,umeng", "MATCH,DIRECT"].joined(separator: "\n")
        try await DesignPreview.renderSheet(ClashTextEditor(title: ClashTemplate.block.title, help: "一行一条规则，写成“类型,内容”；不写去向（这里的都拦截）。", initial: rules, custom: true,
                                                            problem: "第 5 行不是一条规则（这里不收 MATCH 这种规则）：MATCH,DIRECT") { _ in nil },
                                            model: model, appearance: NSAppearance(named: .darkAqua), to: directory.appendingPathComponent("main-clash-rules.png"))
        // Nodes ticked to be added together (user #256).
        try await DesignPreview.renderSheet(ClashAddNodesSheet(title: "Add Nodes to Claude", candidates: ["JP Tokyo 02", "US Los Angeles 01", "US Seattle 02", "HK Hong Kong 03"],
                                                               delays: ["US Los Angeles 01": 330, "US Seattle 02": Int?.none], testing: false, testAll: {}) { _ in },
                                            model: model, appearance: NSAppearance(named: .darkAqua), to: directory.appendingPathComponent("main-clash-add-nodes.png"))
        // The same in a window tall enough for all of it.
        try await shot(model: model, page: .clash, system: NSAppearance(named: .darkAqua), size: NSSize(width: 1000, height: 2500), to: directory.appendingPathComponent("main-clash-full.png"))
        // And as it is with the system light.
        try await shot(model: model, page: .clash, system: NSAppearance(named: .aqua), size: NSSize(width: 1000, height: 1560), to: directory.appendingPathComponent("main-clash-light.png"))
    }

    /// The real Terminals page in the window, for `renderShowcase` (the stand-in elsewhere).
    @MainActor private static var showcaseTerminals: NSView?
    @MainActor private static var showcasePixelsWide: Int?
    private static let showcaseSize = NSSize(width: 1512, height: 945)
    /// A MacBook's screen filled (user #715), drawn at twice its points: the full picture, the page scales it.
    private static let showcasePixels = 3024

    /// `-designPreviewOnly showcase` (the README, user #689): whole windows, Classic in the system's light and Pixel in
    /// its dark, in the look in force — the Terminals page with a record and its side pane (`showcase-terminals`), a room at work
    /// (`showcase-rooms`). The lights are the window's own, as AppKit draws them for a window not in front.
    static func renderShowcase(model: AppModel, into directory: URL) async throws {
        let look = InterfaceLook.current.isClassic ? "classic" : "pixel"
        // Classic in the system's light, Pixel in its dark (user #708); `-showcaseAppearance light|dark` either in either.
        let asked = UserDefaults.standard.string(forKey: "showcaseAppearance")
        let light = NSAppearance(named: asked.map { $0 == "light" } ?? InterfaceLook.current.isClassic ? .aqua : .darkAqua)
        let shade = asked.map { "-\($0)" } ?? ""
        let terminals = TerminalsPagePreview.demoModel()
        let host = NSHostingView(rootView: TerminalsPageView(model: terminals))
        host.sizingOptions = []
        showcaseTerminals = host
        defer { showcaseTerminals = nil }
        let state = state(on: .terminals)
        let browser = BrowserPageModel(service: { BrowserDemoService(empty: true) }, state: state, defaults: nil)
        let (window, _) = makeWindow(model: model, state: state, page: .terminals, system: light, size: showcaseSize, browser: browser)
        MainWindowController.dress(window, for: .terminals, system: light, record: true, theme: .system)
        try await DesignPreview.settle()
        let putBack = TerminalsPagePreview.stageShowcase(terminals)
        defer { putBack() }
        try await DesignPreview.settle()
        try await DesignPreview.settle()
        try DesignPreview.write(window.contentView?.superview ?? window.contentView!, to: directory.appendingPathComponent("showcase-terminals-\(look)\(shade).png"), pixelsWide: showcasePixels)
        terminals.stop()
        browser.stop()
        window.close()
        let keptArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(keptArgs.merging(["roomsMembersShown": true]) { _, new in new }, forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(keptArgs, forName: UserDefaults.argumentDomain) }
        RoomsDemo.instead = .showcase
        defer { RoomsDemo.instead = nil }
        showcasePixelsWide = showcasePixels
        defer { showcasePixelsWide = nil }
        try await shot(model: model, page: .rooms, system: light, size: showcaseSize, to: directory.appendingPathComponent("showcase-rooms-\(look)\(shade).png"))
    }

    /// `-designPreviewOnly christmas`: real SwiftUI Christmas theme screenshots across Classic Light/Dark, Pixel Light/Dark
    /// (Rooms), Terminals Simple View (Classic Light), and Settings › Appearance (Classic Light).
    static func renderChristmas(model: AppModel, into directory: URL) async throws {
        let keptArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        func setPreview(look: InterfaceLook, christmas: Bool) {
            var merged = keptArgs
            merged[InterfaceLook.key] = look.rawValue
            merged[AppTheme.key] = christmas ? HolidayTheme.christmas.rawValue : AppTheme.system.rawValue
            merged[HolidayTheme.activeKey] = christmas ? HolidayTheme.christmas.rawValue : HolidayTheme.none.rawValue
            UserDefaults.standard.setVolatileDomain(merged, forName: UserDefaults.argumentDomain)
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
        defer {
            UserDefaults.standard.setVolatileDomain(keptArgs, forName: UserDefaults.argumentDomain)
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
            RoomsDemo.instead = nil
            showcaseTerminals = nil
        }

        let light = NSAppearance(named: .aqua)
        let dark = NSAppearance(named: .darkAqua)
        let roomSize = NSSize(width: 1440, height: 900)
        let termSize = NSSize(width: 1360, height: 920)
        RoomsDemo.instead = .showcase

        // 1–4. Rooms across Classic Light/Dark and Pixel Light/Dark.
        for (look, lookName) in [(InterfaceLook.classic, "classic"), (.pixel, "pixel")] {
            setPreview(look: look, christmas: true)
            try await shot(model: model, page: .rooms, system: light, size: roomSize,
                           to: directory.appendingPathComponent("rooms-\(lookName)-light.png"))
            try await shot(model: model, page: .rooms, system: dark, size: roomSize,
                           to: directory.appendingPathComponent("rooms-\(lookName)-dark.png"))
        }

        // 5. Terminals Simple View in Classic Light (winter sky + snowflakes + snowdrift caps + crimson accent).
        setPreview(look: .classic, christmas: true)
        let terminals = TerminalsPagePreview.demoModel()
        let host = NSHostingView(rootView: TerminalsPageView(model: terminals))
        host.sizingOptions = []
        showcaseTerminals = host
        let termState = state(on: .terminals)
        let termBrowser = BrowserPageModel(service: { BrowserDemoService(empty: true) }, state: termState, defaults: nil)
        let (termWindow, _) = makeWindow(model: model, state: termState, page: .terminals, system: light, size: termSize, browser: termBrowser)
        MainWindowController.dress(termWindow, for: .terminals, system: light, record: true, theme: .system)
        try await DesignPreview.settle()
        let putBack = TerminalsPagePreview.stageShowcase(terminals)
        defer { putBack() }
        try await DesignPreview.settle()
        try await DesignPreview.settle()
        try DesignPreview.write(termWindow.contentView?.superview ?? termWindow.contentView!,
                                to: directory.appendingPathComponent("terminals-record-classic-light.png"))
        terminals.stop()
        termBrowser.stop()
        termWindow.close()
        showcaseTerminals = nil

        // 6. Settings › Appearance in Classic Light.
        try await DesignPreview.renderSettings(.appearance, model: model, appearance: light,
                                               to: directory.appendingPathComponent("settings-appearance-classic-light.png"))
    }

    /// `-designPreviewOnly newyear`: real SwiftUI New Year's Day screenshots across Classic Dark/Light, Pixel Dark/Light
    /// (Rooms), Decorations Only (Pixel Dark), and Settings › Appearance › Holiday Themes (Classic Dark & Light).
    static func renderNewYear(model: AppModel, into directory: URL) async throws {
        let keptArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let std = UserDefaults.standard
        let savedDecorOnly = std.object(forKey: HolidayTheme.decorationsOnlyKey)
        func setPreview(look: InterfaceLook, decorationsOnly: Bool = false) {
            var merged = keptArgs
            merged[InterfaceLook.key] = look.rawValue
            merged[AppTheme.key] = AppTheme.system.rawValue
            merged[HolidayTheme.activeKey] = HolidayTheme.newYear.rawValue
            UserDefaults.standard.setVolatileDomain(merged, forName: UserDefaults.argumentDomain)
            std.set(decorationsOnly, forKey: HolidayTheme.decorationsOnlyKey)
            PaletteCache.shared.forget()
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }
        defer {
            UserDefaults.standard.setVolatileDomain(keptArgs, forName: UserDefaults.argumentDomain)
            if let savedDecorOnly { std.set(savedDecorOnly, forKey: HolidayTheme.decorationsOnlyKey) }
            else { std.removeObject(forKey: HolidayTheme.decorationsOnlyKey) }
            PaletteCache.shared.forget()
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
            RoomsDemo.instead = nil
        }

        let light = NSAppearance(named: .aqua)
        let dark = NSAppearance(named: .darkAqua)
        let roomSize = NSSize(width: 1440, height: 900)
        RoomsDemo.instead = .showcase

        for (look, lookName) in [(InterfaceLook.classic, "classic"), (.pixel, "pixel")] {
            setPreview(look: look)
            try await shot(model: model, page: .rooms, system: dark, size: roomSize,
                           to: directory.appendingPathComponent("mac-newyear-rooms-\(lookName)-dark.png"))
            try await shot(model: model, page: .rooms, system: light, size: roomSize,
                           to: directory.appendingPathComponent("mac-newyear-rooms-\(lookName)-light.png"))
        }

        setPreview(look: .pixel, decorationsOnly: true)
        try await shot(model: model, page: .rooms, system: dark, size: roomSize,
                       to: directory.appendingPathComponent("mac-newyear-rooms-pixel-dark-decor-only.png"))

        setPreview(look: .classic, decorationsOnly: false)
        try await DesignPreview.renderSettings(.appearance, appearanceSubpage: .holidays, model: model, appearance: dark, height: 680,
                                               to: directory.appendingPathComponent("mac-newyear-settings-holidays-dark.png"))
        try await DesignPreview.renderSettings(.appearance, appearanceSubpage: .holidays, model: model, appearance: light, height: 680,
                                               to: directory.appendingPathComponent("mac-newyear-settings-holidays-light.png"))
    }

    /// `-designPreviewOnly palettes`: `#5564` Mac Color Palettes, Holiday Themes submenu, Light/Dark preset switch,
    /// and Telegram-style Custom Palette Editor screenshots.
    static func renderPalettes(model: AppModel, into directory: URL) async throws {
        let keptArgs = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        let std = UserDefaults.standard
        let savedLight = std.object(forKey: LightPaletteID.key)
        let savedDark = std.object(forKey: DarkPaletteID.key)
        let savedHoliday = std.object(forKey: HolidayTheme.activeKey)
        let savedAuto = std.object(forKey: HolidayTheme.autoKey)
        let savedDecorOnly = std.object(forKey: HolidayTheme.decorationsOnlyKey)
        let savedAppTheme = std.object(forKey: AppTheme.key)

        func applyState(
            look: InterfaceLook,
            lightPalette: LightPaletteID,
            darkPalette: DarkPaletteID,
            holiday: HolidayTheme,
            decorationsOnly: Bool = false
        ) {
            var merged = keptArgs
            merged[InterfaceLook.key] = look.rawValue
            merged[AppTheme.key] = AppTheme.system.rawValue
            merged[HolidayTheme.activeKey] = holiday.rawValue
            UserDefaults.standard.setVolatileDomain(merged, forName: UserDefaults.argumentDomain)
            std.set(AppTheme.system.rawValue, forKey: AppTheme.key)
            std.set(lightPalette.rawValue, forKey: LightPaletteID.key)
            std.set(darkPalette.rawValue, forKey: DarkPaletteID.key)
            std.set(holiday.rawValue, forKey: HolidayTheme.activeKey)
            std.set(true, forKey: HolidayTheme.autoKey)
            std.set(decorationsOnly, forKey: HolidayTheme.decorationsOnlyKey)
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        }

        defer {
            UserDefaults.standard.setVolatileDomain(keptArgs, forName: UserDefaults.argumentDomain)
            func restore(_ value: Any?, key: String) {
                if let value { std.set(value, forKey: key) } else { std.removeObject(forKey: key) }
            }
            restore(savedLight, key: LightPaletteID.key)
            restore(savedDark, key: DarkPaletteID.key)
            restore(savedHoliday, key: HolidayTheme.activeKey)
            restore(savedAuto, key: HolidayTheme.autoKey)
            restore(savedDecorOnly, key: HolidayTheme.decorationsOnlyKey)
            restore(savedAppTheme, key: AppTheme.key)
            NotificationCenter.default.post(name: AppTheme.changed, object: nil)
            NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
            NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
            RoomsDemo.instead = nil
        }

        let light = NSAppearance(named: .aqua)
        let dark = NSAppearance(named: .darkAqua)
        let roomSize = NSSize(width: 1440, height: 900)
        RoomsDemo.instead = .showcase

        // 1. Settings › Appearance (Classic Light): Look + 3-state Appearance + Light/Dark preset swatches + Holiday entry.
        applyState(look: .classic, lightPalette: .winterFrost, darkPalette: .midnightSlate, holiday: .none)
        try await DesignPreview.renderSettings(.appearance, appearanceSubpage: .root, model: model, appearance: light, height: 640,
                                               to: directory.appendingPathComponent("01-settings-appearance.png"))

        // 2. Settings › Appearance › Holiday Themes submenu (Classic Light, Christmas active).
        applyState(look: .classic, lightPalette: .winterFrost, darkPalette: .midnightSlate, holiday: .christmas)
        try await DesignPreview.renderSettings(.appearance, appearanceSubpage: .holidays, model: model, appearance: light, height: 640,
                                               to: directory.appendingPathComponent("02-settings-holiday-themes.png"))

        // 3a. Rooms in Light preset (`Winter Frost`, no holiday overlays).
        applyState(look: .classic, lightPalette: .winterFrost, darkPalette: .midnightSlate, holiday: .none)
        try await shot(model: model, page: .rooms, system: light, size: roomSize,
                       to: directory.appendingPathComponent("03a-rooms-winter-frost-light.png"))

        // 3b. Rooms in Dark preset (`Midnight Slate`, no holiday overlays).
        try await shot(model: model, page: .rooms, system: dark, size: roomSize,
                       to: directory.appendingPathComponent("03b-rooms-midnight-slate-dark.png"))

        // 4. Telegram-style Custom Palette Editor (Winter Frost + Crimson accent #C82834 + #FCECEF message tint).
        let customSample = CustomPalette(
            base: LightPaletteID.winterFrost.rawValue,
            accent: "#C82834",
            ground: "#F5F8FC",
            chrome: "#EBF1F8",
            said: "#FCECEF"
        )
        try await DesignPreview.renderSheet(
            CustomPaletteEditorSheet(initialDark: false, initialDraft: customSample, previewClassic: true),
            model: model,
            appearance: light,
            to: directory.appendingPathComponent("04-custom-palette-editor.png")
        )

        // 5. Pixel Dark Settings › Appearance (dual-theme check).
        applyState(look: .pixel, lightPalette: .warmPaper, darkPalette: .pineNight, holiday: .none)
        try await DesignPreview.renderSettings(.appearance, appearanceSubpage: .root, model: model, appearance: dark, height: 640,
                                               to: directory.appendingPathComponent("05-settings-appearance-pixel-dark.png"))
    }

    /// `-designPreviewOnly topics` (user #568): the topics' design on a made-up room — the talk with the topics'
    /// feet, a topic open at the side, a task's topic, the task board; in light and dark.
    static func renderTopics(model: AppModel, into directory: URL) async throws {
        RoomTopicDesign.on = true
        defer { RoomTopicDesign.on = false; RoomTopicDesign.open = nil; RoomTopicDesign.board = false; RoomTopicDesign.list = false; RoomTopicDesign.page = false; RoomsDemo.instead = nil }
        RoomsDemo.instead = RoomsDemo(rooms: RoomsDemo.demo.rooms, room: RoomTopicDesign.main)
        let size = NSSize(width: 1440, height: 900)
        for (tail, system) in [("", NSAppearance(named: .aqua)), ("-dark", NSAppearance(named: .darkAqua))] {
            RoomTopicDesign.open = nil
            try await shot(model: model, page: .rooms, system: system, size: size, to: directory.appendingPathComponent("1-talk\(tail).png"))
            RoomTopicDesign.open = 14
            try await shot(model: model, page: .rooms, system: system, size: size, to: directory.appendingPathComponent("2-topic\(tail).png"))
            RoomTopicDesign.open = 8
            try await shot(model: model, page: .rooms, system: system, size: size, to: directory.appendingPathComponent("3-task-topic\(tail).png"))
            RoomTopicDesign.open = nil
            RoomTopicDesign.board = true
            try await shot(model: model, page: .rooms, system: system, size: size, to: directory.appendingPathComponent("4-board\(tail).png"))
            RoomTopicDesign.board = false
            RoomTopicDesign.list = true
            try await shot(model: model, page: .rooms, system: system, size: size, to: directory.appendingPathComponent("5-channel-topics\(tail).png"))
            RoomTopicDesign.list = false
            RoomTopicDesign.page = true
            try await shot(model: model, page: .rooms, system: system, size: size, to: directory.appendingPathComponent("6-topics-page\(tail).png"))
            RoomTopicDesign.page = false
        }
    }

    /// `main-rooms`: the Chat Room page (docs/chatroom-v0.md §10) over a made-up room — its list, the timeline with a
    /// reply, a message for the user and receipts still open, and the members in their states; in the look in force
    /// (`-appearance classic` for the other).
    /// Two folded messages of one member in a row (user #1437), in both timelines, light and dark.
    static func renderFolded(model: AppModel, into directory: URL) async throws {
        let look = InterfaceLook.current.isClassic ? "classic" : "pixel"
        RoomsDemo.instead = .folded
        defer { RoomsDemo.instead = nil; UserDefaults.standard.removeObject(forKey: RoomTimeline.key) }
        for timeline in ["stack", "table"] {
            UserDefaults.standard.set(timeline, forKey: RoomTimeline.key)
            for (tail, system) in [("", NSAppearance(named: .aqua)), ("-dark", NSAppearance(named: .darkAqua))] {
                try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1180, height: 860), to: directory.appendingPathComponent("fold-\(look)-\(timeline)\(tail).png"))
            }
        }
        // A row with a picture measured short (as one whose picture was readable only after the measure): laid out at
        // its own height once drawn.
        UserDefaults.standard.set("table", forKey: RoomTimeline.key)
        RoomTable.measuredShortBy = 150
        defer { RoomTable.measuredShortBy = 0 }
        try await shot(model: model, page: .rooms, system: NSAppearance(named: .aqua), size: NSSize(width: 1180, height: 860), to: directory.appendingPathComponent("fold-\(look)-table-short.png"))
    }

    /// `-designPreviewOnly roomchain` (user #1493): a chain of answers — the timeline, then the panel opened from its
    /// last answer (the one it begins with); in both timelines, light and dark.
    static func renderChain(model: AppModel, into directory: URL) async throws {
        let look = InterfaceLook.current.isClassic ? "classic" : "pixel"
        RoomsDemo.instead = .chain
        defer { RoomsDemo.instead = nil; RoomsDemo.openFrom = nil; RoomsDemo.listOpen = false; UserDefaults.standard.removeObject(forKey: RoomTimeline.key) }
        for timeline in ["stack", "table"] {
            UserDefaults.standard.set(timeline, forKey: RoomTimeline.key)
            for (tail, system) in [("", NSAppearance(named: .aqua)), ("-dark", NSAppearance(named: .darkAqua))] {
                RoomsDemo.openFrom = nil
                try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1180, height: 760), to: directory.appendingPathComponent("chain-\(look)-\(timeline)-1-timeline\(tail).png"))
                RoomsDemo.openFrom = 4
                try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1440, height: 760), to: directory.appendingPathComponent("chain-\(look)-\(timeline)-2-panel\(tail).png"))
                RoomsDemo.openFrom = nil
                RoomsDemo.listOpen = true
                try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1440, height: 760), to: directory.appendingPathComponent("chain-\(look)-\(timeline)-3-list\(tail).png"))
                RoomsDemo.listOpen = false
            }
        }
    }

    /// Add Sessions with a folder typed (user #4186): the trust box to tick, on the list already, and refused.
    static func renderNewSession(model: AppModel, into directory: URL) async throws {
        let look = InterfaceLook.current.isClassic ? "classic" : "pixel"
        defer { RoomsDemo.opens = nil; RoomsDemo.folder = nil; RoomsDemo.trust = nil }
        RoomsDemo.opens = .add
        for (tail, folder, check) in [("open", "~/Desktop/demo", TrustCheck(trusted: true, allowed: true, listed: false)),
                                      ("old-service", "~/Desktop/demo", TrustCheck(trusted: true, allowed: true)),
                                      ("listed", "~/Desktop/demo", TrustCheck(trusted: true, allowed: true, listed: true)),
                                      ("home", "~", TrustCheck(trusted: false, allowed: false, listed: false))] {
            RoomsDemo.folder = folder
            RoomsDemo.trust = check
            for (shade, system) in [("light", NSAppearance(named: .aqua)), ("dark", NSAppearance(named: .darkAqua))] {
                try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1180, height: 720), to: directory.appendingPathComponent("new-session-\(look)-\(tail)-\(shade).png"))
            }
        }
    }

    static func renderRooms(model: AppModel, into directory: URL) async throws {
        let name = InterfaceLook.current.isClassic ? "main-rooms-classic" : "main-rooms"
        // The layouts side by side on a busy room (user #548), and two members answering while the user's message
        // is on its way (user #543).
        RoomsDemo.instead = .dense
        for layout in RoomLayout.allCases {
            UserDefaults.standard.set(layout.rawValue, forKey: RoomLayout.key)
            for (tail, system) in [("", NSAppearance(named: .aqua)), ("-dark", NSAppearance(named: .darkAqua))] {
                try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1440, height: 900), to: directory.appendingPathComponent("\(name)-layout-\(layout.rawValue)\(tail).png"))
            }
        }
        UserDefaults.standard.removeObject(forKey: RoomLayout.key)
        // The timeline's foot (user #1978: 输入框上面那条“门槛”去掉): two members answering, the line naming them over
        // the timeline as it runs on to the box, the last row clear of it. The line shown whatever this Mac's own
        // setting, for the picture only: in the arguments' domain, not written to the defaults.
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(arguments.merging([RoomTypingStyle.key: RoomTypingStyle.hop.rawValue]) { _, new in new }, forName: UserDefaults.argumentDomain)
        for (tail, system) in [("", NSAppearance(named: .aqua)), ("-dark", NSAppearance(named: .darkAqua))] {
            try await shot(model: model, page: .rooms, system: system, size: NSSize(width: 1180, height: 600), to: directory.appendingPathComponent("\(name)-foot\(tail).png"))
        }
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        RoomsDemo.instead = nil
        if UserDefaults.standard.bool(forKey: "designPreviewLayoutsOnly") { return }
        try await shot(model: model, page: .rooms, system: NSAppearance(named: .darkAqua), size: NSSize(width: 1180, height: 720), to: directory.appendingPathComponent("\(name).png"))
        // The README's picture (user #675): a room at work, one notice, a screenshot a member sent.
        RoomsDemo.instead = .showcase
        try await shot(model: model, page: .rooms, system: NSAppearance(named: .darkAqua), size: NSSize(width: 1180, height: 860), to: directory.appendingPathComponent("\(name)-showcase.png"))
        try await shot(model: model, page: .rooms, system: NSAppearance(named: .aqua), size: NSSize(width: 1180, height: 860), to: directory.appendingPathComponent("\(name)-showcase-light.png"))
        RoomsDemo.instead = nil
        // What floats over it (§9): the task list, the shared folder, and a member's card with what it is changing.
        for (sheet, card, tail) in [(RoomsModel.Sheet.new, nil, "new"), (.tasks, nil, "tasks"), (.files, nil, "files"), (.models, nil, "models"), (nil, "mac-app", "card"), (nil, "web", "card-ended")] as [(RoomsModel.Sheet?, String?, String)] {
            RoomsDemo.opens = sheet
            RoomsDemo.card = card
            try await shot(model: model, page: .rooms, system: NSAppearance(named: .darkAqua), size: NSSize(width: 1180, height: 720), to: directory.appendingPathComponent("\(name)-\(tail).png"))
        }
        RoomsDemo.opens = nil
        RoomsDemo.card = nil
        // The second version (design-room-ui-v2.md): the task drawer out, one task shown, a search, 等你处理.
        let demo = RoomsDemo.demo
        let steps: [(String, (RoomsModel) -> Void)] = [
            ("search", { $0.searching = true; $0.query = "毫秒"; $0.show(demoFound: demo.room.messages.filter { $0.text.contains("毫秒") }.reversed(), attention: []) }),
            // A room's history looked through (user #554): a picture paged with ‹ ›, one member's words in a day.
            ("picture", { $0.view(picture: RoomsDemo.demoPicture) }),
            ("search-from", { $0.searching = true; $0.searchFrom = "daemon"; $0.searchSpan = .today; $0.show(demoFound: demo.room.messages.filter { $0.from == "daemon" }.reversed(), attention: []) }),
            ("attention", { $0.show(demoFound: [], attention: RoomsDemo.attention); $0.attentionShown = true }),
            ("avatar", { $0.show(demoLibrary: RoomsDemo.library); $0.chooseAvatar("daemon") }),
            // A member's thinking, at hand (user #350), and a turn that failed with Retry.
            ("thinking", { RoomThinkingSheet.demoItems = RoomsDemo.thinking; $0.showThinking("mac-app") }),
            ("failed", { $0.card = "mac-app" }),
            // The stage (user #368): a member's tab with its pointer, a terminal, a file.
            ("stage-tab", { RoomsDemo.stage(on: $0, showing: "s1") }),
            ("stage-terminal", { RoomsDemo.stage(on: $0, showing: "s2") }),
            ("stage-file", { RoomsDemo.stage(on: $0, showing: "s3") }),
        ]
        for (tail, setup) in steps {
            RoomsDemo.setup = setup
            try await shot(model: model, page: .rooms, system: NSAppearance(named: .darkAqua), size: NSSize(width: 1180, height: 720), to: directory.appendingPathComponent("\(name)-\(tail).png"))
        }
        RoomsDemo.setup = nil
        // With the system light (Pages: Follow System, 2026-11-24).
        RoomsDemo.setup = { $0.drawer = true }
        try await shot(model: model, page: .rooms, system: NSAppearance(named: .aqua), size: NSSize(width: 1180, height: 720), to: directory.appendingPathComponent("\(name)-light.png"))
        RoomsDemo.setup = nil
        // The names offered while an `@` is typed: over the box, not on it.
        RoomsDemo.draft = "@"
        try await shot(model: model, page: .rooms, system: NSAppearance(named: .darkAqua), size: NSSize(width: 1180, height: 720), to: directory.appendingPathComponent("\(name)-names.png"))
        RoomsDemo.draft = nil
    }

    static func renderRail(model: AppModel, into directory: URL) async throws {
        func file(_ base: String) -> URL { directory.appendingPathComponent("\(base).png") }
        let dark = NSAppearance(named: .darkAqua)
        try await shot(model: model, page: .terminals, system: dark, rail: .hidden, to: file("main-rail-hidden"))
        try await shot(model: model, page: .dispatch, system: dark, rail: .hidden, to: file("main-rail-hidden-dispatch"))
        try await shot(model: model, page: .terminals, system: dark, rail: .out, to: file("main-rail-out"))
        try await shot(model: model, page: .terminals, system: dark, rail: .quiet, to: file("main-rail-quiet"))
        // Everything put away — the rail, and the page's list: no line anywhere (BarRule).
        try await shot(model: model, page: .terminals, system: dark, rail: .bare, to: file("main-bare"))
    }

    /// The rail in a picture: as it is, put away, put away with nothing going on anywhere, put away with the page's
    /// list closed too, or put away and out under the pointer.
    enum Rail { case shown, hidden, quiet, bare, out }

    /// The Browser page's pictures (always dark: one look).
    /// `main-browser-profiles`: the Browser page with more than one browser (docs/profiles-v0.md §5.2) — the shared one
    /// and a profile's own at the head of the list, the profile's on the page.
    static func renderBrowsers(model: AppModel, into directory: URL) async throws {
        try await shot(model: model, page: .browser, system: NSAppearance(named: .darkAqua), browser: BrowserDemoService(),
                       browsers: [.shared, BrowserChoice(key: "claude-code.abc123def0", name: "work", agent: "claude-code", exit: ProfileExit(ip: "203.0.113.9", place: "Tokyo"), running: true)],
                       to: directory.appendingPathComponent("main-browser-profiles.png"))
    }

    static func renderBrowser(model: AppModel, into directory: URL) async throws {
        func file(_ base: String) -> URL { directory.appendingPathComponent("\(base).png") }
        let dark = NSAppearance(named: .darkAqua)
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(), to: file("main-browser"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(holding: "pr"),
                       note: BrowserTabText.takeOverNotice, to: file("main-browser-held"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(), select: "portal", to: file("main-browser-waiting"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(), select: "mesh", to: file("main-browser-file"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(holding: "vite"), select: "vite", zoom: 125,
                       to: file("main-browser-zoom"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(), compose: true, to: file("main-browser-new"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(empty: true), to: file("main-browser-empty"))
        // Tabs with windows of their own (docs/browser-v0.md §7.2; implemented/browser-window.html): a tab of yours, an
        // agent's at work, one you stepped into, one a phone holds — the last two also in the classic look's twin below.
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(windows: true), select: "vite", to: file("main-browser-window"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(windows: true), select: "pr", to: file("main-browser-window-agent"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(windows: true, heldBy: ["pr": BrowserDefaults.windowScreen]),
                       select: "pr", to: file("main-browser-window-took"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(windows: true, heldBy: ["portal": "phone-1a2b3c4d"]),
                       select: "portal", to: file("main-browser-window-phone"))
        // The identity and engine box (states identity / update / missing of the same design page).
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(windows: true), select: "vite", identity: .identity,
                       to: file("main-browser-identity"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(windows: true), select: "vite", identity: .updating,
                       to: file("main-browser-engine-update"))
        try await shot(model: model, page: .browser, system: dark, browser: BrowserDemoService(), select: "vite", identity: .missing,
                       to: file("main-browser-engine-missing"))
        try await refresh(model: model, to: .browser, from: .dispatch, system: dark, steps: [6], name: "main-refresh-browser", into: directory)
    }

    /// Two terminals (one busy, one waiting) and the browser's tabs (an agent busy, one waiting). With the rail put
    /// away: a terminal waiting, nothing in the browser.
    private static func state(on page: MainPage, rail: Rail = .shown) -> MainWindowState {
        let state = MainWindowState(page: page, railHidden: rail != .shown)
        let now = Date()
        func row(_ id: String, waiting: Bool) -> LiveSnapshot.Row {
            LiveSnapshot.Row(id: id, title: id, step: "", startedAt: now, needsYou: waiting)
        }
        guard rail == .shown else {
            if rail != .quiet, rail != .bare {
                state.liveChanged(LiveSnapshot(rows: [row("k1", waiting: true)], now: now))
            }
            state.showRail(out: rail == .out)
            return state
        }
        state.liveChanged(LiveSnapshot(rows: [row("k1", waiting: true), row("k2", waiting: false)], now: now))
        state.browserChanged(activity: PageActivity(busy: 1, waiting: 1), title: nil)
        return state
    }

    /// The terminal page's report for a terminal waiting for you.
    private static func head(list: Bool) -> TerminalHead {
        let head = TerminalHead()
        head.name = "AgentSwitch"
        head.git = "main ±5 ↑2"
        head.status = "waiting"
        head.mark = .waiting
        head.tag = "1 Waiting"
        head.context = TerminalContext(harness: "claude-code", model: "claude-opus-5-5", mode: "bypass", cols: 139, rows: 46)
        // Under a profile with a proxy of its own (docs/profiles-v0.md §3.2, §4): its lit dot, its name and its exit.
        head.context?.profile = "work · Tokyo 203.0.113.9"
        head.context?.profileColor = .violet
        head.context?.device = "56967b93c1a04e7d9f20b6a3e85d17c40a9be2f6713d58c4e09a1b7f3c6d2e85"
        // The stand-in page's list (TerminalPageStandIn).
        head.sideWidth = list ? 300 : 0
        // The README's window (renderShowcase): the record of a session at work, in the system's light.
        if showcaseTerminals != nil {
            head.status = "working"
            head.mark = .off
            head.tag = ""
            head.simple = true
            head.light = true
        }
        return head
    }

    /// `browser`: the made-up browser the Browser page shows (`select`: this tab on screen; `compose`: the new tab box open; `note`:
    /// the footer's line; `zoom`: the page zoomed in to this step).
    private static func shot(model: AppModel, page: MainPage, system: NSAppearance?, size: NSSize = size,
                             browser service: BrowserDemoService? = nil, select: String? = nil, compose: Bool = false,
                             note: String? = nil, zoom: Int? = nil, identity: BrowserIdentityDemo? = nil, fullScreen: Bool = false, rail: Rail = .shown,
                             browsers: [BrowserChoice]? = nil, to file: URL) async throws {
        let state = state(on: page, rail: rail)
        let browser = BrowserPageModel(service: { service ?? BrowserDemoService(empty: true) }, state: state, defaults: nil,
                                       recents: BrowserDemoService.recents)
        let (window, _) = makeWindow(model: model, state: state, page: page, system: system, size: size, browser: browser, rail: rail)
        if fullScreen {
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(button)?.isHidden = true }
            state.fullScreen = true
            state.windowChanged(key: true, visible: true)   // the lights in colour, as in the window in use
        }
        if page == .browser {
            browser.setActive(shown: true, visible: true)
            try await DesignPreview.settle()
            if let select { browser.select(select) }
            if compose { browser.composeNew() }
            if let note { browser.say(note) }
            if let zoom { try await zoomIn(browser, to: zoom) }
            // A profile's own browser on the page, chosen at the head of the list (docs/profiles-v0.md §5.2).
            if let browsers { browser.preview(browsers: browsers, key: browsers.last?.key) }
            // The status bar's right end, and its box where a picture is of it.
            let shown = identity ?? (browser.windows ? .closed : .chrome)
            browser.identity.preview(identity: shown.identity, engine: shown.engine, inUse: shown.inUse, open: shown.open)
        }
        try await DesignPreview.settle()
        try await DesignPreview.settle()
        if let wide = showcasePixelsWide {
            try DesignPreview.write(window.contentView?.superview ?? window.contentView!, to: file, pixelsWide: wide)
        } else {
            try DesignPreview.write(window.contentView?.superview ?? window.contentView!, to: file)
        }
        browser.stop()
        window.close()
    }

    /// The password book (`-designPreviewOnly passwords`; user #351): the list with an entry, its password shown, and
    /// an entry being edited, in light and dark.
    static func renderPasswords(model: AppModel, into directory: URL) async throws {
        for (suffix, look) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
            for (name, showing, editing) in [("", false, false), ("-shown", true, false), ("-edit", false, true)] {
                PasswordsDemo.current = PasswordsDemo.make(showing: showing, editing: editing)
                let window = PasswordsWindowController.makeWindow(model: model, node: nil, windowClass: PreviewWindow.self, appearance: NSAppearance(named: look))
                try await DesignPreview.settle()
                try DesignPreview.write(window.contentView?.superview ?? window.contentView!, to: directory.appendingPathComponent("main-passwords\(name)\(suffix).png"))
                window.close()
            }
        }
        PasswordsDemo.current = nil
    }

    /// docs/mesh-v0.md §5.2 (`-designPreviewOnly nodes`, after `model.loadDemoNodes()`): the bar's node choice on this
    /// Mac's own pages (`main-nodes-own`), and the window on another node — `@ Mac mini` in the bar, the strip under it,
    /// the rail without Clash — on Dispatch and on Terminals (`main-nodes-dispatch`, `main-nodes-terminals`), and with
    /// the node gone quiet (`main-nodes-offline`).
    static func renderNodes(model: AppModel, into directory: URL) async throws {
        let dark = NSAppearance(named: .darkAqua)
        func picture(_ name: String, page: MainPage, node: NodeStatus?, system: NSAppearance?) async throws {
            let state = state(on: page)
            state.use(node: node)
            let browser = BrowserPageModel(service: { BrowserDemoService(empty: true) }, state: state, defaults: nil)
            let (window, _) = makeWindow(model: model, state: state, page: page, system: system, browser: browser)
            try await DesignPreview.settle()
            try await DesignPreview.settle()
            try DesignPreview.write(window.contentView?.superview ?? window.contentView!, to: directory.appendingPathComponent("\(name).png"))
            browser.stop()
            window.close()
        }
        let mini = DemoData.nodeList.nodes[0]
        try await picture("main-nodes-own", page: .dispatch, node: nil, system: dark)
        try await picture("main-nodes-dispatch", page: .dispatch, node: mini, system: dark)
        try await picture("main-nodes-dispatch-light", page: .dispatch, node: mini, system: NSAppearance(named: .aqua))
        try await picture("main-nodes-terminals", page: .terminals, node: mini, system: dark)
        model.nodes.loadDemo(NodeList(own: DemoData.nodeList.own, nodes: [NodeStatus(id: mini.id, name: mini.name, state: .offline, deviceId: mini.deviceId, inbound: mini.inbound)]))
        try await picture("main-nodes-offline", page: .terminals, node: mini, system: dark)
        model.nodes.loadDemo(DemoData.nodeList)
    }

    /// The tab on screen zoomed in to `percent` a step at a time, as `+` does it, then its picture as the daemon would
    /// send it for the size this Mac asks for now (the made-up browser's pictures are of one size).
    private static func zoomIn(_ browser: BrowserPageModel, to percent: Int) async throws {
        for _ in BrowserPageZoom.steps where (browser.zoom?.percent ?? percent) < percent { browser.zoomIn() }
        try await DesignPreview.settle()
        guard let id = browser.selectedID, let asked = browser.screen.viewportRequest,
              let frame = BrowserDemoService.frame(of: id, sized: asked) else { return }
        browser.screen.show(frame)
    }

    /// A few steps of the refresh that draws `page` in, from the other page: the page and the bar changed at once, as
    /// the window does, each step held still. No pictures in the classic look, where a page is not drawn in
    /// (`ScanRefresh.plays`).
    private static func refresh(model: AppModel, to page: MainPage, from: MainPage? = nil, system: NSAppearance?, steps: [Int] = [2, 6, 10],
                                name: String, into directory: URL) async throws {
        guard ScanRefresh.plays(in: .current, reduceMotion: false) else { return }
        let from = from ?? (page == .dispatch ? .terminals : .dispatch)
        let state = state(on: from)
        let demo = BrowserDemoService()
        let browser = BrowserPageModel(service: { demo }, state: state, defaults: nil)
        let (window, container) = makeWindow(model: model, state: state, page: from, system: system, browser: browser)
        try await DesignPreview.settle()
        state.show(page)
        MainWindowController.dress(window, for: page, system: system, theme: .system)
        container.show(page)
        if page == .browser {
            browser.setActive(shown: true, visible: true)
            try await DesignPreview.settle()
        }
        for step in steps {
            container.refresh.show(step: step, of: .page, ground: page.ground, line: .scanLine)
            try await DesignPreview.settle()
            try DesignPreview.write(window.contentView?.superview ?? window.contentView!,
                                    to: directory.appendingPathComponent("\(name)-\(step).png"))
        }
        container.refresh.cancel()
        browser.stop()
        window.close()
    }

    /// The same window to keep on screen (PerfProbe): its state, to change pages with.
    static func liveWindow(model: AppModel, page: MainPage) -> (NSWindow, PageContainer, MainWindowState) {
        let state = state(on: page)
        let browser = BrowserPageModel(service: { BrowserDemoService() }, state: state, defaults: nil)
        let (window, container) = makeWindow(model: model, state: state, page: page, system: nil, browser: browser)
        return (window, container, state)
    }

    private static func makeWindow(model: AppModel, state: MainWindowState, page: MainPage, system: NSAppearance?,
                                   size: NSSize = size, browser: BrowserPageModel,
                                   rail: Rail = .shown) -> (NSWindow, PageContainer) {
        let window = PreviewWindow(contentRect: NSRect(origin: .zero, size: size),
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                   backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        let dispatch = NSHostingView(rootView: RoomsPage(state: state, desk: true).environment(model))
        let container = PageContainer(pages: [.dispatch: dispatch, .terminals: showcaseTerminals ?? NSHostingView(rootView: TerminalPageStandIn(list: rail != .bare)),
                                              .browser: BrowserPage.host(browser),
                                              .clash: NSHostingView(rootView: ClashPage(state: state, demo: .demo).environment(model)),
                                              .rooms: NSHostingView(rootView: RoomsPage(state: state, demo: RoomsDemo.instead ?? .demo).environment(model))])
        let host = NSHostingController(rootView: MainWindowRoot(state: state, head: head(list: rail != .bare), model: model, content: container,
                                                                actions: MainBarActions(), browser: browser))
        host.sizingOptions = []
        window.contentViewController = host
        window.setContentSize(size)
        state.barHeight = max(28, window.frame.height - window.contentLayoutRect.height)
        state.lightsEnd = window.standardWindowButton(.zoomButton)?.frame.maxX ?? 70
        MainWindowController.dress(window, for: page, system: system, theme: .system)
        container.show(page)
        return (window, container)
    }
}

/// Where the terminal page would be: its list's edge and a line saying it is not loaded here.
private struct TerminalPageStandIn: View {
    /// Its list is open.
    var list = true

    var body: some View {
        HStack(spacing: 0) {
            if list {
                Color.black.frame(width: 300)
                    .overlay(alignment: .trailing) { Rectangle().fill(Color(nsColor: .barEdge)).frame(width: 1) }
            }
            Text("Terminal Page · Not Loaded in Preview").mono(12).foregroundStyle(Color.inkDim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
    }
}
#endif
