import AppKit
import SwiftUI

/// Decides whether a scroll-wheel event over a horizontally scrollable block (Markdown table, code block, diff)
/// should scroll that block horizontally or pass straight through to the enclosing vertical list (#5249).
struct HorizontalWheelRouter {
    enum Target: Equatable { case horizontal, vertical }

    private var gestureLock: Target?
    private var momentumLock: Target?

    /// Observes scroll gestures outside registered horizontal blocks so a vertical trackpad drag that crosses over a
    /// table mid-gesture stays locked vertical instead of jittering sideways.
    mutating func observeOutside(deltaX: CGFloat, deltaY: CGFloat, precise: Bool, phase: NSEvent.Phase, momentumPhase: NSEvent.Phase) {
        guard precise else {
            gestureLock = nil
            momentumLock = nil
            return
        }
        if momentumPhase != [] {
            if momentumPhase == .ended || momentumPhase == .cancelled { momentumLock = nil }
            return
        }
        switch phase {
        case .mayBegin:
            gestureLock = nil
            momentumLock = nil
        case .began:
            gestureLock = nil
            momentumLock = nil
            if deltaX != 0 || deltaY != 0 {
                let axis: Target = abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
                gestureLock = axis
                momentumLock = axis
            }
        case .changed:
            if gestureLock == nil, deltaX != 0 || deltaY != 0 {
                let axis: Target = abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
                gestureLock = axis
                momentumLock = axis
            }
        case .ended, .cancelled:
            gestureLock = nil
        default:
            break
        }
    }

    mutating func route(
        deltaX: CGFloat,
        deltaY: CGFloat,
        precise: Bool,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        canScrollHorizontally: Bool
    ) -> Target {
        guard canScrollHorizontally else {
            if phase == .ended || phase == .cancelled { gestureLock = nil }
            if momentumPhase == .ended || momentumPhase == .cancelled { momentumLock = nil }
            return .vertical
        }

        if !precise {
            gestureLock = nil
            momentumLock = nil
            return abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
        }

        if momentumPhase != [] {
            let target = momentumLock ?? (abs(deltaX) > abs(deltaY) ? .horizontal : .vertical)
            if momentumPhase == .ended || momentumPhase == .cancelled { momentumLock = nil }
            return target
        }

        if phase == .mayBegin {
            gestureLock = nil
            momentumLock = nil
            return .vertical
        }
        if phase == .began {
            gestureLock = nil
            momentumLock = nil
            if deltaX != 0 || deltaY != 0 {
                let target: Target = abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
                gestureLock = target
                momentumLock = target
                return target
            }
            return .vertical
        }
        if phase == .changed {
            if let locked = gestureLock { return locked }
            if deltaX != 0 || deltaY != 0 {
                let target: Target = abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
                gestureLock = target
                momentumLock = target
                return target
            }
            return .vertical
        }
        if phase == .ended || phase == .cancelled {
            let target = gestureLock ?? (abs(deltaX) > abs(deltaY) ? .horizontal : .vertical)
            gestureLock = nil
            return target
        }

        return abs(deltaX) > abs(deltaY) ? .horizontal : .vertical
    }
}

/// Shared AppKit local scroll-wheel monitor for SwiftUI `ScrollView(.horizontal)` instances inside vertical chat /
/// record lists (#5249). Installs at most one monitor while any horizontal block is mounted and forwards vertical
/// wheel ticks directly to the enclosing vertical `NSScrollView`.
@MainActor
final class HorizontalScrollBridge {
    static let shared = HorizontalScrollBridge()

    private let registered = NSHashTable<NSScrollView>.weakObjects()
    private var monitor: Any?
    private var router = HorizontalWheelRouter()
    private var forwarding = false

    func register(_ scrollView: NSScrollView) {
        registered.add(scrollView)
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                nonisolated(unsafe) let wheel = event
                let taken = MainActor.assumeIsolated { self?.forwardIfVertical(wheel) ?? false }
                return taken ? nil : event
            }
        }
    }

    func unregister(_ scrollView: NSScrollView) {
        registered.remove(scrollView)
        if registered.allObjects.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func contains(_ scrollView: NSScrollView) -> Bool {
        registered.contains(scrollView)
    }

    static func canScrollHorizontally(_ scrollView: NSScrollView) -> Bool {
        let docWidth = scrollView.documentView?.frame.width ?? 0
        let clipWidth = scrollView.contentView.bounds.width
        return docWidth > clipWidth + 0.5
    }

    static func enclosingScrollView(of view: NSView?) -> NSScrollView? {
        var cursor = view
        while let current = cursor {
            if let scroll = current as? NSScrollView { return scroll }
            cursor = current.superview
        }
        return nil
    }

    func forwardIfVertical(_ event: NSEvent, in windowOverride: NSWindow? = nil, locationOverride: NSPoint? = nil) -> Bool {
        guard !forwarding, let window = windowOverride ?? event.window, let contentView = window.contentView else { return false }
        let location = locationOverride ?? event.locationInWindow
        let point = contentView.superview?.convert(location, from: nil) ?? location
        let hit = contentView.hitTest(point)
        guard let inner = Self.enclosingScrollView(of: hit), registered.contains(inner) else {
            router.observeOutside(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                precise: event.hasPreciseScrollingDeltas,
                phase: event.phase,
                momentumPhase: event.momentumPhase
            )
            return false
        }
        guard let outer = Self.enclosingScrollView(of: inner.superview) else { return false }
        let target = router.route(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            precise: event.hasPreciseScrollingDeltas,
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            canScrollHorizontally: Self.canScrollHorizontally(inner)
        )
        guard target == .vertical else { return false }
        forwarding = true
        defer { forwarding = false }
        outer.scrollWheel(with: event)
        return true
    }
}

/// Zero-hit-test anchor placed inside a `ScrollView(.horizontal)` so its backing `NSScrollView` registers with
/// `HorizontalScrollBridge` without altering SwiftUI layout, environment propagation, or text selection.
private struct HorizontalScrollAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> HorizontalScrollAnchorView {
        HorizontalScrollAnchorView()
    }

    func updateNSView(_ nsView: HorizontalScrollAnchorView, context: Context) {
        nsView.attachIfNeeded()
    }

    static func dismantleNSView(_ nsView: HorizontalScrollAnchorView, coordinator: ()) {
        nsView.detach()
    }
}

private final class HorizontalScrollAnchorView: NSView {
    private weak var attachedScrollView: NSScrollView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        attachIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { detach() } else { attachIfNeeded() }
    }

    func attachIfNeeded() {
        guard window != nil else { return }
        guard let scroll = HorizontalScrollBridge.enclosingScrollView(of: superview) else { return }
        if attachedScrollView !== scroll {
            detach()
            attachedScrollView = scroll
            HorizontalScrollBridge.shared.register(scroll)
        }
    }

    func detach() {
        if let scroll = attachedScrollView {
            HorizontalScrollBridge.shared.unregister(scroll)
            attachedScrollView = nil
        }
    }
}

/// A horizontal `ScrollView` that lets vertical mouse-wheel and vertical trackpad scrolling pass through to the
/// enclosing vertical list instead of trapping vertical scroll events on macOS (#5249).
struct HorizontalPassthroughScroll<Content: View>: View {
    var showsIndicators: Bool = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: showsIndicators) {
            content()
                .background(HorizontalScrollAnchor())
        }
    }
}
