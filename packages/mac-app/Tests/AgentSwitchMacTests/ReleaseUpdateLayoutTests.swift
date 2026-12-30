import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

private struct UpdateLayoutAnchorKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

@MainActor
private final class UpdateLayoutProbeBox {
    var anchorY: CGFloat = 0
}

@MainActor
final class ReleaseUpdateLayoutTests: XCTestCase {
    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        let root = AnyView(view.frame(width: size.width, height: size.height, alignment: .topLeading))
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

    private func downloadingState(downloadedMB: Double, totalMB: Double = 221.8, stage: String = "downloading") -> NodeReleaseUpdate {
        let total = Int64((totalMB * 1024 * 1024).rounded())
        let downloaded = Int64((downloadedMB * 1024 * 1024).rounded())
        return NodeReleaseUpdate(
            current: "1.8.0",
            supported: true,
            phase: "downloading",
            available: "1.8.1",
            notes: "### Highlights\n- Stable release update progress layout.",
            publishedAt: "2026-12-30T13:00:00Z",
            releaseUrl: "https://github.com/agentswitch/AgentSwitch/releases/tag/v1.8.1",
            progress: NodeReleaseUpdate.Progress(stage: stage, downloaded: downloaded, total: total)
        )
    }

    /// Regression for #7169/#7170: stepping download progress digits across narrow (`1`/`7`) and wide (`8`/`0`)
    /// values and digit-count boundaries must never cause `ReleaseUpdateSection` to flip between 1-row and 2-row
    /// layout or shift controls/progress vertically in Classic or Pixel.
    func testReleaseUpdateSectionLayoutStaysStableAcrossProgressTicks() async throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_7169_DIR"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }

        let savedLook = UserDefaults.standard.string(forKey: InterfaceLook.key)
        let savedLight = PaletteStore.loadLightID()
        let savedDark = PaletteStore.loadDarkID()
        let savedHoliday = UserDefaults.standard.string(forKey: HolidayTheme.activeKey)
        let savedAutoCheck = UserDefaults.standard.object(forKey: ReleaseOffer.autoCheckKey)
        let savedSkipped = UserDefaults.standard.string(forKey: ReleaseOffer.skippedKey)
        defer {
            if let savedLook { UserDefaults.standard.set(savedLook, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            PaletteStore.setLightID(savedLight)
            PaletteStore.setDarkID(savedDark)
            if let savedHoliday { UserDefaults.standard.set(savedHoliday, forKey: HolidayTheme.activeKey) }
            else { UserDefaults.standard.removeObject(forKey: HolidayTheme.activeKey) }
            if let savedAutoCheck { UserDefaults.standard.set(savedAutoCheck, forKey: ReleaseOffer.autoCheckKey) }
            else { UserDefaults.standard.removeObject(forKey: ReleaseOffer.autoCheckKey) }
            if let savedSkipped { UserDefaults.standard.set(savedSkipped, forKey: ReleaseOffer.skippedKey) }
            else { UserDefaults.standard.removeObject(forKey: ReleaseOffer.skippedKey) }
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

        UserDefaults.standard.set(true, forKey: ReleaseOffer.autoCheckKey)
        UserDefaults.standard.removeObject(forKey: ReleaseOffer.skippedKey)

        let ticks: [(Double, String)] = [
            (2.2, "downloading"),    // 1% (2.2 / 221.8 MB) — narrow digits
            (15.5, "downloading"),   // 7% (15.5 / 221.8 MB)
            (122.5, "downloading"),  // 55% (122.5 / 221.8 MB) — 3-digit MB
            (195.2, "downloading"),  // 88% (195.2 / 221.8 MB) — wide 8s
            (221.8, "downloading"),  // 100% (221.8 / 221.8 MB) — 3-digit %
            (221.8, "verifying"),    // Verifying package…
        ]

        // Check multiple realistic Settings pane widths across Classic & Pixel, including the old 580-660pt jitter band.
        for look in [InterfaceLook.classic, InterfaceLook.pixel] {
            for width in [CGFloat(540), CGFloat(600), CGFloat(660), CGFloat(720)] {
                configureLook(look)
                let appModel = AppModel()
                appModel.releases.stage(downloadingState(downloadedMB: ticks[0].0, stage: ticks[0].1))
                let probe = UpdateLayoutProbeBox()
                let view = Form {
                    ReleaseUpdateSection()
                    Section {
                        Color.clear
                            .frame(height: 1)
                            .background(
                                GeometryReader { geo in
                                    Color.clear.preference(key: UpdateLayoutAnchorKey.self, value: geo.frame(in: .named("probe")).minY)
                                }
                            )
                    }
                }
                .formStyle(.grouped)
                .coordinateSpace(name: "probe")
                .onPreferenceChange(UpdateLayoutAnchorKey.self) { probe.anchorY = $0 }
                .environment(appModel)
                .environment(\.interfaceLook, look)

                let (window, hosting) = host(view, appearance: .darkAqua, size: NSSize(width: width, height: 320))
                defer { window.close() }
                try await Task.sleep(for: .milliseconds(60))
                hosting.layoutSubtreeIfNeeded()

                let baselineY = probe.anchorY
                XCTAssertGreaterThan(baselineY, 100, "Expected ReleaseUpdateSection to occupy height before anchor at \(look.rawValue) width \(width)")

                for (mb, stage) in ticks.dropFirst() {
                    appModel.releases.stage(downloadingState(downloadedMB: mb, stage: stage))
                    try await Task.sleep(for: .milliseconds(40))
                    hosting.layoutSubtreeIfNeeded()
                    XCTAssertEqual(
                        probe.anchorY,
                        baselineY,
                        accuracy: 0.5,
                        "ReleaseUpdateSection shifted vertically at \(look.rawValue) width \(width) during \(mb) MB (\(stage))"
                    )
                }
            }
        }

        // Verify UpdateStrip stays locked to its fixed 24pt height across progress ticks.
        configureLook(.classic)
        let stripModel = AppModel()
        stripModel.releases.stage(downloadingState(downloadedMB: ticks[0].0, stage: ticks[0].1))
        let stripProbe = UpdateLayoutProbeBox()
        let stripView = VStack(alignment: .leading, spacing: 0) {
            UpdateStrip(releases: stripModel.releases)
            Color.clear
                .frame(height: 1)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: UpdateLayoutAnchorKey.self, value: geo.frame(in: .named("strip")).minY)
                    }
                )
        }
        .coordinateSpace(name: "strip")
        .onPreferenceChange(UpdateLayoutAnchorKey.self) { stripProbe.anchorY = $0 }
        .environment(\.interfaceLook, .classic)

