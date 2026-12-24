import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// Classic rounded terminal pane card AppKit clipping & safe outer padding (#5230, #5358):
/// outer corners are masked on `ItemTerminalStage`'s `CALayer`, outer edges clear the 12pt rounded curve cleanly in
/// Classic mode (while Pixel & standalone windows keep 4pt), and dark terminals in Light mode omit bright `Look.ring`.
final class TerminalPaneCardTests: XCTestCase {
    func testSinglePaneMasksAllFourCornersInClassicAndNoneInPixel() {
        let area = CGSize(width: 900, height: 640)
        let rect = CGRect(origin: .zero, size: area)

        let classic = StageCornerClip.forPane(rect: rect, in: area, hasHeader: false, classic: true)
        XCTAssertEqual(classic, StageCornerClip(radius: Look.panelRadius, topLeft: true, topRight: true, bottomLeft: true, bottomRight: true))
        XCTAssertTrue(classic.any)

        let pixel = StageCornerClip.forPane(rect: rect, in: area, hasHeader: false, classic: false)
        XCTAssertEqual(pixel, .none)
        XCTAssertFalse(pixel.any)
    }

    func testSplitPanesWithHeaderMaskOnlyOuterBottomCorners() {
        let area = CGSize(width: 900, height: 640)

        // Left / right split: each pane has a PaneHeader at top, so only bottom-left and bottom-right touch card corners.
        let left = StageCornerClip.forPane(rect: CGRect(x: 0, y: 0, width: 449, height: 640), in: area, hasHeader: true, classic: true)
        XCTAssertEqual(left, StageCornerClip(radius: Look.panelRadius, topLeft: false, topRight: false, bottomLeft: true, bottomRight: false))

        let right = StageCornerClip.forPane(rect: CGRect(x: 451, y: 0, width: 449, height: 640), in: area, hasHeader: true, classic: true)
        XCTAssertEqual(right, StageCornerClip(radius: Look.panelRadius, topLeft: false, topRight: false, bottomLeft: false, bottomRight: true))

        // Top / bottom split: top pane touches no stage corner (header is at top), bottom pane touches both bottom corners.
        let top = StageCornerClip.forPane(rect: CGRect(x: 0, y: 0, width: 900, height: 319), in: area, hasHeader: true, classic: true)
        XCTAssertFalse(top.any)

        let bottom = StageCornerClip.forPane(rect: CGRect(x: 0, y: 321, width: 900, height: 319), in: area, hasHeader: true, classic: true)
        XCTAssertEqual(bottom, StageCornerClip(radius: Look.panelRadius, topLeft: false, topRight: false, bottomLeft: true, bottomRight: true))
    }

