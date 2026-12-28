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

    private func hostInWindow(_ view: NSView) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 180, width: view.frame.width, height: view.frame.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func expectedOrigin(in view: TerminalView, row1Based row: Int, col1Based col: Int) -> CGPoint {
        CGPoint(
            x: view.cellDimension.width * CGFloat(col - 1),
            y: view.frame.height - view.cellDimension.height * CGFloat(row)
        )
    }

    func testHiddenCursorUpdatesCaretFrameAndIMEPopupPositionWithoutFlashing() {
        let view = makeView()
        let window = hostInWindow(view)
        defer { window.close() }

        // TUI (e.g. Claude Code) hides hardware cursor (?25l) and parks logical cursor at its lower input row.
        view.feed(text: "\(esc)[?25l\(esc)[10;12H")
        view.updateDisplay()

        let expected = expectedOrigin(in: view, row1Based: 10, col1Based: 12)
        XCTAssertNil(view.caretView.superview, "hidden cursor must stay detached")
        XCTAssertTrue(view.caretAttachOrigins.isEmpty, "hidden cursor must never flash via addSubview")
        XCTAssertEqual(view.caretView.frame.origin.x, expected.x, accuracy: 0.5)
        XCTAssertEqual(view.caretView.frame.origin.y, expected.y, accuracy: 0.5)

        let expectedScreen = window.convertToScreen(view.convert(CGRect(origin: expected, size: view.cellDimension), to: nil))
        let preCompositionRect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        XCTAssertEqual(preCompositionRect.origin.x, expectedScreen.origin.x, accuracy: 0.5)
        XCTAssertEqual(preCompositionRect.origin.y, expectedScreen.origin.y, accuracy: 0.5)

        // Composing marked text anchors both the inline overlay and IME candidate rect at row 10, col 12.
        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let overlay = view.subviews.first { $0 is MarkedTextView }
        XCTAssertNotNil(overlay)
        XCTAssertEqual(overlay?.frame.origin.x ?? -1, expected.x, accuracy: 0.5)
        XCTAssertEqual(overlay?.frame.origin.y ?? -1, expected.y, accuracy: 0.5)
        XCTAssertNil(view.caretView.superview, "hidden cursor must stay detached during composition")

        let rectAt0 = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let rectAt5 = view.firstRect(forCharacterRange: NSRange(location: 5, length: 0), actualRange: nil)
        XCTAssertEqual(rectAt0.origin.x, expectedScreen.origin.x, accuracy: 0.5)
        XCTAssertEqual(rectAt0.origin.y, expectedScreen.origin.y, accuracy: 0.5)
        XCTAssertEqual(rectAt5.origin.x, expectedScreen.origin.x + view.cellDimension.width * 5, accuracy: 0.5)
        XCTAssertEqual(rectAt5.origin.y, expectedScreen.origin.y, accuracy: 0.5)

        // Clearing marked text keeps hidden cursor detached (no flash).
        view.unmarkText()
        XCTAssertNil(view.caretView.superview)
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)
    }

    func testHiddenCursorIMEPopupUsesLiveCellBeforePendingDisplayFlushes() {
        let view = makeView()
        let window = hostInWindow(view)
        defer { window.close() }

        // Park caretView at top-left while hidden, then move logical cursor WITHOUT calling updateDisplay().
        let topLeft = expectedOrigin(in: view, row1Based: 1, col1Based: 1)
        view.caretView.frame.origin = topLeft
        view.feed(text: "\(esc)[?25l\(esc)[12;8H")

        let expected = expectedOrigin(in: view, row1Based: 12, col1Based: 8)
        let expectedScreen = window.convertToScreen(view.convert(CGRect(origin: expected, size: view.cellDimension), to: nil))

        // Even before the coalesced 60fps display frame runs, firstRect and setMarkedText use live cursorCellFrame().
        let liveRect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        XCTAssertEqual(liveRect.origin.x, expectedScreen.origin.x, accuracy: 0.5)
        XCTAssertEqual(liveRect.origin.y, expectedScreen.origin.y, accuracy: 0.5)

        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        let overlay = view.subviews.first { $0 is MarkedTextView }
        XCTAssertNotNil(overlay)
        XCTAssertEqual(overlay?.frame.origin.x ?? -1, expected.x, accuracy: 0.5)
        XCTAssertEqual(overlay?.frame.origin.y ?? -1, expected.y, accuracy: 0.5)
        XCTAssertNil(view.caretView.superview)
        XCTAssertTrue(view.caretAttachOrigins.isEmpty)
    }

    func testScrolledOutOfViewportCursorReturnsNilCellAndClampsFirstRectInsideWindow() {
        let view = makeView()
        let window = hostInWindow(view)
        defer { window.close() }

        // Push enough lines into scrollback so scrolling to top moves the cursor row below the viewport (`yDisp`).
        let lines = (1...80).map { "line \($0)\r\n" }.joined()
        view.feed(text: "\(esc)[?25l\(lines)")
        view.scroll(toPosition: 0)
        view.updateDisplay()

        XCTAssertLessThan(view.terminal.displayBuffer.yDisp, view.terminal.displayBuffer.yBase)
        XCTAssertNil(view.cursorCellFrame(), "scrolled-out cursor must not produce an out-of-viewport cell frame")
        XCTAssertNil(view.caretView.superview)

        // Even with a stale out-of-bounds caretView.frame, firstRect stays clamped inside the window bounds.
        view.caretView.frame.origin = CGPoint(x: -50, y: view.frame.height + 200)
        let rect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        XCTAssertGreaterThanOrEqual(rect.minX, window.frame.minX - 0.5)
        XCTAssertLessThanOrEqual(rect.maxX, window.frame.maxX + 0.5)
        XCTAssertGreaterThanOrEqual(rect.minY, window.frame.minY - 0.5)
        XCTAssertLessThanOrEqual(rect.maxY, window.frame.maxY + 0.5)
    }
}
#endif
