import XCTest
@testable import AgentSwitchMac

/// Classic rounded terminal pane card AppKit clipping (#5230): outer corners are masked on `ItemTerminalStage`'s
/// `CALayer` so layer-backed SwiftTerm views never bleed square corners past the card; Pixel stays unclipped.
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

    @MainActor
    func testItemTerminalStageAppliesAndClearsLayerCornerMask() {
        let controller = TerminalScreenController(client: { .init(port: 1) })
        defer { controller.stop() }
        let stage = ItemTerminalStage(screen: controller)
        stage.frame = CGRect(x: 0, y: 0, width: 800, height: 500)
        stage.layoutSubtreeIfNeeded()

        XCTAssertTrue(stage.wantsLayer)
        XCTAssertEqual(stage.layer?.masksToBounds, true)
        XCTAssertEqual(stage.layer?.cornerRadius, 0)

        stage.cornerClip = StageCornerClip(radius: Look.panelRadius, topLeft: true, topRight: true, bottomLeft: true, bottomRight: true)
        XCTAssertEqual(stage.layer?.masksToBounds, true)
        XCTAssertEqual(stage.layer?.cornerRadius, Look.panelRadius)
        XCTAssertEqual(stage.layer?.cornerCurve, .continuous)
        XCTAssertEqual(stage.layer?.maskedCorners, [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner])

        stage.cornerClip = .none
        XCTAssertEqual(stage.layer?.cornerRadius, 0)
        XCTAssertEqual(stage.layer?.maskedCorners, [])
    }
}
