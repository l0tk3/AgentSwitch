import AgentSwitchMacCore
import AppKit
import SwiftUI

// The Live Activity as an island around the notch (2026-12-10, user #333: 这个灵动岛通知太丑了，能不能也现代化一下; #324:
// 网易云音乐也可以使用灵动岛). It is one black shape that hangs from the top of the menu bar's screen and grows out of
// the notch, like the iPhone's Dynamic Island and the island music players draw on a MacBook:
// - compact: the mark in the left wing, what it is doing on the right, the notch itself between them (a screen
//   without one has a short pill at the top instead, the two side by side);
// - expanded: on a hover that stays, on a click, or by itself when a request comes, it grows into a rounded card under
//   the notch with the Live Activity's rows, their Allow and Deny;
// - a new state pops it once; going away it shrinks back into the notch.
// The window is as large as the card can be and lets every click through but where the shape is (`ignoresMouseEvents`,
// set as the pointer moves), so the menu bar and the apps under it work as before.

/// Where the island stands and how large its parts are, on one screen.
struct IslandMetrics: Equatable {
    /// The notch, in the screen's points; 0 wide on a screen without one.
    var notchWidth: CGFloat = 0
    /// The menu bar's height there: the notch's, or the bar's.
    var barHeight: CGFloat = 24
    var hasNotch: Bool { notchWidth > 0 }

    static func of(_ screen: NSScreen) -> IslandMetrics {
        let top = screen.safeAreaInsets.top
        if top > 0, let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            return IslandMetrics(notchWidth: max(0, screen.frame.width - left.width - right.width), barHeight: top)
        }
        return IslandMetrics(notchWidth: 0, barHeight: max(24, NSStatusBar.system.thickness))
    }

    /// Each wing beside the notch, compact.
    static let wing: CGFloat = 46
    /// The expanded card's width.
    static let openWidth: CGFloat = 392
    /// The flare where the shape meets the top edge.
    static let flare: CGFloat = 6
    /// The window: as large as the card may grow.
    static let window = CGSize(width: 440, height: 520)

    /// Compact: the notch and its two wings; a pill of the content's width on a screen without one.
    func compact(content: CGFloat) -> CGSize {
        hasNotch ? CGSize(width: notchWidth + 2 * Self.wing, height: barHeight) : CGSize(width: max(content + 24, 76), height: barHeight + 2)
    }

    /// Gone: the notch alone (nothing shows of it), or nothing.
    var hidden: CGSize { CGSize(width: hasNotch ? notchWidth : 40, height: hasNotch ? barHeight : 0) }
}

/// What the island shows now, besides the presenter's: its size on this screen and whether the pointer is on it.
@MainActor
@Observable
final class IslandState {
    var metrics = IslandMetrics()
    /// Something to show (the presenter's `visible`): grown out of the notch, or back into it.
    var shown = false
    /// The pointer rested on it: open while it stays.
    var hovered = false
    /// The card's own height, as last laid out.
    var cardHeight: CGFloat = 120
    /// The compact content's width (a screen without a notch sizes the pill by it).
    var contentWidth: CGFloat = 60
    /// Popped once when what it says changes.
    var bump = 0
}