        let (sw, sv) = host(stripView, appearance: .darkAqua, size: NSSize(width: 640, height: 60))
        defer { sw.close() }
        try await Task.sleep(for: .milliseconds(60))
        sv.layoutSubtreeIfNeeded()
        XCTAssertEqual(stripProbe.anchorY, UpdateStrip.height, accuracy: 0.5)
        for (mb, stage) in ticks.dropFirst() {
            stripModel.releases.stage(downloadingState(downloadedMB: mb, stage: stage))
            try await Task.sleep(for: .milliseconds(30))
            sv.layoutSubtreeIfNeeded()
            XCTAssertEqual(stripProbe.anchorY, UpdateStrip.height, accuracy: 0.5)
        }

        // Optional visual snapshots across Classic Dark, Classic Light, and Pixel Dark.
        if let renderDir {
            let cases: [(String, InterfaceLook, NSAppearance.Name)] = [
                ("update-downloading-classic-dark.png", .classic, .darkAqua),
                ("update-downloading-classic-light.png", .classic, .aqua),
                ("update-downloading-pixel-dark.png", .pixel, .darkAqua),
            ]
            for (filename, look, appearance) in cases {
                configureLook(look)
                let appModel = AppModel()
                appModel.releases.stage(downloadingState(downloadedMB: 122.5, totalMB: 221.8, stage: "downloading"))
                let composite = VStack(alignment: .leading, spacing: 12) {
                    UpdateStrip(releases: appModel.releases)
                    Form {
                        ReleaseUpdateSection()
                    }
                    .formStyle(.grouped)
                    .environment(appModel)
                }
                .background(Look.ground)
                .environment(\.interfaceLook, look)

                let (w, v) = host(composite, appearance: appearance, size: NSSize(width: 640, height: 240))
                defer { w.close() }
                try await Task.sleep(for: .milliseconds(60))
                v.layoutSubtreeIfNeeded()
                try snapshot(v, to: renderDir.appendingPathComponent(filename))
            }
        }
    }
}
