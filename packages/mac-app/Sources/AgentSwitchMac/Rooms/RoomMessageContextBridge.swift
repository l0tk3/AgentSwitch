import AppKit
import SwiftUI

/// Pure decision for a mouse event inside a Chat Room message row (#5410):
/// right-clicking message text shows the message action menu by default (WeChat-style) and only falls through to
/// macOS's system text menu when the user has actively selected text and right-clicks inside that selection.
enum RoomMessageContextDecision: Equatable {
    /// Leave the event to AppKit/SwiftUI untouched (non-context click, attachment card, multi-select mode, overlay,
    /// editable field, or outside registered message text).
    case passthrough
    /// User selected text and right-clicked inside the selection: let AppKit show the system text menu.
    case textMenu
    /// Intercept the selectable text view and present the enclosing `RoomMessageRow`'s `.contextMenu`.
    case messageMenu

    /// True for right-click or Control+left-click (without Command or Option).
    static func isContextClick(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        if type == .rightMouseDown { return true }
        if type == .leftMouseDown {
            let flags = modifiers.intersection(.deviceIndependentFlagsMask)
            return flags.contains(.control) && !flags.contains(.command) && !flags.contains(.option)
        }
        return false
    }

    static func decide(
        isContextEvent: Bool,
        isActiveMessageRow: Bool,
        isSelectableReadOnlyText: Bool,
        pointInRegisteredText: Bool,
        selectionRects: [CGRect],
        clickPointInText: CGPoint
    ) -> Self {
        guard isContextEvent, isActiveMessageRow, isSelectableReadOnlyText, pointInRegisteredText else {
            return .passthrough
        }
        if selectionRects.contains(where: { $0.contains(clickPointInText) }) {
            return .textMenu
        }
        return .messageMenu
    }
}

/// Shared AppKit local mouse monitor for `RoomMessageRow` selectable text (`RoomMessageText` paragraphs and tables).
/// Installs at most one monitor while any active message row anchor is mounted and removes it as soon as the last
/// anchor unregisters (#5410). Supports both macOS 26/27 `AppKitTextInteractionView` (via public `NSAccessibility`
/// APIs) and macOS 14/15 `SelectionTextField` (`NSTextField` + `NSTextView` field editor).
@MainActor
final class RoomMessageContextBridge {
    static let shared = RoomMessageContextBridge()

    private let registered = NSHashTable<RoomMessageContextAnchorView>.weakObjects()
    private var monitor: Any?
    private var forwarding = false

    var hasActiveMonitor: Bool { monitor != nil }

