import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// Regression tests for `#5249`: horizontal Markdown tables and code blocks pass vertical scroll-wheel events to the
/// enclosing vertical list while preserving horizontal scrolling.
@MainActor
final class HorizontalScrollPassthroughTests: XCTestCase {
    func testWheelRouterRoutesMouseWheelAndTrackpadGestures() {
        var router = HorizontalWheelRouter()

        // Discrete vertical mouse wheel -> vertical passthrough even when table overflows horizontally
        XCTAssertEqual(
            router.route(deltaX: 0, deltaY: -3, precise: false, phase: [], momentumPhase: [], canScrollHorizontally: true),
            .vertical
        )
        // Discrete horizontal / Shift+wheel -> horizontal scroll
        XCTAssertEqual(
            router.route(deltaX: -3, deltaY: 0, precise: false, phase: [], momentumPhase: [], canScrollHorizontally: true),
            .horizontal
        )
        // Non-overflowing table -> never traps horizontal or vertical wheel
        XCTAssertEqual(
            router.route(deltaX: -12, deltaY: 0, precise: false, phase: [], momentumPhase: [], canScrollHorizontally: false),
            .vertical
        )

        // Trackpad vertical drag locks vertical across slight horizontal wobble and momentum
        XCTAssertEqual(
            router.route(deltaX: 1, deltaY: -14, precise: true, phase: .began, momentumPhase: [], canScrollHorizontally: true),
            .vertical
        )
        XCTAssertEqual(
            router.route(deltaX: 5, deltaY: -2, precise: true, phase: .changed, momentumPhase: [], canScrollHorizontally: true),
            .vertical
        )
        XCTAssertEqual(
            router.route(deltaX: 0, deltaY: 0, precise: true, phase: .ended, momentumPhase: [], canScrollHorizontally: true),
            .vertical
        )
        XCTAssertEqual(
            router.route(deltaX: 3, deltaY: -1, precise: true, phase: [], momentumPhase: .changed, canScrollHorizontally: true),
            .vertical
        )
        XCTAssertEqual(
            router.route(deltaX: 0, deltaY: 0, precise: true, phase: [], momentumPhase: .ended, canScrollHorizontally: true),
            .vertical
        )

        // Trackpad horizontal drag locks horizontal across slight vertical wobble and momentum
        XCTAssertEqual(
            router.route(deltaX: -15, deltaY: 2, precise: true, phase: .began, momentumPhase: [], canScrollHorizontally: true),
            .horizontal
        )
        XCTAssertEqual(
            router.route(deltaX: -2, deltaY: 6, precise: true, phase: .changed, momentumPhase: [], canScrollHorizontally: true),
            .horizontal
        )
        XCTAssertEqual(
            router.route(deltaX: 0, deltaY: 0, precise: true, phase: .ended, momentumPhase: [], canScrollHorizontally: true),
            .horizontal
        )
        XCTAssertEqual(
            router.route(deltaX: -1, deltaY: 4, precise: true, phase: [], momentumPhase: .changed, canScrollHorizontally: true),
            .horizontal
        )
        XCTAssertEqual(
            router.route(deltaX: 0, deltaY: 0, precise: true, phase: [], momentumPhase: .ended, canScrollHorizontally: true),
            .horizontal
        )

        // Vertical gesture started outside a table remains locked vertical once cursor enters the table
        router.observeOutside(deltaX: 0, deltaY: -10, precise: true, phase: .began, momentumPhase: [])
        XCTAssertEqual(
            router.route(deltaX: 4, deltaY: -1, precise: true, phase: .changed, momentumPhase: [], canScrollHorizontally: true),
            .vertical
        )
    }

    func testHostedMarkdownTableRegistersAndForwardsVerticalWheelToOuterScrollView() async throws {
        let wideTable = """
        | Column One Long Header | Column Two Long Header | Column Three Long Header | Column Four Long Header | Column Five Long Header |
        | --- | --- | --- | --- | --- |
        | value-alpha-1234567890 | value-beta-1234567890 | value-gamma-1234567890 | value-delta-1234567890 | value-epsilon-1234567890 |
        | row2-alpha-1234567890 | row2-beta-1234567890 | row2-gamma-1234567890 | row2-delta-1234567890 | row2-epsilon-1234567890 |
        """
        let filler = Array(repeating: "Paragraph line to make the outer vertical container scrollable.", count: 30).joined(separator: "\n\n")
        let view = ScrollView(.vertical) {
            MarkdownBlocks(text: wideTable + "\n\n" + filler, size: 13)
                .padding(16)
        }
        .frame(width: 420, height: 320)

        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 320)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        defer { window.close() }

