import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

@MainActor
final class RoomAvatarSheetTests: XCTestCase {
    private func host(_ view: some View, look: InterfaceLook) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let root = view
            .environment(\.interfaceLook, look)
            .frame(width: 660, height: 560)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(x: 0, y: 0, width: 660, height: 560)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func firstSegmentedControl(in view: NSView) -> NSSegmentedControl? {
        if let control = view as? NSSegmentedControl { return control }
        for sub in view.subviews {
            if let found = firstSegmentedControl(in: sub) { return found }
        }
        return nil
    }

    func testDefaultTabMatchesCurrentInterfaceLook() {
        XCTAssertTrue(RoomAvatarSheet.defaultClassicTab(for: .classic))
        XCTAssertFalse(RoomAvatarSheet.defaultClassicTab(for: .pixel))
    }

    func testRoomAvatarSheetInitializesTabFromInitialLookWithoutFlash() throws {
        let model = RoomsModel()

        // Classic initialLook opens directly on segment 1 (Classic) on the very first layout pass.
        let (classicWin, classicHost) = host(RoomAvatarSheet(model: model, initialLook: .classic), look: .classic)
        defer { classicWin.close() }
        let classicPicker = try XCTUnwrap(firstSegmentedControl(in: classicHost))
        XCTAssertEqual(classicPicker.selectedSegment, 1, "Classic look must select Classic tab on first render")

        // Pixel initialLook opens directly on segment 0 (Pixel) on the very first layout pass.
        let (pixelStateWin, pixelStateHost) = host(RoomAvatarSheet(model: model, initialLook: .pixel), look: .classic)
        defer { pixelStateWin.close() }
        let pixelPicker = try XCTUnwrap(firstSegmentedControl(in: pixelStateHost))
        XCTAssertEqual(pixelPicker.selectedSegment, 0, "Pixel look must select Pixel tab on first render")

        // Hosting in Pixel look renders PixelSegmentedSwitch (no AppKit NSSegmentedControl) without crashing.
        let (pixelWin, pixelHost) = host(RoomAvatarSheet(model: model, initialLook: .pixel), look: .pixel)
        defer { pixelWin.close() }
        XCTAssertNil(firstSegmentedControl(in: pixelHost))
        XCTAssertGreaterThan(pixelHost.bounds.width, 600)
    }

    func testDefaultInitFallsBackToCurrentInterfaceLook() throws {
        let saved = UserDefaults.standard.string(forKey: InterfaceLook.key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
            InterfaceLook.forgetCache()
        }

        let model = RoomsModel()

        UserDefaults.standard.set(InterfaceLook.classic.rawValue, forKey: InterfaceLook.key)
        InterfaceLook.forgetCache()
        let (w1, h1) = host(RoomAvatarSheet(model: model), look: .classic)
        defer { w1.close() }
        XCTAssertEqual(try XCTUnwrap(firstSegmentedControl(in: h1)).selectedSegment, 1)

        UserDefaults.standard.set(InterfaceLook.pixel.rawValue, forKey: InterfaceLook.key)
        InterfaceLook.forgetCache()
        let (w2, h2) = host(RoomAvatarSheet(model: model), look: .classic)
        defer { w2.close() }
        XCTAssertEqual(try XCTUnwrap(firstSegmentedControl(in: h2)).selectedSegment, 0)
    }
}