    func register(_ anchor: RoomMessageContextAnchorView) {
        registered.add(anchor)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                nonisolated(unsafe) let click = event
                let decision = MainActor.assumeIsolated { self?.handle(click) ?? .passthrough }
                return decision == .messageMenu ? nil : event
            }
        }
    }

    func unregister(_ anchor: RoomMessageContextAnchorView) {
        registered.remove(anchor)
        pruneMonitorIfEmpty()
    }

    func contains(_ anchor: RoomMessageContextAnchorView) -> Bool {
        registered.contains(anchor)
    }

    private func pruneMonitorIfEmpty() {
        if registered.allObjects.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    /// Evaluates a mouse event and, when the decision is `.messageMenu`, pops up the enclosing `RoomMessageRow`'s
    /// SwiftUI `.contextMenu`. Optional overrides allow deterministic AppKit unit testing without posting global input.
    @discardableResult
    func handle(
        _ event: NSEvent,
        windowOverride: NSWindow? = nil,
        locationOverride: NSPoint? = nil,
        present: ((NSMenu, NSEvent, NSView) -> Void)? = nil
    ) -> RoomMessageContextDecision {
        guard !forwarding,
              RoomMessageContextDecision.isContextClick(type: event.type, modifiers: event.modifierFlags),
              let window = windowOverride ?? event.window,
              let contentView = window.contentView else {
            return .passthrough
        }

        let location = locationOverride ?? event.locationInWindow
        let hitPoint = contentView.superview?.convert(location, from: nil) ?? location
        guard let hit = contentView.hitTest(hitPoint),
              Self.isSelectableReadOnlyText(hit) else {
            return .passthrough
        }

        guard let anchor = matchingAnchor(for: hit, in: window, at: location) else {
            return .passthrough
        }

        let (selectionRects, coordView) = Self.selectionGeometry(for: hit, in: window)
        let clickPointInText = coordView.convert(location, from: nil)

        let decision = RoomMessageContextDecision.decide(
            isContextEvent: true,
            isActiveMessageRow: anchor.isActive,
            isSelectableReadOnlyText: true,
            pointInRegisteredText: true,
            selectionRects: selectionRects,
            clickPointInText: clickPointInText
        )
        guard decision == .messageMenu else { return decision }

        guard let (menu, menuView) = Self.enclosingContextMenu(from: hit, event: event) else {
            return .passthrough
        }

        if let present {
            present(menu, event, menuView)
        } else {
            nonisolated(unsafe) let clickEvent = event
            DispatchQueue.main.async { [weak self, weak menuView] in
                guard let self, let menuView, menuView.window != nil, !self.forwarding else { return }
                self.forwarding = true
                defer { self.forwarding = false }
                NSMenu.popUpContextMenu(menu, with: clickEvent, for: menuView)
            }
        }
        return .messageMenu
    }

    /// True only for read-only selectable text views (`NSTextView`, `NSTextField` such as macOS 14/15
    /// `SwiftUI.SelectionTextField`, or macOS 26/27 `SwiftUI.AppKitTextInteractionView` reporting `.staticText`).
    /// Editable inputs (`ComposeField`, `TextField`) and buttons (attachment cards) return false.
    static func isSelectableReadOnlyText(_ view: NSView) -> Bool {
        if let textView = view as? NSTextView {
            if let field = textView.delegate as? NSTextField {
                return field.isSelectable && !field.isEditable
            }
            return textView.isSelectable && !textView.isEditable
        }
        if let textField = view as? NSTextField {
            return textField.isSelectable && !textField.isEditable
        }
        if !(view is NSControl),
           !(view is RoomMessageContextAnchorView),
           !NSStringFromClass(type(of: view)).contains("NSHostingView"),
           view.accessibilityRole() == .staticText {
            return true
        }
        return false
    }

    /// Returns the active field editor / `NSTextView` backing `hit`, if any.
    static func activeEditor(for hit: NSView) -> NSTextView? {
        if let textView = hit as? NSTextView { return textView }
        if let textField = hit as? NSTextField { return textField.currentEditor() as? NSTextView }
        return nil
    }

    /// Returns active per-line selection rectangles and the view whose local coordinate space they are expressed in.
    static func selectionGeometry(for hit: NSView, in window: NSWindow) -> (rects: [CGRect], inView: NSView) {
        if let editor = activeEditor(for: hit) {
            return (selectionRects(in: editor), editor)
        }
        if hit is NSTextField {
            return ([], hit)
        }
        return (selectionRects(inAccessibleStaticText: hit, window: window), hit)
    }

    /// Exact per-line selection rectangles in `textView`'s local coordinates. Prefers TextKit 2 (`textLayoutManager`)
    /// so field editors are never downgraded to TextKit 1; falls back to TextKit 1 when `textLayoutManager` is nil.
    static func selectionRects(in textView: NSTextView) -> [CGRect] {
        let ranges = textView.selectedRanges.map(\.rangeValue).filter { $0.location != NSNotFound && $0.length > 0 }
        guard !ranges.isEmpty else { return [] }
        let origin = textView.textContainerOrigin
        var rects: [CGRect] = []

        if let tlm = textView.textLayoutManager, let tcm = tlm.textContentManager {
            let docStart = tcm.documentRange.location
            for range in ranges {
                guard let start = tcm.location(docStart, offsetBy: range.location),
                      let end = tcm.location(start, offsetBy: range.length),
                      let textRange = NSTextRange(location: start, end: end) else { continue }
                tlm.ensureLayout(for: textRange)
                tlm.enumerateTextSegments(in: textRange, type: .selection, options: []) { _, rect, _, _ in
                    if rect.width > 0, rect.height > 0 {
                        rects.append(rect.offsetBy(dx: origin.x, dy: origin.y))
                    }
                    return true
                }
            }
            if !rects.isEmpty { return rects }
        }

        if let lm = textView.layoutManager, let tc = textView.textContainer {
            for range in ranges {
                let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                guard glyphs.length > 0 else { continue }
                lm.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: tc) { rect, _ in
                    if rect.width > 0, rect.height > 0 {
                        rects.append(rect.offsetBy(dx: origin.x, dy: origin.y))
                    }
                }
            }
        }
        return rects
    }

    /// Exact per-line selection rectangles in `view`'s local coordinates for macOS 26/27 `AppKitTextInteractionView`
    /// using public `NSAccessibility` selection ranges and rendered `NSAttributedString` layout.
    static func selectionRects(inAccessibleStaticText view: NSView, window: NSWindow) -> [CGRect] {
        let ranges = selectedRanges(in: view)
        guard !ranges.isEmpty else { return [] }

        // Prefer direct accessibility range bounds if provided by the OS view.
        var directRects: [CGRect] = []
        for range in ranges {
            let screenRect = view.accessibilityFrame(for: range)
            if screenRect.width > 0, screenRect.height > 0 {
                let winRect = window.convertFromScreen(screenRect)
                let localRect = view.convert(winRect, from: nil)
                if localRect.width > 0, localRect.height > 0 {
                    directRects.append(localRect)
                }
            }
        }
        if !directRects.isEmpty { return directRects }

        // Otherwise lay out the view's exact rendered `NSAttributedString` at `view.bounds.width` to compute per-line rects.
        let count = view.accessibilityNumberOfCharacters()
        guard count > 0, view.bounds.width > 0,
              let attr = view.accessibilityAttributedString(for: NSRange(location: 0, length: count)),
              attr.length > 0 else {
            return []
        }

        let storage = NSTextStorage(attributedString: attr)
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: view.bounds.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        layoutManager.ensureLayout(for: container)

        var rects: [CGRect] = []
        for raw in ranges {
            let start = min(max(0, raw.location), attr.length)
            let end = min(attr.length, raw.location + raw.length)
            guard end > start else { continue }
            let clamped = NSRange(location: start, length: end - start)
            let glyphs = layoutManager.glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            layoutManager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: container) { rect, _ in
                guard rect.width > 0, rect.height > 0 else { return }
                if view.isFlipped {
                    rects.append(rect)
                } else {
                    rects.append(CGRect(x: rect.minX, y: view.bounds.height - rect.maxY, width: rect.width, height: rect.height))
                }
            }
        }
        return rects
    }

    static func selectedRanges(in view: NSView) -> [NSRange] {
        if let boxed = view.accessibilitySelectedTextRanges() {
            let valid = boxed.map(\.rangeValue).filter { $0.location != NSNotFound && $0.length > 0 }
            if !valid.isEmpty { return valid }
        }
        let single = view.accessibilitySelectedTextRange()
        if single.location != NSNotFound, single.length > 0 {
            return [single]
        }
        return []
    }

    /// Finds the active `RoomMessageContextAnchorView` that owns `hit` at `location` in `window`.
    /// Requires the same enclosing `NSHostingView`, containment inside the anchor's enclosing `NSScrollView` (blocking
    /// overlays such as member cards, topic drawers, stage panels, or sheets from matching a row underneath), and
    /// hit containment inside the anchor's currently visible bounds.
    private func matchingAnchor(for hit: NSView, in window: NSWindow, at location: NSPoint) -> RoomMessageContextAnchorView? {
        guard Self.enclosingHostingView(of: hit) != nil else { return nil }
        for anchor in registered.allObjects {
            guard anchor.isActive, anchor.window === window, !anchor.isHiddenOrHasHiddenAncestor else { continue }
            guard let anchorHost = Self.enclosingHostingView(of: anchor), hit.isDescendant(of: anchorHost) else { continue }
            if let anchorScroll = Self.enclosingScrollView(of: anchor), !hit.isDescendant(of: anchorScroll) {
                continue
            }
            let ptInAnchor = anchor.convert(location, from: nil)
            if anchor.visibleRect.contains(ptInAnchor) {
                return anchor
            }
        }
        return nil
    }

    /// Walks up from `view.superview` to find the nearest ancestor view providing a non-empty SwiftUI context menu
    /// (skipping `view` itself and any selectable text wrapper so the system text menu is bypassed).
    static func enclosingContextMenu(from view: NSView, event: NSEvent) -> (NSMenu, NSView)? {
        var cursor = view.superview
        while let current = cursor {
            if !isSelectableReadOnlyText(current),
               let menu = current.menu(for: event), !menu.items.isEmpty {
                return (menu, current)
            }
            cursor = current.superview
        }
        return nil
    }

    static func enclosingScrollView(of view: NSView?) -> NSScrollView? {
        var cursor = view
        while let current = cursor {
            if let scroll = current as? NSScrollView { return scroll }
            cursor = current.superview
        }
        return nil
    }

    /// Enclosing SwiftUI `NSHostingView` (matched by AppKit's `NSHostingView` class prefix since SwiftUI's generic
    /// `NSHostingView<Content>` has no non-generic public base class).
    static func enclosingHostingView(of view: NSView?) -> NSView? {
        var cursor = view
        while let current = cursor {
            if NSStringFromClass(type(of: current)).contains("NSHostingView") {
                return current
            }
            cursor = current.superview
        }
        return nil
    }
}