/// The island's shape: flat along the top edge with a small flare into it at each side, as the notch meets the bezel,
/// and rounded below.
struct IslandShape: Shape {
    var flare: CGFloat
    var bottom: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(flare, bottom) }
        set { flare = newValue.first; bottom = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let f = min(flare, w / 4, h / 2)
        let b = max(0, min(bottom, (w - 2 * f) / 2, h - f))
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX + f, y: rect.minY + f), control: CGPoint(x: rect.minX + f, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + f, y: rect.minY + h - b))
        p.addQuadCurve(to: CGPoint(x: rect.minX + f + b, y: rect.minY + h), control: CGPoint(x: rect.minX + f, y: rect.minY + h))
        p.addLine(to: CGPoint(x: rect.minX + w - f - b, y: rect.minY + h))
        p.addQuadCurve(to: CGPoint(x: rect.minX + w - f, y: rect.minY + h - b), control: CGPoint(x: rect.minX + w - f, y: rect.minY + h))
        p.addLine(to: CGPoint(x: rect.minX + w - f, y: rect.minY + f))
        p.addQuadCurve(to: CGPoint(x: rect.minX + w, y: rect.minY), control: CGPoint(x: rect.minX + w - f, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

private struct CardHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct ContentWidth: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The island, drawn at the top centre of its window.
struct IslandView: View {
    let presenter: LivePresenter
    let island: IslandState
    var actions = LiveCardActions()
    var pending: Set<String> = []
    var toggle: () -> Void = {}
    var openFirst: () -> Void = {}
    /// Drawn into a picture (the design preview): its rings still, as a picture can only have them.
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var open: Bool { Self.isOpen(presenter, island) }

    static func isOpen(_ presenter: LivePresenter, _ island: IslandState) -> Bool { island.shown && (presenter.isOpen || island.hovered) }

    /// The shape's size now (the window lets clicks through everywhere else).
    static func size(_ presenter: LivePresenter, _ island: IslandState) -> CGSize {
        let m = island.metrics
        if !island.shown { return m.hidden }
        if isOpen(presenter, island) { return CGSize(width: max(IslandMetrics.openWidth, m.compact(content: island.contentWidth).width) + 2 * IslandMetrics.flare, height: m.barHeight + island.cardHeight) }
        let c = m.compact(content: island.contentWidth)
        return CGSize(width: c.width + 2 * IslandMetrics.flare, height: c.height)
    }

    var body: some View {
        let size = Self.size(presenter, island)
        let m = island.metrics
        ZStack(alignment: .top) {
            IslandShape(flare: IslandMetrics.flare, bottom: open ? 30 : min(m.barHeight * 0.42, 13)).fill(Color.black)
            VStack(spacing: 0) {
                bar
                if open {
                    LiveCard(presenter: presenter, actions: actions, pending: pending, live: !still, inIsland: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .background(GeometryReader { g in Color.clear.preference(key: CardHeight.self, value: g.size.height) })
                        .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .top)))
                }
            }
            .padding(.horizontal, IslandMetrics.flare)
            .opacity(island.shown ? 1 : 0)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipShape(IslandShape(flare: IslandMetrics.flare, bottom: open ? 30 : min(m.barHeight * 0.42, 13)))
        .shadow(color: .black.opacity(open ? 0.5 : 0), radius: 20, y: 10)
        .scaleEffect(x: island.bump % 2 == 1 ? 1.07 : 1, y: island.bump % 2 == 1 ? 1.1 : 1, anchor: .top)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.42, dampingFraction: 0.78), value: open)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.38, dampingFraction: 0.72), value: island.shown)
        .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.5), value: island.bump)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: island.cardHeight)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(CardHeight.self) { h in if h > 0 { island.cardHeight = h } }
        .onPreferenceChange(ContentWidth.self) { w in if w > 0 { island.contentWidth = w } }
        .environment(\.colorScheme, .dark)
    }

    /// The bar along the top: the mark on the left, what it is doing on the right, the notch between them.
    private var bar: some View {
        let m = island.metrics
        return HStack(spacing: m.hasNotch ? 0 : 10) {
            LiveMark(look: presenter.look).frame(width: m.hasNotch && !open ? IslandMetrics.wing - 10 : nil, alignment: open ? .leading : .center)
            if m.hasNotch || open { Spacer(minLength: m.notchWidth) }
            trail.frame(minWidth: m.hasNotch && !open ? IslandMetrics.wing - 10 : nil, alignment: open ? .trailing : .center)
        }
        .background(GeometryReader { g in Color.clear.preference(key: ContentWidth.self, value: m.hasNotch ? 0 : g.size.width) })
        .padding(.horizontal, open ? 18 : (m.hasNotch ? 5 : 12))
        .frame(height: m.barHeight)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: openFirst)
        .onTapGesture(perform: toggle)
    }

    @ViewBuilder private var trail: some View {
        switch presenter.trail {
        case .word(let word, let waiting)?:
            if open || !island.metrics.hasNotch {
                Text(ClassicWords.word(word, in: InterfaceLook.current)).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                    .foregroundStyle(waiting ? LiveLook.waiting : LiveLook.ink2)
            } else {
                // A wing is too narrow for a word: its colour says it.
                if waiting { LiveSquare(color: LiveLook.waiting) } else { LiveSpin(frame: 0, turns: !still).mono(12, weight: .bold) }
            }
        case .tally(let waiting, let running)?:
            LiveTally(waiting: waiting, running: running, turns: !still)
        case .result(let ok)?:
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ok ? LiveLook.done : LiveLook.failed)
        case nil:
            EmptyView()
        }
    }
}