        // Give SwiftUI a beat to lay out and mount the anchor inside the table's ScrollView(.horizontal)
        var innerScroll: NSScrollView?
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            let all = Self.allScrollViews(in: host)
            if let registered = all.first(where: { HorizontalScrollBridge.shared.contains($0) }) {
                innerScroll = registered
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let inner = try XCTUnwrap(innerScroll, "table's horizontal NSScrollView should register with HorizontalScrollBridge")
        let outer = try XCTUnwrap(HorizontalScrollBridge.enclosingScrollView(of: inner.superview), "table must have an enclosing vertical NSScrollView")
        XCTAssertNotEqual(inner, outer)
        XCTAssertTrue(HorizontalScrollBridge.canScrollHorizontally(inner), "wide table should overflow horizontally")

        let centerInWindow = inner.convert(NSPoint(x: inner.bounds.midX, y: inner.bounds.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: centerInWindow)

        // Vertical discrete mouse wheel over the wide table must be forwarded to outer scroll view (returns true)
        let verticalEvent = try XCTUnwrap(Self.scrollEvent(window: window, screenPoint: screenPoint, wheelY: -5, wheelX: 0))
        XCTAssertTrue(HorizontalScrollBridge.shared.forwardIfVertical(verticalEvent, in: window, locationOverride: centerInWindow))

        // Horizontal wheel over the wide table must NOT be swallowed (returns false) so inner horizontal ScrollView handles it
        let horizontalEvent = try XCTUnwrap(Self.scrollEvent(window: window, screenPoint: screenPoint, wheelY: 0, wheelX: -5))
        XCTAssertFalse(HorizontalScrollBridge.shared.forwardIfVertical(horizontalEvent, in: window, locationOverride: centerInWindow))
    }

    func testOuterAppKitScrollViewReceivesForwardedVerticalWheelAndNotHorizontalWheel() async throws {
        final class SpyScrollView: NSScrollView {
            var received: [(dx: CGFloat, dy: CGFloat)] = []
            override func scrollWheel(with event: NSEvent) {
                received.append((event.scrollingDeltaX, event.scrollingDeltaY))
                super.scrollWheel(with: event)
            }
        }

        let wideCode = "```swift\n" + String(repeating: "let veryLongHorizontalCodeLine = 1234567890; ", count: 8) + "\n```"
        let filler = Array(repeating: "Line below code block so outer scroll view is taller than viewport.", count: 14).joined(separator: "\n\n")
        let host = NSHostingView(rootView: MarkdownBlocks(text: wideCode + "\n\n" + filler, size: 13).padding(12).frame(width: 360, alignment: .leading))
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 600)

        let outer = SpyScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 220))
        outer.hasVerticalScroller = true
        outer.documentView = host

        let window = NSWindow(contentRect: outer.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = outer
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        defer { window.close() }

        var innerScroll: NSScrollView?
        for _ in 0..<40 {
            outer.layoutSubtreeIfNeeded()
            let all = Self.allScrollViews(in: host)
            if let registered = all.first(where: { HorizontalScrollBridge.shared.contains($0) }) {
                innerScroll = registered
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let inner = try XCTUnwrap(innerScroll, "wide CodeBlockView horizontal NSScrollView should register")
        inner.scrollToVisible(inner.bounds)
        outer.layoutSubtreeIfNeeded()
        XCTAssertTrue(HorizontalScrollBridge.canScrollHorizontally(inner))
        XCTAssertTrue(HorizontalScrollBridge.enclosingScrollView(of: inner.superview) === outer)

        let centerInWindow = inner.convert(NSPoint(x: inner.bounds.midX, y: inner.bounds.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: centerInWindow)

        let verticalEvent = try XCTUnwrap(Self.scrollEvent(window: window, screenPoint: screenPoint, wheelY: -4, wheelX: 0))
        XCTAssertTrue(HorizontalScrollBridge.shared.forwardIfVertical(verticalEvent, in: window, locationOverride: centerInWindow))
        XCTAssertEqual(outer.received.count, 1, "outer AppKit NSScrollView (like RoomTable) must receive forwarded vertical wheel")
        if let first = outer.received.first {
            XCTAssertNotEqual(first.dy, 0)
        }

        let horizontalEvent = try XCTUnwrap(Self.scrollEvent(window: window, screenPoint: screenPoint, wheelY: 0, wheelX: -4))
        XCTAssertFalse(HorizontalScrollBridge.shared.forwardIfVertical(horizontalEvent, in: window, locationOverride: centerInWindow))
        XCTAssertEqual(outer.received.count, 1, "horizontal wheel must stay with inner CodeBlockView scroll view")
    }

    private static func allScrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { allScrollViews(in: $0) }
    }

    private static func scrollEvent(window: NSWindow, screenPoint: NSPoint, wheelY: Int32, wheelX: Int32) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: wheelY, wheel2: wheelX, wheel3: 0) else {
            return nil
        }
        // Convert AppKit bottom-left screen coordinates to CGEvent top-left display coordinates.
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
        cg.location = CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)
        cg.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(ProcessInfo.processInfo.processIdentifier))
        guard let event = NSEvent(cgEvent: cg) else { return nil }
        // Attach the test window's locationInWindow by creating via CGEvent only when window matches, else return directly.
        if event.window === window { return event }
        // CGEvent without live window server hit-testing may have window == nil in headless tests; re-target via location if needed.
        return event
    }
}