/// Zero-hit-test anchor placed behind `RoomMessageText` inside `RoomMessageRow` to register its visible bounds with
/// `RoomMessageContextBridge` without altering layout, link clicks, text selection, or attachment context menus.
struct RoomMessageContextAnchor: NSViewRepresentable {
    let active: Bool

    func makeNSView(context: Context) -> RoomMessageContextAnchorView {
        RoomMessageContextAnchorView(active: active)
    }

    func updateNSView(_ nsView: RoomMessageContextAnchorView, context: Context) {
        nsView.setActive(active)
    }

    static func dismantleNSView(_ nsView: RoomMessageContextAnchorView, coordinator: ()) {
        nsView.detach()
    }
}

final class RoomMessageContextAnchorView: NSView {
    private(set) var isActive: Bool
    private var attached = false

    init(active: Bool) {
        self.isActive = active
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setActive(_ active: Bool) {
        isActive = active
        syncRegistration()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncRegistration()
    }

    func detach() {
        isActive = false
        if attached {
            attached = false
            RoomMessageContextBridge.shared.unregister(self)
        }
    }

    private func syncRegistration() {
        let shouldAttach = isActive && window != nil
        if shouldAttach && !attached {
            attached = true
            RoomMessageContextBridge.shared.register(self)
        } else if !shouldAttach && attached {
            attached = false
            RoomMessageContextBridge.shared.unregister(self)
        }
    }
}