/// The island's window: borderless, never key, over the menu bar, on every Space and beside full-screen apps.
final class IslandPanel: NSPanel {
    init(content: NSView) {
        super.init(contentRect: NSRect(origin: .zero, size: IslandMetrics.window), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        ignoresMouseEvents = true
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The island on screen: its window, where it stands, and the pointer over it.
@MainActor
final class LiveIsland {
    let state = IslandState()
    private var panel: IslandPanel?
    private var monitors: [Any] = []
    private var screenObserver: NSObjectProtocol?
    private var hoverTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var said = ""
    /// The view's size now, asked by the pointer's checks (the shape, not the window).
    var shapeSize: () -> CGSize = { .zero }

    /// Shows or hides it; `key`: what the compact island says, popped once when it changes.
    func sync(visible: Bool, key: String, make: () -> NSView) {
        if visible {
            hideTask?.cancel()
            hideTask = nil
            if panel == nil {
                panel = IslandPanel(content: make())
                screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.place() }
                }
            }
            place()
            if panel?.isVisible != true { panel?.orderFrontRegardless() }
            if !state.shown { DispatchQueue.main.async { [weak self] in self?.state.shown = true } }
            watchPointer()
            if key != said, !said.isEmpty { pop() }
            said = key
        } else {
            said = ""
            guard state.shown else { return }
            state.shown = false
            state.hovered = false
            stopWatching()
            hideTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled, !self.state.shown else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    private func pop() {
        state.bump += 1
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(170))
            if let self, self.state.bump % 2 == 1 { self.state.bump += 1 }
        }
    }

    /// The screen with the menu bar; its top centre.
    private func place() {
        guard let panel, let screen = NSScreen.screens.first else { return }
        let metrics = IslandMetrics.of(screen)
        if state.metrics != metrics { state.metrics = metrics }
        let size = IslandMetrics.window
        panel.setFrame(NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    /// Where the shape is now, in the screen's points.
    private var shapeRect: NSRect {
        guard let panel else { return .zero }
        let s = shapeSize()
        let frame = panel.frame
        return NSRect(x: frame.midX - s.width / 2, y: frame.maxY - s.height, width: s.width, height: s.height)
    }

    /// Clicks reach the island only where it is; a pointer that rests on it opens it, one that leaves closes it.
    private func watchPointer() {
        guard monitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        let moved: () -> Void = { [weak self] in self?.pointerMoved() }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { _ in MainActor.assumeIsolated { moved() } }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in MainActor.assumeIsolated { moved() }; return event }) { monitors.append(local) }
    }

    private func stopWatching() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        hoverTask?.cancel()
        panel?.ignoresMouseEvents = true
    }

    private func pointerMoved() {
        guard let panel, state.shown else { return }
        let inside = shapeRect.insetBy(dx: -2, dy: -2).contains(NSEvent.mouseLocation)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        if inside, !state.hovered, hoverTask == nil {
            hoverTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(280))
                guard let self, !Task.isCancelled else { return }
                self.hoverTask = nil
                if self.shapeRect.contains(NSEvent.mouseLocation) { self.state.hovered = true }
            }
        } else if !inside {
            hoverTask?.cancel()
            hoverTask = nil
            if state.hovered { state.hovered = false }
        }
    }

    /// A click that lands in this window (the island) is not a click elsewhere.
    func owns(_ window: NSWindow?) -> Bool { window != nil && window === panel }

    func tearDown() {
        stopWatching()
        panel?.orderOut(nil)
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
    }
}
