import AgentSwitchMacCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentSwitchMac

/// Regression tests for `#5410`: WeChat-style right-click inside Chat Room message bubbles.
/// Default right-click over message text (paragraphs and tables) shows the message action menu, falling through
/// to macOS's system text menu only when the user has selected text and right-clicks inside the selection.
@MainActor
final class RoomMessageContextTests: XCTestCase {
    // MARK: - Pure decision logic

    func testContextClickClassification() {
        XCTAssertTrue(RoomMessageContextDecision.isContextClick(type: .rightMouseDown, modifiers: []))
        XCTAssertTrue(RoomMessageContextDecision.isContextClick(type: .leftMouseDown, modifiers: [.control]))
        XCTAssertFalse(RoomMessageContextDecision.isContextClick(type: .leftMouseDown, modifiers: []))
        XCTAssertFalse(RoomMessageContextDecision.isContextClick(type: .leftMouseDown, modifiers: [.command]))
        XCTAssertFalse(RoomMessageContextDecision.isContextClick(type: .leftMouseDown, modifiers: [.control, .command]))
        XCTAssertFalse(RoomMessageContextDecision.isContextClick(type: .leftMouseDown, modifiers: [.control, .option]))
        XCTAssertFalse(RoomMessageContextDecision.isContextClick(type: .rightMouseUp, modifiers: []))
    }

