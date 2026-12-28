import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

@MainActor
private protocol HostingSizingInspectable {
    var inspectedSizingOptions: NSHostingSizingOptions { get }
}

extension NSHostingView: HostingSizingInspectable {
    var inspectedSizingOptions: NSHostingSizingOptions { sizingOptions }
}

/// Regression tests & real-component render checks for `#6270` GPU Core Animation migration
/// (`PulsingDotView`, `TurningRingView`, `IslandBarsView`, `IndeterminateBarView`, `ShimmerBandView`, and `sizingOptions`).
@MainActor
final class LayerMotionTests: XCTestCase {
    private func makeWindow(content: NSView, size: NSSize = NSSize(width: 240, height: 120)) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        content.frame = NSRect(origin: .zero, size: size)
        window.contentView = content
        window.orderBack(nil)
        content.layoutSubtreeIfNeeded()
        return window
    }

    func testTurningRingAnimatesOnlyWhenActiveKeepsPhaseAndUpdatesPaletteAndScale() {
        let ring = TurningRingView(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
        ring.turning = true
        XCTAssertFalse(ring.hasActiveAnimation, "detached view must not animate off-window")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        container.addSubview(ring)
        let win = makeWindow(content: container)
        defer { win.close() }
        ring.layoutSubtreeIfNeeded()
        XCTAssertTrue(ring.hasActiveAnimation)
        XCTAssertEqual(ring.currentContentsScale, win.backingScaleFactor)

        let firstOffset = ring.activeAnimation?.timeOffset
        ring.color = .systemRed
        ring.paletteVersion = 1
        ring.move()
        XCTAssertEqual(ring.activeAnimation?.timeOffset, firstOffset, "repeated updates must not reset animation phase")
        XCTAssertEqual(ring.currentStrokeColor, NSColor.systemRed.cgColor)

        ring.turning = false
        XCTAssertFalse(ring.hasActiveAnimation)
        ring.turning = true
        XCTAssertTrue(ring.hasActiveAnimation)
        ring.removeFromSuperview()
        XCTAssertFalse(ring.hasActiveAnimation)
    }

    func testPulsingDotAnimatesOnlyWhenPulsingAndInWindowKeepsPhaseAndUpdatesColor() {
        let dot = PulsingDotView(frame: NSRect(x: 0, y: 0, width: 12, height: 12))
        dot.pulsing = true
        XCTAssertFalse(dot.hasActiveAnimation, "detached view must not animate off-window")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        container.addSubview(dot)
        let win = makeWindow(content: container)
        defer { win.close() }
        dot.layoutSubtreeIfNeeded()
        XCTAssertTrue(dot.hasActiveAnimation, "visible pulsing dot should attach Core Animation")
        XCTAssertEqual(dot.currentContentsScale, win.backingScaleFactor)

        // Repeated updateNSView / palette refreshes must not reset the running animation phase, while updating CGColor.
        let firstOffset = dot.activeAnimation?.timeOffset
        dot.color = .systemGreen
        dot.paletteVersion = 2
        dot.move()
        XCTAssertEqual(dot.activeAnimation?.timeOffset, firstOffset)
        XCTAssertEqual(dot.currentDotColor, NSColor.systemGreen.cgColor)

        // Turning pulsing off (e.g. !onScreen or Reduce Motion) removes CAAnimation immediately.
        dot.pulsing = false
        XCTAssertFalse(dot.hasActiveAnimation)

        // Turning back on restores animation, and leaving the window removes it.
        dot.pulsing = true
        XCTAssertTrue(dot.hasActiveAnimation)
        dot.removeFromSuperview()
        XCTAssertFalse(dot.hasActiveAnimation)
    }

    func testIslandBarsAnimatesOnlyWhenAnimatingAndInWindowKeepsPhase() {
        let bars = IslandBarsView(frame: NSRect(x: 0, y: 0, width: 13, height: 12))
        bars.animating = true
        XCTAssertFalse(bars.hasActiveAnimation)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        container.addSubview(bars)
        let win = makeWindow(content: container)
        defer { win.close() }
        bars.layoutSubtreeIfNeeded()
        XCTAssertTrue(bars.hasActiveAnimation)
        XCTAssertEqual(bars.activeAnimations.count, 3)
        XCTAssertEqual(bars.currentContentsScale, win.backingScaleFactor)

        let firstOffsets = bars.activeAnimations.map(\.timeOffset)
        bars.color = .systemPurple
        bars.paletteVersion = 1
        bars.move()
        XCTAssertEqual(bars.activeAnimations.map(\.timeOffset), firstOffsets)
        XCTAssertEqual(bars.currentBarColor, NSColor.systemPurple.cgColor)

        bars.animating = false
        XCTAssertFalse(bars.hasActiveAnimation)

        bars.animating = true
        XCTAssertTrue(bars.hasActiveAnimation)
        bars.removeFromSuperview()
        XCTAssertFalse(bars.hasActiveAnimation)
    }

    func testIndeterminateBarAnimatesOnlyWhenActiveAndInWindowKeepsPhase() {
        let bar = IndeterminateBarView(frame: NSRect(x: 0, y: 0, width: 220, height: 5))
        bar.animate = true
        XCTAssertFalse(bar.hasActiveAnimation)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 40))
        container.addSubview(bar)
        let win = makeWindow(content: container)
        defer { win.close() }
        bar.layoutSubtreeIfNeeded()
        XCTAssertTrue(bar.hasActiveAnimation)
        XCTAssertEqual(bar.currentContentsScale, win.backingScaleFactor)

        let firstAnim = bar.activeAnimation
        bar.runnerColor = .systemOrange
        bar.paletteVersion = 3
        bar.move()
        XCTAssertNotNil(firstAnim)
        XCTAssertTrue(bar.hasActiveAnimation)
        XCTAssertEqual(bar.currentRunnerColor, NSColor.systemOrange.cgColor)

        bar.animate = false
        XCTAssertFalse(bar.hasActiveAnimation)

        bar.animate = true
        XCTAssertTrue(bar.hasActiveAnimation)
        bar.removeFromSuperview()
        XCTAssertFalse(bar.hasActiveAnimation)
    }

    func testShimmerBandAnimatesOnlyWhenInWindowWithPositiveWidthAndKeepsPhaseOnPaletteUpdate() {
        let shimmer = ShimmerBandView(frame: NSRect(x: 0, y: 0, width: 160, height: 18))
        shimmer.classic = true
        XCTAssertFalse(shimmer.hasActiveAnimation)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        container.addSubview(shimmer)
        let win = makeWindow(content: container)
        defer { win.close() }
        shimmer.layoutSubtreeIfNeeded()
        XCTAssertTrue(shimmer.hasActiveAnimation)
        XCTAssertEqual(shimmer.currentContentsScale, win.backingScaleFactor)

        let firstOffset = shimmer.activeAnimation?.timeOffset
        shimmer.tint = .systemTeal
        shimmer.paletteVersion = 1
        XCTAssertEqual(shimmer.activeAnimation?.timeOffset, firstOffset)
        XCTAssertEqual(shimmer.currentBandColors?.count, 3)

        shimmer.removeFromSuperview()
        XCTAssertFalse(shimmer.hasActiveAnimation)
    }

    func testBrowserPageHostDisablesAutoLayoutSizingOptions() throws {
        let state = MainWindowState(page: .browser)
        let model = BrowserPageModel(service: { DaemonClient(port: 1) }, state: state, defaults: nil)
        let view = BrowserPage.host(model)
        let hosting = try XCTUnwrap(view as? HostingSizingInspectable, "expected NSHostingView, got \(type(of: view))")
        XCTAssertEqual(hosting.inspectedSizingOptions, [])
    }

    // MARK: - Real Component Visual Previews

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

    func testMigratedGPUMotionComponentsRenderCleanlyAcrossThemes() throws {
        let renderDir = ProcessInfo.processInfo.environment["AGENTSWITCH_RENDER_6270_DIR"]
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

        func showcase(look: InterfaceLook) -> some View {
            VStack(alignment: .leading, spacing: 14) {
                PartLabel("GPU Core Animation Components (#6270)")

                HStack(spacing: 14) {
                    HStack(spacing: 8) {
                        BlinkingSquare()
                        Text("Waiting for approval").font(.system(size: 12.5)).foregroundStyle(Look.ink)
                    }
                    HStack(spacing: 8) {
                        BrailleSpinner(size: 13)
                        Text("Working").font(.system(size: 12.5)).foregroundStyle(Look.ink2)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        IslandBars(color: LiveLook.busy, still: false)
                        Text("Live Island").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.white)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.black.opacity(0.88)))
                }
                .padding(12)
                .background(Look.panel)
                .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0))
                .overlay(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0).stroke(Look.line, lineWidth: 1))

                VStack(alignment: .leading, spacing: 8) {
                    ShimmerText(text: "@mac-agy 正在输入…", size: 12.5, color: Look.ink2)
                    HStack(spacing: 8) {
                        Text("Downloading update…").font(.system(size: 12)).foregroundStyle(Look.ink2)
                        Spacer()
                        Text("GPU CALayer").mono(11).foregroundStyle(Look.faint)
                    }
                    AgentProgressBar(fraction: nil, height: 5)
                }
                .padding(12)
                .background(Look.panel)
                .clipShape(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0))
                .overlay(RoundedRectangle(cornerRadius: look.isClassic ? Look.panelRadius : 0).stroke(Look.line, lineWidth: 1))
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Look.ground)
            .environment(\.interfaceLook, look)
            .environment(\.onScreen, true)
        }

        let cases: [(InterfaceLook, ColorScheme, NSAppearance.Name, String)] = [
            (.classic, .light, .aqua, "mac-6270-classic-light-motion.png"),
            (.classic, .dark, .darkAqua, "mac-6270-classic-dark-motion.png"),
            (.pixel, .dark, .darkAqua, "mac-6270-pixel-dark-motion.png"),
        ]
        for (look, scheme, appearance, filename) in cases {
            configureLook(look)
            let (win, hosting) = host(showcase(look: look).environment(\.colorScheme, scheme), appearance: appearance, size: NSSize(width: 500, height: 220))
            defer { win.close() }
            XCTAssertGreaterThan(hosting.bounds.width, 450)
            if let renderDir { try snapshot(hosting, to: renderDir.appendingPathComponent(filename)) }
        }
    }
}