    func testStageInsetsClearClassicOuterCornersAndKeepPixelCompact() {
        let area = CGSize(width: 900, height: 640)
        let full = CGRect(origin: .zero, size: area)

        // Classic single pane: top/bottom/right expand to 12pt (Look.panelRadius), left stays 16pt.
        let classicSingle = StageCornerClip.stageInsets(rect: full, in: area, hasHeader: false, compact: false, classic: true)
        XCTAssertEqual([classicSingle.top, classicSingle.left, classicSingle.bottom, classicSingle.right], [12, 16, 12, 12])

        // Pixel single & split panes stay compact at 4pt top/bottom/right.
        let pixelSingle = StageCornerClip.stageInsets(rect: full, in: area, hasHeader: false, compact: false, classic: false)
        XCTAssertEqual([pixelSingle.top, pixelSingle.left, pixelSingle.bottom, pixelSingle.right], [4, 16, 4, 4])
        let pixelSplit = StageCornerClip.stageInsets(rect: CGRect(x: 0, y: 0, width: 449, height: 640), in: area, hasHeader: true, compact: true, classic: false)
        XCTAssertEqual([pixelSplit.top, pixelSplit.left, pixelSplit.bottom, pixelSplit.right], [4, 10, 4, 4])

        // Classic left / right split (with PaneHeader at top): outer left/right/bottom clear 12pt; inner edges stay compact.
        let classicLeft = StageCornerClip.stageInsets(rect: CGRect(x: 0, y: 0, width: 449, height: 640), in: area, hasHeader: true, compact: true, classic: true)
        XCTAssertEqual([classicLeft.top, classicLeft.left, classicLeft.bottom, classicLeft.right], [4, 12, 12, 4])
        let classicRight = StageCornerClip.stageInsets(rect: CGRect(x: 451, y: 0, width: 449, height: 640), in: area, hasHeader: true, compact: true, classic: true)
        XCTAssertEqual([classicRight.top, classicRight.left, classicRight.bottom, classicRight.right], [4, 10, 12, 12])

        // Classic top / bottom split: both panes align on outer left & right (12pt), only bottom clears bottom 12pt.
        let classicTop = StageCornerClip.stageInsets(rect: CGRect(x: 0, y: 0, width: 900, height: 319), in: area, hasHeader: true, compact: true, classic: true)
        XCTAssertEqual([classicTop.top, classicTop.left, classicTop.bottom, classicTop.right], [4, 12, 4, 12])
        let classicBottom = StageCornerClip.stageInsets(rect: CGRect(x: 0, y: 321, width: 900, height: 319), in: area, hasHeader: true, compact: true, classic: true)
        XCTAssertEqual([classicBottom.top, classicBottom.left, classicBottom.bottom, classicBottom.right], [4, 12, 12, 12])
    }

