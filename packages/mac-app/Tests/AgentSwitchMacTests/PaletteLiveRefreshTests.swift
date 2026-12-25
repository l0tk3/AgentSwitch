import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// End-to-end regression tests for `#5749` (live palette switching without toggling `AppTheme` / `NSAppearance`).
///
/// Verifies that changing Light/Dark/Custom/Holiday palettes:
/// - produces fresh `NSColor`/`Color` identities (bypassing AppKit's named-color cache);
/// - updates rendered pixels in a hosted `NSWindow` immediately even in descendant SwiftUI views that never read
///   `@Environment(\.paletteStamp)` and WITHOUT resetting `@State` (open sheets / subpages stay intact);
/// - updates `NSWindow.backgroundColor` via `MainWindowController.dress` and AppKit `ProseTextView` colors while
///   preserving text selection;
/// - ignores unrelated `UserDefaults` writes so normal app activity causes zero spurious redraws.
@MainActor
final class PaletteLiveRefreshTests: XCTestCase {
    private static let savedKeys = [
        InterfaceLook.key,
        AppTheme.key,
        LightPaletteID.key,
        DarkPaletteID.key,
        CustomPalette.lightKey,
        CustomPalette.darkKey,
        HolidayTheme.activeKey,
        HolidayTheme.decorationsOnlyKey,
    ]

    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        let defaults = UserDefaults.standard
        savedDefaults = [:]
        for key in Self.savedKeys {
            if let value = defaults.object(forKey: key) {
                savedDefaults[key] = value
            }
        }
        resetPaletteDefaults()
    }

    override func tearDown() async throws {
        let defaults = UserDefaults.standard
        for key in Self.savedKeys {
            if let value = savedDefaults[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        InterfaceLook.forgetCache()
        PaletteCache.shared.forget()
        PaletteColorTokens.shared.syncIfNeeded()
        try await super.tearDown()
    }

    private func resetPaletteDefaults() {
        let defaults = UserDefaults.standard
        defaults.set(InterfaceLook.classic.rawValue, forKey: InterfaceLook.key)
        defaults.set(AppTheme.system.rawValue, forKey: AppTheme.key)
        defaults.set(LightPaletteID.default.rawValue, forKey: LightPaletteID.key)
        defaults.set(DarkPaletteID.default.rawValue, forKey: DarkPaletteID.key)
        defaults.removeObject(forKey: CustomPalette.lightKey)
        defaults.removeObject(forKey: CustomPalette.darkKey)
        defaults.set(HolidayTheme.none.rawValue, forKey: HolidayTheme.activeKey)
        defaults.set(false, forKey: HolidayTheme.decorationsOnlyKey)
        InterfaceLook.forgetCache()
        PaletteCache.shared.forget()
        PaletteColorTokens.shared.syncIfNeeded()
    }

    private func srgbHex(_ color: NSColor, appearance name: NSAppearance.Name) -> UInt32 {
        let appearance = NSAppearance(named: name)!
        var resolved: NSColor = color
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? NSColor(cgColor: color.cgColor)?.usingColorSpace(.sRGB) ?? color
        }
        let r = UInt32((max(0, min(1, resolved.redComponent)) * 255).rounded())
        let g = UInt32((max(0, min(1, resolved.greenComponent)) * 255).rounded())
        let b = UInt32((max(0, min(1, resolved.blueComponent)) * 255).rounded())
        return (r << 16) | (g << 8) | b
    }

    private func host<V: View>(_ view: V, appearance: NSAppearance.Name, size: NSSize) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view.frame(width: size.width, height: size.height, alignment: .topLeading)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.colorSpace = .sRGB
        window.appearance = NSAppearance(named: appearance)
        window.contentView = hosting
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func settle(_ view: NSView) async {
        for _ in 0..<4 {
            try? await Task.sleep(for: .milliseconds(25))
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            view.needsDisplay = true
        }
    }

    private func samplePixelHex(in view: NSView, at point: NSPoint) throws -> UInt32 {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let cg = try XCTUnwrap(rep.cgImage)
        let w = cg.width, h = cg.height
        let srgbSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: srgbSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let scaleX = CGFloat(w) / max(1, view.bounds.width)
        let scaleY = CGFloat(h) / max(1, view.bounds.height)
        let px = min(max(0, Int((point.x * scaleX).rounded())), w - 1)
        let py = min(max(0, Int((point.y * scaleY).rounded())), h - 1)
        let offset = (py * w + px) * 4
        return (UInt32(pixels[offset]) << 16) | (UInt32(pixels[offset + 1]) << 8) | UInt32(pixels[offset + 2])
    }

    private func assertColorClose(_ actualHex: UInt32, _ expectedHex: UInt32, tolerance: Int = 4, file: StaticString = #filePath, line: UInt = #line) {
        let ar = Int((actualHex >> 16) & 0xFF), ag = Int((actualHex >> 8) & 0xFF), ab = Int(actualHex & 0xFF)
        let er = Int((expectedHex >> 16) & 0xFF), eg = Int((expectedHex >> 8) & 0xFF), eb = Int(expectedHex & 0xFF)
        let diff = max(abs(ar - er), max(abs(ag - eg), abs(ab - eb)))
        XCTAssertLessThanOrEqual(
            diff,
            tolerance,
            String(format: "Expected #%06X (±%d), got #%06X", expectedHex, tolerance, actualHex),
            file: file,
            line: line
        )
    }

    // MARK: - 1. Fresh Color & NSColor Identities on Palette Switch

    func testPaletteSwitchProducesFreshTokenIdentitiesAndResolvedColorsWithoutChangingAppearance() {
        let initialGroundNS = NSColor.dispatchGround
        let initialGroundColor = Look.ground
        let initialSignalColor = Color.signal
        let initialVersion = PaletteColorTokens.shared.version

        XCTAssertEqual(srgbHex(initialGroundNS, appearance: .aqua), PaletteResolver.preset(light: .default, classic: true).ground)

        // Switch Light palette only (AppTheme / NSAppearance untouched).
        PaletteStore.setLightID(.warmPaper)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)

        let warmGroundNS = NSColor.dispatchGround
        let warmGroundColor = Look.ground
        let warmSignalColor = Color.signal

        XCTAssertGreaterThan(PaletteColorTokens.shared.version, initialVersion)
        XCTAssertNotEqual(initialGroundNS, warmGroundNS)
        XCTAssertNotEqual(initialGroundColor, warmGroundColor)
        XCTAssertNotEqual(initialSignalColor, warmSignalColor)

        let warmExpected = PaletteResolver.preset(light: .warmPaper, classic: true)
        XCTAssertEqual(srgbHex(warmGroundNS, appearance: .aqua), warmExpected.ground)
        XCTAssertEqual(srgbHex(NSColor(warmSignalColor), appearance: .aqua), warmExpected.signal)

        // Switch Dark palette only.
        let beforeDarkVersion = PaletteColorTokens.shared.version
        PaletteStore.setDarkID(.midnightSlate)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)

        let slateGroundNS = NSColor.dispatchGround
        XCTAssertGreaterThan(PaletteColorTokens.shared.version, beforeDarkVersion)
        XCTAssertNotEqual(warmGroundNS, slateGroundNS)
        XCTAssertEqual(srgbHex(slateGroundNS, appearance: .darkAqua), PaletteResolver.preset(dark: .midnightSlate, classic: true).ground)
        // Light palette stays Warm Paper simultaneously.
        XCTAssertEqual(srgbHex(slateGroundNS, appearance: .aqua), warmExpected.ground)

        // Holiday override & Decorations Only toggle.
        HolidaySchedule.userChose(.christmas)
        NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
        XCTAssertEqual(srgbHex(NSColor.dispatchGround, appearance: .darkAqua), PaletteResolver.christmasHoliday(classic: true, dark: true).ground)

        HolidaySchedule.setDecorationsOnly(true)
        NotificationCenter.default.post(name: HolidayTheme.changed, object: nil)
        XCTAssertEqual(srgbHex(NSColor.dispatchGround, appearance: .darkAqua), PaletteResolver.preset(dark: .midnightSlate, classic: true).ground)
    }

    // MARK: - 2. Hosted NSWindow Pixel Verification (Light + Dark, Preserving @State)

    func testHostedLightWindowRepaintsPixelsImmediatelyWithoutChangingAppearanceOrReadingPaletteStamp() async throws {
        let tracker = StateRetentionTracker()
        let (window, hosting) = host(
            PaletteProbeRoot(tracker: tracker).followsWindow(),
            appearance: .aqua,
            size: NSSize(width: 240, height: 120)
        )
        defer { window.close() }
        await settle(hosting)

        let initialToken = try XCTUnwrap(tracker.lastSeenToken)
        let defaultLight = PaletteResolver.preset(light: .default, classic: true)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 40, y: 60)), defaultLight.ground)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 120, y: 60)), defaultLight.chrome)

        // Switch ONLY Light palette to Warm Paper — no AppTheme or NSAppearance change.
        PaletteStore.setLightID(.warmPaper)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        await settle(hosting)

        let warmLight = PaletteResolver.preset(light: .warmPaper, classic: true)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 40, y: 60)), warmLight.ground)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 120, y: 60)), warmLight.chrome)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 200, y: 60)), try XCTUnwrap(warmLight.signal))
        // Child @State was preserved in place (open sheet / subpage would NOT be dismissed).
        XCTAssertEqual(tracker.lastSeenToken, initialToken)

        // Save a Custom Light palette and verify live update again.
        let custom = CustomPalette(base: LightPaletteID.warmPaper.rawValue, accent: "#1E824C", ground: "#EBF5EE", chrome: "#D7EAD9", said: "#DCEEE0")
        custom.save(dark: false)
        PaletteStore.setLightID(.custom)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        await settle(hosting)

        let derived = PaletteResolver.derive(dark: false, classic: true, custom: custom)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 40, y: 60)), derived.ground)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 120, y: 60)), derived.chrome)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 200, y: 60)), derived.previewAccent)
        XCTAssertEqual(tracker.lastSeenToken, initialToken)
    }

    func testHostedDarkWindowRepaintsPixelsImmediatelyWithoutChangingAppearanceOrReadingPaletteStamp() async throws {
        let tracker = StateRetentionTracker()
        let (window, hosting) = host(
            PaletteProbeRoot(tracker: tracker).followsWindow(),
            appearance: .darkAqua,
            size: NSSize(width: 240, height: 120)
        )
        defer { window.close() }
        await settle(hosting)

        let initialToken = try XCTUnwrap(tracker.lastSeenToken)
        let defaultDark = PaletteResolver.preset(dark: .default, classic: true)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 40, y: 60)), defaultDark.ground)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 120, y: 60)), defaultDark.chrome)

        // Switch ONLY Dark palette to Midnight Slate.
        PaletteStore.setDarkID(.midnightSlate)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        await settle(hosting)

        let slate = PaletteResolver.preset(dark: .midnightSlate, classic: true)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 40, y: 60)), slate.ground)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 120, y: 60)), slate.chrome)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 200, y: 60)), try XCTUnwrap(slate.signal))
        XCTAssertEqual(tracker.lastSeenToken, initialToken)

        // Switch to Warm Espresso.
        PaletteStore.setDarkID(.warmEspresso)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        await settle(hosting)

        let espresso = PaletteResolver.preset(dark: .warmEspresso, classic: true)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 40, y: 60)), espresso.ground)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 120, y: 60)), espresso.chrome)
        assertColorClose(try samplePixelHex(in: hosting, at: NSPoint(x: 200, y: 60)), try XCTUnwrap(espresso.signal))
        XCTAssertEqual(tracker.lastSeenToken, initialToken)
    }

    // MARK: - 3. MainWindowController.dress Updates NSWindow.backgroundColor Live

    func testMainWindowDressUpdatesWindowBackgroundColorOnPaletteSwitch() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        MainWindowController.dress(window, for: .dispatch, system: NSAppearance(named: .darkAqua), theme: .system)
        let beforeBG = window.backgroundColor!
        XCTAssertEqual(srgbHex(beforeBG, appearance: .darkAqua), PaletteResolver.preset(dark: .default, classic: true).ground)

        PaletteStore.setDarkID(.nordicFrost)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        MainWindowController.dress(window, for: .dispatch, system: NSAppearance(named: .darkAqua), theme: .system)

        let afterBG = window.backgroundColor!
        XCTAssertNotEqual(beforeBG, afterBG)
        XCTAssertEqual(srgbHex(afterBG, appearance: .darkAqua), PaletteResolver.preset(dark: .nordicFrost, classic: true).ground)
    }

    // MARK: - 4. AppKit ProseTextView Rebuilds Resolved Colors & Preserves Selection

    func testProseTextViewUpdatesAttributedColorsOnPaletteSwitchAndPreservesSelection() async throws {
        let blocks: [DispatchMarkdownBlock] = [
            .paragraph("Hello [AgentSwitch](https://example.com) world"),
        ]
        let (window, hosting) = host(
            ProseProbeView(blocks: blocks).frame(width: 300, height: 60),
            appearance: .darkAqua,
            size: NSSize(width: 300, height: 60)
        )
        defer { window.close() }
        await settle(hosting)

        let proseView = try XCTUnwrap(findSubview(ProseTextView.self, in: hosting))
        proseView.setSelectedRange(NSRange(location: 0, length: 5))
        let beforeLink = try XCTUnwrap(proseView.linkTextAttributes?[.foregroundColor] as? NSColor)
        let beforeInk = try XCTUnwrap(proseView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)

        PaletteStore.setDarkID(.warmEspresso)
        NotificationCenter.default.post(name: PaletteStore.changed, object: nil)
        await settle(hosting)

        let afterLink = try XCTUnwrap(proseView.linkTextAttributes?[.foregroundColor] as? NSColor)
        let afterInk = try XCTUnwrap(proseView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let espresso = PaletteResolver.preset(dark: .warmEspresso, classic: true)

        XCTAssertEqual(srgbHex(afterLink, appearance: .darkAqua), espresso.signal)
        XCTAssertEqual(srgbHex(afterInk, appearance: .darkAqua), espresso.ink)
        XCTAssertNotEqual(srgbHex(beforeInk, appearance: .darkAqua), srgbHex(afterInk, appearance: .darkAqua))
        XCTAssertNotEqual(srgbHex(beforeLink, appearance: .darkAqua), srgbHex(afterLink, appearance: .darkAqua))
        XCTAssertEqual(proseView.selectedRange(), NSRange(location: 0, length: 5))
    }

    // MARK: - 5. Unrelated UserDefaults Writes Do Not Churn Version

    func testUnrelatedUserDefaultsWriteDoesNotBumpPaletteVersion() {
        let key = "test.paletteLiveRefresh.unrelatedKey"
        defer { UserDefaults.standard.removeObject(forKey: key) }

        PaletteColorTokens.shared.syncIfNeeded()
        let before = PaletteColorTokens.shared.version
        UserDefaults.standard.set("hello", forKey: key)
        PaletteColorTokens.shared.syncIfNeeded()
        XCTAssertEqual(PaletteColorTokens.shared.version, before)
    }

    private func findSubview<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let found = findSubview(type, in: child) { return found }
        }
        return nil
    }
}

