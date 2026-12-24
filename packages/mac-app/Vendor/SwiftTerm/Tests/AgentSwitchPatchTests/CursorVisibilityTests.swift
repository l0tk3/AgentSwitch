// AgentSwitch's patch "Cursor visibility deferred to the coalesced display frame" (PATCHES.md, #5358):
// `showCursor`/`hideCursor` must respect `?2026h/l` synchronized output and 60fps frame coalescing instead of
// synchronously attaching/detaching `caretView` mid-feed, and `updateCursorPosition()` must position `caretView`
// before adding it to the view hierarchy so it never flashes at a stale origin (such as bottom-left `(0, 0)`).
#if os(macOS)
import AppKit
import XCTest
@testable import SwiftTerm

private final class CaretObservingTerminalView: TerminalView {
    /// Captures `caretView.frame.origin` at the exact instant `addSubview(caretView)` runs.
    var caretAttachOrigins: [CGPoint] = []

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if let caret = caretView, subview === caret {
            caretAttachOrigins.append(subview.frame.origin)
        }
    }
}

final class CursorVisibilityTests: XCTestCase {
    private let esc = "\u{1b}"

    private func makeView() -> CaretObservingTerminalView {
        let view = CaretObservingTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        view.layoutSubtreeIfNeeded()
        // Start with cursor hidden and parked at bottom-left `(0, 0)` (the stale initial origin).
        view.feed(text: "\(esc)[?25l")
        view.updateDisplay()
        view.caretView.frame.origin = .zero
        view.caretAttachOrigins.removeAll()
        return view
    }

    func testShowAndHideInsideSynchronizedOutputNeverAttachCaret() {
        let view = makeView()
        XCTAssertNil(view.caretView.superview)

        // Agent redraw wrapped in ?2026h..?2026l transiently enables and disables cursor visibility.
        view.feed(text: "\(esc)[?2026h\(esc)[?25h\(esc)[2;8Hworking\(esc)[?25l")
        XCTAssertTrue(view.terminal.synchronizedOutputActive)
        XCTAssertFalse(view.pendingDisplay, "queued display must wait for ?2026l")
        XCTAssertNil(view.caretView.superview, "caretView must not attach synchronously during ?2026h")
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)

        view.feed(text: "\(esc)[?2026l")
        XCTAssertTrue(view.pendingDisplay)
        view.updateDisplay()
        XCTAssertNil(view.caretView.superview)
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)
    }

    func testShowCursorPositionsCaretBeforeAddingSubview() {
        let view = makeView()
        XCTAssertNil(view.caretView.superview)
        XCTAssertEqual(view.caretView.frame.origin, .zero)

        // Synchronized output moves cursor to row 1, col 6 (0-based y=0, x=5) and reveals it.
        view.feed(text: "\(esc)[?2026h\(esc)[1;6H\(esc)[?25h")
        XCTAssertNil(view.caretView.superview, "must stay detached until ?2026l and display tick")
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)

        view.feed(text: "\(esc)[?2026l")
        XCTAssertTrue(view.pendingDisplay)
        XCTAssertNil(view.caretView.superview, "must still wait for coalesced updateDisplay()")

        view.updateDisplay()
        let expectedOrigin = CGPoint(
            x: view.cellDimension.width * 5,
            y: view.frame.height - view.cellDimension.height
        )
        XCTAssertTrue(view.caretView.superview === view)
        XCTAssertEqual(view.caretAttachOrigins.count, 1)
        XCTAssertEqual(view.caretAttachOrigins[0].x, expectedOrigin.x, accuracy: 0.5)
        XCTAssertEqual(view.caretAttachOrigins[0].y, expectedOrigin.y, accuracy: 0.5)
        XCTAssertNotEqual(view.caretAttachOrigins[0], .zero, "must never attach at stale bottom-left (0, 0)")
    }

    func testTransientShowHideWithinSingleFeedCoalescesWithoutFlash() {
        let view = makeView()
        XCTAssertNil(view.caretView.superview)

        // Non-2026 burst flashes ?25h then ?25l before the 60fps display tick fires.
        view.feed(text: "\(esc)[?25hX\(esc)[?25l")
        XCTAssertTrue(view.pendingDisplay)
        XCTAssertNil(view.caretView.superview)
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)

        view.updateDisplay()
        XCTAssertNil(view.caretView.superview)
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)
    }

    func testStandaloneCursorToggleWithoutTextSchedulesDisplayAndUpdatesCaret() {
        let view = makeView()
        // Move cursor to row 1, col 1 and reveal via standalone ?25h (no cell updates).
        view.feed(text: "\(esc)[1;1H")
        view.updateDisplay()
        XCTAssertNil(view.caretView.superview)

        view.feed(text: "\(esc)[?25h")
        XCTAssertTrue(view.pendingDisplay, "standalone ?25h must schedule a display update")
        XCTAssertNil(view.caretView.superview)
        view.updateDisplay()
        XCTAssertTrue(view.caretView.superview === view)

        // Standalone ?25l with zero text output schedules display and removes caretView.
        view.feed(text: "\(esc)[?25l")
        XCTAssertTrue(view.pendingDisplay, "standalone ?25l must schedule a display update")
        view.updateDisplay()
        XCTAssertNil(view.caretView.superview)
    }
}
#endif