    @MainActor
    func testItemTerminalStageAppliesAndClearsLayerCornerMaskAndEdgeInsets() {
        let controller = TerminalScreenController(client: { .init(port: 1) })
        defer { controller.stop() }
        let stage = ItemTerminalStage(screen: controller)
        stage.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        stage.layoutSubtreeIfNeeded()

        // Standalone window default keeps compact 4pt top/bottom/right, 16pt left.
        XCTAssertEqual([stage.edgeInsets.top, stage.edgeInsets.left, stage.edgeInsets.bottom, stage.edgeInsets.right], [4, 16, 4, 4])
        XCTAssertEqual(controller.view.frame, CGRect(x: 16, y: 4, width: 780, height: 492))
        XCTAssertTrue(stage.wantsLayer)
        XCTAssertEqual(stage.layer?.masksToBounds, true)
        XCTAssertEqual(stage.layer?.cornerRadius, 0)

        // Classic outer insets + corner mask.
        stage.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 12)
        stage.cornerClip = StageCornerClip(radius: Look.panelRadius, topLeft: true, topRight: true, bottomLeft: true, bottomRight: true)
        stage.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.view.frame, CGRect(x: 16, y: 12, width: 772, height: 476))
        XCTAssertEqual(stage.layer?.masksToBounds, true)
        XCTAssertEqual(stage.layer?.cornerRadius, Look.panelRadius)
        XCTAssertEqual(stage.layer?.cornerCurve, .continuous)
        XCTAssertEqual(stage.layer?.maskedCorners, [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner])

        stage.cornerClip = .none
        XCTAssertEqual(stage.layer?.cornerRadius, 0)
        XCTAssertEqual(stage.layer?.maskedCorners, [])
    }

    @MainActor
    func testClassicTerminalPaneCardRendersCrispCornersInLightAndDark() throws {
        let shotsDir = ProcessInfo.processInfo.environment["AGENTSWITCH_TERMINAL_CORNER_SHOTS"]
        let savedAppearance = UserDefaults.standard.object(forKey: InterfaceLook.key)
        let savedProbing = MainWindowController.probing
        MainWindowController.probing = true
        defer {
            MainWindowController.probing = savedProbing
            if let savedAppearance { UserDefaults.standard.set(savedAppearance, forKey: InterfaceLook.key) }
            else { UserDefaults.standard.removeObject(forKey: InterfaceLook.key) }
        }
        UserDefaults.standard.set(InterfaceLook.classic.rawValue, forKey: InterfaceLook.key)

        for (dark, lightCard, label) in [(false, false, "classic-light-dark-terminal"),
                                         (true, false, "classic-dark-dark-terminal"),
                                         (false, true, "classic-light-simple-card")] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let controller = TerminalScreenController(client: { .init(port: 1) })
            defer { controller.stop() }
            let stage = ItemTerminalStage(screen: controller)
            let area = CGSize(width: 500, height: 300)
            let rect = CGRect(origin: .zero, size: area)
            stage.edgeInsets = StageCornerClip.stageInsets(rect: rect, in: area, hasHeader: false, compact: false, classic: true)
            stage.cornerClip = StageCornerClip.forPane(rect: rect, in: area, hasHeader: false, classic: true)
            controller.view.nativeBackgroundColor = .black
            controller.view.nativeForegroundColor = NSColor(calibratedRed: 0.62, green: 0.72, blue: 1.0, alpha: 1.0)

            let scene = HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Terminals").font(.system(size: 12, weight: .semibold)).foregroundStyle(Look.ink2)
                    Text("Dispatch").font(.system(size: 13, weight: .medium)).foregroundStyle(Look.ink)
                    Spacer()
                }
                .padding(12)
                .frame(width: 140)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                .sideCard(trailing: Look.panelGap)

                Group {
                    if lightCard {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Simple Record").font(.system(size: 13, weight: .semibold)).foregroundStyle(Look.ink)
                            Text("Light card keeps crisp Look.ring matching the sidebar.").font(.system(size: 12)).foregroundStyle(Look.ink2)
                            Spacer()
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        StageHostPreview(stage: stage)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .modifier(TerminalPaneCard(leading: 0, ground: lightCard ? Look.ground : .black, light: lightCard))
            }
            .padding(.top, 14)
            .padding(.leading, 8)
            .frame(width: 660, height: 320)
            .background(Look.ground)
            .environment(\.interfaceLook, .classic)
            .environment(\.colorScheme, dark ? .dark : .light)

            let host = NSHostingView(rootView: scene)
            host.appearance = appearance
            host.frame = NSRect(origin: .zero, size: NSSize(width: 660, height: 320))
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            if !lightCard {
                controller.view.isHidden = false
                let cols = max(20, controller.view.getTerminal().cols)
                let rows = max(8, controller.view.getTerminal().rows)
                let header = [
                    "The user wrote this in AgentSwitch's Chat Room:",
                    "You have read everything else in the room.",
                    "",
                    "> [Room 调度台 · #10]",
                    "  Antigravity · Gemini 4 Neon High",
                    "",
                    "  Thought for 9.4s (12pt outer corner inset)",
                ]
                var grid = header
                while grid.count < rows { grid.append("") }
                let filled = grid.prefix(rows).enumerated().map { idx, line in
                    let pad = max(0, cols - line.count - (line.contains("调度台") ? 3 : 0))
                    let row = line + String(repeating: " ", count: pad)
                    return "\u{1b}[\(idx + 1);1H" + row
                }.joined()
                controller.view.feed(text: "\u{1b}[?25l\u{1b}[48;2;1;1;1;38;2;158;184;255m" + filled)
                RunLoop.main.run(until: Date().addingTimeInterval(0.06))
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertGreaterThan(host.bounds.width, 0)

            if let shotsDir {
                let dir = URL(fileURLWithPath: shotsDir)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                try data.write(to: dir.appendingPathComponent("corner-\(label).png"))
            }
            window.close()
        }
    }
}

private struct StageHostPreview: NSViewRepresentable {
    let stage: ItemTerminalStage
    func makeNSView(context: Context) -> ItemTerminalStage { stage }
    func updateNSView(_ nsView: ItemTerminalStage, context: Context) {}
}