    func testDecisionLogicCoversAllWeChatCases() {
        let singleSelection = [CGRect(x: 40, y: 0, width: 50, height: 16)]
        let multilineSelection = [
            CGRect(x: 80, y: 0, width: 40, height: 16),
            CGRect(x: 0, y: 16, width: 35, height: 16),
        ]

        // 1. No selection -> message menu
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: [],
                clickPointInText: CGPoint(x: 20, y: 8)
            ),
            .messageMenu
        )

        // 2. Active selection, click inside selection -> system text menu
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: singleSelection,
                clickPointInText: CGPoint(x: 60, y: 8)
            ),
            .textMenu
        )

        // 3. Active selection, click outside selection -> message menu
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: singleSelection,
                clickPointInText: CGPoint(x: 10, y: 8)
            ),
            .messageMenu
        )

        // 4. Multi-line selection: selected regions -> textMenu, unselected gaps -> messageMenu
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: multilineSelection,
                clickPointInText: CGPoint(x: 15, y: 24)
            ),
            .textMenu
        )
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: multilineSelection,
                clickPointInText: CGPoint(x: 20, y: 8)
            ),
            .messageMenu
        )
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: multilineSelection,
                clickPointInText: CGPoint(x: 80, y: 24)
            ),
            .messageMenu
        )

        // 5. Attachment card / non-text view -> passthrough
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: false,
                pointInRegisteredText: false,
                selectionRects: [],
                clickPointInText: .zero
            ),
            .passthrough
        )

        // 6. Multi-select mode (inactive message row) -> passthrough
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: true,
                isActiveMessageRow: false,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: [],
                clickPointInText: CGPoint(x: 10, y: 8)
            ),
            .passthrough
        )

        // 7. Non-context click (normal left click / drag / link click) -> passthrough
        XCTAssertEqual(
            RoomMessageContextDecision.decide(
                isContextEvent: false,
                isActiveMessageRow: true,
                isSelectableReadOnlyText: true,
                pointInRegisteredText: true,
                selectionRects: [],
                clickPointInText: CGPoint(x: 10, y: 8)
            ),
            .passthrough
        )
    }

    func testNSTextViewSelectionRectsExtraction() {
        let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        tv.isEditable = false
        tv.isSelectable = true
        tv.string = "Hello world first line\nSecond line gamma"
        XCTAssertTrue(RoomMessageContextBridge.isSelectableReadOnlyText(tv))
        XCTAssertTrue(RoomMessageContextBridge.selectionRects(in: tv).isEmpty)

        let ns = tv.string as NSString
        tv.setSelectedRange(ns.range(of: "line\nSecond"))
        let rects = RoomMessageContextBridge.selectionRects(in: tv)
        XCTAssertGreaterThanOrEqual(rects.count, 2, "multi-line NSTextView selection should return per-line rects")

        tv.isEditable = true
        XCTAssertFalse(RoomMessageContextBridge.isSelectableReadOnlyText(tv), "editable inputs must never be intercepted")
    }

    // MARK: - Hosted AppKit + SwiftUI integration tests

    private func makeRoom(text: String, files: [String] = [], deleted: Bool = false) throws -> (Room, RoomRow) {
        let encodedText = String(data: try JSONEncoder().encode(text), encoding: .utf8)!
        let encodedFiles = String(data: try JSONEncoder().encode(files), encoding: .utf8)!
        let deletedField = deleted ? ",\"deleted\":true" : ""
        let json = """
        {"room":{"id":"r1","name":"dev","topic":"","paused":false,"lastSeq":1,"readSeq":1},
         "seats":[
           {"handle":"you","kind":"user","terminal":null,"face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":null,"card":null},
           {"handle":"daemon","kind":"session","terminal":"t1","face":null,"joinedAt":0,"addedBy":"you","canAdd":true,"byAgent":false,"left":null,"state":"idle","card":null}
         ],
         "messages":[
           {"seq":1,"from":"daemon","to":["you"],"text":\(encodedText),"at":1700000000000,"files":\(encodedFiles)\(deletedField)}
         ],
         "receipts":{},"reads":{},"tasks":[],"claims":[]}
        """
        let room = try JSONDecoder().decode(Room.self, from: Data(json.utf8))
        let row = RoomRow(message: room.messages[0], continues: false, day: nil, forYou: false)
        return (room, row)
    }

    private func hostWindow<V: View>(_ root: V, size: NSSize = NSSize(width: 560, height: 320)) -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let sized = root.frame(width: size.width, height: size.height, alignment: .topLeading)
        let host = NSHostingView(rootView: sized)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: 40, y: 40))
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func settle(_ host: NSView, expectAnchor: Bool = true, expectText: Bool = true) async throws {
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            let hasAnchor = !findAnchors(in: host).isEmpty
            let hasText = !findSelectableTextViews(in: host).isEmpty
            if (!expectAnchor || hasAnchor) && (!expectText || hasText) {
                try await Task.sleep(for: .milliseconds(40))
                host.layoutSubtreeIfNeeded()
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        host.layoutSubtreeIfNeeded()
    }

    private func findSelectableTextViews(in view: NSView) -> [NSView] {
        (RoomMessageContextBridge.isSelectableReadOnlyText(view) ? [view] : [])
            + view.subviews.flatMap { findSelectableTextViews(in: $0) }
    }

    private func selectableTextString(_ view: NSView) -> String {
        if let tv = view as? NSTextView { return tv.string }
        if let tf = view as? NSTextField {
            let s = tf.stringValue
            return s.isEmpty ? tf.attributedStringValue.string : s
        }
        if let s = view.accessibilityValue() as? String { return s }
        return ""
    }

    /// Selects `substring` inside either an `NSTextField` (macOS 14/15) or `AppKitTextInteractionView` (macOS 26/27).
    private func select(substring: String, in view: NSView, window: NSWindow) throws {
        let full = selectableTextString(view) as NSString
        let range = full.range(of: substring)
        XCTAssertNotEqual(range.location, NSNotFound, "could not find \"\(substring)\" in \"\(full)\"")
        if let tf = view as? NSTextField {
            tf.selectText(nil)
            let editor = try XCTUnwrap(tf.currentEditor() as? NSTextView)
            editor.setSelectedRange(range)
        } else if let tv = view as? NSTextView {
            window.makeFirstResponder(tv)
            tv.setSelectedRange(range)
        } else {
            window.makeFirstResponder(view)
            view.setAccessibilitySelectedTextRange(range)
        }
    }

    private func findAnchors(in view: NSView) -> [RoomMessageContextAnchorView] {
        ((view as? RoomMessageContextAnchorView).map { [$0] } ?? []) + view.subviews.flatMap { findAnchors(in: $0) }
    }

    private func mouseEvent(
        type: NSEvent.EventType = .rightMouseDown,
        modifiers: NSEvent.ModifierFlags = [],
        at pointInWindow: NSPoint,
        window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: pointInWindow,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }

    func testRightClickWithoutSelectionShowsMessageMenuAndFiresAction() async throws {
        let (room, row) = try makeRoom(text: "Hello world check https://example.com please")
        var repliedSeq: Int?
        var actions = RoomRowActions(
            reply: { repliedSeq = $0 },
            delete: { _ in },
            select: { _ in },
            openTopic: { _ in }
        )
        actions.canReply = true

        let (window, host) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic)
        )
        defer { window.close() }
        try await settle(host)

        let textView = try XCTUnwrap(findSelectableTextViews(in: host).first(where: { selectableTextString($0).contains("Hello world") }))
        let clickPt = textView.convert(NSPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: nil)

        var presentedTitles: [String] = []
        var capturedMenu: NSMenu?
        let rightClick = try mouseEvent(at: clickPt, window: window)
        let decision = RoomMessageContextBridge.shared.handle(rightClick, windowOverride: window, locationOverride: clickPt) { menu, _, _ in
            presentedTitles = menu.items.map(\.title)
            capturedMenu = menu
        }

        XCTAssertEqual(decision, .messageMenu)
        XCTAssertTrue(presentedTitles.contains("Reply"), "got: \(presentedTitles)")
        XCTAssertTrue(presentedTitles.contains("Reply in Topic"), "got: \(presentedTitles)")
        XCTAssertTrue(presentedTitles.contains("Copy"), "got: \(presentedTitles)")
        XCTAssertTrue(presentedTitles.contains("Select"), "got: \(presentedTitles)")
        XCTAssertTrue(presentedTitles.contains("Delete Message…"), "got: \(presentedTitles)")
        // #5509 & #5537: Context menu items carry native SF Symbol images and set preferredImageVisibility = 1 on macOS 27+.
        for title in ["Reply", "Reply in Topic", "Copy", "Select", "Delete Message…"] {
            let item = try XCTUnwrap(capturedMenu?.items.first(where: { $0.title == title }), "missing \(title)")
            XCTAssertNotNil(item.image, "expected SF Symbol icon on context menu item \(title)")
            if item.responds(to: NSSelectorFromString("preferredImageVisibility")) {
                XCTAssertEqual(item.value(forKey: "preferredImageVisibility") as? Int, 1,
                               "expected NSMenuItemImageVisibilityVisible on macOS 27+ for \(title)")
            }
        }

        // Invoking Reply actually runs the SwiftUI `.contextMenu` action.
        let replyIdx = try XCTUnwrap(capturedMenu?.items.firstIndex(where: { $0.title == "Reply" }))
        capturedMenu?.performActionForItem(at: replyIdx)
        XCTAssertEqual(repliedSeq, 1)

        // Control+left-click also maps to `.messageMenu`.
        let ctrlClick = try mouseEvent(type: .leftMouseDown, modifiers: [.control], at: clickPt, window: window)
        var ctrlPresented = false
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(ctrlClick, windowOverride: window, locationOverride: clickPt) { _, _, _ in
                ctrlPresented = true
            },
            .messageMenu
        )
        XCTAssertTrue(ctrlPresented)

        // Normal left-click passes straight through (for links & drag selection).
        let leftClick = try mouseEvent(type: .leftMouseDown, modifiers: [], at: clickPt, window: window)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(leftClick, windowOverride: window, locationOverride: clickPt),
            .passthrough
        )
    }

    func testRightClickInsideAndOutsideSelectedTextInSameMessage() async throws {
        let (room, row) = try makeRoom(text: "Hello world selectable message text")
        let actions = RoomRowActions(reply: { _ in }, delete: { _ in }, select: { _ in })

        let (window, host) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic)
        )
        defer { window.close() }
        try await settle(host)

        let textView = try XCTUnwrap(findSelectableTextViews(in: host).first(where: { selectableTextString($0).contains("Hello world") }))
        try select(substring: "world", in: textView, window: window)

        let (worldRects, coordView) = RoomMessageContextBridge.selectionGeometry(for: textView, in: window)
        XCTAssertFalse(worldRects.isEmpty)
        let worldRect = worldRects[0]

        // Click inside selected "world" -> system text menu
        let insideWinPt = coordView.convert(NSPoint(x: worldRect.midX, y: worldRect.midY), to: nil)
        let insideEv = try mouseEvent(at: insideWinPt, window: window)
        var insidePresented = false
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(insideEv, windowOverride: window, locationOverride: insideWinPt) { _, _, _ in
                insidePresented = true
            },
            .textMenu
        )
        XCTAssertFalse(insidePresented)

        // Click outside selection (on "Hello" to the left of "world") -> message menu
        let outsideWinPt = coordView.convert(NSPoint(x: max(2, worldRect.minX - 18), y: worldRect.midY), to: nil)
        let outsideEv = try mouseEvent(at: outsideWinPt, window: window)
        var outsideTitles: [String] = []
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(outsideEv, windowOverride: window, locationOverride: outsideWinPt) { menu, _, _ in
                outsideTitles = menu.items.map(\.title)
            },
            .messageMenu
        )
        XCTAssertTrue(outsideTitles.contains("Reply"), "got: \(outsideTitles)")
        XCTAssertTrue(outsideTitles.contains("Copy"), "got: \(outsideTitles)")
    }

    func testMultilineSelectionDistinguishesSelectedAndUnselectedRegions() async throws {
        let (room, row) = try makeRoom(text: "First line alpha beta\nSecond line gamma delta")
        let actions = RoomRowActions(reply: { _ in }, delete: { _ in })

        let (window, host) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic)
        )
        defer { window.close() }
        try await settle(host)

        let textView = try XCTUnwrap(findSelectableTextViews(in: host).first(where: { selectableTextString($0).contains("First line") }))
        try select(substring: "beta\nSecond", in: textView, window: window)

        let (rects, coordView) = RoomMessageContextBridge.selectionGeometry(for: textView, in: window)
        XCTAssertGreaterThanOrEqual(rects.count, 2, "expected one rect per line, got: \(rects)")

        // Click on selected "Second" on line 2 -> textMenu
        let line2SelectedPt = coordView.convert(NSPoint(x: rects[1].midX, y: rects[1].midY), to: nil)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: line2SelectedPt, window: window), windowOverride: window, locationOverride: line2SelectedPt) { _, _, _ in },
            .textMenu
        )

        // Click on unselected "First" at the start of line 1 -> messageMenu
        let line1UnselectedPt = coordView.convert(NSPoint(x: 6, y: rects[0].midY), to: nil)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: line1UnselectedPt, window: window), windowOverride: window, locationOverride: line1UnselectedPt) { _, _, _ in },
            .messageMenu
        )

        // Click on unselected "delta" at the end of line 2 -> messageMenu
        let line2UnselectedPt = coordView.convert(NSPoint(x: coordView.bounds.width - 10, y: rects[1].midY), to: nil)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: line2UnselectedPt, window: window), windowOverride: window, locationOverride: line2UnselectedPt) { _, _, _ in },
            .messageMenu
        )
    }

    func testRightClickInsideMarkdownTableShowsMessageMenuUnlessSelected() async throws {
        let tableText = """
        Summary before table:

        | Name | Value |
        | --- | --- |
        | Alpha | 100 |
        """
        let (room, row) = try makeRoom(text: tableText)
        let actions = RoomRowActions(reply: { _ in }, delete: { _ in })

        let (window, host) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic),
            size: NSSize(width: 560, height: 360)
        )
        defer { window.close() }
        try await settle(host)

        let cellView = try XCTUnwrap(findSelectableTextViews(in: host).first(where: { selectableTextString($0) == "Alpha" }))
        let cellPt = cellView.convert(NSPoint(x: cellView.bounds.midX, y: cellView.bounds.midY), to: nil)

        // No selection on table cell -> message menu across nested HorizontalPassthroughScroll
        var titles: [String] = []
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: cellPt, window: window), windowOverride: window, locationOverride: cellPt) { menu, _, _ in
                titles = menu.items.map(\.title)
            },
            .messageMenu
        )
        XCTAssertTrue(titles.contains("Reply"), "got: \(titles)")

        // With selection on table cell -> system text menu
        try select(substring: "Alpha", in: cellView, window: window)
        let (rects, coordView) = RoomMessageContextBridge.selectionGeometry(for: cellView, in: window)
        XCTAssertFalse(rects.isEmpty)
        let selectedPt = coordView.convert(NSPoint(x: rects[0].midX, y: rects[0].midY), to: nil)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: selectedPt, window: window), windowOverride: window, locationOverride: selectedPt) { _, _, _ in },
            .textMenu
        )
    }

    func testAttachmentCardAndMultiSelectModeAreNotIntercepted() async throws {
        let (room, row) = try makeRoom(text: "Attached file below", files: ["/tmp/report.txt"])
        var actions = RoomRowActions()
        actions.preview = { _ in }
        actions.open = { _ in }
        actions.download = { _ in }
        actions.reveal = { _ in }
        actions.saveAs = { _ in }
        actions.reply = { _ in }
        actions.delete = { _ in }
        actions.select = { _ in }

        // 1. Attachment card below message text: bridge passes through so attachment `.contextMenu` runs natively.
        let (window1, host1) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic),
            size: NSSize(width: 560, height: 280)
        )
        defer { window1.close() }
        try await settle(host1)

        let textView = try XCTUnwrap(findSelectableTextViews(in: host1).first(where: { selectableTextString($0).contains("Attached file") }))
        let textRectInWin = textView.convert(textView.bounds, to: nil)
        // Attachment card sits directly below `RoomMessageText` (smaller Y in non-flipped window coordinates).
        let attachmentPt = NSPoint(x: textRectInWin.minX + 40, y: textRectInWin.minY - 24)
        let attachmentEv = try mouseEvent(at: attachmentPt, window: window1)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(attachmentEv, windowOverride: window1, locationOverride: attachmentPt),
            .passthrough
        )
        let attachmentMenu = host1.menu(for: attachmentEv)
        let attachmentMenuTitles = attachmentMenu?.items.map(\.title) ?? []
        XCTAssertTrue(attachmentMenuTitles.contains("Download"), "remote attachment Download expected, got: \(attachmentMenuTitles)")
        XCTAssertTrue(attachmentMenuTitles.contains("Copy Path"), "attachment menu expected, got: \(attachmentMenuTitles)")
        for title in ["Download and Open", "Quick Look", "Download", "Show in Finder", "Save As…", "Copy Path"] {
            let item = try XCTUnwrap(attachmentMenu?.items.first(where: { $0.title == title }), "missing \(title)")
            XCTAssertNotNil(item.image, "expected SF Symbol icon on attachment menu item \(title)")
            if item.responds(to: NSSelectorFromString("preferredImageVisibility")) {
                XCTAssertEqual(item.value(forKey: "preferredImageVisibility") as? Int, 1,
                               "expected NSMenuItemImageVisibilityVisible on macOS 27+ for \(title)")
            }
        }

        // 2. Multi-select mode (`actions.chosen != nil`): anchor is inactive and unregistered -> passthrough.
        actions.chosen = false
        actions.selectTo = { _ in }
        let (window2, host2) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic),
            size: NSSize(width: 560, height: 280)
        )
        defer { window2.close() }
        try await settle(host2, expectAnchor: false, expectText: false)

        let anchors2 = findAnchors(in: host2)
        XCTAssertTrue(anchors2.allSatisfy { !RoomMessageContextBridge.shared.contains($0) })
        let multiPt = NSPoint(x: 120, y: 240)
        let multiEv = try mouseEvent(at: multiPt, window: window2)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(multiEv, windowOverride: window2, locationOverride: multiPt),
            .passthrough
        )
    }

    func testOverlaySelectableTextAboveScrollViewIsNotInterceptedByRowUnderneath() async throws {
        let (room, row) = try makeRoom(text: "Underlying chat message text in scroll view")
        let actions = RoomRowActions(reply: { _ in })

        let (window, host) = hostWindow(
            ZStack(alignment: .topLeading) {
                ScrollView {
                    RoomMessageRow(row: row, room: room, actions: actions)
                }
                VStack(alignment: .leading) {
                    Text("Overlay card selectable text")
                        .textSelection(.enabled)
                        .padding(16)
                }
                .background(Color(nsColor: .windowBackgroundColor))
                .padding(.top, 10)
                .padding(.leading, 10)
            }
            .environment(\.interfaceLook, .classic),
            size: NSSize(width: 560, height: 280)
        )
        defer { window.close() }
        try await settle(host)

        let overlayView = try XCTUnwrap(findSelectableTextViews(in: host).first(where: { selectableTextString($0).contains("Overlay card") }))
        let overlayPt = overlayView.convert(NSPoint(x: overlayView.bounds.midX, y: overlayView.bounds.midY), to: nil)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: overlayPt, window: window), windowOverride: window, locationOverride: overlayPt),
            .passthrough
        )
    }

    func testRoomTableCellRightClickShowsMessageMenuUnlessSelected() async throws {
        let (room, row) = try makeRoom(text: "Table timeline hello world message")
        var repliedSeq: Int?
        let actions = RoomRowActions(reply: { repliedSeq = $0 }, delete: { _ in }, select: { _ in })

        let line = RoomLine(id: "m1", kind: .message(row), shape: 1)
        let heights = RoomLineHeights()
        let (window, host) = hostWindow(
            RoomTable(
                lines: [line],
                roomID: "r1",
                heights: heights,
                ask: RoomTableAsk(),
                foot: 14,
                content: { _ in AnyView(RoomMessageRow(row: row, room: room, actions: actions).environment(\.interfaceLook, .classic)) },
                atEnd: { _ in }
            ),
            size: NSSize(width: 560, height: 240)
        )
        defer { window.close() }
        try await settle(host)

        let textView = try XCTUnwrap(findSelectableTextViews(in: host).first(where: { selectableTextString($0).contains("Table timeline") }))
        let clickPt = textView.convert(NSPoint(x: textView.bounds.midX, y: textView.bounds.midY), to: nil)

        var titles: [String] = []
        var captured: NSMenu?
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: clickPt, window: window), windowOverride: window, locationOverride: clickPt) { menu, _, _ in
                titles = menu.items.map(\.title)
                captured = menu
            },
            .messageMenu
        )
        XCTAssertTrue(titles.contains("Reply"), "got: \(titles)")
        let replyIdx = try XCTUnwrap(captured?.items.firstIndex(where: { $0.title == "Reply" }))
        captured?.performActionForItem(at: replyIdx)
        XCTAssertEqual(repliedSeq, 1)

        // Select "world" inside RoomTable cell -> right-click inside selection gives textMenu
        try select(substring: "world", in: textView, window: window)
        let (rects, coordView) = RoomMessageContextBridge.selectionGeometry(for: textView, in: window)
        XCTAssertFalse(rects.isEmpty)
        let insidePt = coordView.convert(NSPoint(x: rects[0].midX, y: rects[0].midY), to: nil)
        XCTAssertEqual(
            RoomMessageContextBridge.shared.handle(try mouseEvent(at: insidePt, window: window), windowOverride: window, locationOverride: insidePt) { _, _, _ in },
            .textMenu
        )
    }

    func testAnchorCleanupRemovesMonitorWhenViewUnmounts() async throws {
        let (room, row) = try makeRoom(text: "Cleanup check message")
        let actions = RoomRowActions(reply: { _ in })
        let (window, host) = hostWindow(
            ScrollView {
                RoomMessageRow(row: row, room: room, actions: actions)
            }
            .environment(\.interfaceLook, .classic)
        )
        try await settle(host)

        let anchors = findAnchors(in: host)
        XCTAssertEqual(anchors.count, 1)
        let anchor = try XCTUnwrap(anchors.first)
        XCTAssertTrue(RoomMessageContextBridge.shared.contains(anchor))
        XCTAssertTrue(RoomMessageContextBridge.shared.hasActiveMonitor)

        window.contentView = nil
        window.close()
        XCTAssertFalse(RoomMessageContextBridge.shared.contains(anchor))
        XCTAssertFalse(RoomMessageContextBridge.shared.hasActiveMonitor)
    }
}