@MainActor
private final class StateRetentionTracker {
    var lastSeenToken: UUID?
}

/// Deliberately does NOT read `@Environment(\.paletteStamp)` so the test proves SwiftUI Observation
/// inside `Look.*` / `Color.*` alone refreshes deep descendant views while preserving `@State`.
private struct PaletteProbeRoot: View {
    let tracker: StateRetentionTracker

    var body: some View {
        PaletteProbeDescendant(tracker: tracker)
    }
}

private struct PaletteProbeDescendant: View {
    let tracker: StateRetentionTracker
    @State private var retainedToken = UUID()

    var body: some View {
        tracker.lastSeenToken = retainedToken
        return HStack(spacing: 0) {
            Rectangle().fill(Look.ground).frame(width: 80, height: 120)
            Rectangle().fill(Look.chrome).frame(width: 80, height: 120)
            Rectangle().fill(Color.signal).frame(width: 80, height: 120)
        }
    }
}

/// Mirrors `MarkdownBlocks`, reading `Look.ink` inside `View.body` as production views do.
private struct ProseProbeView: View {
    let blocks: [DispatchMarkdownBlock]

    var body: some View {
        ProseText(blocks: blocks, size: 13, color: Look.ink, lineSpacing: 4, blockSpacing: 8)
    }
}
