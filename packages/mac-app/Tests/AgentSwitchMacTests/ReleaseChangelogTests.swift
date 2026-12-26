import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

@MainActor
final class ReleaseChangelogTests: XCTestCase {
    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func snapshot(_ view: NSView, to url: URL) throws {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: url)
        }
    }

    func testChangelogSheetAndUpdateEntriesRenderAcrossClassicAndPixel() async throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_5920_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        func configureLook(_ look: InterfaceLook) {
            UserDefaults.standard.set(look.rawValue, forKey: InterfaceLook.key)
            PaletteStore.setLightID(.default)
            PaletteStore.setDarkID(.default)
            UserDefaults.standard.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
            InterfaceLook.forgetCache()
            PaletteCache.shared.forget()
            PaletteColorTokens.shared.syncIfNeeded()
        }

        let sampleNotes = """
        ### Highlights
        - **Subagent Viewer**: inspect running and historical subagents in a frameless modal without losing scroll position.
        - **Release Changelog**: preview concise update notes directly from `Settings › General › App Updates` or the update banner.
        - **Agent Installers**: added one-click install for `agy` and `grok` with linear progress bars and system proxy support.

        ### Fixes
        - Fixed avatar picker default tab mismatch under Classic appearance.
        - Live profile sync across Terminals and Rooms after creating or deleting a profile.
        """
        let sampleState = NodeReleaseUpdate(
            current: "1.5.54",
            supported: true,
            phase: "checked",
            available: "1.5.55",
            notes: sampleNotes,
            publishedAt: "2026-12-26T08:30:00Z",
            releaseUrl: "https://github.com/agentswitch/AgentSwitch/releases/tag/v1.5.55"
        )
        XCTAssertTrue(sampleState.hasChangelog)

        // 1. Classic Light: ReleaseChangelogSheet
        configureLook(.classic)
        let (w1, v1) = host(
            ReleaseChangelogSheet(state: sampleState)
                .environment(\.interfaceLook, .classic),
            appearance: .aqua,
            size: NSSize(width: 540, height: 420)
        )
        defer { w1.close() }
        try await Task.sleep(for: .milliseconds(50))
        v1.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(v1.bounds.width, 0)
        if let renderDir { try snapshot(v1, to: renderDir.appendingPathComponent("mac-5920-classic-light-sheet.png")) }

        // 2. Classic Light: UpdateStrip + ReleaseUpdateSection with borderless `Changelog` trigger
        let savedAutoCheck = UserDefaults.standard.object(forKey: ReleaseOffer.autoCheckKey)
        let savedSkipped = UserDefaults.standard.string(forKey: ReleaseOffer.skippedKey)
        defer {
            if let savedAutoCheck { UserDefaults.standard.set(savedAutoCheck, forKey: ReleaseOffer.autoCheckKey) }
            else { UserDefaults.standard.removeObject(forKey: ReleaseOffer.autoCheckKey) }
            if let savedSkipped { UserDefaults.standard.set(savedSkipped, forKey: ReleaseOffer.skippedKey) }
            else { UserDefaults.standard.removeObject(forKey: ReleaseOffer.skippedKey) }
        }
        UserDefaults.standard.set(true, forKey: ReleaseOffer.autoCheckKey)
        UserDefaults.standard.removeObject(forKey: ReleaseOffer.skippedKey)
        let appModel = AppModel()
        appModel.releases.stage(sampleState, checkedAt: Date())
        let stripAndSettings = VStack(alignment: .leading, spacing: 14) {
            UpdateStrip(releases: appModel.releases)
            Form {
                ReleaseUpdateSection()
            }
            .formStyle(.grouped)
            .environment(appModel)
        }
        .background(Look.ground)
        .environment(\.interfaceLook, .classic)

        let (w2, v2) = host(stripAndSettings, appearance: .aqua, size: NSSize(width: 720, height: 240))
        defer { w2.close() }
        try await Task.sleep(for: .milliseconds(50))
        v2.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v2, to: renderDir.appendingPathComponent("mac-5920-classic-light-entry.png")) }

        // 3. Classic Dark: ReleaseChangelogSheet
        let (w3, v3) = host(
            ReleaseChangelogSheet(state: sampleState)
                .environment(\.interfaceLook, .classic),
            appearance: .darkAqua,
            size: NSSize(width: 540, height: 420)
        )
        defer { w3.close() }
        try await Task.sleep(for: .milliseconds(50))
        v3.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v3, to: renderDir.appendingPathComponent("mac-5920-classic-dark-sheet.png")) }

        // 4. Pixel Dark: ReleaseChangelogSheet
        configureLook(.pixel)
        let (w4, v4) = host(
            ReleaseChangelogSheet(state: sampleState)
                .environment(\.interfaceLook, .pixel),
            appearance: .darkAqua,
            size: NSSize(width: 540, height: 420)
        )
        defer { w4.close() }
        try await Task.sleep(for: .milliseconds(50))
        v4.layoutSubtreeIfNeeded()
        if let renderDir { try snapshot(v4, to: renderDir.appendingPathComponent("mac-5920-pixel-dark-sheet.png")) }
    }
}
